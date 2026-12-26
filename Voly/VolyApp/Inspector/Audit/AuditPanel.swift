import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VolyHost
import VolyModels
import VolyProtocol

/// Shows the same report an agent gets. Scanning is opt-in and tied to one
/// peer. Only identifier-based checks survive closing the inspected process.
struct AuditPanel: View {
    @Bindable var session: InspectorSession
    @Bindable var measurement: MeasurementPane
    @State private var config = AuditConfig()
    @State private var report: AuditReport?
    @State private var expanded = false
    @State private var status = "issues"
    @State private var busy = false
    @State private var error: String?

    private var settingsKey: String? {
        guard let bundle = session.state.agent?.bundleIdentifier else { return nil }
        return "voly.audit." + (session.isActiveAgentAndroid ? "android." : "ios.") + bundle
    }

    private var rules: [AuditCheck] { config.checks ?? [] }
    private var hasConfig: Bool { !rules.isEmpty || config.tokens != nil || config.ignore != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
                Button(report == nil ? "Scan issues" : "Rescan") { run() }
                    .buttonStyle(VolyTextButtonStyle())
                    .disabled(busy)
                if busy {
                    ProgressView().controlSize(.small)
                } else if let report {
                    Button {
                        expanded.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            Text("\(report.warnings + report.violations) issues" + (report.incomplete ? " · partial" : ""))
                        }
                        .foregroundStyle(report.incomplete || report.violations + report.warnings > 0 ? VolyTheme.warning : VolyTheme.ok)
                    }
                    .buttonStyle(.plain)
                    .help(report.summary)
                }
                Spacer(minLength: 0)
                checksMenu.disabled(busy)
            }
            if let error {
                Text(error).foregroundStyle(VolyTheme.warning).fixedSize(horizontal: false, vertical: true)
            }
            if expanded, let report { results(report) }
        }
        .font(VolyTheme.small)
        .padding(.horizontal, VolyTheme.gutter)
        .padding(.top, 7)
        .onAppear {
            if let key = settingsKey, let data = UserDefaults.standard.data(forKey: key) {
                do { config = try AuditConfig.read(data) }
                catch { self.error = error.localizedDescription }
            }
        }
    }

    private var checksMenu: some View {
        Menu {
            if let id = session.state.selectedViewID {
                Menu("Save check for selection") {
                    Button("Exists") { saveCheck(id, .exists) }
                    Button("Text fits") { saveCheck(id, .noTruncation) }
                    Button("Visible area on screen") { saveCheck(id, .onScreen) }
                    Button("Has a label") { saveCheck(id, .labeled) }
                    Button("Nonzero size") { saveCheck(id, .nonZero) }
                    if !session.isActiveAgentAndroid {
                        Button("Unambiguous layout") { saveCheck(id, .unambiguous) }
                    }
                    Divider()
                    Button("Keep width") { saveCheck(id, .width) }
                    Button("Keep height") { saveCheck(id, .height) }
                    Button("Keep horizontal insets or larger") { saveCheck(id, .minHorizontalInset) }
                    Button("Keep font") { saveCheck(id, .font) }
                    Button("Keep text color") { saveCheck(id, .textColor) }
                    Button("Keep background color") { saveCheck(id, .backgroundColor) }
                    Button("Keep corner radius") { saveCheck(id, .radius) }
                    Divider()
                    if let pin = measurement.pinnedID, pin != id,
                       let other = session.state.findNode(id: pin)?.accessibilityIdentifier {
                        Button("Horizontal gap to \(other)") { saveCheck(id, .horizontalGap, other: other) }
                        Button("Vertical gap to \(other)") { saveCheck(id, .verticalGap, other: other) }
                    } else {
                        Text("Option-click a named view to save a gap")
                    }
                }
            } else {
                Text("Select a view to save a check")
            }
            Button("Verify saved checks") { run(verify: true) }.disabled(rules.isEmpty)
            Button("Import checks and tokens…", action: load)
            Button("Export checks and tokens…") {
                do { try export(config.jsonData(), name: "voly-checks.json", type: .json) }
                catch { self.error = error.localizedDescription }
            }.disabled(!hasConfig)
            if let report {
                Button("Copy report") { copy(report.text) }
                Button("Export report…") {
                    do {
                        let encoder = JSONEncoder()
                        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                        try export(encoder.encode(report), name: "voly-report.json", type: .json)
                    } catch { self.error = error.localizedDescription }
                }
                Button("Export JUnit…") {
                    do { try export(Data(report.junit.utf8), name: "voly-report.xml", type: .xml) }
                    catch { self.error = error.localizedDescription }
                }
            }
            if hasConfig {
                Divider()
                if !rules.isEmpty {
                    Menu("Remove a check") {
                        ForEach(rules.indices, id: \.self) { i in
                            Button("\(rules[i].id) · \(rules[i].rule.rawValue)") {
                                var updated = config
                                updated.checks?.remove(at: i)
                                if updated.checks?.isEmpty == true { updated.checks = nil }
                                apply(updated)
                            }
                        }
                    }
                }
                if config.ignore != nil {
                    Button("Show ignored warnings") {
                        var updated = config
                        updated.ignore = nil
                        apply(updated)
                    }
                }
                Button("Clear local checks and tokens") { apply(.init()) }
            }
        } label: {
            Text(rules.isEmpty ? "Checks" : "Checks (\(rules.count))")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private func results(_ report: AuditReport) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(report.summary).foregroundStyle(VolyTheme.dim)
                Spacer(minLength: 0)
                if !report.findings.isEmpty {
                    Picker("Filter", selection: $status) {
                        Text("Issues").tag("issues")
                        Text("Warnings").tag("warning")
                        Text("Failed").tag("violation")
                        Text("Skipped").tag("skipped")
                        Text("Passed").tag("passed")
                        Text("All").tag("all")
                    }
                    .labelsHidden().pickerStyle(.menu).fixedSize().controlSize(.small)
                }
            }
            if !report.notes.isEmpty {
                Text(report.notes.joined(separator: " ")).foregroundStyle(VolyTheme.dim)
                    .lineLimit(2).help(report.notes.joined(separator: "\n"))
            }
            let rows = report.findings.filter { row in
                switch status {
                case "issues": row.status != "passed"
                case "skipped": row.status == "unsupported" || row.status == "unverified"
                case "all": true
                default: row.status == status
                }
            }
            if !rows.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(rows.indices, id: \.self) { i in
                            row(rows[i])
                        }
                    }
                }
                .frame(maxHeight: 180)
            }
        }
    }

    private func row(_ finding: AuditFinding) -> some View {
        HStack {
            Button {
                let peer = session.state.activePeerID
                if let id = finding.viewID {
                    Task { if peer == session.state.activePeerID { await session.select(id) } }
                }
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        VolyChip(text: finding.status, color: color(finding.status))
                        Text(finding.label).font(VolyTheme.code(11)).lineLimit(1).truncationMode(.middle)
                    }
                    Text(finding.message).foregroundStyle(VolyTheme.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(finding.viewID == nil ? finding.message : "Select and highlight this view")
            Menu {
                Button("Copy finding") { copy(finding.text) }
                if let id = finding.viewID, let rule = ruleForWarning(finding.rule), finding.identifier != nil {
                    Button("Save as check") { saveCheck(id, rule) }
                }
                if finding.status == "warning", let id = finding.identifier {
                    Button("Ignore this warning for \(id)") {
                        var updated = config
                        var ignored = updated.ignore ?? [:]
                        ignored[id, default: []].append(finding.rule)
                        updated.ignore = ignored
                        apply(updated)
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().disabled(busy)
        }.volyCard(padding: 7)
    }

    private func ruleForWarning(_ name: String) -> AuditCheck.Rule? {
        switch name {
        case "truncated": .noTruncation
        case "ambiguousLayout": .unambiguous
        case "zeroSize": .nonZero
        case "offscreen": .onScreen
        case "missingLabel": .labeled
        default: nil
        }
    }

    private func color(_ status: String) -> Color {
        switch status {
        case "passed": VolyTheme.ok
        case "violation": VolyTheme.danger
        default: VolyTheme.warning
        }
    }

    private func run(verify: Bool = false) {
        guard !busy else { return }
        busy = true
        error = nil
        let peer = session.state.activePeerID
        Task {
            defer { busy = false }
            do {
                guard session.state.activePeerID == peer else { throw AuditError("Selected app changed.") }
                let result = try await session.runInspectorTool(verify ? "verify_fix" : "audit_screen",
                                                                ["config": try JSONValue.parse(config.jsonData())])
                guard let data = result.structuredContent else { throw AuditError("Missing audit report.") }
                report = try JSONDecoder().decode(AuditReport.self, from: data.encoded())
                status = verify ? "all" : "issues"
                expanded = true
            } catch {
                report = nil
                self.error = message(error)
            }
        }
    }

    private func saveCheck(_ id: ObjectID, _ rule: AuditCheck.Rule, other: String? = nil) {
        guard !busy else { return }
        busy = true
        error = nil
        let peer = session.state.activePeerID
        Task {
            do {
                guard session.state.activePeerID == peer else { throw AuditError("Selected app changed.") }
                var input: [String: JSONValue] = ["view": .string(String(id)), "rule": .string(rule.rawValue)]
                if let other { input["other"] = .string(other) }
                let result = try await session.runInspectorTool("make_check", input)
                guard let data = result.structuredContent else { throw AuditError("No check returned.") }
                let generated = try AuditConfig.read(data.encoded())
                guard let check = generated.checks?.first else { throw AuditError("Missing generated check.") }
                if let screen = config.screen, generated.screen != screen {
                    throw AuditError("The active config is for \(screen). Export and clear it before adding checks for another screen.")
                }
                var updated = config
                updated.bundle = generated.bundle
                updated.screen = generated.screen
                updated.checks = rules.filter { !($0.rule == rule && $0.id == check.id && $0.other == other) } + [check]
                busy = false
                apply(updated)
            } catch {
                busy = false
                self.error = message(error)
            }
        }
    }

    private func message(_ error: Error) -> String {
        (error as? InspectorError)?.humanDescription ?? error.localizedDescription
    }

    private func apply(_ updated: AuditConfig) {
        do {
            let data = try updated.jsonData()
            guard data.count <= 262144 else { throw AuditError("Checks must fit in 256 KB.") }
            config = try AuditConfig.read(data)
            if let key = settingsKey {
                if hasConfig { UserDefaults.standard.set(data, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) }
            }
            run()
        } catch { self.error = message(error) }
    }

    private func load() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let file = panel.url else { return }
        do {
            let data = try Data(contentsOf: file, options: .mappedIfSafe)
            guard data.count <= 262144 else { throw AuditError("Checks must fit in 256 KB.") }
            let imported = try AuditConfig.read(data)
            if let bundle = imported.bundle, bundle != session.state.agent?.bundleIdentifier {
                throw AuditError("This config is for \(bundle). Select the matching app first.")
            }
            apply(imported)
        } catch { self.error = message(error) }
    }

    private func export(_ data: Data, name: String, type: UTType) throws {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = name
        if panel.runModal() == .OK, let url = panel.url { try data.write(to: url, options: .atomic) }
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
}

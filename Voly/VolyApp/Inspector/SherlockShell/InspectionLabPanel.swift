import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VolyHost
import VolyModels
import VolyProtocol

@Observable @MainActor
final class LabPanelState {
    var lastPlan: [String: JSONValue] = [:]
    var snapshot: String?
    var baseline = ""
    var busy: String?
    var result: MCPToolResult?
    var owner: String?
    var error: String?
    var index = 0.0

    func resetResult() {
        result = nil
        error = nil
        index = 0
    }
}

struct InspectionLabPanel: View {
    @Bindable var session: InspectorSession
    @Bindable var model: LabPanelState
    @State private var maskText = true
    @State private var selectedOnly = false
    @State private var identifier = ""
    @State private var languages = Set<String>()
    @State private var extraApps = Set<String>()
    @State private var rtl = false
    @State private var allLanguages = false
    @State private var sizes = Set<String>()
    @State private var themes = false
    @State private var contrast = false
    @State private var applyChecks = true
    @State private var previews = false
    @State private var extraMasks = ""

    private var selected: JSONValue? {
        session.state.selectedViewID.map { .int(Int64(bitPattern: $0)) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let busy = model.busy {
                    HStack { ProgressView().controlSize(.small); Text(busy) }.volyCard()
                }
                if model.owner == session.state.activePeerID {
                    if let error = model.error {
                        Text(error).foregroundStyle(VolyTheme.warning).textSelection(.enabled).volyCard()
                    }
                    if let result = model.result { output(result) }
                }
                Group {
                    comparison
                    recording
                    translations
                    export
                }
                .disabled(model.busy != nil || session.state.activePeerID == nil)
            }
            .padding(VolyTheme.gutter)
        }
        .font(VolyTheme.small)
        .controlSize(.small)
        .buttonStyle(VolyTextButtonStyle())
        .onChange(of: session.state.activePeerID) {
            allLanguages = false
            languages.removeAll()
            extraApps.removeAll()
            rtl = false
            previews = false
        }
        .onAppear {
            if model.owner != session.state.activePeerID { model.resetResult() }
        }
    }

    private var comparison: some View {
        VolySection("Compare screens") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Button(model.snapshot == nil ? "Take snapshot" : "Replace snapshot") {
                        run("snapshot_screen", "Saving layout…")
                    }
                    Button("Compare now") {
                        if let id = model.snapshot { run("diff_screen", "Comparing…", ["snapshot": .string(id)]) }
                    }.disabled(model.snapshot == nil)
                }
                Text(model.snapshot == nil ? "Capture a baseline, then change the layout or switch devices." : model.baseline)
                    .foregroundStyle(VolyTheme.dim)
                HStack {
                    VolyTextField("Accessibility ID or test tag", text: $identifier)
                    Button("Wait for view") {
                        run("wait_for_view", "Waiting for stable layout…", ["accessibility_id": .string(identifier)])
                    }.disabled(identifier.isEmpty)
                }
            }.volyCard()
        }
    }

    private var recording: some View {
        VolySection("Layout timeline") {
            HStack {
                if let selected {
                    Button("Explain layout") { run("explain_layout", "Inspecting layout…", ["view": selected]) }
                    Button("Record 5 seconds") { run("record_layout", "Recording layout for 5 seconds…", ["view": selected]) }
                } else {
                    Text("Select a view in View Tree to inspect or record its frame.").foregroundStyle(VolyTheme.dim)
                }
            }.volyCard()
        }
    }

    private var savedChecks: JSONValue? {
        guard let bundle = session.state.agent?.bundleIdentifier else { return nil }
        let key = "voly.audit." + (session.isActiveAgentAndroid ? "android." : "ios.") + bundle
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONValue.parse(data)
    }

    private var translations: some View {
        let options = session.state.localization?.available ?? []
        let others = session.connections.peers.filter { $0.id != session.state.activePeerID }
        let supportsContrast = !session.isActiveAgentAndroid && !others.contains { extraApps.contains($0.id) && $0.androidSerial != nil }
        let languageCount = allLanguages ? options.count : max(1, languages.count)
        let count = languageCount * max(1, sizes.count) * (themes ? 2 : 1)
            * (contrast && supportsContrast ? 2 : 1) * (extraApps.count + 1)
        let config = savedChecks
        return VolySection("UI test matrix", accessory: {
            VolyChip(text: "\(count) / 24 variants", color: count > 24 ? VolyTheme.warning : VolyTheme.selection)
        }) {
            VStack(alignment: .leading, spacing: 9) {
                if !others.isEmpty {
                    Menu(extraApps.isEmpty ? "Only this app" : "\(extraApps.count) additional apps") {
                        Button("Only this app") { extraApps.removeAll() }
                        ForEach(others, id: \.id) { peer in
                            Toggle("\(peer.displayName) · \(peer.id)", isOn: member(peer.id, in: $extraApps))
                                .disabled(!extraApps.contains(peer.id) && extraApps.count >= 5)
                        }
                    }
                }
                HStack {
                    Menu(allLanguages ? "All languages (\(options.count))" : languages.isEmpty ? "Current language" : languages.sorted().joined(separator: ", ")) {
                        Button("Current language") { allLanguages = false; languages.removeAll() }
                        Button("All languages (\(options.count))") { allLanguages = true; languages.removeAll() }
                        Divider()
                        ForEach(options, id: \.code) { entry in
                            Toggle(entry.displayName, isOn: member(entry.code, in: $languages, singleLanguage: true))
                        }
                    }.disabled(options.isEmpty)
                    Toggle("Force RTL", isOn: $rtl)
                }
                Menu(sizes.isEmpty ? "Current text size" : "Text sizes · \(sizes.count)") {
                    Button("Current text size") { sizes.removeAll() }
                    Button("Default + extra large + accessibility") { sizes = ["large", "xxxl", "accessibility-large"] }
                    Divider()
                    ForEach(DevicePresets.textSizes, id: \.self) { size in
                        Toggle(DevicePresets.textSizeLabel(size, android: session.isActiveAgentAndroid), isOn: member(size, in: $sizes))
                    }
                }
                HStack {
                    Toggle("Light + dark", isOn: $themes)
                    if supportsContrast { Toggle("Normal + high contrast", isOn: $contrast) }
                }
                Divider()
                if let config {
                    let total = config["checks"]?.arrayValue?.count ?? 0
                    Toggle(total > 0 ? "Apply saved checks (\(total))" : "Apply saved audit settings", isOn: $applyChecks)
                }
                HStack {
                    Toggle("Unmasked previews", isOn: $previews)
                    Spacer()
                    Button("Run matrix") {
                        var args: [String: JSONValue] = ["rtl": .bool(rtl), "screenshots": .bool(previews)]
                        if applyChecks { args["config"] = config }
                        if themes { args["appearances"] = ["light", "dark"] }
                        if contrast && supportsContrast { args["contrast"] = ["normal", "high"] }
                        if !sizes.isEmpty {
                            args["sizes"] = .array(DevicePresets.textSizes.filter { sizes.contains($0) }.map(JSONValue.string))
                        }
                        if allLanguages || !languages.isEmpty {
                            let codes = allLanguages ? options.map(\.code) : languages.sorted()
                            args["languages"] = .array(codes.map(JSONValue.string))
                        }
                        if !extraApps.isEmpty { args["additional_apps"] = .array(extraApps.sorted().map(JSONValue.string)) }
                        run("run_ui_matrix", "Testing \(count) variants and restoring settings…", args)
                    }.disabled(!(1...24).contains(count))
                }
                Text(count > 24 ? "Select fewer combinations to stay within 24 variants." :
                     "Display changes affect the whole device during the test. Voly restores settings when finished. Android may recreate the screen.")
                    .foregroundStyle(count > 24 ? VolyTheme.warning : VolyTheme.dim)
            }.volyCard()
        }
    }

    private func member(_ key: String, in values: Binding<Set<String>>, singleLanguage: Bool = false) -> Binding<Bool> {
        Binding(get: { values.wrappedValue.contains(key) }, set: { enabled in
            if singleLanguage { allLanguages = false }
            if enabled { values.wrappedValue.insert(key) } else { values.wrappedValue.remove(key) }
        })
    }

    private func matrixResults(_ rows: [JSONValue], _ result: MCPToolResult) -> some View {
        let images = result.content.compactMap { entry -> NSImage? in
            guard case .image(let base64, _) = entry, let data = Data(base64Encoded: base64) else { return nil }
            return NSImage(data: data)
        }
        return ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 10) {
                ForEach(rows.indices, id: \.self) { i in
                    let row = rows[i]
                    let failed = row["audit"]?["violations"]?.intValue ?? 0
                    let partial = row["partial"]?.boolValue == true
                    VStack(alignment: .leading, spacing: 6) {
                        if let n = row["imageIndex"]?.intValue, images.indices.contains(Int(n)) {
                            Image(nsImage: images[Int(n)]).resizable().scaledToFit()
                                .frame(width: 164, height: 190).accessibilityLabel("App preview \(i + 1)")
                        }
                        Text(row["label"]?.stringValue ?? "").font(VolyTheme.small).fixedSize(horizontal: false, vertical: true)
                        VolyChip(text: failed > 0 ? "\(failed) failed" : partial ? "Partial" : "Complete",
                                 color: failed > 0 ? VolyTheme.danger : partial ? VolyTheme.warning : VolyTheme.ok)
                        if let requested = row["requested"]?["appearance"]?.stringValue,
                           let simulator = row["simulatorAppearance"]?.stringValue,
                           let shown = row["observedAppearance"]?.stringValue {
                            Text("Requested \(requested) · device \(simulator) · app \(shown)")
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let direction = row["requestedDirection"]?.stringValue,
                           let observed = row["observedDirection"]?.stringValue {
                            Text("Requested \(direction) · app \(observed)")
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text(row["audit"]?["summary"]?.stringValue ?? "").foregroundStyle(VolyTheme.dim)
                            .fixedSize(horizontal: false, vertical: true)
                        if let observed = row["observedAudit"]?["summary"]?.stringValue {
                            Text("Observed \(row["appearance"]?.stringValue ?? "theme") · \(observed)")
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let notes = row["notes"]?.arrayValue?.compactMap(\.stringValue), !notes.isEmpty {
                            Text(notes.joined(separator: "\n")).font(VolyTheme.small)
                                .foregroundStyle(VolyTheme.warning).fixedSize(horizontal: false, vertical: true)
                        }
                        if row["app"]?.stringValue == session.state.activePeerID {
                            HStack {
                                Button("Rerun") { replay(row, report: false) }
                                Button("Report") { replay(row, report: true) }
                                    .disabled(row["observedAudit"] != nil)
                                    .help("Rerun this variant with a masked screenshot before restoring settings")
                            }.buttonStyle(VolyTextButtonStyle()).disabled(model.busy != nil)
                        }
                    }
                    .frame(width: 164, alignment: .leading)
                    .padding(8).background(VolyTheme.field, in: RoundedRectangle(cornerRadius: 7))
                }
            }.padding(.bottom, 4)
        }
    }

    private func replay(_ row: JSONValue, report: Bool) {
        var args = model.lastPlan.filter { ["config", "rtl"].contains($0.key) }
        if model.lastPlan["languages"] != nil, let language = row["language"] { args["languages"] = [language] }
        for (name, array) in [("appearance", "appearances"), ("size", "sizes"), ("contrast", "contrast")] {
            if let value = row["requested"]?[name] { args[array] = [value] }
        }
        args["issue_report"] = .bool(report)
        run("run_ui_matrix", "Rechecking the selected condition…", args)
    }

    private var export: some View {
        VolySection("Measurable screenshot") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Toggle("Mask text", isOn: $maskText)
                    Toggle("Selection only", isOn: $selectedOnly).disabled(selected == nil)
                    Spacer()
                    Button("Capture") {
                        var args: [String: JSONValue] = ["mask_text": .bool(maskText)]
                        if selectedOnly { args["view"] = selected }
                        if !extraMasks.isEmpty {
                            let ids = extraMasks.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                            args["mask_ids"] = .array(ids.map { Int64($0).map(JSONValue.int) ?? .null })
                        }
                        run("smart_screenshot", "Capturing…", args)
                    }.disabled(selectedOnly && selected == nil)
                }
                VolyTextField("Extra masked view IDs, separated by commas", text: $extraMasks)
                Text("Open the offline HTML to measure distances. Review photos and custom drawing before sharing.")
                    .foregroundStyle(VolyTheme.dim)
            }.volyCard()
        }
    }

    @ViewBuilder private func output(_ result: MCPToolResult) -> some View {
        VolySection("Result") {
            VStack(alignment: .leading, spacing: 8) {
                ScrollView {
                    Text(result.text).font(VolyTheme.code(11)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 135)
                if let samples = result.structuredContent?["samples"]?.arrayValue, samples.count > 1 {
                    timeline(samples)
                }
                if let rows = result.structuredContent?["results"]?.arrayValue {
                    if let verified = result.structuredContent?["uiRestorationVerified"]?.boolValue,
                       result.structuredContent?["settingsRestored"] == true {
                        let complete = verified && result.structuredContent?["restored"] == true
                        Text(complete ? "Settings and visible content restored" : "Settings restored · check visible content")
                            .foregroundStyle(complete ? VolyTheme.ok : VolyTheme.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    matrixResults(rows, result)
                }
                HStack {
                    if let html = result.structuredContent?["html"]?.stringValue {
                        Button("Save and review…") { save(html) }
                    }
                    Button("Copy result") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(result.text, forType: .string)
                    }
                    Button("Clear") { model.resetResult() }
                }
            }.volyCard()
        }
    }

    private func timeline(_ samples: [JSONValue]) -> some View {
        let i = min(Int(model.index), samples.count - 1)
        let positions = samples.map { $0["visible"]?["y"]?.doubleValue ?? 0 }
        let minY = positions.min() ?? 0
        let range = max(1, (positions.max() ?? 0) - minY)
        return VStack(alignment: .leading) {
            Text("Vertical position · \(samples[i]["ms"]?.intValue ?? 0) ms").foregroundStyle(VolyTheme.dim)
            GeometryReader { geometry in
                Path { path in
                    for (n, y) in positions.enumerated() {
                        let point = CGPoint(x: geometry.size.width * Double(n) / Double(samples.count - 1),
                                            y: geometry.size.height * (y - minY) / range)
                        if n == 0 { path.move(to: point) } else { path.addLine(to: point) }
                    }
                }.stroke(VolyTheme.selection, lineWidth: 2)
                Rectangle().fill(VolyTheme.measurement).frame(width: 1)
                    .offset(x: geometry.size.width * Double(i) / Double(samples.count - 1))
            }.frame(height: 52)
            Slider(value: $model.index, in: 0...Double(samples.count - 1), step: 1).accessibilityLabel("Frame")
            ForEach(["visible", "frame", "parent"], id: \.self) { key in
                if let frame = samples[i][key] {
                    let values = ["x","y","width","height"].compactMap { frame[$0]?.doubleValue }.map { ScreenDescriptionFormatter.number($0) }
                    Text(key + "   " + values.joined(separator: "  ")).font(VolyTheme.code(11))
                }
            }
        }
    }

    private func run(_ tool: String, _ title: String, _ args: [String: JSONValue] = [:]) {
        guard let peer = session.state.activePeerID, model.busy == nil else { return }
        if tool == "run_ui_matrix" { model.lastPlan = args }
        model.busy = title
        model.owner = peer
        model.resetResult()
        Task {
            defer { model.busy = nil }
            guard session.state.activePeerID == peer else { return }
            do {
                let result = try await session.runInspectorTool(tool, args)
                model.result = result
                if let key = result.structuredContent?["snapshot"]?.stringValue {
                    model.snapshot = key
                    model.baseline = String(result.text.prefix(while: { $0 != "\n" }))
                }
            } catch {
                model.error = (error as? InspectorError)?.humanDescription ?? error.localizedDescription
            }
        }
    }

    private func save(_ html: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.html]
        panel.nameFieldStringValue = "Voly.html"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try Data(html.utf8).write(to: url, options: .atomic)
            NSWorkspace.shared.open(url)
        } catch { model.error = error.localizedDescription }
    }
}

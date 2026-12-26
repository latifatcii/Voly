import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VolyHost
import VolyModels
import VolyProtocol

@Observable @MainActor
final class LabPanelState {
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

    private var translations: some View {
        VolySection("Language checks") {
            VStack(alignment: .leading, spacing: 8) {
                let options = session.state.localization?.available ?? []
                let others = session.connections.peers.filter { $0.id != session.state.activePeerID }
                if !others.isEmpty {
                    Menu("Include other running apps (\(extraApps.count) selected)") {
                        ForEach(others, id: \.id) { peer in
                            Toggle("\(peer.displayName) · \(peer.id)", isOn: Binding(get: { extraApps.contains(peer.id) }, set: { on in
                                if on { extraApps.insert(peer.id) } else { extraApps.remove(peer.id) }
                            }))
                        }
                        Button("Only this app") { extraApps.removeAll() }
                    }
                }
                HStack {
                    Menu(languages.isEmpty ? "All languages (\(options.count))" : "\(languages.count) languages") {
                        Button("All languages") { languages.removeAll() }
                        ForEach(options, id: \.code) { entry in
                            Toggle(entry.displayName, isOn: Binding(get: { languages.contains(entry.code) }, set: { on in
                                if on { languages.insert(entry.code) } else { languages.remove(entry.code) }
                            }))
                        }
                    }
                    Toggle("Force RTL", isOn: $rtl)
                    Button("Run checks") {
                        var args: [String: JSONValue] = ["rtl": .bool(rtl), "screenshots": true]
                        if !languages.isEmpty { args["languages"] = .array(languages.sorted().map(JSONValue.string)) }
                        if !extraApps.isEmpty { args["additional_apps"] = .array(extraApps.sorted().map(JSONValue.string)) }
                        run("test_localizations", "Testing and restoring languages…", args)
                    }.disabled(options.isEmpty || (languages.isEmpty ? options.count : languages.count) > 24)
                }
                Text("Tests up to 24 language and device pairs with unmasked previews, then restores the original settings. Android may recreate the screen.")
                    .foregroundStyle(VolyTheme.dim)
            }.volyCard()
        }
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
                    let images = result.content.compactMap { entry -> NSImage? in
                        guard case .image(let base64, _) = entry, let data = Data(base64Encoded: base64) else { return nil }
                        return NSImage(data: data)
                    }
                    ScrollView(.horizontal) {
                        HStack {
                            ForEach(images.indices, id: \.self) { i in
                                VStack {
                                    Image(nsImage: images[i]).resizable().scaledToFit().frame(height: 190)
                                    if i < rows.count { Text([rows[i]["device"]?.stringValue, rows[i]["language"]?.stringValue].compactMap { $0 }.joined(separator: " · ")) }
                                }
                            }
                        }
                    }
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

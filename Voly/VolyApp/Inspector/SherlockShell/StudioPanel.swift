import SwiftUI
import AppKit
import UniformTypeIdentifiers
import VolyHost
import VolyModels
import VolyProtocol

enum StudioPage: String, CaseIterable {
    case performance = "Vitals", console = "Console", design = "Design", report = "Report", agents = "Agents"
}

struct StudioPanel: View {
    @Bindable var session: InspectorSession
    @Binding var page: StudioPage
    @State private var message = ""
    @State private var samples: [JSONValue] = []
    @State private var filter = ""
    @State private var logs: [String] = []
    @State private var live = true
    @State private var note = ""
    @State private var masks = ""
    @State private var setup = 0
    @State private var reference: Data?
    @State private var filename = ""
    @State private var images: [NSImage] = []
    @State private var mode = "Overlay"
    @State private var opacity = 0.45
    @State private var tolerance = 16
    @State private var grid = false
    @State private var skipTop = 0
    @State private var skipBottom = 0
    @State private var link: Int64?
    @State private var busy = false
    @State private var summary = ""
    @State private var applyChecks = true

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Diagnostics Studio").font(VolyTheme.title)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                if page == .performance || page == .console {
                    Toggle("Live", isOn: $live).toggleStyle(.switch)
                    Button { Task { await sample() } } label: { Image(systemName: "arrow.clockwise") }.help("Refresh")
                }
            }
            Picker("Tool", selection: $page) {
                ForEach(StudioPage.allCases, id: \.self) { Text($0.rawValue) }
            }.pickerStyle(.segmented).labelsHidden()
            if !message.isEmpty { Text(message).foregroundStyle(VolyTheme.warning).textSelection(.enabled).font(VolyTheme.small).lineLimit(6).help(message) }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    switch page {
                    case .performance: counters
                    case .console: console
                    case .design: design
                    case .report: report
                    case .agents: agents
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(10).controlSize(.small).buttonStyle(VolyTextButtonStyle())
            .onChange(of: page) { _, _ in message = "" }
            .task(id: "\(page.rawValue)-\(live)-\(filter)") {
                #if DEBUG
                if UIPreviewRenderer.active {
                    for n in 0..<48 {
                        let t = Double(n)
                        let busy = (n == 12 || n == 34)
                        let sample: JSONValue = [
                            "cpu": .double(busy ? 72 : 10 + 6 * sin(t * 2) + 4 * cos(t / 2)),
                            "memory_mb": .double(58 + t * 0.7 + 3 * sin(t / 2)),
                            "fps": .double(busy ? 42 : 59 + cos(t * 3)),
                            "hang_ms": .double(busy ? 88 : 17 + 1.5 * sin(t))
                        ]
                        samples.append(sample)
                    }
                    return
                }
                #endif
                guard live, page == .performance || page == .console else { return }
                if page == .console { try? await Task.sleep(for: .milliseconds(300)) }
                while !Task.isCancelled {
                    await sample()
                    do { try await Task.sleep(for: .seconds(page == .console ? 4 : 1)) } catch { return }
                }
            }
    }

    private var counters: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Selected process · last \(samples.count) samples").foregroundStyle(VolyTheme.dim)
            chart("CPU", "cpu", "%", VolyTheme.selection)
            chart("Memory", "memory_mb", "MB", .purple)
            chart("Frames", "fps", "fps", VolyTheme.ok)
            chart("Longest frame gap", "hang_ms", "ms", VolyTheme.warning)
            Text("Indicative samples. CPU can exceed 100% across cores. Frame timing comes from the agent’s display callbacks. A gap alone does not prove a hang.")
                .font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
            Button("Reset chart") { samples.removeAll() }
        }
    }

    private func chart(_ label: String, _ key: String, _ unit: String, _ color: Color) -> some View {
        let points = samples.compactMap { $0[key]?.doubleValue }
        let peak = max(1, points.max() ?? 0)
        return VStack(spacing: 8) {
            HStack {
                Text(label).font(VolyTheme.title)
                Spacer()
                Text(points.last.map { String(format: "%.1f ", $0) + unit } ?? "—").font(VolyTheme.code(13)).foregroundStyle(color)
            }
            Canvas { context, size in
                var path = Path()
                for (i, value) in points.enumerated() {
                    let point = CGPoint(x: size.width * CGFloat(i) / CGFloat(max(1,points.count - 1)),
                                        y: size.height - 2 - (size.height - 4) * value / peak)
                    if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 1.8, lineJoin: .round))
            }.frame(height: 47).background(color.opacity(0.045), in: RoundedRectangle(cornerRadius: 5))
        }.volyCard()
    }

    private var console: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Filter recent process logs…", text: $filter).volyField()
            Text("Up to 100 recent lines · sensitive patterns filtered. Check for private data before sharing.")
                .font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
            if logs.isEmpty { Text("No matching messages").foregroundStyle(VolyTheme.dim).padding(.vertical) }
            ForEach(Array(logs.reversed().enumerated()), id: \.offset) { _, line in
                Text(line).font(VolyTheme.code(10.5)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(line.localizedCaseInsensitiveContains("error") ? VolyTheme.danger : VolyTheme.text)
                Divider()
            }
        }
    }

    private func sample() async {
        guard !busy, page == .performance || page == .console else { return }
        let current = page
        do {
            let result = try await session.runInspectorTool(current == .performance ? "performance_sample" : "app_console",
                                                              current == .performance ? [:] : ["filter": .string(filter)])
            guard !Task.isCancelled, current == page, let data = result.structuredContent else { return }
            message = ""
            if current == .performance {
                if data["warming_up"] != true { samples = Array((samples + [data]).suffix(60)) }
            } else { logs = data["lines"]?.arrayValue?.compactMap(\.stringValue) ?? [] }
        } catch { if !Task.isCancelled, current == page { message = diagnosticMessage(error) } }
    }

    private var design: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Button("Choose PNG…") { chooseReference() }
                Text(filename.isEmpty ? "Same aspect · ≤4 MiB" : filename).lineLimit(1).truncationMode(.middle).foregroundStyle(VolyTheme.dim)
                Spacer()
                Button("Compare") { compare() }.disabled(reference == nil || busy)
            }
            VStack(spacing: 6) {
                Stepper("Channel tolerance  \(tolerance) / 255", value: $tolerance, in: 0...255)
                HStack {
                    Stepper("Skip top \(skipTop)%", value: $skipTop, in: 0...45)
                    Stepper("Bottom \(skipBottom)%", value: $skipBottom, in: 0...45)
                }
            }.volyCard()
            if !summary.isEmpty { Text(summary).font(VolyTheme.code()).foregroundStyle(VolyTheme.selection) }
            if let link {
                Button("Inspect first changed area · #\(link)") { Task { await session.select(ObjectID(link)) } }
                    .help("Select the view nearest the first changed pixel in a fresh layout sample")
            }
            if images.count == 2, let reference, let target = NSImage(data: reference) {
                Picker("Layer", selection: $mode) {
                    ForEach(["Overlay","Difference","App","Reference"], id: \.self) { Text($0) }
                }.labelsHidden().pickerStyle(.segmented)
                HStack {
                    Toggle("Grid", isOn: $grid)
                    if mode == "Overlay" {
                        Slider(value: $opacity, in: 0...1)
                        Text("\(Int(opacity*100))%").font(VolyTheme.code())
                    }
                }
                Image(nsImage: mode == "Difference" ? images[0] : (mode == "Reference" ? target : images[1]))
                    .resizable().scaledToFit().frame(maxHeight: 440)
                    .overlay {
                        if mode == "Overlay" { Image(nsImage: target).resizable().scaledToFit().opacity(opacity) }
                        if grid {
                            Canvas { ctx, size in
                                var path = Path()
                                for x in stride(from: CGFloat.zero, to: size.width, by: 16) {
                                    path.move(to: CGPoint(x: x, y: 0)); path.addLine(to: CGPoint(x: x, y: size.height))
                                }
                                for y in stride(from: CGFloat.zero, to: size.height, by: 16) {
                                    path.move(to: CGPoint(x: 0, y: y)); path.addLine(to: CGPoint(x: size.width, y: y))
                                }
                                ctx.stroke(path, with: .color(.cyan.opacity(0.6)), lineWidth: 0.7)
                            }
                        }
                    }.frame(maxWidth: .infinity)
            } else {
                Label("Choose a reference and compare it with a fresh app image. Differences appear in pink. Exclude moving areas at the top or bottom.", systemImage: "square.on.square")
                    .foregroundStyle(VolyTheme.dim).volyCard()
            }
        }
    }

    private func chooseReference() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.png]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
            guard bytes.count <= 4_194_304 else { message = "Choose a PNG up to 4 MiB."; return }
            reference = bytes; filename = url.lastPathComponent; images = []; summary = ""; link = nil; message = ""
        } catch { message = diagnosticMessage(error) }
    }

    private func compare() {
        guard let reference else { return }
        busy = true; message = ""; images = []; link = nil; summary = ""
        Task {
            defer { busy = false }
            do {
                let result = try await session.runInspectorTool("design_diff", [
                    "png": .string(reference.base64EncodedString()), "tolerance": .int(Int64(tolerance)),
                    "skip_top": .int(Int64(skipTop)), "skip_bottom": .int(Int64(skipBottom)), "include_capture": true
                ])
                guard self.reference == reference else { return }
                summary = result.text; link = result.structuredContent?["view"]?.intValue
                images = result.content.compactMap {
                    guard case .image(let raw, _) = $0, let data = Data(base64Encoded: raw) else { return nil }
                    return NSImage(data: data)
                }
            } catch { message = diagnosticMessage(error) }
        }
    }

    private var saved: JSONValue? {
        guard let bundle = session.state.agent?.bundleIdentifier,
              let data = UserDefaults.standard.data(forKey: "voly.audit." + (session.isActiveAgentAndroid ? "android." : "ios.") + bundle)
        else { return nil }
        return try? JSONValue.parse(data)
    }

    private var report: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Local issue report", systemImage: "doc.text.image").font(VolyTheme.title)
            Text("Review the screenshot and notes before sharing. Voly masks detected text fields and labels. Photos and custom drawing may remain visible.")
                .foregroundStyle(VolyTheme.dim)
            Text("Steps to reproduce and expected result").font(VolyTheme.title)
            TextEditor(text: $note).font(VolyTheme.body).scrollContentBackground(.hidden).frame(height: 125).volyField()
            TextField("Extra view IDs to mask, comma-separated", text: $masks).volyField()
            if saved != nil { Toggle("Include saved screen checks", isOn: $applyChecks) }
            Button("Save masked HTML…") { export() }.disabled(busy)
        }.volyCard()
    }

    private func export() {
        var args: [String: JSONValue] = ["steps": .string(note)]
        if applyChecks { args["config"] = saved }
        if !masks.isEmpty {
            let parts = masks.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            let ids = parts.compactMap(Int64.init)
            guard !ids.isEmpty, ids.count == parts.count else { message = "Check every mask ID."; return }
            args["mask_ids"] = .array(ids.map(JSONValue.int))
        }
        let panel = NSSavePanel(); panel.allowedContentTypes = [.html]; panel.nameFieldStringValue = "Voly issue.html"
        guard panel.runModal() == .OK, let path = panel.url else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let result = try await session.runInspectorTool("create_issue_report", args)
                guard let html = result.structuredContent?["html"]?.stringValue else { message = "No report returned."; return }
                try html.write(to: path, atomically: true, encoding: .utf8); message = result.text
                NSWorkspace.shared.activateFileViewerSelecting([path])
            } catch { message = diagnosticMessage(error) }
        }
    }

    private var agents: some View {
        let service = session.agentAccess
        let commands = [MCPRelay.codexSetupCommand, MCPRelay.claudeCodeSetupCommand, MCPRelay.genericConfiguration]
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                VolyChip(text: service.isEnabled ? "Enabled" : "Access off", color: service.isEnabled ? VolyTheme.ok : VolyTheme.warning)
                Spacer()
                Button("Check tool list") { checkToolList() }.disabled(busy)
            }
            if let error = service.listenError { Text(error).foregroundStyle(VolyTheme.danger) }
            VStack(alignment: .leading, spacing: 7) {
                Text("Agent permissions").font(VolyTheme.title)
                permissionRow(.inspect, label: "Inspect apps")
                permissionRow(.edit, label: "Change the app")
                permissionRow(.preferences, label: "Preference values")
                if !service.isEnabled {
                    Text("Inspection is off. All agent access is blocked. Saved choices apply when you enable inspection.")
                        .font(VolyTheme.small).foregroundStyle(VolyTheme.warning)
                } else if service.temporaryWriteTarget != nil {
                    Text("Temporary edits are enabled for the current process only.")
                        .font(VolyTheme.small).foregroundStyle(VolyTheme.warning)
                }
                Divider().padding(.vertical, 2)
                Text("Diagnostics").font(VolyTheme.title)
                ForEach(MCPPermission.diagnostics, id: \.self) { permission in
                    permissionRow(permission, label: permission.title)
                }
                Text("Always Allow survives updates. Allow Until Quit ends when Voly closes or you turn off inspection.")
                    .font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
                    .fixedSize(horizontal: false, vertical: true).padding(.top, 3)
            }.volyCard()
            VStack(alignment: .leading, spacing: 8) {
                Picker("Setup", selection: $setup) { Text("Codex").tag(0); Text("Claude Code").tag(1); Text("JSON").tag(2) }.labelsHidden().pickerStyle(.segmented)
                Text(commands[setup]).font(VolyTheme.code()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Button("Copy configuration") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(commands[setup], forType: .string) }
            }.volyCard()
            Text("Agent activity · \(service.toolCallCount) calls").font(VolyTheme.title)
            ForEach(Array(service.recentCalls.enumerated()), id: \.offset) { _, call in
                HStack { Text(call.name).font(VolyTheme.code()); Spacer(); Text(call.date, style: .time).foregroundStyle(VolyTheme.dim) }
            }
        }
    }

    private func permissionRow(_ permission: MCPPermission, label: String) -> some View {
        let service = session.agentAccess
        let mode = Binding(
            get: { service.mode(for: permission) },
            set: { service.setMode($0, for: permission) }
        )
        return HStack(spacing: 8) {
            Text(label).foregroundStyle(permission == .inspect || service.isEnabled ? VolyTheme.text : VolyTheme.dim)
            Spacer(minLength: 0)
            Picker(label, selection: mode) {
                ForEach(MCPPermissionMode.allCases, id: \.self) { choice in
                    Text(choice.title).tag(choice)
                }
            }.labelsHidden().pickerStyle(.menu).frame(width: 136)
                .accessibilityLabel(label).accessibilityHint(permission.help)
        }.help(permission.help)
    }

    private func checkToolList() {
        busy = true
        Task {
            defer { busy = false }
            do {
                let response = try await Task.detached {
                    try MCPSocketClient.roundTrip(Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8), path: MCPEndpoint.socketPath, timeout: 3)
                }.value
                let reply = try JSONValue.parse(response)
                guard let tools = reply["result"]?["tools"]?.arrayValue else {
                    message = "The MCP server did not return a tool list."
                    return
                }
                message = "Voly \(MCPRelay.appVersion) offers \(tools.count) tools. If your client shows fewer, check the executable below and reconnect the server."
            } catch { message = diagnosticMessage(error) }
        }
    }
}

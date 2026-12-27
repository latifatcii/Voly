import SwiftUI
import AppKit
import UniformTypeIdentifiers
import VolyHost
import VolyModels
import VolyProtocol

enum NetworkPage: String, CaseIterable { case requests = "Requests", insights = "Insights", simulate = "Simulate" }

struct NetworkPanel: View {
    @Bindable var session: InspectorSession
    @Binding var page: NetworkPage
    @State private var data: JSONValue = [:]
    @State private var history = NetworkTraceWindow()
    @State private var refreshing = false
    @State private var selection: Int64?
    @State private var filter = ""
    @State private var message = ""
    @State private var warning = ""
    @State private var running = false
    @State private var confirm = false
    @State private var exportHost: String?
    @State private var rule = MockForm()
    @State private var contract: JSONValue?
    @State private var search = ""
    @State private var checks: JSONValue?
    private var paused: Bool { data["paused"]?.boolValue == true }
    private var events: [JSONValue] { filter.isEmpty ? history.events : history.events.filter { NetworkAnalysis.matches($0, query: filter) } }

    var body: some View {
        VStack(spacing: 9) {
            HStack {
                Circle().fill(paused || !warning.isEmpty ? VolyTheme.warning : VolyTheme.ok).frame(width: 7, height: 7)
                Text(paused ? "Paused" : "Network").font(VolyTheme.title)
                Spacer()
                Button("Capture launch") { confirm = true }.help("Restart this app and inspect its first requests")
                Button { run("trace_pause", ["paused": .bool(!paused)]) } label: {
                    Image(systemName: paused ? "play.fill" : "pause.fill")
                }.help(paused ? "Resume recording" : "Pause recording")
                Button { selection = nil; run("trace_clear") } label: { Image(systemName: "trash") }.help("Clear captured events")
            }.disabled(running || session.state.activePeerID == nil)
            Picker("Network", selection: $page) {
                ForEach(NetworkPage.allCases, id: \.self) { Text($0.rawValue) }
            }.labelsHidden().pickerStyle(.segmented)
            if let host = data["curl_host"]?.stringValue {
                HStack {
                    Image(systemName: "timer").foregroundStyle(VolyTheme.warning)
                    Text("cURL · \(host) · \(data["curl_seconds"]?.intValue ?? 0)s").lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Stop & erase") { run("curl_capture", ["enabled": false]) }.disabled(running)
                }.font(VolyTheme.small)
            }
            if !warning.isEmpty { notice(warning, VolyTheme.warning) }
            if history.missed > 0 || history.evicted > 0 {
                notice("\(history.missed) expired before retrieval · \(history.evicted) older events removed from this panel.", VolyTheme.warning)
            }
            if !message.isEmpty {
                HStack(alignment: .top) {
                    notice(message, VolyTheme.text)
                    Button { message = "" } label: { Image(systemName: "xmark") }
                }
            }
            if data["mock"]?.objectValue != nil || data["offline"] == true || (data["delay_ms"]?.intValue ?? 0) > 0 {
                activeRule
            }
            if page == .simulate { simulation }
            else {
                searchField
                if page == .requests { requestList } else { insights }
            }
            if let text = data["coverage"]?.stringValue {
                Text(text).font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
                    .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10).buttonStyle(VolyTextButtonStyle()).controlSize(.small)
        .confirmationDialog("Restart the selected debug app? Its current state may be lost.", isPresented: $confirm) {
            Button("Restart and capture", role: .destructive) { run("capture_launch") }
        }
        .alert("Capture requests for \(exportHost ?? "")?", isPresented: Binding(
            get: { exportHost != nil }, set: { if !$0 { exportHost = nil } }
        ), presenting: exportHost) { host in
            Button("Capture for 60s") {
                run("curl_capture", ["enabled": true, "host": .string(host), "ttl_seconds": 60])
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Repeat the action to capture up to 20 new requests. URLs, headers and JSON or form data stay in app memory for 60 seconds. Known secrets are filtered. Other personal data may remain. Starting a new capture erases the previous one.")
        }
        .task {
            #if DEBUG
            if UIPreviewRenderer.active {
                let routes = ["/v1/catalog", "/v1/basket", "/v1/offers", "/v1/stock", "/v1/orders"]
                var sample: [JSONValue] = []
                for i in 1...30 {
                    let ms = [23, 175, 98, 59, 870, 1470, 250, 76, 41, 205][i % 10]
                    let row: JSONValue = ["id": .int(Int64(i)), "method": i % 6 == 0 ? "POST" : "GET",
                        "host": "api.shop.example", "path": .string(routes[(i - 1) % 5]),
                        "status": i % 10 == 0 ? 503 : 200, "mocked": .bool(i == 30),
                        "duration_ms": .int(Int64(ms)), "bytes": .int(Int64(i * 500)),
                        "shape": "{\"details\":{\"retry\":\"boolean\"},\"message\":\"string\"}"]
                    sample.append(row)
                }
                data = ["events": .array(sample), "inspect_json": true, "coverage": "Example session · HTTP tasks via URLSession. JSON keys only."]
                history.consume(data)
                selection = 30
                rule.fill(sample[29])
                rule.status = 503
                rule.body = "{\n  \"message\": \"Try again later\"\n}"
                rule.view = "orders.retry"
                return
            }
            #endif
            while !Task.isCancelled {
                if !running { await refresh() }
                do { try await Task.sleep(for: .seconds(paused ? 3 : 1)) } catch { return }
            }
        }
    }

    private func notice(_ text: String, _ color: Color) -> some View {
        Text(text).foregroundStyle(color).font(VolyTheme.small).lineLimit(4)
            .textSelection(.enabled).help(text).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var searchField: some View {
        VStack(spacing: 6) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(VolyTheme.dim)
                TextField("Filter by host, path, method:POST…", text: $filter).textFieldStyle(.plain)
                if !filter.isEmpty { Button { filter = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain) }
            }.volyField()
            HStack(spacing: 6) {
                quick("Errors", "status:>=400")
                quick("Slow", "slow:>500ms")
                quick("Mocked", "mocked:true")
                if let enabled = data["inspect_json"]?.boolValue {
                    Toggle("JSON", isOn: Binding(get: { enabled }, set: { active in
                        run("trace_pause", ["paused": .bool(paused), "inspect_json": .bool(active)])
                    })).help("Record keys and types from supported JSON responses. Values are omitted.").disabled(running)
                }
                Spacer()
                Text("\(events.count) shown").font(VolyTheme.small).foregroundStyle(VolyTheme.dim)

            }
        }
    }

    private func quick(_ title: String, _ value: String) -> some View {
        Button(title) { filter = filter == value ? "" : value }.foregroundStyle(filter == value ? VolyTheme.selection : VolyTheme.dim)
    }

    private var requestList: some View {
        VStack(spacing: 5) {
            HStack(spacing: 7) {
                Text("VERB").frame(width: 44, alignment: .leading)
                Text("ENDPOINT").frame(maxWidth: .infinity, alignment: .leading)
                Text("HTTP").frame(width: 36)
                Text("TIME").frame(width: 56, alignment: .trailing)
                Text("SIZE").frame(width: 54, alignment: .trailing)
            }.font(VolyTheme.code(10)).foregroundStyle(VolyTheme.dim).padding(.horizontal, 7)
            ScrollView {
                LazyVStack(spacing: 1) {
                    if events.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "arrow.up.arrow.down.circle").font(.system(size: 28))
                            Text(filter.isEmpty ? "Waiting for a request" : "No matching requests").font(VolyTheme.title)
                            Text(filter.isEmpty ? "Use your app or restart it with Capture launch." : "Clear or change the filter.")
                        }.foregroundStyle(VolyTheme.dim).padding(.top, 38)
                    }
                    ForEach(Array(events.reversed()), id: \.self) { event in
                        let id = event["id"]?.intValue
                        Button {
                            selection = selection == id ? nil : id
                            search = ""; contract = nil; message = ""
                        } label: { row(event).contentShape(Rectangle()) }
                            .buttonStyle(.plain)
                            .background(selection == id ? VolyTheme.selection.opacity(0.22) : VolyTheme.card,
                                        in: RoundedRectangle(cornerRadius: 5))
                    }
                }
            }
            if let selected = events.first(where: { $0["id"]?.intValue == selection }) {
                ScrollView { details(selected) }.frame(minHeight: 125, maxHeight: 255).volyCard()
            }
        }
    }

    private func row(_ event: JSONValue) -> some View {
        let code = event["status"]?.intValue ?? 0
        let color = code >= 400 || code == 0 ? VolyTheme.danger : (code >= 300 ? VolyTheme.warning : VolyTheme.ok)
        let ms = Int(event["duration_ms"]?.doubleValue ?? 0)
        return HStack(spacing: 7) {
            Text(event["method"]?.stringValue ?? "—").foregroundStyle(event["mocked"] == true ? VolyTheme.warning : VolyTheme.selection)
                .frame(width: 44, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(event["path"]?.stringValue ?? "/").truncationMode(.middle)
                Text(event["host"]?.stringValue ?? "").font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Text(code == 0 ? "ERR" : "\(code)").foregroundStyle(color).frame(width: 36)
            Text(ms > 999 ? String(format: "%.1fs", Double(ms)/1000) : "\(ms)ms")
                .foregroundStyle(ms > 500 ? VolyTheme.warning : VolyTheme.text).frame(width: 56, alignment: .trailing)
            Text(ByteCountFormatter.string(fromByteCount: event["bytes"]?.intValue ?? 0, countStyle: .file).replacingOccurrences(of: " bytes", with: " B"))
                .frame(width: 54, alignment: .trailing)
        }.font(VolyTheme.code(10.5)).lineLimit(1).padding(7).help(NetworkAnalysis.route(event))
    }

    private func details(_ event: JSONValue) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if let ms = event["time_ms"]?.doubleValue { Text(Date(timeIntervalSince1970: ms/1000), style: .time).foregroundStyle(VolyTheme.dim) }
                if event["mocked"] == true { VolyChip(text: "MOCK", color: VolyTheme.warning) }
                Spacer()
                Button("Copy route") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(NetworkAnalysis.route(event), forType: .string) }
                Button("Simulate…") { rule.fill(event); page = .simulate }
                Button { selection = nil } label: { Image(systemName: "xmark") }
            }
            Text(NetworkAnalysis.route(event)).font(VolyTheme.code()).textSelection(.enabled)
            if let host = event["host"]?.stringValue, let id = event["id"] {
                HStack(spacing: 8) {
                    if data["curl_ids"]?.arrayValue?.contains(id) == true {
                        Button("Copy cURL") { run("export_curl", ["id": id]) }
                        Text("Review before sharing. May include private data.").foregroundStyle(VolyTheme.warning)
                    } else if data["curl_host"]?.stringValue == host {
                        Text("Repeat the action and select the new request to copy cURL.").foregroundStyle(VolyTheme.dim)
                    } else {
                        Button("Capture cURL…") { exportHost = host }.disabled(paused)
                        Text(paused ? "Resume recording first." : "New requests to this host only").foregroundStyle(VolyTheme.dim)
                    }
                }.font(VolyTheme.small).disabled(running)
            }
            if let error = event["error"]?.stringValue { Text(error).foregroundStyle(VolyTheme.danger) }
            if let raw = event["shape"], let id = event["id"] {
                HStack {
                    Text("JSON structure").font(VolyTheme.title)
                    Spacer()
                    ForEach(["save","compare","remove"], id: \.self) { action in
                        Button(action.capitalized) { run("response_contract", ["id": id, "action": .string(action)]) }.disabled(running)
                    }
                }
                TextField("Find a field…", text: $search).volyField()
                if contract?["matches"] == false, let baseline = contract?["expected"] {
                    Text("Saved structure").foregroundStyle(VolyTheme.warning)
                    StructureTree(value: baseline, search: search)
                    Text("Current structure").foregroundStyle(VolyTheme.selection)
                }
                StructureTree(value: raw, search: search)
            } else { notice("No JSON structure for this response. Raw values are never displayed.", VolyTheme.dim) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var insights: some View {
        let stats = NetworkAnalysis.summarize(events)
        let bins = stats["histogram"]?.arrayValue?.compactMap(\.intValue) ?? []
        let peak = max(1, bins.max() ?? 0)
        let labels = ["<100", "100–300", "300–1k", "1k–3k", "3k+"]
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    metric("Failed", "\(stats["failed"]?.intValue ?? 0)", VolyTheme.danger)
                    metric("Median", latency(stats["p50_ms"]), VolyTheme.text)
                    metric("P95", latency(stats["p95_ms"]), VolyTheme.warning)
                }
                VStack(alignment: .leading, spacing: 12) {
                    Text("Response time · ms").font(VolyTheme.title)
                    HStack(alignment: .bottom, spacing: 7) {
                        ForEach(bins.indices, id: \.self) { i in
                            VStack(spacing: 5) {
                                Text("\(bins[i])").font(VolyTheme.code())
                                RoundedRectangle(cornerRadius: 3).fill(i < 3 ? VolyTheme.selection : VolyTheme.warning)
                                    .frame(height: 2 + 80 * CGFloat(bins[i]) / CGFloat(peak))
                                Text(labels[i]).font(VolyTheme.code(10)).foregroundStyle(VolyTheme.dim)
                            }.frame(maxWidth: .infinity)
                        }
                    }
                    if events.count < 20 { notice("Small sample. Use more requests before drawing conclusions.", VolyTheme.warning) }
                }.volyCard()
                Text("Repeated routes").font(VolyTheme.title)
                notice("Grouped by method, host and path. Parameters and request bodies are omitted.", VolyTheme.dim)
                ForEach(stats["repeated"]?.arrayValue ?? [], id: \.self) { row in
                    Button {
                        filter = row["route"]?.stringValue ?? ""; page = .requests
                    } label: {
                        HStack {
                            Text(row["route"]?.stringValue ?? "").lineLimit(2).font(VolyTheme.code())
                            Spacer()
                            VolyChip(text: "×\(row["count"]?.intValue ?? 0)", color: VolyTheme.selection)
                        }.volyCard()
                    }.buttonStyle(.plain)
                }
            }
        }
    }

    private func latency(_ value: JSONValue?) -> String {
        if let n = value?.doubleValue { return "\(Int(n)) ms" }
        return "—"
    }

    private func metric(_ title: String, _ value: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
            Text(value).font(.system(size: 16, weight: .medium, design: .monospaced)).foregroundStyle(color)
        }.frame(maxWidth: .infinity, alignment: .leading).volyCard()
    }

    private var activeRule: some View {
        VStack(alignment: .leading) {
            if let mock = data["mock"], mock.objectValue != nil {
                HStack {
                    Text("\(NetworkAnalysis.route(mock)) · \(mock["hits"]?.intValue ?? 0) hits").lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Remove") { run("mock_clear") }
                }
            }
            if data["offline"] == true || (data["delay_ms"]?.intValue ?? 0) > 0 {
                HStack {
                    Text(data["offline"] == true ? "Offline simulation" : "+\(data["delay_ms"]?.intValue ?? 0) ms latency")
                    Spacer()
                    Button("Restore") { run("throttle", ["offline": false, "delay_ms": 0]) }
                }
            }
        }.foregroundStyle(VolyTheme.warning).disabled(running).volyCard(padding: 7)
    }

    private var simulation: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Response rule").font(VolyTheme.title)
                        Spacer()
                        Button("Open…") { file(save: false) }
                        Button("Save…") { file(save: true) }
                    }
                    HStack {
                        Picker("Method", selection: $rule.method) {
                            ForEach(["GET","POST","PUT","PATCH","DELETE","HEAD","OPTIONS"], id: \.self) { Text($0) }
                        }.labelsHidden().frame(width: 94)
                        TextField("api.example.com", text: $rule.host).volyField()
                    }
                    TextField("/orders", text: $rule.path).volyField()
                    HStack {
                        TextField("Status", value: $rule.status, format: .number).volyField().frame(width: 54)
                        Button("500") { rule.status = 500; rule.body = "{}"; rule.timeout = false }
                        Button("Empty list") { rule.status = 200; rule.body = "[]"; rule.timeout = false }
                        Toggle("Timeout", isOn: $rule.timeout)
                    }
                    TextEditor(text: $rule.body).font(VolyTheme.code()).scrollContentBackground(.hidden).frame(height: 66).volyField()
                    Stepper("Delay  \(rule.delay) ms", value: $rule.delay, in: 0...10000, step: 250)
                    HStack {
                        Toggle("Once", isOn: $rule.once)
                        Spacer()
                        Stepper("Expire in \(rule.ttl)s", value: $rule.ttl, in: 5...300, step: 5)
                    }
                    Text("\(rule.method) \(rule.host)\(rule.path) → \(rule.timeout ? "timeout" : String(rule.status))")
                        .font(VolyTheme.code()).foregroundStyle(VolyTheme.selection)
                    Button("Apply response") { run("mock_set", rule.arguments) }.disabled(!rule.ready)
                    notice("Exact path, all query strings. Only supported transports can be simulated. The next request may reach the server.", VolyTheme.dim)
                }.volyCard()
                VStack(alignment: .leading, spacing: 8) {
                    Text("Verify the UI after a single hit").font(VolyTheme.title)
                    TextField("Expected accessibility ID", text: $rule.view).volyField()
                    TextField("Expected text in that element (optional)", text: $rule.expectedText).volyField()
                    TextField("Optional deep link", text: $rule.url).volyField()
                    HStack {
                        Button(checks == nil ? "Load checks…" : "Remove checks") {
                            if checks != nil { checks = nil } else { file(save: false, config: true) }
                        }
                        Spacer()
                        Button("Run scenario") {
                            var args = rule.arguments
                            args["accessibility_id"] = .string(rule.view); args["url"] = .string(rule.url)
                            args["config"] = checks
                            args["expected_text"] = .string(rule.expectedText)
                            run("run_scenario", args)
                        }.disabled(!rule.ready || rule.view.isEmpty)
                    }
                    notice("Without a link, trigger the request in the app within 10s. The rule is removed after verification.", VolyTheme.dim)
                }.volyCard()
                VStack(alignment: .leading, spacing: 8) {
                    Text("All supported requests · \(rule.ttl)s").font(VolyTheme.title)
                    HStack {
                        Button("Offline") { run("throttle", ["offline": true, "ttl_seconds": .int(Int64(rule.ttl))]) }
                        ForEach([300, 1000, 3000], id: \.self) { n in
                            Button("+\(n) ms") { run("throttle", ["delay_ms": .int(Int64(n)), "ttl_seconds": .int(Int64(rule.ttl))]) }
                        }
                    }
                }.volyCard()
            }.disabled(running)
        }
    }

    private func file(save: Bool, config: Bool = false) {
        do {
            if save {
                let panel = NSSavePanel(); panel.allowedContentTypes = [.json]; panel.nameFieldStringValue = "Scenario.json"
                if panel.runModal() == .OK, let url = panel.url { try JSONEncoder().encode(rule).write(to: url, options: .atomic) }
            } else {
                let panel = NSOpenPanel(); panel.allowedContentTypes = [.json]
                if panel.runModal() == .OK, let url = panel.url {
                    let bytes = try Data(contentsOf: url)
                    if config { checks = try JSONValue.parse(bytes) }
                    else { rule = try JSONDecoder().decode(MockForm.self, from: bytes); checks = nil }
                }
            }
        } catch { message = error.localizedDescription }
    }

    private func run(_ action: String, _ args: [String: JSONValue] = [:]) {
        guard !running else { return }
        let peer = session.state.activePeerID
        running = true; message = action == "run_scenario" ? "Waiting for the simulated response and visible element…" : ""
        Task {
            defer { running = false }
            do {
                let result = try await session.runInspectorTool(action, args)
                if action == "export_curl", let command = result.structuredContent?["command"]?.stringValue {
                    guard peer == session.state.activePeerID, args["id"]?.intValue == selection else { return }
                    NSPasteboard.general.clearContents()
                    if NSPasteboard.general.setString(command, forType: .string) {
                        message = result.structuredContent?["redacted"] == true
                            ? "Copied cURL with sensitive fields filtered. Review before sharing."
                            : "Copied cURL. Review before sharing."
                    } else { message = "Could not copy the command." }
                }
                if action == "response_contract" { contract = result.structuredContent }
                if ["run_scenario","response_contract","capture_launch"].contains(action) { message = result.text }
                if action != "capture_launch" { await refresh() }
            } catch { message = diagnosticMessage(error) }
        }
    }

    private func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            for _ in 0..<5 {
                let cursor = history.cursor
                let result = try await session.runInspectorTool("trace_read", ["after": .int(cursor), "limit": 200])
                guard !Task.isCancelled, let page = result.structuredContent else { return }
                history.consume(page)
                if page["inspect_json"] == false { contract = nil }
                data = page; warning = ""
                if history.cursor <= cursor || (page["events"]?.arrayValue?.count ?? 0) < 200 { break }
            }
        } catch {
            if !Task.isCancelled { warning = diagnosticMessage(error) }
        }
    }
}

func diagnosticMessage(_ error: Error) -> String {
    (error as? InspectorError)?.humanDescription ?? error.localizedDescription
}

private struct MockForm: Codable {
    var method = "GET", host = "", path = "/", body = "{}", url = "", view = "", expectedText = ""
    var status = 500, delay = 0, ttl = 60
    var timeout = false, once = true
    var ready: Bool { !host.isEmpty && path.hasPrefix("/") && !path.contains("…") && !path.contains(":id") }
    mutating func fill(_ event: JSONValue) {
        method = event["method"]?.stringValue ?? "GET"
        host = event["host"]?.stringValue ?? ""; path = event["path"]?.stringValue ?? "/"
    }
    var arguments: [String: JSONValue] {
        ["method": .string(method), "host": .string(host), "path": .string(path), "body": .string(body),
         "status": .int(Int64(status)), "delay_ms": .int(Int64(delay)), "ttl_seconds": .int(Int64(ttl)),
         "timeout": .bool(timeout), "once": .bool(once)]
    }
}

private struct StructureTree: View {
    let value: JSONValue
    let search: String
    private var parsed: JSONValue {
        if let text = value.stringValue, let json = try? JSONValue.parse(Data(text.utf8)) { return json }
        return value
    }
    var body: some View {
        let tree = parsed
        let fields = tree.objectValue ?? Dictionary(uniqueKeysWithValues: (tree.arrayValue ?? []).enumerated().map { ("[\($0.offset)]", $0.element) })
        VStack(alignment: .leading, spacing: 5) {
            if fields.isEmpty {
                Text(String(decoding: tree.encoded(), as: UTF8.self)).font(VolyTheme.code()).foregroundStyle(VolyTheme.ok)
            }
            ForEach(fields.keys.sorted(), id: \.self) { key in
                if let child = fields[key], search.isEmpty || key.localizedCaseInsensitiveContains(search) || String(decoding: child.encoded(), as: UTF8.self).localizedCaseInsensitiveContains(search) {
                    if child.objectValue != nil || child.arrayValue != nil {
                        DisclosureGroup(key) { AnyView(StructureTree(value: child, search: search)) }
                    } else {
                        HStack { Text(key); Spacer(); Text(child.stringValue ?? "—").foregroundStyle(VolyTheme.ok) }
                    }
                }
            }
        }.font(VolyTheme.code()).textSelection(.enabled)
    }
}

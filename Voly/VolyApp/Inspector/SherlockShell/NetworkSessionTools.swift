import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VolyHost
import VolyModels

extension MCPSessionBridge {
    func confirmNetworkRepeat(_ preview: String, for app: MCPApp) async throws {
        guard NSApp.modalWindow == nil else { throw InspectorError.unavailable("Finish reviewing the current dialog first.") }
        let alert = NSAlert()
        alert.messageText = "Send one request from this Mac?"
        alert.informativeText = "Source: \(app.name). This may change real server data. Check the destination and contents. No saved credentials, cookies or redirects. Voly uses URLSession to send the request shown below."
        // The cURL preview can include a multi-megabyte JSON draft. Reuse
        // the same paged viewer as the inspector to avoid blocking the alert.
        let body = NetworkBodyView(raw: preview).frame(width: 530, height: 240)
        let previewView = NSHostingView(rootView: body)
        previewView.frame = NSRect(x: 0, y: 0, width: 530, height: 240)
        alert.accessoryView = previewView
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Send Once")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else {
            throw InspectorError.unavailable("Cancelled. No request was sent.")
        }
    }
}

struct NetworkRepeatButton: View {
    let session: InspectorSession
    let id: Int64
    let draft: [String: JSONValue]
    @State private var operation: Task<Void, Never>?
    @State private var result: String?
    @State private var title = ""
    @State private var resultHeaders: String?
    @State private var showHeaders = false

    var body: some View {
        Button(operation != nil ? "Sending…" : "Repeat…") {
            let source = session.state.activePeerID
            operation = Task {
                defer { if !Task.isCancelled { operation = nil } }
                guard !Task.isCancelled, source == session.state.activePeerID else { return }
                do {
                    var input = draft
                    input["id"] = .int(id)
                    let reply = try await session.runInspectorTool("network_repeat", input)
                    guard !Task.isCancelled, source == session.state.activePeerID else { return }
                    title = reply.text
                    let response = reply.structuredContent?["response"] ?? .null
                    resultHeaders = String(decoding: (response["headers"] ?? [:]).encoded(), as: UTF8.self)
                    showHeaders = false
                    result = response["body"]?.stringValue ?? response["omitted"]?.stringValue ?? "Empty response."
                    if response["redacted"] == true { title += " · Filtered" }
                } catch {
                    guard !Task.isCancelled, source == session.state.activePeerID else { return }
                    title = "Repeat"
                    resultHeaders = nil
                    result = error.localizedDescription
                }
            }
        }
        .disabled(operation != nil)
        .onDisappear { reset() }
        .onChange(of: id) { reset() }
        .help("Review the edited request before sending it once from this Mac")
        .popover(isPresented: .init(get: { result != nil }, set: { if !$0 { result = nil; resultHeaders = nil } })) {
            VStack(alignment: .leading, spacing: 12) {
                Text(title).font(.headline)
                if let resultHeaders {
                    Picker("Response", selection: $showHeaders) {
                        Text("Body").tag(false)
                        Text("Headers").tag(true)
                    }.pickerStyle(.segmented).labelsHidden()
                    NetworkBodyView(raw: showHeaders ? resultHeaders : result ?? "").id(showHeaders)
                } else {
                    Text(result ?? "").foregroundStyle(.secondary).textSelection(.enabled)
                }
            }.padding().frame(width: 520, height: 390)
        }
    }

    private func reset() {
        operation?.cancel()
        operation = nil
        result = nil
        resultHeaders = nil
        title = ""
    }
}

struct NetworkSessionTools: View {
    let session: InspectorSession
    let events: [JSONValue]
    @Binding var selection: Int64?
    @Binding var filter: NetworkFilter
    let visible: [JSONValue]
    let openSearch: () -> Void
    let inspectJSON: Binding<Bool>?
    let captureHost: String?
    let detailIDs: Set<Int64>
    @State private var compareID: Int64?
    @State private var color = ""
    @State private var input = ""
    @State private var noteID: Int64?
    @State private var result = ""
    @State private var title = ""
    @State private var imported: [JSONValue] = []
    @State private var operation: Task<Void, Never>?
    @State private var pendingDetails: Set<Int64>?
    private var busy: Bool { operation != nil }
    @State private var panel: Panel?

    private enum Panel: String, Identifiable {
        case note, output, timeline, archive
        var id: String { rawValue }
    }

    private var row: JSONValue? { events.first { $0["id"]?.intValue == selection } }

    var body: some View {
        Menu {
            Button("Find in requests and responses…", systemImage: "text.magnifyingglass", action: openSearch)
            if let inspectJSON {
                Toggle("Record JSON schema", isOn: inspectJSON)
                    .help("Capture keys and types on supported callbacks")
            }
            Button("Waterfall…", systemImage: "chart.bar.xaxis") { panel = .timeline }.disabled(visible.isEmpty)
            if let id = selection, let row {
                Divider()
                Button(row["marked"] == true ? "Edit bookmark…" : "Bookmark & comment…", systemImage: "star") {
                    noteID = id; input = row["note"]?.stringValue ?? ""; color = row["color"]?.stringValue ?? ""; panel = .note
                }
                if row["marked"] == true { Button("Remove bookmark") { mark(id, false) } }
                if let host = row["host"]?.stringValue {
                    Button("Focus on " + host) { filter = NetworkFilter(rules: [.init(field: .host, op: .equals, value: host)]) }
                    Button("Hide " + host) { filter.query = filter.query.isEmpty ? "-host:" + host : filter.query.components(separatedBy: "|").map { $0 + " -host:" + host }.joined(separator: " | ") }
                }
                Button("Select #\(id) for comparison", systemImage: "square.on.square") { compareID = id }
                if let other = compareID, other != id {
                    Button("Compare #\(other) with #\(id)…") { compare(other, id, false) }
                    Button("Compare including captured details…") { compare(other, id, true) }
                        .disabled(!detailIDs.contains(other) || !detailIDs.contains(id))
                }
            }
            Divider()
            Button("Show bookmarks", systemImage: "star.fill") { filter = NetworkFilter(flags:["marked"]) }
            Button("Show failed requests") { filter = NetworkFilter(flags:["failed"]) }
            Button("Show responses over 1 MiB") { filter = NetworkFilter(query:"bytes:>1mb") }
            Divider()
            Button("Export visible summaries as HAR…", systemImage: "square.and.arrow.up") { save(false) }.disabled(visible.isEmpty)
            Button("Export HAR with captured details…") { save(true) }.disabled(visible.isEmpty)
            Button("Open HAR for offline review…", systemImage: "folder") { openArchive() }
        } label: {
            Image(systemName: busy ? "hourglass" : "ellipsis.circle")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().disabled(busy)
        .help("Bookmark, compare, waterfall, schema and HAR")
        .onChange(of: captureHost) { clearPrivateResults() }
        .onChange(of: detailIDs) { old, new in
            if !old.isSubset(of: new) { clearPrivateResults(removed: old.subtracting(new)) }
        }
        .onDisappear {
            cancelOperation()
            panel = nil
            result = ""
            imported = []
            input = ""
        }
        .onChange(of: panel) { if panel == nil { result = ""; imported = []; input = "" } }
        .popover(item: $panel) { kind in
            VStack(alignment: .leading, spacing: 10) {
                switch kind {
                case .note:
                    Text("Bookmark #\(noteID ?? 0)").font(.headline)
                    Picker("Color", selection: $color) {
                        Text("Default").tag("")
                        ForEach(NetworkAnalysis.colors, id: \.self) { value in
                            Text(value.capitalized).tag(value)
                        }
                    }.fixedSize()
                    TextField("Comment visible to agents with network access", text: $input)
                        .textFieldStyle(.roundedBorder)
                    HStack {
                        Text("Session only · omit private data").foregroundStyle(.secondary)
                        Spacer()
                        Button("Save") {
                            if let noteID { mark(noteID, true) }
                        }.disabled(input.utf8.count > 512 || busy).keyboardShortcut(.defaultAction)
                    }
                case .output:
                    Text(title).font(.headline)
                    NetworkBodyView(raw: result).frame(height: 360)
                case .timeline: NetworkWaterfall(events: visible) { id in select(id) }
                case .archive: NetworkHARReader(entries: imported)
                }
            }.padding().frame(width: kind == .note ? 380 : 590)
        }
    }

    private func cancelOperation() {
        operation?.cancel()
        operation = nil
        pendingDetails = nil
    }

    private func clearPrivateResults(removed: Set<Int64>? = nil) {
        // A new request may evict an unrelated ID from the capture ring.
        // Invalidate only operations that borrowed a disappearing exchange.
        if let pendingDetails, removed?.isDisjoint(with: pendingDetails) != true {
            cancelOperation()
        }
        if panel == .output { panel = nil }
        result = ""
    }

    private func select(_ id: Int64) {
        if !visible.contains(where: { $0["id"]?.intValue == id }) { filter = NetworkFilter() }
        selection = id
        panel = nil
    }

    private func mark(_ id: Int64, _ enabled: Bool) {
        var fields: [String: JSONValue] = ["id": .int(id), "marked": .bool(enabled), "note": .string(input)]
        if enabled && !color.isEmpty { fields["color"] = .string(color) }
        perform {
            _ = try await session.runInspectorTool("trace_mark", fields)
            try Task.checkCancellation()
            panel = nil
        }
    }

    private func compare(_ a: Int64, _ b: Int64, _ details: Bool) {
        if !details, let left = events.first(where: { $0["id"] == .int(a) }),
           let right = events.first(where: { $0["id"] == .int(b) }) {
            // The panel keeps older summaries after they roll out of the agent's ring.
            let diff = NetworkArchive.compare(NetworkArchive.summary(left), NetworkArchive.summary(right))
            title = "#\(a) → #\(b)   ·   \(diff["differences"]?.arrayValue?.count ?? 0) differences"
            result = String(decoding: diff.encoded(), as: UTF8.self)
            panel = .output
            return
        }
        perform(requiring: details ? [a, b] : nil) {
            let reply = try await session.runInspectorTool("network_compare",
                ["id": .int(a), "other_id": .int(b), "include_details": .bool(details)])
            try Task.checkCancellation()
            title = "#\(a) → #\(b)   ·   " + reply.text
            let comparison = reply.structuredContent ?? .null
            let text = await Task.detached(priority: .userInitiated) {
                String(decoding: comparison.encoded(), as: UTF8.self)
            }.value
            try Task.checkCancellation()
            result = text
            panel = .output
        }
    }

    private func perform(requiring ids: Set<Int64>? = nil, _ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        let source = session.state.activePeerID
        pendingDetails = ids
        operation = Task {
            defer {
                // A cancelled task may finish after another operation has begun.
                if !Task.isCancelled { operation = nil; pendingDetails = nil }
            }
            guard !Task.isCancelled, source == session.state.activePeerID else { return }
            do { try await action() }
            catch {
                guard !Task.isCancelled, source == session.state.activePeerID else { return }
                title = "Network"; result = error.localizedDescription; panel = .output
            }
        }
    }

    private func save(_ detailed: Bool) {
        guard let source = session.state.activePeerID else { return }
        let rows = visible
        guard !rows.isEmpty else { return }
        let save = NSSavePanel()
        save.nameFieldStringValue = "Voly.har"
        save.message = detailed ? "Filtered headers, URLs and bodies may contain personal data. This file persists after capture expires." : "Export visible summaries and bookmark comments."
        guard save.runModal() == .OK, let url = save.url, source == session.state.activePeerID else { return }
        let selectedIDs = detailed ? Set(rows.compactMap { $0["id"]?.intValue }) : nil
        perform(requiring: selectedIDs) {
            try await NetworkHARFile.save(rows, detailed: detailed, source: source, session: session, to: url)
        }
    }

    private func openArchive() {
        let open = NSOpenPanel()
        open.allowedContentTypes = [UTType(filenameExtension: "har") ?? .json, .json]
        guard open.runModal() == .OK, let url = open.url else { return }
        perform {
            let entries = try await Task.detached(priority: .userInitiated) {
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                return try NetworkHARFile.entries(file.read(upToCount: NetworkHARFile.maxBytes + 1) ?? Data())
            }.value
            try Task.checkCancellation()
            imported = entries
            panel = .archive
        }
    }
}

nonisolated enum NetworkHARFile {
    static let maxBytes = 32 * 1024 * 1024

    static func encode(_ rows: [JSONValue], details: [Int64: JSONValue]) throws -> Data {
        let data = NetworkArchive.har(rows, details: details).encoded()
        guard data.count <= maxBytes else {
            throw InspectorError.unavailable("HAR exceeds 32 MiB. Narrow the visible selection before exporting.")
        }
        guard NetworkFields.withinJSONBudget(data) else {
            throw InspectorError.unavailable(NetworkJSONCheck.complexity + " Narrow the export filter.")
        }
        return data
    }

    @MainActor
    static func save(_ rows: [JSONValue], detailed: Bool, source: String, session: InspectorSession, to url: URL) async throws {
        func checkPeer() throws {
            try Task.checkCancellation()
            guard source == session.state.activePeerID else { throw InspectorError.unavailable("The selected app changed.") }
        }
        func activeCapture() async throws -> (id: String?, ids: Set<Int64>) {
            try checkPeer()
            let page = try await session.runInspectorTool("trace_read", ["limit": 1])
            try checkPeer()
            guard let data = page.structuredContent, data["paused"] != true, data["details_enabled"] != false,
                  let ids = data["details_ids"]?.arrayValue else {
                throw InspectorError.unavailable("Capture ended. Review the current capture before exporting.")
            }
            let floor = data["cleared_through"]?.intValue ?? 0
            return (data["capture_id"]?.stringValue, Set(ids.compactMap(\.intValue).filter { $0 > floor }))
        }

        try checkPeer()
        var details: [Int64: JSONValue] = [:]
        var captureID: String?
        if detailed {
            let active = try await activeCapture()
            captureID = active.id
            for row in rows {
                guard let id = row["id"]?.intValue, active.ids.contains(id) else { continue }
                let reply = try await session.runInspectorTool("network_details", ["id": .int(id)])
                try checkPeer()
                guard let exchange = reply.structuredContent, exchange["id"] == .int(id) else {
                    throw InspectorError.unavailable("The selected exchange is no longer available.")
                }
                details[id] = exchange
            }
            guard !details.isEmpty else { throw InspectorError.unavailable("No active captures in this selection.") }
        }
        let archive = try await Task.detached(priority: .userInitiated) { [details] in
            try encode(rows, details: details)
        }.value
        // Encoding can outlast a capture. Never rely on the panel's last poll
        // or write a partial archive if one of the borrowed exchanges expired.
        if detailed {
            let live = try await activeCapture()
            guard live.id == captureID, Set(details.keys).isSubset(of: live.ids) else {
                throw InspectorError.unavailable("Capture ended or an exchange was evicted. Review the current capture.")
            }
        }
        try checkPeer()
        let writer = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            try archive.write(to: url, options: .atomic)
        }
        try await withTaskCancellationHandler { try await writer.value } onCancel: { writer.cancel() }
    }

    static func entries(_ data: Data) throws -> [JSONValue] {
        guard data.count <= maxBytes else { throw InspectorError.unavailable("Choose a HAR up to 32 MiB.") }
        guard NetworkFields.withinJSONBudget(data) else { throw InspectorError.unavailable(NetworkJSONCheck.complexity) }
        guard let entries = try JSONValue.parse(data)["log"]?["entries"]?.arrayValue,
              entries.count <= 5000, !entries.isEmpty else {
            throw InspectorError.unavailable("Choose a HAR with 1–5,000 entries, up to 32 MiB.")
        }
        return entries
    }
}

struct NetworkHARReader: View {
    let entries: [JSONValue]
    @State private var selected: Int? = 0
    @State private var display: String?
    @State private var query = ""
    var body: some View {
        Text("Offline HAR · \(entries.count) entries").font(.headline)
        TextField("Filter by URL", text: $query).textFieldStyle(.roundedBorder)
        List(selection: $selected) {
            ForEach(entries.indices, id: \.self) { index in
                let item = entries[index]
                let address = item["request"]?["url"]?.stringValue ?? ""
                if query.isEmpty || address.localizedCaseInsensitiveContains(query) {
                    let method = item["request"]?["method"]?.stringValue ?? ""
                    let status = item["response"]?["status"]?.intValue ?? 0
                    Text("\(status)   \(method)   \(address)").font(.system(.caption, design: .monospaced)).lineLimit(1).tag(index)
                }
            }
        }.frame(height: 138)
        if let selected, entries.indices.contains(selected) {
            Group {
                if let display { NetworkBodyView(raw: display) }
                else { ProgressView() }
            }.id(selected).frame(height: 260)
                .task(id: selected) {
                    display = nil
                    let entry = entries[selected]
                    let text = await Task.detached(priority: .userInitiated) {
                        String(decoding: entry.encoded(), as: UTF8.self)
                    }.value
                    if !Task.isCancelled { display = text }
                }
        }
    }
}

private struct NetworkWaterfall: View {
    let events: [JSONValue]
    let select: (Int64) -> Void

    var body: some View {
        let sorted = events.sorted { ($0["time_ms"]?.doubleValue ?? 0) < ($1["time_ms"]?.doubleValue ?? 0) }
        let start = sorted.first?["time_ms"]?.doubleValue ?? 0
        let end = sorted.map { ($0["time_ms"]?.doubleValue ?? 0) + ($0["duration_ms"]?.doubleValue ?? 0) }.max() ?? start
        let span = max(1, end - start)
        Text("Waterfall · \(Int(span)) ms").font(.headline)
        Text("Start time and total duration · select a request to inspect").foregroundStyle(.secondary)
        ScrollView {
            LazyVStack(spacing: 6) {
                ForEach(sorted, id: \.self) { row in
                    let duration = row["duration_ms"]?.doubleValue ?? 0
                    let offset = (row["time_ms"]?.doubleValue ?? 0) - start
                    Button {
                        if let id = row["id"]?.intValue { select(id) }
                    } label: {
                        HStack {
                            Text(NetworkAnalysis.route(row)).lineLimit(1).truncationMode(.middle)
                                .frame(width: 225, alignment: .leading)
                            GeometryReader { geo in
                                Capsule().fill(NetworkAnalysis.matches(row, query: "failed:true") ? Color.red : .accentColor)
                                    .frame(width: max(3, geo.size.width * duration / span), height: 8)
                                    .offset(x: geo.size.width * offset / span, y: 4)
                            }.frame(height: 16)
                            Text("\(Int(duration)) ms").monospacedDigit().frame(width: 72, alignment: .trailing)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).help(NetworkTiming.breakdown(row) ?? NetworkAnalysis.route(row))
                }
            }
        }.frame(height: 330)
    }
}

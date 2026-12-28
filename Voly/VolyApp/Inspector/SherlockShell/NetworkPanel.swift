import SwiftUI
import AppKit
import UniformTypeIdentifiers
import VolyHost
import VolyModels
import VolyProtocol

enum NetworkPage: String, CaseIterable { case requests = "Requests", insights = "Insights", simulate = "Simulate" }

#if DEBUG
/// Only the offline fixture renderer selects these states.
enum NetworkPreview: String, CaseIterable {
    case request = "network-request"
    case requestHeaders = "network-request-headers"
    case query = "network-query"
    case graphQL = "network-graphql"
    case edit = "network-edit"
    case response = "network-response"
    case responseHeaders = "network-response-headers"
    case fields = "simulation-fields"
    case filters = "network-filters"
    case find = "network-find"
    case found = "network-jump"
    case saved = "network-saved"

    static var current: Self? {
        guard UIPreviewRenderer.active, let name = UIPreviewRenderer.variant else { return nil }
        return Self(rawValue: name)
    }
}
#endif

struct NetworkPanel: View {
    @Bindable var session: InspectorSession
    @Binding var page: NetworkPage
    @State private var data: JSONValue = [:]
    @State private var history = NetworkTraceWindow()
    @State private var panelRows: [JSONValue] = []
    @State private var refreshing = false
    @State private var selection: Int64?
    @State private var filter = NetworkFilter()
    @State private var find = NetworkFindState()
    @State private var library = NetworkFilterLibrary.shared
    @State private var lastSelection: Int64?
    @State private var sort: SortKey = .id
    @State private var ascending = false
    private enum SortKey: String { case id, method, path, status, duration_ms, bytes }
    @State private var message = ""
    @State private var warning = ""
    @State private var running = false
    @State private var confirm = false
    @State private var captureSheet = false
    @State private var host = ""
    @State private var details = true
    @State private var duration = 60
    @State private var capacity = 64
    @State private var perHost = 64
    @State private var limitKiB = 1024
    @State private var memoryMiB = 16
    @State private var pinIDs = Set<Int64>()
    @State private var evictedIDs = Set<Int64>()
    @State private var expiredIDs = Set<Int64>()
    private struct DraftValidation: Equatable {
        var generation: Int
        var limit: Int
        var body: String
    }
    @State private var draftGeneration = 0
    @State private var bodyIssue: String?
    @State private var validated: String?
    @State private var missingBody: String?
    @State private var fileWork: Task<Void, Never>?
    @State private var workingFile = false
    @State private var deadline: ContinuousClock.Instant?
    @State private var detailIDs = Set<Int64>()
    @State private var pendingIDs = Set<Int64>()
    @State private var derivedRuleID: Int64?
    @State private var sourceRoute: MockRoute?
    @State private var expanded = false
    @State private var revision = 0
    @State private var rule = MockForm()
    @State private var showOperation = false
    @State private var contract: JSONValue?
    @State private var checks: JSONValue?
    private var paused: Bool { data["paused"]?.boolValue == true }
    private var events: [JSONValue] {
        if filter.isEmpty { return panelRows }
        return find.applied == filter ? find.filteredRows : []
    }

    private var orderedEvents: [JSONValue] {
        if sort == .id { return ascending ? events : Array(events.reversed()) }
        let key = sort.rawValue
        return events.sorted { lhs, rhs in
            let a = ascending ? lhs : rhs, b = ascending ? rhs : lhs
            if a[key] == b[key] { return (lhs["id"]?.intValue ?? 0) > (rhs["id"]?.intValue ?? 0) }
            if let x = a[key]?.doubleValue, let y = b[key]?.doubleValue { return x < y }
            return (a[key]?.stringValue ?? "") < (b[key]?.stringValue ?? "")
        }
    }

    private var evaluation: NetworkFindState.Input {
        .init(peer: session.state.activePeerID, cursor: history.cursor, marks: data["marks"],
              detailIDs: detailIDs, host: capturingDetails ? captureHost : nil,
              criteria: filter, search: find.requested, allRows: find.allRows,
              windowCount: panelRows.count, shapeEnabled: data["inspect_json"] == true, captureID: captureID)
    }

    private var selected: JSONValue? {
        guard let selection else { return nil }
        let source = find.requested != nil && find.allRows ? panelRows : events
        return source.first { $0["id"]?.intValue == selection }
    }
    private var captureID: String? { deadline == nil ? nil : data["capture_id"]?.stringValue }
    private var captureHost: String? { deadline == nil ? nil : data["curl_host"]?.stringValue }
    private var capturingDetails: Bool { captureHost != nil && data["details_enabled"] == true }
    private var modern: Bool { data["large_bodies"] == true }
    private var mockLimit: Int { modern ? 5 * 1024 * 1024 : 32 * 1024 }
    private var fieldLimit: Int { modern ? 64 : 20 }
    private var captureHosts: [String] {
        guard let captureHost else { return [] }
        return data["curl_hosts"]?.arrayValue?.compactMap(\.stringValue) ?? [captureHost]
    }

    private var mocks: [JSONValue] {
        if let rules = data["mocks"]?.arrayValue { return rules }
        if let mock = data["mock"], mock.objectValue != nil { return [mock] }
        return []
    }
    private var throttled: Bool { data["offline"] == true || (data["delay_ms"]?.intValue ?? 0) > 0 }

    var body: some View {
        VStack(spacing: 9) {
            HStack {
                Circle().fill(paused || !warning.isEmpty ? VolyTheme.warning : VolyTheme.ok).frame(width: 7, height: 7)
                Text(paused ? "Paused" : "Network").font(VolyTheme.title)
                Spacer()
                Button("Capture…") { openCapture() }
                    .disabled(paused)
                    .popover(isPresented: $captureSheet, arrowEdge: .bottom) { captureOptions }
                    .help("Choose exact hosts and capture limits")
                Button("Capture launch") { confirm = true }.help("Restart this app and inspect its first requests")
                Button { run("trace_pause", ["paused": .bool(!paused)]) } label: {
                    Image(systemName: paused ? "play.fill" : "pause.fill")
                }.help(paused ? "Resume recording" : "Pause recording")
                Button { selection = nil; run("trace_clear") } label: { Image(systemName: "trash") }.help("Clear captured events")
            }.disabled(running || session.state.activePeerID == nil)
            Picker("Network", selection: $page) {
                ForEach(NetworkPage.allCases, id: \.self) { Text($0.rawValue) }
            }.labelsHidden().pickerStyle(.segmented)
            if let host = captureHost {
                HStack {
                    Image(systemName: "timer").foregroundStyle(VolyTheme.warning)
                    Text("\(capturingDetails ? "Details" : "cURL") · \(captureHosts.count > 1 ? "\(captureHosts.count) hosts" : host)")
                        .lineLimit(1).truncationMode(.middle).help(captureHosts.joined(separator: "\n"))
                    Text("\(data["curl_seconds"]?.intValue ?? 0)s").monospacedDigit().fixedSize()
                    Spacer()
                    if !mocks.isEmpty && page != .simulate && !throttled { mockCount }
                    Button("Stop & erase") { run(capturingDetails ? "network_capture" : "curl_capture", ["enabled": false]) }.disabled(running)
                }.font(VolyTheme.small)
                if modern && capturingDetails {
                    HStack(spacing: 10) {
                        Text("\(detailIDs.count)/\(data["capacity"]?.intValue ?? 64) captured")
                            .help("Up to \(data["per_host_capacity"]?.intValue ?? 64) requests per host")
                        Label("\(pinIDs.count)", systemImage: "pin").help("Protected from capacity eviction until the capture ends")
                        Spacer()
                        let limit = data["body_limit_kib"]?.intValue ?? 1024
                        Text(limit % 1024 == 0 ? "\(limit / 1024) MiB/body" : "\(limit) KiB/body")
                        Text(String(format: "%.1f / %lld MiB", (data["retained_bytes"]?.doubleValue ?? 0) / 1048576,
                                    data["memory_mib"]?.intValue ?? 16))
                    }.font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
                    if let rejected = data["capture_rejected"]?.intValue, rejected > 0 {
                        notice("\(rejected) skipped · Check pins and capture limits.", VolyTheme.warning)
                    }
                }
            }
            if !warning.isEmpty { notice(warning, VolyTheme.warning) }
            if history.missed > 0 || history.evicted > 0 {
                let extra = panelRows.count - history.events.count
                notice("\(history.missed) \(history.missed == 1 ? "summary" : "summaries") missed · \(history.evicted) removed" +
                       (extra > 0 ? " · \(extra) recovered from capture" : ""), VolyTheme.warning)
            }
            if !message.isEmpty {
                HStack(alignment: .top) {
                    notice(message, VolyTheme.text)
                    Button { message = "" } label: { Image(systemName: "xmark") }
                }
            }
            if (!mocks.isEmpty && page != .simulate && captureHost == nil) || throttled {
                activeRule
            }
            if page == .simulate { simulation }
            else {
                searchField
                if page == .requests { requestList } else { insights }
            }
            if let text = data["coverage"]?.stringValue, page != .simulate {
                Text(text).font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
                    .frame(maxWidth: .infinity, alignment: .leading).lineLimit(1).help(text)
            }
        }
        .padding(10).buttonStyle(VolyTextButtonStyle()).controlSize(.small)
        .confirmationDialog("Restart the selected debug app? Its current state may be lost.", isPresented: $confirm) {
            Button("Restart and capture", role: .destructive) { run("capture_launch") }
        }
        .onChange(of: selection) {
            expanded = selection != nil && find.current?.eventID == selection
            contract = nil
            message = ""
            #if DEBUG
            if NetworkPreview.current != nil { expanded = true }
            #endif
        }
        .onDisappear { eraseDetails(); find.erase(); fileWork?.cancel(); workingFile = false }
        .onChange(of: find.requested) {
            find.resetSearch()
            if find.open { selection = nil }
        }
        .onChange(of: filter) {
            if find.open { selection = nil; find.resetSearch() }
        }
        .onChange(of: find.allRows) { selection = nil; find.resetSearch() }
        .onChange(of: page) { if page != .requests { closeFind() } }
        .task(id: evaluation) {
            let input = evaluation
            await find.evaluate(input, rows: panelRows, session: session)
            guard !Task.isCancelled, evaluation == input else { return }
            if selection != nil && selected == nil { selection = nil }
            if let direction = find.pendingMove {
                find.pendingMove = nil
                if !find.results.isEmpty { move(direction) }
            }
            #if DEBUG
            if NetworkPreview.current == .found, let hit = find.results.last { jump(hit) }
            #endif
        }
        .task(id: DraftValidation(generation: draftGeneration, limit: mockLimit, body: rule.body)) {
            let text = rule.body
            validated = nil
            bodyIssue = nil
            guard !text.isEmpty, text.utf8.count <= mockLimit else { return }
            try? await Task.sleep(for: .milliseconds(140))
            guard !Task.isCancelled else { return }
            let result = await Task.detached(priority: .userInitiated) {
                NetworkJSONCheck.problem(Data(text.utf8))
            }.value
            guard !Task.isCancelled, text == rule.body else { return }
            bodyIssue = result
            validated = text
        }
        .task(id: deadline) {
            guard let end = deadline else { return }
            do { try await Task.sleep(until: end, clock: .continuous) } catch { return }
            if end == deadline, !Task.isCancelled { eraseDetails() }
        }
        .task {
            #if DEBUG
            if UIPreviewRenderer.active {
                library = NetworkFilterLibrary(defaults: nil)
                let routes = ["/v1/catalog", "/v1/basket", "/v1/offers", "/v1/stock", "/v1/orders"]
                var sample: [JSONValue] = []
                for i in 1...30 {
                    let ms = [23, 175, 98, 59, 870, 1470, 250, 76, 41, 205][i % 10]
                    let row: JSONValue = ["id": .int(Int64(i)), "scheme":"https", "method": i % 6 == 0 ? "POST" : "GET",
                        "host": "api.shop.example", "path": .string(routes[(i - 1) % 5]),
                        "status": i % 10 == 0 ? 503 : 200, "mocked": .bool(i == 30), "marked": .bool(i == 29),
                        "duration_ms": .int(Int64(ms)), "bytes": .int(Int64(i == 30 ? 193 : i * 500)),
                        "shape": "{\"details\":{\"retry\":\"boolean\"},\"message\":\"string\"}"]
                    sample.append(row)
                }
                let fields = NetworkPreview.current == .fields || NetworkPreview.current == .graphQL
                data = ["events": .array(sample), "inspect_json": true, "advanced_matchers": true,
                        "coverage": "Example session · HTTP tasks via URLSession",
                        "details_enabled": true, "details_ids": [30], "curl_ids": [30],
                        "curl_host": "api.shop.example", "curl_seconds": 55,
                        "mocks": [
                            ["rule_id": "01", "method": "POST", "host": "api.shop.example", "path": fields ? "/graphql" : "/v1/orders",
                             "request_header_count": fields ? 1 : 0, "has_operation": .bool(fields),
                             "query_count": 1, "header_count": 1, "active": true, "status": 503, "hits": 4],
                            ["rule_id": "02", "method": "GET", "host": "api.shop.example", "path": "/v1/offers",
                             "active": true, "status": 200, "hits": 2]
                        ]]
                updateCapture(data)
                consume(data)
                if let variant = NetworkPreview.current, [.filters, .find, .found, .saved].contains(variant) {
                    try? library.replace([
                        .init(name: "Checkout", filter: .init(query: "orders", methods:["POST"])),
                        .init(name: "API errors", filter: .init(statuses:[4,5])),
                        .init(name: "Slow calls", filter: .init(flags:["slow"]))
                    ])
                    if variant == .filters {
                        filter = .init(rules:[
                            .init(field:.host,op:.endsWith,value:".shop.example"),
                            .init(field:.status,op:.greaterOrEqual,value:"400"),
                            .init(field:.responseBody,op:.contains,value:"retry", enabled:false)
                        ])
                    } else if variant == .saved {
                        filter = library.presets[1].filter
                    } else {
                        find.open = true
                        find.options.text = variant == .found ? "retry" : "store"
                    }
                } else { selection = 30 }
                rule.fill(sample[29])
                rule.query_params = NetworkFieldList(["store": "34"])
                rule.response_headers = NetworkFieldList(["Retry-After": "30"])
                rule.status = 503
                rule.body = "{\n  \"message\": \"Try again later\"\n}"
                rule.view = "orders.retry"
                if fields {
                    rule.path = "/graphql"
                    rule.request_headers = NetworkFieldList(["X-Store-Scope": "retail"])
                    rule.operation_name = "CreateOrder"
                    showOperation = true
                    rule.once = false
                    rule.delay = 250
                    rule.ttl = 120
                }
                return
            }
            #endif
            while !Task.isCancelled {
                if !running { await refresh() }
                do { try await Task.sleep(for: .seconds(paused ? 3 : 1)) } catch { return }
            }
        }
    }

    private func openCapture() {
        let candidate = selected?["host"]?.stringValue ?? ""
        var hosts = captureHosts
        if capturingDetails, modern {
            capacity = Int(data["capacity"]?.intValue ?? 64)
            perHost = Int(data["per_host_capacity"]?.intValue ?? Int64(capacity))
            limitKiB = Int(data["body_limit_kib"]?.intValue ?? 1024)
            memoryMiB = Int(data["memory_mib"]?.intValue ?? 16)
        }
        if !candidate.isEmpty && !hosts.contains(candidate) {
            if !modern { hosts = [] }
            hosts.append(candidate)
        }
        host = hosts.joined(separator: ", ")
        details = true
        if !modern { duration = min(duration, 300) }
        captureSheet = true
    }

    private var requestedHosts: [String] {
        var seen = Set<String>()
        return host.lowercased().components(separatedBy: CharacterSet(charactersIn: ",\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private func captureLimit(_ title: String, _ field: Binding<Int>, _ range: ClosedRange<Int>, unit: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            TextField(title, value: field, format: .number.grouping(.never))
                .volyField().frame(width: 58)
                .foregroundStyle(range.contains(field.wrappedValue) ? VolyTheme.text : VolyTheme.warning)
            Stepper(unit, value: field, in: range).frame(width: 82, alignment: .trailing)
        }
    }

    private var captureOptions: some View {
        let multi = modern && details
        let hosts = requestedHosts
        let valid = (1...(multi ? 8 : 1)).contains(hosts.count) && hosts.allSatisfy(MockForm.validHost)
        let validOptions = !multi || ((1...200).contains(capacity) && (1...5120).contains(limitKiB) &&
            (4...32).contains(memoryMiB) && (hosts.count < 2 || (perHost > 0 && perHost <= capacity)))
        return VStack(alignment: .leading, spacing: 9) {
            Text("Capture new requests").font(VolyTheme.title)
            TextField(multi ? "api.example.com, images.example.com" : "Exact host, e.g. api.example.com",
                      text: $host, axis: .vertical).lineLimit(1...5).volyField()
            Text(multi ? "Up to eight exact hosts, separated by commas. No wildcards." : "One exact host, without scheme or path.")
                .foregroundStyle(valid || host.isEmpty ? VolyTheme.dim : VolyTheme.warning)
            Picker("Include", selection: $details) {
                Text("Request & response").tag(true)
                Text("cURL only").tag(false)
            }.labelsHidden().pickerStyle(.segmented)
            HStack {
                Text("Duration")
                Spacer()
                TextField("Seconds", value: $duration, format: .number.grouping(.never))
                    .volyField().frame(width: 58)
                Stepper("seconds", value: $duration, in: 1...(multi ? 1800 : 300), step: 15)
            }
            if multi {
                Divider()
                captureLimit("Each body", $limitKiB, 1...5120, unit: "KiB")
                captureLimit("History", $capacity, 1...200, unit: "requests")
                    .onChange(of: capacity) { old, next in
                        guard (1...200).contains(next) else { return }
                        if perHost == old || perHost > next { perHost = next }
                    }
                if hosts.count > 1 {
                    captureLimit("Per host", $perHost, 1...min(200, max(1, capacity)), unit: "requests")
                }
                captureLimit("Memory budget", $memoryMiB, 4...32, unit: "MiB")
                Text("1–5120 KiB (5 MiB) per body · 1–200 requests · 4–32 MiB total. Per host must fit in history.")
                    .foregroundStyle(validOptions ? VolyTheme.dim : VolyTheme.warning)
                if validOptions && memoryMiB * 1024 <= limitKiB * 2 {
                    notice("Large exchanges may exceed the budget. Increase memory to keep both bodies.", VolyTheme.warning)
                }
            }
            let validTime = (1...(multi ? 1800 : 300)).contains(duration)
            if !validTime { notice("Choose 1–\(multi ? 1800 : 300) seconds.", VolyTheme.warning) }
            Text("Repeat the action to capture new traffic. Starting a capture erases existing details and pins. Known secrets are filtered. Personal data may remain.")
                .foregroundStyle(VolyTheme.warning)
            HStack {
                Spacer()
                Button("Cancel") { captureSheet = false }
                Button("Start capture") {
                    var fields: [String: JSONValue] = ["enabled": true, "ttl_seconds": .int(Int64(duration))]
                    if multi {
                        fields["hosts"] = .array(hosts.map(JSONValue.string))
                        fields["capacity"] = .int(Int64(capacity))
                        fields["per_host_capacity"] = .int(Int64(hosts.count == 1 ? capacity : min(capacity, perHost)))
                        fields["body_limit_kib"] = .int(Int64(limitKiB))
                        fields["memory_mib"] = .int(Int64(memoryMiB))
                    } else { fields["host"] = .string(hosts.first ?? "") }
                    captureSheet = false
                    run(details ? "network_capture" : "curl_capture", fields)
                }.disabled(!valid || !validOptions || !validTime || running || paused)
            }
        }.font(VolyTheme.small).fixedSize(horizontal: false, vertical: true).padding(12).frame(width: 344)
    }

    private func consume(_ page: JSONValue) {
        history.consume(page)
        panelRows = history.panelEvents(page, retained: detailIDs)
    }

    private func eraseDetails() {
        if panelRows.count != history.events.count {
            panelRows = history.events
            find.erase()
        }
        if !detailIDs.isEmpty { find.trim([]) }
        detailIDs.removeAll()
        pendingIDs.removeAll()
        pinIDs.removeAll()
        deadline = nil
        if derivedRuleID != nil {
            resetRule()
            message = "Captured draft cleared. The capture has ended."
        }
    }

    private func updateCapture(_ snapshot: JSONValue) {
        evictedIDs = Set(snapshot["evicted_ids"]?.arrayValue?.compactMap(\.intValue) ?? [])
        expiredIDs = Set(snapshot["expired_ids"]?.arrayValue?.compactMap(\.intValue) ?? [])
        guard snapshot["paused"] != true, let name = snapshot["curl_host"]?.stringValue,
              let seconds = snapshot["curl_seconds"]?.intValue, seconds > 0 else {
            eraseDetails()
            return
        }
        // An MCP client can restart the same allowlist between two polls.
        // A fresh capture has its own deadline, drafts and retained IDs.
        if name != captureHost || captureID != snapshot["capture_id"]?.stringValue { eraseDetails() }
        pendingIDs = snapshot["details_enabled"] == true
            ? Set(snapshot["pending_ids"]?.arrayValue?.compactMap(\.intValue) ?? []) : []
        pinIDs = Set(snapshot["pinned_ids"]?.arrayValue?.compactMap(\.intValue) ?? [])
        let expiry = ContinuousClock.now.advanced(by: .seconds(min(seconds, 1800)))
        deadline = min(deadline ?? expiry, expiry)
        detailIDs = snapshot["details_enabled"] == true
            ? Set(snapshot["details_ids"]?.arrayValue?.compactMap(\.intValue) ?? []) : []
        find.trim(detailIDs)
        if let id = derivedRuleID, !detailIDs.contains(id) {
            resetRule()
            message = "The capture no longer contains this response. The draft was cleared."
        }
    }

    private func notice(_ text: String, _ color: Color) -> some View {
        Text(text).foregroundStyle(color).font(VolyTheme.small).lineLimit(4)
            .textSelection(.enabled).help(text).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var presets: Binding<[NetworkFilterPreset]> {
        Binding(get: { library.presets }, set: { value in
            do { try library.replace(value) } catch { message = error.localizedDescription }
        })
    }

    private var schemaSwitch: Binding<Bool>? {
        guard let enabled = data["inspect_json"]?.boolValue else { return nil }
        return Binding(get: { enabled }, set: { active in
            run("trace_pause", ["paused": .bool(paused), "inspect_json": .bool(active)])
        })
    }

    private var searchField: some View {
        VStack(spacing: 7) {
            NetworkFilterBar(filter: $filter, presets: presets, count: events.count, total: panelRows.count,
                             compact: find.open || (expanded && selected != nil && page == .requests),
                             problem: find.issue, captureActive: capturingDetails, reviewSearch: { options in
                                 toggleFind()
                                 selection = nil
                                 find.allRows = false
                                 find.options = options
                             }) {
                Button(action: toggleFind) {
                    Image(systemName: "text.magnifyingglass")
                }.buttonStyle(VolyIconButtonStyle(isOn: find.open))
                    .help("Find in requests and responses ⇧⌘F")
                    .accessibilityLabel("Find in requests and responses")
                    .background(NetworkShiftShortcut(key: "f", action: toggleFind))
                NetworkSessionTools(session: session, events: panelRows,
                                    selection: Binding(get: { selected?["id"]?.intValue }, set: { selection = $0 }),
                                    filter: $filter,
                                    visible: events, openSearch: toggleFind, inspectJSON: schemaSwitch,
                                    captureHost: capturingDetails ? captureHost : nil, detailIDs: detailIDs)
                    .id(captureID)
            }
            if find.open {
                NetworkFindBar(state: find, filtered: !filter.isEmpty, captured: detailIDs.count,
                               showingDetails: selected != nil, move: move, back: { selection = nil },
                               close: closeFind, capture: openCapture, keepMatches: filter.find != nil && !find.allRows ? nil : {
                                   var criteria = find.allRows ? NetworkFilter() : filter
                                   criteria.find = find.options
                                   closeFind()
                                   selection = nil
                                   filter = criteria
                               })
            }
        }
    }

    private func toggleFind() {
        page = .requests
        if !find.open {
            lastSelection = selection
            selection = nil
            find.open = true
        } else {
            find.focusRevision += 1
        }
    }

    private func closeFind() {
        guard find.open else { return }
        let previous = selection ?? lastSelection
        find.open = false
        find.options = NetworkSearch(text: "")
        find.resetSearch()
        if let previous, events.contains(where: { $0["id"] == .int(previous) }) { selection = previous }
        else { selection = nil }
        lastSelection = nil
    }

    private func move(_ direction: Int) {
        let count = find.results.count
        guard count > 0 else {
            if find.busy { find.pendingMove = direction }
            return
        }
        let current = find.index ?? (direction > 0 ? -1 : 0)
        jump(find.results[(current + direction + count) % count])
    }

    private func jump(_ hit: NetworkFindResult) {
        find.current = hit
        find.jumpRevision += 1
        selection = hit.eventID
        expanded = true
    }

    private var requestList: some View {
        VStack(spacing: 5) {
            #if DEBUG
            if NetworkPreview.current == .filters {
                NetworkFilterBuilder(filter: $filter, captureActive: true, dismiss: {}).id(filter)
            }
            #endif
            if !expanded || selected == nil {
                if find.requested != nil {
                    NetworkFindResults(hits: find.results, rows: panelRows, current: find.current,
                                       busy: find.busy, select: jump)
                } else { rows }
            }
            if let event = selected, let id = event["id"]?.intValue {
                let captured = detailIDs.contains(id)
                NetworkExchangeView(session: session, event: event, id: id, captured: captured,
                    canExport: captureHost != nil && data["curl_ids"]?.arrayValue?.contains(.int(id)) == true,
                    collecting: capturingDetails && captureHosts.contains(event["host"]?.stringValue ?? ""),
                    paused: paused, running: running, contract: contract, expanded: $expanded,
                    perform: run, startCapture: openCapture,
                    mock: { prepareMock(event, exchange: $0) }, dismiss: { selection = nil },
                    jump: find.current?.hit, jumpRevision: find.jumpRevision,
                    metadata: find.current?.metadata ?? [],
                    largeBodies: modern, pinned: pinIDs.contains(id), filtering: pendingIDs.contains(id),
                    unavailable: evictedIDs.contains(id) ? "Details evicted to make room for new traffic."
                        : expiredIDs.contains(id) ? "Captured details expired. Start a new capture to see this call again." : nil,
                    filterBy: { rule in
                        closeFind()
                        selection = nil
                        filter = NetworkFilter(rules: [rule])
                    }, findValue: { value in
                        toggleFind()
                        find.options = NetworkSearch(text: value)
                        selection = nil
                    })
                    .id("\(id)-\(captureID ?? captureHost ?? "")-\(captured)")
                    .frame(minHeight: 180, idealHeight: expanded ? 450 : 260, maxHeight: expanded ? .infinity : 280)
                    .volyCard()
            }
        }
    }

    private var rows: some View {
        VStack(spacing: 4) {
            HStack(spacing: 7) {
                column("VERB", .method).frame(width: 44, alignment: .leading)
                column("ENDPOINT", .path).frame(maxWidth: .infinity, alignment: .leading)
                column("HTTP", .status).frame(width: 36)
                column("TIME", .duration_ms).frame(width: 56, alignment: .trailing)
                column("SIZE", .bytes).frame(width: 54, alignment: .trailing)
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
                    ForEach(orderedEvents, id: \.networkEventID) { event in
                        let id = event["id"]?.intValue
                        Button {
                            selection = selection == id ? nil : id
                        } label: { row(event).contentShape(Rectangle()) }
                            .buttonStyle(.plain)
                            .contextMenu { rowMenu(event) }
                            .background(selection == id ? VolyTheme.selection.opacity(0.22) : VolyTheme.card,
                                        in: RoundedRectangle(cornerRadius: 5))
                    }
                }
            }
        }
    }

    private func column(_ label: String, _ key: SortKey) -> some View {
        Button {
            if sort != key { sort = key; ascending = key == .path || key == .method }
            else if ascending == (key == .path || key == .method) { ascending.toggle() }
            else { sort = .id; ascending = false }
        } label: {
            Text(label + (sort == key ? (ascending ? "↑" : "↓") : "")).lineLimit(1)
                .foregroundStyle(sort == key ? VolyTheme.selection : VolyTheme.dim)
        }.buttonStyle(.plain).help("Sort by \(label.lowercased()). Click again to reverse, then restore arrival order.")
    }

    @ViewBuilder private func rowMenu(_ row: JSONValue) -> some View {
        if let host = row["host"]?.stringValue {
            Button("Only this host") { filter = NetworkFilter(rules:[.init(field:.host,op:.equals,value:host)]) }
            Button("Exclude this host") { filter = NetworkFilter(rules:[.init(field:.host,op:.notEquals,value:host)]) }
        }
        if let path = row["path"]?.stringValue {
            Button("Filter by path") { filter = NetworkFilter(query:"path:" + path) }
        }
        if let status = row["status"]?.intValue {
            Button("Only HTTP \(status)") { filter = NetworkFilter(query:"status:\(status)") }
        }
        if let id = row["id"]?.intValue {
            Divider()
            if modern, detailIDs.contains(id) {
                Button(pinIDs.contains(id) ? "Unpin captured details" : "Pin captured details") {
                    run("network_pin", ["id": .int(id), "pinned": .bool(!pinIDs.contains(id))])
                }
            }
            let marked = row["marked"] == true
            Button(marked ? "Remove bookmark" : "Bookmark") {
                run("trace_mark", ["id":.int(id),"marked":.bool(!marked)])
            }
            Menu("Highlight") {
                ForEach(NetworkAnalysis.colors, id:\.self) { value in
                    Button(value.capitalized) {
                        run("trace_mark", ["id":.int(id), "marked":true, "color":.string(value), "note":row["note"] ?? ""])
                    }
                }
            }
        }
    }

    private func tint(_ event: JSONValue) -> Color {
        switch event["color"]?.stringValue {
        case "red": .red
        case "orange": .orange
        case "green": .green
        case "blue": .blue
        case "purple": .purple
        case "yellow": .yellow
        default: VolyTheme.warning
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
                HStack(spacing: 4) {
                    if event["marked"] == true {
                        Image(systemName: "star.fill").foregroundStyle(tint(event))
                    }
                    if let id = event["id"]?.intValue, detailIDs.contains(id) {
                        Image(systemName: pinIDs.contains(id) ? "pin.fill" : "doc.text").foregroundStyle(VolyTheme.selection)
                    } else if let id = event["id"]?.intValue, pendingIDs.contains(id) {
                        Image(systemName: "hourglass").help("Filtering sensitive values…")
                    } else if let id = event["id"]?.intValue, expiredIDs.contains(id) || evictedIDs.contains(id) {
                        Image(systemName: expiredIDs.contains(id) ? "clock" : "doc.badge.ellipsis")
                            .help(expiredIDs.contains(id) ? "Details expired" : "Details evicted")
                    }
                    Text(event["host"]?.stringValue ?? "")
                }.font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Text(code == 0 ? "ERR" : "\(code)").foregroundStyle(color).frame(width: 36)
            Text(ms > 999 ? String(format: "%.1fs", Double(ms)/1000) : "\(ms)ms")
                .foregroundStyle(ms > 500 ? VolyTheme.warning : VolyTheme.text).frame(width: 56, alignment: .trailing)
            Text(ByteCountFormatter.string(fromByteCount: event["bytes"]?.intValue ?? 0, countStyle: .file).replacingOccurrences(of: " bytes", with: " B"))
                .frame(width: 54, alignment: .trailing)
        }.font(VolyTheme.code(10.5)).lineLimit(1).padding(7)
            .help([NetworkAnalysis.route(event), event["note"]?.stringValue].compactMap { $0 }.joined(separator: "\n"))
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
                        filter = NetworkFilter(query: row["route"]?.stringValue ?? ""); page = .requests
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

    private var mockCount: some View {
        let count = mocks.filter { $0["active"] != false }.count
        return Button("\(count) active · \(mocks.count) \(mocks.count == 1 ? "rule" : "rules")") {
            page = .simulate
        }.fixedSize().help("Manage response rules")
    }

    private var activeRule: some View {
        HStack(spacing: 8) {
            if !mocks.isEmpty && page != .simulate { mockCount }
            if throttled {
                Spacer(minLength: 0)
                Text(data["offline"] == true ? "Offline" : "+\(data["delay_ms"]?.intValue ?? 0) ms")
                Button("Restore") { run("throttle", ["offline": false, "delay_ms": 0]) }
            } else { Spacer() }
        }.foregroundStyle(VolyTheme.warning).disabled(running).font(VolyTheme.small)
    }

    private func ruleDetails(_ mock: JSONValue) -> String {
        let hits = mock["hits"]?.intValue ?? 0
        var items = ["\(hits) \(hits == 1 ? "hit" : "hits")"]
        if mock["enabled"] == false { items.append("Disabled") }
        else if mock["active"] == false { items.append("Used") }
        else if mock["once"] == true { items.append("Once") }
        if let ms = mock["delay_ms"]?.intValue, ms > 0 { items.append("\(ms) ms") }
        if mock["has_operation"] == true { items.append("GraphQL") }
        if let n = mock["query_count"]?.intValue, n > 0 { items.append("Query ×\(n)") }
        let input = mock["request_header_count"]?.intValue ?? 0
        let output = mock["header_count"]?.intValue ?? 0
        if input > 0 && output > 0 { items.append("Headers \(input) req / \(output) res") }
        else if input > 0 { items.append("Request headers ×\(input)") }
        else if output > 0 { items.append("Response headers ×\(output)") }
        return items.joined(separator: " · ")
    }

    private var ruleList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Response rules · \(mocks.count)").font(VolyTheme.title)
                Spacer()
                Button("Remove all") { run("mock_clear") }
            }
            ForEach(mocks, id: \.self) { mock in
                Divider()
                HStack(spacing: 6) {
                    Circle().fill(mock["active"] == false ? VolyTheme.dim : VolyTheme.ok).frame(width: 6, height: 6)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(NetworkAnalysis.route(mock)).font(VolyTheme.code(11)).lineLimit(1).truncationMode(.middle)
                        Text(ruleDetails(mock)).font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
                            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    if mock["timeout"] == true {
                        VolyChip(text: "TIMEOUT", color: VolyTheme.warning)
                    } else if let code = mock["status"]?.intValue {
                        VolyChip(text: "\(code)", color: code >= 400 ? VolyTheme.warning : VolyTheme.ok)
                    }
                    if let id = mock["rule_id"], data["mocks"] != nil {
                        if let enabled = mock["enabled"]?.boolValue {
                            Button { run("mock_set", ["rule_id": id, "enabled": .bool(!enabled)]) } label: {
                                Image(systemName: enabled ? "pause.fill" : "play.fill")
                            }.help(enabled ? "Disable this rule" : "Enable this rule")
                            .disabled(enabled && mock["active"] == false)
                        }
                        Button { run("mock_clear", ["rule_id": id]) } label: {
                            Image(systemName: "xmark")
                        }.help("Remove only this rule")
                    }
                }
            }
        }.volyCard()
    }

    private func resetRule() {
        // Two different rules can have identical JSON. Reset the editor and
        // validation job even when the new body is byte-for-byte unchanged.
        draftGeneration &+= 1
        rule = MockForm()
        derivedRuleID = nil
        sourceRoute = nil
        validated = nil
        bodyIssue = nil
        missingBody = nil
        showOperation = false
        checks = nil
        message = ""
    }

    private func prepareMock(_ event: JSONValue, exchange: JSONValue?) {
        resetRule()
        var draft = MockForm()
        draft.fill(event)
        message = ""
        if let exchange, let id = event["id"]?.intValue, detailIDs.contains(id) {
            derivedRuleID = id
            message = draft.load(exchange, fieldLimit: fieldLimit)
            if modern { sourceRoute = draft.route }
            let response = exchange["response"]
            if response?["body"]?.stringValue == nil {
                let size = (response?["original_bytes"] ?? event["bytes"])?.intValue
                let measured = size.flatMap { $0 >= 0 ? "\($0) B · " : nil } ?? ""
                let why = response?["omitted"]?.stringValue ?? response?["error"]?.stringValue
                    ?? (response?["pending"] == true ? "Response pending." : "No captured body.")
                let limit = response?["body_limit_bytes"]?.intValue.map { "Limit \($0) B · " } ?? ""
                missingBody = measured + limit + why + " Enter JSON or explicitly choose an empty response."
            }
        } else if exchange != nil {
            message = "The capture ended before the response could be copied."
            return
        }
        rule = draft
        showOperation = draft.operation_name != nil
        page = .simulate
    }

    private var queryFields: Binding<NetworkFieldList> {
        Binding(get: { rule.query_params ?? NetworkFieldList() }, set: { rule.query_params = $0 })
    }

    private var requestFields: Binding<NetworkFieldList> {
        Binding(get: { rule.request_headers ?? NetworkFieldList() }, set: { rule.request_headers = $0 })
    }

    private var operationMatcher: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { showOperation.toggle() } label: {
                HStack(spacing: 5) {
                    Image(systemName: showOperation ? "chevron.down" : "chevron.right")
                        .frame(width: 10).foregroundStyle(VolyTheme.dim)
                    Text("Match GraphQL operation")
                    Spacer(minLength: 0)
                    if !showOperation, let name = rule.operation_name {
                        Text(verbatim: name).font(VolyTheme.code(10.5)).foregroundStyle(VolyTheme.selection).lineLimit(1)
                    }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            if showOperation {
                HStack {
                    TextField("Operation name, e.g. GetOrders", text: Binding(
                        get: { rule.operation_name ?? "" },
                        set: { rule.operation_name = $0.isEmpty ? nil : $0 })
                    ).volyField()
                    if rule.operation_name != nil {
                        Button { rule.operation_name = nil } label: { Image(systemName: "xmark.circle") }
                            .buttonStyle(.plain).help("Match any operation")
                    }
                }
                notice("Matches the exact operationName in a small JSON body or GET query.", VolyTheme.dim)
            }
        }
    }

    private var responseFields: Binding<NetworkFieldList> {
        Binding(get: { rule.response_headers ?? NetworkFieldList() }, set: { rule.response_headers = $0 })
    }

    // Only live Apply and Verify carry the source event. Persisted scenarios
    // must remain usable independently of the capture and peer that made them.
    private var liveRule: [String: JSONValue] {
        var arguments = rule.arguments
        if modern, sourceRoute == rule.route, let derivedRuleID { arguments["from_id"] = .int(derivedRuleID) }
        return arguments
    }

    private var matcherIssue: String? {
        if let sourceRoute, sourceRoute != rule.route {
            return "A captured response can only be applied to the original method, host and path. Choose New to clear captured data and use another route."
        }
        if let issue = rule.issue(fieldLimit: fieldLimit) { return issue }
        if !rule.timeout {
            if rule.body.isEmpty, let missingBody { return missingBody }
            if rule.body.utf8.count > mockLimit {
                return "Response is \(rule.body.utf8.count) B. This agent accepts at most \(mockLimit) B."
            }
            if !rule.body.isEmpty {
                guard validated == rule.body else { return "Checking JSON…" }
                if let bodyIssue { return bodyIssue }
            }
        }
        if data["advanced_matchers"] != true,
           rule.request_headers?.rows.isEmpty == false || rule.operation_name?.isEmpty == false {
            return "Relaunch with the latest agent for request header and GraphQL matching."
        }
        if data["mocks"]?.arrayValue == nil,
           rule.query_params?.rows.isEmpty == false || (!rule.timeout && rule.response_headers?.rows.isEmpty == false) {
            return "Relaunch with the latest agent for query matching and response headers."
        }
        return nil
    }

    private var responseRule: some View {
        let issue = matcherIssue
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Response rule").font(VolyTheme.title)
                Spacer()
                Button("New", action: resetRule).help("Start an independent rule and clear the current draft.")
                Button("Open…") { file(save: false) }
                Button("Save…") { file(save: true) }.disabled(issue != nil).opacity(issue == nil ? 1 : 0.45)
            }
            if derivedRuleID != nil {
                notice("Review captured values before saving or applying. This draft expires with the capture. Saved files and applied rules remain separate.", VolyTheme.warning)
            }
            HStack {
                Picker("Method", selection: $rule.method) {
                    ForEach(["GET","POST","PUT","PATCH","DELETE","HEAD","OPTIONS"], id: \.self) { Text($0) }
                }.labelsHidden().frame(width: 94)
                TextField("api.example.com", text: $rule.host).volyField()
            }
            TextField("/orders", text: $rule.path).volyField()
            NetworkFieldsEditor(title: "Match query parameters", fields: queryFields, header: false, limit: fieldLimit)
            NetworkFieldsEditor(title: "Match request headers", fields: requestFields, header: true, limit: fieldLimit)
                .help("Header names ignore case. Values must match exactly. Leave out secrets and transport headers.")
            operationMatcher
            Divider()
            HStack {
                TextField("Status", value: $rule.status, format: .number).volyField().frame(width: 54)
                Button("500") { rule.status = 500; rule.body = "{}"; rule.timeout = false }
                Button("Empty list") { rule.status = 200; rule.body = "[]"; rule.timeout = false }
                Toggle("Timeout", isOn: $rule.timeout)
            }
            if !rule.timeout {
                NetworkFieldsEditor(title: "Response headers", fields: responseFields, header: true, limit: fieldLimit)
                HStack {
                    Text("JSON · \(rule.body.utf8.count) B / \(modern ? "5 MiB" : "32 KiB")").font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
                    Spacer()
                    Button("Open JSON body…") { openBody() }.help("Return a local JSON file as this response")
                }
                if missingBody != nil && rule.body.isEmpty {
                    Button("Use empty response") { missingBody = nil }
                }
                NetworkBodyEditor(text: $rule.body).id(draftGeneration)
                    .frame(height: rule.body.utf8.count > 16_384 ? 210 : 112).volyField()
            }
            HStack {
                Text("Delay")
                TextField("Delay", value: $rule.delay, format: .number.grouping(.never)).volyField().frame(width: 60)
                Stepper("ms", value: $rule.delay, in: 0...10000, step: 50)
            }
            HStack {
                Toggle("Once", isOn: $rule.once)
                Spacer()
                Stepper("Expire in \(rule.ttl)s", value: $rule.ttl, in: 5...300, step: 5)
            }
            HStack {
                Text("\(rule.method) \(rule.host)\(rule.path) → \(rule.timeout ? "timeout" : String(rule.status))")
                    .font(VolyTheme.code()).foregroundStyle(VolyTheme.selection).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Apply response") { run("mock_set", liveRule) }
                    .disabled(issue != nil).opacity(issue == nil ? 1 : 0.45)
            }
            if let issue, !rule.host.isEmpty || derivedRuleID != nil { notice(issue, VolyTheme.warning) }
            notice("Match the exact path and all listed conditions. Identical conditions replace an existing rule. Unsupported requests can still reach the server.", VolyTheme.dim)
        }.volyCard()
    }

    private var simulation: some View {
        let canRun = matcherIssue == nil && !rule.view.isEmpty
        return ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if !mocks.isEmpty { ruleList }
                responseRule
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
                            var args = liveRule
                            args["accessibility_id"] = .string(rule.view); args["url"] = .string(rule.url)
                            args["config"] = checks
                            args["expected_text"] = .string(rule.expectedText)
                            run("run_scenario", args)
                        }.disabled(!canRun).opacity(canRun ? 1 : 0.45)
                    }
                    notice("Without a link, trigger the request in the app within 10s. The rule is removed after verification.", VolyTheme.dim)
                }.volyCard()
                VStack(alignment: .leading, spacing: 8) {
                    Text("All supported requests · \(rule.ttl)s").font(VolyTheme.title)
                    HStack {
                        Button("Offline") { run("throttle", ["offline": true, "ttl_seconds": .int(Int64(rule.ttl))]) }
                        ForEach([300, 1000, 1500, 3000], id: \.self) { n in
                            Button("+\(n) ms") { run("throttle", ["delay_ms": .int(Int64(n)), "ttl_seconds": .int(Int64(rule.ttl))]) }
                        }
                    }
                }.volyCard()
            }.disabled(running || workingFile)
        }
    }

    private func openBody() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let limit = mockLimit
        processFile {
            let body = try await Task.detached(priority: .userInitiated) {
                let input = try FileHandle(forReadingFrom: url)
                defer { try? input.close() }
                guard let data = try input.read(upToCount: limit + 1), data.count <= limit,
                      let body = String(data: data, encoding: .utf8), !body.isEmpty else {
                    throw InspectorError.unavailable("Choose a UTF-8 JSON file up to \(limit) B.")
                }
                if let issue = NetworkJSONCheck.problem(data) { throw InspectorError.unavailable(issue) }
                return body
            }.value
            try Task.checkCancellation()
            rule.body = body
            missingBody = nil
        }
    }

    private func processFile(_ action: @escaping @MainActor () async throws -> Void) {
        guard !workingFile else { return }
        workingFile = true
        message = ""
        fileWork = Task {
            defer { if !Task.isCancelled { workingFile = false; fileWork = nil } }
            do { try await action() }
            catch { if !Task.isCancelled { message = error.localizedDescription } }
        }
    }

    private func file(save: Bool, config: Bool = false) {
        if save {
            let panel = NSSavePanel(); panel.allowedContentTypes = [.json]; panel.nameFieldStringValue = "Scenario.json"
            panel.message = "This file can contain personal data. Review the body, query and headers before sharing."
            let source = derivedRuleID
            guard panel.runModal() == .OK, let url = panel.url, derivedRuleID == source, matcherIssue == nil else { return }
            let draft = rule
            processFile {
                let data = try await Task.detached(priority: .userInitiated) {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                    return try encoder.encode(draft)
                }.value
                try Task.checkCancellation()
                guard derivedRuleID == source else { return }
                if source != nil, deadline.map({ $0 > .now }) != true { eraseDetails(); return }
                try data.write(to: url, options: .atomic)
            }
        } else {
            let panel = NSOpenPanel(); panel.allowedContentTypes = [.json]
            guard panel.runModal() == .OK, let url = panel.url else { return }
            processFile {
                let payload = try await Task.detached(priority: .userInitiated) {
                    let input = try FileHandle(forReadingFrom: url)
                    defer { try? input.close() }
                    let maxSize = 12 * 1024 * 1024
                    guard let data = try input.read(upToCount: maxSize + 1), data.count <= maxSize else {
                        throw InspectorError.unavailable("Choose a JSON file up to 12 MiB.")
                    }
                    guard NetworkFields.withinJSONBudget(data) else { throw InspectorError.unavailable(NetworkJSONCheck.complexity) }
                    if config { return (try JSONValue.parse(data), MockForm?.none) }
                    return (JSONValue.null, try JSONDecoder().decode(MockForm.self, from: data))
                }.value
                try Task.checkCancellation()
                if let draft = payload.1 {
                    resetRule()
                    rule = draft
                    showOperation = draft.operation_name != nil
                } else { checks = payload.0 }
            }
        }
    }

    private func run(_ action: String, _ args: [String: JSONValue] = [:]) {
        guard !running else { return }
        if let source = args["from_id"]?.intValue,
           !detailIDs.contains(source) || deadline.map({ $0 > .now }) != true {
            eraseDetails()
            return
        }
        let peer = session.state.activePeerID
        if ["trace_clear", "network_capture", "curl_capture", "capture_launch"].contains(action)
            || (action == "trace_pause" && args["paused"] == true) {
            eraseDetails()
        }
        revision += 1
        running = true; message = action == "run_scenario" ? "Waiting for the simulated response and visible element…" : ""
        Task {
            defer { running = false }
            guard peer == session.state.activePeerID else { return }
            do {
                let result = try await session.runInspectorTool(action, args)
                if ["export_curl", "compose_curl"].contains(action), let command = result.structuredContent?["command"]?.stringValue {
                    guard peer == session.state.activePeerID, args["id"]?.intValue == selection,
                          let end = deadline, end > .now else { return }
                    NSPasteboard.general.clearContents()
                    if NSPasteboard.general.setString(command, forType: .string) {
                        message = result.structuredContent?["redacted"] == true
                            ? "Copied cURL with sensitive fields filtered. Review before sharing."
                            : "Copied cURL. Review before sharing."
                    } else { message = "Could not copy the command." }
                }
                if action == "mock_set" {
                    if let enabled = args["enabled"]?.boolValue { message = enabled ? "Response rule enabled." : "Response rule disabled." }
                    else { message = "Response rule applied. Trigger a matching request in the app." }
                }
                if action == "mock_clear" { message = args["rule_id"] == nil ? "All response rules removed." : "Response rule removed." }
                if action == "response_contract" {
                    guard args["id"]?.intValue == selection else { return }
                    contract = result.structuredContent
                }
                if ["run_scenario","response_contract","capture_launch"].contains(action) { message = result.text }
                if action != "capture_launch" { await refresh(force: true) }
            } catch { message = diagnosticMessage(error) }
        }
    }

    private func refresh(force: Bool = false) async {
        guard !refreshing || force else { return }
        let version = revision
        let peer = session.state.activePeerID
        refreshing = true
        defer { refreshing = false }
        do {
            for _ in 0..<5 {
                let cursor = history.cursor
                let result = try await session.runInspectorTool("trace_read", ["after": .int(cursor), "limit": 200])
                guard !Task.isCancelled, version == revision, peer == session.state.activePeerID,
                      let page = result.structuredContent else { return }
                if page["cleared_through"] != data["cleared_through"] && data["cleared_through"] != nil {
                    find.erase()
                    selection = nil
                }
                updateCapture(page)
                consume(page)
                if page["inspect_json"] == false { contract = nil }
                data = page; warning = ""
                if history.cursor <= cursor || (page["events"]?.arrayValue?.count ?? 0) < 200 { break }
            }
        } catch {
            if !Task.isCancelled, version == revision {
                eraseDetails()
                warning = diagnosticMessage(error)
            }
        }
    }
}

func diagnosticMessage(_ error: Error) -> String {
    (error as? InspectorError)?.humanDescription ?? error.localizedDescription
}

nonisolated enum NetworkJSONCheck {
    static let complexity = "Large JSON is too complex. Use up to 200,000 items and 128 levels of nesting."

    static func problem(_ data: Data) -> String? {
        guard NetworkFields.withinJSONBudget(data) else { return complexity }
        guard (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) != nil else {
            return "Enter valid JSON before applying this response."
        }
        return nil
    }
}

nonisolated private struct MockRoute: Equatable {
    let method, host, path: String
}

nonisolated private struct MockForm: Codable, Sendable {
    var route: MockRoute { MockRoute(method: method, host: host, path: path) }
    var method = "GET", host = "", path = "/", body = "{}", url = "", view = "", expectedText = ""
    var status = 500, delay = 0, ttl = 60
    var timeout = false, once = true
    // Optional dictionaries keep scenarios written by earlier versions readable.
    var query_params: NetworkFieldList?
    var request_headers: NetworkFieldList?
    var operation_name: String?
    var response_headers: NetworkFieldList?

    static func validHost(_ value: String) -> Bool {
        value.lowercased().range(of: #"^[a-z0-9][a-z0-9.-]{0,252}\z"#, options: .regularExpression) != nil
    }

    @MainActor func issue(fieldLimit: Int) -> String? {
        guard Self.validHost(host) else { return "Enter a host without the scheme, port or path." }
        guard path.hasPrefix("/"), path.utf8.count <= 1024, !path.contains(":id"),
              !path.contains("REDACTED"), !path.contains(where: { $0.isWhitespace || "*?#…".contains($0) }) else {
            return "Enter the exact path starting with /. Set query parameters separately."
        }
        guard (200...599).contains(status) else { return "Use an HTTP status from 200 to 599." }
        guard (0...10000).contains(delay), (1...300).contains(ttl) else {
            return "Use a delay up to 10 seconds and a lifetime up to 300 seconds."
        }
        if let problem = query_params?.problem(header: false, mock: true, limit: fieldLimit) { return "Query · \(problem)" }
        if let problem = request_headers?.problem(header: true, mock: true, limit: fieldLimit) { return "Request headers · \(problem)" }
        if let name = operation_name, !name.isEmpty,
           name.range(of: #"^[_A-Za-z][_0-9A-Za-z]{0,127}\z"#, options: .regularExpression) == nil {
            return "Use a GraphQL name up to 128 ASCII characters, starting with a letter or underscore."
        }
        if !timeout {
            if let problem = response_headers?.problem(header: true, mock: true, limit: fieldLimit) { return "Headers · \(problem)" }
        }
        return nil
    }

    mutating func fill(_ event: JSONValue) {
        method = event["method"]?.stringValue ?? "GET"
        host = event["host"]?.stringValue ?? ""
        path = event["path"]?.stringValue ?? "/"
    }

    @MainActor mutating func load(_ exchange: JSONValue, fieldLimit: Int) -> String {
        var notes: [String] = []
        let request = exchange["request"]
        if let url = request?["url"]?.stringValue, let parts = URLComponents(string: url) {
            method = request?["method"]?.stringValue ?? method
            host = parts.host ?? host
            path = parts.percentEncodedPath.isEmpty ? "/" : parts.percentEncodedPath
            if let query = request?["query"]?.arrayValue, !query.isEmpty {
                var fields = NetworkFieldList()
                fields.rows = query.map {
                    .init(name: $0["name"]?.stringValue ?? "", value: $0["value"]?.stringValue ?? "")
                }
                if !fields.rows.contains(where: { $0.name == "REDACTED" || $0.value == "REDACTED" }),
                   fields.problem(header: false, mock: true, limit: fieldLimit) == nil {
                    query_params = fields
                } else {
                    notes.append("Add query conditions manually. Some fields cannot be matched.")
                }
            }
        }
        if let operation = request?["operation_name"]?.stringValue, !operation.isEmpty, operation != "REDACTED" {
            operation_name = operation
        }
        if let code = exchange["response"]?["status"]?.intValue, (200...599).contains(code) { status = Int(code) }
        let values = exchange["response"]?["headers"]?.objectValue ?? [:]
        let safe = values.filter { ["content-type", "retry-after", "cache-control", "content-language"].contains($0.key.lowercased()) }
        let fields = NetworkFieldList(safe.compactMapValues(\.stringValue))
        if !fields.rows.isEmpty, fields.problem(header: true, mock: true, limit: fieldLimit) == nil { response_headers = fields }
        // Keep the exact captured bytes even if the local agent cannot replay
        // them. The editor explains limits and prevents applying invalid JSON.
        body = exchange["response"]?["body"]?.stringValue ?? ""
        return notes.joined(separator: " ")
    }

    @MainActor var arguments: [String: JSONValue] {
        var args: [String: JSONValue] = [
            "method": .string(method), "host": .string(host), "path": .string(path), "body": .string(timeout ? "" : body),
            "status": .int(Int64(status)), "delay_ms": .int(Int64(delay)), "ttl_seconds": .int(Int64(ttl)),
            "timeout": .bool(timeout), "once": .bool(once)
        ]
        if let query_params, !query_params.rows.isEmpty { args["query_params"] = query_params.argument }
        if let request_headers, !request_headers.rows.isEmpty { args["request_headers"] = request_headers.argument }
        if let operation_name, !operation_name.isEmpty { args["operation_name"] = .string(operation_name) }
        if let response_headers, !response_headers.rows.isEmpty, !timeout { args["response_headers"] = response_headers.argument }
        return args
    }
}

struct StructureTree: View {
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

extension NetworkTraceWindow {
    /// A pinned exchange may outlive both summary windows. Merge active, masked
    /// metadata for display only. Do not advance the pagination cursor or count
    /// recovered rows against the summary capacity.
    func panelEvents(_ page: JSONValue, retained ids: Set<Int64>) -> [JSONValue] {
        guard !ids.isEmpty, let retained = page["retained_events"]?.arrayValue, !retained.isEmpty else { return events }
        let floor = page["cleared_through"]?.intValue ?? 0
        let marks = page["marks"]?.objectValue ?? [:]
        var missing = ids
        for event in events {
            if let id = event["id"]?.intValue { missing.remove(id) }
            if missing.isEmpty { return events }
        }
        var extra: [JSONValue] = []
        for row in retained.prefix(200) {
            guard let id = row["id"]?.intValue, id > floor, missing.remove(id) != nil,
                  var fields = row.objectValue else { continue }
            if page["inspect_json"] != true { fields["shape"] = nil }
            extra.append(NetworkAnalysis.annotate(.object(fields), marks: marks))
        }
        guard !extra.isEmpty else { return events }
        return (extra + events).sorted { ($0["id"]?.intValue ?? 0) < ($1["id"]?.intValue ?? 0) }
    }
}

private extension JSONValue {
    var networkEventID: Int64? { self["id"]?.intValue }
}

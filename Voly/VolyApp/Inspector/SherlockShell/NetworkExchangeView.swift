import SwiftUI
import AppKit
import VolyHost

/// Distinguish moving to another hit from choosing the current hit again after scrolling away.
private struct NetworkJump: Equatable {
    let hit: NetworkHit?
    let revision: Int
}

/// The parent replaces this view when the event, peer, or capture lease changes.
/// Details and request drafts never enter the retained network history.
struct NetworkExchangeView: View {
    let session: InspectorSession
    let event: JSONValue
    let id: Int64
    let captured: Bool
    let canExport: Bool
    let collecting: Bool
    let paused: Bool
    let running: Bool
    let contract: JSONValue?
    @Binding var expanded: Bool
    let perform: (String, [String: JSONValue]) -> Void
    let startCapture: () -> Void
    let mock: (JSONValue?) -> Void
    let dismiss: () -> Void
    var jump: NetworkHit? = nil
    var jumpRevision = 0
    var metadata: [NetworkField] = []
    var largeBodies = false
    var pinned = false
    var filtering = false
    var unavailable: String?
    var filterBy: ((NetworkFilterRule) -> Void)?
    var findValue: ((String) -> Void)?

    private enum Section: String, CaseIterable {
        case request = "Request", response = "Response", schema = "Schema"
    }
    private enum Part: String { case body = "Body", headers = "Headers", query = "Query" }
    @State private var exchange: JSONValue?
    @State private var section = Section.response
    @State private var part = Part.body
    @State private var problem = ""
    @State private var reload = 0
    @State private var editing = false
    @State private var schemaSearch = ""
    @State private var showURL = false
    @State private var didCopyURL = false

    private var request: JSONValue { exchange?["request"] ?? .null }
    private var response: JSONValue { exchange?["response"] ?? .null }
    private var current: JSONValue { section == .request ? request : response }
    private var method: String { request["method"]?.stringValue ?? event["method"]?.stringValue ?? "GET" }
    private var url: String { NetworkSearchEngine.url(event, exchange: exchange) }
    private var query: [(String, String)] {
        if let fields = request["query"]?.arrayValue {
            return fields.compactMap { field in
                guard let key = field["name"]?.stringValue else { return nil }
                return (key, field["value"]?.stringValue ?? "")
            }
        }
        return URLComponents(string: url)?.queryItems?.map { ($0.name, $0.value ?? "") } ?? []
    }
    private var operationName: String? {
        request["operation_name"]?.stringValue ?? (method == "GET" ? query.first { $0.0 == "operationName" }?.1 : nil)
    }
    private var headers: [(String, String)] { NetworkSearchEngine.headers(current) }

    private var hit: NetworkHit? { jump?.eventID == id ? jump : nil }

    private func match(_ field: NetworkField) -> NetworkTextMatch? {
        guard let hit, hit.field == field else { return nil }
        return NetworkTextMatch(range: hit.range, revision: jumpRevision)
    }

    private func revealMatch() {
        guard let hit else {
            if let field = metadata.first {
                editing = false
                chooseSection(field == .method ? .request : .response)
            }
            return
        }
        editing = false
        showURL = hit.field == .url
        switch hit.field {
        case .requestBody: section = .request; part = .body
        case .responseBody: section = .response; part = .body
        case .requestHeaders: section = .request; part = .headers
        case .responseHeaders: section = .response; part = .headers
        case .query: section = .request; part = .query
        case .url, .operation:
            section = .request
            part = request["body"] != nil ? .body : (query.isEmpty ? .headers : .query)
        default: break
        }
    }

    private func chooseSection(_ target: Section) {
        section = target
        if current["body"]?.stringValue?.isEmpty == false || current["omitted"] != nil { part = .body }
        else if target == .request && !query.isEmpty { part = .query }
        else { part = .headers }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            headline
            if expanded {
                HStack(spacing: 10) {
                    let status = event["status"]?.intValue ?? 0
                    Text(status == 0 ? "Error" : "HTTP \(status)")
                        .foregroundStyle(status >= 400 || status == 0 ? VolyTheme.danger : VolyTheme.ok)
                    Text("\(Int(event["duration_ms"]?.doubleValue ?? 0)) ms total")
                    if let size = event["request_bytes"]?.intValue, size >= 0 {
                        Text("↑ \(Self.bytes(size))").help("\(size) request bytes before filtering")
                    }
                    if let size = event["bytes"]?.intValue, size >= 0 {
                        Text("↓ \(Self.bytes(size))").help("\(size) response bytes before filtering")
                    }
                    Spacer()
                    if let ms = event["time_ms"]?.doubleValue {
                        Text(Date(timeIntervalSince1970: ms / 1000), style: .time)
                    }
                }.font(VolyTheme.code(10.5)).foregroundStyle(VolyTheme.dim)
                if let timing = NetworkTiming.breakdown(event) {
                    Text(timing).font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
                        .help("Actual wait times are included in the total. Other time includes app and transport work.")
                }
            }
            if showURL {
                let address = NetworkMatchText(text: url, match: match(.url))
                    .font(VolyTheme.code(11)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                if url.utf8.count <= 140 || match(.url) != nil { address }
                else { ScrollView { address }.frame(maxHeight: 64) }
            }
            if editing, exchange != nil {
                NetworkRequestEditor(session: session, id: id, request: request, running: running,
                                     limit: largeBodies ? 5 * 1024 * 1024 : 64 * 1024, perform: perform) {
                    editing = false
                }
            } else if exchange != nil {
                tabs
                if section == .schema {
                    ScrollView { schema }
                } else {
                    content
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 9) {
                        summary
                        if event["shape"] != nil { schema }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .task(id: reload) { await fetch() }
        .onChange(of: NetworkJump(hit: hit, revision: jumpRevision), initial: true) {
            revealMatch()
            // Streaming responses can finish after this inspector's automatic polling stopped.
            if hit?.field == .responseBody && response["pending"] == true { reload += 1 }
        }
    }

    private static func bytes(_ size: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file).replacingOccurrences(of: " bytes", with: " B")
    }

    private var headline: some View {
        HStack(spacing: 6) {
            Text(method).font(VolyTheme.code(11)).foregroundStyle(VolyTheme.selection).fixedSize()
            Button { showURL.toggle() } label: {
                HStack(spacing: 4) {
                    Text(verbatim: url).font(VolyTheme.code(11)).lineLimit(1).truncationMode(.middle)
                    Image(systemName: showURL ? "chevron.up" : "chevron.down").font(.system(size: 9))
                }
            }.buttonStyle(.plain).help("Show full address")
            Spacer(minLength: 0)
            if event["mocked"] == true { VolyChip(text: "MOCK", color: VolyTheme.warning) }
            if captured && largeBodies {
                Button { perform("network_pin", ["id": .int(id), "pinned": .bool(!pinned)]) } label: {
                    Image(systemName: pinned ? "pin.fill" : "pin")
                }.help(pinned ? "Unpin these details" : "Keep details until capture ends").disabled(running)
            }
            Button {
                NSPasteboard.general.clearContents()
                didCopyURL = NSPasteboard.general.setString(request["url"]?.stringValue ?? NetworkAnalysis.route(event), forType: .string)
            } label: { Image(systemName: didCopyURL ? "checkmark" : "doc.on.doc") }
                .help(exchange == nil ? "Copy route" : "Copy URL with sensitive values filtered")
            if !editing {
                Button { expanded.toggle() } label: {
                    Image(systemName: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                }.help(expanded ? "Show request list" : "Expand inspector")
            }
            Button(action: dismiss) { Image(systemName: "xmark") }.help("Close request")
        }
    }

    private var tabs: some View {
        HStack(spacing: 5) {
            Picker("Message", selection: Binding(get: { section }, set: chooseSection)) {
                ForEach(Section.allCases, id: \.self) { tab in Text(tab.rawValue).tag(tab) }
            }.labelsHidden().pickerStyle(.segmented)
            Spacer(minLength: 0)
            if canExport { exportButton }
            Button("Edit…") { expanded = true; editing = true }
                .help("Edit a local draft or repeat a request")
                .disabled(request["url"] == nil || request["error"] != nil || running)
            Button("Mock…") { mock(exchange) }
                .help("Prepare a response rule for this request")
                .disabled(response["pending"] == true || running)
        }.lineLimit(1)
    }

    private var exportButton: some View {
        Button("Copy cURL") { perform("export_curl", ["id": .int(id)]) }
            .disabled(running).help("Copy a shell-quoted command. Review it before running.")
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                if let ms = event["time_ms"]?.doubleValue {
                    Text(Date(timeIntervalSince1970: ms / 1000), style: .time)
                        .font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
                }
                Spacer()
                if canExport { exportButton }
                if captured {
                    Button("Refresh") { reload += 1 }
                } else if !collecting {
                    Button("Capture details…", action: startCapture).disabled(paused || running)
                }
                Button("Simulate…") { mock(nil) }
                    .disabled((captured || filtering) && problem.isEmpty)
            }
            if let error = event["error"]?.stringValue { Text(error).foregroundStyle(VolyTheme.danger) }
            if !problem.isEmpty { note(problem, color: VolyTheme.warning) }
            else if filtering { note("Filtering sensitive values…") }
            else if captured { note("Loading request and response…") }
            else if let unavailable { note(unavailable, color: VolyTheme.warning) }
            else if collecting { note("Repeat the action in your app. Select a new row marked with the document icon.") }
            else if paused { note("Resume recording to capture details.") }
            else { note("Only the summary is available. Start a capture and repeat the action to see headers and bodies.") }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                link(.body)
                link(.headers, count: headers.count)
                if section == .request { link(.query, count: query.count) }
                Spacer(minLength: 0)
                if let mime = current["mime"]?.stringValue {
                    Text(mime).font(VolyTheme.code(10)).foregroundStyle(VolyTheme.dim).lineLimit(1)
                }
                if current["redacted"] == true {
                    Image(systemName: "lock.fill").foregroundStyle(VolyTheme.warning)
                        .font(.system(size: 10)).help("Sensitive fields were removed or replaced.")
                }
                Button { reload += 1 } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.plain).help("Reload captured details")
            }
            if section == .request, let name = operationName, !name.isEmpty {
                HStack(spacing: 7) {
                    VolyChip(text: "GraphQL", color: VolyTheme.selection)
                    NetworkMatchText(text: name, match: match(.operation))
                        .font(VolyTheme.code(11)).lineLimit(match(.operation) == nil ? 1 : nil)
                        .textSelection(.enabled).help(name)
                }
            }
            Divider()
            if !problem.isEmpty { note(problem, color: VolyTheme.warning) }
            switch part {
            case .body:
                if let body = current["body"]?.stringValue, !body.isEmpty {
                    NetworkBodyView(raw: body, jump: match(section == .request ? .requestBody : .responseBody))
                        .id(section)
                } else {
                    if current["omitted"] != nil {
                        let size = (current["original_bytes"] ?? event[section == .request ? "request_bytes" : "bytes"])?.intValue
                        let limit = current["body_limit_bytes"]?.intValue
                        let sizeLabel = size.flatMap { $0 >= 0 ? "\($0) B" : nil } ?? "Unknown size"
                        note(sizeLabel + (limit.map { " · Capture limit \($0) B" } ?? ""), color: VolyTheme.warning)
                    }
                    note(current["omitted"]?.stringValue ?? current["error"]?.stringValue ?? event["error"]?.stringValue
                         ?? (current["pending"] == true ? "Waiting for the app to read the response…" : "No body for this message."))
                    Spacer(minLength: 0)
                }
            case .headers:
                NetworkKeyValueTable(items: headers, empty: current["headers_omitted"]?.stringValue
                                     ?? "No captured headers. Sensitive fields may be omitted.",
                                     hit: hit?.field == (section == .request ? .requestHeaders : .responseHeaders) ? hit : nil,
                                     revision: jumpRevision, scope: section == .request ? .requestHeaders : .responseHeaders,
                                     filterBy: filterBy, findValue: findValue)
                    .id(section)
            case .query:
                NetworkKeyValueTable(items: query, empty: "No query parameters.",
                                     hit: hit?.field == .query ? hit : nil, revision: jumpRevision,
                                     scope: .query, filterBy: filterBy, findValue: findValue)
            }
        }
    }

    private func link(_ target: Part, count: Int? = nil) -> some View {
        Button { part = target } label: {
            HStack(spacing: 3) {
                Text(target.rawValue).font(.system(size: 11.5, weight: .medium))
                if let count { Text("\(count)").font(VolyTheme.code(10.5)) }
            }.foregroundStyle(part == target ? VolyTheme.selection : VolyTheme.dim)
        }.buttonStyle(.plain).fixedSize()
    }

    @ViewBuilder private var schema: some View {
        if let raw = event["shape"], !raw.isNull {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text("JSON structure").font(VolyTheme.title)
                    Spacer()
                    ForEach(["save", "compare", "remove"], id: \.self) { action in
                        Button(action.capitalized) {
                            perform("response_contract", ["id": .int(id), "action": .string(action)])
                        }.disabled(running)
                    }
                }
                TextField("Find a field…", text: $schemaSearch).volyField()
                if contract?["matches"] == false, let baseline = contract?["expected"] {
                    Text("Saved structure").foregroundStyle(VolyTheme.warning)
                    StructureTree(value: baseline, search: schemaSearch)
                    Text("Current structure").foregroundStyle(VolyTheme.selection)
                }
                StructureTree(value: raw, search: schemaSearch)
            }.frame(maxWidth: .infinity, alignment: .leading)
        } else {
            note("Enable JSON before sending a new request to compare its response structure.")
        }
    }

    private func note(_ text: String, color: Color = VolyTheme.dim) -> some View {
        Text(text).font(VolyTheme.small).foregroundStyle(color)
            .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
    }

    private func fetch() async {
        guard captured else { return }
        #if DEBUG
        if UIPreviewRenderer.active {
            exchange = Self.example
            if let variant = NetworkPreview.current {
                showURL = variant != .edit
                switch variant {
                case .request: section = .request
                case .graphQL: section = .request; exchange = Self.graphQLExample
                case .requestHeaders: section = .request; part = .headers
                case .query: section = .request; part = .query
                case .edit: editing = true
                case .responseHeaders: part = .headers
                default: break
                }
            }
            revealMatch()
            return
        }
        #endif
        let peer = session.state.activePeerID
        problem = ""
        do {
            for attempt in 0...4 {
                if attempt > 0 { try await Task.sleep(for: .milliseconds(450 * attempt)) }
                let output = try await session.runInspectorTool("network_details", ["id": .int(id)])
                guard !Task.isCancelled, peer == session.state.activePeerID else { return }
                guard let value = output.structuredContent, value["id"]?.intValue == id else {
                    problem = "The captured event changed."
                    exchange = nil
                    return
                }
                let initial = exchange == nil
                exchange = value
                if initial {
                    if hit != nil || !metadata.isEmpty { revealMatch() }
                    else { chooseSection(.response) }
                }
                if value["response"]?["pending"] != true { break }
            }
        } catch {
            guard !Task.isCancelled else { return }
            exchange = nil
            editing = false
            problem = diagnosticMessage(error)
        }
    }

    #if DEBUG
    private static let graphQLExample: JSONValue = [
        "request": [
            "method": "POST", "url": "https://api.shop.example/graphql?store=34",
            "headers": ["Content-Type": "application/json", "X-Store-Scope": "retail"],
            "operation_name": "CreateOrder", "mime": "application/json",
            "body": #"{"operationName":"CreateOrder","variables":{"cart":"demo-874"},"query":"mutation CreateOrder($cart: ID!) { order(cart: $cart) { id status } }"}"#
        ],
        "response": example["response"] ?? .null
    ]

    static let example: JSONValue = [
        "request": [
            "method": "POST", "url": "https://api.shop.example/v1/orders?store=34&region=tr&include=offers",
            "query": [["name": "store", "value": "34"], ["name": "region", "value": "tr"], ["name": "include", "value": "offers"]],
            "headers": ["Content-Type": "application/json", "Accept": "application/json", "Accept-Language": "en-US"],
            "body": #"{"cart":[{"quantity":2,"sku":"blue-shirt"},{"quantity":1,"sku":"rain-jacket"}],"delivery":"standard","currency":"TRY"}"#,
            "mime": "application/json", "redacted": true
        ],
        "response": [
            "status": 503, "mime": "application/json",
            "headers": ["Content-Type": "application/json", "Retry-After": "30", "Cache-Control": "no-store",
                        "Content-Language": "en", "X-Request-ID": "demo-order-408"],
            "body": #"{"message":"Try again later","status":503,"details":{"retry":true,"retryAfter":30,"reason":"inventory_unavailable","store":34}}"#
        ]
    ]
    #endif
}

private struct NetworkKeyValueTable: View {
    let items: [(String, String)]
    let empty: String
    let hit: NetworkHit?
    let revision: Int
    let scope: NetworkField
    let filterBy: ((NetworkFilterRule) -> Void)?
    let findValue: ((String) -> Void)?
    @State private var filter = ""
    private var matches: [Int] {
        items.indices.filter { index in
            filter.isEmpty || items[index].0.localizedCaseInsensitiveContains(filter)
                || items[index].1.localizedCaseInsensitiveContains(filter)
        }
    }

    private func row(_ index: Int) -> some View {
        let field = items[index]
        let match = hit.flatMap { $0.index == index ? NetworkTextMatch(range: $0.range, revision: revision) : nil }
        return HStack(alignment: .top, spacing: 6) {
            NetworkMatchText(text: field.0, match: hit?.isName == true ? match : nil)
                .foregroundStyle(VolyTheme.selection).frame(width: 130, alignment: .leading)
            NetworkMatchText(text: field.1, match: hit?.isName == false ? match : nil)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(field.1, forType: .string)
            } label: { Image(systemName: "doc.on.doc") }.buttonStyle(.plain).help("Copy value")
        }
        .font(VolyTheme.code(11)).textSelection(.enabled)
        .padding(.vertical, 2)
        .contextMenu {
            let pair = field.0 + (scope == .query ? "=" : ": ") + field.1
            if let filterBy {
                Button("Filter by this name and value") { filterBy(.init(field: scope, op: .equals, value: pair)) }
                    .disabled(pair.utf8.count > 512)
                Button("Exclude this name and value") { filterBy(.init(field: scope, op: .notEquals, value: pair)) }
                    .disabled(pair.utf8.count > 512)
            }
            if let findValue {
                Button("Find this value in traffic") { findValue(field.1) }
                    .disabled(field.1.isEmpty || field.1.utf8.count > 512)
            }
            Button("Copy name and value") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(pair, forType: .string)
            }
        }
        .background(match == nil ? Color.clear : VolyTheme.warning.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
    }

    var body: some View {
        VStack(spacing: 6) {
            if items.isEmpty {
                Text(empty).font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Spacer(minLength: 0)
            } else {
                TextField("Find by name or value…", text: $filter).volyField()
                    .onExitCommand { filter = "" }
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            if matches.isEmpty { Text("No matches").foregroundStyle(VolyTheme.dim) }
                            ForEach(matches, id: \.self) { index in row(index).id(index) }
                        }
                    }
                    .task(id: NetworkJump(hit: hit, revision: revision)) {
                        guard let index = hit?.index, items.indices.contains(index) else { return }
                        // If a local filter excluded the row, restore it before scrolling.
                        filter = ""
                        await Task.yield()
                        guard !Task.isCancelled else { return }
                        proxy.scrollTo(index, anchor: .center)
                    }
                }
            }
        }
    }
}

private struct NetworkRequestEditor: View {
    let session: InspectorSession
    let id: Int64
    let request: JSONValue
    let running: Bool
    let limit: Int
    let perform: (String, [String: JSONValue]) -> Void
    let dismiss: () -> Void

    @State private var method: String
    @State private var address: String
    @State private var headers: NetworkFieldList
    @State private var payload: String

    init(session: InspectorSession, id: Int64, request: JSONValue, running: Bool, limit: Int,
         perform: @escaping (String, [String: JSONValue]) -> Void, dismiss: @escaping () -> Void) {
        self.session = session
        self.id = id
        self.request = request
        self.limit = limit
        self.running = running
        self.perform = perform
        self.dismiss = dismiss
        _method = State(initialValue: request["method"]?.stringValue ?? "GET")
        _address = State(initialValue: request["url"]?.stringValue ?? "")
        _headers = State(initialValue: NetworkFieldList(request["headers"]?.objectValue?.compactMapValues(\.stringValue) ?? [:]))
        _payload = State(initialValue: request["body"]?.stringValue ?? "")
    }

    private var allowsBody: Bool { !["GET", "HEAD"].contains(method) }

    private var issue: String? {
        guard let source = request["url"]?.stringValue.flatMap({ URLComponents(string: $0) }),
              let url = URLComponents(string: address), let scheme = url.scheme?.lowercased(), let host = url.host,
              ["http", "https"].contains(scheme), scheme == source.scheme?.lowercased(),
              host.lowercased() == source.host?.lowercased(), url.port == source.port,
              url.user == nil, url.password == nil, url.fragment == nil,
              !address.contains(where: { $0.isWhitespace }) else {
            return "Use the original scheme, host and port. Omit user info, fragments and spaces."
        }
        if allowsBody && payload.utf8.count > limit { return "Limit the body to \(limit) B." }
        if allowsBody, payload.isEmpty, request["omitted"] != nil { return "Original body unavailable. Enter a replacement before sending." }
        return headers.problem(header: true, mock: false)
    }

    private var draft: [String: JSONValue] {
        ["id": .int(id), "method": .string(method), "url": .string(address),
         "headers": headers.argument, "body": .string(allowsBody ? payload : "")]
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text("Edit request").font(VolyTheme.title)
                Spacer()
                Button("Cancel", action: dismiss)
                Button("Copy cURL") { perform("compose_curl", draft) }
                    .help("Build a command from this draft without sending it")
                    .disabled(running || issue != nil)
                NetworkRepeatButton(session: session, id: id, draft: draft)
                    .disabled(running || issue != nil)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Picker("Method", selection: $method) {
                            ForEach(["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"], id: \.self) { Text($0) }
                        }.labelsHidden().frame(width: 94)
                        Text("Path & query on the original host").font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
                    }
                    TextField("Request URL", text: $address, axis: .vertical)
                        .font(VolyTheme.code()).lineLimit(2...6).volyField()
                    NetworkFieldsEditor(title: "Request headers", fields: $headers, header: true, mock: false)
                    Divider()
                    if allowsBody {
                        HStack {
                            Text("Request body").font(VolyTheme.title)
                            Spacer()
                            Text("\(payload.utf8.count) B / \(limit / 1024) KiB").font(VolyTheme.code(10)).foregroundStyle(VolyTheme.dim)
                        }
                        if let omitted = request["omitted"]?.stringValue {
                            Text(omitted).font(VolyTheme.small).foregroundStyle(VolyTheme.warning)
                        }
                        NetworkBodyEditor(text: $payload).frame(height: 155).volyField()
                    } else {
                        Text("\(method) will be sent without a body.").font(VolyTheme.small).foregroundStyle(VolyTheme.dim)
                    }
                    Text("This local draft uses filtered fields. Leave out credentials and transport headers.")
                        .font(VolyTheme.small).foregroundStyle(VolyTheme.dim).fixedSize(horizontal: false, vertical: true)
                }
            }
            if let issue {
                Text(issue).font(VolyTheme.small).foregroundStyle(VolyTheme.warning)
                    .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

enum NetworkTiming {
    static func breakdown(_ event: JSONValue) -> String? {
        let throttle = event["throttle_ms"]?.doubleValue ?? 0
        let mock = event["mock_delay_ms"]?.doubleValue ?? 0
        guard throttle > 0 || mock > 0 else { return nil }
        var parts: [String] = []
        if throttle > 0 { parts.append("Throttle \(Int(throttle.rounded())) ms") }
        if mock > 0 { parts.append("Mock \(Int(mock.rounded())) ms") }
        if let other = event["remaining_ms"]?.doubleValue {
            parts.append("Other \(Int(other.rounded())) ms")
        }
        return parts.joined(separator: " · ")
    }
}

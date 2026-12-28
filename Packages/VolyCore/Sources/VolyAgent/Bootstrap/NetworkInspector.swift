#if targetEnvironment(simulator) || os(macOS)
import Foundation

/// Process-local diagnostics. The linked SDK and physical devices cannot enable these.
/// No transport object, URL, cookie, header, or request/response data goes into the log.
final class NetworkInspector: @unchecked Sendable {
    static let shared = NetworkInspector()
    private let lock = NSLock()
    private var events: [[String: Any]] = []
    private var serial = 0
    private var clearedThrough = 0
    private var generation = 0
    private var dropped = 0
    private var paused = false
    private var inspectJSON = false
    private var schemaGeneration = 0
    private var export: RequestExport?
    private var mocks: [Rule] = []
    private var throttle: Throttle?
    private let capacity: Int

    init(capacity: Int = 512) { self.capacity = max(1, capacity) }

    struct Stub: Sendable {
        let instance = UUID()
        let id: String?
        let status: Int
        let headers: [String: String]
        let data: Data
        let failure: URLError.Code?
        let delay: Int
    }

    private struct Rule {
        let method, host, path: String
        let query, requestHeaders: [String: String]
        let operation: String?
        var specificity: Int { query.count + requestHeaders.count + (operation == nil ? 0 : 1) }
        let stub: Stub
        let once: Bool
        let expires: ContinuousClock.Instant
        var hits = 0
        var claimed = false
        var active: Bool { !once || !claimed }

        var summary: [String: Any] {
            ["method": method, "host": host, "path": NetworkInspector.route(path), "hits": hits,
             "rule_id": stub.id ?? "", "active": active, "status": stub.status,
             "query_count": query.count, "header_count": stub.headers.count, "once": once,
             "request_header_count": requestHeaders.count, "has_operation": operation != nil,
             "timeout": stub.failure == .timedOut, "delay_ms": stub.delay]
        }
    }

    private struct Throttle {
        let delay: Int
        let offline: Bool
        let expires: ContinuousClock.Instant
    }

    struct Start: Sendable {
        let method, scheme, host, path: String
        let port: Int?
        let requestBytes: Int?
        let requestKind: String?
        let delay: Int
        let epoch: Int?
        let schemaEpoch: Int?
        let ticket: UUID?
        let time = ContinuousClock.now
        let wall = Int64(Date().timeIntervalSince1970 * 1000)
    }

    private static let methods = Set(["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS", "TRACE", "CONNECT"])
    private static let sensitive = [
        "secret", "token", "passw", "passwd", "api_key", "apikey", "authorization", "cookie",
        "credential", "session", "bearer", "signature", "private", "access_key", "refresh_key",
        "oauth", "jwt", "csrf", "xsrf"
    ]
    private static let identifyingParents = Set([
        "users", "user", "members", "accounts", "profiles", "contacts", "customers", "addresses",
        "email", "phone", "login", "auth", "code", "otp", "activation", "password", "key"
    ])

    private static func safeKey(_ key: String) -> Bool {
        guard !key.isEmpty, key.utf8.count <= 32, key.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || $0 == 95 || $0 == 45
        }) else { return false }
        let lower = key.lowercased()
        return !sensitive.contains(where: lower.contains)
    }

    // Keep names and API versions; redact identifiers, encoded data and paths after
    // a credential-like segment. Never access the query, user info or fragment.
    static func route(_ path: String) -> String {
        let components = path.split(separator: "/", maxSplits: 20, omittingEmptySubsequences: false)
        var hideRest = false
        return components.prefix(20).map { part -> String in
            if hideRest { return ":id" }
            if part.isEmpty { return "" }
            guard part.utf8.count <= 32 else { return ":id" }
            let text = String(part)
            let lower = (text.removingPercentEncoding ?? text).lowercased()
            if sensitive.contains(where: lower.contains) || ["reset", "invite", "verify", "magic-link"].contains(lower) {
                hideRest = true
                return ":id"
            }
            if identifyingParents.contains(lower) { hideRest = true }
            let version = text.count <= 4 && text.first == "v" && Int(text.dropFirst()) != nil
            return version || (safeKey(text) && text.count <= 20) ? text : ":id"
        }.joined(separator: "/")
    }

    /// A shallow type schema. Keys which look like credentials or user data are
    /// omitted, and no values (including strings and numbers) are ever returned.
    static func shape(_ data: Data?, mime: String?) -> String? {
        guard let mime = mime?.lowercased(), mime == "application/json" || mime.hasSuffix("+json"),
              let data, !data.isEmpty, data.count <= 64 * 1024,
              let parsed = try? JSONSerialization.jsonObject(with: data) else { return nil }
        var budget = 96
        func describe(_ value: Any, _ depth: Int) -> Any {
            guard depth < 7, budget > 0 else { return "…" }
            budget -= 1
            switch value {
            case let object as [String: Any]:
                var result: [String: Any] = [:]
                for key in object.keys.sorted().prefix(48) where safeKey(key) && !RequestExport.sensitive(key) && budget > 0 {
                    if let item = object[key] { result[key] = describe(item, depth + 1) }
                }
                return result
            case let array as [Any]:
                return array.first.map { [describe($0, depth + 1)] } ?? []
            case let number as NSNumber:
                return CFGetTypeID(number) == CFBooleanGetTypeID() ? "boolean" : "number"
            case is NSNull: return "null"
            default: return "string"
            }
        }
        guard let result = try? JSONSerialization.data(withJSONObject: describe(parsed, 0), options: [.sortedKeys]),
              result.count <= 4096 else { return nil }
        return String(decoding: result, as: UTF8.self)
    }

    /// Only fixed filter categories may outlive the request. Never infer a
    /// type from a URL, body, multipart boundary or other header parameter.
    private static func contentKind(_ reported: String?) -> String? {
        guard let type = reported?.prefix(while: { $0 != ";" })
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !type.isEmpty else { return nil }
        switch type {
        case "application/json", "text/json": return "json"
        case "application/x-www-form-urlencoded", "multipart/form-data": return "form"
        case "text/html", "application/xhtml+xml": return "html"
        case "application/xml", "text/xml": return "xml"
        case "application/javascript", "text/javascript", "application/x-javascript",
             "application/ecmascript", "text/ecmascript": return "js"
        case "text/css": return "css"
        default:
            if type.hasPrefix("image/") || type.hasPrefix("audio/") || type.hasPrefix("video/") { return "media" }
            if type.hasSuffix("+json") { return "json" }
            if type.hasSuffix("+xml") { return "xml" }
            return type.hasPrefix("text/") ? "text" : "other"
        }
    }

    /// Count only the original inline Data. External upload payloads and
    /// streams have unknown sizes, even with an advertised Content-Length.
    private static func requestSize(_ request: URLRequest, upload: Bool) -> Int? {
        guard !upload else { return nil }
        if let data = request.httpBody, !data.isEmpty { return data.count }
        guard request.httpBodyStream == nil, request.value(forHTTPHeaderField: "Transfer-Encoding") == nil else {
            return nil
        }
        if let length = request.value(forHTTPHeaderField: "Content-Length"),
           length.trimmingCharacters(in: .whitespaces) != "0" { return nil }
        return 0
    }

    func begin(_ request: URLRequest, upload: Bool = false) -> Start? {
        guard let url = request.url, let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = url.host?.lowercased() else { return nil }
        let method = request.httpMethod?.uppercased() ?? "GET"
        let path = url.path(percentEncoded: true)
        let raw = path.isEmpty ? "/" : path
        let (enabled, delay, epoch, schemaEpoch, ticket, includeResponse) = lock.withLock {
            prune()
            return (!paused || mocks.contains(where: \.active) || throttle != nil, throttle?.delay ?? 0,
                    paused ? nil : generation, inspectJSON && !paused ? schemaGeneration : nil,
                    paused ? nil : export?.reserve(for: host), export?.includeResponse == true)
        }
        guard enabled else { return nil }
        if let ticket {
            let details = RequestExport.sanitized(request, upload: upload, includeResponse: includeResponse)
            lock.withLock { export?.stage(ticket, details) }
        }
        return Start(method: Self.methods.contains(method) ? method : "OTHER", scheme: scheme,
                     host: String(host.prefix(253)), path: Self.route(raw), port: url.port,
                     requestBytes: epoch == nil ? nil : Self.requestSize(request, upload: upload),
                     requestKind: epoch == nil ? nil : Self.contentKind(request.value(forHTTPHeaderField: "Content-Type")),
                     delay: delay, epoch: epoch, schemaEpoch: schemaEpoch, ticket: ticket)
    }

    func discard(_ start: Start) {
        if let ticket = start.ticket { lock.withLock { export?.discard(ticket) } }
    }

    func acceptsDelegateData(_ ticket: UUID) -> Bool {
        lock.withLock { export?.acceptsResponse(ticket) == true }
    }

    func receive(_ data: NSData, response: HTTPURLResponse?, ticket: UUID) {
        lock.withLock { export?.append(data, response: response, ticket: ticket) }
    }

    func shouldInspectJSON(_ start: Start) -> Bool {
        guard let epoch = start.schemaEpoch else { return false }
        return lock.withLock { epoch == schemaGeneration && start.epoch == generation && inspectJSON && !paused }
    }

    /// Interpret the query as form fields. A repeated name matches any
    /// exact value. Never copy these values into a trace or a rule summary.
    private static func queryFields(_ url: URL) -> [String: Set<String>] {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let raw = parts.percentEncodedQuery else { return [:] }
        parts.percentEncodedQuery = raw.replacingOccurrences(of: "+", with: "%20")
        var fields: [String: Set<String>] = [:]
        for field in parts.queryItems ?? [] { fields[field.name, default: []].insert(field.value ?? "") }
        return fields
    }

    private static func operation(_ request: URLRequest, original: URLRequest?) -> String? {
        // Foundation may replace an inline body with a stream before asking
        // URLProtocol. Consult only the original inline data for this exact
        // request, never a redirect, file, stream or external upload.
        let sameRequest = request.url == original?.url && request.httpMethod == original?.httpMethod
        let mime = request.value(forHTTPHeaderField: "Content-Type")?.lowercased()
            .split(separator: ";").first?.trimmingCharacters(in: .whitespaces) ?? ""
        guard mime.isEmpty || mime == "application/json" || mime.hasSuffix("+json"),
              let data = request.httpBody ?? (sameRequest ? original?.httpBody : nil),
              data.count <= 16 * 1024, String(data: data, encoding: .utf8) != nil,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object["operationName"] as? String
    }

    /// Reserve one-shot rules only once URLSession actually consults our
    /// protocol. A background transfer that cannot use it must not consume it.
    func claimStub(_ request: URLRequest, original: URLRequest? = nil) -> Stub? {
        guard let url = request.url, let host = url.host?.lowercased(),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        return lock.withLock {
            prune()
            if !mocks.isEmpty {
                let method = request.httpMethod?.uppercased() ?? "GET"
                let raw = url.path(percentEncoded: true)
                let path = raw.isEmpty ? "/" : raw
                var fields: [String: Set<String>]?
                lazy var operation = Self.operation(request, original: original)
                var selected: Int?
                var specificity = -1
                // Newest first breaks ties. A fallback never hides a more
                // specific predicate, including a one-shot override.
                for (index, rule) in mocks.enumerated() where rule.active && rule.method == method
                    && rule.host == host && rule.path == path && rule.specificity > specificity {
                    if fields == nil && (!rule.query.isEmpty || (method == "GET" && rule.operation != nil)) {
                        fields = Self.queryFields(url)
                    }
                    guard rule.query.allSatisfy({ fields?[$0.key]?.contains($0.value) == true }),
                          rule.requestHeaders.allSatisfy({ request.value(forHTTPHeaderField: $0.key) == $0.value })
                    else { continue }
                    if let name = rule.operation {
                        if method == "GET" {
                            guard fields?["operationName"]?.contains(name) == true else { continue }
                        } else if operation != name { continue }
                    }
                    selected = index
                    specificity = rule.specificity
                }
                if let selected {
                    mocks[selected].claimed = true
                    return mocks[selected].stub
                }
            }
            if throttle?.offline == true {
                return Stub(id: nil, status: 0, headers: [:], data: Data(), failure: .notConnectedToInternet, delay: 0)
            }
            return nil
        }
    }

    private func prune() {
        let now = ContinuousClock.now
        if let current = export, current.expiry <= now { export = nil }
        if !mocks.isEmpty { mocks.removeAll { $0.expires <= now } }
        if let current = throttle, current.expires <= now { throttle = nil }
    }

    private func schedulePrune(after seconds: Int) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(seconds)) { [weak self] in
            self?.lock.withLock { self?.prune() }
        }
    }

    func finish(_ start: Start, status: Int, bytes: Int64, error: Int?, shape: String?, ruleID: String?,
                ruleInstance: UUID? = nil, response: HTTPURLResponse? = nil, data: Data? = nil) {
        let elapsed = start.time.duration(to: .now).components
        let millis = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
        let responseKind = Self.contentKind(response?.value(forHTTPHeaderField: "Content-Type"))
        // Do not parse JSON or copy application data while holding the
        // trace lock. Completion revalidates the opaque ticket after parsing.
        var details: [String: Any]?
        var shape = shape
        if let ticket = start.ticket,
           let (chunks, omission) = lock.withLock({ () -> (Data?, String?)? in
               guard export?.acceptsResponse(ticket) == true else { return nil }
               return export?.takeChunks(ticket)
           }) {
            details = RequestExport.response(response, host: start.host, data: data ?? chunks,
                                             status: status, failed: error != nil)
            if let omission, data == nil, error == nil { details?["omitted"] = omission }
            if let chunks, shape == nil, shouldInspectJSON(start) {
                shape = Self.shape(chunks, mime: response?.mimeType)
            }
        }
        lock.withLock {
            // A delayed response may belong to a replaced rule with the same public ID.
            if let ruleID, let index = mocks.firstIndex(where: {
                $0.stub.id == ruleID && (ruleInstance == nil || $0.stub.instance == ruleInstance)
            }) { mocks[index].hits += 1 }
            guard start.epoch == generation, !paused else { return }
            serial += 1
            var item: [String: Any] = [
                "id": serial, "method": start.method, "scheme": start.scheme, "host": start.host, "path": start.path,
                "time_ms": start.wall, "duration_ms": millis, "bytes": max(0, bytes),
                "status": status, "mocked": ruleID != nil
            ]
            if let port = start.port, port != (start.scheme == "https" ? 443 : 80) { item["port"] = port }
            if let size = start.requestBytes { item["request_bytes"] = size }
            if let kind = start.requestKind { item["request_kind"] = kind }
            if let responseKind { item["response_kind"] = responseKind }
            if let error { item["error"] = "URL error \(error)" }
            if let ruleID { item["rule_id"] = ruleID }
            if let shape, inspectJSON, start.schemaEpoch == schemaGeneration { item["shape"] = shape }
            if let ticket = start.ticket { export?.complete(ticket, event: serial, response: details) }
            if events.count >= capacity {
                if let oldest = events.removeFirst()["id"] as? Int { export?.discard(oldest) }
                dropped += 1
            }
            events.append(item)
        }
    }

    private struct Options: Decodable {
        var id, after, limit, status, delay_ms, ttl_seconds: Int?
        var method, host, path, body, rule_id, operation_name: String?
        var enabled, paused, once, timeout, offline, inspect_json, include_response: Bool?
        var query_params, request_headers, response_headers: [String: String]?
    }

    private static let forbiddenHeaders: Set<String> = [
        "connection", "keep-alive", "proxy-connection", "transfer-encoding", "content-encoding",
        "content-length", "content-range", "host", "trailer", "te", "upgrade", "location",
        "strict-transport-security", "alt-svc", "clear-site-data"
    ]

    private static func validFields(_ fields: [String: String], headers: Bool) -> Bool {
        guard fields.count <= 20 else { return false }
        var names: Set<String> = []
        for (name, value) in fields {
            guard !name.isEmpty, name.utf8.count <= 128, value.utf8.count <= 1024,
                  !RequestExport.sensitive(name), !RequestExport.sensitiveValue(value),
                  name.rangeOfCharacter(from: .controlCharacters) == nil,
                  value.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
            if headers {
                guard name.range(of: #"^[a-zA-Z0-9!#$%&'*+.^_`|~-]+\z"#, options: .regularExpression) != nil,
                      names.insert(name.lowercased()).inserted,
                      !forbiddenHeaders.contains(name.lowercased()),
                      value.utf8.allSatisfy({ (32...126).contains($0) }) else { return false }
            }
        }
        return true
    }

    func handle(_ name: String, _ json: String) -> String {
        // A valid 32 KiB JSON mock plus three field maps may more than
        // double in size when serialized as an escaped command payload.
        let argumentLimit = (name == "mock_set" ? 256 : 128) * 1024
        guard json.utf8.count <= argumentLimit,
              let args = try? JSONDecoder().decode(Options.self, from: Data(json.utf8)) else {
            return #"{"error":"Invalid diagnostics arguments."}"#
        }
        let result = lock.withLock { () -> [String: Any] in
            prune()
            let delay = args.delay_ms ?? 0
            let ttl = args.ttl_seconds ?? 60
            guard (0...10_000).contains(delay), (1...300).contains(ttl) else {
                return ["error": "Use 0–10000 ms delay and 1–300 s lifetime."]
            }
            switch name {
            case "trace_read": break
            case "curl_capture":
                guard let enabled = args.enabled else { return ["error": "Specify enabled."] }
                if !enabled { export = nil; return ["enabled": false, "details_enabled": false] }
                guard !paused, let host = args.host?.lowercased(), host.utf8.count <= 253,
                      host.range(of: #"^[a-z0-9][a-z0-9.-]{0,252}\z"#, options: .regularExpression) != nil else {
                    return ["error": "Resume capture and provide one exact host without a scheme or port."]
                }
                let includeResponse = args.include_response == true
                export = RequestExport(host: host, seconds: ttl, includeResponse: includeResponse)
                schedulePrune(after: ttl)
                return ["enabled": true, "host": host, "ttl_seconds": ttl, "include_response": includeResponse, "details_enabled": includeResponse]
            case "network_details":
                guard let id = args.id, let details = export?.details(id) else {
                    return ["error": "No details available. Enable response capture for the host and repeat the request before expiry."]
                }
                return details
            case "export_curl":
                guard let id = args.id, let request = export?.request(id) else {
                    return ["error": "No request details. Enable cURL for the host and repeat the action before expiry."]
                }
                return request
            case "trace_clear":
                export = nil
                events.removeAll(keepingCapacity: true)
                dropped = 0
                clearedThrough = serial
                generation += 1
            case "trace_pause":
                guard let flag = args.paused else { return ["error": "Provide paused."] }
                if flag != paused { generation += 1 }
                if flag { export = nil }
                paused = flag
                if let inspect = args.inspect_json, inspect != inspectJSON {
                    inspectJSON = inspect
                    schemaGeneration += 1
                    if !inspect {
                        for index in events.indices { events[index].removeValue(forKey: "shape") }
                    }
                }
            case "mock_clear":
                if let expected = args.rule_id {
                    guard mocks.isEmpty || mocks.contains(where: { $0.stub.id == expected }) else {
                        return ["error": "A different rule is installed."]
                    }
                    mocks.removeAll { $0.stub.id == expected }
                } else {
                    mocks.removeAll()
                }
            case "mock_set":
                let id = args.rule_id ?? UUID().uuidString
                let input = args.body ?? ""
                guard let host = args.host?.lowercased(), let method = args.method?.uppercased(),
                      let path = args.path, let status = args.status,
                      ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"].contains(method),
                      (200...599).contains(status), !host.isEmpty, host.utf8.count <= 253,
                      host.range(of: #"^[a-z0-9][a-z0-9.-]{0,252}\z"#, options: .regularExpression) != nil,
                      id.range(of: #"^[a-zA-Z0-9_.-]{1,100}\z"#, options: .regularExpression) != nil,
                      path.hasPrefix("/"), path.utf8.count <= 1024,
                      !path.contains(where: { $0.isWhitespace || "*?#".contains($0) }),
                      input.utf8.count <= 32768,
                      input.isEmpty || (try? JSONSerialization.jsonObject(with: Data(input.utf8), options: .fragmentsAllowed)) != nil else {
                    return ["error": "Use an exact method, host, path, HTTP status and at most 32 KiB of test JSON."]
                }
                let query = args.query_params ?? [:]
                let headers = args.response_headers ?? [:]
                let conditions = args.request_headers ?? [:]
                let operation = args.operation_name
                guard Self.validFields(query, headers: false), Self.validFields(headers, headers: true),
                      Self.validFields(conditions, headers: true) else {
                    return ["error": "Invalid query or headers. Use up to 20 safe fields per map."]
                }
                if let operation, operation.range(of: #"^[_A-Za-z][_0-9A-Za-z]{0,127}\z"#, options: .regularExpression) == nil {
                    return ["error": "Use a valid GraphQL operation name up to 128 characters."]
                }
                let requestHeaders = Dictionary(uniqueKeysWithValues: conditions.map { ($0.key.lowercased(), $0.value) })
                let sameRoute: (Rule) -> Bool = {
                    $0.method == method && $0.host == host && $0.path == path && $0.query == query
                        && $0.requestHeaders == requestHeaders && $0.operation == operation
                }
                guard !mocks.contains(where: { $0.stub.id == id && !sameRoute($0) }) else {
                    return ["error": "A different route already uses this rule ID."]
                }
                if let index = mocks.firstIndex(where: sameRoute) {
                    mocks.remove(at: index)
                } else if mocks.count >= 20 {
                    guard let index = mocks.lastIndex(where: { !$0.active }) else {
                        return ["error": "At most 20 response rules can be active at once."]
                    }
                    mocks.remove(at: index)
                }
                let body = method == "HEAD" || [204, 205, 304].contains(status) ? "" : (args.body ?? "{}")
                let stub = Stub(id: id, status: status, headers: headers, data: Data(body.utf8),
                                failure: args.timeout == true ? .timedOut : nil, delay: delay)
                let rule = Rule(method: method, host: host, path: path, query: query,
                                requestHeaders: requestHeaders, operation: operation, stub: stub,
                                once: args.once ?? true, expires: .now.advanced(by: .seconds(ttl)))
                mocks.insert(rule, at: 0)
                schedulePrune(after: ttl)
            case "throttle":
                let offline = args.offline == true
                throttle = delay > 0 || offline
                    ? Throttle(delay: delay, offline: offline, expires: .now.advanced(by: .seconds(ttl))) : nil
            default: return ["error": "Unsupported network action."]
            }
            let limit = min(200, max(1, args.limit ?? 200))
            let rows: [[String: Any]]
            if name != "trace_read" { rows = [] }
            else if let cursor = args.after {
                rows = Array(events.lazy.filter { ($0["id"] as? Int ?? 0) > cursor }.prefix(limit))
            } else { rows = Array(events.suffix(limit)) }
            var state: [String: Any] = [
                "events": rows, "cleared_through": clearedThrough, "dropped": dropped, "paused": paused, "inspect_json": inspectJSON,
                "observer_installed": NetworkTransport.observerInstalled, "advanced_matchers": true,
                "details_enabled": export?.includeResponse == true,
                "details_ids": export?.includeResponse == true ? export?.ids ?? [] : [],
                "coverage": "Simulator URLSession HTTP(S) tasks since launch. Redirects are combined. Opt-in details support data task callbacks and compatible async tasks. Delegate streams may lack bodies. Background sessions, WebKit, sockets and custom transports may be absent.",
                "delay_ms": throttle?.delay ?? 0, "offline": throttle?.offline ?? false
            ]
            if let export {
                state["curl_host"] = export.host
                state["curl_ids"] = export.ids
                state["curl_seconds"] = max(1, Int(ContinuousClock.now.duration(to: export.expiry).components.seconds) + 1)
            }
            let summaries = mocks.map(\.summary)
            state["mocks"] = summaries
            state["mock"] = summaries.first
            return state
        }
        guard let data = try? JSONSerialization.data(withJSONObject: result) else {
            return #"{"error":"Unable to encode diagnostics."}"#
        }
        return String(decoding: data, as: UTF8.self)
    }
}
#endif

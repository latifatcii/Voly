#if targetEnvironment(simulator) || os(macOS)
import Foundation
#if !VOLY_UNIFIED_BUILD
import VolyProtocol
#endif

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
    private var export: RequestExport? {
        didSet {
            if let source = upload?.source, export?.details(source) == nil { upload = nil }
        }
    }
    private var expired: [Int] = []
    private var redacting = false
    // A partial upload is never a live rule. Only one transaction can be
    // assembled at a time, with an absolute deadline and ordered offsets.
    private var upload: (id: String, source: Int?, bytes: Data, deadline: ContinuousClock.Instant)?
    private static let mockBudget = 16 << 20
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
        var enabled = true
        var active: Bool { enabled && (!once || !claimed) }

        var summary: [String: Any] {
            ["method": method, "host": host, "path": NetworkInspector.route(path), "hits": hits,
             "rule_id": stub.id ?? "", "active": active, "enabled": enabled, "status": stub.status,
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

    /// Wall time only anchors the waterfall. Durations use a monotonic clock.
    struct Origin: Sendable {
        let time = ContinuousClock.now
        let wall = Int64(Date().timeIntervalSince1970 * 1000)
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
        let origin: Origin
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

    func begin(_ request: URLRequest, upload: Bool = false, origin: Origin = Origin(),
               deferLargeBody: Bool = false) -> Start? {
        guard let url = request.url, let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = url.host?.lowercased() else { return nil }
        let method = request.httpMethod?.uppercased() ?? "GET"
        let path = url.path(percentEncoded: true)
        let raw = path.isEmpty ? "/" : path
        let (enabled, delay, epoch, schemaEpoch, ticket, includeResponse, bodyLimit) = lock.withLock {
            prune()
            return (!paused || mocks.contains(where: \.active) || throttle != nil, throttle?.delay ?? 0,
                    paused ? nil : generation, inspectJSON && !paused ? schemaGeneration : nil,
                    paused ? nil : export?.reserve(for: host), export?.includeResponse == true, export?.bodyLimit ?? 16384)
        }
        guard enabled else { return nil }
        if let ticket {
            let details = HTTPRedaction.sanitized(request, upload: upload, includeResponse: includeResponse,
                                                 bodyLimit: bodyLimit, headerLimit: includeResponse ? HTTPRedaction.detailHeaders : 16384,
                                                 deferLargeBody: deferLargeBody)
            let pending = details["pending_redaction"] as? Bool == true ? request.httpBody : nil
            lock.withLock {
                export?.stage(ticket, details, source: pending)
                if pending != nil { scheduleRedaction() }
            }
        }
        return Start(method: Self.methods.contains(method) ? method : "OTHER", scheme: scheme,
                     host: String(host.prefix(253)), path: Self.route(raw), port: url.port,
                     requestBytes: epoch == nil ? nil : Self.requestSize(request, upload: upload),
                     requestKind: epoch == nil ? nil : Self.contentKind(request.value(forHTTPHeaderField: "Content-Type")),
                     delay: delay, epoch: epoch, schemaEpoch: schemaEpoch, ticket: ticket, origin: origin)
    }

    // Called under lock. There is at most one scheduled consumer, with no
    // request, response or raw body captured by a dispatch closure. Stop,
    // expiry or eviction discards queued work with the underlying tickets.
    private func scheduleRedaction() {
        guard !redacting else { return }
        redacting = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            while let job = self.lock.withLock({ () -> RequestExport.Redaction? in
                guard let next = self.export?.nextRedaction() else {
                    self.redacting = false
                    return nil
                }
                return next
            }) {
                autoreleasepool {
                    let fields = HTTPRedaction.redactedBody(job.data, mime: job.mime, limit: job.limit)
                    self.lock.withLock { self.export?.commit(job, fields: fields) }
                }
            }
        }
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
              data.count <= HTTPRedaction.maxBody, HTTPRedaction.withinJSONBudget(data),
              String(data: data, encoding: .utf8) != nil,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object["operationName"] as? String
    }

    /// Reserve one-shot rules only once URLSession actually consults our
    /// protocol. A background transfer that cannot use it must not consume it.
    func claimStub(_ request: URLRequest, original: URLRequest? = nil) -> Stub? {
        guard let url = request.url, let host = url.host?.lowercased(),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        let method = request.httpMethod?.uppercased() ?? "GET"
        let raw = url.path(percentEncoded: true)
        let path = raw.isEmpty ? "/" : raw
        // Only parse GraphQL JSON for matching routes, outside the trace lock.
        let needsName = method != "GET" && lock.withLock {
            mocks.contains { $0.active && $0.method == method && $0.host == host && $0.path == path && $0.operation != nil }
        }
        let operation = needsName ? Self.operation(request,original:original) : nil
        return lock.withLock {
            prune()
            if !mocks.isEmpty {
                var fields: [String: Set<String>]?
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
                    if mocks[selected].once { mocks[selected].claimed = true }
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
        if let current = export, current.expiry <= now {
            expired = current.ids + current.pendingIDs
            export = nil
        }
        if let deadline = upload?.deadline, deadline <= now { upload = nil }
        if !mocks.isEmpty { mocks.removeAll { $0.expires <= now } }
        if let current = throttle, current.expires <= now { throttle = nil }
    }

    private func schedulePrune(after seconds: Int) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(seconds)) { [weak self] in
            self?.lock.withLock { self?.prune() }
        }
    }

    func finish(_ start: Start, status: Int, bytes: Int64, error: Int?, shape: String?, ruleID: String?,
                ruleInstance: UUID? = nil, response: HTTPURLResponse? = nil, data: Data? = nil,
                end: ContinuousClock.Instant = .now, throttle: Duration = .zero, mockDelay: Duration = .zero,
                deferLargeBody: Bool = false) {
        func milliseconds(_ duration: Duration) -> Double {
            let elapsed = duration.components
            return Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
        }
        let duration = start.origin.time.duration(to: end)
        let responseKind = Self.contentKind(response?.value(forHTTPHeaderField: "Content-Type"))
        // Do not parse JSON or copy application data while holding the
        // trace lock. Completion revalidates the opaque ticket after parsing.
        var details: [String: Any]?
        var pending: Data?
        var shape = shape
        if let ticket = start.ticket,
           let (chunks, omission, bodyLimit, received) = lock.withLock({ () -> (Data?, String?, Int, Int)? in
               guard export?.acceptsResponse(ticket) == true else { return nil }
               return export?.takeChunks(ticket)
           }) {
            details = HTTPRedaction.response(response, host: start.host, data: data ?? chunks,
                                             status: status, failed: error != nil, bodyLimit: bodyLimit,
                                             headerLimit: HTTPRedaction.detailHeaders, deferLargeBody: deferLargeBody)
            if details?["pending_redaction"] as? Bool == true { pending = data ?? chunks }
            if let omission, data == nil, error == nil {
                details?["omitted"] = "\(omission) Received \(received) bytes."
                details?["original_bytes"] = received
                details?["body_limit_bytes"] = bodyLimit
            }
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
                "time_ms": start.origin.wall, "duration_ms": milliseconds(duration), "bytes": max(0, bytes),
                "throttle_ms": milliseconds(throttle), "mock_delay_ms": milliseconds(mockDelay),
                "remaining_ms": milliseconds(max(.zero, duration - throttle - mockDelay)),
                "status": status, "mocked": ruleID != nil
            ]
            if let port = start.port, port != (start.scheme == "https" ? 443 : 80) { item["port"] = port }
            if let size = start.requestBytes { item["request_bytes"] = size }
            if let kind = start.requestKind { item["request_kind"] = kind }
            if let responseKind { item["response_kind"] = responseKind }
            if let error { item["error"] = "URL error \(error)" }
            if let ruleID { item["rule_id"] = ruleID }
            if let shape, inspectJSON, start.schemaEpoch == schemaGeneration { item["shape"] = shape }
            if let ticket = start.ticket {
                export?.complete(ticket, event: serial, response: details, source: pending,
                                 cancelled: error == URLError.cancelled.rawValue)
                if pending != nil { scheduleRedaction() }
            }
            if events.count >= capacity {
                let removed = events.removeFirst()
                export?.preserve(removed)
                dropped += 1
            }
            events.append(item)
        }
    }

    private struct Options: Decodable {
        var id, after, limit, status, delay_ms, ttl_seconds, from_id: Int?
        var capacity, per_host_capacity, memory_mib, body_limit_kib, offset: Int?
        var hosts: [String]?
        var pinned, metadata_only, chunked: Bool?
        var side, upload_id, chunk: String?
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
        guard fields.count <= 64 else { return false }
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
        let argumentLimit = name == "mock_set" ? 12 << 20 : (name == "mock_upload" ? 1 << 20 : 128 << 10)
        guard json.utf8.count <= argumentLimit,
              var args = try? JSONDecoder().decode(Options.self, from: Data(json.utf8)) else {
            return #"{"error":"Invalid or oversized diagnostics arguments."}"#
        }
        if name == "mock_set", let id = args.upload_id {
            let bytes = lock.withLock { () -> Data? in
                prune()
                guard upload?.id == id, upload?.source == args.from_id, args.body == nil, upload?.bytes.count == args.offset else { return nil }
                defer { upload = nil }
                return upload?.bytes
            }
            guard let bytes, let body = String(data:bytes, encoding:.utf8) else {
                return #"{"error":"Mock transfer expired or incomplete."}"#
            }
            args.body = body
        }
        // Validate away from the shared trace lock, even for multi-megabyte bodies.
        let mockData = name == "mock_set" ? Data((args.body ?? "{}").utf8) : Data()
        if name == "mock_set", !mockData.isEmpty {
            guard mockData.count <= HTTPRedaction.maxBody else {
                return #"{"error":"Mock body is \#(mockData.count) bytes. Limit is 5242880 bytes."}"#
            }
            guard HTTPRedaction.withinJSONBudget(mockData),
                  (try? JSONSerialization.jsonObject(with: mockData, options:.fragmentsAllowed)) != nil else {
                return #"{"error":"Invalid or overly complex JSON mock body."}"#
            }
        }
        let chunk = name == "mock_upload" ? args.chunk.flatMap { Data(base64Encoded: $0) } : nil
        var result = lock.withLock { () -> [String: Any] in
            prune()
            if (name == "mock_set" || name == "mock_upload"), let id = args.from_id, export?.details(id) == nil {
                if upload?.id == args.upload_id { upload = nil }
                return ["error":"Source capture expired, erased or evicted. Capture again."]
            }
            let delay = args.delay_ms ?? 0
            let ttl = args.ttl_seconds ?? 60
            let maxTTL = name == "curl_capture" && args.include_response == true ? 1800 : 300
            guard (0...10_000).contains(delay), (1...maxTTL).contains(ttl) else {
                return ["error": "Use 0–10000 ms delay and 1–\(maxTTL) s lifetime."]
            }
            switch name {
            case "trace_read": break
            case "curl_capture":
                guard let enabled = args.enabled else { return ["error": "Specify enabled."] }
                if !enabled { export = nil; expired = []; return ["enabled": false, "details_enabled": false] }
                let detail = args.include_response == true
                let hosts = (args.hosts ?? args.host.map { [$0] } ?? []).map { $0.lowercased() }
                let capacity = args.capacity ?? (detail ? 64 : 20)
                let perHost = args.per_host_capacity ?? capacity
                let memory = args.memory_mib ?? 16
                let kib = args.body_limit_kib ?? (detail ? 1024 : 16)
                guard !paused, let host = hosts.first, hosts.count <= (detail ? 8 : 1),
                      Set(hosts).count == hosts.count, hosts.allSatisfy({ value in
                          value.utf8.count <= 253 && value.range(of: #"^[a-z0-9][a-z0-9.-]{0,252}\z"#, options:.regularExpression) != nil
                      }), (1...200).contains(capacity), (1...capacity).contains(perHost),
                      (4...32).contains(memory), (1...(detail ? 5120 : 16)).contains(kib) else {
                    return ["error":"Resume capture and choose exact hosts and valid capture limits."]
                }
                expired = []
                let capture = RequestExport(host:host, seconds:ttl, includeResponse:detail, hosts:hosts,
                                            capacity:capacity, perHost:perHost, budget:memory << 20, bodyLimit:kib << 10)
                export = capture
                schedulePrune(after: ttl)
                return ["enabled":true, "host":host, "hosts":hosts, "ttl_seconds":ttl, "include_response":detail,
                        "capture_id":capture.captureID,
                        "details_enabled":detail, "capacity":capacity, "per_host_capacity":perHost,
                        "memory_mib":memory, "body_limit_kib":kib]
            case "network_pin":
                guard let id = args.id, let pin = args.pinned, export?.pin(id, pin) == true else {
                    return ["error":"Pin a retained detail before it expires."]
                }
                return ["id":id,"pinned":pin]
            case "network_chunk":
                guard let id = args.id, let side = args.side, ["request","response"].contains(side),
                      let offset = args.offset, let item = export?.details(id)?[side] as? [String:Any],
                      let body = item["body"] as? String, offset >= 0, offset < body.utf8.count else {
                    return ["error":"Capture expired, evicted or invalid offset."]
                }
                return ["body":body,"offset":offset]
            case "network_details":
                guard let id = args.id, let details = export?.details(id) else {
                    if let id = args.id {
                        if export?.pendingIDs.contains(id) == true { return ["error":"Body redaction is still in progress."] }
                        if expired.contains(id) { return ["error":"Capture expired. Capture the request again."] }
                        if export?.evicted.contains(id) == true { return ["error":"Details evicted by capture limits. Capture the request again."] }
                    }
                    return ["error":"No details available. Enable response capture for the host and repeat the request before expiry."]
                }
                return details
            case "export_curl":
                guard let id = args.id, let request = export?.request(id) else {
                    if let id = args.id, export?.pendingIDs.contains(id) == true { return ["error":"Body redaction is still in progress."] }
                    return ["error": "No request details. Enable cURL for the host and repeat the action before expiry."]
                }
                return request
            case "trace_clear":
                expired = []
                export = nil
                events.removeAll(keepingCapacity: true)
                dropped = 0
                clearedThrough = serial
                generation += 1
            case "trace_pause":
                guard let flag = args.paused else { return ["error": "Provide paused."] }
                if flag != paused { generation += 1 }
                if flag { export = nil; expired = [] }
                paused = flag
                if let inspect = args.inspect_json, inspect != inspectJSON {
                    inspectJSON = inspect
                    schemaGeneration += 1
                    if !inspect {
                        for index in events.indices { events[index].removeValue(forKey: "shape") }
                    }
                }
            case "mock_upload":
                guard let id = args.upload_id, UUID(uuidString:id) != nil, let offset = args.offset else {
                    return ["error":"Missing upload ID or offset."]
                }
                if args.enabled == false {
                    if upload?.id == id { upload = nil }
                    return ["discarded":true]
                }
                guard let chunk, !chunk.isEmpty, chunk.count <= HTTPRedaction.pageSize else { return ["error":"Invalid mock chunk."] }
                if offset == 0 {
                    upload = (id, args.from_id, Data(), .now.advanced(by:.seconds(30)))
                    schedulePrune(after:30)
                }
                guard upload?.id == id, upload?.source == args.from_id, upload?.bytes.count == offset, offset <= HTTPRedaction.maxBody - chunk.count else {
                    return ["error":"Out-of-order or oversized mock transfer."]
                }
                upload?.bytes.append(chunk)
                return ["offset":offset+chunk.count]
            case "mock_clear":
                if let expected = args.rule_id {
                    guard mocks.isEmpty || mocks.contains(where: { $0.stub.id == expected }) else {
                        return ["error": "A different rule is installed."]
                    }
                    mocks.removeAll { $0.stub.id == expected }
                } else {
                    upload = nil
                    mocks.removeAll()
                }
            case "mock_set":
                let id = args.rule_id ?? UUID().uuidString
                if let enabled = args.enabled {
                    guard let index = mocks.firstIndex(where: { $0.stub.id == id }), !mocks[index].claimed else {
                        return ["error":"Choose a live, unconsumed rule ID."]
                    }
                    mocks[index].enabled = enabled
                    break
                }
                guard let host = args.host?.lowercased(), let method = args.method?.uppercased(),
                      let path = args.path, let status = args.status,
                      ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"].contains(method),
                      (200...599).contains(status), !host.isEmpty, host.utf8.count <= 253,
                      host.range(of: #"^[a-z0-9][a-z0-9.-]{0,252}\z"#, options: .regularExpression) != nil,
                      id.range(of: #"^[a-zA-Z0-9_.-]{1,100}\z"#, options: .regularExpression) != nil,
                      path.hasPrefix("/"), path.utf8.count <= 1024,
                      !path.contains(where: { $0.isWhitespace || "*?#".contains($0) }) else {
                    return ["error": "Use an exact method, host, path, HTTP status and at most 5 MiB of test JSON."]
                }
                let query = args.query_params ?? [:]
                let headers = args.response_headers ?? [:]
                let conditions = args.request_headers ?? [:]
                let operation = args.operation_name
                guard Self.validFields(query, headers: false), Self.validFields(headers, headers: true),
                      Self.validFields(conditions, headers: true) else {
                    return ["error": "Invalid query or headers. Use up to 64 safe fields per map."]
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
                let body = method == "HEAD" || [204, 205, 304].contains(status) ? Data() : mockData
                let otherBytes = mocks.filter { !sameRoute($0) }.reduce(0) { $0 + $1.stub.data.count }
                guard otherBytes + body.count <= Self.mockBudget else { return ["error":"Combined mock bodies exceed 16 MiB."] }
                if let index = mocks.firstIndex(where: sameRoute) {
                    mocks.remove(at: index)
                } else if mocks.count >= 20 {
                    guard let index = mocks.lastIndex(where: { $0.once && $0.claimed }) else {
                        return ["error": "At most 20 response rules can be active at once."]
                    }
                    mocks.remove(at: index)
                }
                let stub = Stub(id: id, status: status, headers: headers, data: body,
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
                "large_bodies": true, "expired_ids":expired,
                "details_enabled": export?.includeResponse == true,
                "details_ids": export?.includeResponse == true ? export?.ids ?? [] : [],
                "coverage": "Simulator URLSession HTTP(S) tasks since launch. Redirects are combined. Opt-in details support data task callbacks and compatible async tasks. Delegate streams may lack bodies. Background sessions, WebKit, sockets and custom transports may be absent.",
                "delay_ms": throttle?.delay ?? 0, "offline": throttle?.offline ?? false
            ]
            if let export {
                state["capture_id"] = export.captureID
                state["curl_host"] = export.host
                state["curl_hosts"] = export.hosts
                state["capacity"] = export.capacity
                state["per_host_capacity"] = export.perHost
                state["body_limit_kib"] = export.bodyLimit >> 10
                state["memory_mib"] = export.budget >> 20
                if name == "trace_read", dropped > 0 { state["retained_events"] = export.retainedEvents }
                state["retained_bytes"] = export.retained
                state["pinned_ids"] = export.pins
                state["pending_ids"] = export.pendingIDs
                state["evicted_ids"] = export.evicted
                state["capture_rejected"] = export.rejected
                state["curl_ids"] = export.ids
                state["curl_seconds"] = max(1, Int(ContinuousClock.now.duration(to: export.expiry).components.seconds) + 1)
            }
            let summaries = mocks.map(\.summary)
            state["mocks"] = summaries
            state["mock"] = summaries.first
            return state
        }
        // Legacy peers still receive small inline messages. New peers fetch
        // larger strings by byte range outside the trace lock.
        if name == "network_chunk", var body = result["body"] as? String, let offset = args.offset {
            let total = body.utf8.count
            let end = min(total, offset + HTTPRedaction.pageSize)
            let encoded = body.withUTF8 { bytes in Data(bytes[offset..<end]).base64EncodedString() }
            result = ["offset":offset, "total":total, "chunk":encoded]
        } else if name == "network_details" || name == "export_curl" {
            for side in name == "network_details" ? ["request","response"] : [""] {
                guard var message = side.isEmpty ? result : result[side] as? [String:Any],
                      let body = message["body"] as? String else { continue }
                if args.metadata_only == true || (args.chunked == true && body.utf8.count > 128 * 1024) {
                    message["body_bytes"] = body.utf8.count
                    message["paged"] = true
                    message.removeValue(forKey:"body")
                    if side.isEmpty { result = message } else { result[side] = message }
                }
            }
        }
        guard let data = try? JSONSerialization.data(withJSONObject:result, options:.withoutEscapingSlashes) else {
            return #"{"error":"Unable to encode diagnostics."}"#
        }
        return String(decoding: data, as: UTF8.self)
    }
}
#endif

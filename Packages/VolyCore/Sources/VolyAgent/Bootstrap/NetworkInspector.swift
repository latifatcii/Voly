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
    private var mock: Rule?
    private var throttle: Throttle?
    private let capacity: Int

    init(capacity: Int = 512) { self.capacity = max(1, capacity) }

    struct Stub: Sendable {
        let id: String?
        let status: Int
        let data: Data
        let failure: URLError.Code?
        let delay: Int
    }

    private struct Rule {
        let method, host, path: String
        let stub: Stub
        let once: Bool
        let expires: ContinuousClock.Instant
        var hits = 0
        var claimed = false
        var active: Bool { !once || !claimed }
    }

    private struct Throttle {
        let delay: Int
        let offline: Bool
        let expires: ContinuousClock.Instant
    }

    struct Start: Sendable {
        let method, host, path: String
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
                for key in object.keys.sorted().prefix(48) where safeKey(key) && budget > 0 {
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

    func begin(_ request: URLRequest, upload: Bool = false) -> Start? {
        guard let url = request.url, let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = url.host?.lowercased() else { return nil }
        let method = request.httpMethod?.uppercased() ?? "GET"
        let path = url.path(percentEncoded: true)
        let raw = path.isEmpty ? "/" : path
        let (enabled, delay, epoch, schemaEpoch, ticket) = lock.withLock { () -> (Bool, Int, Int?, Int?, UUID?) in
            prune()
            return (!paused || mock?.active == true || throttle != nil, throttle?.delay ?? 0,
                    paused ? nil : generation, inspectJSON && !paused ? schemaGeneration : nil,
                    paused ? nil : export?.reserve(for: host))
        }
        guard enabled else { return nil }
        if let ticket {
            let details = RequestExport.sanitized(request, upload: upload)
            lock.withLock { export?.stage(ticket, details) }
        }
        return Start(method: Self.methods.contains(method) ? method : "OTHER",
                     host: String(host.prefix(253)), path: Self.route(raw), delay: delay,
                     epoch: epoch, schemaEpoch: schemaEpoch, ticket: ticket)
    }

    func discard(_ start: Start) {
        if let ticket = start.ticket { lock.withLock { export?.discard(ticket) } }
    }

    func shouldInspectJSON(_ start: Start) -> Bool {
        guard let epoch = start.schemaEpoch else { return false }
        return lock.withLock { epoch == schemaGeneration && start.epoch == generation && inspectJSON && !paused }
    }

    /// Reserve one-shot rules only once URLSession actually consults our
    /// protocol. A background transfer that cannot use it must not consume it.
    func claimStub(_ request: URLRequest) -> Stub? {
        guard let url = request.url, let host = url.host?.lowercased(),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        return lock.withLock {
            prune()
            if let rule = mock, rule.active, host == rule.host,
               request.httpMethod?.uppercased() == rule.method {
                let raw = url.path(percentEncoded: true)
                if (raw.isEmpty ? "/" : raw) == rule.path {
                    mock?.claimed = true
                    return rule.stub
                }
            }
            if throttle?.offline == true {
                return Stub(id: nil, status: 0, data: Data(), failure: .notConnectedToInternet, delay: 0)
            }
            return nil
        }
    }

    private func prune() {
        if let current = export, current.expiry <= .now { export = nil }
        if let current = mock, current.expires <= .now { mock = nil }
        if let current = throttle, current.expires <= .now { throttle = nil }
    }

    func finish(_ start: Start, status: Int, bytes: Int64, error: Int?, shape: String?, ruleID: String?) {
        let elapsed = start.time.duration(to: .now).components
        let millis = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
        lock.withLock {
            if let ruleID, mock?.stub.id == ruleID { mock?.hits += 1 }
            guard start.epoch == generation, !paused else { return }
            serial += 1
            var item: [String: Any] = [
                "id": serial, "method": start.method, "host": start.host, "path": start.path,
                "time_ms": start.wall, "duration_ms": millis, "bytes": max(0, bytes),
                "status": status, "mocked": ruleID != nil
            ]
            if let error { item["error"] = "URL error \(error)" }
            if let ruleID { item["rule_id"] = ruleID }
            if let shape, inspectJSON, start.schemaEpoch == schemaGeneration { item["shape"] = shape }
            if let ticket = start.ticket { export?.complete(ticket, event: serial) }
            if events.count >= capacity {
                if let oldest = events.removeFirst()["id"] as? Int { export?.discard(oldest) }
                dropped += 1
            }
            events.append(item)
        }
    }

    private struct Options: Decodable {
        var id, after, limit, status, delay_ms, ttl_seconds: Int?
        var method, host, path, body, rule_id: String?
        var enabled, paused, once, timeout, offline, inspect_json: Bool?
    }

    func handle(_ name: String, _ json: String) -> String {
        guard json.utf8.count <= 128 * 1024,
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
                if !enabled { export = nil; return ["enabled": false] }
                guard !paused, let host = args.host?.lowercased(), host.utf8.count <= 253,
                      host.range(of: #"^[a-z0-9][a-z0-9.-]{0,252}\z"#, options: .regularExpression) != nil else {
                    return ["error": "Resume capture and provide one exact host without a scheme or port."]
                }
                export = RequestExport(host: host, seconds: ttl)
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(ttl)) { [weak self] in
                    self?.lock.withLock { self?.prune() }
                }
                return ["enabled": true, "host": host, "ttl_seconds": ttl]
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
                if let expected = args.rule_id, let current = mock, current.stub.id != expected {
                    return ["error": "A different rule is installed."]
                }
                mock = nil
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
                let body = method == "HEAD" || [204, 205, 304].contains(status) ? "" : (args.body ?? "{}")
                let stub = Stub(id: id, status: status, data: Data(body.utf8),
                                failure: args.timeout == true ? .timedOut : nil, delay: delay)
                mock = Rule(method: method, host: host, path: path, stub: stub, once: args.once ?? true,
                            expires: .now.advanced(by: .seconds(ttl)))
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
                "observer_installed": NetworkTransport.observerInstalled,
                "coverage": "Simulator URLSession HTTP(S) tasks since launch. Redirects are combined. Optional JSON schema for supported callbacks. Background sessions, WebKit, sockets and custom transports may be absent.",
                "delay_ms": throttle?.delay ?? 0, "offline": throttle?.offline ?? false
            ]
            if let export {
                state["curl_host"] = export.host
                state["curl_ids"] = export.ids
                state["curl_seconds"] = max(1, Int(ContinuousClock.now.duration(to: export.expiry).components.seconds) + 1)
            }
            if let mock {
                state["mock"] = ["method": mock.method, "host": mock.host, "path": Self.route(mock.path),
                                 "hits": mock.hits, "rule_id": mock.stub.id ?? "", "active": mock.active, "status": mock.stub.status]
            }
            return state
        }
        guard let data = try? JSONSerialization.data(withJSONObject: result) else {
            return #"{"error":"Unable to encode diagnostics."}"#
        }
        return String(decoding: data, as: UTF8.self)
    }
}
#endif

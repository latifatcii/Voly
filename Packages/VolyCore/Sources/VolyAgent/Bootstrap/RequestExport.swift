#if targetEnvironment(simulator) || os(macOS)
import Foundation

/// Separate from the trace. Only the opaque ticket travels with a URLSession task.
/// The inspector holds its lock for each operation, including the expiry callback.
struct RequestExport {
    let host: String
    let expiry: ContinuousClock.Instant
    private var entries: [(ticket: UUID, event: Int?, request: [String: Any])] = []

    init(host: String, seconds: Int) {
        self.host = host
        expiry = .now.advanced(by: .seconds(seconds))
    }

    mutating func reserve(for target: String) -> UUID? {
        guard target == host, expiry > .now else { return nil }
        let ticket = UUID()
        if entries.count == 20 { entries.removeFirst() }
        entries.append((ticket, nil, [:]))
        return ticket
    }

    mutating func stage(_ ticket: UUID, _ request: [String: Any]) {
        guard let index = entries.firstIndex(where: { $0.ticket == ticket }) else { return }
        entries[index].request = request
    }

    mutating func complete(_ ticket: UUID, event: Int) {
        guard let index = entries.firstIndex(where: { $0.ticket == ticket }) else { return }
        entries[index].event = event
    }

    mutating func discard(_ ticket: UUID) { entries.removeAll { $0.ticket == ticket } }
    mutating func discard(_ event: Int) { entries.removeAll { $0.event == event } }
    var ids: [Int] { entries.compactMap(\.event) }
    func request(_ id: Int) -> [String: Any]? { entries.first { $0.event == id }?.request }

    private static func sensitive(_ key: String) -> Bool {
        let name = key.lowercased().filter { $0.isLetter || $0.isNumber }
        return ["auth", "cookie", "credential", "token", "secret", "passw", "passwd", "passcode",
                "session", "key", "signature", "csrf", "xsrf", "bearer", "jwt", "email", "phone",
                "address", "deviceid", "userid", "creditcard", "otp", "referer", "referrer"]
            .contains(where: name.contains) || ["sig", "code", "pwd", "pin", "cvv", "sid"].contains(name)
    }

    private static func fields(_ text: String, redacted: inout Bool) -> String {
        text.split(separator: "&", omittingEmptySubsequences: false).map { field in
            let key = String(field.prefix { $0 != "=" })
            guard sensitive(key.removingPercentEncoding ?? key) else { return String(field) }
            redacted = true
            return key + "=REDACTED"
        }.joined(separator: "&")
    }

    private static func json(_ value: Any, depth: Int, redacted: inout Bool) -> Any {
        if depth >= 24 { redacted = true; return "REDACTED" }
        if let object = value as? [String: Any] {
            var result: [String: Any] = [:]
            for (key, child) in object {
                if sensitive(key) { redacted = true; result[key] = "REDACTED" }
                else { result[key] = json(child, depth: depth + 1, redacted: &redacted) }
            }
            return result
        }
        if let list = value as? [Any] {
            return list.map { json($0, depth: depth + 1, redacted: &redacted) }
        }
        return value
    }

    static func sanitized(_ request: URLRequest, upload: Bool) -> [String: Any] {
        guard !upload else { return ["error": "Upload bodies are unavailable."] }
        guard let url = request.url, url.absoluteString.utf8.count <= 8192,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            return ["error": "Unsupported URL or URL over 8 KiB."]
        }
        var redacted = parts.user != nil || parts.password != nil
        parts.user = nil
        parts.password = nil
        parts.fragment = nil
        var hideSuffix = false
        parts.percentEncodedPath = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
            .map { part -> String in
                let raw = String(part)
                if hideSuffix && !raw.isEmpty { redacted = true; return "REDACTED" }
                let name = (raw.removingPercentEncoding ?? raw).lowercased()
                if sensitive(name) || ["invite", "reset", "verify", "activation", "magic-link", "login"].contains(name) {
                    hideSuffix = true
                }
                return raw
            }.joined(separator: "/")
        if let query = parts.percentEncodedQuery {
            parts.percentEncodedQuery = fields(query, redacted: &redacted)
        }
        guard let address = parts.string else { return ["error": "Unsupported URL."] }
        var headers: [String: String] = [:]
        var budget = 16 * 1024
        for (key, value) in request.allHTTPHeaderFields ?? [:] {
            if sensitive(key) { redacted = true; continue }
            if ["host", "connection", "content-length", "transfer-encoding"].contains(key.lowercased()) { continue }
            budget -= key.utf8.count + value.utf8.count
            guard budget >= 0 else { return ["error": "Headers over 16 KiB."] }
            headers[key] = value
        }
        var result: [String: Any] = ["method": request.httpMethod ?? "GET", "url": address, "headers": headers]
        if let data = request.httpBody, !data.isEmpty {
            guard data.count <= 16 * 1024, let text = String(data: data, encoding: .utf8), !text.contains("\0") else {
                return ["error": "Cannot export a binary body or a body over 16 KiB."]
            }
            let mime = request.value(forHTTPHeaderField: "Content-Type")?.lowercased()
                .split(separator: ";").first?.trimmingCharacters(in: .whitespaces) ?? ""
            if mime == "application/x-www-form-urlencoded" {
                result["body"] = fields(text, redacted: &redacted)
            } else if (mime.isEmpty || mime == "application/json" || mime.hasSuffix("+json")),
                      let parsed = try? JSONSerialization.jsonObject(with: data) {
                var changed = false
                let cleaned = json(parsed, depth: 0, redacted: &changed)
                if changed {
                    guard let encoded = try? JSONSerialization.data(withJSONObject: cleaned, options: [.sortedKeys]) else {
                        return ["error": "Cannot redact this request body."]
                    }
                    redacted = true
                    result["body"] = String(decoding: encoded, as: UTF8.self)
                } else { result["body"] = text }
            } else {
                return ["error": "Only JSON and form request bodies can be exported."]
            }
        } else if request.httpBodyStream != nil || (Int(request.value(forHTTPHeaderField: "Content-Length") ?? "") ?? 0) > 0 {
            return ["error": "The body is streamed or unavailable. Voly will not read the stream."]
        }
        result["redacted"] = redacted
        return result
    }
}
#endif

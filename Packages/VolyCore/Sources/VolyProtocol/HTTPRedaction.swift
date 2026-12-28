import Foundation

/// Sanitizes opt-in HTTP exchanges before the agent or host retains them.
/// Input bodies must be complete. Partial, binary and unsupported bodies are omitted.
public enum HTTPRedaction {
    public static func sensitive(_ key: String) -> Bool {
        let name = key.lowercased().filter { $0.isLetter || $0.isNumber }
        return ["auth", "cookie", "credential", "token", "secret", "private", "passw", "passwd", "passcode",
                "session", "key", "signature", "csrf", "xsrf", "bearer", "jwt", "email", "phone",
                "address", "deviceid", "userid", "creditcard", "otp", "referer", "referrer"]
            .contains(where: name.contains) || ["sig", "code", "pwd", "pin", "cvv", "sid"].contains(name)
    }

    /// Free text, signed links and nested URL values can carry secrets even
    /// when their *outer* field is innocuous, e.g. an image or Location URL.
    private static let markers = try! NSRegularExpression(
        pattern: #"(?i)(?:\b(?:bearer|basic)\s+\S|https?://[^\s/?#]*@|/(?:reset|invite|verify|magic-link|activation)/[^?#\s]|\beyJ[\w-]+\.[\w-]+\.[\w-]+|-----BEGIN [^-\n]*PRIVATE KEY-----)"#
    )

    // Scan each possible name only once. A pattern with wildcards on both
    // sides of "token" can backtrack quadratically on a long plain-text body.
    private static let assignments = try! NSRegularExpression(pattern: #"(?<![\w.-])([\w.-]++)["']?\s*+[=:]"#)

    private static func containsCredentials(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        if markers.firstMatch(in: text, range: range) != nil { return true }
        guard text.contains(":") || text.contains("=") else { return false }
        var found = false
        assignments.enumerateMatches(in: text, range: range) { match, _, stop in
            guard let match, let name = Range(match.range(at: 1), in: text), sensitive(String(text[name])) else { return }
            found = true
            stop.pointee = true
        }
        return found
    }

    public static func sensitiveValue(_ value: String) -> Bool {
        var text = value
        // Nested URLs may themselves contain percent-encoded values.
        for depth in 0...2 {
            if containsCredentials(text) { return true }
            guard depth < 2, text.contains("%"), let decoded = text.removingPercentEncoding else { break }
            text = decoded
        }
        return false
    }

    private static func fields(_ text: String, redacted: inout Bool) -> String {
        text.split(separator: "&", omittingEmptySubsequences: false).map { field in
            guard !field.isEmpty else { return "" }
            let parts = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(parts[0])
            if sensitiveValue(key) { redacted = true; return "REDACTED" }
            let value = parts.count > 1 ? parts[1].replacingOccurrences(of: "+", with: " ") : ""
            guard sensitive(key.removingPercentEncoding ?? key) || sensitiveValue(value) else { return String(field) }
            redacted = true
            return key + "=REDACTED"
        }.joined(separator: "&")
    }

    private static func json(_ value: Any, depth: Int, redacted: inout Bool) -> Any {
        if depth >= 24 { redacted = true; return "REDACTED" }
        if let object = value as? [String: Any] {
            var result: [String: Any] = [:]
            for (key, child) in object {
                if sensitiveValue(key) { redacted = true; continue }
                if sensitive(key) { redacted = true; result[key] = "REDACTED" }
                else { result[key] = json(child, depth: depth + 1, redacted: &redacted) }
            }
            return result
        }
        if let list = value as? [Any] {
            return list.map { json($0, depth: depth + 1, redacted: &redacted) }
        }
        if let text = value as? String, sensitiveValue(text) {
            redacted = true
            return "REDACTED"
        }
        return value
    }

    /// Only process the body once complete. Truncating raw JSON before
    /// parsing would make the redaction boundary unreliable.
    private static func body(_ data: Data, mime: String, limit: Int, allowText: Bool,
                             redacted: inout Bool, into result: inout [String: Any]) {
        guard data.count <= limit else {
            result["omitted"] = "Body exceeds \(limit / 1024) KiB."
            return
        }
        guard let text = String(data: data, encoding: .utf8),
              !text.unicodeScalars.contains(where: {
                  $0.value < 32 && ![9, 10, 13].contains($0.value) || (127...159).contains($0.value)
              }) else {
            result["omitted"] = "Binary or non-UTF-8 body."
            return
        }
        let cleaned: String
        if mime == "application/x-www-form-urlencoded" {
            cleaned = fields(text, redacted: &redacted)
        } else if (mime.isEmpty || mime == "application/json" || mime.hasSuffix("+json") || (allowText && mime == "text/plain")),
                  let parsed = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
            var changed = false
            let object = json(parsed, depth: 0, redacted: &changed)
            // JSONSerialization collapses duplicate object keys. Avoid
            // returning raw text that could still contain a shadowed secret.
            if changed || sensitiveValue(text) {
                guard let encoded = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes]) else {
                    result["omitted"] = "Cannot redact this JSON safely."
                    return
                }
                redacted = true
                cleaned = String(decoding: encoded, as: UTF8.self)
            } else { cleaned = text }
        } else if allowText && mime == "text/plain" {
            if sensitiveValue(text) { redacted = true; cleaned = "REDACTED" }
            else { cleaned = text }
        } else {
            result["omitted"] = "Unsupported content type or invalid JSON."
            return
        }
        guard cleaned.utf8.count <= limit else {
            result["omitted"] = "Redacted body exceeds \(limit / 1024) KiB."
            return
        }
        result["body"] = cleaned
    }

    private static func headers(_ fields: [AnyHashable: Any], request: Bool, redacted: inout Bool) -> [String: String]? {
        var headers: [String: String] = [:]
        var budget = 16 * 1024
        for (key, raw) in fields {
            guard let name = key as? String, let value = raw as? String else { redacted = true; continue }
            if sensitive(name) { redacted = true; continue }
            if request && ["host", "connection", "content-length", "transfer-encoding"].contains(name.lowercased()) { continue }
            budget -= name.utf8.count + value.utf8.count
            guard budget >= 0 else { return nil }
            if sensitiveValue(value) || value.rangeOfCharacter(from: .controlCharacters) != nil {
                redacted = true
                continue
            }
            headers[name] = value
        }
        return headers
    }

    public static func sanitized(_ request: URLRequest, upload: Bool = false, includeResponse: Bool = false) -> [String: Any] {
        guard let url = request.url, url.absoluteString.utf8.count <= 8192,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            return ["omitted": "Unsupported URL or URL over 8 KiB.", "headers": [String: String](), "redacted": true]
        }
        var redacted = parts.user != nil || parts.password != nil
        parts.user = nil
        parts.password = nil
        parts.fragment = nil
        var hideSuffix = false
        parts.percentEncodedPath = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
            .map { part -> String in
                let raw = String(part)
                if hideSuffix && !raw.isEmpty || sensitiveValue(raw) { redacted = true; return "REDACTED" }
                let name = (raw.removingPercentEncoding ?? raw).lowercased()
                if sensitive(name) || ["invite", "reset", "verify", "activation", "magic-link", "login"].contains(name) {
                    hideSuffix = true
                }
                return raw
            }.joined(separator: "/")
        if let query = parts.percentEncodedQuery {
            parts.percentEncodedQuery = fields(query, redacted: &redacted)
        }
        guard let address = parts.string else { return ["omitted": "Unsupported URL.", "redacted": true] }
        let mime = request.value(forHTTPHeaderField: "Content-Type")?.lowercased()
            .split(separator: ";").first?.trimmingCharacters(in: .whitespaces) ?? ""
        let headerFields = headers(request.allHTTPHeaderFields ?? [:], request: true, redacted: &redacted)
        var result: [String: Any] = ["method": request.httpMethod ?? "GET", "url": address,
                                     "headers": headerFields ?? [:]]
        if !mime.isEmpty && !sensitiveValue(mime) && mime.utf8.count <= 128 { result["mime"] = mime }
        if headerFields == nil {
            result["omitted"] = "Headers over 16 KiB."
        } else if upload {
            result["omitted"] = "Upload bodies are unavailable."
        } else if let data = request.httpBody, !data.isEmpty {
            body(data, mime: mime, limit: 16 * 1024, allowText: includeResponse, redacted: &redacted, into: &result)
        } else if request.httpBodyStream != nil || (Int(request.value(forHTTPHeaderField: "Content-Length") ?? "") ?? 0) > 0 {
            result["omitted"] = "The body is streamed or unavailable. Voly will not read the stream."
        }
        result["redacted"] = redacted
        return result
    }

    public static func response(_ http: HTTPURLResponse?, host: String, data: Data?, status: Int, failed: Bool) -> [String: Any] {
        var result: [String: Any] = ["status": status, "headers": [String: String](), "redacted": false]
        guard let http else {
            result["omitted"] = "No HTTP response."
            return result
        }
        guard http.url?.host?.lowercased() == host else {
            result["omitted"] = "Response redirected outside the capture host."
            return result
        }
        var redacted = false
        let mime = http.mimeType?.lowercased() ?? ""
        if !mime.isEmpty && !sensitiveValue(mime) && mime.utf8.count <= 128 { result["mime"] = mime }
        if let fields = headers(http.allHeaderFields, request: false, redacted: &redacted) {
            result["headers"] = fields
        } else {
            result["headers_omitted"] = "Headers over 16 KiB."
        }
        if failed {
            result["omitted"] = "Transfer failed before a complete body arrived."
        } else if let data {
            if !data.isEmpty {
                body(data, mime: mime, limit: 256 * 1024, allowText: true, redacted: &redacted, into: &result)
            }
        } else if ![204, 205, 304].contains(status) {
            result["omitted"] = "Body unavailable for this URLSession transport."
        }
        result["redacted"] = redacted
        return result
    }
}

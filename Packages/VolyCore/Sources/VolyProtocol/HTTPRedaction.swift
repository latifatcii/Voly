import Foundation

/// Sanitizes opt-in HTTP exchanges before the agent or host retains them.
/// Input bodies must be complete. Partial, binary and unsupported bodies are omitted.
public enum HTTPRedaction {
    /// Bounds are bytes of UTF-8. Only opted-in detail sessions use the larger limits.
    public static let maxBody = 5 * 1024 * 1024
    public static let defaultBody = 1024 * 1024
    public static let detailHeaders = 64 * 1024
    public static let pageSize = 384 * 1024
    // Bound object-graph amplification from adversarial deeply nested or dense arrays.
    public static func withinJSONBudget(_ data: Data) -> Bool {
        return data.withUnsafeBytes { raw in
            var string = false, escape = false, nodes = 0, depth = 0
            for byte in raw.bindMemory(to: UInt8.self) {
                if string {
                    if escape { escape = false }
                    else if byte == 92 { escape = true }
                    else if byte == 34 { string = false }
                } else if byte == 34 { string = true }
                else if byte == 91 || byte == 123 || byte == 44 {
                    if byte != 44 { depth += 1 }
                    nodes += 1
                    if nodes > 200_000 || depth > 128 { return false }
                } else if byte == 93 || byte == 125 { depth -= 1 }
            }
            return true
        }
    }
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

    // Darwin's JSONSerialization writer can retain a full extra allocation
    // per large non-ASCII string. Use the Swift writer for sanitized values,
    // preserving the parser's numeric types, including unsigned IDs.
    private enum SanitizedJSON: Encodable {
        case object([String: SanitizedJSON]), array([SanitizedJSON])
        case string(String), number(NSNumber), null

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .object(let fields): try container.encode(fields)
            case .array(let elements): try container.encode(elements)
            case .string(let text): try container.encode(text)
            case .null: try container.encodeNil()
            case .number(let value):
                if CFGetTypeID(value) == CFBooleanGetTypeID() {
                    try container.encode(value.boolValue)
                } else if let decimal = value as? NSDecimalNumber {
                    try container.encode(decimal.decimalValue)
                } else {
                    switch String(cString: value.objCType) {
                    case "f", "d": try container.encode(value.doubleValue)
                    case "Q", "L", "I", "S", "C": try container.encode(value.uint64Value)
                    default: try container.encode(value.int64Value)
                    }
                }
            }
        }
    }

    private static func json(_ value: Any, depth: Int, redacted: inout Bool) -> SanitizedJSON {
        if depth >= 24 { redacted = true; return .string("REDACTED") }
        if let object = value as? [String: Any] {
            var result: [String: SanitizedJSON] = [:]
            for (key, child) in object {
                if sensitiveValue(key) { redacted = true; continue }
                if sensitive(key) { redacted = true; result[key] = .string("REDACTED") }
                else { result[key] = json(child, depth: depth + 1, redacted: &redacted) }
            }
            return .object(result)
        }
        if let list = value as? [Any] {
            return .array(list.map { json($0, depth: depth + 1, redacted: &redacted) })
        }
        if let text = value as? String {
            if sensitiveValue(text) { redacted = true; return .string("REDACTED") }
            return .string(text)
        }
        if let number = value as? NSNumber { return .number(number) }
        return .null
    }

    /// Only process the body once complete. Truncating raw JSON before
    /// parsing would make the redaction boundary unreliable.
    private static func body(_ data: Data, mime: String, limit: Int, allowText: Bool,
                             deferLargeBody: Bool = false, redacted: inout Bool, into result: inout [String: Any]) {
        result["original_bytes"] = data.count
        result["body_limit_bytes"] = limit
        guard data.count <= limit else {
            result["omitted"] = "Body is \(data.count) bytes, exceeding the \(limit)-byte limit."
            return
        }
        if deferLargeBody, allowText, data.count > 64 * 1024 {
            guard mime.isEmpty || (result["mime"] as? String == mime &&
                  (mime == "application/json" || mime.hasSuffix("+json") || mime == "text/plain" ||
                   mime == "application/x-www-form-urlencoded")) else {
                result["omitted"] = "Unsupported content type."
                return
            }
            // This marker is consumed within the agent. No body value is
            // attached to the exportable metadata before redaction.
            result["pending_redaction"] = true
            return
        }
        // Count raw delimiters before splitting: even empty fields would
        // otherwise allocate millions of substrings for a small body.
        if mime == "application/x-www-form-urlencoded" {
            var fields = 1
            for byte in data where byte == 38 {
                fields += 1
                if fields > 8192 {
                    result["omitted"] = "Form exceeds 8192 fields (\(data.count) bytes)."
                    return
                }
            }
        }
        guard let text = String(data: data, encoding: .utf8),
              !text.unicodeScalars.contains(where: {
                  $0.value < 32 && ![9, 10, 13].contains($0.value) || (127...159).contains($0.value)
              }) else {
            result["omitted"] = "Binary or non-UTF-8 body."
            return
        }
        guard withinJSONBudget(data) else {
            result["omitted"] = "Too complex to redact safely (\(data.count) bytes, 200,000 nodes or 128 levels)."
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
            if changed || text.contains("\\") || sensitiveValue(text) {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                guard let encoded = try? encoder.encode(object) else {
                    result["omitted"] = "Cannot redact this JSON safely."
                    return
                }
                redacted = true
                cleaned = String(decoding: encoded, as: UTF8.self)
            } else { cleaned = text }
        } else if allowText && mime == "text/plain" {
            let first = text.first { !$0.isWhitespace }
            guard first != "{", first != "[" else {
                result["omitted"] = "Malformed JSON cannot be redacted safely."
                return
            }
            if sensitiveValue(text) { redacted = true; cleaned = "REDACTED" }
            else { cleaned = text }
        } else {
            result["omitted"] = "Unsupported content type or invalid JSON."
            return
        }
        guard cleaned.utf8.count <= limit else {
            result["omitted"] = "Redacted body is \(cleaned.utf8.count) bytes, exceeding the \(limit)-byte limit."
            return
        }
        result["body_bytes"] = cleaned.utf8.count
        result["body"] = cleaned
    }

    private static func headers(_ fields: [AnyHashable: Any], request: Bool, limit: Int, redacted: inout Bool) -> [String: String]? {
        var headers: [String: String] = [:]
        var budget = limit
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

    public static func redactedBody(_ data: Data, mime: String, limit: Int) -> [String: Any] {
        var result: [String: Any] = [:]
        var redacted = false
        body(data, mime: mime, limit: limit, allowText: true, redacted: &redacted, into: &result)
        if redacted { result["redacted"] = true }
        return result
    }

    public static func sanitized(_ request: URLRequest, upload: Bool = false, includeResponse: Bool = false, bodyLimit: Int = 16 * 1024, headerLimit: Int = 16 * 1024, deferLargeBody: Bool = false) -> [String: Any] {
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
        let headerFields = headers(request.allHTTPHeaderFields ?? [:], request: true, limit: headerLimit, redacted: &redacted)
        var result: [String: Any] = ["method": request.httpMethod ?? "GET", "url": address,
                                     "headers": headerFields ?? [:]]
        if !mime.isEmpty && !sensitiveValue(mime) && mime.utf8.count <= 128 { result["mime"] = mime }
        if let body = request.httpBody, !upload { result["original_bytes"] = body.count }
        if headerFields == nil {
            result["omitted"] = "Headers exceed \(headerLimit) bytes."
        } else if upload {
            result["omitted"] = "Upload bodies are unavailable."
        } else if let data = request.httpBody, !data.isEmpty {
            body(data, mime: mime, limit: bodyLimit, allowText: includeResponse, deferLargeBody: deferLargeBody,
                 redacted: &redacted, into: &result)
        } else if request.httpBodyStream != nil || (Int(request.value(forHTTPHeaderField: "Content-Length") ?? "") ?? 0) > 0 {
            result["omitted"] = "The body is streamed or unavailable. Voly will not read the stream."
        }
        result["redacted"] = redacted
        return result
    }

    public static func response(_ http: HTTPURLResponse?, host: String, data: Data?, status: Int, failed: Bool, bodyLimit: Int = 256 * 1024, headerLimit: Int = 16 * 1024, deferLargeBody: Bool = false) -> [String: Any] {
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
        if let fields = headers(http.allHeaderFields, request: false, limit: headerLimit, redacted: &redacted) {
            result["headers"] = fields
        } else {
            result["headers_omitted"] = "Headers exceed \(headerLimit) bytes."
        }
        if failed {
            result["omitted"] = "Transfer failed before a complete body arrived."
        } else if let data {
            if !data.isEmpty {
                body(data, mime: mime, limit: bodyLimit, allowText: true, deferLargeBody: deferLargeBody,
                     redacted: &redacted, into: &result)
            }
        } else if ![204, 205, 304].contains(status) {
            result["omitted"] = "Body unavailable for this URLSession transport."
        }
        result["redacted"] = redacted
        return result
    }
}

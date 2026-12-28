import Foundation
import os

/// Compile once per change, then reuse the predicates across the trace. A
/// missing capture is unknown, even for "doesn't contain" and "not equal".
public struct NetworkFilterEngine: Sendable {
    private let filter: NetworkFilter
    private let rules: [Rule]
    private let find: NetworkSearchEngine?
    public var timedOut: Bool { find?.timedOut == true || rules.contains { $0.pattern?.timedOut == true } }

    public init(_ filter: NetworkFilter) throws {
        try filter.checkLimits()
        self.filter = filter
        find = try filter.find.map(NetworkSearchEngine.init)
        rules = try filter.rules.filter(\.enabled).map(Rule.init)
    }

    public func matches(_ event: JSONValue, exchange: JSONValue? = nil) -> Bool {
        guard !Task.isCancelled,
              filter.schemes.isEmpty || filter.schemes.contains(event["scheme"]?.stringValue?.lowercased() ?? ""),
              filter.methods.isEmpty || filter.methods.contains(event["method"]?.stringValue?.uppercased() ?? ""),
              filter.statuses.isEmpty || filter.statuses.contains(Int((event["status"]?.intValue ?? 0) / 100)),
              NetworkAnalysis.matches(event, query: filter.query) else { return false }
        for flag in filter.flags {
            switch flag {
            case "slow": if (event["duration_ms"]?.doubleValue ?? 0) <= 500 { return false }
            case "failed":
                if (event["status"]?.intValue ?? 0) < 400 && event["error"]?.stringValue?.isEmpty != false { return false }
            default: if event[flag] != true { return false }
            }
        }
        let row = NetworkRow(event, exchange)
        if !filter.types.isEmpty, row.types.isDisjoint(with: filter.types) { return false }
        if !rules.isEmpty {
            let result = filter.matchAny ? rules.contains { $0.matches(row) } : rules.allSatisfy { $0.matches(row) }
            guard result && !timedOut else { return false }
        }
        guard let find else { return true }
        return !find.metadataFields(event).isEmpty || !find.hits(event, exchange: exchange, limit: 1).isEmpty
    }

    private struct Rule: Sendable {
        let field: NetworkField
        let op: NetworkOperator
        let threshold: Double?
        let pattern: NetworkPattern?

        init(_ rule: NetworkFilterRule) throws {
            field = rule.field
            op = rule.op
            guard !rule.value.isEmpty else { throw NetworkFilterError("Enter a value for \(field.title).") }
            if field.isNumeric {
                guard [.equals, .notEquals, .greater, .greaterOrEqual, .less, .lessOrEqual].contains(op) else {
                    throw NetworkFilterError("Choose a numeric comparison for \(field.title).")
                }
                threshold = try Self.number(rule.value, field)
                pattern = nil
            } else {
                threshold = nil
                pattern = try NetworkPattern(rule.value, op: op, caseSensitive: rule.caseSensitive)
            }
        }

        private static func number(_ raw: String, _ field: NetworkField) throws -> Double {
            let text = raw.lowercased().trimmingCharacters(in: .whitespaces)
            let digits = text.prefix { $0.isASCII && ($0.isNumber || $0 == ".") }
            let unit = text.dropFirst(digits.count).trimmingCharacters(in: .whitespaces)
            let scale: Double?
            switch field {
            case .requestSize, .responseSize:
                scale = ["":1, "b":1, "kb":1024, "kib":1024, "mb":1048576, "mib":1048576][unit]
            case .duration: scale = ["":1, "ms":1, "s":1000][unit]
            default: scale = unit.isEmpty && !digits.contains(".") ? 1 : nil
            }
            guard let scale, let value = Double(digits), (value * scale).isFinite else {
                throw NetworkFilterError("Enter a valid number for \(field.title).")
            }
            return value * scale
        }

        func matches(_ row: NetworkRow) -> Bool {
            if let threshold {
                guard let value = row.number(field), value.isFinite, value >= 0 else { return false }
                switch op {
                case .equals: return value == threshold
                case .notEquals: return value != threshold
                case .greater: return value > threshold
                case .greaterOrEqual: return value >= threshold
                case .less: return value < threshold
                case .lessOrEqual: return value <= threshold
                default: return false
                }
            }
            guard let pattern, let values = row.values(field) else { return false }
            let negative = [.notEquals, .notContains, .notRegex, .notWildcard].contains(op)
            // Negate the combined predicate, never the individual pairs. For
            // example, one excluded header outweighs any number of other ones.
            let found = values.contains { !pattern.ranges(in: $0, limit: 1).isEmpty }
            return !pattern.timedOut && !Task.isCancelled && found != negative
        }
    }
}

/// Coordinates are UTF-16 offsets in the original sanitized field, matching
/// NSTextView. Never search JSON-serialized headers or a pretty-printed body.
public struct NetworkSearchEngine: Sendable {
    private let fields: [NetworkField]
    private let pattern: NetworkPattern
    public var timedOut: Bool { pattern.timedOut }

    public init(_ search: NetworkSearch) throws {
        guard !search.text.isEmpty, search.text.utf8.count <= 512 else {
            throw NetworkFilterError("Enter a search pattern of 1–512 bytes.")
        }
        guard search.fields.isSubset(of: NetworkField.searchable),
              [.contains, .wildcard, .regex].contains(search.mode) else {
            throw NetworkFilterError("Choose searchable fields and text, wildcard or regex matching.")
        }
        fields = NetworkField.searchable.filter { search.fields.isEmpty || search.fields.contains($0) }
        pattern = try NetworkPattern(search.text, op: search.mode, caseSensitive: search.caseSensitive,
                                     search: true, wholeWord: search.wholeWord)
    }

    /// Metadata has no text coordinates in a body or URL.
    public func metadataFields(_ event: JSONValue) -> [NetworkField] {
        fields.filter { field in
            guard field == .method || field == .status else { return false }
            let value = field == .method ? event["method"]?.stringValue : event["status"]?.intValue.map(String.init)
            guard let value else { return false }
            return !pattern.ranges(in:value, limit:1).isEmpty
        }
    }

    public func hits(_ event: JSONValue, exchange: JSONValue?, limit: Int) -> [NetworkHit] {
        guard let id = event["id"]?.intValue, limit > 0, !timedOut else { return [] }
        let row = NetworkRow(event, exchange)
        let count = min(limit, 5000)
        var hits: [NetworkHit] = []
        func append(_ value: String, field: NetworkField, index: Int? = nil, name: Bool = false) {
            guard hits.count < count, !value.isEmpty else { return }
            let text = value as NSString
            for range in pattern.ranges(in: value, limit: count - hits.count) {
                let (snippet, snippetRange) = Self.excerpt(text, range: range)
                hits.append(NetworkHit(eventID: id, field: field, index: index, isName: name,
                                       range: range, snippet: snippet, snippetRange: snippetRange))
            }
        }
        for field in fields where field != .method && field != .status {
            guard hits.count < count, !timedOut, !Task.isCancelled else { break }
            if let pairs = row.pairs(field) {
                for (index, pair) in pairs.enumerated() {
                    guard hits.count < count, !timedOut, !Task.isCancelled else { break }
                    append(pair.0, field: field, index: index, name: true)
                    append(pair.1, field: field, index: index)
                }
            } else if let value = row.text(field) {
                append(value, field: field)
            }
        }
        return timedOut || Task.isCancelled ? [] : hits
    }

    private static func excerpt(_ text: NSString, range: NSRange) -> (String, NSRange) {
        var start = max(0, range.location - 40)
        var end = min(text.length, range.location + min(range.length, 80) + 40)
        if start > 0, CFStringIsSurrogateLowCharacter(text.character(at: start)) { start -= 1 }
        if end < text.length, CFStringIsSurrogateHighCharacter(text.character(at: end - 1)) { end += 1 }
        let left = start == 0 ? "" : "…"
        let right = end == text.length ? "" : "…"
        let slice = text.substring(with: NSRange(location: start, length: end - start))
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
        return (left + slice + right, NSRange(location: range.location - start + left.utf16.count,
                                               length: min(range.length, end - range.location)))
    }

    public static func headers(_ message: JSONValue) -> [(String, String)] {
        (message["headers"]?.objectValue ?? [:]).compactMap { name, value in
            value.stringValue.map { (name, $0) }
        }.sorted {
            let order = $0.0.localizedCaseInsensitiveCompare($1.0)
            return order == .orderedSame ? $0.0 < $1.0 : order == .orderedAscending
        }
    }

    public static func url(_ event: JSONValue, exchange: JSONValue?) -> String {
        if let address = exchange?["request"]?["url"]?.stringValue { return address }
        let scheme = event["scheme"]?.stringValue ?? ""
        let prefix = scheme.isEmpty ? "" : scheme + "://"
        let port = event["port"]?.intValue ?? 0
        let standard = (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
        let suffix = port > 0 && !standard ? ":\(port)" : ""
        return prefix + (event["host"]?.stringValue ?? "") + suffix + (event["path"]?.stringValue ?? "")
    }
}

private struct NetworkRow {
    let event: JSONValue
    let exchange: JSONValue?
    var request: JSONValue? { exchange?["request"] }
    var response: JSONValue? { exchange?["response"] }

    init(_ event: JSONValue, _ exchange: JSONValue?) {
        self.event = event
        self.exchange = exchange?["id"] == nil || exchange?["id"] == event["id"] ? exchange : nil
    }

    func number(_ field: NetworkField) -> Double? {
        switch field {
        case .port:
            if let port = event["port"]?.doubleValue, port > 0 { return port }
            return ["http": 80, "https": 443][event["scheme"]?.stringValue ?? ""]
        case .status: return event["status"]?.doubleValue
        case .duration: return event["duration_ms"]?.doubleValue
        case .responseSize: return event["bytes"]?.doubleValue
        case .id: return event["id"]?.doubleValue
        case .requestSize:
            if let size = event["request_bytes"]?.doubleValue, size >= 0 { return size }
            guard let request else { return nil }
            if let original = request["original_bytes"]?.doubleValue, original >= 0 { return original }
            guard request["omitted"] == nil else { return nil }
            if let retained = request["body_bytes"]?.doubleValue, retained >= 0 { return retained }
            return Double(request["body"]?.stringValue?.utf8.count ?? 0)
        default: return nil
        }
    }

    func pairs(_ field: NetworkField) -> [(String, String)]? {
        switch field {
        case .requestHeaders, .responseHeaders:
            guard let message = field == .requestHeaders ? request : response,
                  let headers = message["headers"]?.objectValue, message["headers_omitted"] == nil,
                  !headers.isEmpty || message["omitted"] == nil else { return nil }
            return NetworkSearchEngine.headers(message)
        case .query:
            if let rows = request?["query"]?.arrayValue {
                guard !rows.isEmpty || request?["url"]?.stringValue != nil else { return nil }
                return rows.compactMap { pair in
                    guard let name = pair["name"]?.stringValue else { return nil }
                    return (name, pair["value"]?.stringValue ?? "")
                }
            }
            guard let url = request?["url"]?.stringValue else { return nil }
            return URLComponents(string: url)?.queryItems?.map { ($0.name, $0.value ?? "") } ?? []
        default: return nil
        }
    }

    func values(_ field: NetworkField) -> [String]? {
        if let pairs = pairs(field) {
            let separator = field == .query ? "=" : ": "
            var values = pairs.flatMap { [$0.0, $0.1, $0.0 + separator + $0.1] }
            if field == .query, let url = request?["url"]?.stringValue,
               let raw = URLComponents(string: url)?.percentEncodedQuery { values.append(raw) }
            return values
        }
        return text(field).map { [$0] }
    }

    func text(_ field: NetworkField) -> String? {
        switch field {
        case .route: return NetworkAnalysis.route(event)
        case .httpVersion: return event["http_version"]?.stringValue
        case .url: return NetworkSearchEngine.url(event, exchange: exchange)
        case .host, .method, .scheme: return event[field.rawValue]?.stringValue
        case .color, .note, .error: return event[field.rawValue]?.stringValue ?? ""
        case .path:
            if let url = request?["url"]?.stringValue, let parts = URLComponents(string: url) {
                return parts.percentEncodedPath.isEmpty ? "/" : parts.percentEncodedPath
            }
            return event["path"]?.stringValue
        case .requestBody: return request?["body"]?.stringValue
        case .responseBody: return response?["body"]?.stringValue
        case .requestType: return Self.mime(request)
        case .responseType: return Self.mime(response)
        case .operation:
            if let name = request?["operation_name"]?.stringValue { return name }
            guard (request?["method"] ?? event["method"]) == "GET" else { return nil }
            return pairs(.query)?.first { $0.0 == "operationName" }?.1
        default: return nil
        }
    }

    private static func mime(_ message: JSONValue?) -> String? {
        let headers = message?["headers"]?.objectValue
        let value = message?["mime"]?.stringValue ?? headers?.first { $0.key.lowercased() == "content-type" }?.value.stringValue
        return value?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces)
    }

    var types: Set<String> {
        var types = Set([event["request_kind"]?.stringValue, event["response_kind"]?.stringValue].compactMap { $0 })
        if event["shape"]?.stringValue?.isEmpty == false { types.insert("json") }
        if text(.operation) != nil || event["path"]?.stringValue?.lowercased().contains("/graphql") == true {
            types.insert("graphql")
        }
        for message in [request, response] {
            let mime = Self.mime(message)?.lowercased()
            if mime == nil || mime == "text/plain", let body = message?["body"]?.stringValue,
               let first = body.first(where: { !$0.isWhitespace }), first == "{" || first == "[",
               (try? JSONSerialization.jsonObject(with: Data(body.utf8))) != nil {
                types.insert("json")
            }
            guard let mime else { continue }
            switch mime {
            case "application/json", "text/json": types.insert("json")
            case "application/x-www-form-urlencoded", "multipart/form-data": types.insert("form")
            case "text/xml", "application/xml": types.insert("xml")
            case "text/html", "application/xhtml+xml": types.insert("html")
            case "application/javascript", "text/javascript", "application/ecmascript", "text/ecmascript", "application/x-javascript": types.insert("js")
            case "text/css": types.insert("css")
            case "application/graphql": types.insert("graphql")
            case "application/graphql-response+json": types.formUnion(["graphql","json"])
            default:
                if ["image/", "audio/", "video/"].contains(where: mime.hasPrefix) { types.insert("media") }
                else if mime.hasSuffix("+json") { types.insert("json") }
                else if mime.hasSuffix("+xml") { types.insert("xml") }
                else if mime.hasPrefix("text/") { types.insert("text") }
                else { types.insert("other") }
            }
        }
        return types
    }
}

/// Compile both filter and find patterns identically. Plain searches take the
/// NSString fast path. ICU progress callbacks stop expensive user expressions,
/// including failures that would otherwise make a negative predicate succeed.
private struct NetworkPattern: Sendable {
    let term: String
    let op: NetworkOperator
    let comparison: NSString.CompareOptions
    let expression: NSRegularExpression?
    private let boundedScan: Bool
    let search: Bool
    private let exhausted = OSAllocatedUnfairLock(initialState: false)
    var timedOut: Bool { exhausted.withLock { $0 } }

    init(_ text: String, op: NetworkOperator, caseSensitive: Bool,
         search: Bool = false, wholeWord: Bool = false) throws {
        self.op = op
        self.term = text
        self.search = search
        comparison = caseSensitive ? [] : .caseInsensitive
        var source: String
        // Reporting progress can call Swift once per input character. Even a
        // literal near the end of a large body can exhaust a 35 ms deadline.
        // Only short, provably linear scans can omit this watchdog.
        let short = text.utf8.count <= 64
        switch op {
        case .regex, .notRegex:
            try Self.checkPattern(text)
            // A sequence of literal ASCII characters, dots and simple
            // character escapes, optionally repeating only the last atom.
            // A word assertion after a repeat would allow backtracking.
            boundedScan = short && !(wholeWord && text.hasSuffix("+"))
                && text.range(of: #"\A(?:[A-Za-z0-9_ ./:-]|\\[dDsSwW])+\+?\z"#, options: .regularExpression) != nil
            source = text
        case .wildcard, .notWildcard:
            let pieces = text.split(separator: "*", omittingEmptySubsequences: false)
            guard pieces.count <= 25 else { throw NetworkFilterError("Use at most 24 wildcard stars.") }
            let literal = pieces.map { part in
                part.split(separator: "?", omittingEmptySubsequences: false)
                    .map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: "(?s:.)")
            }
            if search {
                // Leading and trailing stars don't need to swallow the
                // surrounding body. Keep the actual match in view.
                let fragments = literal.filter { !$0.isEmpty }
                boundedScan = short && fragments.count == 1
                source = fragments.isEmpty ? "(?s:.+)" : fragments.joined(separator: "(?s:.*?)")
            } else {
                boundedScan = false
                var parts = literal.filter { !$0.isEmpty }
                if text.hasPrefix("*") { parts.insert("", at: 0) }
                if text.hasSuffix("*") { parts.append("") }
                source = "\\A" + parts.joined(separator: "(?s:.*)") + "\\z"
            }
        case .contains, .notContains, .startsWith, .endsWith, .equals, .notEquals:
            boundedScan = short
            guard wholeWord else { expression = nil; return }
            source = NSRegularExpression.escapedPattern(for: text)
        default:
            throw NetworkFilterError("Choose a text comparison for this field.")
        }
        if wholeWord { source = #"(?<![\p{L}\p{N}\p{M}_])(?:\#(source))(?![\p{L}\p{N}\p{M}_])"# }
        do {
            expression = try NSRegularExpression(pattern: source, options: caseSensitive ? [] : .caseInsensitive)
        } catch {
            throw NetworkFilterError("Invalid regular expression. Check brackets, escapes and quantifiers.")
        }
    }

    /// Reject ambiguous nested repetition before compiling. A time budget
    /// also protects patterns whose cost depends on the input rather than
    /// group structure. Leave syntax validation to ICU.
    private static func checkPattern(_ pattern: String) throws {
        var nested = [false]
        var escaped = false, inClass = false, repeatedGroup = false
        let bad = NetworkFilterError("Simplify the regex. Avoid nested repetitions, repeated alternatives and backreferences.")
        for char in pattern {
            if escaped {
                if !inClass && (char.isNumber || char == "k" || char == "g") { throw bad }
                escaped = false
            } else if char == "\\" {
                escaped = true
            } else if inClass {
                if char == "]" { inClass = false }
            } else {
                switch char {
                case "[": inClass = true
                case "(":
                    guard nested.count < 24 else { throw bad }
                    nested.append(false)
                case ")" where nested.count > 1:
                    repeatedGroup = nested.removeLast()
                    if repeatedGroup { nested[nested.count - 1] = true }
                    continue
                case "*", "+", "{":
                    if repeatedGroup { throw bad }
                    nested[nested.count - 1] = true
                case "|": nested[nested.count - 1] = true
                default: break
                }
            }
            repeatedGroup = false
        }
    }

    func ranges(in value: String, limit: Int) -> [NSRange] {
        guard limit > 0, !Task.isCancelled, !timedOut else { return [] }
        let input = value as NSString
        let full = NSRange(location: 0, length: input.length)
        var result: [NSRange] = []
        if let expression {
            var options: NSRegularExpression.MatchingOptions = [.reportCompletion]
            if !boundedScan { options.insert(.reportProgress) }
            let deadline = ContinuousClock.now.advanced(by: .milliseconds(35))
            var progress = 0
            expression.enumerateMatches(in: value, options: options, range: full) { match, flags, stop in
                if flags.contains(.progress) {
                    // ICU may report once per character while scanning a long
                    // literal. Sample after checking the first 32 callbacks.
                    progress += 1
                    if progress > 32 && progress % 16 != 0 { return }
                }
                if flags.contains(.internalError) || (!boundedScan && ContinuousClock.now >= deadline) {
                    exhausted.withLock { $0 = true }
                    stop.pointee = true
                } else if Task.isCancelled {
                    stop.pointee = true
                } else if let match, !search || match.range.length > 0 {
                    result.append(match.range)
                    if result.count == limit { stop.pointee = true }
                }
            }
            return timedOut || Task.isCancelled ? [] : result
        }
        if op == .equals || op == .notEquals {
            return input.compare(term, options: comparison) == .orderedSame ? [full] : []
        }
        var flags = comparison
        if op == .startsWith { flags.insert(.anchored) }
        if op == .endsWith { flags.formUnion([.anchored, .backwards]) }
        var remaining = full
        while remaining.length > 0, result.count < limit, !Task.isCancelled {
            let found = input.range(of: term, options: flags, range: remaining)
            guard found.location != NSNotFound, found.length > 0 else { break }
            result.append(found)
            remaining = NSRange(location: NSMaxRange(found), length: input.length - NSMaxRange(found))
        }
        return result
    }
}

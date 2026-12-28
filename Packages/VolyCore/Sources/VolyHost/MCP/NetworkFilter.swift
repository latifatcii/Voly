import Foundation

public struct NetworkFilterError: LocalizedError, Sendable {
    public var errorDescription: String?
    public init(_ message: String) { errorDescription = message }
}

public enum NetworkField: String, CaseIterable, Identifiable, Codable, Sendable {
    case route, url, host, path, scheme, port, method, status, duration, requestSize, responseSize, httpVersion
    case query, requestHeaders, responseHeaders, requestBody, responseBody, requestType, responseType
    case operation, note, color, id, error
    public var id: String { rawValue }
    public static let searchable: [Self] = [.method,.status,.url,.query,.requestHeaders,.responseHeaders,.requestBody,.responseBody,.operation]
    public var isNumeric: Bool { [.status, .duration, .requestSize, .responseSize, .port, .id].contains(self) }
    public var requiresDetails: Bool {
        [.query, .requestHeaders, .responseHeaders, .requestBody, .responseBody,
         .requestType, .responseType, .operation].contains(self)
    }
    public var title: String {
        switch self {
        case .route: "Route"
        case .url: "URL"
        case .host: "Host"
        case .path: "Path"
        case .scheme: "Scheme"
        case .httpVersion: "HTTP version"
        case .port: "Port"
        case .method: "Method"
        case .status: "Status code"
        case .duration: "Duration"
        case .requestSize: "Request size"
        case .responseSize: "Response size"
        case .query: "Query"
        case .requestHeaders: "Request headers"
        case .responseHeaders: "Response headers"
        case .requestBody: "Request body"
        case .responseBody: "Response body"
        case .requestType: "Request type"
        case .responseType: "Response type"
        case .operation: "GraphQL operation"
        case .note: "Comment"
        case .color: "Color"
        case .id: "Event ID"
        case .error: "Error"
        }
    }
}

public enum NetworkOperator: String, CaseIterable, Identifiable, Codable, Sendable {
    case contains, notContains, startsWith, endsWith, equals, notEquals, less, lessOrEqual, greater, greaterOrEqual
    case wildcard, notWildcard, regex, notRegex
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .contains: "Contains"
        case .notContains: "Doesn’t contain"
        case .startsWith: "Starts with"
        case .endsWith: "Ends with"
        case .equals: "Equals"
        case .notEquals: "Not equal"
        case .less: "Less than"
        case .lessOrEqual: "At most"
        case .greater: "Greater than"
        case .greaterOrEqual: "At least"
        case .wildcard: "Wildcard"
        case .notWildcard: "Exclude wildcard"
        case .regex: "Regex"
        case .notRegex: "Exclude regex"
        }
    }
}

public struct NetworkFilterRule: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var field: NetworkField
    public var op: NetworkOperator
    public var value: String
    public var caseSensitive: Bool
    public var enabled: Bool

    public init(id: UUID = UUID(), field: NetworkField = .host, op: NetworkOperator = .contains,
                value: String = "", caseSensitive: Bool = false, enabled: Bool = true) {
        self.id = id
        self.field = field
        self.op = op
        self.value = value
        self.caseSensitive = caseSensitive
        self.enabled = enabled
    }
}

/// The user-authored criteria are serializable independently of live traffic.
/// Only explicit named presets are persisted. No request or response is encoded here.
public struct NetworkFilter: Codable, Hashable, Sendable {
    public var query: String
    public var schemes: Set<String>
    public var methods: Set<String>
    public var statuses: Set<Int>
    public var types: Set<String>
    public var flags: Set<String>
    public var matchAny: Bool
    public var rules: [NetworkFilterRule]
    public var find: NetworkSearch?

    public init(query: String = "", schemes: Set<String> = [], methods: Set<String> = [], statuses: Set<Int> = [],
                types: Set<String> = [], flags: Set<String> = [], matchAny: Bool = false, rules: [NetworkFilterRule] = [], find: NetworkSearch? = nil) {
        self.query = query
        self.schemes = schemes
        self.methods = methods
        self.statuses = statuses
        self.types = types
        self.flags = flags
        self.matchAny = matchAny
        self.rules = rules
        self.find = find
    }

    public var isEmpty: Bool {
        query.isEmpty && schemes.isEmpty && methods.isEmpty && statuses.isEmpty && types.isEmpty && flags.isEmpty && rules.isEmpty && find == nil
    }

    public var requiresDetails: Bool {
        if let find, find.fields.isEmpty || !find.fields.isSubset(of: [.url,.method,.status]) { return true }
        return rules.contains { $0.enabled && $0.field.requiresDetails }
    }

    public var usesExchange: Bool {
        find != nil || requiresDetails || !types.isEmpty || rules.contains { $0.enabled && [.url, .path, .requestSize].contains($0.field) }
    }

    public func validate() throws { _ = try NetworkFilterEngine(self) }

    public func checkLimits() throws {
        guard query.utf8.count <= 1024, rules.count <= 10,
              Set(rules.map(\.id)).count == rules.count, rules.allSatisfy({ $0.value.utf8.count <= 512 }) else {
            throw NetworkFilterError("Use a query up to 1,024 bytes and up to 10 distinct rules of 512 bytes each.")
        }
        guard schemes.isSubset(of: ["http","https"]),
              statuses.allSatisfy({ (1...5).contains($0) }),
              methods.isSubset(of: ["GET","POST","PUT","PATCH","DELETE","OPTIONS","HEAD","OTHER"]),
              types.isSubset(of: ["json","form","xml","html","js","css","media","graphql","other","text"]),
              flags.isSubset(of: ["marked","mocked","failed","slow"]) else {
            throw NetworkFilterError("Unsupported scheme, method, status group, content type or flag.")
        }
    }
}

public struct NetworkFilterPreset: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var filter: NetworkFilter
    public var pinned: Bool
    public init(id: UUID = UUID(), name: String, filter: NetworkFilter, pinned: Bool = true) {
        self.id = id
        self.name = name
        self.filter = filter
        self.pinned = pinned
    }
}

public struct NetworkSearch: Hashable, Codable, Sendable {
    public var text: String
    public var fields: Set<NetworkField>
    public var mode: NetworkOperator
    public var caseSensitive: Bool
    public var wholeWord: Bool
    public init(text: String, fields: Set<NetworkField> = [], mode: NetworkOperator = .contains,
                caseSensitive: Bool = false, wholeWord: Bool = false) {
        self.text = text
        self.fields = fields
        self.mode = mode
        self.caseSensitive = caseSensitive
        self.wholeWord = wholeWord
    }
}

public struct NetworkHit: Hashable, Sendable {
    public let eventID: Int64
    public let field: NetworkField
    public let index: Int?
    public let isName: Bool
    public let range: NSRange
    public let snippet: String
    public let snippetRange: NSRange

    public init(eventID: Int64, field: NetworkField, index: Int? = nil, isName: Bool = false,
                range: NSRange, snippet: String, snippetRange: NSRange) {
        self.eventID = eventID
        self.field = field
        self.index = index
        self.isName = isName
        self.range = range
        self.snippet = snippet
        self.snippetRange = snippetRange
    }
}

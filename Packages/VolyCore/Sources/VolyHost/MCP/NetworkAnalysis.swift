import Foundation

/// Host memory only. Peer handles include a process identity. Sharing this actor with
/// the panel keeps saved contracts and an in-flight scenario consistent across clients.
public actor DiagnosticsState {
    private var favorites: [String: [String]] = [:]
    func links(app: MCPApp, url: String? = nil, remove: Bool = false) throws -> MCPToolResult {
        let key = app.platform.rawValue + "/" + (app.bundleIdentifier ?? app.id)
        var items = favorites[key] ?? []
        if let url {
            guard url.utf8.count <= 1024, let parsed = URLComponents(string: url), parsed.scheme != nil,
                  parsed.user == nil, parsed.password == nil, parsed.query == nil, parsed.fragment == nil else {
                throw ToolError("Save a test link without credentials, query or fragment.")
            }
            items.removeAll { $0 == url }
            if !remove { items.insert(url, at: 0) }
            items = Array(items.prefix(32))
            favorites[key] = items
        }
        return .report("\(items.count) links saved for this session.", data: ["urls": .array(items.map(JSONValue.string))])
    }

    private var contracts: [String: JSONValue] = [:]
    private var busy = Set<String>()
    public init() {}
    func reserve(_ id: String) -> Bool { busy.insert(id).inserted }
    func release(_ id: String) { busy.remove(id) }

    private static func normalized(_ shape: JSONValue) -> JSONValue {
        if let text = shape.stringValue, let tree = try? JSONValue.parse(Data(text.utf8)) { return tree }
        return shape
    }

    func contract(_ event: JSONValue, app: MCPApp, action: String) throws -> MCPToolResult {
        guard let shape = event["shape"], !shape.isNull, shape.stringValue != "" else {
            throw ToolError("No JSON schema for this response. Try a supported JSON response.")
        }
        let key = [app.platform.rawValue, app.bundleIdentifier ?? app.id, NetworkAnalysis.route(event),
                   String(event["status"]?.intValue ?? 0)].joined(separator: "|")
        switch action {
        case "save":
            guard shape.encoded().count <= 16_384, contracts.count < 200 || contracts[key] != nil else {
                throw ToolError("Session contract limit reached. Remove a saved schema or use a smaller response.")
            }
            contracts[key] = Self.normalized(shape)
            return .report("Saved this response structure for the session.", data: ["saved":true])
        case "remove":
            contracts[key] = nil
            return .report("Contract removed.", data: ["saved":false])
        case "compare":
            guard let expected = contracts[key] else { throw ToolError("Save a baseline for this endpoint and status first.") }
            let matches = expected == Self.normalized(shape)
            return .report(matches ? "Response matches the contract." : "Response structure changed.",
                           data: ["matches":.bool(matches), "expected":expected, "observed":shape])
        default: throw ToolError("Choose save, compare or remove.")
        }
    }
}

public enum NetworkAnalysis {
    public static func route(_ event: JSONValue) -> String {
        (event["method"]?.stringValue ?? "") + " " + (event["host"]?.stringValue ?? "") + (event["path"]?.stringValue ?? "")
    }

    public static func matches(_ event: JSONValue, query: String) -> Bool {
        let name = route(event).lowercased()
        return query.lowercased().split(whereSeparator: \.isWhitespace).allSatisfy { token in
            let parts = token.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { return name.contains(token) }
            let value = String(parts[1])
            switch parts[0] {
            case "method": return event["method"]?.stringValue?.lowercased() == value
            case "host": return event["host"]?.stringValue?.lowercased().contains(value) == true
            case "mocked": return (event["mocked"]?.boolValue ?? false) == (value == "true")
            case "status", "slow":
                let number = event[parts[0] == "slow" ? "duration_ms" : "status"]?.doubleValue ?? 0
                let op = value.prefix(while: { "<>=".contains($0) })
                let suffix = value.dropFirst(op.count)
                guard let threshold = Double(suffix.hasSuffix("ms") ? suffix.dropLast(2) : suffix) else { return false }
                switch op {
                case ">=": return number >= threshold
                case "<=": return number <= threshold
                case ">": return number > threshold
                case "<": return number < threshold
                default: return parts[0] == "slow" ? number >= threshold : number == threshold
                }
            default: return name.contains(token)
            }
        }
    }

    public static func summarize(_ events: [JSONValue]) -> JSONValue {
        let durations = events.compactMap { $0["duration_ms"]?.doubleValue }.sorted()
        func quantile(_ fraction: Double) -> JSONValue {
            guard !durations.isEmpty else { return .null }
            return .double(durations[Int(ceil(Double(durations.count) * fraction)) - 1])
        }
        let failures = events.filter { ($0["status"]?.intValue ?? 0) >= 400 || ($0["error"]?.stringValue?.isEmpty == false) }
        let repeated = Dictionary(grouping: events, by: route).filter { $0.value.count > 1 }
            .sorted { a, b in a.value.count == b.value.count ? a.key < b.key : a.value.count > b.value.count }
            .prefix(20).map { key, rows -> JSONValue in
                ["route": .string(key), "count": .int(Int64(rows.count))]
            }
        let histogram = [0.0,100,300,1000,3000].enumerated().map { i, cutoff -> JSONValue in
            let upper = [100.0,300,1000,3000,Double.infinity][i]
            return .int(Int64(durations.filter { $0 >= cutoff && $0 < upper }.count))
        }
        return ["count":.int(Int64(events.count)), "failed":.int(Int64(failures.count)),
                "p50_ms":quantile(0.5), "p95_ms":quantile(0.95), "repeated":.array(repeated),
                "histogram":.array(histogram), "bucket_starts_ms":[0,100,300,1000,3000]]
    }
}


/// A panel drains consecutive pages of the agent ring while open. Do not
/// discard startup events just because the latest page no longer includes them.
public struct NetworkTraceWindow: Sendable {
    public private(set) var events: [JSONValue] = []
    public private(set) var cursor: Int64 = 0
    public private(set) var missed: Int64 = 0
    public private(set) var evicted: Int = 0
    private var cleared: Int64 = 0
    private var inspecting = false
    private let capacity: Int

    public init(capacity: Int = 5000) { self.capacity = max(1, capacity) }

    public mutating func consume(_ page: JSONValue) {
        if let floor = page["cleared_through"]?.intValue, floor > cleared {
            cleared = floor
            events.removeAll(keepingCapacity: true)
            cursor = floor
            missed = 0
            evicted = 0
        }
        if let enabled = page["inspect_json"]?.boolValue {
            if inspecting && !enabled { events = events.map(Self.withoutSchema) }
            inspecting = enabled
        }
        for row in page["events"]?.arrayValue ?? [] {
            guard let id = row["id"]?.intValue, id > cursor else { continue }
            missed += id - cursor - 1
            cursor = id
            events.append(inspecting ? row : Self.withoutSchema(row))
        }
        if events.count > capacity {
            evicted += events.count - capacity
            events.removeFirst(events.count - capacity)
        }
    }

    static func withoutSchema(_ event: JSONValue) -> JSONValue {
        guard event["shape"] != nil, var values = event.objectValue else { return event }
        values["shape"] = nil
        return .object(values)
    }
}

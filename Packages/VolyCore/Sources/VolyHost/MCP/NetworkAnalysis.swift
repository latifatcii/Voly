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

    private var marks: [String: [String: JSONValue]] = [:]

    func mark(peer: String, id: Int64, enabled: Bool, note: String, color: String? = nil) throws {
        guard note.utf8.count <= 512, note.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw ToolError("Use a single line up to 512 bytes.")
        }
        let key = String(id)
        if enabled {
            if marks[peer] == nil, marks.count >= 32, let first = marks.keys.first { marks[first] = nil }
            guard marks[peer]?[key] != nil || (marks[peer]?.count ?? 0) < 500 else {
                throw ToolError("Unmark a request before adding another bookmark.")
            }
            if let color {
                guard NetworkAnalysis.colors.contains(color) else { throw ToolError("Choose a supported bookmark color.") }
                marks[peer, default: [:]][key] = ["note":.string(note), "color":.string(color)]
            } else {
                marks[peer, default: [:]][key] = .string(note)
            }
        } else {
            marks[peer]?[key] = nil
        }
    }

    func clearMarks(peer: String) { marks[peer] = nil }
    func annotations(peer: String, floor: Int64) -> [String: JSONValue] {
        if floor > 0 { marks[peer] = marks[peer]?.filter { (Int64($0.key) ?? 0) > floor } }
        return marks[peer] ?? [:]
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
    public static let colors = ["red","orange","yellow","green","blue","purple"]
    public static func route(_ event: JSONValue) -> String {
        (event["method"]?.stringValue ?? "") + " " + (event["host"]?.stringValue ?? "") + (event["path"]?.stringValue ?? "")
    }

    public static func annotate(_ event: JSONValue, marks: [String: JSONValue]) -> JSONValue {
        guard let id = event["id"]?.intValue, var row = event.objectValue else { return event }
        let note = marks[String(id)]
        guard note != nil || row["marked"] != nil else { return event }
        row["marked"] = note == nil ? nil : true
        row["note"] = note?["note"] ?? note
        row["color"] = note?["color"]
        return .object(row)
    }

    public static func matches(_ event: JSONValue, query: String) -> Bool {
        if query.isEmpty { return true }
        let name = route(event).lowercased()
        func match(_ token: Substring) -> Bool {
            let parts = token.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { return name.contains(token) }
            let value = String(parts[1])
            switch parts[0] {
            case "method": return event["method"]?.stringValue?.lowercased() == value
            case "scheme", "color": return event[String(parts[0])]?.stringValue?.lowercased() == value
            case "host", "path", "note": return event[String(parts[0])]?.stringValue?.lowercased().contains(value) == true
            case "mocked", "marked", "failed":
                let failed = (event["status"]?.intValue ?? 0) >= 400 || event["error"]?.stringValue?.isEmpty == false
                let flag = parts[0] == "failed" ? failed : event[String(parts[0])]?.boolValue ?? false
                return Bool(value) == flag
            case "id", "bytes", "status", "slow":
                let key = parts[0] == "slow" ? "duration_ms" : String(parts[0])
                guard let number = event[key]?.doubleValue else { return false }
                if key == "status", value.count == 3, value.hasSuffix("xx") {
                    return (200...599).contains(number) && String(Int(number / 100)) == String(value.prefix(1))
                }
                let op = value.prefix(while: { "<>=".contains($0) })
                var suffix = value.dropFirst(op.count)
                var factor = 1.0
                if key == "bytes", suffix.hasSuffix("kb") || suffix.hasSuffix("mb") {
                    factor = suffix.hasSuffix("mb") ? 1048576 : 1024
                    suffix = suffix.dropLast(2)
                } else if key == "duration_ms", suffix.hasSuffix("ms") {
                    suffix = suffix.dropLast(2)
                }
                guard let scalar = Double(suffix) else { return false }
                let threshold = scalar * factor
                switch op {
                case ">=": return number >= threshold
                case "<=": return number <= threshold
                case ">": return number > threshold
                case "<": return number < threshold
                case "", "=": return parts[0] == "slow" && op.isEmpty ? number >= threshold : number == threshold
                default: return false
                }
            default: return name.contains(token)
            }
        }
        return query.lowercased().split(separator: "|").contains { group in
            let terms = group.split(whereSeparator: \.isWhitespace)
            return !terms.isEmpty && terms.allSatisfy { token in
                token.hasPrefix("-") ? !match(token.dropFirst()) : match(token)
            }
        } || query.trimmingCharacters(in: .whitespaces).isEmpty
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
    private var lastMarks: [String:JSONValue] = [:]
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
        if let marks = page["marks"]?.objectValue, marks != lastMarks {
            lastMarks = marks
            events = events.map { NetworkAnalysis.annotate($0, marks: marks) }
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

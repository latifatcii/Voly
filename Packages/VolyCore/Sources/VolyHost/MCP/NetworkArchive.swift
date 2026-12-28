import Foundation
import VolyProtocol

/// Only request details explicitly supplied by the caller can enter an archive.
/// bodySize describes original bytes. Unknown transfer sizes remain -1, even with redacted text.
public enum NetworkArchive {
    static func query(_ url: String) -> [JSONValue] {
        guard var parts = URLComponents(string: url) else { return [] }
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%20")
        return (parts.queryItems ?? []).map { ["name": .string($0.name), "value": .string($0.value ?? "")] }
    }

    private enum Step { case key(String), index(Int) }

    private static func steps(_ path: String) throws -> [Step] {
        guard path.first == "$", path.utf8.count <= 512 else {
            throw ToolError("Choose a path starting with $.")
        }
        var steps: [Step] = []
        var remaining = path.dropFirst()
        while let next = remaining.first {
            remaining.removeFirst()
            if next == "." {
                let key = remaining.prefix { $0 != "." && $0 != "[" }
                guard !key.isEmpty else { throw ToolError("JSON field name required.") }
                steps.append(.key(String(key)))
                remaining = remaining.dropFirst(key.count)
            } else if next == "[", let end = remaining.firstIndex(of: "]"),
                      remaining[..<end].utf8.allSatisfy({ (48...57).contains($0) }),
                      let index = Int(remaining[..<end]) {
                steps.append(.index(index))
                remaining = remaining[remaining.index(after: end)...]
            } else { throw ToolError("Use .field and [index] steps with existing JSON values.") }
        }
        return steps
    }

    /// Locate a value in the already sanitized UTF-8 source. Foundation
    /// validates JSON, but decoding as a dictionary loses duplicate keys and
    /// round-tripping siblings can alter both formatting and numeric precision.
    private struct Locator {
        let bytes: UnsafeBufferPointer<UInt8>
        var offset = 0
        var next: UInt8? { offset < bytes.count ? bytes[offset] : nil }

        mutating func whitespace() {
            while let byte = next, byte == 32 || byte == 9 || byte == 10 || byte == 13 { offset += 1 }
        }

        mutating func quoted() throws -> Range<Int> {
            guard next == 34 else { throw ToolError("Expected a JSON string.") }
            let start = offset
            offset += 1
            while offset < bytes.count {
                let byte = bytes[offset]
                offset += byte == 92 ? 2 : 1 // skip escaped quotes and backslashes
                if byte == 34 { return start..<offset }
            }
            throw ToolError("Unterminated JSON string.")
        }

        private func key(_ range: Range<Int>) throws -> String {
            let contents = bytes[(range.lowerBound + 1)..<(range.upperBound - 1)]
            if !contents.contains(92) { return String(decoding: contents, as: UTF8.self) }
            return try JSONDecoder().decode(String.self, from: Data(bytes[range]))
        }

        // nil skips a sibling. An empty path selects the whole current value.
        mutating func locate(_ path: ArraySlice<Step>?, depth: Int = 0) throws -> Range<Int>? {
            whitespace()
            guard let first = next, depth <= 128 else { throw ToolError("Invalid or overly deep JSON.") }
            let start = offset
            var selected: Range<Int>?
            switch first {
            case 34: // string
                _ = try quoted()
            case 123, 91: // object or array
                let object = first == 123
                let close: UInt8 = object ? 125 : 93
                offset += 1
                whitespace()
                var index = 0
                var matched = false
                while next != close {
                    var follow = false
                    if object {
                        let name = try quoted()
                        if case .key(let expected) = path?.first { follow = try key(name) == expected }
                        whitespace()
                        guard next == 58 else { throw ToolError("Missing JSON field separator.") }
                        offset += 1
                    } else if case .index(let expected) = path?.first { follow = index == expected }
                    if follow {
                        guard !matched else { throw ToolError("Ambiguous JSON path. The target key occurs more than once.") }
                        matched = true
                    }
                    let child = try locate(follow ? path?.dropFirst() : nil, depth: depth + 1)
                    if follow { selected = child }
                    index += 1
                    whitespace()
                    if next == close { break }
                    guard next == 44 else { throw ToolError("Missing JSON separator.") }
                    offset += 1
                    whitespace()
                    guard next != close else { throw ToolError("Trailing comma in JSON.") }
                }
                offset += 1
            default: // validated number, boolean or null
                while let byte = next, byte > 32, byte != 44, byte != 93, byte != 125 { offset += 1 }
                guard offset > start else { throw ToolError("Missing JSON value.") }
            }
            return path?.isEmpty == true ? start..<offset : selected
        }
    }

    private static func selectedRange(_ data: Data, path: String) throws -> Range<Int> {
        let path = try steps(path)
        guard HTTPRedaction.withinJSONBudget(data),
              (try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)) != nil else {
            throw ToolError("Choose a valid JSON body within the complexity limit.")
        }
        return try data.withUnsafeBytes { raw in
            var locator = Locator(bytes: raw.bindMemory(to: UInt8.self))
            if locator.bytes.starts(with: [0xef, 0xbb, 0xbf]) { locator.offset = 3 }
            guard let range = try locator.locate(path[...]) else { throw ToolError("JSON field or index not found.") }
            locator.whitespace()
            guard locator.next == nil else { throw ToolError("Unexpected trailing JSON content.") }
            return range
        }
    }

    public static func select(_ body: String, path: String) throws -> JSONValue {
        let data = Data(body.utf8)
        let range = try selectedRange(data, path: path)
        return try JSONValue.parse(data[range])
    }

    static func replacing(_ body: String, path: String, with value: JSONValue) throws -> String {
        guard body.utf8.count <= HTTPRedaction.maxBody else {
            throw ToolError("Source is \(body.utf8.count) bytes. Limit is \(HTTPRedaction.maxBody) bytes.")
        }
        var data = Data(body.utf8)
        let range = try selectedRange(data, path: path)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let replacement = try encoder.encode(value)
        let count = data.count - range.count + replacement.count
        guard count <= HTTPRedaction.maxBody else {
            throw ToolError("Edited mock is \(count) bytes. Limit is \(HTTPRedaction.maxBody) bytes.")
        }
        data.replaceSubrange(range, with: replacement)
        guard HTTPRedaction.withinJSONBudget(data) else { throw ToolError("Edited mock exceeds the JSON complexity limit.") }
        return String(decoding: data, as: UTF8.self)
    }

    private static func pairs(_ fields: JSONValue?) -> JSONValue {
        let values = fields?.objectValue ?? [:]
        return .array(values.keys.sorted().map { ["name": .string($0), "value": values[$0] ?? ""] })
    }

    public static func har(_ rows: [JSONValue], details: [Int64: JSONValue] = [:]) -> JSONValue {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let entries: [JSONValue] = rows.map { row in
            let exchange = details[row["id"]?.intValue ?? -1]
            let request = exchange?["request"], response = exchange?["response"]
            let scheme = row["scheme"]?.stringValue ?? ""
            let port = row["port"]?.intValue ?? 0
            let standard = (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
            let suffix = port > 0 && !standard ? ":\(port)" : ""
            let prefix = ["https", "http"].contains(scheme) ? scheme + "://" : "//"
            let masked = prefix + (row["host"]?.stringValue ?? "") + suffix + (row["path"]?.stringValue ?? "/")
            let measured = row["request_bytes"]?.intValue.flatMap { $0 >= 0 ? $0 : nil }
            let originalSize = measured ?? request?["original_bytes"]?.intValue ?? -1
            var req: [String: JSONValue] = [
                "method": row["method"] ?? "GET", "url": request?["url"] ?? .string(masked),
                "httpVersion": "", "headers": pairs(request?["headers"]), "queryString": request?["query"] ?? [],
                "cookies": [], "headersSize": -1, "bodySize": .int(max(-1,originalSize))
            ]
            if let body = request?["body"]?.stringValue {
                req["postData"] = ["mimeType": request?["mime"] ?? "", "text": .string(body)]
            }
            let size = row["bytes"] ?? -1
            var content: [String: JSONValue] = ["size": size, "mimeType": response?["mime"] ?? ""]
            if let text = response?["body"] { content["text"] = text }
            let res: JSONValue = ["status": row["status"] ?? 0, "statusText": "", "httpVersion": "",
                                  "cookies": [], "headers": pairs(response?["headers"]), "content": .object(content),
                                  "redirectURL": "", "headersSize": -1, "bodySize": size]
            let duration = row["duration_ms"] ?? 0
            let start = Date(timeIntervalSince1970: (row["time_ms"]?.doubleValue ?? 0) / 1000)
            var entry: [String: JSONValue] = ["startedDateTime": .string(formatter.string(from: start)),
                "time": duration, "request": .object(req), "response": res, "cache": [:],
                "timings": ["send": -1, "wait": -1, "receive": -1], "_volyId": row["id"] ?? 0,
                "_volySummary": .bool(exchange == nil), "_volyMocked": row["mocked"] ?? false]
            entry["_volyThrottleMs"] = row["throttle_ms"]
            entry["_volyMockDelayMs"] = row["mock_delay_ms"]
            entry["_volyRemainingMs"] = row["remaining_ms"]
            entry["comment"] = row["note"]
            entry["_volyColor"] = row["color"]
            entry["_volyError"] = row["error"]
            entry["_volyRequestOmitted"] = request?["omitted"]
            entry["_volyResponseOmitted"] = response?["omitted"]
            return .object(entry)
        }
        return ["log": ["version": "1.2", "creator": ["name": "Voly", "version": "1"], "entries": .array(entries)]]
    }

    public static func summary(_ event: JSONValue) -> JSONValue {
        var row = event.objectValue ?? [:]
        for key in ["id", "time_ms", "marked", "note", "color"] { row[key] = nil }
        return .object(row)
    }

    /// Flatten only differing leaves. Bound both recursion and accumulated result size.
    public static func compare(_ left: JSONValue, _ right: JSONValue) -> JSONValue {
        var differences: [JSONValue] = []
        var budget = 512 * 1024
        var truncated = false
        func walk(_ a: JSONValue?, _ b: JSONValue?, path: String, depth: Int) {
            guard !truncated, a != b else { return }
            if differences.count >= 200 || budget <= 0 { truncated = true; return }
            if depth < 24, let x = a?.objectValue, let y = b?.objectValue {
                for key in Set(x.keys).union(y.keys).sorted() {
                    if truncated { return }
                    walk(x[key], y[key], path: path + "." + key, depth: depth + 1)
                }
            } else if depth < 24, let x = a?.arrayValue, let y = b?.arrayValue {
                for index in 0..<max(x.count, y.count) {
                    if truncated { return }
                    walk(index < x.count ? x[index] : nil, index < y.count ? y[index] : nil,
                         path: path + "[\(index)]", depth: depth + 1)
                }
            } else if depth < 24, path.hasSuffix(".body"), let l = a?.stringValue, let r = b?.stringValue,
                      let x = try? JSONValue.parse(Data(l.utf8)), let y = try? JSONValue.parse(Data(r.utf8)) {
                walk(x, y, path: path, depth: depth + 1)
            } else {
                var item: [String: JSONValue] = ["path": .string(path)]
                item["before"] = a
                item["after"] = b
                let row = JSONValue.object(item)
                budget -= row.encoded().count
                if budget < 0 { truncated = true; return }
                differences.append(row)
            }
        }
        walk(left, right, path: "$", depth: 0)
        return ["differences": .array(differences), "truncated": .bool(truncated)]
    }
}

extension MCPToolbox {
    func archivedEvents(_ app: MCPApp, includeRetained: Bool = false) async throws -> ([JSONValue], JSONValue) {
        // Read at most one ring, following the cursor instead of repeating the latest page.
        var cursor: Int64 = 0
        var page: JSONValue = [:]
        var buffered: [JSONValue] = []
        for _ in 0..<3 {
            let limit = min(200, 512 - buffered.count)
            page = try await debugAction("trace_read", ["limit": .int(Int64(limit)), "after": .int(cursor)], app)
            guard await inspector.allowsNetworkRead else { throw ToolError("Network permission revoked.") }
            let floor = page["cleared_through"]?.intValue ?? 0
            buffered.removeAll { ($0["id"]?.intValue ?? 0) <= floor }
            let batch = (page["events"]?.arrayValue ?? []).filter { ($0["id"]?.intValue ?? 0) > max(cursor, floor) }
            buffered.append(contentsOf: batch)
            guard batch.count == limit, let last = batch.last?["id"]?.intValue else { break }
            cursor = last
        }
        let floor = page["cleared_through"]?.intValue ?? 0
        // A retained exchange can outlive the summary ring. Merge only after
        // paging so pinned IDs never change the cursor or displace newer rows.
        if includeRetained, let retained = page["retained_events"]?.arrayValue {
            try await checkDetailAccess()
            let live = Set(page["details_ids"]?.arrayValue?.compactMap(\.intValue) ?? [])
            var seen = Set(buffered.compactMap { $0["id"]?.intValue })
            for row in retained.prefix(200) {
                guard let id = row["id"]?.intValue, id > floor,
                      live.contains(id), seen.insert(id).inserted else { continue }
                buffered.append(row)
            }
            buffered.sort { ($0["id"]?.intValue ?? 0) < ($1["id"]?.intValue ?? 0) }
        }
        let marks = await diagnosticsState.annotations(peer: app.id, floor: floor)
        let events = buffered.map { NetworkAnalysis.annotate($0, marks: marks) }
        return (events, page)
    }

    // Rendering a large HAR or diff may outlast the capture. Recheck the IDs
    // after rendering and discard the whole result on revocation or eviction.
    func validateRetained(_ app: MCPApp, details: Set<Int64>) async throws {
        try Task.checkCancellation()
        if details.isEmpty {
            guard await inspector.allowsNetworkRead, await inspector.access != .off else {
                throw ToolError("Network permission revoked.")
            }
            return
        }
        try await checkDetailAccess()
        let latest = try await debugAction("trace_read", ["limit": 1], app)
        try await checkDetailAccess()
        let live = Set(latest["details_ids"]?.arrayValue?.compactMap(\.intValue) ?? [])
        let floor = latest["cleared_through"]?.intValue ?? 0
        guard latest["paused"] != true, latest["details_enabled"] != false,
              details.isSubset(of: live), details.allSatisfy({ $0 > floor }) else {
            throw ToolError("Capture ended or a selected exchange was evicted. Review the current capture.")
        }
    }

    func archiveTool(_ name: String, _ args: Arguments, _ app: MCPApp) async throws -> MCPToolResult {
        let detailed = args.bool("include_details") == true
        if detailed { try await checkDetailAccess() }
        let (events, page) = try await archivedEvents(app, includeRetained: detailed)
        let available = Set(page["details_ids"]?.arrayValue?.compactMap(\.intValue) ?? [])
        if name == "trace_export" {
            let candidates = events.filter { NetworkAnalysis.matches($0, query: args.string("query") ?? "") }
            let rows = try await filtered(candidates, page: page, filter: criteria(args), app: app)
            var details: [Int64: JSONValue] = [:]
            if detailed {
                var budget = 32 << 20
                for row in rows {
                    guard let id = row["id"]?.intValue, available.contains(id) else { continue }
                    let item = try await exchange(id, app)
                    budget -= item.encoded().count
                    guard budget >= 0 else { throw ToolError("Use a narrower export filter, such as id:123.") }
                    details[id] = item
                }
                guard !details.isEmpty else { throw ToolError("No active captures in this selection.") }
                try await checkDetailAccess()
            }
            let result = NetworkArchive.har(rows, details: details)
            guard result.encoded().count <= 40 << 20 else { throw ToolError("Use a narrower export filter.") }
            try await validateRetained(app, details: Set(details.keys))
            return .report("\(rows.count) HAR entries, \(details.count) with details.", data: result)
        }
        guard let id = args.raw["id"]?.intValue, id > (page["cleared_through"]?.intValue ?? 0),
              id <= (events.last?["id"]?.intValue ?? 0) else {
            throw ToolError("Select a recent event from trace_read.")
        }
        if name == "trace_mark" {
            guard let enabled = args.bool("marked"), await inspector.access == .full else { throw ToolError("Choose marked=true or false with full access.") }
            try await diagnosticsState.mark(peer: app.id, id: id, enabled: enabled, note: args.string("note") ?? "", color: args.string("color"))
            return .report(enabled ? "Bookmarked." : "Bookmark removed.", data: ["id": .int(id), "marked": .bool(enabled)])
        }
        guard let first = events.first(where: { $0["id"] == .int(id) }),
              let other = args.raw["other_id"]?.intValue, let second = events.first(where: { $0["id"] == .int(other) }) else {
            throw ToolError("Select another recent event from trace_read.")
        }
        func comparable(_ event: JSONValue, _ id: Int64) async throws -> JSONValue {
            var row = NetworkArchive.summary(event).objectValue ?? [:]
            if detailed {
                let data = try await exchange(id, app)
                row["request"] = data["request"]
                row["response"] = data["response"]
            }
            return .object(row)
        }
        let left = try await comparable(first, id)
        let right = try await comparable(second, other)
        guard await inspector.allowsNetworkRead else { throw ToolError("Network permission revoked.") }
        if detailed { try await checkDetailAccess() }
        let result = NetworkArchive.compare(left, right)
        try await validateRetained(app, details: detailed ? [id, other] : [])
        return .report("\(result["differences"]?.arrayValue?.count ?? 0) differences", data: result)
    }
}

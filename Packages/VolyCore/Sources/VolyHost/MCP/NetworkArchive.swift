import Foundation

/// Only request details explicitly supplied by the caller can enter an archive.
/// Summary rows have no known URL scheme, HTTP version, request size or phase timings.
public enum NetworkArchive {
    static func query(_ url: String) -> [JSONValue] {
        guard var parts = URLComponents(string: url) else { return [] }
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%20")
        return (parts.queryItems ?? []).map { ["name": .string($0.name), "value": .string($0.value ?? "")] }
    }

    public static func select(_ body: String, path: String) throws -> JSONValue {
        guard var node = try? JSONValue.parse(Data(body.utf8)), path.first == "$", path.utf8.count <= 512 else {
            throw ToolError("Choose a JSON body and a path starting with $.")
        }
        var remaining = path.dropFirst()
        while let next = remaining.first {
            remaining.removeFirst()
            if next == "." {
                let key = remaining.prefix { $0 != "." && $0 != "[" }
                guard !key.isEmpty, let value = node[String(key)] else { throw ToolError("JSON field not found.") }
                node = value
                remaining = remaining.dropFirst(key.count)
            } else if next == "[", let end = remaining.firstIndex(of: "]"), let index = Int(remaining[..<end]),
                      let array = node.arrayValue, array.indices.contains(index) {
                node = array[index]
                remaining = remaining[remaining.index(after: end)...]
            } else { throw ToolError("Use .field and [index] steps with existing JSON values.") }
        }
        return node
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
            var req: [String: JSONValue] = [
                "method": row["method"] ?? "GET", "url": request?["url"] ?? .string(masked),
                "httpVersion": "", "headers": pairs(request?["headers"]), "queryString": request?["query"] ?? [],
                "cookies": [], "headersSize": -1, "bodySize": -1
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
    func archivedEvents(_ app: MCPApp) async throws -> ([JSONValue], JSONValue) {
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
        let marks = await diagnosticsState.annotations(peer: app.id, floor: page["cleared_through"]?.intValue ?? 0)
        let events = buffered.map { NetworkAnalysis.annotate($0, marks: marks) }
        return (events, page)
    }

    func archiveTool(_ name: String, _ args: Arguments, _ app: MCPApp) async throws -> MCPToolResult {
        let detailed = args.bool("include_details") == true
        if detailed { try await checkDetailAccess() }
        let (events, page) = try await archivedEvents(app)
        let available = Set(page["details_ids"]?.arrayValue?.compactMap(\.intValue) ?? [])
        if name == "trace_export" {
            let candidates = events.filter { NetworkAnalysis.matches($0, query: args.string("query") ?? "") }
            let rows = try await filtered(candidates, page: page, filter: criteria(args), app: app)
            var details: [Int64: JSONValue] = [:]
            if detailed {
                var budget = 1_200_000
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
            guard result.encoded().count <= 2_500_000 else { throw ToolError("Use a narrower export filter.") }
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
        return .report("\(result["differences"]?.arrayValue?.count ?? 0) differences", data: result)
    }
}

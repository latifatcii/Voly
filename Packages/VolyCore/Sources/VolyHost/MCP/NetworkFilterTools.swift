import Foundation

extension NetworkFilter {
    /// MCP clients may omit defaults. Reject unknown keys so a typo cannot widen an export.
    static func read(_ value: JSONValue) throws -> Self {
        guard let object = value.objectValue, value.encoded().count <= 32768 else {
            throw NetworkFilterError("Provide a small filter object.")
        }
        let encoder = JSONEncoder()
        var fields = try JSONValue.parse(encoder.encode(NetworkFilter())).objectValue ?? [:]
        for (key, value) in object {
            if key == "find" {
                guard let settings = value.objectValue, settings["text"]?.stringValue != nil else {
                    throw NetworkFilterError("Specify find.text and optional search settings.")
                }
                var options = try JSONValue.parse(encoder.encode(NetworkSearch(text: ""))).objectValue ?? [:]
                for (option, setting) in settings {
                    guard options[option] != nil else { throw NetworkFilterError("Unknown find option.") }
                    options[option] = setting
                }
                fields[key] = .object(options)
                continue
            }
            guard fields[key] != nil else { throw NetworkFilterError("Unknown filter option.") }
            fields[key] = value
        }
        if let rules = object["rules"]?.arrayValue {
            guard rules.count <= 10 else { throw NetworkFilterError("Use at most 10 conditions.") }
            fields["rules"] = .array(try rules.map { rule in
                guard let values = rule.objectValue, values["field"] != nil, values["value"] != nil else {
                    throw NetworkFilterError("Every rule requires a field and a string value.")
                }
                var output = try JSONValue.parse(encoder.encode(NetworkFilterRule())).objectValue ?? [:]
                if let field = NetworkField(rawValue: values["field"]?.stringValue ?? ""), field.isNumeric { output["op"] = "equals" }
                for (key, value) in values {
                    guard output[key] != nil else { throw NetworkFilterError("Unknown rule option.") }
                    output[key] = value
                }
                return .object(output)
            })
        }
        guard let filter = try? JSONDecoder().decode(Self.self, from: JSONValue.object(fields).encoded()) else {
            throw NetworkFilterError("Invalid filter. Use a field, operator and string value from the tool schema.")
        }
        try filter.validate()
        return filter
    }
}

extension NetworkFilterLibrary {
    func update(_ args: Arguments) throws -> JSONValue {
        let action = args.string("action")
        guard let name = args.raw["name"]?.stringValue else { throw NetworkFilterError("Give the filter a name.") }
        var values = presets
        if action == "create" {
            guard let filter = args.raw["filter"] else { throw NetworkFilterError("Choose a filter to save.") }
            values.append(NetworkFilterPreset(name: name, filter: try .read(filter), pinned: args.bool("pinned") ?? true))
        } else {
            let existing = try named(name)
            guard let index = values.firstIndex(of: existing) else { throw NetworkFilterError("Saved filter not found.") }
            switch action {
            case "update":
                if let input = args.raw["filter"] { values[index].filter = try .read(input) }
                if let title = args.raw["new_name"]?.stringValue { values[index].name = title }
                if let pinned = args.bool("pinned") { values[index].pinned = pinned }
            case "delete": values.remove(at: index)
            default: throw NetworkFilterError("Choose create, update or delete.")
            }
        }
        try replace(values)
        return ["count": .int(Int64(values.count))]
    }
}

extension MCPToolbox {
    static func enumList(_ description: String, _ values: [String]) -> JSONValue {
        ["type":"array", "description":.string(description), "items":string("Value", options:values)]
    }

    static let filterSpec: JSONValue = {
        let condition = schema([
            ("field", string("Field to inspect", options: NetworkField.allCases.map(\.rawValue))),
            ("op", string("Default contains for text and equals for numbers", options: NetworkOperator.allCases.map(\.rawValue))),
            ("value", string("Text or number. Duration uses ms, size uses bytes. Supports KB and MB.")),
            ("caseSensitive", boolean("Match case exactly")), ("enabled", boolean("Include this rule, default true"))
        ], required: ["field","value"])
        return schema([
            ("query", string("Simple route/summary query")),
            ("find", schema([
                ("text", string("Keep requests with search hits in these fields")),
                ("fields", enumList("Default all searchable fields", NetworkField.searchable.map(\.rawValue))),
                ("mode", string("Search mode", options: ["contains","wildcard","regex"])),
                ("caseSensitive", boolean("Match case")), ("wholeWord", boolean("Match whole words"))
            ], required: ["text"])),
            ("matchAny", boolean("Join enabled rules with OR instead of AND")),
            ("schemes", enumList("URL schemes", ["http","https"])),
            ("methods", enumList("HTTP methods", ["GET","POST","PUT","PATCH","DELETE","HEAD","OPTIONS","OTHER"])),
            ("statuses", ["type":"array", "items":["type":"integer","minimum":1,"maximum":5],
                           "description":"Status groups, e.g. [4,5] for 4xx or 5xx"]),
            ("flags", enumList("Require all selected flags", ["failed","slow","mocked","marked"])),
            ("types", enumList("Content types", ["json","text","form","xml","html","js","css","media","graphql","other"])),
            ("rules", ["type":"array","items":condition,"maxItems":10])
        ])
    }()

    static let filterInputs: [(String,JSONValue)] = [
        ("filter",filterSpec), ("preset",string("Saved filter name. Use instead of filter."))
    ]

    static let filterTools: [MCPTool] = [
        MCPTool(name:"network_filters", title:"List saved network filters",
                description:"List explicit named filters on this Mac. Requires Saved network filters and Network summaries.",
                inputSchema:schema([])),
        MCPTool(name:"network_save_filter", title:"Manage saved network filters",
                description:"Create, replace, rename, pin or delete a filter on this Mac. Only save non-sensitive criteria requested by the user. Requires full access and Saved network filters.",
                inputSchema:schema([("action",string("Operation", options:["create","update","delete"])),
                                    ("name",string("Current or new filter name")), ("filter",filterSpec),
                                    ("new_name",string("Optional new name for update")), ("pinned",boolean("Pin in the filter bar"))],
                                   required:["action","name"]), changesApp:true)
    ]

    static let searchInputs: [(String,JSONValue)] = [
        app, ("text", string("Query, wildcard or regular expression")),
        ("fields", enumList("Optional search scopes", NetworkField.searchable.map(\.rawValue))),
        ("mode", string("Search mode", options:["contains","wildcard","regex"])),
        ("case_sensitive", boolean("Match case exactly")), ("whole_word", boolean("Match whole words")),
        ("limit", integer("Limit text hits plus one per metadata-only exchange, 1–500. Default 100."))
    ] + filterInputs

    func filterTool(_ name: String, _ args: Arguments) async throws -> MCPToolResult {
        guard await inspector.allowsNetworkRead, let store = await inspector.networkFilterLibrary else {
            throw ToolError("Enable Network summaries and Saved network filters in AI Agents → Diagnostics.")
        }
        if name == "network_save_filter" {
            guard await inspector.access == .full else { throw ToolError("Allow Agents to Change the App.") }
            let result = try await store.update(args)
            return .report("Updated saved filters.", data: result)
        }
        let list = await store.presets
        let result = try JSONValue.parse(JSONEncoder().encode(list))
        guard await inspector.networkFilterLibrary != nil, await inspector.allowsNetworkRead else { throw ToolError("Saved filter permission was revoked.") }
        return .report("\(list.count) saved filters.", data:["presets":result])
    }

    func criteria(_ args: Arguments) async throws -> NetworkFilter {
        let filter: NetworkFilter
        if let name = args.raw["preset"] {
            guard args.raw["filter"] == nil, let title = name.stringValue else {
                throw ToolError("Provide either a saved preset name or a filter object.")
            }
            guard let library = await inspector.networkFilterLibrary else { throw ToolError("Enable Saved network filters.") }
            filter = try await library.named(title).filter
        } else if let raw = args.raw["filter"] {
            filter = try .read(raw)
        } else { filter = NetworkFilter() }
        if filter.requiresDetails { try await checkDetailAccess() }
        return filter
    }

    func filtered(_ rows: [JSONValue], page: JSONValue, filter: NetworkFilter, app: MCPApp) async throws -> [JSONValue] {
        if filter.isEmpty { return rows }
        let engine = try NetworkFilterEngine(filter)
        let ids = Set(page["details_ids"]?.arrayValue?.compactMap(\.intValue) ?? [])
        let details = await inspector.allowsNetworkDetails && filter.usesExchange
        var results: [JSONValue] = []
        for row in rows {
            try Task.checkCancellation()
            var data: JSONValue?
            if details, let id = row["id"]?.intValue, ids.contains(id) { data = try await matchData(id,app,filter:filter) }
            if engine.matches(row, exchange:data) { results.append(row) }
            if engine.timedOut { throw NetworkFilterError("Pattern too complex. Simplify the expression.") }
        }
        if details { try await checkDetailAccess() }
        guard await inspector.allowsNetworkRead else { throw ToolError("Network access was revoked.") }
        return results
    }

    // Header, URL and query searches should never need multi-megabyte bodies.
    private func matchData(_ id: Int64, _ app: MCPApp, filter: NetworkFilter, search: NetworkSearch? = nil) async throws -> JSONValue {
        var fields = Set(filter.rules.filter(\.enabled).map(\.field))
        for find in [filter.find,search].compactMap({ $0 }) {
            if find.fields.isEmpty { return try await exchange(id,app) }
            fields.formUnion(find.fields)
        }
        let request = fields.contains(.requestBody) || fields.contains(.operation)
        let response = fields.contains(.responseBody)
        return try await exchange(id,app,metadataOnly:!request && !response,
                                  side: request == response ? nil : request ? "request" : "response")
    }

    func searchExchanges(_ args: Arguments, _ app: MCPApp) async throws -> MCPToolResult {
        guard let term = args.raw["text"]?.stringValue, !term.isEmpty, term.utf8.count <= 512,
              let mode = NetworkOperator(rawValue: args.string("mode") ?? "contains"),
              [.contains,.regex,.wildcard].contains(mode), (1...500).contains(args.int("limit") ?? 100) else {
            throw ToolError("Use 1–512 bytes of text and a supported search mode. Limit must be 1–500.")
        }
        let limit = args.int("limit") ?? 100
        var fields = Set<NetworkField>()
        if let input = args.raw["fields"] {
            guard let array = input.arrayValue else { throw ToolError("Provide search fields as an array.") }
            for item in array {
                guard let field = NetworkField(rawValue: item.stringValue ?? ""), NetworkField.searchable.contains(field) else {
                    throw ToolError("Unknown search field.")
                }
                fields.insert(field)
            }
        }
        let options = NetworkSearch(text:term, fields:fields, mode:mode, caseSensitive:args.bool("case_sensitive") ?? false,
                                    wholeWord:args.bool("whole_word") ?? false)
        let summaryScope = !fields.isEmpty && fields.isSubset(of: [.url, .method, .status])
        if !summaryScope { try await checkDetailAccess() }
        let search = try NetworkSearchEngine(options)
        let criteria = try await criteria(args)
        let filter = try NetworkFilterEngine(criteria)
        let (events, page) = try await archivedEvents(app)
        var groups: [JSONValue] = []
        var count = 0
        var occurrences = 0
        var truncated = false
        let floor = page["cleared_through"]?.intValue ?? 0
        let captured = Set((page["details_ids"]?.arrayValue ?? []).prefix(200).compactMap(\.intValue).filter { $0 > floor })
        let extra = (page["retained_events"]?.arrayValue ?? []).prefix(200).filter {
            $0["id"]?.intValue.map(captured.contains) == true
        }
        let keyed = Dictionary((extra + events).compactMap { row in row["id"]?.intValue.map { ($0,row) } },
                               uniquingKeysWith: { _,last in last })
        let canMatchSummary = fields.isEmpty || !fields.isDisjoint(with:[.method,.status,.url])
        let ids = (canMatchSummary ? captured.union(keyed.keys) : captured).sorted()
        let canReadDetails = await inspector.allowsNetworkDetails
        var usedDetails = Set<Int64>()
        for number in ids {
            try Task.checkCancellation()
            let id = JSONValue.int(number)
            var data: JSONValue?
            if canReadDetails && captured.contains(number) && (!summaryScope || fields.contains(.url) || criteria.usesExchange) {
                data = try await matchData(number,app,filter:criteria,search:options)
                usedDetails.insert(number)
            } else if !summaryScope { try await checkDetailAccess() }
            let event = keyed[number] ?? ["id":id]
            let include = filter.matches(event, exchange:data)
            guard !filter.timedOut else { throw NetworkFilterError("Filter timed out. Simplify the expression.") }
            guard include else { continue }
            let metadata = search.metadataFields(event)
            let hits = search.hits(event, exchange:data, limit:limit - count + 1)
            guard !search.timedOut else { throw NetworkFilterError("Search timed out. Simplify the expression.") }
            guard !hits.isEmpty || !metadata.isEmpty else { continue }
            if count == limit { truncated = true; break }
            let visible = hits.prefix(limit - count)
            let names = Set(visible.map(\.field.path) + metadata.map(\.path))
            groups.append(["id":id,"fields":.array(names.sorted().map(JSONValue.string)),
                           "hits":.array(visible.map(\.json))])
            occurrences += visible.count
            count += max(1, visible.count)
            truncated = visible.count < hits.count
            if truncated { break }
        }
        if !usedDetails.isEmpty { try await validateRetained(app,details:usedDetails) }
        else if !summaryScope { try await checkDetailAccess() }
        guard await inspector.allowsNetworkRead else { throw ToolError("Network access was revoked.") }
        return .report("\(occurrences) text occurrences in \(groups.count) exchanges. Offsets are UTF-16 in the original filtered string.",
                       data: ["matches": .array(groups), "count": .int(Int64(count)),
                              "matched_exchange_count": .int(Int64(groups.count)), "occurrence_count": .int(Int64(occurrences)),
                              "pending_ids": page["pending_ids"] ?? [], "truncated": .bool(truncated)])
    }
}

private extension NetworkField {
    var path: String {
        switch self {
        case .method: "request.method"
        case .status: "response.status"
        case .url: "request.url"
        case .query: "request.query"
        case .requestHeaders: "request.headers"
        case .responseHeaders: "response.headers"
        case .requestBody: "request.body"
        case .responseBody: "response.body"
        case .operation: "request.operation_name"
        default: rawValue
        }
    }
}

private extension NetworkHit {
    var json: JSONValue {
        var row: [String:JSONValue] = ["field":.string(field.rawValue), "field_path":.string(field.path),
            "is_name":.bool(isName), "offset":.int(Int64(range.location)), "length":.int(Int64(range.length)),
            "snippet":.string(snippet), "snippet_offset":.int(Int64(snippetRange.location)),
            "snippet_length":.int(Int64(snippetRange.length))]
        if let index { row["index"] = .int(Int64(index)) }
        return .object(row)
    }
}

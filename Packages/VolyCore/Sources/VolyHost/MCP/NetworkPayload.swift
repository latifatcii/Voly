import Foundation
import VolyProtocol

extension MCPToolbox {
    static func captureOptions(_ args: Arguments, enhanced: Bool) throws -> [String:JSONValue] {
        var values: [String:JSONValue] = [:]
        let hosts: [String]
        if let input = args.raw["hosts"] {
            guard args.raw["host"] == nil, let list = input.arrayValue, list.allSatisfy({ $0.stringValue != nil }) else {
                throw ToolError("Specify hosts or host, never both.")
            }
            hosts = list.compactMap { $0.stringValue?.lowercased() }
        } else { hosts = [args.raw["host"]?.stringValue?.lowercased() ?? ""] }
        guard (1...8).contains(hosts.count), Set(hosts).count == hosts.count, hosts.allSatisfy({
            $0.range(of: #"^[a-z0-9][a-z0-9.-]{0,252}\z"#, options:.regularExpression) != nil
        }) else { throw ToolError("Choose 1–8 distinct, exact hostnames without port or scheme.") }
        let keys = ["capacity","per_host_capacity","body_limit_kib","memory_mib"]
        guard enhanced || (hosts.count == 1 && !keys.contains { args.raw[$0] != nil }) else {
            throw ToolError("This agent only supports single-host capture with fixed limits.")
        }
        if hosts.count == 1 { values["host"] = .string(hosts[0]) }
        else { values["hosts"] = .array(hosts.map(JSONValue.string)) }
        let sizes = ["ttl_seconds":1...(enhanced ? 1800 : 300), "capacity":1...200,
                     "memory_mib":4...32, "body_limit_kib":1...5120]
        for (key,range) in sizes where args.raw[key] != nil {
            guard let v = args.int(key), range.contains(v) else { throw ToolError("Use \(key) in \(range).") }
            values[key] = .int(Int64(v))
        }
        if args.raw["per_host_capacity"] != nil {
            guard let v = args.int("per_host_capacity"), v > 0, v <= (args.int("capacity") ?? 64) else {
                throw ToolError("Use a positive per-host limit no larger than capacity.")
            }
            values["per_host_capacity"] = .int(Int64(v))
        }
        return values
    }

    // The agent rechecks the ticket on every frame. Do not return partial data.
    private func chunk(_ id: Int64, side: String, offset: Int, total: Int, app: MCPApp) async throws -> Data {
        let page = try await debugAction("network_chunk",["id":.int(id),"side":.string(side),"offset":.int(Int64(offset))],app)
        guard page["total"]?.intValue == Int64(total), page["offset"]?.intValue == Int64(offset),
              let text = page["chunk"]?.stringValue, let data = Data(base64Encoded:text),
              data.count == min(HTTPRedaction.pageSize,total-offset) else { throw ToolError("Incomplete body page. Capture again.") }
        return data
    }

    func loadMessage(_ input: [String:JSONValue], id: Int64, side: String, app: MCPApp,
                     omit: Bool = false, curl: Bool = false) async throws -> [String:JSONValue] {
        var message = input
        if omit {
            if let value = message.removeValue(forKey:"body")?.stringValue {
                message["body_bytes"] = .int(Int64(value.utf8.count))
            }
            return message
        }
        guard input["paged"] == true else { return message }
        guard let size = input["body_bytes"]?.intValue, size > 0 && size <= HTTPRedaction.maxBody else {
            throw ToolError("Invalid body length.")
        }
        var data = Data(capacity:Int(size))
        while data.count < Int(size) {
            try Task.checkCancellation()
            if curl {
                guard await inspector.allowsRequestExport, await inspector.allowsNetworkRead else { throw ToolError("cURL access was revoked.") }
            } else { try await checkDetailAccess() }
            data.append(try await chunk(id,side:side,offset:data.count,total:Int(size),app:app))
        }
        if !curl { try await checkDetailAccess() }
        guard let body = String(data:data,encoding:.utf8) else { throw ToolError("Invalid UTF-8 body.") }
        message["body"] = .string(body)
        message["paged"] = nil
        return message
    }

    func bodyPage(_ id: Int64, side: String, offset: Int, app: MCPApp) async throws -> MCPToolResult {
        let meta = try await exchange(id,app,metadataOnly:true)
        guard let size = meta[side]?["body_bytes"]?.intValue, size > offset, size <= HTTPRedaction.maxBody else {
            throw ToolError(meta[side]?["omitted"]?.stringValue ?? "Offset outside the available body.")
        }
        var data: Data
        if meta[side]?["paged"] == true {
            data = try await chunk(id,side:side,offset:offset,total:Int(size),app:app)
        } else {
            let details = try await exchange(id,app,side:side)
            guard let text = details[side]?["body"]?.stringValue else { throw ToolError("Body unavailable.") }
            data = Data(text.utf8.dropFirst(offset))
        }
        try await checkDetailAccess()
        data = data.prefix(64 * 1024)
        for _ in 0...3 {
            if !data.isEmpty, let value = String(data:data,encoding:.utf8) {
                let next = Int64(offset+data.count)
                return .report("Sanitized UTF-8 body page. Offsets are bytes.",data:[
                    "id":.int(id),"side":.string(side),"body":.string(value),"body_bytes":.int(size),
                    "offset":.int(Int64(offset)),"next_offset":next == size ? .null : .int(next)])
            }
            if !data.isEmpty { data.removeLast() }
        }
        throw ToolError("Use the UTF-8 boundary from next_offset.")
    }
}

extension MCPToolbox {
    // A capture-based mock uses the source endpoint only. Do not copy cookies,
    // transport headers, private query criteria or another host's body.
    func captureRule(_ args: Arguments, _ app: MCPApp) async throws -> [String:JSONValue] {
        if let enabled = args.bool("enabled") {
            guard let id = args.raw["rule_id"]?.stringValue, !id.isEmpty,
                  Set(args.raw.keys).isSubset(of:["app","enabled","rule_id"]) else {
                throw ToolError("To toggle a rule provide only rule_id and enabled.")
            }
            return ["rule_id":.string(id),"enabled":.bool(enabled)]
        }
        guard args.raw["enabled"] == nil, args.raw["rule_id"] == nil else { throw ToolError("Specify a valid rule toggle.") }
        guard let source = args.raw["from_id"] else {
            guard args.raw["json_path"] == nil, args.raw["value"] == nil else { throw ToolError("Use from_id to edit an existing response.") }
            return try Self.validatedRule(args)
        }
        guard let id = source.intValue, id > 0 else { throw ToolError("Choose a retained event ID.") }
        let override = args.raw["body"]
        guard override == nil || (override?.stringValue != nil && args.raw["json_path"] == nil && args.raw["value"] == nil) else {
            throw ToolError("Supply edited JSON or one JSONPath change.")
        }
        let data = try await exchange(id,app,metadataOnly:override != nil,side:"response")
        guard let req = data["request"], let url = req["url"]?.stringValue.flatMap(URL.init(string:)),
              let host = url.host, let method = req["method"], let status = data["response"]?["status"],
              let body = (override ?? data["response"]?["body"])?.stringValue,
              override != nil || (!body.isEmpty && data["response"]?["omitted"] == nil),
              !url.path(percentEncoded:true).contains("REDACTED") else {
            throw ToolError(data["response"]?["omitted"]?.stringValue ?? "No complete response or exact path for this event.")
        }
        var fields = args.raw
        let path = url.path(percentEncoded:true)
        let endpoint: [String:JSONValue] = ["method":method,"host":.string(host),"path":.string(path.isEmpty ? "/" : path)]
        for (key,value) in endpoint {
            guard fields[key] == nil || fields[key] == value else { throw ToolError("Keep the original method, host and path.") }
            fields[key] = value
        }
        fields["status"] = fields["status"] ?? status
        if let selector = args.raw["json_path"]?.stringValue, let value = args.raw["value"] {
            fields["body"] = .string(try NetworkArchive.replacing(body,path:selector,with:value))
        } else {
            guard args.raw["json_path"] == nil && args.raw["value"] == nil else {
                throw ToolError("Supply both json_path and the replacement JSON value.")
            }
            fields["body"] = .string(body)
        }
        try await checkDetailAccess()
        var rule = try Self.validatedRule(Arguments(.object(fields)))
        rule["from_id"] = source
        return rule
    }

    private func canChangeNetwork() async throws {
        try Task.checkCancellation()
        guard await inspector.allowsNetworkChanges, await inspector.allowsNetworkRead, await inspector.access == .full else {
            throw ToolError("Network simulation access was revoked.")
        }
    }

    // Keep the one-frame legacy protocol for small rules and negotiate support
    // before uploading larger ones. Only the final command can install the rule.
    func setRule(_ input: [String:JSONValue], _ app: MCPApp, fromCapture: Bool = false) async throws -> JSONValue {
        var fields = input
        let body = input["body"]?.stringValue ?? ""
        let enhanced = body.utf8.count > 32768 || input["enabled"] != nil ||
            ["request_headers","response_headers","query_params"].contains { (input[$0]?.objectValue?.count ?? 0) > 20 }
        if enhanced {
            let probe = try await debugAction("trace_read",["limit":1],app)
            guard probe["large_bodies"] == true else {
                throw ToolError("This agent supports 32 KiB mock bodies and 20 fields per map, without rule toggling.")
            }
        } else { try await requireMockSets(app,for:fields) }
        let upload = JSONValue.string(UUID().uuidString)
        do {
            if body.utf8.count > 128 * 1024 {
                fields["body"] = nil
                fields["upload_id"] = upload
                let bytes = Data(body.utf8)
                for offset in stride(from:0,to:bytes.count,by:HTTPRedaction.pageSize) {
                    try await canChangeNetwork()
                    if fromCapture { try await checkDetailAccess() }
                    let end = min(offset + HTTPRedaction.pageSize, bytes.count)
                    var part: [String:JSONValue] = ["upload_id":upload, "offset":.int(Int64(offset)),
                        "chunk":.string(bytes[offset..<end].base64EncodedString())]
                    part["from_id"] = fields["from_id"]
                    let page = try await debugAction("mock_upload",part,app)
                    guard page["offset"] == .int(Int64(end)) else { throw ToolError("Incomplete mock transfer.") }
                }
                fields["offset"] = .int(Int64(bytes.count))
            }
            if fromCapture { try await checkDetailAccess() }
            try await canChangeNetwork()
            return try await debugAction("mock_set",fields,app)
        } catch {
            if fields["upload_id"] != nil {
                _ = try? await debugAction("mock_upload",["upload_id":upload,"enabled":false,"offset":0],app)
            }
            throw error
        }
    }
}

import Foundation
import VolyModels
import VolyProtocol

extension MCPToolbox {
    static let diagnosticsTools: [MCPTool] = {
        let rule: [(String, JSONValue)] = [("method",string("HTTP method")), ("host",string("Exact test host without scheme")),
                    ("path",string("Exact path beginning with /")), ("status",integer("HTTP status 200–599")),
                    ("query_params",fieldMap("Require all decoded query pairs. More specific rules take priority.")),
                    ("request_headers",fieldMap("Require all named request headers with exact values. No credentials.")),
                    ("operation_name",string("Exact GraphQL operationName from a GET query or a supported small JSON body")),
                    ("response_headers",fieldMap("Safe synthetic HTTP headers. Credential and transport headers are not accepted.")),
                    ("body",string("Synthetic JSON response, up to 5 MiB on large_bodies agents, otherwise 32 KiB")), ("timeout",boolean("Simulate a timeout")),
                    ("delay_ms",integer("Extra delay in milliseconds")), ("once",boolean("Use once, default true")),
                    ("ttl_seconds",integer("Expires after 1–300 seconds"))]
        let trace = [app, ("after", integer("Exclusive process event cursor")), ("limit",integer("1–200 events")),
                     ("query",string("Space-separated route text, host:, method:, status:>=400, slow:>300ms bytes:>10kb, id:, failed:true, path:, marked:true or mocked:true. Prefix a token with - to exclude"))] + filterInputs
        let target = ["method","host","path","status"]
        return [
            MCPTool(name:"diagnostics_status", title:"Check agent connection and access", description:"Verify the live host, read effective diagnostic grants, configured permission modes, tool count and up to 50 tool names and timestamps. No arguments are logged.", inputSchema:schema([])),
            MCPTool(name:"saved_links", title:"List favorite test links", description:"Session favorites for this app. Requires device controls.", inputSchema:schema([app])),
            MCPTool(name:"save_link", title:"Pin or remove a test link", description:"Manage session links for this app. No credentials, query or fragment.", inputSchema:schema([app,("url",string("Test deep link")),("remove",boolean("Forget the link"))],required:["url"]), changesApp:true),
            MCPTool(name:"trace_read", title:"Read network activity", description:"Bounded redacted HTTP summaries, latency histogram, repeated routes and coverage. Requires Network summaries.", inputSchema:schema(trace)),
            MCPTool(name:"wait_for_request", title:"Wait for an HTTP event", description:"Wait for a matching completed event after a cursor in the selected process.", inputSchema:schema(trace + [("timeout_ms",integer("250–30000"))])),
            MCPTool(name:"trace_pause", title:"Pause or resume capture", description:"Control local simulator metadata recording.", inputSchema:schema([app,("paused",boolean("Pause if true")),("inspect_json",boolean("Capture JSON keys and types on supported callbacks"))],required:["paused"]), changesApp:true),
            MCPTool(name:"curl_capture", title:"Capture request details for cURL", description:"Opt in to memory-only request export for one exact debug host. Repeat the action, then use export_curl with a curl_ids event. Disable to erase details. Requires cURL request export, network summaries and full access.", inputSchema:schema([app,("enabled",boolean("Enable capture or erase the buffer")),("host",string("Required when enabled, no scheme or port")),("ttl_seconds",integer("1–300, default 60"))],required:["enabled"]), changesApp:true),
            MCPTool(name:"export_curl", title:"Copy an HTTP request as cURL", description:"Return a shell-quoted command without executing it. Sensitive fields are filtered. Other data may be private. Review before use. Requires cURL request export and network summaries.", inputSchema:schema([app,("id",integer("Event number listed in curl_ids"))],required:["id"])),
            MCPTool(name:"trace_clear", title:"Clear recorded requests", description:"Remove buffered network events.", inputSchema:schema([app]), changesApp:true),
            MCPTool(name:"capture_launch", title:"Relaunch with startup capture", description:"Restart an app and verify startup capture. Choose app, or for a running iOS app without an agent supply both bundle_id and simulator from list_apps. Refresh list_apps for the new process.",inputSchema:schema([app,("bundle_id",string("Running iOS bundle without an agent")),("simulator",string("Exact simulator UDID for bundle_id"))]),changesApp:true),
            MCPTool(name:"mock_set", title:"Simulate an HTTP response", description:"Set a rule with method, host, path and status. Or clone from_id and optionally replace one json_path using value. Toggle an existing rule with rule_id and enabled. Up to 20 routes, identical matchers replace earlier rules.",inputSchema:schema([app] + rule + [
                ("rule_id",string("Toggle a retained rule by ID")),("enabled",boolean("Suspend or resume this rule")),
                ("from_id",integer("Use the sanitized captured JSON and same route. Add match conditions explicitly.")),
                ("json_path",string("Existing JSON field to edit, e.g. $.items[0].title")),
                ("value",["description":"Replacement JSON value at json_path"])] ),changesApp:true),
            MCPTool(name:"mock_clear", title:"Remove response rule", description:"Remove a single mock by rule_id, or all when omitted.",inputSchema:schema([app,("rule_id",string("One rule ID from trace_read.mocks"))]),changesApp:true),
            MCPTool(name:"throttle",title:"Simulate latency or offline",description:"Delay supported app requests or simulate offline. Zero delay and offline=false restore normal behavior.",inputSchema:schema([app,("delay_ms",integer("0–10000")),("offline",boolean("Simulate offline")),("ttl_seconds",integer("1–300"))]),changesApp:true),
            MCPTool(name:"response_contract",title:"Check a JSON contract",description:"Save, compare or forget a response schema in session memory using a visible event ID.",inputSchema:schema([app,("id",integer("Event ID")),("action",string("Operation",options:["save","compare","remove"]))],required:["id","action"]),changesApp:true),
            MCPTool(name:"run_scenario",title:"Verify a simulated failure",description:"Install a one-shot response, optionally open a deep link, require an actual hit, wait for an element and verify saved checks. Cleans up on exit.",inputSchema:schema([app]+rule+[("from_id",integer("Bound source event for edited captured JSON")),("url",string("Optional test deep link")),("accessibility_id",string("Expected visible stable identifier")),("expected_text",string("Require this text in the visible target after the response")),("config",["type":"object"]),("timeout_ms",integer("250–30000"))],required:target+["accessibility_id"]),changesApp:true),
            MCPTool(name:"performance_sample",title:"Read performance counters",description:"Sample available process CPU, memory, frames and responsiveness on demand.",inputSchema:schema([app])),
            MCPTool(name:"app_console",title:"Inspect recent console output",description:"Selected process only. Sensitive lines filtered, max 100 lines. Requires separate console permission.",inputSchema:schema([app,("filter",string("Local text filter"))])),
            MCPTool(name:"create_issue_report",title:"Build a local issue report",description:"Standalone HTML with masked pixels, device information, checks and optional notes. Review before sharing.",inputSchema:schema([app,("config",["type":"object"]),("steps",string("Reproduction notes")),("mask_ids",["type":"array","items":["type":"integer"]]),("snapshot",string("Optional baseline id"))])),
            MCPTool(name:"design_diff",title:"Compare a reference PNG",description:"Compare the app image with a same-aspect reference. Returns changed pixels and a difference image.",inputSchema:schema([app,("png",string("Base64 reference PNG up to 4 MiB")),("tolerance",integer("0–255 per channel")),("skip_top",integer("Top percent to exclude")),("skip_bottom",integer("Bottom percent to exclude")),("include_capture",boolean("Also include unmasked app image"))],required:["png"]))
        ] + exchangeTools + filterTools
    }()

    func diagnostics(_ name: String, _ args: Arguments) async throws -> MCPToolResult {
        if Self.filterTools.contains(where: { $0.name == name }) { return try await filterTool(name, args) }
        if name == "diagnostics_status" {
            let permissions = await diagnosticPermissions()
            let modes = await configuredPermissionModes()
            var description = "Connected · \(tools.count) tools."
            if modes != [:] {
                description += "\nPermission modes · " + String(decoding: modes.encoded(), as: UTF8.self)
            }
            return .report(description, data:["permissions":permissions, "permission_modes":modes, "tools":.int(Int64(tools.count)), "calls":.array(await inspector.diagnosticHistory())])
        }
        if name == "capture_launch", args.raw["bundle_id"] != nil || args.raw["simulator"] != nil {
            return try await captureWithoutAgent(args)
        }
        let app = try await targetApp(args)
        if name == "create_issue_report" || name == "design_diff" {
            guard await inspector.allowsReports else { throw ToolError("Enable Issue reports in AI Agents → Diagnostics.") }
            if name == "design_diff" { return try await designDiff(args, app) }
            return try await issueReport(args, app)
        }
        let device = try LabDevice(app: app)
        switch name {
        case "saved_links", "save_link":
            guard await inspector.allowsDeviceControls else { throw ToolError("Enable Simulator controls to access favorites.") }
            if name == "saved_links" { return try await diagnosticsState.links(app: app) }
            guard let url = args.string("url"), await inspector.access == .full else { throw ToolError("Select a URL and enable changes.") }
            return try await diagnosticsState.links(app: app, url: url, remove: args.bool("remove") ?? false)
        case "app_console":
            guard await inspector.allowsConsole, let pid = app.pid, pid > 0 else {
                throw ToolError("Choose a simulator process and enable App console in AI Agents → Diagnostics.")
            }
            let output = try await device.android
                ? device.adb(["logcat","-d","--pid=\(pid)","-t","300","-v","brief"])
                : device.sim("spawn", ["log","show","--last","30s","--style","compact","--predicate","processID == \(pid)"])
            guard await inspector.allowsConsole, await inspector.apps().contains(where: { $0.id == app.id }) else {
                throw ToolError("Console permission or process changed.")
            }
            let lines = Self.consoleLines(output, filter: args.string("filter") ?? "")
            return .report(lines.joined(separator:"\n"), data:["lines":.array(lines.map(JSONValue.string))])
        case "performance_sample":
            guard await inspector.allowsPerformance else { throw ToolError("Enable Performance metrics in AI Agents → Diagnostics.") }
            let data = try await debugAction("telemetry", [:], app)
            return .report(String(decoding:data.encoded(),as:UTF8.self),data:data)
        case "capture_launch":
            guard await inspector.allowsDeviceControls, await inspector.allowsNetworkRead, await inspector.access == .full else {
                throw ToolError("Launch capture needs device controls, network summaries and full editing permission.")
            }
            guard await lab.reserve(device.lockKey) else { throw ToolError("Wait for the active device operation.") }
            guard await diagnosticsState.reserve(app.id) else {
                await lab.release(device.lockKey)
                throw ToolError("Wait for the active network simulation.")
            }
            do { try await inspector.captureLaunch(app) }
            catch {
                await diagnosticsState.release(app.id)
                await lab.release(device.lockKey)
                throw error
            }
            await diagnosticsState.release(app.id)
            await lab.release(device.lockKey)
            return .text("Started \(app.name) with launch capture. Reconnect to the new process in list_apps.")
        default: break
        }
        guard await inspector.allowsNetworkRead else { throw ToolError("Enable Network summaries in AI Agents → Diagnostics.") }
        if Self.exchangeTools.contains(where: { $0.name == name }) {
            return try await exchangeTool(name, args, app)
        }
        if name == "curl_capture" || name == "export_curl" {
            guard await inspector.allowsRequestExport else {
                throw ToolError("Enable cURL request export in AI Agents → Diagnostics.")
            }
            if name == "export_curl" {
                guard let id = args.int("id"), id > 0 else { throw ToolError("Select a captured request ID.") }
                let meta = try await debugAction(name, ["id":.int(Int64(id)), "chunked":true], app)
                let request = try await JSONValue.object(loadMessage(meta.objectValue ?? [:],id:Int64(id),side:"request",app:app,curl:true))
                guard await inspector.allowsRequestExport, await inspector.allowsNetworkRead else {
                    throw ToolError("Request access was revoked.")
                }
                let command = try CurlCommand.render(request)
                guard await inspector.allowsRequestExport, await inspector.allowsNetworkRead else {
                    throw ToolError("Request access was revoked.")
                }
                let redacted = request["redacted"] == true
                return .report(command, data: ["id": .int(Int64(id)), "command": .string(command), "redacted": .bool(redacted)])
            }
            guard await inspector.access == .full, let enabled = args.bool("enabled") else {
                throw ToolError("Provide enabled and allow agents to change the app.")
            }
            var input: [String: JSONValue] = ["enabled": .bool(enabled)]
            if enabled {
                let ttl = args.int("ttl_seconds") ?? 60
                guard let host = args.string("host")?.lowercased(), (1...300).contains(ttl),
                      host.range(of: #"^[a-z0-9][a-z0-9.-]{0,252}\z"#, options: .regularExpression) != nil else {
                    throw ToolError("Specify one exact hostname without a scheme or port and a lifetime of 1–300 seconds.")
                }
                input["host"] = .string(host)
                input["ttl_seconds"] = .int(Int64(ttl))
            }
            let result = try await debugAction(name, input, app)
            guard await inspector.allowsRequestExport, await inspector.allowsNetworkRead, await inspector.access == .full else {
                if enabled { _ = try? await debugAction(name,["enabled":false],app) }
                throw ToolError("Request access was revoked.")
            }
            return .report(enabled ? "Capture enabled. Repeat the action and select a new request." : "Request details erased.", data: result)
        }
        if name == "trace_read" || name == "wait_for_request" || name == "response_contract" {
            return try await trace(name,args,app)
        }
        guard await inspector.allowsNetworkChanges, await inspector.access == .full else {
            throw ToolError("Enable Network simulation and Allow Agents to Change the App.")
        }
        guard await diagnosticsState.reserve(app.id) else { throw ToolError("Another network change is in progress.") }
        do {
            let result = try await changeNetwork(name,args,app)
            await diagnosticsState.release(app.id)
            return result
        } catch {
            await diagnosticsState.release(app.id)
            throw error
        }
    }

    private func captureWithoutAgent(_ args: Arguments) async throws -> MCPToolResult {
        guard await inspector.allowsDeviceControls, await inspector.allowsNetworkRead, await inspector.access == .full else {
            throw ToolError("Launch capture needs device controls, network summaries and full editing permission.")
        }
        guard args.raw["app"] == nil, let bundle = args.string("bundle_id"),
              let udid = args.string("simulator"), UUID(uuidString: udid) != nil,
              bundle.range(of: #"^[A-Za-z0-9_][A-Za-z0-9_.-]{0,254}\z"#, options: .regularExpression) != nil else {
            throw ToolError("Use app alone, or provide bundle_id and the exact iOS simulator UDID from list_apps.")
        }
        let overview = await inspector.overview()
        guard let device = overview.simulators.first(where: { $0.platform == .iOS && $0.udid.caseInsensitiveCompare(udid) == .orderedSame }),
              device.appsWithoutAgent.contains(bundle),
              !overview.apps.contains(where: { $0.simulatorUDID == device.udid && $0.bundleIdentifier == bundle }) else {
            throw ToolError("Select a running app without an agent from list_apps, or pass the connected app handle instead.")
        }
        let key = LabDevice.lockKey(.iOS, device.udid)
        guard await lab.reserve(key) else { throw ToolError("Wait for the active device operation.") }
        do {
            try await inspector.captureLaunch(bundleIdentifier: bundle, simulatorUDID: device.udid)
            await lab.release(key)
            return .text("Verified launch capture for \(bundle) on \(device.name). Refresh list_apps for its handle.")
        } catch {
            await lab.release(key)
            throw error
        }
    }

    static func consoleLines(_ output: String, filter: String) -> [String] {
        output.split(separator:"\n").suffix(1000).compactMap { line -> String? in
            let value = String(line.prefix(1024))
            guard value.range(of:#"(?i)authorization|bearer|cookie|password|passcode|secret|session[_-]?id|token|api[_-]?key|private key|https?://[^ ]*\?|[\w.+-]+@[\w.-]+|\b[A-Za-z0-9_\-]{32,}\b"#,options:.regularExpression) == nil,
                  filter.isEmpty || value.localizedCaseInsensitiveContains(filter) else { return nil }
            return value
        }.suffix(100).map { $0 }
    }

    func debugAction(_ name: String, _ input: [String:JSONValue], _ app: MCPApp) async throws -> JSONValue {
        let command = DebugAction(name:name,payload:String(decoding:JSONValue.object(input).encoded(),as:UTF8.self))
        let reply = try await send(.debugAction(command), to:app)
        if case .error(let error) = reply { throw error }
        guard case .debugResult(let result) = reply, result.name == name, result.payload.utf8.count <= 4_194_304,
              let data = try? JSONValue.parse(Data(result.payload.utf8)), data.objectValue != nil else {
            throw ToolError("No diagnostics response. Relaunch this debug app with the latest Voly agent.")
        }
        if let error = data["error"]?.stringValue, !error.isEmpty { throw ToolError(error) }
        return data
    }

    private func trace(_ name:String, _ args:Arguments, _ app:MCPApp) async throws -> MCPToolResult {
        let deadline = ContinuousClock.now.advanced(by:.milliseconds(min(30000,max(250,args.int("timeout_ms") ?? 5000))))
        var cursor = max(0,args.int("after") ?? 0)
        let limit = min(200,max(1,args.int("limit") ?? 200))
        let query = args.string("query") ?? ""
        let filter = try await criteria(args)
        repeat {
            try Task.checkCancellation()
            var request: [String: JSONValue] = ["limit": .int(Int64(limit))]
            if cursor > 0 || args.int("after") != nil || name == "wait_for_request" { request["after"] = .int(Int64(cursor)) }
            if name == "response_contract", let id = args.int("id"), id > 0 {
                request["after"] = .int(Int64(id-1))
                request["limit"] = 1
            }
            let data = try await debugAction("trace_read",request,app)
            guard await inspector.allowsNetworkRead else { throw ToolError("Network permission was revoked.") }
            var output = data.objectValue ?? [:]
            var all = data["events"]?.arrayValue ?? []
            if data["inspect_json"] == false { all = all.map(NetworkTraceWindow.withoutSchema) }
            cursor = max(cursor,Int(all.compactMap { $0["id"]?.intValue }.max() ?? 0))
            let marks = await diagnosticsState.annotations(peer: app.id, floor: data["cleared_through"]?.intValue ?? 0)
            output["marks"] = .object(marks)
            if !marks.isEmpty { all = all.map { NetworkAnalysis.annotate($0, marks: marks) } }
            let candidates = all.filter { NetworkAnalysis.matches($0,query:query) }
            let events = try await filtered(candidates, page: data, filter: filter, app: app)
            if name == "response_contract" {
                guard let id = args.int("id"), let event = events.first(where:{ $0["id"]?.intValue == Int64(id) }) else {
                    throw ToolError("Select an event still in the current capture.")
                }
                return try await diagnosticsState.contract(event,app:app,action:args.string("action") ?? "")
            }
            if name != "wait_for_request" || !events.isEmpty {
                output["events"] = .array(events)
                output["cursor"] = .int(Int64(cursor))
                output["analytics"] = NetworkAnalysis.summarize(events)
                let lines = events.suffix(25).map { event in
                    "\(NetworkAnalysis.route(event)) · \(event["status"]?.intValue ?? 0) · \(Int(event["duration_ms"]?.doubleValue ?? 0)) ms"
                }
                return .report((["\(events.count) events · \(data["coverage"]?.stringValue ?? "limited coverage")"] + lines).joined(separator:"\n"),data:.object(output))
            }
            if all.count < limit || all.last?["id"]?.intValue == nil { try await Task.sleep(for:.milliseconds(200)) }
        } while .now < deadline
        throw ToolError("No matching network event before timeout. Check the process, coverage and capture state.")
    }


    static func validatedRule(_ args: Arguments) throws -> [String:JSONValue] {
        let method = args.string("method")?.uppercased() ?? ""
        guard ["GET","HEAD","POST","PUT","PATCH","DELETE","OPTIONS"].contains(method),
              let host = args.raw["host"]?.stringValue?.lowercased(),
              host.range(of:#"^[a-z0-9][a-z0-9.-]{0,252}\z"#,options:.regularExpression) != nil,
              let path = args.raw["path"]?.stringValue, path.hasPrefix("/"), path.utf8.count <= 1024,
              !path.contains(where:{ $0.isWhitespace || "*?#".contains($0) }),
              let code = args.raw["status"]?.intValue, (200...599).contains(code) else {
            throw ToolError("Use an exact method, host, path without query or wildcards, and HTTP status 200–599.")
        }
        let query = try NetworkFields.map(args.raw["query_params"], headers: false)
        let headers = try NetworkFields.map(args.raw["response_headers"], headers: true)
        let required = try NetworkFields.map(args.raw["request_headers"], headers: true)
        guard args.raw["body"] == nil || args.raw["body"]?.stringValue != nil else { throw ToolError("Use a JSON string for the response body.") }
        let body = args.raw["body"]?.stringValue ?? ""
        guard body.utf8.count <= HTTPRedaction.maxBody else {
            throw ToolError("Mock body is \(body.utf8.count) bytes. Limit is 5242880 bytes.")
        }
        let bytes = Data(body.utf8)
        guard body.isEmpty || (HTTPRedaction.withinJSONBudget(bytes) &&
            (try? JSONSerialization.jsonObject(with:bytes,options:.fragmentsAllowed)) != nil) else {
            throw ToolError("Invalid or overly complex JSON mock body.")
        }
        let delay = args.int("delay_ms") ?? 0, ttl = args.int("ttl_seconds") ?? 60
        guard (0...10000).contains(delay), (1...300).contains(ttl) else { throw ToolError("Use 0–10000 ms and 1–300 seconds.") }
        var fields: [String:JSONValue] = ["method":.string(method),"host":.string(host),"path":.string(path),"status":.int(code),
                "delay_ms":.int(Int64(delay)),"ttl_seconds":.int(Int64(ttl)),"once":.bool(args.bool("once") ?? true),
                "timeout":.bool(args.bool("timeout") ?? false),"body":.string(body),"rule_id":.string(UUID().uuidString)]
        if !query.isEmpty { fields["query_params"] = .object(query) }
        if !headers.isEmpty { fields["response_headers"] = .object(headers) }
        if !required.isEmpty { fields["request_headers"] = .object(required) }
        if let value = args.raw["operation_name"] {
            guard let name = value.stringValue,
                  name.range(of: #"^[_A-Za-z][_0-9A-Za-z]{0,127}\z"#, options: .regularExpression) != nil else {
                throw ToolError("Choose an exact GraphQL operation name up to 128 characters.")
            }
            fields["operation_name"] = value
        }
        return fields
    }

    private func changeNetwork(_ name:String, _ args: Arguments, _ app: MCPApp) async throws -> MCPToolResult {
        var values: [String:JSONValue] = [:]
        switch name {
        case "trace_pause":
            guard let paused = args.bool("paused") else { throw ToolError("Choose paused=true or false.") }
            values["paused"] = .bool(paused)
            if let inspect = args.bool("inspect_json") { values["inspect_json"] = .bool(inspect) }
        case "mock_set": values = try await captureRule(args,app)
        case "throttle":
            let delay = args.int("delay_ms") ?? 0, ttl = args.int("ttl_seconds") ?? 60
            guard (0...10000).contains(delay), (1...300).contains(ttl) else { throw ToolError("Invalid latency or expiry.") }
            values = ["offline":.bool(args.bool("offline") ?? false),"delay_ms":.int(Int64(delay)),"ttl_seconds":.int(Int64(ttl))]
        case "run_scenario":
            let device = try LabDevice(app: app)
            guard await lab.reserve(device.lockKey) else { throw ToolError("Wait for the active device operation.") }
            do {
                let result = try await scenario(args, app)
                await lab.release(device.lockKey)
                return result
            } catch {
                await lab.release(device.lockKey)
                throw error
            }
        case "mock_clear":
            if let value = args.raw["rule_id"] {
                guard let id = value.stringValue, id.range(of: #"^[a-zA-Z0-9_.-]{1,100}\z"#, options: .regularExpression) != nil else {
                    throw ToolError("Choose a rule ID from trace_read.")
                }
                try await requireMockSets(app)
                values["rule_id"] = .string(id)
            }
        case "trace_clear": break
        default: throw ToolError("Unknown network action.")
        }
        let result: JSONValue
        if name == "mock_set" {
            result = try await setRule(values,app,fromCapture:args.raw["from_id"] != nil)
        } else { result = try await debugAction(name,values,app) }
        if name == "trace_clear" { await diagnosticsState.clearMarks(peer: app.id) }
        return .report(result["message"]?.stringValue ?? "Applied to \(app.name).",data:result)
    }

    private func scenario(_ args:Arguments, _ app:MCPApp) async throws -> MCPToolResult {
        var rule = try await captureRule(args,app)
        guard let ruleID = rule["rule_id"], let target = args.string("accessibility_id"), !target.isEmpty else {
            throw ToolError("Provide the expected accessibility_id.")
        }
        let wait = min(30000,max(250,args.int("timeout_ms") ?? 10000))
        var input: [String:JSONValue] = ["app":.string(app.id),"accessibility_id":.string(target),"timeout_ms":.int(Int64(wait))]
        if let text = args.string("expected_text"), !text.isEmpty { input["text"] = .string(text) }
        if let config = args.raw["config"] {
            guard try AuditConfig.read(config.encoded()).checks?.isEmpty == false else { throw ToolError("Provide saved checks.") }
            input["config"] = config
        }
        let current = try await debugAction("trace_read",["limit":1],app)
        if rule["request_headers"] != nil || rule["operation_name"] != nil {
            guard current["advanced_matchers"] == true else { throw ToolError("Relaunch the app to enable header and GraphQL matching.") }
        }
        if rule["query_params"] != nil || rule["response_headers"] != nil {
            guard current["mocks"]?.arrayValue != nil else { throw ToolError("Relaunch the app with the current Voly agent to use rule sets.") }
        }
        guard current["mocks"]?.arrayValue?.contains(where: { $0["active"] == true || $0["enabled"] == false }) != true,
              (current["mocks"]?.arrayValue != nil || current["mock"]?.objectValue == nil), current["paused"]?.boolValue != true, current["offline"] != true, (current["delay_ms"]?.intValue ?? 0) == 0 else {
            throw ToolError("Resume capture and remove active or disabled rules and latency or offline settings first.")
        }
        rule["once"] = true
        rule["ttl_seconds"] = 45
        let result: Result<MCPToolResult,Error>
        do {
            _ = try await setRule(rule,app,fromCapture:rule["from_id"] != nil)
            if let link = args.string("url"), !link.isEmpty {
                guard let url = URL(string:link), url.scheme != nil, await inspector.access == .full,
                      await inspector.allowsNetworkChanges, case .urlResult(true,_) = try await send(.openURL(url:url),to:app)
                else { throw ToolError("The test link could not be opened.") }
            }
            let deadline = ContinuousClock.now.advanced(by:.milliseconds(wait))
            var cursor = current["events"]?.arrayValue?.last?["id"]?.intValue ?? 0
            var match: JSONValue?
            repeat {
                try Task.checkCancellation()
                guard await inspector.access == .full, await inspector.allowsNetworkChanges, await inspector.allowsNetworkRead else {
                    throw ToolError("Permission revoked during scenario.")
                }
                let page = try await debugAction("trace_read",["limit":200, "after":.int(cursor)],app)
                let events = page["events"]?.arrayValue ?? []
                match = events.first { event in
                    guard event["rule_id"] == ruleID, event["mocked"] == true else { return false }
                    if rule["timeout"] == true {
                        return event["status"] == 0 && ["timeout", "URL error -1001"].contains(event["error"]?.stringValue ?? "")
                    }
                    return event["status"] == rule["status"] && event["error"] == nil
                }
                if match != nil { break }
                let next = events.last?["id"]?.intValue ?? cursor
                if events.count < 200 || next <= cursor { try await Task.sleep(for:.milliseconds(200)) }
                cursor = max(cursor, next)
            } while .now < deadline
            guard let hit = match else { throw ToolError("No confirmed mock hit. UI assertions were not run.") }
            let state = try await runLabTool("wait_for_view",Arguments(.object(input)))
            guard !state.isError else { throw ToolError(state.text) }
            let checked = try await runAuditTool(input["config"] == nil ? "audit_screen" : "verify_fix",Arguments(.object(input)))
            guard !checked.isError, let report = checked.structuredContent else { throw ToolError(checked.text) }
            guard await inspector.access == .full, await inspector.allowsNetworkChanges, await inspector.allowsNetworkRead else {
                throw ToolError("Permission revoked during verification.")
            }
            let passed = report["incomplete"] != true && report["violations"]?.intValue == 0 && (report["skipped"]?.intValue ?? 0) == 0
            var outcome = MCPToolResult.report("Matched the one-shot response. \(state.text)\n\(checked.text)",
                    data:["event":hit, "view":state.structuredContent ?? .null, "audit":report, "restored":true, "passed":.bool(passed)])
            outcome.isError = !passed
            result = .success(outcome)
        } catch { result = .failure(error) }
        do { _ = try await debugAction("mock_clear",["rule_id":ruleID],app) }
        catch { throw ToolError("Could not confirm cleanup. Check the rule or wait for its 45-second expiry.") }
        return try result.get()
    }
}

#if os(macOS)
import Foundation
import VolyHost
import VolyModels
import VolyProtocol

private let usage = """
Usage: volyctl check [target] [--config checks.json] [--format text|json|junit] [--report-only] [--fail-on-skipped]
  --demo                            Scan the Storefront sample without contacting a device.
  --app <handle or unique bundle>    Inspect using a running Voly.app. Defaults to the selected app.
  --ios <udid> --app <bundle>        Directly inspect an instrumented simulator app.
  --android <serial> --app <package> Directly attach to this Android debug app.
  --snapshot <file> --platform ios|android
                                     Read a saved describeScreen reply, or a raw ScreenDescription.
Direct mode is for isolated test devices. It may disconnect a live inspector.
Optional --socket <path> for Voly.app, --agent-dir <dir> and --adb <path> for Android direct.
Exit 0 for success or advisory warnings, 1 on input/transport error, 2 for violations,
3 for skipped or incomplete checks when --fail-on-skipped is given.
"""

func runChecks(_ arguments: [String], coordinator: VolyInjectionCoordinator) async throws {
    if arguments.contains("--help") || arguments.contains("-h") {
        print(usage)
        return
    }
    let options = ["--app", "--config", "--format", "--socket", "--snapshot", "--platform", "--ios", "--android", "--adb", "--agent-dir"]
    var values: [String: String] = [:]
    var iterator = arguments.makeIterator()
    while let option = iterator.next() {
        if ["--report-only", "--fail-on-skipped", "--demo"].contains(option) {
            values[option] = "true"
            continue
        }
        guard options.contains(option), values[option] == nil,
              let value = iterator.next(), !value.hasPrefix("--"), !value.isEmpty else {
            throw Failure("Invalid option \(option).\n" + usage)
        }
        values[option] = value
    }
    let sources = ["--socket", "--ios", "--android", "--snapshot", "--demo"].filter { values[$0] != nil }
    let format = values["--format"] ?? "text"
    guard sources.count <= 1, ["text", "json", "junit"].contains(format),
          values["--platform"] == nil || values["--snapshot"] != nil,
          values["--android"] != nil || (values["--adb"] == nil && values["--agent-dir"] == nil) else {
        throw Failure(usage)
    }
    let config: AuditConfig
    do {
        if let path = values["--config"] {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            config = try AuditConfig.read(data)
        } else {
            config = AuditConfig()
        }
    } catch let error as AuditError {
        throw Failure(error.localizedDescription)
    }

    let report: AuditReport
    if values["--demo"] != nil {
        guard values["--app"] == nil else { throw Failure(usage) }
        report = ScreenAudit.run(InspectorSample().screen, platform: .iOS, config: config)
    } else if let path = values["--snapshot"] {
        guard let raw = values["--platform"]?.lowercased(), ["ios", "android"].contains(raw), values["--app"] == nil else {
            throw Failure(usage)
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let screen: ScreenDescription
        if case .screenDescription(let value)? = try? Framing.decoder.decode(Response.self, from: data) {
            screen = value
        } else {
            screen = try Framing.decoder.decode(ScreenDescription.self, from: data)
        }
        report = ScreenAudit.run(screen, platform: raw == "android" ? .android : .iOS, config: config)
    } else {
        var fields: [String: JSONValue] = ["config": try JSONValue.parse(config.jsonData())]
        if let app = values["--app"] { fields["app"] = .string(app) }
        let result: MCPToolResult?
        if let udid = values["--ios"] {
            guard values["--app"] != nil else { throw Failure(usage) }
            let toolbox = MCPToolbox(inspector: DirectInspector(udid: udid, coordinator: coordinator))
            result = await toolbox.call("audit_screen", arguments: .object(fields))
        } else if let serial = values["--android"] {
            guard let app = values["--app"] else { throw Failure(usage) }
            let integration = try makeAndroidIntegration(arguments)
            let inspector = AndroidDirectInspector(integration: integration, serials: [serial],
                                                   packageFilter: app, send: sendToAndroidAgent)
            result = await MCPToolbox(inspector: inspector).call("audit_screen", arguments: .object(fields))
            await integration.releaseAll()
        } else {
            let request: JSONValue = [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": ["name": "audit_screen", "arguments": .object(fields)]
            ]
            let socket = values["--socket"] ?? MCPEndpoint.socketPath
            let reply = try JSONValue.parse(MCPSocketClient.roundTrip(request.encoded(), path: socket))
            if let message = reply["error"]?["message"]?.stringValue { throw Failure(message) }
            result = reply["result"].flatMap(MCPToolResult.init(json:))
        }
        guard let result, !result.isError, let data = result.structuredContent else {
            throw Failure(result?.text ?? "The agent did not return an audit report. Check your Voly version.")
        }
        report = try JSONDecoder().decode(AuditReport.self, from: data.encoded())
    }

    switch format {
    case "json":
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        print(String(decoding: try encoder.encode(report), as: UTF8.self))
    case "junit": print(report.junit)
    default: print(report.text)
    }
    if values["--report-only"] == nil {
        if report.violations > 0 { exit(2) }
        if report.incomplete, values["--fail-on-skipped"] != nil { exit(3) }
    }
}
#endif

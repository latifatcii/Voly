#if os(macOS)
import Foundation
import VolyHost

private let matrixUsage = """
Usage: volyctl matrix [--app <handle or bundle>] [--config checks.json] [--format text|json|junit]
  --languages en,fr          Omit to keep the current language.
  --rtl                      Force right-to-left layout.
  --appearances light,dark   Temporarily change the device appearance.
  --sizes large,xxxl         Text sizes from xs through accessibility-xxxl.
  --contrast normal,high     iOS Simulator only.
  --additional-apps id,id    Also run on these exact process handles.
  --socket path              Connect to this Voly.app socket.
Up to 24 combinations. Requires Voly.app and write access. Device-wide changes
also require Simulator controls. Restores settings even if a check fails.
Exit 2 for violations, 3 for incomplete checks with --fail-on-skipped.
Use --report-only to return 0 for both.
"""

private let deviceUsage = """
Usage: volyctl device <action> [--app <handle or bundle>] [--params '<json>'] [--format text|json] [--socket path]
Requires Voly.app with write access and Simulator controls. Changes persist.
  appearance --params '{"value":"dark"}'       light, dark
  size --params '{"value":"xxxl"}'             xs through accessibility-xxxl
  location --params '{"latitude":41,"longitude":29}'
  route --gpx trip.gpx --params '{"speed":12}' speed in m/s, or supply points as [[lat,lon],...]
  permission --params '{"service":"location","value":"grant"}'
  launch --params '{"arguments":["-Feature","YES"]}'  Android uses ["Feature=true"]
  record --params '{"seconds":10}'             full unmasked display under Movies/Voly
iOS only:
  contrast --params '{"value":"high"}'         normal, high
  status_bar --params '{"value":"clean"}'      clean, clear
  push --params '{"payload":{"aps":{"alert":"Hello"}}}'
  clear_location
"""

private struct LabCLI {
    let options: [String: String]
    let format: String

    init(_ args: [String], matrix: Bool) throws {
        let common = ["--app", "--format", "--socket"]
        let allowed = matrix ? common + ["--languages", "--appearances", "--sizes", "--contrast", "--additional-apps", "--config"]
                             : common + ["--params", "--gpx"]
        let flags = matrix ? ["--rtl", "--report-only", "--fail-on-skipped"] : []
        var values: [String: String] = [:]
        var iterator = args.makeIterator()
        while let key = iterator.next() {
            guard values[key] == nil else { throw Failure("Duplicate option \(key).") }
            if flags.contains(key) { values[key] = "true"; continue }
            guard allowed.contains(key), let value = iterator.next(), !value.hasPrefix("--"), !value.isEmpty else {
                throw Failure("Invalid option \(key).\n" + (matrix ? matrixUsage : deviceUsage))
            }
            values[key] = value
        }
        options = values
        format = values["--format"] ?? "text"
        guard format == "text" || format == "json" || (matrix && format == "junit") else {
            throw Failure("Unsupported format \(format).")
        }
    }

    func call(_ tool: String, _ arguments: [String: JSONValue]) throws -> JSONValue {
        var fields = arguments
        if let app = options["--app"] { fields["app"] = .string(app) }
        let request: JSONValue = [
            "jsonrpc":"2.0", "id":1, "method":"tools/call",
            "params":["name":.string(tool), "arguments":.object(fields)]
        ]
        let socket = options["--socket"] ?? MCPEndpoint.socketPath
        let reply = try JSONValue.parse(MCPSocketClient.roundTrip(request.encoded(), path: socket))
        if let message = reply["error"]?["message"]?.stringValue { throw Failure(message) }
        let result = reply["result"].flatMap(MCPToolResult.init(json:))
        guard let result, !result.isError, let data = result.structuredContent else {
            throw Failure(result?.text ?? "Open a version of Voly that supports \(tool).")
        }
        switch format {
        case "json": print(String(decoding: data.encoded(), as: UTF8.self))
        case "junit": print(try junit(data))
        default: print(result.text)
        }
        return data
    }

    private func junit(_ data: JSONValue) throws -> String {
        guard let rows = data["results"]?.arrayValue, !rows.isEmpty else { throw Failure("Missing matrix results.") }
        var lines = ["<?xml version=\"1.0\" encoding=\"UTF-8\"?>", "<testsuites>"]
        for (index, row) in rows.enumerated() {
            guard let report = row["audit"] else { throw Failure("Missing audit report.") }
            let audit = try JSONDecoder().decode(AuditReport.self, from: report.encoded())
            let label = "\(index + 1). " + (row["label"]?.stringValue ?? "Voly")
            let printable = label.unicodeScalars.filter { $0.value >= 32 && $0.value != 0xfffe && $0.value != 0xffff }
            let safe = String(printable).replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
            let body = audit.junit.split(separator: "\n").dropFirst().joined(separator: "\n")
                .replacingOccurrences(of: "<testcase classname=\"", with: "<testcase classname=\"\(safe) · ")
                .replacingOccurrences(of: "<testsuite name=\"Voly\"", with: "<testsuite name=\"\(safe)\"")
            lines.append(body)
        }
        lines.append("</testsuites>")
        return lines.joined(separator: "\n")
    }
}

func runMatrix(_ arguments: [String]) async throws {
    if arguments.contains("--help") || arguments.contains("-h") { print(matrixUsage); return }
    let cli = try LabCLI(arguments, matrix: true)
    var fields: [String: JSONValue] = [:]
    for name in ["languages", "appearances", "sizes", "contrast", "additional-apps"] {
        guard let value = cli.options["--" + name] else { continue }
        let parts = value.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard !parts.contains("") else { throw Failure("Empty value in --\(name).") }
        fields[name.replacingOccurrences(of: "-", with: "_")] = .array(parts.map(JSONValue.string))
    }
    if cli.options["--rtl"] != nil { fields["rtl"] = true }
    if let path = cli.options["--config"] {
        let config = try AuditConfig.read(Data(contentsOf: URL(fileURLWithPath: path)))
        fields["config"] = try .parse(config.jsonData())
    }
    let report = try cli.call("run_ui_matrix", fields)
    if cli.options["--report-only"] == nil {
        if (report["violations"]?.intValue ?? 0) > 0 { exit(2) }
        if report["partial"]?.boolValue == true && cli.options["--fail-on-skipped"] != nil { exit(3) }
    }
}

func runDevice(_ arguments: [String]) async throws {
    if arguments.contains("--help") || arguments.contains("-h") { print(deviceUsage); return }
    guard let action = arguments.first, !action.hasPrefix("-") else { throw Failure(deviceUsage) }
    let cli = try LabCLI(Array(arguments.dropFirst()), matrix: false)
    let raw = try JSONValue.parse(Data((cli.options["--params"] ?? "{}").utf8))
    guard var fields = raw.objectValue, fields["app"] == nil, fields["action"] == nil else {
        throw Failure("--params must be a JSON object without app or action.")
    }
    if let path = cli.options["--gpx"] {
        guard action == "route", fields["points"] == nil, fields["gpx"] == nil else {
            throw Failure("Use --gpx only with route, instead of inline coordinates.")
        }
        fields["points"] = try DeviceRoute.waypoints(gpx: Data(contentsOf: URL(fileURLWithPath: path)))
    }
    fields["action"] = .string(action)
    _ = try cli.call("device_control", fields)
}
#endif

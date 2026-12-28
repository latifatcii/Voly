import XCTest
import VolyModels
import VolyProtocol
@testable import VolyHost

/// The pinned calls finished before an unrelated burst filled the summary ring.
private actor ArchiveInspector: MCPInspecting {
    enum Mode { case retained, legacy, expired, revoked, cleared }

    let access = MCPAccess.readOnly
    let allowsNetworkRead = true
    var allowsNetworkDetails = true
    let app = MCPApp(id: "peer", name: "Archive", bundleIdentifier: "local.example.Archive", pid: 1,
                     simulatorUDID: "88888888-1111-2222-3333-444444444444",
                     simulatorName: "Archive Fixture", isShownInVoly: true)
    let mode: Mode
    private(set) var cursors: [Int64] = []
    private(set) var requested: [Int64] = []

    init(_ mode: Mode = .retained) { self.mode = mode }

    func apps() async -> [MCPApp] { [app] }
    func overview() async -> MCPOverview { .init(simulators: [], apps: [app]) }
    func selection() async -> (appID: String, viewID: ObjectID)? { nil }
    func select(view: ObjectID, in appID: String) async throws {}
    func appDidChange(_ appID: String) async {}
    func relaunch(bundleIdentifier: String, simulatorUDID: String) async throws {}
    func noteToolCall(_ name: String) async {}

    private func row(_ id: Int64) -> JSONValue {
        ["id": .int(id), "method": "POST", "scheme": "https", "host": "archive.test", "path": "/local",
         "status": 200, "duration_ms": 17, "request_bytes": 9068, "bytes": 40]
    }

    func send(_ command: Command, to appID: String) async throws -> Response {
        guard case .debugAction(let action) = command else { throw ToolError("Unexpected command.") }
        let args = try JSONValue.parse(Data(action.payload.utf8))
        var result: JSONValue
        switch action.name {
        case "trace_read":
            let cursor = args["after"]?.intValue
            let limit = Int(args["limit"]?.intValue ?? 0)
            if let cursor { cursors.append(cursor) }
            let batch = (100...611).filter { $0 > (cursor ?? 0) }.prefix(limit).map(row)
            let finalRead = !requested.isEmpty
            if mode == .revoked, finalRead { allowsNetworkDetails = false }
            var response: [String: JSONValue] = [
                "cleared_through": 3, "events": .array(batch),
                "details_enabled": true, "details_ids": mode == .expired && finalRead ? [] : [2, 5, 7, 100]
            ]
            if mode == .cleared, finalRead { response["cleared_through"] = 100 }
            if mode != .legacy {
                // Cleared, no longer retained, repeated and overlapping events must not leak in.
                response["retained_events"] = .array([2, 4, 5, 5, 7, 100].map(row))
            }
            result = .object(response)
        case "network_details":
            guard let id = args["id"]?.intValue else { throw ToolError("Missing source.") }
            requested.append(id)
            result = ["id": .int(id),
                      "request": ["method": "POST", "url": "https://archive.test/local", "body": "filtered"],
                      "response": ["status": 200, "body": .string("{\"order\":\(id)}")]]
        default: throw ToolError("Unexpected diagnostics operation.")
        }
        return .debugResult(.init(name: action.name, payload: String(decoding: result.encoded(), as: UTF8.self)))
    }
}

final class RetainedArchiveTests: XCTestCase {
    func testDetailedArchiveIncludesOnlyLiveRetainedRowsOnceInOrder() async throws {
        let inspector = ArchiveInspector()
        let result = await MCPToolbox(inspector: inspector).call("trace_export", arguments: ["include_details": true])
        let rows = try XCTUnwrap(result?.structuredContent?["log"]?["entries"]?.arrayValue, result?.text ?? "")
        XCTAssertEqual(rows.compactMap { $0["_volyId"]?.intValue }, [5, 7] + Array(100...611))
        XCTAssertEqual(rows.first?["request"]?["bodySize"], 9068)
        XCTAssertEqual(rows.first?["response"]?["content"]?["text"], "{\"order\":5}")
        let reads = await inspector.requested
        XCTAssertEqual(reads, [5, 7, 100])
    }

    func testPinnedRecordsAreFilterableAndComparableAfterSummaryEviction() async throws {
        let inspector = ArchiveInspector()
        let toolbox = MCPToolbox(inspector: inspector)
        let export = await toolbox.call("trace_export", arguments: ["include_details": true, "query": "id:5"])
        let rows = try XCTUnwrap(export?.structuredContent?["log"]?["entries"]?.arrayValue, export?.text ?? "")
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?["_volyId"], 5)
        for other: JSONValue in [7, 100] {
            let result = await toolbox.call("network_compare", arguments: ["include_details": true, "id": 5, "other_id": other])
            let diff = try XCTUnwrap(result?.structuredContent?["differences"]?.arrayValue, result?.text ?? "")
            XCTAssertTrue(diff.contains { $0["path"] == "$.response.body.order" && $0["after"] == other })
        }
    }

    func testSummaryAndLegacyPaginationAreUnchanged() async throws {
        for mode in [ArchiveInspector.Mode.retained, .legacy] {
            let inspector = ArchiveInspector(mode)
            let result = await MCPToolbox(inspector: inspector).call("trace_export", arguments: [:])
            let rows = try XCTUnwrap(result?.structuredContent?["log"]?["entries"]?.arrayValue)
            XCTAssertEqual(rows.compactMap { $0["_volyId"]?.intValue }, Array(100...611))
            let cursors = await inspector.cursors, reads = await inspector.requested
            XCTAssertEqual(cursors, [0, 299, 499])
            XCTAssertEqual(reads, [])
            XCTAssertNil(rows.first?["request"]?["postData"])
        }
        let legacy = ArchiveInspector(.legacy)
        let report = await MCPToolbox(inspector: legacy).call("trace_export", arguments: ["include_details": true])
        XCTAssertEqual(report?.structuredContent?["log"]?["entries"]?.arrayValue?.count, 512)
        let ids = await legacy.requested
        XCTAssertEqual(ids, [100])
    }

    func testStoppedCaptureOrRevokedPermissionDiscardsCompletedOutput() async throws {
        for mode in [ArchiveInspector.Mode.expired, .revoked, .cleared] {
            for name in ["trace_export", "network_compare"] {
                let inspector = ArchiveInspector(mode)
                let result = await MCPToolbox(inspector: inspector).call(name, arguments: [
                    "id": 5, "other_id": 100, "include_details": true
                ])
                XCTAssertEqual(result?.isError, true)
                XCTAssertNil(result?.structuredContent?["log"])
                XCTAssertNil(result?.structuredContent?["differences"])
                let ids = await inspector.requested
                XCTAssertFalse(ids.isEmpty, "Must exercise the post-read recheck.")
            }
        }
    }
}

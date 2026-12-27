import Foundation
import VolyHost
import VolyProtocol
import XCTest

private struct Event: Decodable {
    let id: Int
    let path: String
    let status: Int
    let duration_ms: Double
    let mocked: Bool
    let rule_id: String?
    let error: String?
    let shape: String?
}

private struct ResultState: Decodable {
    let error: String?
    let events: [Event]?
    let dropped: Int?
    let memory_mb: Double?
    let fps: Double?
    let warming_up: Bool?
}

private enum TestError: Error {
    case unavailable(String)
    case handshake
    case malformedReply
    case timedOut(String)
}

/// Use the public protocol over the real forwarded socket, including authentication.
private struct Session {
    let endpoint: AndroidAgentEndpoint

    @discardableResult
    func action(_ name: String, _ input: String = "{}") async throws -> ResultState {
        var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(endpoint.port)/")!)
        request.timeoutInterval = 8
        let socket = URLSession.shared.webSocketTask(with: request)
        socket.resume()
        defer { socket.cancel(with: .normalClosure, reason: nil) }

        func send(_ command: Command, id: UInt64) async throws -> Response {
            let wire = try Framing.encodeEnvelope(Framing.encodeCommand(command, id: id))
            try await socket.send(.string(String(decoding: wire, as: UTF8.self)))
            while true {
                let data: Data
                switch try await socket.receive() {
                case .string(let text): data = Data(text.utf8)
                case .data(let bytes): data = bytes
                @unknown default: throw TestError.malformedReply
                }
                let reply = try Framing.decodeEnvelope(data)
                if reply.id == id && reply.kind != .event { return try Framing.decodeResponse(reply) }
            }
        }

        let hello = HandshakeRequest(clientName: "VolyNetTest", clientVersion: "1", authToken: endpoint.token)
        guard case .handshakeAccepted(let ack) = try await send(.handshake(hello), id: 1),
              ack.isAndroid, ack.pid == endpoint.pid else { throw TestError.handshake }
        let command = DebugAction(name: name, payload: input)
        guard case .debugResult(let reply) = try await send(.debugAction(command), id: 2),
              reply.name == name else { throw TestError.malformedReply }
        for marker in ["fixture-query", "fixture-header", "fixture-value", "fixture-mock"] {
            XCTAssertFalse(reply.payload.contains(marker), "A private fixture value appeared in the trace.")
        }
        let state = try JSONDecoder().decode(ResultState.self, from: Data(reply.payload.utf8))
        if let message = state.error { throw TestError.unavailable(message) }
        return state
    }

    func waitFor(_ condition: String, matching predicate: ([Event]) -> Bool) async throws -> [Event] {
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        while ContinuousClock.now < deadline {
            let state = try await action("trace_read")
            XCTAssertEqual(state.dropped, 0)
            let events = try XCTUnwrap(state.events)
            if predicate(events) { return events }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw TestError.timedOut(condition)
    }
}

final class CaptureTests: XCTestCase {
    func testLaunchAndReconnect() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["VOLY_ANDROID_NETWORK_TEST"] == "1",
              let serial = env["VOLY_NETWORK_SERIAL"], AndroidDevicePolicy.isEmulator(serial),
              let adb = env["VOLY_NETWORK_ADB"], let directory = env["VOLY_NETWORK_AGENT"] else {
            throw XCTSkip("Run scripts/android-network-test.sh with an explicit emulator serial.")
        }
        let package = "dev.voly.netfixture"
        let payload = try AndroidAgentPayload.load(from: [URL(fileURLWithPath: directory)])
        let integration = AndroidIntegration(adb: AdbClient(executable: URL(fileURLWithPath: adb)), payload: payload)

        func connect() async throws -> Session {
            let snapshot = await integration.refresh(
                wantsDevice: { $0 == serial }, allowsApp: { $0 == package }, only: [serial]
            )
            guard let agent = snapshot.agents.first(where: { $0.package == package && $0.serial == serial }) else {
                let status = snapshot.devices.first?.apps.first(where: { $0.package == package })?.state
                throw TestError.unavailable(snapshot.error ?? String(describing: status))
            }
            return Session(endpoint: agent)
        }

        do {
            let running = try await connect()
            _ = try await running.waitFor("requests after late attach") { $0.contains { $0.path == "/orders" } }
            try await integration.captureLaunch(serial: serial, package: package, pid: running.endpoint.pid)
            let launched = try await connect()
            XCTAssertNotEqual(launched.endpoint.pid, running.endpoint.pid)
            let early = try await launched.waitFor("startup and 16 concurrent request pairs") { events in
                events.contains { $0.path == "/orders" }
            }
            let initial = early.filter { !$0.path.hasSuffix("/orders") }
            XCTAssertEqual(initial.prefix(2).map(\.path), ["/startup", "/platform/startup"])
            XCTAssertEqual(initial.filter { $0.path == "/burst" }.count, 16)
            XCTAssertEqual(initial.filter { $0.path == "/platform/burst" }.count, 16)
            XCTAssertEqual(initial.count, 34)
            XCTAssertEqual(initial.map(\.id), Array(1...34))
            XCTAssertTrue(initial.allSatisfy { $0.status == 200 && !$0.mocked })

            // Reattach through the normal app namespace. A second launch-time
            // observer would lose the first agent's history at this point.
            await integration.releaseAll()
            let session = try await connect()
            let history = try await session.action("trace_read")
            XCTAssertEqual(history.events?.prefix(34).map(\.id), initial.map(\.id))
            try await session.action("trace_clear")
            try await session.action("trace_pause", #"{"paused":false,"inspect_json":true}"#)
            try await session.action("mock_set", #"""
                {"method":"GET","host":"127.0.0.1","path":"/orders","status":429,
                 "rule_id":"test1","body":"{\"x\":\"fixture-mock\"}","delay_ms":75,"once":true}
                """#)
            try await session.action("telemetry")
            let mocked = try await session.waitFor("one-shot mock") { $0.contains(where: \.mocked) }
            let intercepted = try XCTUnwrap(mocked.first(where: \.mocked))
            XCTAssertEqual(intercepted.rule_id, "test1")
            XCTAssertEqual(intercepted.status, 429)
            XCTAssertGreaterThanOrEqual(intercepted.duration_ms, 75)
            XCTAssertTrue(intercepted.shape?.contains("string") == true)
            let resumed = try await session.waitFor("next real request") {
                $0.contains { $0.id > intercepted.id && $0.path == "/orders" && $0.status == 200 }
            }
            XCTAssertEqual(resumed.filter(\.mocked).count, 1)
            let vitals = try await session.action("telemetry")
            XCTAssertEqual(vitals.warming_up, false)
            XCTAssertGreaterThan(try XCTUnwrap(vitals.memory_mb), 0)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(vitals.fps), 0)
            try await session.action("mock_clear", #"{"rule_id":"test1"}"#)
            try await session.action("throttle", #"{"delay_ms":0,"offline":true,"ttl_seconds":10}"#)
            _ = try await session.waitFor("offline") { $0.contains { $0.error == "offline or unknown host" } }
            try await session.action("throttle", #"{"delay_ms":0,"offline":false}"#)
            try await session.action("trace_pause", #"{"paused":false,"inspect_json":false}"#)
        } catch {
            await integration.releaseAll()
            throw error
        }
        await integration.releaseAll()
    }
}

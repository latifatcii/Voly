#if canImport(Network)
import Foundation
import XCTest
#if !VOLY_UNIFIED_BUILD
import VolyProtocol
@testable import VolyAgent
#endif

/// Exercise the actual WebSocket callbacks and their ordering over loopback.
final class WebSocketServerTests: XCTestCase {
    private enum Failure: Error { case listenerNotReady, timeout }

    private func listeningServer() async throws -> (WebSocketServer, URL) {
        let server = WebSocketServer(serviceName: "Voly lifecycle test")
        try await server.start(advertise: false, loopbackOnly: true)
        for _ in 0..<100 {
            if let port = await server.boundPort {
                return (server, URL(string: "ws://127.0.0.1:\(port)")!)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        await server.stop()
        throw Failure.listenerNotReady
    }

    private func send(_ command: Command, id: UInt64, on socket: URLSessionWebSocketTask) async throws {
        let data = try Framing.encodeEnvelope(Framing.encodeCommand(command, id: id))
        try await socket.send(.string(String(decoding: data, as: UTF8.self)))
    }

    private func read<Element: Sendable>(_ count: Int, from stream: AsyncStream<Element>) async throws -> [Element] {
        try await withThrowingTaskGroup(of: [Element].self) { group in
            defer { group.cancelAll() }
            group.addTask {
                var received: [Element] = []
                for await event in stream {
                    received.append(event)
                    if received.count == count { break }
                }
                return received
            }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                throw Failure.timeout
            }
            return try await group.next() ?? []
        }
    }

    func testRapidPickCommandsRemainOrderedAndRemoteCloseIsReported() async throws {
        let (server, url) = try await listeningServer()
        let client = URLSession.shared.webSocketTask(with: url)
        client.resume()
        defer { client.cancel(); Task { await server.stop() } }
        let ids = Array(UInt64(1)...64)
        for id in ids {
            try await send(id.isMultiple(of: 2) ? .exitPickMode : .enterPickMode, id: id, on: client)
        }
        let messages = try await read(ids.count, from: server.events)
        let commands = messages.compactMap { event -> WebSocketServer.Incoming? in
            guard case .message(let message) = event else { return nil }
            return message
        }
        XCTAssertEqual(commands.map(\.envelope.id), ids)
        let id = try XCTUnwrap(commands.first?.connectionID)
        XCTAssertTrue(commands.allSatisfy { $0.connectionID == id })
        client.cancel(with: .normalClosure, reason: nil)
        let end = try await read(1, from: server.events)
        guard case .disconnected(let closed) = end.first else { return XCTFail("Missing disconnect") }
        XCTAssertEqual(closed, id)
        let connected = await server.isConnected(id)
        XCTAssertFalse(connected)
    }

    func testReplacementDisconnectsExactlyOnceBeforeNewClientAndIgnoresStaleDrop() async throws {
        let (server, url) = try await listeningServer()
        let first = URLSession.shared.webSocketTask(with: url)
        let second = URLSession.shared.webSocketTask(with: url)
        defer { first.cancel(); second.cancel(); Task { await server.stop() } }
        first.resume()
        try await send(.enterPickMode, id: 1, on: first)
        let start = try await read(1, from: server.events)
        guard case .message(let old) = start.first else { return XCTFail("Missing first client") }
        second.resume()
        try await send(.enterPickMode, id: 2, on: second)
        let replacement = try await read(2, from: server.events)
        guard replacement.count == 2, case .disconnected(let closed) = replacement.first,
              case .message(let new) = replacement.last else { return XCTFail("Unordered replacement") }
        XCTAssertEqual(old.connectionID, closed)
        XCTAssertNotEqual(closed, new.connectionID)
        await server.dropConnection(closed)
        let connected = await server.isConnected(new.connectionID)
        XCTAssertTrue(connected)
        do {
            try await server.send(old.envelope, to: closed)
            XCTFail("Old event forwarded to the new connection")
        } catch WebSocketServer.ServerError.closed { }
        try await send(.exitPickMode, id: 3, on: second)
        let next = try await read(1, from: server.events)
        guard case .message(let exit) = next.first else { return XCTFail("Disconnected successor") }
        XCTAssertEqual(exit.connectionID, new.connectionID)
        await server.dropConnection(new.connectionID)
        await server.dropConnection(new.connectionID)
        await server.stop()
        let tail = try await read(2, from: server.events)
        XCTAssertEqual(tail.count, 1)
        guard case .disconnected(let end) = tail.first else { return XCTFail("Missing final disconnect") }
        XCTAssertEqual(end, new.connectionID)
    }

    func testSDKMessageOnlyStreamEndsOnStop() async throws {
        let (server, url) = try await listeningServer()
        let stream = server.incoming
        let client = URLSession.shared.webSocketTask(with: url)
        defer { client.cancel(); Task { await server.stop() } }
        client.resume()
        try await send(.ping, id: 47, on: client)
        let messages = try await read(1, from: stream)
        XCTAssertEqual(messages.first?.envelope.id, 47)
        await server.stop()
        let tail = try await read(1, from: stream)
        XCTAssertTrue(tail.isEmpty)
    }
}
#endif

#if os(macOS) || targetEnvironment(simulator)
import Foundation
import Network
import XCTest
@testable import VolyAgent

final class NetworkTimingTests: XCTestCase, @unchecked Sendable {
    private typealias Row = [String: Any]

    override func setUp() {
        super.setUp()
        NetworkTransport.install()
        reset()
    }

    override func tearDown() {
        reset()
        super.tearDown()
    }

    private func reset() {
        for command in ["throttle", "mock_clear", "trace_clear"] {
            _ = NetworkInspector.shared.handle(command, "{}")
        }
    }

    @discardableResult private func action(_ name: String, _ arguments: Row = [:]) throws -> Row {
        let payload = String(decoding: try JSONSerialization.data(withJSONObject: arguments), as: UTF8.self)
        let reply = NetworkInspector.shared.handle(name, payload)
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(reply.utf8)) as? Row)
        XCTAssertNil(result["error"], "\(name) failed")
        return result
    }

    private func recorded(_ count: Int = 1) async throws -> [Row] {
        // The async/await adapter can finish just before the task KVO callback.
        for _ in 0..<100 {
            let rows = try XCTUnwrap(action("trace_read")["events"] as? [Row])
            if rows.count >= count {
                XCTAssertEqual(rows.count, count)
                return rows
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Did not receive expected trace records")
        throw URLError(.timedOut)
    }

    private func origin(bodies: [String:String] = [:]) async throws -> TimingOrigin {
        let server = try TimingOrigin(bodies: bodies)
        let ready = expectation(description: "Loopback listener ready")
        server.listener.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
        }
        server.listener.start(queue: server.queue)
        await fulfillment(of: [ready], timeout: 3)
        return server
    }

    private func session(forward: Bool) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        if forward { configuration.protocolClasses = [TimingForwarder.self] }
        return URLSession(configuration: configuration)
    }

    private func milliseconds(_ elapsed: Duration) -> Double {
        let parts = elapsed.components
        return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
    }

    func testRealForwardedThrottleIncludesTimeBeforeForwarding() async throws {
        let server = try await origin()
        let session = session(forward: true)
        defer { session.invalidateAndCancel(); server.listener.cancel() }
        let url = try server.url("widgets")
        for delay in [0, 300, 1500, 3000] {
            try action("trace_clear")
            try action("throttle", ["delay_ms": delay])
            let start = ContinuousClock.now
            let (_, response) = try await session.data(from: url)
            let observed = milliseconds(start.duration(to: .now))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let rows = try await recorded()
            XCTAssertGreaterThanOrEqual(observed, Double(delay + 300) - 10)
            try verify("forwarded-\(delay)", rows[0], app: observed, global: delay)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(rows[0]["remaining_ms"] as? Double), 295)
        }
        XCTAssertEqual(server.hits, 4)
    }

    /// The independent interval is measured around URLSession, not around
    /// retrieving the trace. Only the local origin and our two timers wait.
    private func verify(_ label: String, _ row: Row, app: Double, global: Int = 0, mock: Int = 0,
                        file: StaticString = #filePath, line: UInt = #line) throws {
        let total = try XCTUnwrap(row["duration_ms"] as? Double)
        let throttle = try XCTUnwrap(row["throttle_ms"] as? Double)
        let delay = try XCTUnwrap(row["mock_delay_ms"] as? Double)
        let other = try XCTUnwrap(row["remaining_ms"] as? Double)
        print("TIMING \(label) app=\(app) total=\(total) throttle=\(throttle) mock=\(delay) other=\(other)")
        XCTAssertEqual(total, app, accuracy: 150, file: file, line: line)
        XCTAssertEqual(total, throttle + delay + other, accuracy: 0.001, file: file, line: line)
        XCTAssertGreaterThanOrEqual(other, 0, file: file, line: line)
        if global == 0 { XCTAssertEqual(throttle, 0, file: file, line: line) }
        else { XCTAssertGreaterThanOrEqual(throttle, Double(global - 5), file: file, line: line) }
        if mock == 0 { XCTAssertEqual(delay, 0, file: file, line: line) }
        else { XCTAssertGreaterThanOrEqual(delay, Double(mock - 5), file: file, line: line) }
    }

    private func mock(delay: Int, timeout: Bool = false) throws {
        try action("mock_set", ["method":"GET", "host":"127.0.0.1", "path":"/mock",
                                "status": 429, "delay_ms": delay, "timeout": timeout])
    }

    func testMockDelayCombinesWithThrottleWithoutAnUpstreamRequest() async throws {
        let server = try await origin()
        let session = session(forward: false)
        defer { session.invalidateAndCancel(); server.listener.cancel() }
        let url = try server.url("mock")
        for global in [0, 300] {
            try action("trace_clear")
            try action("throttle", ["delay_ms": global])
            try mock(delay: 380)
            let start = ContinuousClock.now
            let (_, response) = try await session.data(from: url)
            let app = milliseconds(start.duration(to: .now))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 429)
            let rows = try await recorded()
            try verify("stub-\(global)", rows[0], app: app, global: global, mock: 380)
            XCTAssertEqual(rows[0]["mocked"] as? Bool, true)
        }
        XCTAssertEqual(server.hits, 0)
    }

    func testOfflineAndTimeoutMeasureOnlyTheInjectedWaits() async throws {
        let server = try await origin()
        let session = session(forward: false)
        defer { session.invalidateAndCancel(); server.listener.cancel() }
        let url = try server.url("mock")
        for offline in [false, true] {
            reset()
            try action("throttle", ["delay_ms": 120, "offline": offline])
            if !offline { try mock(delay: 70, timeout: true) }
            let start = ContinuousClock.now
            do { _ = try await session.data(from: url); XCTFail("Unexpected real response") }
            catch { XCTAssertEqual((error as? URLError)?.code, offline ? .notConnectedToInternet : .timedOut) }
            let app = milliseconds(start.duration(to: .now))
            let rows = try await recorded()
            try verify(offline ? "offline" : "timeout", rows[0], app: app, global: 120, mock: offline ? 0 : 70)
            XCTAssertEqual(rows[0]["mocked"] as? Bool, !offline)
            XCTAssertNotNil(rows[0]["error"])
        }
        XCTAssertEqual(server.hits, 0)
    }

    func testCancellationChargesOnlyElapsedPartOfEachWait() async throws {
        let server = try await origin()
        let session = session(forward: false)
        defer { session.invalidateAndCancel(); server.listener.cancel() }
        let url = try server.url("mock")
        for global in [true, false] {
            reset()
            if global { try action("throttle", ["delay_ms": 1500]) }
            else { try mock(delay: 1500) }
            let done = expectation(description: "Cancellation returns immediately")
            let task = session.dataTask(with: url) { _, _, error in
                XCTAssertEqual((error as? URLError)?.code, .cancelled)
                done.fulfill()
            }
            let start = ContinuousClock.now
            task.resume()
            try await Task.sleep(for: .milliseconds(100))
            task.cancel()
            await fulfillment(of: [done], timeout: 1)
            let app = milliseconds(start.duration(to: .now))
            let rows = try await recorded()
            try verify(global ? "cancel-global" : "cancel-mock", rows[0], app: app,
                       global: global ? 10 : 0, mock: global ? 0 : 10)
            XCTAssertLessThan(app, 1200)
            XCTAssertEqual(rows[0]["mocked"] as? Bool, false)
            XCTAssertNotNil(rows[0]["error"])
            if !global {
                let rule = try XCTUnwrap(action("trace_read")["mock"] as? Row)
                XCTAssertEqual(rule["hits"] as? Int, 0)
            }
        }
        XCTAssertEqual(server.hits, 0)
    }

    func testRedirectKeepsOneElapsedTimelineForBothHTTPLegs() async throws {
        let server = try await origin()
        let session = session(forward: false)
        defer { session.invalidateAndCancel(); server.listener.cancel() }
        try action("throttle", ["delay_ms": 300])
        let start = ContinuousClock.now
        let (_, response) = try await session.data(from: server.url("redirect"))
        let app = milliseconds(start.duration(to: .now))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(response.url?.path, "/after")
        let rows = try await recorded()
        try verify("redirect", rows[0], app: app, global: 300)
        XCTAssertEqual(rows[0]["path"] as? String, "/redirect")
        XCTAssertEqual(server.hits, 2)
    }

    func testMiddlewareRetryDoesNotCountParentWaitTwice() async throws {
        let server = try await origin()
        let session = session(forward: true)
        defer { session.invalidateAndCancel(); server.listener.cancel() }
        try action("throttle", ["delay_ms": 300])
        let start = ContinuousClock.now
        let (_, response) = try await session.data(from: server.url("retry"))
        let app = milliseconds(start.duration(to: .now))
        let rows = try await recorded(2)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(rows.compactMap { $0["status"] as? Int }, [503, 200])
        let first = try XCTUnwrap(rows[0]["duration_ms"] as? Double)
        let second = try XCTUnwrap(rows[1]["duration_ms"] as? Double)
        XCTAssertEqual(app, first + second, accuracy: 150)
        print("TIMING retry app=\(app) first=\(first) second=\(second)")
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(rows[0]["throttle_ms"] as? Double), 295)
        XCTAssertEqual(rows[1]["throttle_ms"] as? Double, 0)
        XCTAssertEqual(server.hits, 2)
    }

    func testForwardingTransfersOriginalCaptureTicketWithoutEvictingAnotherCall() async throws {
        let server = try await origin()
        let session = session(forward: true)
        defer { session.invalidateAndCancel(); server.listener.cancel() }
        try action("curl_capture", ["enabled": true, "host":"127.0.0.1", "include_response":true, "capacity":2])
        for path in ["first", "second"] { _ = try await session.data(from: server.url(path)) }
        let rows = try await recorded(2)
        let state = try action("trace_read")
        XCTAssertEqual(state["details_ids"] as? [Int], rows.compactMap { $0["id"] as? Int })
        XCTAssertEqual(state["evicted_ids"] as? [Int], [])
        XCTAssertEqual(state["capture_rejected"] as? Int, 0)
        XCTAssertEqual(server.hits, 2)
    }

    func testForwardingDoesNotResurrectARequestAfterCaptureRestarts() async throws {
        let server = try await origin()
        let session = session(forward: true)
        defer { session.invalidateAndCancel(); server.listener.cancel() }
        let settings: Row = ["enabled":true, "host":"127.0.0.1", "include_response":true]
        try action("curl_capture", settings)
        try action("throttle", ["delay_ms": 300])
        let done = expectation(description: "Request completes after capture was replaced")
        let task = session.dataTask(with: try server.url("first")) { _, response, _ in
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            done.fulfill()
        }
        task.resume()
        try action("curl_capture", ["enabled":false])
        try action("curl_capture", settings)
        await fulfillment(of: [done], timeout: 3)
        _ = try await recorded()
        XCTAssertEqual(try action("trace_read")["details_ids"] as? [Int], [])
        XCTAssertEqual(server.hits, 1)
    }

    func testLargeLoopbackResponsesCanBeEditedMockedDisabledAndRestored() async throws {
        let paths = ["/search/filters":246212, "/search/widgets":300270]
        let prefix = #"{"data":""#
        let suffix = #"","tail":"İzmir"}"#
        let bodies = paths.mapValues { size in
            prefix + String(repeating: "a", count: size - prefix.utf8.count - suffix.utf8.count) + suffix
        }
        let server = try await origin(bodies: bodies)
        let session = session(forward: true)
        defer { session.invalidateAndCancel(); server.listener.cancel() }
        for (path, size) in paths {
            let url = try server.url(String(path.dropFirst()))
            try action("trace_clear")
            try action("curl_capture", ["enabled":true, "host":"127.0.0.1", "include_response":true])
            let (original, _) = try await session.data(from: url)
            XCTAssertEqual(original.count, size)
            let rows = try await recorded()
            let event = try XCTUnwrap(rows.first?["id"] as? Int)
            let details = try action("network_details", ["id":event])
            let raw = try XCTUnwrap((details["response"] as? Row)?["body"] as? String)
            XCTAssertTrue(original == Data(raw.utf8))
            let edited = raw.replacingOccurrences(of: "İzmir", with: "Ankara")
            XCTAssertFalse(edited == raw)
            let rule = try action("mock_set", ["method":"GET", "path":path, "host":"127.0.0.1", "status":200,
                                               "body":edited, "once":false, "response_headers":["X-Test":"edited"]])
            let ruleID = try XCTUnwrap((rule["mock"] as? Row)?["rule_id"] as? String)
            for step in 0..<4 {
                if step == 1 || step == 2 { try action("mock_set", ["enabled":step == 2, "rule_id":ruleID]) }
                if step == 3 {
                    let summary = try XCTUnwrap(action("trace_read")["mock"] as? Row)
                    XCTAssertEqual(summary["hits"] as? Int, 2)
                    try action("mock_clear", ["rule_id":ruleID])
                }
                let (data, response) = try await session.data(from: url)
                let mocked = step.isMultiple(of: 2)
                _ = try await recorded(step + 2)
                XCTAssertTrue(data == (mocked ? Data(edited.utf8) : original))
                XCTAssertEqual((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Test"), mocked ? "edited" : nil)
            }
            let result = try await recorded(5)
            XCTAssertEqual(result.compactMap { $0["mocked"] as? Bool }, [false,true,false,true,false])
        }
        XCTAssertEqual(server.hits, 6)
    }

    func testMainQueueLargePostAndImmediateMockDoNotBlockDelivery() async throws {
        let size = 5 << 20
        let prefix = #"{"secret":"redactMe","padding":""#
        let suffix = #"","tail":"İzmir"}"#
        let json = prefix + String(repeating: "ğ", count: (size - prefix.utf8.count - suffix.utf8.count) / 2) + suffix
        let body = Data(json.utf8)
        let server = try await origin()
        let session = URLSession(configuration: .ephemeral, delegate: nil, delegateQueue: .main)
        defer { session.invalidateAndCancel(); server.listener.cancel() }
        try action("curl_capture", ["enabled":true, "host":"127.0.0.1", "include_response":true, "body_limit_kib":5120])
        try action("mock_set", ["host":"127.0.0.1", "method":"POST", "path":"/immediate", "status":200,
                                "body":json, "once":false])
        var request = URLRequest(url: try server.url("immediate"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField:"Content-Type")
        request.httpBody = body
        let done = expectation(description: "Main-queue completion")
        let task = session.dataTask(with: request) { bytes, response, error in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertNil(error)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertTrue(bytes == body)
            done.fulfill()
        }
        let start = ContinuousClock.now
        let resume = await MainActor.run {
            let mark = ContinuousClock.now
            task.resume()
            return self.milliseconds(mark.duration(to: .now))
        }
        await fulfillment(of: [done], timeout: 5)
        let delivery = milliseconds(start.duration(to: .now))
        let events = try await recorded()
        let id = try XCTUnwrap(events.first?["id"] as? Int)
        let elapsed = try XCTUnwrap(events.first?["duration_ms"] as? Double)
        XCTAssertEqual(events.first?["mocked"] as? Bool, true)
        XCTAssertEqual(server.hits, 0)
        var state = try action("trace_read")
        if (state["pending_ids"] as? [Int])?.contains(id) == true {
            XCTAssertEqual(state["details_ids"] as? [Int], [])
            XCTAssertEqual(state["curl_ids"] as? [Int], [])
            XCTAssertFalse(String(describing: state).contains("redactMe"))
        }
        for _ in 0..<250 where (state["details_ids"] as? [Int])?.contains(id) != true {
            try await Task.sleep(for: .milliseconds(20))
            state = try action("trace_read")
        }
        let ready = milliseconds(start.duration(to: .now))
        print("MAIN bytes=\(body.count) resume=\(resume) delivered=\(delivery) event=\(elapsed) ready=\(ready)")
        XCTAssertLessThan(resume, 120)
        XCTAssertLessThan(delivery - elapsed, 120)
        XCTAssertEqual(state["details_ids"] as? [Int], [id])
        XCTAssertEqual((state["mock"] as? Row)?["hits"] as? Int, 1)
        let metadata = try action("network_details", ["id":id, "metadata_only":true])
        for side in ["request", "response"] {
            let record = try XCTUnwrap(metadata[side] as? Row)
            XCTAssertEqual(record["redacted"] as? Bool, true)
            XCTAssertEqual(record["body_bytes"] as? Int, body.count)
            let page = try action("network_chunk", ["id":id, "side":side, "offset":body.count - 100])
            let encoded = try XCTUnwrap(page["chunk"] as? String)
            let tail = String(decoding: try XCTUnwrap(Data(base64Encoded: encoded)), as: UTF8.self)
            XCTAssertTrue(tail.contains("REDACTED") && tail.contains("İzmir"))
            XCTAssertFalse(tail.contains("redactMe"))
        }
    }

    func testConcurrentResumesAttachExactlyOneObserverAndWait() async throws {
        let server = try await origin()
        let session = session(forward: false)
        defer { session.invalidateAndCancel(); server.listener.cancel() }
        try action("throttle", ["delay_ms": 100])
        let done = expectation(description: "Repeated resumes complete once")
        let task = session.dataTask(with: try server.url("once")) { _, response, _ in
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            done.fulfill()
        }
        let start = ContinuousClock.now
        DispatchQueue.concurrentPerform(iterations: 16) { _ in task.resume() }
        await fulfillment(of: [done], timeout: 3)
        let app = milliseconds(start.duration(to: .now))
        let rows = try await recorded()
        try verify("repeat-resume", rows[0], app: app, global: 100)
        XCTAssertEqual(server.hits, 1)
    }

    func testConcurrentForwardedTasksHaveIndependentClocks() async throws {
        let server = try await origin()
        let session = session(forward: true)
        defer { session.invalidateAndCancel(); server.listener.cancel() }
        try action("throttle", ["delay_ms": 300])
        let count = 8
        var samples: [Int: Double] = [:]
        try await withThrowingTaskGroup(of: (Int, Double).self) { group in
            for _ in 1...count {
                group.addTask {
                    let url = try server.url("parallel")
                    let start = ContinuousClock.now
                    let (data, _) = try await session.data(from: url)
                    return (data.count, self.milliseconds(start.duration(to: .now)))
                }
            }
            for try await (bytes, sample) in group { samples[bytes] = sample }
        }
        let rows = try await recorded(count)
        XCTAssertEqual(server.hits, count)
        XCTAssertEqual(samples.count, count)
        for row in rows {
            let bytes = try XCTUnwrap(row["bytes"] as? Int)
            try verify("concurrent-\(bytes)", row, app: XCTUnwrap(samples[bytes]), global: 300)
        }
    }
}

private final class TimingForwarder: URLProtocol, @unchecked Sendable {
    private let child = URLSession(configuration: .ephemeral)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        forward(request)
    }

    private func forward(_ request: URLRequest) {
        child.dataTask(with: request) { [self] data, response, error in
            if request.url?.path == "/retry", (response as? HTTPURLResponse)?.statusCode == 503 {
                self.forward(request)
                return
            }
            if let response { client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
            if let data { client?.urlProtocol(self, didLoad: data) }
            if let error { client?.urlProtocol(self, didFailWithError: error) }
            else { client?.urlProtocolDidFinishLoading(self) }
        }.resume()
    }

    override func stopLoading() { child.invalidateAndCancel() }
}

/// A real local HTTP connection, independent of the observer and its timers.
private final class TimingOrigin: @unchecked Sendable {
    let listener: NWListener
    let queue = DispatchQueue(label: "VolyTests.networkTiming")
    private var requests = 0
    var hits: Int { queue.sync { requests } }

    func url(_ path: String) throws -> URL {
        let port = try XCTUnwrap(listener.port)
        return try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/\(path)"))
    }

    init(bodies: [String:String]) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
                guard let data, !data.isEmpty else { return connection.cancel() }
                self.requests += 1
                let path = String(decoding: data, as: UTF8.self).split(separator: " ").dropFirst().first
                let status: String
                if path == "/redirect" { status = "302 Found\r\nLocation: /after" }
                else if path == "/retry" && self.requests == 1 { status = "503 Unavailable" }
                else { status = "200 OK" }
                // Give parallel callers distinct lengths to correlate their independent timings.
                let custom = bodies[String(path ?? "")]
                let body = custom ?? String(repeating: "A", count: path == "/parallel" ? self.requests : 2)
                let mime = custom == nil ? "text/plain" : "application/json"
                let reply = "HTTP/1.1 \(status)\r\nContent-Length: \(body.utf8.count)\r\nContent-Type: \(mime)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n\(body)"
                self.queue.asyncAfter(deadline: .now() + .milliseconds(path == "/widgets" ? 300 : 50)) {
                    connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
                }
            }
        }
    }
}
#endif

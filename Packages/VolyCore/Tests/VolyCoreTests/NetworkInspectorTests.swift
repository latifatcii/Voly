#if os(macOS) || targetEnvironment(simulator)
import Foundation
import Network
import XCTest
@testable import VolyAgent

final class NetworkInspectorTests: XCTestCase, @unchecked Sendable {
    private typealias Object = [String: Any]
    private let inspector = NetworkInspector(capacity: 3)
    private let request = URLRequest(url: URL(string: "http://127.0.0.1:1/orders?debug=secret")!)
    private let rule = #"{"method":"GET","host":"127.0.0.1","path":"/orders","status":409,"body":"{\"busy\":true}","rule_id":"scenario"}"#

    @discardableResult
    private func action(_ name: String, _ args: String = "{}", on target: NetworkInspector? = nil) throws -> Object {
        let json = (target ?? inspector).handle(name, args)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? Object)
    }

    private func events(_ args: String = "{}", on target: NetworkInspector? = nil) throws -> [Object] {
        try XCTUnwrap(action("trace_read", args, on: target)["events"] as? [Object])
    }

    private func finish(_ start: NetworkInspector.Start) {
        inspector.finish(start, status: 200, bytes: 23, error: nil, shape: nil, ruleID: nil)
    }

    func testCaptureExcludesCredentialsQueryIDsAndJSONValues() throws {
        var req = URLRequest(url: URL(string: "https://user:pwd@api.example/v2/orders/123/aa%40bb/reset/private?email=hidden#extra")!)
        req.httpMethod = "POST"
        req.setValue("Bearer credential", forHTTPHeaderField: "Authorization")
        req.httpBody = Data("sensitive form".utf8)
        finish(try XCTUnwrap(inspector.begin(req)))
        let row = try XCTUnwrap(try events().first)
        XCTAssertEqual(row["method"] as? String, "POST")
        XCTAssertEqual(row["host"] as? String, "api.example")
        XCTAssertEqual(row["path"] as? String, "/v2/orders/:id/:id/:id/:id")
        XCTAssertEqual(NetworkInspector.route("/v1/users/alice"), "/v1/users/:id")
        let output = inspector.handle("trace_read", "{}")
        for value in ["user", "pwd", "email", "hidden", "extra", "Bearer", "sensitive form", "private", "aa%40bb"] {
            XCTAssertFalse(output.contains(value))
        }
        let json = Data(#"{"items":[{"name":"sample","ok":true,"quantity":72,"last":null}],"token":"secret","apiKey":"text","abc@123":{}}"#.utf8)
        XCTAssertEqual(NetworkInspector.shape(json, mime: "application/problem+json"),
                       #"{"items":[{"last":"null","name":"string","ok":"boolean","quantity":"number"}]}"#)
        XCTAssertNil(NetworkInspector.shape(json, mime: "text/plain"))
        XCTAssertNil(NetworkInspector.shape(Data(repeating: 32, count: 65537), mime: "application/json"))
        XCTAssertNil(NetworkInspector.shape(Data("malformed".utf8), mime: "application/json"))
        XCTAssertNil(inspector.begin(URLRequest(url: URL(fileURLWithPath: "/tmp/a"))))
    }

    func testPauseClearAndBoundedCursorPaging() throws {
        let inFlight = try XCTUnwrap(inspector.begin(request))
        try action("trace_pause", #"{"paused":true}"#)
        XCTAssertNil(inspector.begin(request))
        try action("trace_pause", #"{"paused":false}"#)
        finish(inFlight)
        XCTAssertTrue(try events().isEmpty)
        for _ in 0..<5 { finish(try XCTUnwrap(inspector.begin(request))) }
        XCTAssertEqual(try action("trace_read")["dropped"] as? Int, 2)
        XCTAssertEqual(try events(#"{"limit":2}"#).compactMap { $0["id"] as? Int }, [4, 5])
        XCTAssertEqual(try events(#"{"after":2,"limit":2}"#).compactMap { $0["id"] as? Int }, [3, 4])
        let stale = try XCTUnwrap(inspector.begin(request))
        XCTAssertEqual(try action("trace_clear")["dropped"] as? Int, 0)
        finish(stale)
        XCTAssertTrue(try events().isEmpty)
        finish(try XCTUnwrap(inspector.begin(request)))
        XCTAssertEqual(try events().first?["id"] as? Int, 6)
    }

    func testJSONKeysAreOptInAndDiscardedWhenTurnedOff() throws {
        let before = try XCTUnwrap(inspector.begin(request))
        XCTAssertEqual(try action("trace_read")["inspect_json"] as? Bool, false)
        XCTAssertFalse(inspector.shouldInspectJSON(before))
        try action("trace_pause", #"{"paused":false,"inspect_json":true}"#)
        XCTAssertFalse(inspector.shouldInspectJSON(before))
        let permitted = try XCTUnwrap(inspector.begin(request))
        let inFlight = try XCTUnwrap(inspector.begin(request))
        XCTAssertTrue(inspector.shouldInspectJSON(permitted))
        inspector.finish(permitted, status: 200, bytes: 12, error: nil, shape: "{}", ruleID: nil)
        XCTAssertEqual(try events().first?["shape"] as? String, "{}")
        try action("trace_pause", #"{"paused":false,"inspect_json":false}"#)
        try action("trace_pause", #"{"paused":false,"inspect_json":true}"#)
        XCTAssertFalse(inspector.shouldInspectJSON(inFlight))
        inspector.finish(inFlight, status: 200, bytes: 12, error: nil, shape: "{}", ruleID: nil)
        XCTAssertEqual(try events().count, 2)
        XCTAssertTrue(try events().allSatisfy { $0["shape"] == nil })
    }

    func testExactMatchingConcurrentOneShotAndOwnership() throws {
        try action("mock_set", rule)
        var post = request
        post.httpMethod = "POST"
        XCTAssertNil(inspector.claimStub(post))
        XCTAssertNil(inspector.claimStub(URLRequest(url: URL(string: "http://127.0.0.1:1/orders/next")!)))
        XCTAssertNil(inspector.claimStub(URLRequest(url: URL(string: "http://localhost:1/orders")!)))
        XCTAssertNotNil(inspector.begin(request)) // A task that does not consult URLProtocol consumes no rule.
        DispatchQueue.concurrentPerform(iterations: 32) { _ in
            guard let start = self.inspector.begin(self.request),
                  let stub = self.inspector.claimStub(self.request) else { return }
            self.inspector.finish(start, status: stub.status, bytes: Int64(stub.data.count), error: nil, shape: nil, ruleID: stub.id)
        }
        let rows = try events()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?["status"] as? Int, 409)
        XCTAssertEqual(rows.first?["mocked"] as? Bool, true)
        XCTAssertEqual(rows.first?["rule_id"] as? String, "scenario")
        XCTAssertNotNil(try action("mock_clear", #"{"rule_id":"other"}"#)["error"])
        let state = try XCTUnwrap(try action("trace_read")["mock"] as? Object)
        XCTAssertEqual(state["hits"] as? Int, 1)
        XCTAssertEqual(state["active"] as? Bool, false)
        XCTAssertNil(try action("mock_clear", #"{"rule_id":"scenario"}"#)["mock"])
    }

    func testInvalidInputAndThrottleReset() throws {
        for args in ["[]", "{", "{}", rule.replacingOccurrences(of: "/orders", with: "/*"),
                     rule.replacingOccurrences(of: "409", with: "101"),
                     rule.replacingOccurrences(of: "127.0.0.1", with: "localhost?query"),
                     rule.replacingOccurrences(of: "true", with: "malformed")] {
            XCTAssertNotNil(try action("mock_set", args)["error"])
        }
        XCTAssertNil(inspector.claimStub(request))
        XCTAssertNotNil(try action("throttle", #"{"delay_ms":10001}"#)["error"])
        XCTAssertNotNil(try action("throttle", #"{"ttl_seconds":301}"#)["error"])
        try action("throttle", #"{"delay_ms":125,"offline":true}"#)
        XCTAssertEqual(inspector.begin(request)?.delay, 125)
        XCTAssertEqual(inspector.claimStub(request)?.failure, .notConnectedToInternet)
        try action("throttle", #"{"delay_ms":0,"offline":false}"#)
        XCTAssertEqual(inspector.begin(request)?.delay, 0)
        XCTAssertNil(inspector.claimStub(request))
    }

    func testCaptureNeedsOneWorkingTaskObservationPath() throws {
        let resume = #selector(URLSessionTask.resume)
        let protocols = #selector(getter: URLSessionConfiguration.protocolClasses)
        XCTAssertFalse(NetworkTransport.installHooks { _, selector, _ in selector != resume && selector != protocols })
        XCTAssertTrue(NetworkTransport.installHooks { _, selector, _ in selector == resume })
        XCTAssertTrue(NetworkTransport.installHooks { _, selector, _ in selector == protocols })
        NetworkTransport.install()
        XCTAssertEqual(try action("trace_read", on: .shared)["observer_installed"] as? Bool, true)
    }

    func testDelayedTaskStaysSuspendedAndCancelledMockDoesNotCount() async throws {
        NetworkTransport.install()
        let shared = NetworkInspector.shared
        defer {
            _ = shared.handle("mock_clear", "{}")
            _ = shared.handle("throttle", "{}")
            _ = shared.handle("trace_clear", "{}")
        }
        try action("trace_clear", on: shared)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LocalFixtureProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        try action("throttle", #"{"delay_ms":100}"#, on: shared)
        let task = session.dataTask(with: request) { _, _, _ in }
        task.resume()
        task.resume()
        task.suspend()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(task.state, .suspended)
        XCTAssertTrue(try events(on: shared).isEmpty)
        task.resume()
        for _ in 0..<100 {
            if try !events(on: shared).isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(try events(on: shared).count, 1)
        try action("throttle", "{}", on: shared)
        let slow = rule.dropLast() + #","delay_ms":1000}"#
        try action("mock_set", String(slow), on: shared)
        let cancelled = session.dataTask(with: request) { _, _, _ in }
        cancelled.resume()
        try await Task.sleep(for: .milliseconds(100))
        cancelled.cancel()
        for _ in 0..<100 {
            if try events(on: shared).count == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let rows = try events(on: shared)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.last?["mocked"] as? Bool, false)
        XCTAssertNil(rows.last?["rule_id"])
        let state = try XCTUnwrap(try action("trace_read", on: shared)["mock"] as? Object)
        XCTAssertEqual(state["hits"] as? Int, 0)
    }

    func testForwardedRequestsMatchLoopbackHitsAndOneMock() async throws {
        NetworkTransport.install()
        let shared = NetworkInspector.shared
        try action("trace_clear", on: shared)
        defer {
            _ = shared.handle("mock_clear", "{}")
            _ = shared.handle("trace_clear", "{}")
        }

        let origin = try LoopbackOrigin()
        defer { origin.listener.cancel() }
        let ready = expectation(description: "loopback listener started")
        origin.listener.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
        }
        origin.listener.start(queue: origin.queue)
        await fulfillment(of: [ready], timeout: 3)
        let port = try XCTUnwrap(origin.listener.port)
        let endpoint = URL(string: "http://127.0.0.1:\(port)/orders")!
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ForwardingFixtureProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        try action("curl_capture", #"{"enabled":true,"host":"127.0.0.1"}"#, on: shared)
        var post = URLRequest(url: endpoint.appending(queryItems: [.init(name: "mock", value: "yes")]))
        post.httpMethod = "POST"
        post.httpBody = Data(#"{"page":2}"#.utf8)
        post.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (mock, response) = try await session.data(for: post)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 409)
        XCTAssertEqual(String(decoding: mock, as: UTF8.self), #"{"busy":true}"#)
        XCTAssertEqual(origin.hits, 0)
        let sameRequest = URLRequest(url: endpoint)
        try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    let (_, response) = try await session.data(for: sameRequest)
                    return (response as? HTTPURLResponse)?.statusCode ?? 0
                }
            }
            for try await status in group { XCTAssertEqual(status, 200) }
        }
        let rows = try events(on: shared)
        XCTAssertEqual(origin.hits, 4)
        XCTAssertFalse(origin.sawForwardingMetadata)
        XCTAssertEqual(rows.count, origin.hits + 1)
        XCTAssertEqual(rows.filter { $0["status"] as? Int == 200 }.count, 4)
        XCTAssertEqual(rows.filter { $0["status"] as? Int == 409 }.count, 1)
        XCTAssertEqual(rows.filter { $0["mocked"] as? Bool == true }.count, 1)
        XCTAssertEqual(try (action("trace_read", on: shared)["mock"] as? Object)?["hits"] as? Int, 1)
        let mockID = try XCTUnwrap(rows.first { $0["mocked"] as? Bool == true }?["id"] as? Int)
        let exported = try action("export_curl", #"{"id":\#(mockID)}"#, on: shared)
        XCTAssertEqual(exported["method"] as? String, "POST")
        XCTAssertEqual(exported["body"] as? String, #"{"page":2}"#)
        XCTAssertEqual(exported["url"] as? String, post.url?.absoluteString)
    }

    /// Exercise Foundation's actual KVO and callback order without a server,
    /// external network, target app, or injection into a developer's process.
    func testAsyncAndCompletionTasksRemainObservableWithCustomProtocol() async throws {
        NetworkTransport.install()
        NetworkTransport.install()
        let shared = NetworkInspector.shared
        defer {
            _ = shared.handle("mock_clear", "{}")
            _ = shared.handle("trace_pause", #"{"paused":false,"inspect_json":false}"#)
            _ = shared.handle("trace_clear", "{}")
        }
        try action("trace_clear", on: shared)
        try action("trace_pause", #"{"paused":false,"inspect_json":true}"#, on: shared)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LocalFixtureProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        try action("mock_set", rule, on: shared)
        let (data, response) = try await session.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 409)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), #"{"busy":true}"#)
        let (_, normal) = try await session.data(from: XCTUnwrap(request.url))
        XCTAssertEqual((normal as? HTTPURLResponse)?.statusCode, 200)
        let status: Int? = await withCheckedContinuation { continuation in
            session.dataTask(with: request) { _, result, _ in
                continuation.resume(returning: (result as? HTTPURLResponse)?.statusCode)
            }.resume()
        }
        XCTAssertEqual(status, 200)
        // Swift async continuations may run just before KVO signals .completed.
        for _ in 0..<100 {
            if try events(on: shared).count >= 3 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let rows = try events(on: shared)
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows.compactMap { $0["status"] as? Int }.sorted(), [200, 200, 409])
        XCTAssertEqual(rows.filter { $0["rule_id"] as? String == "scenario" }.count, 1)
        XCTAssertTrue(rows.contains { $0["shape"] as? String == #"{"test":"string"}"# })
    }
}

private final class LocalFixtureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                        headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"test":"ok"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// Emulate an app's own URLProtocol which hands off the same request to a
/// separate URLSession, including a mock selected only by the inner task.
private final class ForwardingFixtureProtocol: URLProtocol, @unchecked Sendable {
    private let session = URLSession(configuration: .ephemeral)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        if request.url?.query == "mock=yes" {
            _ = NetworkInspector.shared.handle("mock_set", #"{"method":"POST","host":"127.0.0.1","path":"/orders","status":409,"body":"{\"busy\":true}","rule_id":"forwarded"}"#)
        }
        session.dataTask(with: request) { [self] data, response, error in
            if let response { client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
            if let data { client?.urlProtocol(self, didLoad: data) }
            if let error { client?.urlProtocol(self, didFailWithError: error) }
            else { client?.urlProtocolDidFinishLoading(self) }
        }.resume()
    }
    override func stopLoading() { session.invalidateAndCancel() }
}

private final class LoopbackOrigin: @unchecked Sendable {
    let listener: NWListener
    let queue = DispatchQueue(label: "VolyTests.loopback")
    private var requests = 0
    private var sawMetadata = false
    var hits: Int { queue.sync { requests } }
    var sawForwardingMetadata: Bool { queue.sync { sawMetadata } }

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
                guard let data, !data.isEmpty else { return connection.cancel() }
                if String(decoding: data, as: UTF8.self).contains("dev.voly.agent.forwarding") { self.sawMetadata = true }
                self.requests += 1
                let reply = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nCache-Control: no-store\r\nConnection: close\r\n\r\nOK"
                connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }
}
#endif

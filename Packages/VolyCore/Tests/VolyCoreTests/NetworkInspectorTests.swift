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
        XCTAssertEqual(row["scheme"] as? String, "https")
        XCTAssertNil(row["port"])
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
        XCTAssertEqual(rows.first?["scheme"] as? String, "http")
        XCTAssertEqual(rows.first?["port"] as? Int, 1)
        XCTAssertEqual(rows.first?["mocked"] as? Bool, true)
        XCTAssertEqual(rows.first?["rule_id"] as? String, "scenario")
        XCTAssertNotNil(try action("mock_clear", #"{"rule_id":"other"}"#)["error"])
        let state = try XCTUnwrap(try action("trace_read")["mock"] as? Object)
        XCTAssertEqual(state["hits"] as? Int, 1)
        XCTAssertEqual(state["active"] as? Bool, false)
        XCTAssertNil(try action("mock_clear", #"{"rule_id":"scenario"}"#)["mock"])
    }

    func testMultipleRulesPreferMostSpecificThenNewestAndClearIndividually() throws {
        let target = URLRequest(url: URL(string: "http://127.0.0.1:1/orders?q=first&q=red+shoes&size=%2B3&extra=yes")!)
        let rules = [
            #"{"method":"GET","host":"127.0.0.1","path":"/orders","status":202,"query_params":{"q":"red shoes","size":"+3"},"response_headers":{"X-Case":"variant"},"rule_id":"specific"}"#,
            #"{"method":"GET","host":"127.0.0.1","path":"/orders","status":203,"query_params":{"size":"+3"},"rule_id":"size","once":false}"#,
            #"{"method":"GET","host":"127.0.0.1","path":"/orders","status":204,"query_params":{"q":"red shoes"},"rule_id":"color","once":false}"#,
            #"{"method":"GET","host":"127.0.0.1","path":"/items","status":205,"rule_id":"other"}"#,
            #"{"method":"GET","host":"127.0.0.1","path":"/orders","status":200,"rule_id":"fallback","once":false}"#
        ]
        for rule in rules { XCTAssertNil(try action("mock_set", rule)["error"]) }
        let trace = try action("trace_read")
        let summaries = try XCTUnwrap(trace["mocks"] as? [Object])
        XCTAssertEqual(summaries.count, 5)
        XCTAssertEqual(summaries.last?["query_count"] as? Int, 2)
        XCTAssertEqual(summaries.last?["header_count"] as? Int, 1)
        XCTAssertEqual((trace["mock"] as? Object)?["rule_id"] as? String, "fallback")
        for value in ["red shoes", "variant", "X-Case", "+3"] { XCTAssertFalse(String(describing: trace).contains(value)) }
        let specific = try XCTUnwrap(inspector.claimStub(target))
        XCTAssertEqual(specific.id, "specific")
        XCTAssertEqual(specific.headers["X-Case"], "variant")
        XCTAssertEqual(inspector.claimStub(target)?.id, "color")
        XCTAssertEqual(inspector.claimStub(request)?.id, "fallback")
        XCTAssertEqual(inspector.claimStub(URLRequest(url: URL(string: "http://127.0.0.1:1/items")!))?.id, "other")
        XCTAssertNotNil(try action("mock_clear", #"{"rule_id":"unknown"}"#)["error"])
        XCTAssertNil(try action("mock_clear", #"{"rule_id":"color"}"#)["error"])
        XCTAssertEqual(inspector.claimStub(target)?.id, "size")
        let replacement = rules[1].replacingOccurrences(of: #""rule_id":"size""#, with: #""rule_id":"newer""#)
        XCTAssertNil(try action("mock_set", replacement)["error"])
        XCTAssertEqual(inspector.claimStub(target)?.id, "newer")
        XCTAssertEqual((try action("trace_read")["mocks"] as? [Object])?.count, 4)
        XCTAssertTrue(try XCTUnwrap(try action("mock_clear")["mocks"] as? [Object]).isEmpty)
    }

    func testGraphQLAndRequestHeadersRequireAllPredicatesAndNeverConsumeStreams() throws {
        let conditional = #"{"method":"POST","host":"127.0.0.1","path":"/orders","status":201,"operation_name":"LoadCart","request_headers":{"X-Cohort":"blue","X-Mode":"sample"},"rule_id":"conditional","once":false}"#
        let fallback = #"{"method":"POST","host":"127.0.0.1","path":"/orders","status":204,"rule_id":"fallback","once":false}"#
        try action("mock_set", conditional)
        try action("mock_set", fallback)
        let state = try action("trace_read")
        XCTAssertEqual(state["advanced_matchers"] as? Bool, true)
        let summary = try XCTUnwrap((state["mocks"] as? [Object])?.last)
        XCTAssertEqual(summary["request_header_count"] as? Int, 2)
        XCTAssertEqual(summary["has_operation"] as? Bool, true)
        for marker in ["LoadCart", "X-Cohort", "blue", "sample"] {
            XCTAssertFalse(String(describing: state).contains(marker))
        }
        var post = request
        post.httpMethod = "POST"
        post.httpBody = Data(#"{"operationName":"LoadCart"}"#.utf8)
        post.setValue("sample", forHTTPHeaderField: "X-Mode")
        XCTAssertEqual(inspector.claimStub(post)?.id, "fallback")
        post.setValue("Blue", forHTTPHeaderField: "x-cohort")
        XCTAssertEqual(inspector.claimStub(post)?.id, "fallback")
        post.setValue("blue", forHTTPHeaderField: "x-cohort")
        XCTAssertEqual(inspector.claimStub(post)?.id, "conditional")
        post.setValue("application/graphql+json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        XCTAssertEqual(inspector.claimStub(post)?.id, "conditional")
        for body in [#"{"operationName":"loadcart"}"#, #"{"variables":{"operationName":"LoadCart"}}"#,
                     #"{"operationName":"LoadCart"}"# + String(repeating: " ", count: 5 * 1024 * 1024), "{"] {
            post.httpBody = Data(body.utf8)
            XCTAssertEqual(inspector.claimStub(post)?.id, "fallback")
        }
        let stream = InputStream(data: Data(#"{"operationName":"LoadCart"}"#.utf8))
        post.httpBodyStream = stream
        XCTAssertEqual(inspector.claimStub(post)?.id, "fallback")
        XCTAssertEqual(stream.streamStatus, .notOpen)
        for name in ["", "9start", "a-b", "op\n", String(repeating: "A", count: 129)] {
            let invalid = conditional.replacingOccurrences(of: "LoadCart", with: name)
            XCTAssertNotNil(try action("mock_set", invalid)["error"])
        }
        for key in ["Authorization", "Cookie", "Content-Length", "X-Mode", "X-API-Key"] {
            let invalid = conditional.replacingOccurrences(of: "X-Cohort", with: key.lowercased())
            XCTAssertNotNil(try action("mock_set", invalid)["error"])
        }
        let replaced = conditional.replacingOccurrences(of: "X-Cohort", with: "x-COHORT")
        XCTAssertEqual((try action("mock_set", replaced)["mocks"] as? [Object])?.count, 2)
        let get = #"{"method":"GET","host":"127.0.0.1","path":"/orders","status":201,"operation_name":"LoadCart","rule_id":"get"}"#
        try action("mock_set", get)
        XCTAssertNil(inspector.claimStub(request))
        let query = URLRequest(url: URL(string: "http://127.0.0.1:1/orders?operationName=Load%43art")!)
        XCTAssertEqual(inspector.claimStub(query)?.id, "get")
    }

    func testInvalidHeadersOrQueriesCannotOverrideInstalledRules() throws {
        try action("mock_set", rule)
        func submit(_ headers: [String: String] = [:], query: [String: String] = [:]) throws -> Object {
            var args = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(rule.utf8)) as? Object)
            args["response_headers"] = headers
            args["query_params"] = query
            return try action("mock_set", String(decoding: JSONSerialization.data(withJSONObject: args), as: UTF8.self))
        }
        let replacement = rule.replacingOccurrences(of: "/orders", with: "/another-path")
        XCTAssertNotNil(try action("mock_set", replacement)["error"])
        let excessive = Dictionary(uniqueKeysWithValues: (1...65).map { ("X-\($0)", "x") })
        let longName = String(repeating: "n", count: 129)
        let longValue = String(repeating: "v", count: 1025)
        for field in ["Set-Cookie", "AUTHORIZATION", "X-Api-Key", "X-Refresh-Token", "Host", "Content-Length",
                      "Transfer-Encoding", "Connection", "Content-Encoding", "Location", "Bad:Name", "Bad Name", longName] {
            XCTAssertNotNil(try submit([field: "value"])["error"], field)
        }
        for fields in [["X-Flag": "ok\r\nSet-Cookie: bad"], ["X-Flag": "Bearer credential"],
                       ["X-Flag": longValue], ["X-Flag": "1", "x-flag": "2"], excessive] {
            XCTAssertNotNil(try submit(fields)["error"])
        }
        for fields in [["": "x"], ["api_key": "unsafe"], ["q": "Bearer unsafe"], ["name": "\u{7f}"], ["a": longValue], [longName: "test"], excessive] {
            XCTAssertNotNil(try submit(query: fields)["error"])
        }
        XCTAssertEqual(try XCTUnwrap(try action("trace_read")["mocks"] as? [Object]).count, 1)
        XCTAssertEqual(inspector.claimStub(request)?.id, "scenario")
    }

    func testFullyPopulatedEscapedMockFitsWithinWireLimits() throws {
        let escaped = String(repeating: "\\", count: 1024)
        let fields = Dictionary(uniqueKeysWithValues: (1...20).map { ("X-Field-\($0)", escaped) })
        let args: Object = [
            "host": "127.0.0.1", "path": "/orders", "method": "POST", "status": 200,
            "body": "\"" + String(repeating: "\\", count: 32_766) + "\"",
            "query_params": fields, "request_headers": fields, "response_headers": fields
        ]
        let data = try JSONSerialization.data(withJSONObject: args)
        XCTAssertGreaterThan(data.count, 128 * 1024)
        XCTAssertNil(try action("mock_set", String(decoding: data, as: UTF8.self))["error"])
    }

    func testDelayedCompletionCannotChangeTheHitCountOfAReplacement() throws {
        try action("mock_set", rule)
        let start = try XCTUnwrap(inspector.begin(request))
        let stub = try XCTUnwrap(inspector.claimStub(request))
        let timeout = rule.dropLast() + #","timeout":true,"delay_ms":250}"#
        try action("mock_set", String(timeout))
        inspector.finish(start, status: stub.status, bytes: 0, error: nil, shape: nil,
                         ruleID: stub.id, ruleInstance: stub.instance)
        let summary = try XCTUnwrap(try action("trace_read")["mock"] as? Object)
        XCTAssertEqual(summary["hits"] as? Int, 0)
        XCTAssertEqual(summary["timeout"] as? Bool, true)
        XCTAssertEqual(summary["delay_ms"] as? Int, 250)
    }

    func testFullRuleSetRejectsNewActiveRoutesUntilAOneShotIsConsumed() throws {
        func put(_ index: Int) throws -> Object {
            try action("mock_set", rule.replacingOccurrences(of: "/orders", with: "/orders/\(index)")
                .replacingOccurrences(of: "scenario", with: "scenario-\(index)"))
        }
        for i in 0..<20 { XCTAssertNil(try put(i)["error"]) }
        XCTAssertNotNil(try put(20)["error"])
        XCTAssertNil(try put(5)["error"])
        let one = URLRequest(url: URL(string: "http://127.0.0.1:1/orders/1")!)
        XCTAssertEqual(inspector.claimStub(one)?.id, "scenario-1")
        let result = try put(20)
        let retained = try XCTUnwrap(result["mocks"] as? [Object])
        XCTAssertEqual(retained.count, 20)
        XCTAssertFalse(retained.contains { $0["rule_id"] as? String == "scenario-1" })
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

        try action("curl_capture", #"{"enabled":true,"host":"127.0.0.1","include_response":true}"#, on: shared)
        var post = URLRequest(url: endpoint.appending(queryItems: [.init(name: "mock", value: "yes")]))
        post.httpMethod = "POST"
        post.httpBody = Data(#"{"page":2,"operationName":"FindOrders"}"#.utf8)
        post.setValue("demo", forHTTPHeaderField: "X-Test-Mode")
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
        XCTAssertEqual(exported["body"] as? String, #"{"page":2,"operationName":"FindOrders"}"#)
        XCTAssertEqual(exported["url"] as? String, post.url?.absoluteString)
        for row in rows where row["status"] as? Int == 200 {
            let id = try XCTUnwrap(row["id"] as? Int)
            let result = try action("network_details", #"{"id":\#(id)}"#, on: shared)
            let response = try XCTUnwrap(result["response"] as? Object)
            XCTAssertEqual(response["body"] as? String, "OK")
            XCTAssertEqual(response["mime"] as? String, "text/plain")
            XCTAssertTrue(try XCTUnwrap(response["headers"] as? [String: String]).values.contains("fixture"))
            XCTAssertFalse(String(describing: response).contains("HIDDEN"))
        }
    }

    func testRealDelegateDeliveryPreservesCallbacksAndHonorsCaptureScope() async throws {
        NetworkTransport.install()
        let shared = NetworkInspector.shared
        try action("trace_clear", on: shared)
        defer {
            _ = shared.handle("mock_clear", "{}")
            _ = shared.handle("trace_clear", "{}")
        }
        let origin = try LoopbackOrigin()
        defer { origin.listener.cancel() }
        let ready = expectation(description: "delegate test listener started")
        origin.listener.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
        }
        origin.listener.start(queue: origin.queue)
        await fulfillment(of: [ready], timeout: 3)
        let port = try XCTUnwrap(origin.listener.port)
        let endpoint = URL(string: "http://127.0.0.1:\(port)/orders")!
        // Exercise both session-level and explicit task-level delegates, and
        // a later unarmed request on the same delegate class.
        for index in 0..<3 {
            try action("trace_clear", on: shared)
            if index < 2 {
                try action("curl_capture", #"{"enabled":true,"host":"127.0.0.1","include_response":true}"#, on: shared)
            }
            let done = expectation(description: "delegate received completion \(index)")
            let delegate = DataFixtureDelegate(done)
            let session = URLSession(configuration: .ephemeral, delegate: index == 1 ? nil : delegate, delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            let task = index == 1 ? session.dataTask(with: endpoint) : session.dataTask(with: URLRequest(url: endpoint))
            if index == 1 { task.delegate = delegate }
            task.resume()
            await fulfillment(of: [done], timeout: 3)
            XCTAssertEqual(delegate.received, Data("OK".utf8))
            XCTAssertEqual(delegate.completed, 1)
            XCTAssertNil(delegate.error)
            for _ in 0..<100 {
                if try !events(on: shared).isEmpty { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let rows = try events(on: shared)
            XCTAssertEqual(rows.count, 1)
            let id = try XCTUnwrap(rows.first?["id"] as? Int)
            let result = try action("network_details", #"{"id":\#(id)}"#, on: shared)
            if index < 2 {
                let response = try XCTUnwrap(result["response"] as? Object)
                XCTAssertEqual(response["body"] as? String, "OK", String(describing: response))
                XCTAssertFalse(String(describing: response).contains("HIDDEN"))
            } else {
                XCTAssertNotNil(result["error"])
            }
        }
        XCTAssertEqual(origin.hits, 3)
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
        try action("curl_capture", #"{"enabled":true,"host":"127.0.0.1","include_response":true}"#, on: shared)
        let custom = rule.dropLast() + #","response_headers":{"X-Variant":"green","content-type":"application/problem+json"}}"#
        try action("mock_set", String(custom), on: shared)
        let (data, response) = try await session.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Variant"), "green")
        XCTAssertEqual((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Length"), "\(data.count)")
        XCTAssertEqual(response.mimeType, "application/problem+json")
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
        for row in rows {
            let id = try XCTUnwrap(row["id"] as? Int)
            let result = try action("network_details", #"{"id":\#(id)}"#, on: shared)
            let response = try XCTUnwrap(result["response"] as? Object)
            if row["status"] as? Int == 409 {
                XCTAssertEqual(response["body"] as? String, #"{"busy":true}"#)
                XCTAssertTrue(try XCTUnwrap(response["headers"] as? [String: String]).values.contains("green"))
            } else {
                XCTAssertEqual(response["body"] as? String, #"{"test":"ok"}"#, String(describing: response))
            }
        }
    }
}

private final class DataFixtureDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let done: XCTestExpectation
    private(set) var received = Data()
    private(set) var completed = 0
    private(set) var error: Error?

    init(_ done: XCTestExpectation) { self.done = done }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        XCTAssertTrue(dataTask.delegate === self || session.delegate === self)
        received.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        completed += 1
        self.error = error
        done.fulfill()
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
            _ = NetworkInspector.shared.handle("mock_set", #"{"method":"POST","host":"127.0.0.1","path":"/orders","status":409,"body":"{\"busy\":true}","rule_id":"forwarded","request_headers":{"x-test-mode":"demo"},"operation_name":"FindOrders"}"#)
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
                let reply = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Type: text/plain\r\nX-Source: fixture\r\nX-Secret: HIDDEN\r\nCache-Control: no-store\r\nConnection: close\r\n\r\nOK"
                connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }
}
#endif

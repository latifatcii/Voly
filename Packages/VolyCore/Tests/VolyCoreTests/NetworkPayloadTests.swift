#if os(macOS) || targetEnvironment(simulator)
import Darwin
import Foundation
import XCTest
import VolyProtocol
@testable import VolyAgent

extension LargeNetworkTests {
    private typealias Row = [String: Any]

    /// Keep the dummy redaction input exactly as long as the placeholder.
    /// Force a UTF-8 scalar to cross each page boundary of a large document.
    private func synthetic(_ length: Int) -> Data {
        var bytes = Data(#"{"city":"İzmir","pad":""#.utf8)
        let suffix = Data(#"","secret":"redactMe","tail":"eşsiz-ğ-\#(length)"}"#.utf8)
        let end = length - suffix.count
        for page in stride(from: HTTPRedaction.pageSize, to: end, by: HTTPRedaction.pageSize) {
            bytes.append(Data(repeating: 97, count: page - 1 - bytes.count))
            bytes.append(contentsOf: "ğ".utf8)
        }
        bytes.append(Data(repeating: 97, count: end - bytes.count))
        bytes.append(suffix)
        return bytes
    }

    private func beginCapture(_ extra: Row = [:]) throws {
        let settings: Row = ["enabled":true, "host":base, "include_response":true]
        let result = try call("curl_capture", settings.merging(extra) { _, new in new })
        XCTAssertEqual(result["details_enabled"] as? Bool, true)
    }

    private func ms(_ start: ContinuousClock.Instant) -> Double {
        let parts = start.duration(to: .now).components
        return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
    }

    private func contents(_ id: Int, _ side: String, _ info: Row) throws -> Data {
        let count = try XCTUnwrap(info["body_bytes"] as? Int)
        if let inline = info["body"] as? String {
            XCTAssertEqual(count, inline.utf8.count)
            return Data(inline.utf8)
        }
        XCTAssertEqual(info["paged"] as? Bool, true)
        var bytes = Data()
        bytes.reserveCapacity(count)
        while bytes.count < count {
            let response = try call("network_chunk", ["id":id, "side":side, "offset":bytes.count])
            XCTAssertEqual(response["total"] as? Int, count)
            XCTAssertEqual(response["offset"] as? Int, bytes.count)
            let encoded = try XCTUnwrap(response["chunk"] as? String)
            let part = try XCTUnwrap(Data(base64Encoded: encoded))
            guard !part.isEmpty else { throw URLError(.zeroByteResource) }
            XCTAssertLessThanOrEqual(part.count, HTTPRedaction.pageSize)
            bytes.append(part)
        }
        XCTAssertEqual(bytes.count, count)
        return bytes
    }

    private func upload(_ data: Data, path: String = "/search/widgets") throws -> Row {
        let token = UUID().uuidString
        var offset = 0
        while offset < data.count {
            let end = min(data.count, offset + HTTPRedaction.pageSize)
            let part = data[offset..<end].base64EncodedString()
            let result = try call("mock_upload", ["upload_id":token, "offset":offset, "chunk":part])
            XCTAssertEqual(result["offset"] as? Int, end)
            offset = end
        }
        return try call("mock_set", ["upload_id":token, "offset":offset, "method":"GET", "host":base,
                                     "path":path, "status":200, "once":false])
    }

    func testCaptureInspectModifyMockEraseSizeMatrix() throws {
        let k = 1024, mb = 1 << 20
        let sizes = [k, 16*k, 16*k+1, 32*k, 32*k+1, 64*k, 128*k, 128*k+1, 246212, 256*k, 256*k+1,
                     300270, 512*k, mb-1, mb, mb+1, 5*mb-1, 5*mb, 5*mb+1]
        for size in sizes {
            let memory = ResidentSampler()
            let before = ResidentSampler.bytes()
            try autoreleasepool { try checkCapture(size) }
            print("MEMORY size=\(size) before=\(before) peak=\(memory.peak) erased=\(ResidentSampler.bytes())")
        }
    }

    private func checkCapture(_ size: Int) throws {
        let data = synthetic(size)
        XCTAssertEqual(data.count, size)
        let settings: Row = size <= HTTPRedaction.defaultBody ? [:] : ["body_limit_kib":5120]
        try beginCapture(settings)
        let start = ContinuousClock.now
        let id = try record(data)
        let captured = ms(start)
        let read = ContinuousClock.now
        let meta = try call("network_details", ["id":id, "metadata_only":true])
        let detail = try call("network_details", ["id":id, "chunked":true])
        let retained = try XCTUnwrap(call("trace_read")["retained_bytes"] as? Int)
        XCTAssertLessThanOrEqual(retained, 16 << 20)
        var capturedResponse: Data?
        for side in ["request", "response"] {
            let item = try XCTUnwrap(detail[side] as? Row)
            XCTAssertNil((meta[side] as? Row)?["body"])
            XCTAssertEqual(item["original_bytes"] as? Int, size)
            if size > HTTPRedaction.maxBody {
                let reason = try XCTUnwrap(item["omitted"] as? String)
                XCTAssertTrue(reason.contains("\(size)") && reason.contains("\(HTTPRedaction.maxBody)"))
                XCTAssertNil(item["body"])
                continue
            }
            XCTAssertEqual(item["redacted"] as? Bool, true)
            let bytes = try contents(id, side, item)
            XCTAssertEqual(bytes.count, size, side)
            XCTAssertNil(bytes.range(of: Data("redactMe".utf8)))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String:String])
            XCTAssertEqual(object["secret"], "REDACTED")
            XCTAssertEqual(object["city"], "İzmir")
            XCTAssertEqual(object["tail"], "eşsiz-ğ-\(size)")
            if side == "response" { capturedResponse = bytes }
        }
        let readMS = ms(read)
        let mock = ContinuousClock.now
        var createMS = 0.0
        if var bytes = capturedResponse {
            let range = try XCTUnwrap(bytes.range(of: Data("eşsiz".utf8), options: .backwards))
            bytes.replaceSubrange(range, with: "öteki".utf8)
            let result = try upload(bytes)
            createMS = ms(mock)
            XCTAssertNil(result["error"])
            let request = URLRequest(url: try XCTUnwrap(URL(string:"https://\(base)/search/widgets")))
            let stub = try XCTUnwrap(inspector.claimStub(request))
            XCTAssertTrue(stub.data == bytes)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: stub.data) as? [String:String])
            XCTAssertEqual(object["tail"], "öteki-ğ-\(size)")
            _ = try call("mock_clear", ["rule_id":try XCTUnwrap(stub.id)])
            XCTAssertNil(inspector.claimStub(request))
        } else {
            let result = try call("mock_set", ["host":base,"method":"GET","status":200,"path":"/search/widgets",
                                                "body":String(decoding:data, as:UTF8.self)])
            XCTAssertNotNil(result["error"])
        }
        _ = try call("curl_capture", ["enabled":false])
        let state = try call("trace_read")
        XCTAssertEqual(state["details_ids"] as? [Int], [])
        XCTAssertEqual(state["retained_bytes"] as? Int ?? 0, 0)
        XCTAssertNotNil(try call("network_details", ["id":id])["error"])
        XCTAssertNotNil(try call("network_chunk", ["id":id,"side":"response","offset":0])["error"])
        print("PAYLOAD size=\(size) capture=\(captured) read=\(readMS) mock=\(createMS) retained=\(retained)")
    }

    func testCaptureNestedCatalogResponseAndInspectLastRecord() throws {
        let size = 300270
        let product = #"{"id":17,"title":"İzmir ürünü","variants":[{"sale":true,"stock":1}],"secret":"redactMe"}"#
        let prefix = #"{"products":["#
        let suffix = #"],"tail":"eşsiz-ğ","padding":""#
        let count = (size - prefix.utf8.count - suffix.utf8.count - 2) / (product.utf8.count + 1)
        var data = Data((prefix + Array(repeating: product, count: count).joined(separator: ",") + suffix).utf8)
        data.append(Data(repeating: 97, count: size - data.count - 2))
        data.append(contentsOf: "\"}".utf8)
        XCTAssertEqual(data.count, size)
        try beginCapture()
        let memory = ResidentSampler()
        let before = ResidentSampler.bytes()
        let start = ContinuousClock.now
        let id = try record(data, post: false)
        let captured = ms(start)
        let read = ContinuousClock.now
        let info = try call("network_details", ["id": id, "chunked": true])
        let response = try XCTUnwrap(info["response"] as? Row)
        let bytes = try contents(id, "response", response)
        XCTAssertNil(bytes.range(of: Data("redactMe".utf8)))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? Row)
        let products = try XCTUnwrap(object["products"] as? [Row])
        XCTAssertEqual(products.count, count)
        XCTAssertEqual(products.last?["title"] as? String, "İzmir ürünü")
        XCTAssertEqual(products.last?["secret"] as? String, "REDACTED")
        XCTAssertEqual(object["tail"] as? String, "eşsiz-ğ")
        let elapsed = ms(read)
        _ = try call("curl_capture", ["enabled": false])
        print("CATALOG rows=\(count) capture=\(captured) read=\(elapsed) before=\(before) peak=\(memory.peak) erased=\(ResidentSampler.bytes())")
    }

    func testRepeatedLargeResponsesRespectTotalBudgetAcrossSessions() throws {
        let data = synthetic(5 << 20)
        var warm = UInt64(0)
        for pass in 1...8 {
            let before = ResidentSampler.bytes()
            let liveBefore = ResidentSampler.allocated()
            let physicalBefore = ResidentSampler.footprint()
            let memory = ResidentSampler()
            try beginCapture(["memory_mib":8,"body_limit_kib":5120])
            let started = ContinuousClock.now
            for _ in 0..<2 { _ = try autoreleasepool { try record(data, post:false) } }
            let elapsed = ms(started)
            let stored = ResidentSampler.bytes()
            let state = try call("trace_read")
            let retained = try XCTUnwrap(state["retained_bytes"] as? Int)
            XCTAssertEqual((state["details_ids"] as? [Int])?.count, 1)
            XCTAssertEqual((state["evicted_ids"] as? [Int])?.count, 1)
            XCTAssertTrue((data.count...(8 << 20)).contains(retained))
            _ = try call("curl_capture", ["enabled":false])
            XCTAssertEqual(try call("trace_read")["retained_bytes"] as? Int ?? 0, 0)
            // Allow room for the allocator high-water mark. The Darwin JSON
            // writer used to keep another 5 MiB per non-ASCII response alive.
            if pass == 2 { warm = ResidentSampler.footprint() }
            if pass == 8, warm > 0 {
                XCTAssertLessThan(ResidentSampler.footprint(), warm + (48 << 20))
            }
            print("REUSE pass=\(pass) ms=\(elapsed) before=\(before) peak=\(memory.peak) stored=\(stored) " +
                  "erased=\(ResidentSampler.bytes()) retained=\(retained) liveBefore=\(liveBefore) " +
                  "liveAfter=\(ResidentSampler.allocated()) physicalBefore=\(physicalBefore) physicalAfter=\(ResidentSampler.footprint())")
        }
    }

    func testLargeEscapedJSONRedactsSecretsWithoutChangingValuesAndRejectsBrokenText() throws {
        let url = try XCTUnwrap(URL(string: "https://\(base)/catalog"))
        let http = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                headerFields: ["Content-Type": "text/plain; charset=utf-8"]))
        func inspect(_ string: String) -> Row {
            HTTPRedaction.response(http, host: base, data: Data(string.utf8), status: 200, failed: false, bodyLimit: 1 << 20)
        }
        for broken in [#"  {"secret":"redactMe""#, #"[{"s\u0065cret": "redactMe"}"#] {
            let item = inspect(broken)
            XCTAssertNil(item["body"])
            XCTAssertNotNil(item["omitted"])
        }
        let pad = String(repeating: "ığü", count: 90_000)
        let text = #"{"pad":"\#(pad)","s\u0065cret":"redactMe","title":"\u0130zmir\n\/\"\\","other":[true,false,1,0,null,-1.25e-4,-9223372036854775808,18446744073709551615,0.1234567890123456789]}"#
        let item = inspect(text)
        let body = try XCTUnwrap(item["body"] as? String)
        XCTAssertEqual(item["redacted"] as? Bool, true)
        XCTAssertFalse(body.contains("redactMe"))
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body.utf8)) as? Row)
        XCTAssertEqual(parsed["secret"] as? String, "REDACTED")
        XCTAssertEqual(parsed["title"] as? String, "İzmir\n/\"\\")
        XCTAssertTrue(parsed["pad"] as? String == pad)
        let values = try XCTUnwrap(parsed["other"] as? [Any])
        guard values.count == 9 else { return XCTFail("Expected all nine scalars") }
        for i in 0...3 {
            let number = try XCTUnwrap(values[i] as? NSNumber)
            XCTAssertEqual(CFGetTypeID(number) == CFBooleanGetTypeID(), i < 2)
            XCTAssertEqual(number.intValue, i.isMultiple(of: 2) ? 1 : 0)
        }
        XCTAssertTrue(values[4] is NSNull)
        XCTAssertEqual(values[5] as? Double, -1.25e-4)
        XCTAssertEqual(values[6] as? Int64, Int64.min)
        XCTAssertEqual(values[7] as? UInt64, UInt64.max)
        XCTAssertEqual((values[8] as? NSNumber)?.stringValue, "0.1234567890123456789")
        let duplicate = inspect(#"{"title":"?to\u006ben=\u0072edactMe","title":"İzmir"}"#)
        XCTAssertFalse(try XCTUnwrap(duplicate["body"] as? String).contains("edactMe"))
    }

    func testConcurrentCaptureHonorsRetentionBudgetAndErasesAllHandles() throws {
        let source = synthetic(1 << 20)
        let url = try XCTUnwrap(URL(string: "https://\(base)/search/widgets"))
        let request = URLRequest(url: url)
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                    headerFields: ["Content-Type":"application/json"]))
        let agent = inspector
        let requests = 8
        for workers in [1, requests, requests, requests] {
            try beginCapture(["memory_mib":4, "capacity":64])
            let memory = ResidentSampler()
            let before = ResidentSampler.bytes()
            let start = ContinuousClock.now
            DispatchQueue.concurrentPerform(iterations: workers) { _ in
                for _ in 0..<(requests / workers) {
                    autoreleasepool {
                        guard let s = agent.begin(request) else { return XCTFail("No summary") }
                        agent.finish(s, status: 200, bytes: Int64(source.count), error: nil, shape: nil, ruleID: nil,
                                     response: response, data: source)
                    }
                }
            }
            let elapsed = ms(start)
            let trace = try call("trace_read")
            let events = try XCTUnwrap(trace["events"] as? [Row])
            let retained = try XCTUnwrap(trace["retained_bytes"] as? Int)
            let ids = try XCTUnwrap(trace["details_ids"] as? [Int])
            XCTAssertEqual(events.count, requests)
            XCTAssertTrue((1...3).contains(ids.count))
            XCTAssertLessThanOrEqual(retained, 4 << 20)
            XCTAssertGreaterThanOrEqual(retained, ids.count * source.count)
            for id in ids {
                let meta = try call("network_details", ["id":id,"metadata_only":true])
                let item = try XCTUnwrap(meta["response"] as? Row)
                XCTAssertEqual(item["body_bytes"] as? Int, source.count)
            }
            _ = try call("curl_capture", ["enabled":false])
            for id in ids { XCTAssertNotNil(try call("network_details", ["id":id])["error"]) }
            let cleared = try call("trace_read")
            XCTAssertEqual(cleared["details_ids"] as? [Int], [])
            XCTAssertEqual(cleared["retained_bytes"] as? Int ?? 0, 0)
            XCTAssertEqual((cleared["events"] as? [Row])?.count, requests)
            print("BATCH calls=\(requests) workers=\(workers) ms=\(elapsed) before=\(before) peak=\(memory.peak) erased=\(ResidentSampler.bytes()) retained=\(retained)")
            _ = try call("trace_clear")
        }
    }

    func testAllowlistHostCapacityPinnedEvictionAndUnpin() throws {
        let second = "catalog.test"
        try beginCapture(["hosts":[base,second], "capacity":3, "per_host_capacity":2])
        let sample = synthetic(1024)
        let first = try record(sample)
        _ = try call("network_pin", ["id":first,"pinned":true])
        let other = try record(sample, host:second)
        let excluded = try record(sample, host:"other.shop.test")
        let victim = try record(sample)
        let fourth = try record(sample)
        let state = try call("trace_read")
        XCTAssertEqual(state["details_ids"] as? [Int], [first,other,fourth])
        XCTAssertEqual(state["evicted_ids"] as? [Int], [victim])
        XCTAssertEqual(state["pinned_ids"] as? [Int], [first])
        XCTAssertNotNil(try call("network_details", ["id":excluded])["error"])
        let reason = try XCTUnwrap(call("network_details", ["id":victim])["error"] as? String)
        XCTAssertTrue(reason.contains("evicted"))
        _ = try call("network_pin", ["id":fourth, "pinned":true])
        let rejected = try record(sample)
        XCTAssertEqual(try call("trace_read")["capture_rejected"] as? Int, 1)
        XCTAssertNotNil(try call("network_details", ["id":rejected])["error"])
        _ = try call("network_pin", ["id":first, "pinned":false])
        let replacement = try record(sample)
        XCTAssertEqual(try call("trace_read")["details_ids"] as? [Int], [other,fourth,replacement])
        let paused = try call("trace_pause", ["paused":true])
        XCTAssertEqual(paused["details_ids"] as? [Int], [])
        XCTAssertNotNil(try call("network_details", ["id":fourth])["error"])
    }

    func testExpiryInvalidatesPinsChunksAndPendingCallbacks() async throws {
        try beginCapture(["ttl_seconds":1])
        let id = try record(synthetic(256 << 10))
        _ = try call("network_pin", ["id":id, "pinned":true])
        let url = try XCTUnwrap(URL(string: "https://\(base)/late"))
        let pending = try XCTUnwrap(inspector.begin(URLRequest(url:url)))
        try await Task.sleep(for: .milliseconds(1120))
        let state = try call("trace_read")
        XCTAssertEqual(state["details_ids"] as? [Int], [])
        XCTAssertEqual(state["expired_ids"] as? [Int], [id])
        XCTAssertTrue(try XCTUnwrap(call("network_details", ["id":id])["error"] as? String).contains("expired"))
        XCTAssertNotNil(try call("network_chunk", ["id":id,"side":"response","offset":0])["error"])
        try beginCapture()
        inspector.finish(pending, status:200, bytes:2, error:nil, shape:nil, ruleID:nil, data:Data("{}".utf8))
        XCTAssertEqual(try call("trace_read")["details_ids"] as? [Int], [])
    }

    func testDefaultLimitExplicitOptInAndInvalidConfiguration() throws {
        let limit = 1 << 20
        try beginCapture()
        let id = try record(synthetic(limit + 1))
        let details = try call("network_details", ["id":id])
        for side in ["request","response"] {
            let item = try XCTUnwrap(details[side] as? Row)
            XCTAssertNil(item["body"])
            XCTAssertEqual(item["body_limit_bytes"] as? Int, limit)
            XCTAssertEqual(item["original_bytes"] as? Int, limit + 1)
        }
        let rejected: [Row] = [
            ["body_limit_kib":0], ["body_limit_kib":5121], ["memory_mib":3], ["memory_mib":33],
            ["capacity":201], ["capacity":3, "per_host_capacity":4], ["ttl_seconds":1801],
            ["hosts":["*"]], ["hosts":["*.shop.test"]], ["hosts":[base,"Shop.Test"]],
            ["hosts":(1...9).map { "app\($0).test" }]
        ]
        for options in rejected {
            let args: Row = ["enabled":true, "include_response":true, "host":base]
            XCTAssertNotNil(try call("curl_capture", args.merging(options) { _, new in new })["error"])
        }
        XCTAssertEqual(try call("trace_read")["details_ids"] as? [Int], [id])
        try beginCapture(["hosts": (1...8).map { "app\($0).test" }, "capacity":200,
                          "ttl_seconds":1800, "body_limit_kib":5120, "memory_mib":32])
    }

    func testMalformedBinaryAndOutOfScopeDelegateNeverExposeBytes() throws {
        try beginCapture()
        let invalid = Data(synthetic(246212).dropLast())
        let dense = Data(("[" + String(repeating:"0,",count:200_001) + "1]").utf8)
        for data in [invalid, Data([0xff,0x00,0x0d]), dense] {
            let id = try record(data)
            let details = try call("network_details", ["id":id])
            for side in ["request","response"] {
                let item = try XCTUnwrap(details[side] as? Row)
                XCTAssertNil(item["body"])
                XCTAssertNotNil(item["omitted"])
                XCTAssertFalse(String(describing: item).contains("redactMe"))
            }
        }
        let request = URLRequest(url: try XCTUnwrap(URL(string: "https://\(base)/search")))
        let foreign = try XCTUnwrap(URL(string: "https://outside.test/redirected"))
        let response = HTTPURLResponse(url: foreign, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type":"application/json"])
        let start = try XCTUnwrap(inspector.begin(request))
        let ticket = try XCTUnwrap(start.ticket)
        let bytes = synthetic(300270)
        inspector.receive(bytes as NSData, response:response, ticket:ticket)
        inspector.finish(start, status:200, bytes:Int64(bytes.count), error:nil, shape:nil, ruleID:nil, response:response)
        let last = try XCTUnwrap((call("trace_read")["details_ids"] as? [Int])?.last)
        let item = try XCTUnwrap(call("network_details", ["id":last])["response"] as? Row)
        XCTAssertNil(item["body"])
        XCTAssertNotNil(item["omitted"])
    }

    func testFormFieldBudgetBeforeSplitting() throws {
        func form(_ bytes: Data) -> Row {
            HTTPRedaction.redactedBody(bytes, mime: "application/x-www-form-urlencoded", limit: 5 << 20)
        }
        let accepted = form(Data((String(repeating: "&", count: 8191) + "secret=redactMe").utf8))
        let text = try XCTUnwrap(accepted["body"] as? String)
        XCTAssertTrue(text.hasSuffix("secret=REDACTED"))
        XCTAssertFalse(text.contains("redactMe"))
        for size in [8192, 5 << 20] {
            let excess = form(Data(repeating: 38, count: size))
            XCTAssertTrue(excess["body"] == nil)
            XCTAssertTrue(try XCTUnwrap(excess["omitted"] as? String).contains("8192"))
        }
    }

    func testJSONDepthBudgetAlsoAppliesToSmallBodiesAndIgnoresStrings() throws {
        for depth in [127, 128, 129] {
            let bytes = Data((String(repeating: "[", count: depth) + "0" + String(repeating: "]", count: depth)).utf8)
            XCTAssertEqual(HTTPRedaction.withinJSONBudget(bytes), depth <= 128)
            let result = HTTPRedaction.redactedBody(bytes, mime: "application/json", limit: 1024)
            XCTAssertEqual(result["omitted"] != nil, depth > 128)
        }
        XCTAssertTrue(HTTPRedaction.withinJSONBudget(Data(("\"" + String(repeating: "[", count: 129) + "\"").utf8)))
    }

    func testFreshCaptureIdentityEvenForSameHost() throws {
        let settings: Row = ["enabled":true, "host":base, "include_response":true]
        let first = try XCTUnwrap(call("curl_capture", settings)["capture_id"] as? String)
        XCTAssertEqual(try call("trace_read")["capture_id"] as? String, first)
        let next = try XCTUnwrap(call("curl_capture", settings)["capture_id"] as? String)
        XCTAssertNotEqual(first, next)
        XCTAssertEqual(try call("trace_read")["capture_id"] as? String, next)
        _ = try call("curl_capture", ["enabled":false])
        XCTAssertNil(try call("trace_read")["capture_id"])
    }

    func testDeferredEntryOnlyPublishesAfterBothSidesAreRedacted() throws {
        let data = synthetic(300270)
        let url = try XCTUnwrap(URL(string: "https://\(base)/test"))
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = data
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type":"application/json"])
        let first = HTTPRedaction.sanitized(request, includeResponse: true, bodyLimit: 1 << 20, deferLargeBody: true)
        let last = HTTPRedaction.response(response, host: base, data: data, status: 200, failed: false,
                                         bodyLimit: 1 << 20, deferLargeBody: true)
        var capture = RequestExport(host: base, seconds: 60, includeResponse: true, bodyLimit: 1 << 20)
        let ticket = try XCTUnwrap(capture.reserve(for: base))
        capture.stage(ticket, first, source: data)
        capture.complete(ticket, event: 1, response: last, source: data)
        for isRequest in [true, false] {
            XCTAssertTrue(capture.ids.isEmpty)
            XCTAssertEqual(capture.pendingIDs, [1])
            XCTAssertNil(capture.details(1))
            XCTAssertNil(capture.request(1))
            XCTAssertTrue(((data.count * 2)..<(data.count * 2 + 8192)).contains(capture.retained))
            let work = try XCTUnwrap(capture.nextRedaction())
            XCTAssertEqual(work.request, isRequest)
            let fields = HTTPRedaction.redactedBody(work.data, mime: work.mime, limit: work.limit)
            capture.commit(work, fields: fields)
        }
        XCTAssertNil(capture.nextRedaction())
        XCTAssertEqual(capture.ids, [1])
        let entry = try XCTUnwrap(capture.details(1))
        for key in ["request", "response"] {
            let side = try XCTUnwrap(entry[key] as? Row)
            let body = try XCTUnwrap(side["body"] as? String)
            XCTAssertTrue(body.contains("REDACTED") && body.contains("eşsiz-ğ-300270"))
            XCTAssertFalse(body.contains("redactMe"))
        }
        var limited = RequestExport(host: base, seconds: 60, includeResponse: true, budget: 128 << 10, bodyLimit: 1 << 20)
        let insufficient = try XCTUnwrap(limited.reserve(for: base))
        limited.stage(insufficient, first, source: data)
        limited.complete(insufficient, event: 2, response: last, source: data)
        XCTAssertNil(limited.nextRedaction())
        XCTAssertLessThanOrEqual(limited.retained, limited.budget)
        XCTAssertNotNil(limited.request(2)?["error"])
        XCTAssertNotNil((limited.details(2)?["response"] as? Row)?["omitted"])
    }

    func testDeferredCancellationEvictionAndExpiryRejectLateCommits() async throws {
        let data = synthetic(128 << 10)
        let meta: Row = ["pending_redaction":true, "original_bytes":data.count, "mime":"application/json"]
        var capture = RequestExport(host: base, seconds: 1, includeResponse: true, capacity: 1, bodyLimit: 1 << 20)
        let cancelled = try XCTUnwrap(capture.reserve(for: base))
        capture.stage(cancelled, meta, source: data)
        let first = try XCTUnwrap(capture.nextRedaction())
        capture.complete(cancelled, event: 1, response: [:], cancelled: true)
        capture.commit(first, fields: ["body":"late"])
        XCTAssertNil(capture.nextRedaction())
        XCTAssertNotNil(capture.request(1)?["error"])
        XCTAssertNil((capture.details(1)?["request"] as? Row)?["body"])

        let victim = try XCTUnwrap(capture.reserve(for: base))
        capture.stage(victim, meta, source: data)
        capture.complete(victim, event: 2, response: [:])
        let evicted = try XCTUnwrap(capture.nextRedaction())
        let valid = try XCTUnwrap(capture.reserve(for: base))
        capture.commit(evicted, fields: ["body":"late"])
        XCTAssertNil(capture.details(2))
        XCTAssertEqual(capture.evicted, [1,2])
        capture.stage(valid, meta, source: data)
        capture.complete(valid, event: 3, response: [:])
        let expired = try XCTUnwrap(capture.nextRedaction())
        try await Task.sleep(for: .milliseconds(1100))
        capture.commit(expired, fields: ["body":"late"])
        XCTAssertNil(capture.nextRedaction())
        XCTAssertNil(capture.details(3))
    }

    func testStopAndRecaptureInvalidateActiveAndQueuedRedaction() async throws {
        let data = synthetic(5 << 20)
        let url = try XCTUnwrap(URL(string: "https://\(base)/post"))
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = data
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type":"application/json"])
        try beginCapture(["body_limit_kib":5120])
        let start = try XCTUnwrap(inspector.begin(request, deferLargeBody: true))
        inspector.finish(start, status: 200, bytes: Int64(data.count), error: nil, shape: nil, ruleID: nil,
                         response: response, data: data, deferLargeBody: true)
        let trace = try call("trace_read")
        let id = try XCTUnwrap((trace["pending_ids"] as? [Int])?.first)
        XCTAssertTrue(try XCTUnwrap(trace["retained_bytes"] as? Int) >= data.count * 2)
        XCTAssertNotNil(try call("network_details", ["id":id])["error"])
        XCTAssertNotNil(try call("export_curl", ["id":id])["error"])
        XCTAssertNotNil(try call("network_chunk", ["id":id, "offset":0, "side":"request"])["error"])
        _ = try call("curl_capture", ["enabled":false])
        try beginCapture()
        let next = try record(synthetic(1024))
        try await Task.sleep(for: .milliseconds(700))
        let latest = try call("trace_read")
        XCTAssertEqual(latest["pending_ids"] as? [Int], [])
        XCTAssertEqual(latest["details_ids"] as? [Int], [next])
        XCTAssertLessThan(try XCTUnwrap(latest["retained_bytes"] as? Int), 16384)
        XCTAssertNotNil(try call("network_details", ["id":id])["error"])
    }

    func testMockTransferOrderingAbortAndTotalBudget() throws {
        let part = Data("{}".utf8).base64EncodedString()
        let token = UUID().uuidString
        let expected: Row = ["upload_id":token, "chunk":part, "offset":0]
        XCTAssertEqual(try call("mock_upload", expected)["offset"] as? Int, 2)
        XCTAssertNotNil(try call("mock_upload", ["upload_id":token, "chunk":part, "offset":1])["error"])
        _ = try call("mock_upload", ["upload_id":token, "enabled":false, "offset":0])
        let args: Row = ["upload_id":token, "offset":2, "method":"GET", "host":base, "path":"/cancelled", "status":200]
        XCTAssertNotNil(try call("mock_set", args)["error"])
        let sample = body(4 << 20)
        for index in 0..<4 {
            try autoreleasepool {
                let result = try upload(sample, path: "/item-\(index)")
                XCTAssertNil(result["error"])
            }
        }
        let over = try call("mock_set", ["method":"GET", "host":base, "path":"/overflow", "status":200,"body":"{}"])
        XCTAssertTrue(try XCTUnwrap(over["error"] as? String).contains("16 MiB"))
        XCTAssertEqual((try call("trace_read")["mocks"] as? [Row])?.count, 4)
        _ = try call("mock_clear")
        XCTAssertNil(try call("mock_set", ["method":"GET", "host":base, "path":"/overflow", "status":200])["error"])
    }
}

/// Sample the whole XCTest process, including transient Foundation buffers.
/// The agent's retained byte budget is asserted separately.
private final class ResidentSampler: @unchecked Sendable {
    private let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "VolyTests.sampleMemory"))
    private let lock = NSLock()
    private var maximum = ResidentSampler.bytes()

    init() {
        timer.schedule(deadline: .now(), repeating: .milliseconds(3))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let value = Self.bytes()
            lock.withLock { maximum = max(maximum, value) }
        }
        timer.resume()
    }

    deinit { timer.cancel() }

    var peak: UInt64 { lock.withLock { max(maximum, Self.bytes()) } }

    static func allocated() -> Int {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return stats.size_in_use
    }

    static func footprint() -> UInt64 {
        var info = task_vm_info()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.stride)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? info.phys_footprint : 0
    }

    static func bytes() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.stride)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? info.resident_size : 0
    }
}
#endif

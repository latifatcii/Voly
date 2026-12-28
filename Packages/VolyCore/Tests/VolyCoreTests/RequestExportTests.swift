#if os(macOS) || targetEnvironment(simulator)
import Foundation
import XCTest
import VolyProtocol
@testable import VolyAgent

final class RequestExportTests: XCTestCase {
    private let inspector = NetworkInspector()
    private let details = #"{"enabled":true,"host":"shop.test","include_response":true}"#
    private let enable = #"{"enabled":true,"host":"shop.test"}"#

    private func call(_ name: String, _ input: String = "{}") throws -> [String: Any] {
        let result = inspector.handle(name, input)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any])
    }

    private func post(_ url: String = "https://shop.test/12/34/search?tag=a%20b&tag=c&access%5Ftoken=HIDDEN#x") -> URLRequest {
        var r = URLRequest(url: URL(string: url)!)
        r.httpMethod = "POST"
        r.setValue("Bearer HIDDEN", forHTTPHeaderField: "Authorization")
        r.setValue("HIDDEN", forHTTPHeaderField: "X-Api-Key")
        r.setValue("HIDDEN", forHTTPHeaderField: "Cookie")
        r.setValue("preview", forHTTPHeaderField: "X-Example")
        r.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        r.httpBody = Data(#"{"items":[{"name":"O'Brien","password":"HIDDEN"}],"quantity":1}"#.utf8)
        return r
    }

    private func finish(_ start: NetworkInspector.Start) {
        inspector.finish(start, status: 201, bytes: 4, error: nil, shape: nil, ruleID: nil)
    }

    func testExportIsHostBoundRedactedAndNeverInTheTrace() throws {
        finish(try XCTUnwrap(inspector.begin(post())))
        XCTAssertNotNil(try call("export_curl", #"{"id":1}"#)["error"])
        XCTAssertNotNil(try call("curl_capture", #"{"enabled":true,"host":"*.test"}"#)["error"])
        XCTAssertNotNil(try call("curl_capture", #"{"enabled":true,"host":"shop.test","ttl_seconds":301}"#)["error"])
        XCTAssertNil(try call("curl_capture", enable)["error"])
        finish(try XCTUnwrap(inspector.begin(post("https://sub.shop.test/"))))
        finish(try XCTUnwrap(inspector.begin(post())))
        XCTAssertEqual(try call("trace_read")["curl_ids"] as? [Int], [3])
        let trace = inspector.handle("trace_read", "{}")
        for marker in ["HIDDEN", "tag=", "quantity", "preview", "/12/34/"] { XCTAssertFalse(trace.contains(marker)) }
        let exported = try call("export_curl", #"{"id":3}"#)
        XCTAssertEqual(exported["url"] as? String, "https://shop.test/12/34/search?tag=a%20b&tag=c&access%5Ftoken=REDACTED")
        XCTAssertTrue((exported["body"] as? String)?.contains("O'Brien") == true)
        XCTAssertTrue((exported["headers"] as? [String:String])?.values.contains("preview") == true)
        XCTAssertTrue(exported["redacted"] as? Bool == true)
        XCTAssertFalse(String(describing: exported).contains("HIDDEN"))
    }

    func testFormUserInfoAndBodyStreams() throws {
        _ = try call("curl_capture", enable)
        var r = post("https://user:HIDDEN@shop.test/reset/HIDDEN")
        r.httpBody = Data("page=1&auth_token=HIDDEN&color=red+blue".utf8)
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        finish(try XCTUnwrap(inspector.begin(r)))
        let fields = try call("export_curl", #"{"id":1}"#)
        XCTAssertEqual(fields["body"] as? String, "page=1&auth_token=REDACTED&color=red+blue")
        XCTAssertEqual(fields["url"] as? String, "https://shop.test/reset/REDACTED")
        let stream = InputStream(data: Data("private".utf8))
        r.httpBodyStream = stream
        finish(try XCTUnwrap(inspector.begin(r)))
        XCTAssertEqual(stream.streamStatus, .notOpen)
        XCTAssertNotNil(try call("export_curl", #"{"id":2}"#)["error"])
        r.httpBody = Data(repeating: 97, count: 16_385)
        finish(try XCTUnwrap(inspector.begin(r)))
        XCTAssertNotNil(try call("export_curl", #"{"id":3}"#)["error"])
    }

    func testDisableClearPauseAndRearmForgetPendingAndCompletedRequests() throws {
        _ = try call("curl_capture", enable)
        let first = try XCTUnwrap(inspector.begin(post()))
        _ = try call("curl_capture", enable)
        finish(first)
        XCTAssertEqual(try call("trace_read")["curl_ids"] as? [Int], [])
        for _ in 0..<21 { finish(try XCTUnwrap(inspector.begin(post()))) }
        XCTAssertEqual(try call("trace_read")["curl_ids"] as? [Int], Array(3...22))
        _ = try call("trace_clear")
        XCTAssertNil(try call("trace_read")["curl_host"])
        _ = try call("curl_capture", enable)
        finish(try XCTUnwrap(inspector.begin(post())))
        _ = try call("trace_pause", #"{"paused":true}"#)
        XCTAssertNotNil(try call("export_curl", #"{"id":23}"#)["error"])
        _ = try call("trace_pause", #"{"paused":false}"#)
        _ = try call("curl_capture", enable)
        finish(try XCTUnwrap(inspector.begin(post())))
        _ = try call("curl_capture", #"{"enabled":false}"#)
        XCTAssertNotNil(try call("export_curl", #"{"id":24}"#)["error"])
    }

    func testDetailsRequireSeparateOptInAndNeverLeakIntoTraceOrCurl() throws {
        let data = Data(#"{"items":[{"label":"hello","token":"HIDDEN","image":"https://cdn.test/x?X-Amz-Signature=HIDDEN"}],"url":"https://a:HIDDEN@shop.test/path","next":"?api%5Fkey=HIDDEN"}"#.utf8)
        let http = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(post().url), statusCode: 201, httpVersion: nil,
            headerFields: ["Content-Type": "application/problem+json", "X-Page": "page-two",
                           "Set-Cookie": "sid=HIDDEN", "Location": "https://shop.test/?code=HIDDEN",
                           "X-Other": "Bearer HIDDEN"]))
        func capture(_ request: URLRequest) throws {
            let start = try XCTUnwrap(inspector.begin(request))
            inspector.finish(start, status: 201, bytes: Int64(data.count), error: nil, shape: nil,
                             ruleID: nil, response: http, data: data)
        }
        XCTAssertEqual(try call("curl_capture", enable)["details_enabled"] as? Bool, false)
        try capture(post())
        XCTAssertNotNil(try call("network_details", #"{"id":1}"#)["error"])
        XCTAssertEqual(try call("curl_capture", details)["details_enabled"] as? Bool, true)
        try capture(post("https://sub.shop.test/"))
        try capture(post())
        let trace = try call("trace_read")
        XCTAssertEqual(trace["details_ids"] as? [Int], [3])
        XCTAssertEqual(trace["details_enabled"] as? Bool, true)
        XCTAssertNotNil(try call("network_details", #"{"id":2}"#)["error"])
        let result = try call("network_details", #"{"id":3}"#)
        let request = try XCTUnwrap(result["request"] as? [String: Any])
        let response = try XCTUnwrap(result["response"] as? [String: Any])
        XCTAssertEqual(result["id"] as? Int, 3)
        XCTAssertEqual(request["mime"] as? String, "application/json")
        XCTAssertEqual(request["url"] as? String, "https://shop.test/12/34/search?tag=a%20b&tag=c&access%5Ftoken=REDACTED")
        XCTAssertTrue(try XCTUnwrap(request["body"] as? String).contains("O'Brien"))
        XCTAssertEqual(response["status"] as? Int, 201)
        XCTAssertEqual(response["mime"] as? String, "application/problem+json")
        XCTAssertTrue(try XCTUnwrap(response["headers"] as? [String:String]).values.contains("page-two"))
        XCTAssertTrue(try XCTUnwrap(response["body"] as? String).contains("hello"))
        XCTAssertEqual(response["redacted"] as? Bool, true)
        XCTAssertFalse(String(describing: result).contains("HIDDEN"))
        for marker in ["HIDDEN", "hello", "page-two", "X-Page"] {
            XCTAssertFalse(String(describing: trace).contains(marker))
            XCTAssertFalse(inspector.handle("export_curl", #"{"id":3}"#).contains(marker))
        }
    }

    func testCompleteResponseOnlyAndSizeLimitSurvivesWireEncoding() throws {
        _ = try call("curl_capture", details)
        let request = post()
        let http = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200, httpVersion: nil,
                                                 headerFields: ["Content-Type": "text/plain; charset=utf-8"]))
        let data = Data(repeating: 92, count: 256 * 1024)  // Requires escaping in both JSON layers.
        let start = try XCTUnwrap(inspector.begin(request))
        inspector.finish(start, status: 200, bytes: Int64(data.count), error: nil, shape: nil,
                         ruleID: nil, response: http, data: data)
        let payload = inspector.handle("network_details", #"{"id":1}"#)
        let action = DebugAction(name: "network_details", payload: payload)
        let wire = try Framing.encodeEnvelope(Framing.encodeResponse(.debugResult(action), id: 77))
        guard case let .debugResult(decoded) = try Framing.decodeResponse(Framing.decodeEnvelope(wire)) else {
            return XCTFail("Missing network details")
        }
        let result = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(decoded.payload.utf8)) as? [String: Any])
        let body = try XCTUnwrap((result["response"] as? [String: Any])?["body"] as? String)
        XCTAssertEqual(Data(body.utf8), data)
        for (mime, host, bytes, failed) in [
            ("text/plain", "shop.test", data + Data([97]), false),
            ("text/plain", "shop.test", Data([0xff]), false),
            ("text/plain", "shop.test", Data([0x1b, 0x5b, 0x31]), false),
            ("application/octet-stream", "shop.test", Data("raw".utf8), false),
            ("application/json", "shop.test", Data(#"{"unfinished":"#.utf8), false),
            ("application/json", "elsewhere.test", Data("{}".utf8), false),
            ("application/json", "shop.test", Data("{}".utf8), true)
        ] {
            let response = HTTPURLResponse(url: URL(string: "https://\(host)/")!, statusCode: 200, httpVersion: nil,
                                            headerFields: ["Content-Type": mime, "X-Test": "value"])
            let result = RequestExport.response(response, host: "shop.test", data: bytes, status: 200, failed: failed)
            XCTAssertNil(result["body"])
            XCTAssertNotNil(result["omitted"])
            if host != "shop.test" { XCTAssertFalse(String(describing: result).contains("value")) }
        }
    }

    func testShadowedJSONSecretsAndExcessiveHeadersDoNotEscape() throws {
        let response = HTTPURLResponse(url: try XCTUnwrap(post().url), statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json",
                                                      "X-Big": String(repeating: "b", count: 16 * 1024)])
        let data = Data(#"{"item":{"secret":"HIDDEN"},"item":{"label":"visible"}}"#.utf8)
        let result = RequestExport.response(response, host: "shop.test", data: data, status: 200, failed: false)
        XCTAssertFalse(String(describing: result).contains("HIDDEN"))
        XCTAssertNotNil(result["headers_omitted"])
        XCTAssertTrue(try XCTUnwrap(result["headers"] as? [String: String]).isEmpty)
        XCTAssertFalse(HTTPRedaction.sensitiveValue(String(repeating: "token", count: 50_000) + "?x=1"))
    }

    func testResponseFormAndTextUseCredentialFilteringAndCannotBroadenCurl() throws {
        let url = try XCTUnwrap(post().url)
        for (mime, value, expected) in [
            ("application/x-www-form-urlencoded", "page=2&pass%77ord=HIDDEN", "page=2&pass%77ord=REDACTED"),
            ("application/x-www-form-urlencoded", "a=Bearer+HIDDEN&b=2", "a=REDACTED&b=2"),
            ("text/plain", "https://shop.test/verify/HIDDEN", "REDACTED"),
            ("text/plain", "https://shop.test/sign?token%253DHIDDEN", "REDACTED"),
            ("text/plain", "hello world", "hello world"),
            ("text/plain", "Authorization: Bearer HIDDEN", "REDACTED"),
            ("text/plain", "url?access_token=HIDDEN", "REDACTED")
        ] {
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": mime])
            let result = RequestExport.response(response, host: "shop.test", data: Data(value.utf8), status: 200, failed: false)
            XCTAssertEqual(result["body"] as? String, expected)
        }
        var request = post()
        request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("preview".utf8)
        _ = try call("curl_capture", details)
        finish(try XCTUnwrap(inspector.begin(request)))
        let result = try call("network_details", #"{"id":1}"#)
        XCTAssertEqual((result["request"] as? [String: Any])?["body"] as? String, "preview")
        XCTAssertNotNil(try call("export_curl", #"{"id":1}"#)["error"])
    }

    func testDetailTicketsInvalidatedByRearmingDisableClearPauseAndEviction() throws {
        _ = try call("curl_capture", details)
        let pending = try XCTUnwrap(inspector.begin(post()))
        _ = try call("curl_capture", details)
        finish(pending)
        XCTAssertEqual(try call("trace_read")["details_ids"] as? [Int], [])
        for _ in 0..<65 { finish(try XCTUnwrap(inspector.begin(post()))) }
        XCTAssertEqual(try call("trace_read")["details_ids"] as? [Int], Array(3...66))
        XCTAssertNotNil(try call("network_details", #"{"id":2}"#)["error"])
        for (name, args) in [("curl_capture", #"{"enabled":false}"#), ("trace_clear", "{}"), ("trace_pause", #"{"paused":true}"#)] {
            _ = try call("curl_capture", details)
            finish(try XCTUnwrap(inspector.begin(post())))
            let id = try XCTUnwrap((try call("trace_read")["details_ids"] as? [Int])?.first)
            _ = try call(name, args)
            XCTAssertEqual(try call("trace_read")["details_enabled"] as? Bool, false)
            XCTAssertNotNil(try call("network_details", #"{"id":\#(id)}"#)["error"])
        }
    }

    func testDelegateChunksSanitizedOnlyWhenCompleteAndDiscardedOnScopeChanges() throws {
        let http = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(post().url), statusCode: 200, httpVersion: nil,
                                                 headerFields: ["Content-Type": "application/json"]))
        let other = HTTPURLResponse(url: URL(string: "https://elsewhere.test/")!, statusCode: 200, httpVersion: nil,
                                    headerFields: ["Content-Type": "application/json"])
        _ = try call("curl_capture", details)
        for id in 1...5 {
            let start = try XCTUnwrap(inspector.begin(post()))
            let ticket = try XCTUnwrap(start.ticket)
            inspector.receive(Data(#"{"token":"HID"#.utf8) as NSData, response: id == 2 ? other : http, ticket: ticket)
            XCTAssertNotNil(try call("network_details", #"{"id":\#(id)}"#)["error"])
            if id == 3 { inspector.receive(Data(repeating: 32, count: 1024 * 1024) as NSData, response: http, ticket: ticket) }
            if id == 5 {
                _ = try call("curl_capture", details)
                XCTAssertFalse(inspector.acceptsDelegateData(ticket))
            }
            inspector.receive(Data(#"DEN","show":"visible"}"#.utf8) as NSData, response: http, ticket: ticket)
            inspector.finish(start, status: 200, bytes: 35, error: id == 4 ? -999 : nil, shape: nil,
                             ruleID: nil, response: http)
            let result = try call("network_details", #"{"id":\#(id)}"#)
            if id == 5 {
                XCTAssertNotNil(result["error"])
                continue
            }
            let response = try XCTUnwrap(result["response"] as? [String: Any])
            XCTAssertFalse(String(describing: response).contains("HIDDEN"))
            if id == 1 {
                XCTAssertTrue(try XCTUnwrap(response["body"] as? String).contains("visible"))
            } else {
                XCTAssertNil(response["body"])
                XCTAssertNotNil(response["omitted"])
            }
        }
    }

    func testExpiryDiscardsRequestsEvenWhenNoFurtherTrafficArrives() throws {
        _ = try call("curl_capture", #"{"enabled":true,"host":"shop.test","ttl_seconds":1,"include_response":true}"#)
        finish(try XCTUnwrap(inspector.begin(post())))
        Thread.sleep(forTimeInterval: 1.1)
        XCTAssertEqual(try call("trace_read")["details_enabled"] as? Bool, false)
        XCTAssertNotNil(try call("network_details", #"{"id":1}"#)["error"])
        XCTAssertNil(try call("trace_read")["curl_host"])
        XCTAssertNotNil(try call("export_curl", #"{"id":1}"#)["error"])
    }
}
#endif

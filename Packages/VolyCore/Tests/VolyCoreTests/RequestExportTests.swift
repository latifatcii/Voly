#if os(macOS) || targetEnvironment(simulator)
import Foundation
import XCTest
@testable import VolyAgent

final class RequestExportTests: XCTestCase {
    private let inspector = NetworkInspector()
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

    func testExpiryDiscardsRequestsEvenWhenNoFurtherTrafficArrives() throws {
        _ = try call("curl_capture", #"{"enabled":true,"host":"shop.test","ttl_seconds":1}"#)
        finish(try XCTUnwrap(inspector.begin(post())))
        Thread.sleep(forTimeInterval: 1.1)
        XCTAssertNil(try call("trace_read")["curl_host"])
        XCTAssertNotNil(try call("export_curl", #"{"id":1}"#)["error"])
    }
}
#endif

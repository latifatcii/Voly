#if os(macOS) || targetEnvironment(simulator)
import Foundation
import XCTest
@testable import VolyAgent

final class NetworkFilterMetadataTests: XCTestCase, @unchecked Sendable {
    private let inspector = NetworkInspector(capacity: 1)
    private let url = URL(string: "https://shop.test/orders.json?private=HIDDEN")!

    private func event(_ request: URLRequest, upload: Bool = false, responseType: String? = nil) throws -> [String: Any] {
        let start = try XCTUnwrap(inspector.begin(request, upload: upload))
        var headers = ["X-Never-Record": "HIDDEN"]
        headers["Content-Type"] = responseType
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)
        // A JSON-looking body and URL must not influence category selection.
        let payload = Data(#"{"private":"HIDDEN"}"#.utf8)
        inspector.finish(start, status: 200, bytes: Int64(payload.count), error: nil, shape: nil,
                         ruleID: nil, response: response, data: payload)
        let raw = inspector.handle("trace_read", "{}")
        XCTAssertFalse(raw.contains("HIDDEN"))
        XCTAssertFalse(raw.contains("X-Never-Record"))
        let trace = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        XCTAssertEqual(trace["details_enabled"] as? Bool, false)
        XCTAssertEqual(trace["details_ids"] as? [Int], [])
        return try XCTUnwrap((trace["events"] as? [[String: Any]])?.first)
    }

    func testOnlyFixedKindsAppearWithoutCapture() throws {
        let cases: [(String, String)] = [
            ("application/json", "json"), ("text/json", "json"), ("Application/vnd.HIDDEN+JSON", "json"),
            ("application/x-www-form-urlencoded", "form"), ("multipart/form-data; boundary=HIDDEN", "form"),
            ("text/html", "html"), ("application/xhtml+xml", "html"),
            ("application/xml", "xml"), ("text/xml", "xml"), ("application/HIDDEN+xml", "xml"),
            ("text/javascript", "js"), ("application/x-javascript", "js"), ("application/ecmascript", "js"),
            ("text/css", "css"), ("text/plain", "text"), ("text/csv", "text"),
            ("audio/aac", "media"), ("video/HIDDEN", "media"), ("image/svg+xml", "media"),
            ("application/x-HIDDEN", "other"), ("application/octet-stream", "other")
        ]
        for (type, kind) in cases {
            var request = URLRequest(url: url)
            request.setValue(type + "; charset=UTF-8", forHTTPHeaderField: "content-type")
            request.setValue("HIDDEN", forHTTPHeaderField: "X-Never-Record")
            let row = try event(request, responseType: type + "; charset=UTF-8")
            XCTAssertEqual(row["request_kind"] as? String, kind, type)
            XCTAssertEqual(row["response_kind"] as? String, kind, type)
            XCTAssertFalse(String(describing: row).contains(type))
        }
    }

    func testOriginalInlineByteCountIsIndependentOfHeadersAndBodyFormat() throws {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = Data("HIDDEN 🧪".utf8)
        request.setValue("999", forHTTPHeaderField: "Content-Length")
        let noMIME = try event(request)
        XCTAssertEqual(noMIME["request_bytes"] as? Int, "HIDDEN 🧪".utf8.count)
        XCTAssertNil(noMIME["request_kind"])
        XCTAssertNil(noMIME["response_kind"])
        request.httpBody = Data(repeating: 0xff, count: 65_537)
        request.setValue("image/png", forHTTPHeaderField: "Content-Type")
        let binary = try event(request, responseType: "application/problem+json")
        XCTAssertEqual(binary["request_bytes"] as? Int, 65_537)
        XCTAssertEqual(binary["request_kind"] as? String, "media")
        XCTAssertEqual(binary["response_kind"] as? String, "json")
    }

    func testEmptyPayloadIsDistinctFromUnknownStreamOrExternalUpload() throws {
        var request = URLRequest(url: url)
        XCTAssertEqual(try event(request)["request_bytes"] as? Int, 0)
        request.httpMethod = "POST"
        request.setValue("0", forHTTPHeaderField: "Content-Length")
        XCTAssertEqual(try event(request)["request_bytes"] as? Int, 0)
        XCTAssertNil(try event(request, upload: true)["request_bytes"])
        request.setValue("8123", forHTTPHeaderField: "Content-Length")
        XCTAssertNil(try event(request)["request_bytes"])
        request.setValue(nil, forHTTPHeaderField: "Content-Length")
        request.setValue("chunked", forHTTPHeaderField: "Transfer-Encoding")
        XCTAssertNil(try event(request)["request_bytes"])
        request.setValue(nil, forHTTPHeaderField: "Transfer-Encoding")
        let stream = InputStream(data: Data("HIDDEN".utf8))
        request.httpBodyStream = stream
        request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
        let streamed = try event(request)
        XCTAssertNil(streamed["request_bytes"])
        XCTAssertEqual(streamed["request_kind"] as? String, "text")
        XCTAssertEqual(stream.streamStatus, .notOpen)
    }

    func testURLSessionReportsOriginalInlineBodyWithoutDetailCapture() async throws {
        NetworkTransport.install()
        let shared = NetworkInspector.shared
        _ = shared.handle("trace_clear", "{}")
        defer {
            _ = shared.handle("mock_clear", #"{"rule_id":"metadata"}"#)
            _ = shared.handle("trace_clear", "{}")
        }
        let rule = #"{"method":"POST","host":"127.0.0.1","path":"/filter-test","status":201,"rule_id":"metadata","response_headers":{"Content-Type":"application/vnd.HIDDEN+json"}}"#
        _ = shared.handle("mock_set", rule)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:1/filter-test")!)
        let body = Data("field=HIDDEN".utf8)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let (_, response) = try await session.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 201)
        let raw = shared.handle("trace_read", "{}")
        XCTAssertFalse(raw.contains("HIDDEN"))
        let trace = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        XCTAssertEqual(trace["details_enabled"] as? Bool, false)
        let events = try XCTUnwrap(trace["events"] as? [[String: Any]])
        XCTAssertEqual(events.count, 1)
        let row = try XCTUnwrap(events.first)
        XCTAssertEqual(row["request_bytes"] as? Int, body.count)
        XCTAssertEqual(row["request_kind"] as? String, "form")
        XCTAssertEqual(row["response_kind"] as? String, "json")
    }
}
#endif

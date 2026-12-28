import Foundation
import VolyProtocol
import XCTest
@testable import VolyHost

final class NetworkJSONEditTests: XCTestCase {
    func testOnlyTheSelectedUTF8ValueChanges() throws {
        let prefix = #" { "id":18446744073709551615, "cost":1.000000000000000000000000001, "exp":1.1000e-10,"#
            + "\r\n\t" + #""title":"\u0130zmir\/İğdır", "auth":"REDACTED", "items": [ null, { "city" : "#
        let suffix = #"  , "note":"quoted \"city\" : [1,2] } \\" } ] }"# + " \n"
        let body = prefix + #""old""# + suffix
        let edited = try NetworkArchive.replacing(body, path: "$.items[1].city", with: "Çığ / Türkçe")
        XCTAssertEqual(Data(edited.utf8), Data((prefix + #""Çığ / Türkçe""# + suffix).utf8))
        XCTAssertEqual(try NetworkArchive.select(edited, path: "$.items[1].city"), "Çığ / Türkçe")
    }

    func testEscapedKeysAndStringsWithSyntaxInside() throws {
        let source = #"{"irrelevant":["\"\\]}",{"key":[]}],"\u0069tems":[{"\u015Fehir":"eski"}],"itemsOther":false}"#
        let updated = try NetworkArchive.replacing(source, path: "$.items[0].şehir", with: "İzmir \"\\\n]")
        XCTAssertEqual(try NetworkArchive.select(updated, path: "$.items[0].şehir"), "İzmir \"\\\n]")
        XCTAssertTrue(updated.hasPrefix(#"{"irrelevant":["\"\\]}",{"key":[]}],"\u0069tems":[{"\u015Fehir":"#))
        XCTAssertTrue(updated.hasSuffix(#"}],"itemsOther":false}"#))
    }

    func testObjectsArraysFragmentsAndRootWhitespace() throws {
        let base = #"[null, [1, 2], {"items": [100, -3.2e+2]}, false]"#
        let first = try NetworkArchive.replacing(base, path: "$[1]", with: ["list": [true, .null]])
        XCTAssertEqual(first, #"[null, {"list":[true,null]}, {"items": [100, -3.2e+2]}, false]"#)
        let second = try NetworkArchive.replacing(first, path: "$[2].items[1]", with: ["x", 1, false])
        XCTAssertEqual(second, #"[null, {"list":[true,null]}, {"items": [100, ["x",1,false]]}, false]"#)
        let last = try NetworkArchive.replacing(second, path: "$[1]", with: .null)
        XCTAssertEqual(try NetworkArchive.select(last, path: "$[1]"), .null)
        XCTAssertEqual(try NetworkArchive.replacing(" \ttrue\r\n", path: "$", with: 2), " \t2\r\n")
    }

    func testAmbiguousPathsRejectDuplicateAndEscapedAncestorKeys() {
        for body in [
            #"{"obj":{"x":1,"x":2}}"#,
            #"{"obj":{"x":1,"\u0078":2}}"#,
            #"{"obj":{"x":1},"obj":{}}"#,
            #"{"obj":{"x":1},"o\u0062j":{"x":1}}"#
        ] {
            XCTAssertThrowsError(try NetworkArchive.replacing(body, path: "$.obj.x", with: 3))
            XCTAssertThrowsError(try NetworkArchive.select(body, path: "$.obj.x"))
        }
    }

    func testInvalidSourceMissingKeyIndexAndInvalidReplacementFailClosed() {
        for body in ["", " ", #"{"k":"unfinished}"#, #"{"k":0,"x":}"#, #"{"k":0}0"#,
                     #"{"k":1,}"#, #"{"k":0,"x":[1,]}"#, #"{"k":1,"x":"\q"}"#] {
            XCTAssertThrowsError(try NetworkArchive.replacing(body, path: "$.k", with: 0))
        }
        let valid = #"{"list":[0]}"#
        for path in ["", "$.", "$.missing", "$[0]", "$.list[9]", "$.list[-1]", "$.list[+0]", "$.list[0].x"] {
            XCTAssertThrowsError(try NetworkArchive.replacing(valid, path: path, with: false))
        }
        XCTAssertThrowsError(try NetworkArchive.replacing(valid, path: "$", with: .double(.infinity)))
    }

    func testOnlyTheSanitizedCaptureFeedsTheMock() throws {
        let url = try XCTUnwrap(URL(string: "https://archive.test/test"))
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                    headerFields: ["Content-Type": "application/json"]))
        let source = Data(#"{"token":"synthetic-value","items":[{"title":"eski"}]}"#.utf8)
        let capture = HTTPRedaction.response(response, host: "archive.test", data: source, status: 200, failed: false)
        let sanitized = try XCTUnwrap(capture["body"] as? String)
        let edited = try NetworkArchive.replacing(sanitized, path: "$.items[0].title", with: "yeni")
        let rule = try MCPToolbox.validatedRule(Arguments(["method": "GET", "host": "archive.test",
                                                         "path": "/test", "status": 200, "body": .string(edited)]))
        let mock = try XCTUnwrap(rule["body"]?.stringValue)
        XCTAssertEqual(mock, sanitized.replacingOccurrences(of: "eski", with: "yeni"))
        XCTAssertEqual(try NetworkArchive.select(mock, path: "$.token"), "REDACTED")
        XCTAssertFalse(mock.contains("synthetic-value"))
    }

    func testBodyLimitIsMeasuredInBytesAfterEditing() throws {
        let prefix = #"{"pad":""#
        let suffix = #"","son":"İ"}"#
        let limit = HTTPRedaction.maxBody
        let body = prefix + String(repeating: "a", count: limit - prefix.utf8.count - suffix.utf8.count) + suffix
        XCTAssertEqual(body.utf8.count, limit)
        let exact = try NetworkArchive.replacing(body, path: "$.son", with: "ğ")
        XCTAssertEqual(exact.utf8.count, limit)
        XCTAssertEqual(try NetworkArchive.select(exact, path: "$.son"), "ğ")
        XCTAssertEqual(try NetworkArchive.replacing(body, path: "$.son", with: "a").utf8.count, limit - 1)
        XCTAssertThrowsError(try NetworkArchive.replacing(body, path: "$.son", with: "ğx"))
        XCTAssertThrowsError(try NetworkArchive.replacing(body + " ", path: "$.son", with: "a"))
    }
}

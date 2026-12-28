import Foundation
import XCTest
@testable import VolyHost

final class NetworkFilterEngineTests: XCTestCase {
    private let event: JSONValue = [
        "id": 8, "method": "POST", "scheme": "https", "host": "shop.example", "path": "/v1/:id",
        "duration_ms": 1500, "bytes": 1536, "status": 503, "mocked": true, "marked": true,
        "note": "Retry needed", "color": "orange"
    ]

    private let exchange: JSONValue = [
        "id": 8, "request": [
            "method": "POST", "url": "https://shop.example/v1/23?tag=one&tag=two+words",
            "query": [["name":"tag","value":"one"], ["name":"tag","value":"two words"]],
            "headers": ["X-Shop":"north", "Accept":"text/plain"],
            "operation_name": "ListProducts",
            "mime": "application/json", "body": "ç☕"
        ],
        "response": [
            "status": 503, "headers": ["Content-Type":"application/problem+json; charset=UTF-8", "Retry-After":"45"],
            "body": "{\"title\":\"Try AGAIN\",\"items\":[\"red\",\"green\"]}"
        ]
    ]

    private func matches(_ field: NetworkField, _ op: NetworkOperator, _ value: String,
                         sensitive: Bool = false) throws -> Bool {
        let rule = NetworkFilterRule(field: field, op: op, value: value, caseSensitive: sensitive)
        return try NetworkFilterEngine(.init(rules: [rule])).matches(event, exchange: exchange)
    }

    func testQuickGroupsAreIndependentAndRulesCanMatchAnyOrAll() throws {
        var filter = NetworkFilter(query: "host:shop -status:2xx", schemes: ["https"], methods: ["GET","POST"],
            statuses: [4,5], types: ["graphql","xml"], flags: ["marked","mocked","failed","slow"],
            rules: [.init(field: .requestHeaders, value: "x-shop: NORTH"),
                    .init(field: .responseBody, value: "missing")])
        XCTAssertFalse(try NetworkFilterEngine(filter).matches(event, exchange: exchange))
        filter.matchAny = true
        XCTAssertTrue(try NetworkFilterEngine(filter).matches(event, exchange: exchange))
        filter.statuses = [4]
        XCTAssertFalse(try NetworkFilterEngine(filter).matches(event, exchange: exchange))
        filter.statuses = []
        filter.rules = [.init(field: .host, op: .regex, value: "(", enabled: false)]
        XCTAssertTrue(try NetworkFilterEngine(filter).matches(event, exchange: exchange))
        filter.types = ["text"]
        XCTAssertFalse(try NetworkFilterEngine(filter).matches(event, exchange: exchange))
    }

    func testUnitsAndNumericValidation() throws {
        XCTAssertTrue(try matches(.duration, .greaterOrEqual, "1.5 s"))
        XCTAssertTrue(try matches(.duration, .less, "1501ms"))
        XCTAssertTrue(try matches(.responseSize, .lessOrEqual, "1.5KB"))
        XCTAssertTrue(try matches(.responseSize, .greater, "1024 B"))
        XCTAssertTrue(try matches(.responseSize, .less, "0.1 MiB"))
        XCTAssertTrue(try matches(.requestSize, .equals, "5"))
        XCTAssertTrue(try matches(.port, .equals, "443"))
        XCTAssertTrue(try matches(.status, .notEquals, "504"))
        XCTAssertTrue(try matches(.id, .equals, "8"))
        for bad in ["-1", "1sec", "NaN", ".5.5", "1e500", "12 ms kb", "1KB"] {
            XCTAssertThrowsError(try matches(.duration, .greater, bad))
        }
        XCTAssertThrowsError(try matches(.id, .equals, "1.2"))
        XCTAssertThrowsError(try matches(.status, .contains, "200"))
        XCTAssertThrowsError(try matches(.host, .greater, "1"))
    }

    func testCapturedPathQueryHeadersAndMetadata() throws {
        XCTAssertEqual(NetworkSearchEngine.url(event, exchange: nil), "https://shop.example/v1/:id")
        XCTAssertEqual(NetworkSearchEngine.url(["scheme":"http","port":5000,"host":"local","path":"/"], exchange:nil),
                       "http://local:5000/")
        XCTAssertTrue(try matches(.path, .equals, "/v1/23"))
        XCTAssertTrue(try matches(.url, .endsWith, "two+words"))
        XCTAssertTrue(try matches(.host, .startsWith, "SHOP"))
        XCTAssertFalse(try matches(.host, .startsWith, "SHOP", sensitive: true))
        XCTAssertTrue(try matches(.query, .equals, "tag=two words"))
        XCTAssertTrue(try matches(.query, .contains, "one&tag=two+words"))
        XCTAssertTrue(try matches(.operation, .equals, "ListProducts"))
        XCTAssertTrue(try matches(.note, .notContains, "checkout"))
        XCTAssertTrue(try matches(.color, .equals, "ORANGE"))
        XCTAssertTrue(try matches(.responseHeaders, .equals, "retry-after: 45"))
        XCTAssertFalse(try matches(.responseHeaders, .notContains, "retry"))
        XCTAssertTrue(try matches(.requestHeaders, .notEquals, "south"))
        XCTAssertTrue(try matches(.requestBody, .contains, "☕"))
        XCTAssertTrue(try matches(.responseBody, .contains, #""items":["red","green"]"#))
        XCTAssertTrue(try matches(.responseType, .equals, "application/problem+json"))
    }

    func testMissingOrExpiredDataNeverSatisfiesNegation() throws {
        for field in [NetworkField.requestBody, .query, .responseHeaders, .responseBody, .operation, .requestType] {
            let engine = try NetworkFilterEngine(.init(rules:[.init(field:field, op:.notContains, value:"page")]))
            XCTAssertFalse(engine.matches(event))
            XCTAssertFalse(engine.matches(event, exchange:["id":9,"request":["body":"other"]]))
            XCTAssertFalse(engine.matches(event, exchange:["request":["omitted":"streamed"],"response":["pending":true]]))
        }
        let headers = try NetworkFilterEngine(.init(rules:[.init(field:.responseHeaders, op:.notContains, value:"page")]))
        XCTAssertFalse(headers.matches(event, exchange:["response":["headers":[:],"headers_omitted":"oversized"]]))
        XCTAssertFalse(headers.matches(event, exchange:["response":["headers":[:],"omitted":"Headers unavailable"]]))
        let size = try NetworkFilterEngine(.init(rules:[.init(field:.requestSize, op:.less, value:"1kb")]))
        XCTAssertFalse(size.matches(event, exchange:["request":["omitted":"streamed"]]))
        XCTAssertTrue(size.matches(event, exchange:["request":["method":"GET"]]))
    }

    func testTypesAreMatchedAcrossEitherMessage() throws {
        for (mime, expected) in [
            ("application/vnd.api+json","json"), ("multipart/form-data","form"), ("application/atom+xml","xml"),
            ("text/html","html"), ("application/javascript","js"), ("text/css","css"), ("video/mp4","media"),
            ("application/pdf","other"), ("text/plain","text"), ("application/graphql","graphql")
        ] {
            let engine = try NetworkFilterEngine(.init(types:[expected]))
            XCTAssertTrue(engine.matches(event,exchange:["response":["mime":.string(mime)]]), mime)
            XCTAssertTrue(engine.matches(event,exchange:["request":["mime":.string(mime)]]), mime)
            XCTAssertFalse(engine.matches(event))
        }
        XCTAssertTrue(try NetworkFilterEngine(.init(types:["graphql"])).matches(["path":"/graphql"]))
        XCTAssertTrue(try NetworkFilterEngine(.init(types:["json"])).matches(["shape":"{}"]))
        XCTAssertTrue(try NetworkFilterEngine(.init(types:["json"])).matches(event,exchange:["response":["body":"[]"]]))
        XCTAssertTrue(try NetworkFilterEngine(.init(types:["media"])).matches(event,exchange:["response":["mime":"image/svg+xml"]]))
    }

    func testWildcardsEscapePunctuationAndNegativePatternsInvertAllPairs() throws {
        XCTAssertTrue(try matches(.host, .wildcard, "sh?p.*"))
        XCTAssertFalse(try matches(.host, .wildcard, "op.*"))
        XCTAssertFalse(try matches(.host, .wildcard, "shop+*"))
        XCTAssertTrue(try matches(.requestHeaders, .notWildcard, "north*west"))
        XCTAssertFalse(try matches(.requestHeaders, .notWildcard, "x-*"))
        XCTAssertTrue(try matches(.path, .regex, #"^/v\d+/\d{2}$"#))
        XCTAssertFalse(try matches(.query, .notRegex, "^two words$"))
        XCTAssertTrue(try matches(.responseBody, .regex, #"\btry\s+again\b"#))
        XCTAssertThrowsError(try matches(.query, .regex, "["))
        for unsafe in ["(a+)+$", "(.*)*", "(a|aa)+$", #"(\d+)\1"#] {
            XCTAssertThrowsError(try NetworkSearchEngine(.init(text:unsafe, mode:.regex)))
        }
    }

    func testTimeoutFailsClosedEvenForNegativeRegex() throws {
        let long = String(repeating: "a", count: 256 * 1024)
        let rule = NetworkFilterRule(field:.responseBody, op:.notRegex, value:"a.*a.*z")
        let engine = try NetworkFilterEngine(.init(rules:[rule]))
        XCTAssertFalse(engine.matches(event, exchange:["response":["body":.string(long)]]))
        XCTAssertTrue(engine.timedOut)
        XCTAssertFalse(engine.matches(event, exchange:["response":["body":"no match"]]))
        let find = try NetworkSearchEngine(.init(text:"a.*a.*z", fields:[.responseBody], mode:.regex))
        XCTAssertTrue(find.hits(event, exchange:["response":["body":.string(long)]], limit:20).isEmpty)
        XCTAssertTrue(find.timedOut)
    }

    func testSearchUTF16OffsetsAndSnippetBoundsOnRawBody() throws {
        let lead = String(repeating:"👩🏽‍💻\r\n", count:13)
        let raw = lead + #"{"name":"İzmir 🔥","notes":"İzmir"}"# + String(repeating:"🖼", count:50)
        let search = try NetworkSearchEngine(.init(text: "İzmir", fields:[.responseBody]))
        let message: JSONValue = ["response":["body":.string(raw)]]
        let hits = search.hits(event, exchange:message, limit:20)
        XCTAssertEqual(hits.count,2)
        for hit in hits {
            XCTAssertEqual(hit.eventID,8)
            XCTAssertEqual(hit.field,.responseBody)
            XCTAssertNil(hit.index)
            XCTAssertEqual((raw as NSString).substring(with:hit.range),"İzmir")
            XCTAssertEqual((hit.snippet as NSString).substring(with:hit.snippetRange),"İzmir")
            XCTAssertLessThan(hit.snippet.utf16.count,170)
            XCTAssertFalse(hit.snippet.contains("�"))
        }
        XCTAssertEqual(search.hits(event, exchange:message, limit:1).count,1)
        XCTAssertTrue(search.hits(event, exchange:message, limit:0).isEmpty)
        XCTAssertTrue(search.hits(event, exchange:nil, limit:10).isEmpty)
    }

    func testSearchNavigatesDuplicateQueryItemsAndSortedHeaderNamesAndValues() throws {
        let query = try NetworkSearchEngine(.init(text:"tag", fields:[.query]))
        let tags = query.hits(event, exchange:exchange, limit:10)
        XCTAssertEqual(tags.map(\.index),[0,1])
        XCTAssertEqual(tags.map(\.isName),[true,true])
        let words = try NetworkSearchEngine(.init(text:"two",fields:[.query]))
        let value = try XCTUnwrap(words.hits(event, exchange:exchange, limit:1).first)
        XCTAssertEqual(value.index,1)
        XCTAssertFalse(value.isName)
        let headers = try NetworkSearchEngine(.init(text:"shop|north|45",fields:[.requestHeaders,.responseHeaders],mode:.regex))
        let hits = headers.hits(event, exchange:exchange, limit:10)
        XCTAssertEqual(hits.map(\.index),[1,1,1])
        XCTAssertEqual(hits.map(\.isName),[true,false,false])
        XCTAssertEqual(hits.map(\.field),[.requestHeaders,.requestHeaders,.responseHeaders])
        XCTAssertEqual(hits.first?.range,NSRange(location:2,length:4))
        let operation = try NetworkSearchEngine(.init(text:"ListP*cts",fields:[.operation], mode:.wildcard))
        XCTAssertEqual(operation.hits(event,exchange:exchange,limit:10).first?.field,.operation)
        let get: JSONValue = ["request":["method":"GET","url":"https://shop.example/?operationName=ListProducts"]]
        XCTAssertEqual(operation.hits(event,exchange:get,limit:10).first?.field,.operation)
    }

    func testSearchModesAndWordEdges() throws {
        let raw = "xCAT cat_ cat! ☕ cat123 猫cat わ CAT"
        let data: JSONValue = ["request":["body":.string(raw)]]
        let words = try NetworkSearchEngine(.init(text:"cat", fields:[.requestBody], wholeWord:true))
        XCTAssertEqual(words.hits(event,exchange:data,limit:20).count,2)
        let exact = try NetworkSearchEngine(.init(text:"cat", fields:[.requestBody], caseSensitive:true, wholeWord:true))
        XCTAssertEqual(exact.hits(event,exchange:data,limit:20).count,1)
        let literal = try NetworkSearchEngine(.init(text:".", fields:[.requestBody]))
        XCTAssertTrue(literal.hits(event,exchange:data,limit:20).isEmpty)
        let masked = try NetworkSearchEngine(.init(text:"shop"))
        XCTAssertEqual(masked.hits(event,exchange:nil,limit:20).map(\.field),[.url])
        XCTAssertThrowsError(try NetworkSearchEngine(.init(text:"")))
        XCTAssertThrowsError(try NetworkSearchEngine(.init(text:"cat",fields:[.duration])))
        XCTAssertThrowsError(try NetworkSearchEngine(.init(text:"cat",mode:.notContains)))
    }

    func testSimplePatternsReachLastFieldOfFiveMiBJSON() throws {
        let prefix = #"{"başlık":"İstanbul 🚲","padding":""#
        let suffix = #"","last":"item-42"}"#
        let raw = prefix + String(repeating: "x", count: 5 * 1024 * 1024 - prefix.utf8.count - suffix.utf8.count) + suffix
        let data: JSONValue = ["response":["body":.string(raw)]]
        let expected = (raw as NSString).range(of: "item-42", options: .backwards)
        for search in [
            NetworkSearch(text: "ITEM-42", fields: [.responseBody], wholeWord: true),
            NetworkSearch(text: #"item-\d+"#, fields: [.responseBody], mode: .regex),
            NetworkSearch(text: "*item-??*", fields: [.responseBody], mode: .wildcard)
        ] {
            let engine = try NetworkSearchEngine(search)
            let hits = engine.hits(event, exchange: data, limit: 10)
            XCTAssertFalse(engine.timedOut, search.text)
            XCTAssertEqual(hits.map(\.range), [expected], search.text)
        }
    }

    func testSearchCanReachTheEndOfTheCaptureBudget() throws {
        let raw = String(repeating: "x", count: 256 * 1024 - 8) + " item-42"
        let data: JSONValue = ["response":["body":.string(raw)]]
        for options in [
            NetworkSearch(text:"ITEM-42", fields:[.responseBody]),
            NetworkSearch(text:"ITEM-42", fields:[.responseBody], wholeWord:true),
            NetworkSearch(text:#"item-\d+"#, fields:[.responseBody], mode:.regex),
            NetworkSearch(text:"*item-??*", fields:[.responseBody], mode:.wildcard)
        ] {
            let engine = try NetworkSearchEngine(options)
            let hits = engine.hits(event,exchange:data,limit:100)
            XCTAssertFalse(engine.timedOut,options.text)
            XCTAssertEqual(hits.first?.range, NSRange(location:raw.utf16.count - 7,length:7),options.text)
        }
    }
}

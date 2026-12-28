import Foundation
import VolyProtocol
import XCTest
@testable import VolyHost

final class NetworkScaleTests: XCTestCase {
    private func sample(_ size: Int) -> String {
        let prefix = #"{"city":"Iğdır","secret":"REDACTED","pad":""#
        let suffix = #"","items":[{"last":"eşsiz-İ"}]}"#
        return prefix + String(repeating:"x",count:size-prefix.utf8.count-suffix.utf8.count) + suffix
    }

    func testSizesThroughSearchJSONPathEditDraftAndHAR() throws {
        let limit = HTTPRedaction.maxBody
        let sizes = [1024,16384,16385,32768,32769,65536,131072,246212,262144,262145,300270,524288,
                     1048575,1048576,1048577,limit-1,limit,limit+1]
        let matcher = try NetworkSearchEngine(NetworkSearch(text:"eşsiz-İ",fields:[.requestBody,.responseBody]))
        for size in sizes {
            try autoreleasepool {
                let text = sample(size)
                let row: JSONValue = ["id":1, "method":"POST","request_bytes":.int(Int64(size)), "bytes":.int(Int64(size))]
                let request: JSONValue = ["method":"POST","url":"http://127.0.0.1/fixture","body":.string(text)]
                let detail: JSONValue = ["request":request,"response":["body":.string(text)]]
                let rule: JSONValue = ["method":"POST","host":"fixture.test","path":"/fixture","status":200,"body":.string(text)]
                guard size <= limit else {
                    XCTAssertThrowsError(try NetworkReplay.draft(request,args:Arguments([:])))
                    XCTAssertThrowsError(try MCPToolbox.validatedRule(Arguments(rule)))
                    return
                }
                let hits = matcher.hits(row,exchange:detail,limit:10)
                XCTAssertEqual(hits.count,2,"size \(size)")
                for hit in hits {
                    XCTAssertEqual((text as NSString).substring(with:hit.range),"eşsiz-İ")
                }
                let draft = try NetworkReplay.draft(request,args:Arguments([:]))
                XCTAssertEqual(draft["body"]?.stringValue?.utf8.count,size)
                XCTAssertEqual(try MCPToolbox.validatedRule(Arguments(rule))["body"]?.stringValue?.utf8.count,size)
                let archive = try JSONValue.parse(NetworkArchive.har([row],details:[1:detail]).encoded())
                let entry = try XCTUnwrap(archive["log"]?["entries"]?.arrayValue?.first)
                XCTAssertEqual(entry["request"]?["postData"]?["text"],.string(text))
                let content = try XCTUnwrap(entry["response"]?["content"]?["text"]?.stringValue)
                XCTAssertEqual(content.utf8.count,size)
                XCTAssertEqual(try NetworkArchive.select(content,path:"$.items[0].last"),"eşsiz-İ")
                let edited = try NetworkArchive.replacing(content,path:"$.items[0].last",with:"başka")
                XCTAssertEqual(try NetworkArchive.select(edited,path:"$.items[0].last"),"başka")
                XCTAssertEqual(try NetworkArchive.select(edited,path:"$.city"),"Iğdır")
            }
        }
    }

    func testHAROriginalUnknownEmptyFormMultibyteAndSummarySafety() throws {
        let samples: [(String, Int?, Int?, String?, Int)] = [
            ("GET",0,nil,nil,0), ("POST",2,2,"{}",2), ("POST",9068,9068,String(repeating:"x",count:8888),9068),
            ("POST",0,nil,"",0), ("POST",nil,nil,nil,-1), ("POST",nil,nil,"masked",-1),
            ("POST",nil,6,"q=test",6), ("POST",-1,6,"q=test",6), ("POST",4,nil,"üğ",4),
            ("POST",5_242_881,nil,nil,5_242_881)
        ]
        for (method, measured, known, body, expected) in samples {
            var row: [String:JSONValue] = ["method":.string(method),"id":1,"duration_ms":1860,"throttle_ms":1510,"mock_delay_ms":0,"remaining_ms":350]
            if let measured { row["request_bytes"] = .int(Int64(measured)) }
            var req: [String:JSONValue] = ["mime": body == "q=test" ? "application/x-www-form-urlencoded" : "application/json"]
            if let known { req["original_bytes"] = .int(Int64(known)) }
            if let body { req["body"] = .string(body) }
            for details in [false,true] {
                let data = NetworkArchive.har([.object(row)],details:details ? [1:["request":.object(req)]] : [:])
                let har = try JSONValue.parse(data.encoded())
                XCTAssertEqual(har["log"]?["version"],"1.2")
                let entry = try XCTUnwrap(har["log"]?["entries"]?.arrayValue?.first)
                XCTAssertEqual(entry["time"],1860)
                XCTAssertEqual(entry["_volyThrottleMs"],1510)
                XCTAssertEqual(entry["request"]?["bodySize"]?.intValue,Int64(details ? expected : (measured ?? -1)))
                XCTAssertEqual(entry["request"]?["postData"]?["text"]?.stringValue,details ? body : nil)
            }
        }
    }

    func testExactCaptureOptionsAndLegacyLimits() throws {
        let valid: JSONValue = ["hosts":["a.test","B.test"],"capacity":200,"per_host_capacity":80,"body_limit_kib":5120,
                                "memory_mib":32,"ttl_seconds":1800]
        XCTAssertThrowsError(try MCPToolbox.captureOptions(Arguments(valid),enhanced:false))
        let resolved = try MCPToolbox.captureOptions(Arguments(valid),enhanced:true)
        XCTAssertEqual(resolved["hosts"],["a.test","b.test"])
        for bad: JSONValue in [["hosts":[]],["host":"*.test"],["hosts":["a.test","A.test"]],
                               ["host":"a.test","hosts":["a.test"]],["host":"a.test","capacity":201],
                               ["host":"a.test","memory_mib":33],["host":"a.test","body_limit_kib":5121],
                               ["host":"a.test","per_host_capacity":2,"capacity":1],["host":"a.test","ttl_seconds":1801]] {
            XCTAssertThrowsError(try MCPToolbox.captureOptions(Arguments(bad),enhanced:true))
        }
    }

    func testComparingFortyTwoIndividualLeaves() {
        let a: JSONValue = ["items":.array((0..<42).map { .int(Int64($0)) })]
        let b: JSONValue = ["items":.array((1...42).map { .int(Int64($0)) })]
        let report = NetworkArchive.compare(a,b)
        XCTAssertEqual(report["truncated"],false)
        XCTAssertEqual(report["differences"]?.arrayValue?.count,42)
    }

    func testBodySizeFilterPrefersOriginalAndToleratesLegacyMetadataOnly() throws {
        let engine = try NetworkFilterEngine(NetworkFilter(rules:[.init(field:.requestSize,op:.equals,value:"9068")]))
        let row: JSONValue = ["id":1]
        XCTAssertTrue(engine.matches(row,exchange:["id":1,"request":["original_bytes":9068,"body_bytes":8888]]))
        XCTAssertTrue(engine.matches(row,exchange:["id":1,"request":["body_bytes":9068]]))
        XCTAssertTrue(engine.matches(row,exchange:["id":1,"request":["original_bytes":9068,"omitted":"limit"]]))
        XCTAssertFalse(engine.matches(["id":1,"request_bytes":0],exchange:["id":1,"request":["body_bytes":9068]]))
    }

    func testLargeCurlUsesBuiltinAndStreamsExactBytes() throws {
        let body = "@literal %s '$(echo bad)' İğdır\\n" + String(repeating:"y",count:5*1024*1024-64) + "\n"
        let rendered = try CurlCommand.render(["method":"POST","url":"http://127.0.0.1/","headers":[:],"body":.string(body)])
        XCTAssertTrue(rendered.hasPrefix("printf '%s' "))
        XCTAssertTrue(rendered.hasSuffix("--data-binary @-"))
        // Feed stdin to a clean shell and echo bytes in place of curl.
        // This synthetic body never goes on the wire or into an argv.
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath:"/bin/zsh")
        process.arguments = ["-f"]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        let script = "curl() { /bin/cat; }\n" + rendered + "\n"
        try input.fileHandleForWriting.write(contentsOf:Data(script.utf8))
        try input.fileHandleForWriting.close()
        let received = try output.fileHandleForReading.readToEnd()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus,0)
        XCTAssertEqual(received,Data(body.utf8))
    }

    func testDetailHeaderBoundaryInBothDirections() throws {
        let limit = HTTPRedaction.detailHeaders
        let url = try XCTUnwrap(URL(string:"http://fixture.test/"))
        for delta in [-1,0,1] {
            let name = "X-Fixture"
            let value = String(repeating:"z",count:limit-name.utf8.count+delta)
            var request = URLRequest(url:url)
            request.setValue(value,forHTTPHeaderField:name)
            let http = try XCTUnwrap(HTTPURLResponse(url:url,statusCode:204,httpVersion:nil,headerFields:[name:value]))
            let req = HTTPRedaction.sanitized(request,includeResponse:true,headerLimit:limit)
            let res = HTTPRedaction.response(http,host:"fixture.test",data:nil,status:204,failed:false,headerLimit:limit)
            for message in [req,res] {
                let headers = try XCTUnwrap(message["headers"] as? [String:String])
                XCTAssertEqual(headers.values.first?.utf8.count,delta > 0 ? nil : value.utf8.count)
            }
            XCTAssertEqual(req["omitted"] != nil,delta > 0)
            XCTAssertEqual(res["headers_omitted"] != nil,delta > 0)
        }
    }
}

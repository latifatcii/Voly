#if os(macOS) || targetEnvironment(simulator)
import Foundation
import XCTest
import VolyProtocol
@testable import VolyAgent

final class LargeNetworkTests: XCTestCase {
    let inspector = NetworkInspector()
    let base = "shop.test"

    func call(_ name: String, _ args: [String: Any] = [:]) throws -> [String: Any] {
        let input = try JSONSerialization.data(withJSONObject: args)
        let output = inspector.handle(name, String(decoding: input, as: UTF8.self))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
    }

    func body(_ n: Int) -> Data {
        let prefix = #"{"city":"İzmir","pad":""#
        let suffix = #"","tail":"eşsiz-ğ"}"#
        return Data((prefix + String(repeating:"a", count:n-prefix.utf8.count-suffix.utf8.count) + suffix).utf8)
    }

    @discardableResult
    func record(_ data: Data, host: String = "shop.test", post: Bool = true) throws -> Int {
        let url = try XCTUnwrap(URL(string:"https://\(host)/search/widgets"))
        var r = URLRequest(url:url)
        if post {
            r.httpMethod = "POST"
            r.setValue("application/json", forHTTPHeaderField:"Content-Type")
            r.httpBody = data
        }
        let s = try XCTUnwrap(inspector.begin(r))
        let http = HTTPURLResponse(url:url,statusCode:200,httpVersion:nil,headerFields:["Content-Type":"application/json"])
        inspector.finish(s,status:200,bytes:Int64(data.count),error:nil,shape:nil,ruleID:nil,response:http,data:data)
        return try XCTUnwrap((try call("trace_read",["limit":1])["events"] as? [[String:Any]])?.last?["id"] as? Int)
    }

    func testRealisticPayloads() throws {
        _ = try call("curl_capture",["enabled":true,"host":base,"include_response":true])
        let event = try record(body(300270))
        let captured = try call("network_details",["id":event])
        for side in ["response","request"] {
            let value = (captured[side] as? [String:Any])?["body"] as? String
            XCTAssertEqual(value?.utf8.count, 300270, side)
        }
        let mock = try call("mock_set",["method":"GET","host":base,"path":"/search/filters","status":200,
                                         "body":String(decoding:body(246212),as:UTF8.self)])
        XCTAssertNil(mock["error"])
    }
    func testErasedSourcePreventsLaterCommitEvenIfClientDropsSourceID() throws {
        _ = try call("curl_capture",["enabled":true,"host":base,"include_response":true])
        let source = try record(body(8192))
        let upload = UUID().uuidString
        let page: [String:Any] = ["upload_id":upload, "offset":0,"chunk":Data("{}".utf8).base64EncodedString(),"from_id":source]
        XCTAssertEqual(try call("mock_upload",page)["offset"] as? Int,2)
        var rule: [String:Any] = ["method":"POST","host":base,"path":"/search/widgets","status":200,
                                  "upload_id":upload,"offset":2]
        XCTAssertNotNil(try call("mock_set",rule)["error"])
        _ = try call("curl_capture",["enabled":false])
        XCTAssertNotNil(try call("mock_set",rule)["error"])
        XCTAssertNotNil(try call("mock_upload",page)["error"])
        rule.removeValue(forKey:"upload_id")
        rule["body"] = "{}"
        rule["from_id"] = source
        XCTAssertNotNil(try call("mock_set",rule)["error"])
        XCTAssertEqual((try call("trace_read")["mocks"] as? [[String:Any]])?.count,0)
    }

    func testRetainedCaptureOutlivesRingWithoutExposingDetails() throws {
        _ = try call("curl_capture",["enabled":true,"host":base,"include_response":true,"capacity":1])
        let kept = try record(body(2048))
        _ = try call("network_pin",["id":kept,"pinned":true])
        for _ in 0..<513 { _ = try record(Data(),host:"other.test",post:false) }
        let page = try call("trace_read",["limit":3])
        XCTAssertEqual((page["events"] as? [[String:Any]])?.count,3)
        let events = try XCTUnwrap(page["retained_events"] as? [[String:Any]])
        XCTAssertEqual(events.count,1)
        XCTAssertEqual(events.first?["id"] as? Int,kept)
        XCTAssertEqual(events.first?["request_bytes"] as? Int,2048)
        XCTAssertNil(events.first?["shape"])
        XCTAssertFalse(String(describing:events).contains("eşsiz"))
        _ = try call("curl_capture",["enabled":false])
        XCTAssertNil(try call("trace_read")["retained_events"])
    }

    func testGraphQLMatcherReadsTailOfLargeRequestWithoutConsumingStreams() throws {
        let route: [String:Any] = ["method":"POST","host":base,"path":"/graphql","status":200,"once":false]
        var named = route
        named["operation_name"] = "LoadCatalog"
        named["status"] = 202
        _ = try call("mock_set",named)
        _ = try call("mock_set",route)
        var r = URLRequest(url:URL(string:"http://\(base)/graphql")!)
        r.httpMethod = "POST"
        r.setValue("application/json",forHTTPHeaderField:"Content-Type")
        let text = #"{"pad":""# + String(repeating:"ö",count:150135) + #"","operationName":"LoadCatalog"}"#
        r.httpBody = Data(text.utf8)
        XCTAssertEqual(inspector.claimStub(r)?.status,202)
        let stream = InputStream(data:Data(text.utf8))
        r.httpBodyStream = stream
        XCTAssertEqual(inspector.claimStub(r)?.status,200)
        XCTAssertEqual(stream.streamStatus,.notOpen)
    }
}
#endif

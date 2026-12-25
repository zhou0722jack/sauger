import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

private final class CatalogFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        XCTAssertEqual(request.httpMethod,"GET")
        XCTAssertEqual(url.path,"/proxy/v1/models")
        XCTAssertEqual(request.value(forHTTPHeaderField:"Authorization"),"Bearer demo")
        let status = url.host == "denied.invalid" ? 401 : 200
        let response = HTTPURLResponse(url:url,statusCode:status,httpVersion:nil,headerFields:nil)!
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        let data = #"{"data":[{"id":"z","context_length":65536},{"id":"a","context_window":"32768","supported_reasoning_efforts":["low",{"effort":"high"}]},{"id":"z"},"plain",{}]}"#
        let first = #"{"has_more":true,"last_id":"relay/a","data":[{"id":"b"}]}"#
        if url.query != nil {
            XCTAssertEqual(URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems?.first?.value,"relay/a")
        }
        client?.urlProtocol(self,didLoad:Data((url.query == nil ? first : data).utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class Summaries: Transport {
    var bodies = [Object]()
    var reject = false
    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with:XCTUnwrap(request.httpBody)) as? Object)
        bodies.append(body)
        let summary = (body["tools"] as? [Object])?.isEmpty == true
        if summary && reject { throw Failure("测试摘要失败") }
        return [["role":"assistant","type":"message",
                 "content":[["type":"output_text","text":summary ? "保留测试目标" : "完成"]]]]
    }
}

final class ContextTests: XCTestCase {
    private let long = String(repeating:"历史 code ",count:1600)

    func testCatalogAndReasoning() async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [CatalogFixture.self]
        let session = URLSession(configuration:cfg)
        defer { session.invalidateAndCancel() }
        let relay = Relay(session:session)
        let list = try await relay.models("https://example.invalid/proxy/v1/responses/",key:"demo")
        XCTAssertEqual(list.map(\.id),["a","b","plain","z"])
        XCTAssertEqual(list[0].context,32768)
        XCTAssertNil(list[1].context)
        XCTAssertEqual(list[3].context,65536)
        var options = ModelOptions()
        options.apply(list[0])
        XCTAssertEqual(options.choices,[.automatic,.low,.high])
        XCTAssertEqual(options.limit,32768)
        XCTAssertThrowsError(try Connection.modelRequest("https://example.invalid",key:""))
        XCTAssertThrowsError(try ModelInfo.page(Data("{}".utf8)))
        do {
            _ = try await relay.models("https://denied.invalid/proxy/v1/models",key:"demo")
            XCTFail("401 must fail")
        } catch { XCTAssertTrue(error.localizedDescription.contains("401")) }
        for effort in options.choices {
            options.effort = effort
            let c = try Connection("https://example.invalid/proxy/v1/models",model:"a",key:"demo",options:options)
            XCTAssertEqual(c.endpoint.path,"/proxy/v1/responses")
            let req = try c.request(input:[],tools:[])
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with:XCTUnwrap(req.httpBody)) as? Object)
            let sent = (json["reasoning"] as? Object)?["effort"] as? String
            XCTAssertEqual(sent,effort == .automatic ? nil : effort.rawValue)
        }
    }

    func testOptionsAndTokenUsage() throws {
        let name = UUID().uuidString
        let defaults = UserDefaults(suiteName:name)!
        defer { defaults.removePersistentDomain(forName:name) }
        let endpoint = try Connection.resolve("https://a.invalid")
        let options = ModelOptions(effort:.high,limit:64000,autoCompact:false,threshold:75)
        try options.save(endpoint,"a",defaults:defaults)
        XCTAssertEqual(ModelOptions.load(endpoint,"a",defaults:defaults),options)
        XCTAssertNotEqual(ModelOptions.load(endpoint,"b",defaults:defaults),options)
        XCTAssertNotEqual(ModelOptions.load(try Connection.resolve("https://b.invalid"),"a",defaults:defaults),options)
        XCTAssertThrowsError(try ModelOptions(limit:0).validate())
        XCTAssertThrowsError(try ModelOptions(limit:100000,reportedLimit:6000).validate())
        var s = EventStream()
        _ = try s.line(#"data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":52,"output_tokens":11,"output_tokens_details":{"reasoning_tokens":4}},"output":[{"type":"message"}]}}"#){_ in}
        _ = try s.line(""){_ in}
        XCTAssertEqual(s.usage?.input,52)
        XCTAssertEqual(s.usage?.output,11)
        XCTAssertEqual(s.usage?.reasoning,4)
    }

    func testAutoCompressionBeforeRequestAndFallback() async throws {
        let history: [Object] = [["role":"user","content":ContextWindow.projectPrefix+"run tests"],
            ["role":"user","content":long],["role":"assistant","type":"message","content":[["type":"output_text","text":"done"]]]]
        let tools = LocalTools(workspace:try Workspace(FileManager.default.temporaryDirectory),shell:Shell(),review:{_ in nil},emit:{_ in})
        let specs = Tools.specs(customPatch:false)
        let limit = ContextWindow.cost(history,tools:specs) + 2400
        for (auto,reject) in [(true,false),(false,false),(true,true)] {
            let mock = Summaries()
            mock.reject = reject
            let config = try Connection("https://test.invalid",model:"m",key:"demo",
                options:ModelOptions(effort:.high,limit:limit,autoCompact:auto,threshold:65))
            let agent = Agent(connection:config,relay:mock)
            let result = try await agent.turn("当前需求",history:history,tools:tools)
            let count = try ContextWindow.transcript([history[1],history[2]],budget:(limit-700)*2).count
            XCTAssertEqual(mock.bodies.count,auto ? (reject ? 2 : count+1) : 1)
            XCTAssertEqual(result[0]["content"] as? String,ContextWindow.projectPrefix+"run tests")
            XCTAssertEqual(result[result.count-2]["content"] as? String,"当前需求")
            let summaries = Array(repeating:"保留测试目标",count:count).joined(separator:"\n")
            XCTAssertEqual(result[1]["content"] as? String,auto && !reject ? ContextWindow.summaryPrefix+summaries : long)
            XCTAssertEqual((mock.bodies.last?["reasoning"] as? Object)?["effort"] as? String,"high")
            if auto { XCTAssertNil(mock.bodies[0]["reasoning"]) }
        }
    }

    func testLongTranscriptsPreserveUnicodeAndToolBatches() throws {
        let content = String(repeating:"中文👩🏽‍💻",count:80)
        let parts = try ContextWindow.transcript([["role":"user","content":content]],budget:512)
        XCTAssertGreaterThan(parts.count,1)
        XCTAssertEqual(parts.joined(),"user: "+content)
        let batch: [Object] = [
            ["role":"user","content":"修复"],
            ["type":"function_call","call_id":"a"],["type":"function_call_output","call_id":"a","output":long],
            ["type":"reasoning","encrypted_content":"hidden"],
            ["type":"function_call","call_id":"b"],["type":"function_call","call_id":"c"],
            ["type":"function_call_output","call_id":"b"],["type":"function_call_output","call_id":"c"]]
        let split = try XCTUnwrap(ContextWindow.split(batch,manual:false,limit:4000))
        XCTAssertEqual(split.keep.first?["content"] as? String,"修复")
        XCTAssertEqual(split.keep.compactMap { $0["call_id"] as? String },["b","c","b","c"])
        XCTAssertEqual(split.keep[1]["type"] as? String,"reasoning")
    }

    func testManualCompressionProtectsToolPairs() async throws {
        let history: [Object] = [
            ["role":"user","content":long],["type":"reasoning","encrypted_content":"opaque_secret"],
            ["type":"function_call","name":"read_file","arguments":"{}","call_id":"one"],
            ["type":"function_call_output","output":"file","call_id":"one"],
            ["role":"user","content":"keep"],["type":"function_call","name":"git_status","arguments":"{}","call_id":"two"],
            ["type":"function_call_output","output":"ok","call_id":"two"]]
        let mock = Summaries()
        let config = try Connection("https://test.invalid",model:"m",key:"demo")
        let value = try await Agent(connection:config,relay:mock).compact(history,manual:true)
        let packed = try XCTUnwrap(value)
        XCTAssertLessThan(packed.after,packed.before)
        XCTAssertEqual(packed.items.compactMap { $0["call_id"] as? String },["two","two"])
        XCTAssertEqual(packed.items[1]["content"] as? String,"keep")
        let transcript = try XCTUnwrap((mock.bodies[0]["input"] as? [Object])?.first?["content"] as? String)
        XCTAssertFalse(transcript.contains("opaque_secret"))
        XCTAssertFalse(transcript.contains("git_status"))
        XCTAssertTrue((mock.bodies[0]["tools"] as? [Object])?.isEmpty == true)
    }
}

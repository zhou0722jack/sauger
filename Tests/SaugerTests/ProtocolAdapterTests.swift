import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import SaugerCore

/// Exercise the entire two-request probe without any real credentials or network.
private final class ProtocolEndpoint: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        do {
            let url = try XCTUnwrap(request.url)
            let body: Data
            if let data = request.httpBody { body = data }
            else {
                let stream = try XCTUnwrap(request.httpBodyStream)
                stream.open()
                defer { stream.close() }
                var data = Data(), bytes = [UInt8](repeating:0,count:4096)
                while true {
                    let count = stream.read(&bytes,maxLength:4096)
                    guard count >= 0 else { throw Failure("读取测试请求失败") }
                    if count == 0 { break }
                    data.append(contentsOf:bytes.prefix(count))
                }
                body = data
            }
            let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with:body) as? Object)
            let messages = try XCTUnwrap(payload["messages"] as? [Object])
            var result: Object
            if url.path.hasSuffix("/messages") {
                XCTAssertEqual(request.value(forHTTPHeaderField:"x-api-key"),"demo")
                let item = try XCTUnwrap((messages.last?["content"] as? [Object])?.first)
                let response: Object
                if item["type"] as? String == "tool_result" {
                    XCTAssertEqual(item["tool_use_id"] as? String,"probe1")
                    response = ["type":"text","text":try XCTUnwrap(item["content"] as? String)]
                } else { response = ["type":"tool_use","id":"probe1","name":"probe_echo","input":Object()] }
                result = ["type":"message","role":"assistant","content":[response],
                          "stop_reason":messages.count == 1 ? "tool_use" : "end_turn",
                          "usage":["input_tokens":3,"output_tokens":2]]
            } else {
                XCTAssertEqual(request.value(forHTTPHeaderField:"Authorization"),"Bearer demo")
                let response: Object
                if messages.last?["role"] as? String == "tool" {
                    XCTAssertEqual(messages.last?["tool_call_id"] as? String,"probe1")
                    response = ["role":"assistant","content":try XCTUnwrap(messages.last?["content"] as? String)]
                } else {
                    let call: Object = ["type":"function","id":"probe1","function":["name":"probe_echo","arguments":"{}"]]
                    response = ["role":"assistant","tool_calls":[call]]
                }
                let choice: Object = ["message":response,"finish_reason":response["tool_calls"] == nil ? "stop" : "tool_calls"]
                result = ["choices":[choice],"usage":["prompt_tokens":3,"completion_tokens":2]]
            }
            let data = try JSONSerialization.data(withJSONObject:result)
            let http = try XCTUnwrap(HTTPURLResponse(url:url,statusCode:200,httpVersion:"HTTP/1.1",
                                                    headerFields:["Content-Type":"application/json"]))
            client?.urlProtocol(self,didReceive:http,cacheStoragePolicy:.notAllowed)
            client?.urlProtocol(self,didLoad:data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self,didFailWithError:error) }
    }
}

final class ProtocolAdapterTests: XCTestCase {
    func testAgentProbesThroughRelay() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ProtocolEndpoint.self]
        let session = URLSession(configuration:config)
        defer { session.invalidateAndCancel() }
        for path in ["chat/completions","messages"] {
            let endpoint = "https://example.invalid/api/v1/" + path
            let connection = try Connection(endpoint,model:"test",key:"demo",customPatch:true)
            XCTAssertFalse(connection.customPatch)
            XCTAssertEqual(try Connection.modelRequest(endpoint,key:"demo").url?.path,"/api/v1/models")
            var usage = [TokenUsage]()
            let relay = Relay(session:session) { usage.append($0) }
            _ = try await Agent(connection:connection,relay:relay).probe()
            XCTAssertEqual(usage.map(\.input),[3,3])
            XCTAssertEqual(usage.map(\.output),[2,2])
        }
    }

    private func convert(_ kind: ModelProtocol, _ input: [Object], choice: Any = "auto",
                         summary: Bool = false) throws -> (URLRequest,Object) {
        let base = try Connection("https://example.invalid",model:"test",key:"demo")
        let tools = summary ? [] : [Tools.function("echo","repeat",["value":"string"])]
        var request = try base.request(input:input,tools:tools,choice:choice,summary:summary)
        request.url = URL(string:"https://example.invalid/api/v1/" + (kind == .chat ? "chat/completions" : "messages"))
        let r = try ProtocolAdapter.request(request,protocol:kind)
        XCTAssertEqual(r.url,request.url)
        XCTAssertEqual(ProtocolAdapter.kind(for:r),kind)
        XCTAssertEqual(r.value(forHTTPHeaderField:"Accept"),"application/json")
        let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with:XCTUnwrap(r.httpBody)) as? Object)
        XCTAssertEqual(payload["stream"] as? Bool,false)
        XCTAssertNil(payload["input"])
        return (r,payload)
    }

    private let prompt: Object = ["role":"user","content":"测试"]

    func testProtocolRoutesAndToolChoice() throws {
        let choice = ["type":"function","name":"echo"]
        let (a,json) = try convert(.chat,[prompt],choice:choice)
        XCTAssertEqual(a.value(forHTTPHeaderField:"Authorization"),"Bearer demo")
        XCTAssertNil(a.value(forHTTPHeaderField:"x-api-key"))
        XCTAssertEqual(((json["tool_choice"] as? Object)?["function"] as? Object)?["name"] as? String,"echo")
        XCTAssertNotNil(((json["tools"] as? [Object])?.first?["function"] as? Object)?["parameters"])
        let (b,body) = try convert(.anthropic,[prompt],choice:choice)
        XCTAssertEqual(b.value(forHTTPHeaderField:"x-api-key"),"demo")
        XCTAssertEqual(b.value(forHTTPHeaderField:"anthropic-version"),"2023-06-01")
        XCTAssertNil(b.value(forHTTPHeaderField:"Authorization"))
        XCTAssertEqual(body["tool_choice"] as? [String:String],["type":"tool","name":"echo"])
        XCTAssertNotNil((body["tools"] as? [Object])?.first?["input_schema"])
        XCTAssertNotNil(body["system"])
        XCTAssertEqual(body["max_tokens"] as? Int,4096)
        for path in ["responses","messages/v2","chat_completions","completions"] {
            let request = URLRequest(url:try XCTUnwrap(URL(string:"https://example.invalid/v1/" + path)))
            XCTAssertNil(ProtocolAdapter.kind(for:request))
            XCTAssertThrowsError(try ProtocolAdapter.request(request,protocol:.anthropic))
        }
        for kind in [ModelProtocol.chat,.anthropic] {
            let (_,data) = try convert(kind,[prompt],summary:true)
            XCTAssertNil(data["tools"])
            XCTAssertNil(data["tool_choice"])
            XCTAssertNotNil(data[kind == .chat ? "max_completion_tokens":"max_tokens"])
        }
    }

    func testChatRoundTrip() async throws {
        let call: Object = ["id":"a","type":"function","function":["name":"echo","arguments":"{\"value\":\"hello\"}"]]
        var second = call
        second["id"] = "b"
        let message: Object = ["role":"assistant","content":"我来看看","tool_calls":[call,second]]
        let usage: Object = ["prompt_tokens":12,"completion_tokens":10,"prompt_tokens_details":["cached_tokens":8],
                             "completion_tokens_details":["reasoning_tokens":3]]
        let body: Object = ["choices":[["finish_reason":"tool_calls","message":message] as Object],"usage":usage]
        var text = ""
        let output = try await ProtocolAdapter.decode(JSONSerialization.data(withJSONObject:body),protocol:.chat,
            delta:{text += $0},usage:{ counts,cached in
                XCTAssertEqual(counts?.input,12)
                XCTAssertEqual(counts?.output,10)
                XCTAssertEqual(counts?.reasoning,3)
                XCTAssertEqual(cached,8)
            })
        XCTAssertEqual(text,"我来看看")
        XCTAssertEqual(output.count,3)
        XCTAssertEqual(output.compactMap { $0["call_id"] as? String },["a","b"])
        let picture = [["type":"input_image","image_url":"data:image/png;base64,AA=="]]
        let results: [Object] = [["type":"function_call_output","call_id":"a","output":picture],
                                 ["type":"function_call_output","call_id":"b","output":"ok"]]
        let (_,next) = try convert(.chat,[prompt] + output + results)
        let history = try XCTUnwrap(next["messages"] as? [Object])
        XCTAssertEqual(history.compactMap { $0["role"] as? String },["system","user","assistant","tool","tool","user"])
        XCTAssertEqual((history[2]["tool_calls"] as? [Object])?.count,2)
        XCTAssertEqual(history[4]["tool_call_id"] as? String,"b")
        XCTAssertEqual((history.last?["content"] as? [Object])?.last?["type"] as? String,"image_url")
        XCTAssertThrowsError(try convert(.chat,[prompt] + output + [results[0]]))
    }

    func testClaudeRoundTripAndAttachments() async throws {
        let blocks: [Object] = [["type":"thinking","thinking":"private"],["type":"text","text":"ok"],
                                ["type":"tool_use","id":"a","name":"echo","input":["value":"true"]],
                                ["type":"tool_use","id":"b","name":"echo","input":["value":"two"]]]
        let response: Object = ["type":"message","role":"assistant","stop_reason":"tool_use","content":blocks,
                                "usage":["input_tokens":11,"output_tokens":2,"cache_creation_input_tokens":3,"cache_read_input_tokens":5]]
        let output = try await ProtocolAdapter.decode(JSONSerialization.data(withJSONObject:response),protocol:.anthropic,
            delta:{ XCTAssertEqual($0,"ok") },usage:{ counts,cached in
                XCTAssertEqual(counts?.input,19)
                XCTAssertEqual(counts?.output,2)
                XCTAssertEqual(cached,5)
            })
        let picture = [["type":"input_image","image_url":"data:image/jpeg;base64,aQ=="]]
        let results: [Object] = [["type":"function_call_output","call_id":"a","output":picture],
                                 ["type":"function_call_output","call_id":"b","output":"error: no"]]
        let attachments = picture + [["type":"input_file","file_data":"data:application/pdf;base64,YQ==","filename":"x.pdf"]]
        let question: Object = ["role":"user","content":attachments]
        let (_,next) = try convert(.anthropic,[question] + output + results)
        let history = try XCTUnwrap(next["messages"] as? [Object])
        XCTAssertEqual(history.compactMap { $0["role"] as? String },["user","assistant","user"])
        let parts = try XCTUnwrap(history[0]["content"] as? [Object])
        XCTAssertEqual(parts.map { $0["type"] as? String },["image","document"])
        XCTAssertEqual((parts[0]["source"] as? Object)?["data"] as? String,"aQ==")
        XCTAssertFalse(try json(history).contains("private"))
        XCTAssertEqual((history[1]["content"] as? [Object])?.count,3)
        let reply = try XCTUnwrap(history.last?["content"] as? [Object])
        XCTAssertEqual(reply.compactMap { $0["tool_use_id"] as? String },["a","b"])
        XCTAssertEqual(reply[1]["is_error"] as? Bool,true)
        let chat = try convert(.chat,[question]).1
        let files = try XCTUnwrap((chat["messages"] as? [Object])?.last?["content"] as? [Object])
        XCTAssertEqual(files.map { $0["type"] as? String },["image_url","file"])
    }

    func testRejectPartialCallsWithoutEmittingAnything() async {
        let invalid: [(ModelProtocol,String)] = [
            (.chat,#"{"choices":[{"message":{"role":"assistant","content":"partial"},"finish_reason":"length"}]}"#),
            (.chat,#"{"choices":[{"message":{"role":"assistant","tool_calls":[{"type":"function","id":"a","function":{"name":"echo","arguments":"{"}}]},"finish_reason":"tool_calls"}]}"#),
            (.anthropic,#"{"type":"message","role":"assistant","content":[{"type":"tool_use","id":"a","name":"echo","input":{}}],"stop_reason":"max_tokens"}"#),
            (.anthropic,#"{"type":"message","role":"assistant","content":[{"type":"tool_use","id":"a","name":"echo","input":{}},{"type":"tool_use","id":"a","name":"echo","input":{}}],"stop_reason":"tool_use"}"#)
        ]
        for (mode,body) in invalid {
            do {
                _ = try await ProtocolAdapter.decode(Data(body.utf8),protocol:mode,
                    delta:{ _ in XCTFail("Unexpected partial reply") },usage:{ _,_ in })
                XCTFail("Unexpected incomplete call")
            } catch {}
        }
    }
}

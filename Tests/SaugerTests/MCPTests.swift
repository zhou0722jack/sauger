import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

private final class MCPFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    private func body() throws -> Object {
        var payload = request.httpBody ?? Data()
        if payload.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating:0,count:1024)
            while true {
                let count = stream.read(&buffer,maxLength:buffer.count)
                if count <= 0 { break }
                payload.append(contentsOf:buffer.prefix(count))
            }
        }
        return try object(String(decoding:payload,as:UTF8.self))
    }

    override func startLoading() {
        do {
            let url = try XCTUnwrap(request.url)
            let rpc = try body()
            XCTAssertEqual(request.httpMethod,"POST")
            XCTAssertEqual(rpc["jsonrpc"] as? String,"2.0")
            XCTAssertEqual(request.value(forHTTPHeaderField:"Authorization"),"Bearer fixture-token")
            XCTAssertEqual(request.value(forHTTPHeaderField:"Accept"),"application/json, text/event-stream")
            let method = try XCTUnwrap(rpc["method"] as? String)
            let params = rpc["params"] as? Object
            var headers = ["Content-Type":"application/json"]
            var code = 200
            var result = Object()
            if method == "initialize" {
                XCTAssertNil(request.value(forHTTPHeaderField:"MCP-Session-Id"))
                XCTAssertEqual(params?["protocolVersion"] as? String,"2025-11-25")
                headers["MCP-Session-Id"] = "fixture-id"
                result = ["protocolVersion":url.path == "/unsupported" ? "unknown" : "2025-06-18",
                          "capabilities":["tools":Object(),"resources":Object()]]
                if url.path == "/redirect" { code = 302 }
                if url.path == "/forbidden" { code = 403 }
            } else {
                XCTAssertEqual(request.value(forHTTPHeaderField:"MCP-Session-Id"),"fixture-id")
                XCTAssertEqual(request.value(forHTTPHeaderField:"MCP-Protocol-Version"),"2025-06-18")
                switch method {
                case "notifications/initialized":
                    XCTAssertNil(rpc["id"])
                    code = 202
                case "tools/list":
                    XCTAssertEqual(params?["cursor"] as? String,"next")
                    result = ["tools":[["name":"lookup","inputSchema":["type":"object",
                        "properties":["q":["type":"string"]]] as Object] as Object]]
                case "resources/list": result = ["resources":[["uri":"doc://1"]]]
                case "resources/templates/list": result = ["resourceTemplates":[["uriTemplate":"doc://{id}"]]]
                case "resources/read":
                    XCTAssertEqual(params?["uri"] as? String,"doc://1")
                    result = ["contents":[["uri":"doc://1","text":"内容"]]]
                case "tools/call":
                    XCTAssertEqual(params?["name"] as? String,"lookup")
                    XCTAssertEqual((params?["arguments"] as? Object)?["q"] as? String,"query")
                    headers["Content-Type"] = "text/event-stream"
                    result = ["content":[["type":"text","text":"结果 fixture-token"]],"isError":false]
                default: XCTFail(method)
                }
            }
            let response = try XCTUnwrap(HTTPURLResponse(url:url,statusCode:code,httpVersion:nil,headerFields:headers))
            client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
            if let id = rpc["id"] as? String {
                let message = try json(["jsonrpc":"2.0","id":id,"result":result] as Object)
                let bytes = Data((method == "tools/call" ? ":keepalive\r\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\r\n\r\ndata: \(message)\n\n" : message).utf8)
                client?.urlProtocol(self,didLoad:bytes)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self,didFailWithError:error) }
    }
}

final class MCPTests: XCTestCase {
    private let url = "https://mcp.example.org/v1/demo"

    func testDiscoveryCallAndResources() async throws {
        let server = try MCPServer(name:"demo",address:url)
        let session = MCPClient.makeSession(protocolClasses:[MCPFixture.self])
        defer { session.invalidateAndCancel() }
        var approvals = 0
        func run(_ operation: String,_ parameters: [String:String] = [:]) async throws -> String {
            let args = parameters.merging(["server":"demo"]) { _,value in value }
            return try await MCPTools.execute("mcp_"+operation,args,servers:[server]) { request in
                XCTAssertTrue(request.detail.contains(url))
                XCTAssertFalse(request.detail.contains("fixture-token"))
                approvals += 1
                return ""
            } client: { try MCPClient(server:$0,token:"fixture-token",session:session) }
        }
        let schema = try await run("list_tools",["cursor":"next"])
        XCTAssertTrue(schema.contains("inputSchema"))
        XCTAssertTrue(schema.contains("lookup"))
        let result = try await run("call_tool",["name":"lookup","arguments_json":#"{"q":"query"}"#])
        XCTAssertTrue(result.contains("结果"))
        XCTAssertFalse(result.contains("fixture-token"))
        let resources = try await run("list_resources")
        XCTAssertTrue(resources.contains("resources"))
        let templates = try await run("list_resource_templates")
        XCTAssertTrue(templates.contains("uriTemplate"))
        let text = try await run("read_resource",["uri":"doc://1"])
        XCTAssertTrue(text.contains("内容"))
        XCTAssertEqual(approvals,5)
    }

    func testNoNetworkWithoutConsentAndValidation() async throws {
        let server = try MCPServer(name:"demo",address:url)
        var checks = 0
        for args: Object in [["server":"demo","name":"lookup"],
                             ["server":"other","name":"lookup"],
                             ["server":"demo","name":"lookup","arguments_json":"[]"],
                             ["server":"demo","name":"lookup","url":"https://other.example"]] {
            do {
                _ = try await MCPTools.execute("mcp_call_tool",args,servers:[server]) { _ in
                    checks += 1
                    return nil
                } client: { _ in XCTFail("unexpected transport"); throw Failure("unexpected") }
                XCTFail("unexpected success")
            } catch {}
        }
        XCTAssertEqual(checks,1)
    }

    func testRejectMalformedEndpointsAndSessionErrors() async throws {
        for raw in ["http://example.org",url+"?token=hidden",url+"#s","https://user:p@host/path",url+"\nfoo"] {
            XCTAssertThrowsError(try MCPServer(name:"bad",address:raw))
        }
        let session = MCPClient.makeSession(protocolClasses:[MCPFixture.self])
        defer { session.invalidateAndCancel() }
        for key in ["redirect","forbidden","unsupported"] {
            let server = try MCPServer(name:"demo",address:"https://mcp.example.org/"+key)
            XCTAssertThrowsError(try MCPClient(server:server,token:"abc\r\nX-Test:evil"))
            do {
                _ = try await MCPClient(server:server,token:"fixture-token",session:session).perform("initialize")
                XCTFail("accepted invalid response")
            } catch {
                XCTAssertFalse(error.localizedDescription.contains("fixture-token"))
                XCTAssertTrue(error is Failure)
            }
        }
    }

    func testRegistryBoundaries() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { defaults.removePersistentDomain(forName:suite) }
        let demo = try MCPServer(name:"example",address:url)
        try MCPRegistry.save(demo,defaults:defaults)
        XCTAssertThrowsError(try MCPRegistry.save(MCPServer(name:"example",address:url+"/different"),defaults:defaults))
        let updated = try MCPServer(name:"new",address:url,enabled:false)
        try MCPRegistry.save(updated,defaults:defaults)
        XCTAssertEqual(try MCPRegistry.list(defaults:defaults),[updated])
        XCTAssertThrowsError(try MCPClient(server:updated,token:""))
        try MCPRegistry.remove(updated,defaults:defaults)
        XCTAssertTrue(try MCPRegistry.list(defaults:defaults).isEmpty)
    }

    func testSSEAndMalformedReply() throws {
        var stream = MCPReply(id:"a",stream:true)
        let data = "id: 1\ndata: {\"jsonrpc\":\"2.0\",\"id\":\"b\",\"result\":{}}\n\ndata: {\"jsonrpc\":\"2.0\",\ndata: \"id\":\"a\",\"result\":{\"text\":\"测试\"}}\n\n"
        var found = false
        for byte in data.utf8 {
            if let value = try stream.accept(byte) {
                XCTAssertEqual(value["text"] as? String,"测试")
                found = true
            }
        }
        XCTAssertTrue(found)
        var reply = MCPReply(id:"a",stream:false)
        for byte in #"{"jsonrpc":"2.0","id":"a","error":{"code":-32601,"message":"private"}}"#.utf8 {
            _ = try reply.accept(byte)
        }
        XCTAssertThrowsError(try reply.finish()) {
            XCTAssertTrue($0.localizedDescription.contains("-32601"))
            XCTAssertFalse($0.localizedDescription.contains("private"))
        }
    }
}

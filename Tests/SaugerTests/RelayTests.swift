import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

// Prevent network access while exercising the real URLSession request and SSE parser.
private final class StreamFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let status = url.host == "denied.invalid" ? 401 : 200
        let response = HTTPURLResponse(url:url,statusCode:status,httpVersion:"HTTP/1.1",
                                       headerFields:["Content-Type":"text/event-stream"])!
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        let delta = #"data: {"type":"response.output_text.delta","delta":"回传"}"# + "\r\n\r\n"
        let final = #"data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"回传"}]}]}}"# + "\r\n\r\n"
        for byte in (delta + (url.host == "partial.invalid" ? "" : final)).utf8 {
            client?.urlProtocol(self,didLoad:Data([byte]))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class RelayTests: XCTestCase {
    func testSessionBoundaries() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StreamFixture.self]
        let session = URLSession(configuration:config)
        defer { session.invalidateAndCancel() }
        let client = Relay(session:session)
        for host in ["stream.invalid","partial.invalid","denied.invalid"] {
            let conn = try Connection("https://"+host, model:"test",key:"demo")
            let request = try conn.request(input:[["role":"user","content":"test"]],tools:Tools.specs(customPatch:false))
            var live = ""
            do {
                let output = try await client.send(request) { live += $0 }
                XCTAssertEqual(host,"stream.invalid")
                XCTAssertEqual(output.reply,"回传")
                XCTAssertEqual(live,"回传")
            } catch {
                XCTAssertNotEqual(host,"stream.invalid",error.localizedDescription)
                XCTAssertTrue(error.localizedDescription.contains(host == "denied.invalid" ? "401" : "中断"))
            }
        }
    }
}

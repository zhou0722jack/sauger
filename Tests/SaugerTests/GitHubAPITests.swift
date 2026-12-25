import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

private final class GitHubFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, "api.github.com")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/vnd.github+json")
        let status: Int
        let payload: String
        switch url.path {
        case "/user":
            XCTAssertEqual(request.httpMethod, "GET")
            status = 200
            payload = #"{"login":"fixture"}"#
        case "/repos/me/demo/actions/runs":
            XCTAssertEqual(url.query, "page=1&per_page=10")
            status = 200
            payload = "{}"
        case "/repos/me/demo/actions/workflows/1/dispatches":
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            status = 204
            payload = ""
        default:
            status = Int(url.lastPathComponent) ?? 400
            payload = "private response body"
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class GitHubAPITests: XCTestCase {
    func testRequestsAndFailures() async throws {
        let session = GitHubAPI.makeSession(protocolClasses: [GitHubFixture.self])
        defer { session.invalidateAndCancel() }
        let api = GitHubAPI(token: "test-token", session: session)
        let account = try await api.request("/user")
        XCTAssertEqual(String(decoding: account, as: UTF8.self), #"{"login":"fixture"}"#)
        _ = try await api.request("/repos/me/demo/actions/runs?page=1&per_page=10")
        let empty = try await api.request("/repos/me/demo/actions/workflows/1/dispatches",
                                          method: "POST", body: Data(#"{"ref":"main"}"#.utf8))
        XCTAssertTrue(empty.isEmpty)
        for status in [302, 401, 403, 404, 422, 429, 500] {
            do {
                _ = try await api.request("/error/\(status)")
                XCTFail("Unexpected success")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("HTTP \(status)"))
                XCTAssertFalse(error.localizedDescription.contains("test-token"))
                XCTAssertFalse(error.localizedDescription.contains("private response"))
            }
        }
    }

    func testRefusesInvalidInputBeforeTransport() async throws {
        let session = GitHubAPI.makeSession(protocolClasses: [GitHubFixture.self])
        defer { session.invalidateAndCancel() }
        for path in ["https://example.org/user", "//example.org/user", "/\\example.org", "/user#fragment", "/user\n"] {
            do {
                _ = try await GitHubAPI(token: "test-token", session: session).request(path)
                XCTFail("Unexpected success")
            } catch { XCTAssertTrue(error.localizedDescription.contains("地址")) }
        }
        for token in ["", "one two", "one\r\ntwo"] {
            do {
                _ = try await GitHubAPI(token: token, session: session).request("/user")
                XCTFail("Unexpected success")
            } catch { XCTAssertTrue(error.localizedDescription.contains("令牌")) }
        }
    }
}

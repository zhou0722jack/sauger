import Foundation
import XCTest
@testable import SaugerCore

final class DevelopmentServerTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let port: UInt16 = 8100
    private var page: URL { root.appendingPathComponent("public/index.html") }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at:page.deletingLastPathComponent(),withIntermediateDirectories:true)
        try "Hello".write(to:page,atomically:true,encoding:.utf8)
        try "42".write(to:root.appendingPathComponent("public/测试.js"),atomically:true,encoding:.utf8)
        try "Private".write(to:root.appendingPathComponent("other.html"),atomically:true,encoding:.utf8)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at:root)
    }

    private func request(_ site: DevelopmentSite, _ path: String, method: String = "GET",
                         host: String = "127.0.0.1:8100", extra: String = "") -> DevelopmentSite.Response {
        let base = site.address(port:port).absoluteString.dropFirst("http://127.0.0.1:8100".count)
        let wire = "\(method) \(base)\(path) HTTP/1.1\r\nHost: \(host)\r\n\(extra)\r\n"
        return site.handle(Data(wire.utf8),port:port)
    }

    func testGETHEADAndReload() throws {
        let site = try DevelopmentSite(root:root,folder:"public")
        let result = request(site,"?not_logged=private")
        XCTAssertEqual(result.status,200)
        XCTAssertFalse(result.message.contains("private"))
        let response = String(decoding:result.bytes,as:UTF8.self)
        XCTAssertTrue(response.hasSuffix("\r\n\r\nHello"))
        XCTAssertTrue(response.contains("Content-Security-Policy:"))
        XCTAssertTrue(response.contains("Cache-Control: no-store"))
        let head = request(site,"index.html",method:"HEAD")
        XCTAssertEqual(head.status,200)
        let headers = String(decoding:head.bytes,as:UTF8.self)
        XCTAssertTrue(headers.contains("Content-Length: 5"))
        XCTAssertTrue(headers.hasSuffix("\r\n\r\n"))
        let script = request(site,"%E6%B5%8B%E8%AF%95.js")
        XCTAssertTrue(String(decoding:script.bytes,as:UTF8.self).contains("text/javascript"))
        try "changed".write(to:page,atomically:true,encoding:.utf8)
        XCTAssertTrue(String(decoding:request(site,"").bytes,as:UTF8.self).hasSuffix("changed"))
        XCTAssertEqual(request(site,"missing.html").status,404)
    }

    func testBoundaries() throws {
        let site = try DevelopmentSite(root:root,folder:"public")
        XCTAssertThrowsError(try DevelopmentSite(root:root,folder:".."))
        for path in ["../other.html","%2E%2E/other.html","..%5Cother.html","%2Fother.html",
                     "a%00.js",".git/index.html",".hidden.js","private.pem","auth.json",
                     "main.swift","index.html/","/index.html",".env.js","node_modules/a.js"] {
            XCTAssertEqual(request(site,path).status,404,path)
        }
        XCTAssertEqual(request(site,"",host:"example.org").status,403)
        XCTAssertEqual(request(site,"",extra:"Host: localhost\r\n").status,403)
        XCTAssertEqual(request(site,"",extra:"Origin: https://example.org\r\n").status,403)
        XCTAssertEqual(request(site,"",extra:"Sec-Fetch-Site: cross-site\r\n").status,403)
        XCTAssertEqual(request(site,"",method:"POST").status,405)
        let raw = Data("GET /index.html HTTP/1.1\r\nHost: 127.0.0.1:8100\r\n\r\n".utf8)
        XCTAssertEqual(site.handle(raw,port:port).status,404)
        XCTAssertEqual(site.handle(Data(count:DevelopmentSite.maxHeaders+1),port:port).status,431)
        try Data(count:DevelopmentSite.maxFile+1).write(to:page)
        XCTAssertEqual(request(site,"").status,413)
    }

    #if canImport(Darwin)
    func testLinkProtection() throws {
        let site = try DevelopmentSite(root:root,folder:"public")
        try FileManager.default.createSymbolicLink(at:root.appendingPathComponent("public/link.html"),
                                                  withDestinationURL:root.appendingPathComponent("other.html"))
        XCTAssertEqual(request(site,"link.html").status,404)
        try FileManager.default.linkItem(at:root.appendingPathComponent("other.html"),to:root.appendingPathComponent("public/hard.html"))
        XCTAssertEqual(request(site,"hard.html").status,404)
    }

    func testActualLoopbackServer() async throws {
        let server = try DevelopmentServer(root:root,folder:"public")
        defer { server.stop() }
        let port = try XCTUnwrap(server.address.port)
        XCTAssertEqual(server.address.host,"127.0.0.1")
        XCTAssertGreaterThan(port,1023)
        XCTAssertThrowsError(try DevelopmentServer(root:root,folder:"public",port:UInt16(port)))
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        let session = URLSession(configuration:config)
        defer { session.invalidateAndCancel() }
        let (data,response) = try await session.data(from:server.address)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode,200)
        XCTAssertEqual(data,Data("Hello".utf8))
        let (_,missing) = try await session.data(from:server.address.appendingPathComponent("404.html"))
        XCTAssertEqual((missing as? HTTPURLResponse)?.statusCode,404)
        server.stop()
        try await Task.sleep(for:.milliseconds(150))
        do {
            _ = try await session.data(from:server.address)
            XCTFail("listener still running")
        } catch { XCTAssertTrue(error is URLError) }
        let next = try DevelopmentServer(root:root,folder:"public",port:UInt16(port))
        defer { next.stop() }
        XCTAssertNotEqual(server.address,next.address)
        let (_,old) = try await session.data(from:server.address)
        XCTAssertEqual((old as? HTTPURLResponse)?.statusCode,404)
    }
    #endif
}

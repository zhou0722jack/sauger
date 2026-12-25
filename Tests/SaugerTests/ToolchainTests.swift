import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

final class ToolchainTests: XCTestCase {
    func testFixedToolchainSources() throws {
        let labels = Set(Toolchains.Pack.allCases.map(\.id))
        XCTAssertEqual(labels, ["swift","objc","rust"])
        for pack in Toolchains.Pack.allCases {
            let request = pack.request
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.scheme,"https")
            XCTAssertEqual(url.host,"registry.npmjs.org")
            XCTAssertTrue(url.path.hasSuffix("-\(pack.version).tgz"))
            XCTAssertNil(request.value(forHTTPHeaderField:"Authorization"))
            XCTAssertEqual(pack.sha256.count,64)
            XCTAssertTrue(pack.sha256.allSatisfy(\.isHexDigit))
            XCTAssertLessThan(pack.bytes,128 << 20)
        }
    }

    func testRefusesFailedOrPartialDownload() throws {
        let pack = Toolchains.Pack.swift
        let source = try XCTUnwrap(pack.request.url)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1,2,3]).write(to:file)
        defer { try? FileManager.default.removeItem(at:file) }
        for code in [200,302,403,503] {
            let response = try XCTUnwrap(HTTPURLResponse(url:source,statusCode:code,httpVersion:nil,headerFields:nil))
            XCTAssertThrowsError(try pack.validate(file,response:response))
        }
    }

    #if canImport(CryptoKit)
    func testPinnedArchiveDigests() throws {
        let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".vendor")
        for pack in Toolchains.Pack.allCases {
            let source = try XCTUnwrap(pack.request.url)
            let file = root.appendingPathComponent(source.lastPathComponent)
            try XCTSkipUnless(FileManager.default.fileExists(atPath:file.path))
            let response = try XCTUnwrap(HTTPURLResponse(url:source,statusCode:200,httpVersion:nil,headerFields:nil))
            XCTAssertNoThrow(try pack.validate(file,response:response))
        }
    }
    #endif
}

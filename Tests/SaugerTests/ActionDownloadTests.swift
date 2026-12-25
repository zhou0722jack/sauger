import XCTest
@testable import SaugerCore

final class ActionDownloadTests: XCTestCase {
    private let ipa = ActionDownload.artifact(31, name: "Sauger.ipa", digest: nil)
    private let log = ActionDownload.log(123)

    func testGitHubRoutesOnly() throws {
        let request = try ipa.request(repository: "owner/app", token: "example")
        XCTAssertEqual(request.url?.absoluteString, "https://api.github.com/repos/owner/app/actions/artifacts/31/zip")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer example")
        XCTAssertEqual(try log.request(repository: "owner/App.Kit", token: "example").url?.path,
                       "/repos/owner/App.Kit/actions/jobs/123/logs")
        for bad in ["a", "a/../b", "a/..", "a/", "/b", "a/b?url=x", "a/b%2Fevil"] {
            XCTAssertThrowsError(try ipa.request(repository: bad, token: "example"))
        }
        XCTAssertThrowsError(try log.request(repository: "a/b", token: "key\n"))
    }

    func testSignedLocationsAreAnonymous() throws {
        let signed = try XCTUnwrap(URL(string: "https://download.blob.core.windows.net/files?sig=test"))
        let fresh = try XCTUnwrap(ActionDownload.redirect(to: signed))
        XCTAssertEqual(fresh.url, signed)
        XCTAssertNil(fresh.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(fresh.value(forHTTPHeaderField: "Cookie"))
        for bad in ["http://objects.githubusercontent.com", "https://objects.githubusercontent.com.evil.example",
                    "https://localhost", "https://user@files.blob.core.windows.net", "https://files.blob.core.windows.net:9090"] {
            XCTAssertNil(ActionDownload.redirect(to: try XCTUnwrap(URL(string: bad))))
        }
    }

    func testSizeAndStatusLimits() throws {
        XCTAssertNoThrow(try log.check(status: 200, length: -1))
        XCTAssertNoThrow(try ipa.check(status: 200, length: 205424027))
        XCTAssertThrowsError(try ipa.check(status: 200, length: 513 << 20))
        XCTAssertThrowsError(try log.check(status: 200, length: 9 << 20))
        XCTAssertThrowsError(try ipa.check(status: 410, length: 0))
        XCTAssertThrowsError(try log.check(status: 206, length: 100))
    }

    func testSafeArtifactTypeAndName() throws {
        let header = Data([80,75,3,4]) + Data(repeating: 0, count: 26)
        XCTAssertEqual(try ipa.filename(prefix: header + Data("Payload/Sauger.app".utf8)), "Sauger.ipa")
        XCTAssertEqual(try ipa.filename(prefix: header + Data("Sauger.ipa".utf8)), "Sauger.zip")
        XCTAssertThrowsError(try ipa.filename(prefix: Data("<html>".utf8)))
        let unsafe = ActionDownload.artifact(1, name: "../../outside.zip", digest: nil)
        XCTAssertFalse(try unsafe.filename(prefix: header).contains("/"))
    }

    #if canImport(CryptoKit)
    func testArtifactDigest() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("abc".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let checked = ActionDownload.artifact(1, name: "file.zip",
            digest: "sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        try checked.verify(file: url)
        try Data("edited".utf8).write(to: url)
        XCTAssertThrowsError(try checked.verify(file: url))
    }
    #endif
}

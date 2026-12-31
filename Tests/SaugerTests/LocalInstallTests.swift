import Foundation
import XCTest
@testable import SaugerCore

final class LocalInstallTests: XCTestCase {
    #if os(Linux)
    func testLocalCertificateAndProfileInteroperateWithOpenSSL() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        func tool(_ args: [String], ok: Bool = true) throws -> Data {
            let task = Process()
            task.currentDirectoryURL = root
            task.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            task.arguments = args
            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = FileHandle.nullDevice
            try task.run()
            let output = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            XCTAssertEqual(task.terminationStatus == 0, ok, args.first ?? "")
            return output
        }
        func publicKey(_ file: String) throws -> Data {
            _ = try tool(["ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", file])
            return try tool(["pkey", "-in", file, "-pubout", "-outform", "DER"]).suffix(65)
        }
        let pair = try LoopbackCertificate.issue(rootPublic: publicKey("ca.key"), serverPublic: publicKey("leaf.key"),
                                                  name: "Temporary test CA", now: Date()) { body in
            try body.write(to: root.appendingPathComponent("body"))
            return try tool(["dgst", "-sha256", "-sign", "ca.key", "body"])
        }
        for (name, data) in [("ca", pair.root), ("leaf", pair.server)] {
            try data.write(to: root.appendingPathComponent(name + ".der"))
            _ = try tool(["x509", "-in", name + ".der", "-inform", "DER", "-out", name + ".pem"])
        }
        _ = try tool(["verify", "-CAfile", "ca.pem", "-purpose", "sslserver", "-verify_ip", "127.0.0.1", "leaf.pem"])
        _ = try tool(["verify", "-CAfile", "ca.pem", "-purpose", "sslserver", "-verify_ip", "127.0.0.2", "leaf.pem"], ok: false)
        for name in InstallHost.names {
            _ = try tool(["verify", "-CAfile", "ca.pem", "-purpose", "sslserver", "-verify_hostname", name, "leaf.pem"])
        }
        _ = try tool(["verify", "-CAfile", "ca.pem", "-verify_hostname", "another.localtest.me", "leaf.pem"], ok: false)
        _ = try tool(["verify", "-CAfile", "ca.pem", "-purpose", "sslclient", "leaf.pem"], ok: false)
        let profile = try LoopbackCertificate.profile(root: pair.root, name: "Local")
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: profile, format: nil) as? [String: Any])
        let payload = try XCTUnwrap(plist["PayloadContent"] as? [[String: Any]])
        XCTAssertEqual(payload.count, 1)
        XCTAssertEqual(payload.first?["PayloadType"] as? String, "com.apple.security.root")
        XCTAssertEqual(payload.first?["PayloadContent"] as? Data, pair.root)
    }
    #endif

    func testManifestOnlyContainsLoopbackAndEscapesMetadata() throws {
        let package = LocalInstallPackage(bytes: Data(0...99), bundleID: "app.aurora7963.honey1287",
                                          version: "2", name: "<A&B>", kind: .development)
        let route = try LocalInstallRoute(package: package, port: 51515)
        let link = try XCTUnwrap(URLComponents(url: route.installURL, resolvingAgainstBaseURL: false))
        XCTAssertEqual(link.scheme, "itms-services")
        XCTAssertEqual(link.queryItems?.first?.value, "download-manifest")
        XCTAssertEqual(link.queryItems?.last?.value, route.manifestURL.absoluteString)
        XCTAssertEqual(route.manifestURL.host, InstallHost.names.first)
        XCTAssertEqual(route.ipaURL.host, route.manifestURL.host)
        XCTAssertNotEqual(route.ipaURL.pathComponents[1], route.manifestURL.pathComponents[1])
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: route.manifest, format: nil) as? [String: Any])
        let items = try XCTUnwrap(plist["items"] as? [[String: Any]])
        XCTAssertEqual(items.count, 1)
        let assets = try XCTUnwrap(items.first?["assets"] as? [[String: String]])
        XCTAssertEqual(assets, [["kind": "software-package", "url": route.ipaURL.absoluteString]])
        let metadata = try XCTUnwrap(items.first?["metadata"] as? [String: String])
        XCTAssertEqual(metadata["title"], package.name)
        XCTAssertEqual(metadata["bundle-version"], package.version)
        XCTAssertEqual(metadata["bundle-identifier"], package.bundleID)
    }

    func testInstallGateRejectsForeignAndChangedExportsBeforeOpeningAnyFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try Workspace(root)
        let registry = LocalRunSessionRegistry.shared
        let created = registry.create(action: "export_signed_ipa", mode: .signedExport, stage: .completed,
                                      workspaceRoot: root, projectName: "fixture", targetPath: ".", bundleID: "org.test.app")
        let record = try XCTUnwrap(registry.update(runID: created.id, workspaceRoot: root) {
            $0.ok = true
            $0.signed = true
            $0.signingVerified = true
            $0.cdHashSHA256 = String(repeating: "a", count: 64)
            $0.artifactSHA256 = String(repeating: "b", count: 64)
        })
        var changed = record
        changed.artifactSHA256 = String(repeating: "c", count: 64)
        do {
            _ = try await LocalInstallPackage.verified(changed, in: workspace)
            XCTFail("modified record admitted")
        } catch { XCTAssertTrue(error.localizedDescription.contains("记录已变更")) }
        let foreign = root.appendingPathComponent("foreign")
        try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: false)
        do {
            _ = try await LocalInstallPackage.verified(record, in: Workspace(foreign))
            XCTFail("cross-project record admitted")
        } catch { XCTAssertTrue(error.localizedDescription.contains("工作区")) }
        changed.signingVerified = false
        do {
            _ = try await LocalInstallPackage.verified(changed, in: workspace)
            XCTFail("unverified record admitted")
        } catch { XCTAssertTrue(error.localizedDescription.contains("独立验签")) }
    }

    func testMockGeneratorContractAndIsolation() throws {
        // Simulate both URL decoding boundaries, including form-style '+' decoding.
        let package = LocalInstallPackage(bytes: Data("FAKE_IPA_DO_NOT_SEND".utf8), bundleID: "org.example.demo",
                                          version: "1.2+3", name: "试验 + % &?#/=", kind: .adHoc)
        let route = try LocalInstallRoute(package: package, port: 1234, mode: .oneTap)
        func decode(_ url: URL) throws -> [String: String] {
            let raw = url.absoluteString.replacingOccurrences(of: "+", with: " ")
            let parts = try XCTUnwrap(URLComponents(string: raw))
            let fields = try XCTUnwrap(parts.queryItems)
            return Dictionary(uniqueKeysWithValues: fields.map { ($0.name, $0.value ?? "") })
        }
        XCTAssertEqual(try decode(route.installURL), ["action": "download-manifest", "url": route.manifestURL.absoluteString])
        XCTAssertEqual(route.manifestURL.scheme, "https")
        XCTAssertEqual(route.manifestURL.host, "api.palera.in")
        XCTAssertEqual(route.manifestURL.path, "/genPlist")
        XCTAssertEqual(try decode(route.manifestURL), ["bundleid": package.bundleID, "name": package.name,
                                                       "version": package.version, "fetchurl": route.ipaURL.absoluteString])
        XCTAssertEqual(route.ipaURL.host, "127.0.0.1")
        XCTAssertEqual(route.ipaURL.scheme, "http")
        XCTAssertTrue(route.manifest.isEmpty)
        XCTAssertFalse(route.installURL.absoluteString.contains("FAKE_IPA"))
        let local = try LocalInstallRoute(package: package, port: 1234)
        XCTAssertFalse(local.installURL.absoluteString.contains("palera"))
        XCTAssertThrowsError(try InstallHost.remoteManifest(package: package, file: URL(string: "http://example.com/file")!))
        XCTAssertThrowsError(try InstallHost.systemURL(route.ipaURL))
        func request(_ path: String, probe: Bool = false) -> Data {
            let tag = probe ? "X-Sauger-Probe: \(route.probeID)\r\n" : ""
            return Data("GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:1234\r\n\(tag)\r\n".utf8)
        }
        XCTAssertNil(route.response(to: request(route.manifestURL.path)))
        XCTAssertNil(route.response(to: request(local.ipaURL.path)))
        let probe = try XCTUnwrap(route.response(to: request(route.ipaURL.path, probe: true)))
        XCTAssertTrue(probe.isProbe)
        let actual = try XCTUnwrap(route.response(to: request(route.ipaURL.path)))
        XCTAssertFalse(actual.isProbe)
        XCTAssertTrue(actual.isIPA)
        XCTAssertEqual(actual.content, package.bytes)
    }

    func testDNSAndTransferAccounting() throws {
        XCTAssertTrue(InstallHost.allowed(["127.0.0.1", "::1"]))
        XCTAssertTrue(InstallHost.allowed(["127.0.0.1"]))
        for answers: Set<String> in [[], ["127.0.0.2"], ["::1", "192.0.2.1"], ["127.0.0.1", "2001:db8::1"]] {
            XCTAssertFalse(InstallHost.allowed(answers))
        }
        XCTAssertEqual(InstallHost.candidates(after: InstallHost.names.first).first, InstallHost.names[1])
        let package = LocalInstallPackage(bytes: Data(0...99), bundleID: "org.example.demo", version: "1", name: "App", kind: .adHoc)
        for host in ["127.0.0.1", "localhost", "example.com", "sauger.lvh.me:443@attacker.invalid"] {
            XCTAssertThrowsError(try LocalInstallRoute(package: package, port: 4444, host: host))
        }
        var coverage = InstallCoverage()
        for interval in [50..<80, 0..<12, 0..<12, 70..<100] { coverage.insert(interval) }
        XCTAssertEqual(coverage.bytes, 62)
        coverage.insert(10..<60)
        XCTAssertEqual(coverage.bytes, 100)
    }

    func testRequestScopeExpirationAndRanges() throws {
        let bytes = Data(0...99)
        let package = LocalInstallPackage(bytes: bytes, bundleID: "com.test.app", version: "1", name: "Demo", kind: .adHoc)
        let route = try LocalInstallRoute(package: package, port: 61234)
        let second = try LocalInstallRoute(package: package, port: 61234)
        func request(_ path: String, method: String = "GET", host: String = "sauger-install.local:61234", extra: String = "") -> Data {
            Data("\(method) \(path) HTTP/1.1\r\nHost: \(host)\r\n\(extra)\r\n".utf8)
        }
        let ipa = route.ipaURL.path
        XCTAssertEqual(route.response(to: request(ipa))?.content, bytes)
        XCTAssertEqual(route.response(to: request(route.manifestURL.path))?.content, route.manifest)
        XCTAssertTrue(try XCTUnwrap(route.response(to: request(ipa, method: "HEAD"))).range.isEmpty)
        for (value, expected) in [("0-31", 0..<32), ("50-", 50..<100), ("-10", 90..<100), ("80-900", 80..<100)] {
            let response = try XCTUnwrap(route.response(to: request(ipa, extra: "Range: bytes=\(value)\r\n")))
            XCTAssertEqual(response.range, expected)
            XCTAssertTrue(String(decoding: response.header, as: UTF8.self).contains("206 Partial Content"))
        }
        XCTAssertNil(route.response(to: request(ipa), now: route.expires))
        XCTAssertNil(second.response(to: request(ipa)))
        for invalid in [request("/"), request(ipa + "?x"), request(ipa + "/.."), request(ipa, method: "POST"),
                        request(ipa, host: "example.com"), request(ipa, extra: "Host: 127.0.0.1:61234\r\n"),
                        request(ipa, extra: "Range: bytes=100-500\r\n"), request(ipa, extra: "Range: bytes=80-5\r\n"),
                        request(ipa, extra: "Range: bytes=0-1,8-9\r\n"), request(ipa, extra: "Content-Length: 1\r\n"),
                        request(ipa, extra: String(repeating: "a", count: 17000))] {
            XCTAssertNil(route.response(to: invalid))
        }
    }
}

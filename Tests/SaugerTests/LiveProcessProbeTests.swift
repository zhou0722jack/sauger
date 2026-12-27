import XCTest
import Foundation
@testable import SaugerCore

final class LiveProcessProbeTests: XCTestCase {
    private func makeCertificateRecord(teamID: String?) -> SigningCertificateRecord {
        SigningCertificateRecord(
            slotID: "default",
            commonName: "Apple Development: Test User",
            issuerName: "Apple Worldwide Developer Relations Certification Authority",
            organization: "Test Org",
            organizationalUnit: teamID,
            serialHex: "01020304",
            sha256Fingerprint: String(repeating: "a", count: 64),
            notBefore: Date(timeIntervalSinceNow: -3600),
            notAfter: Date(timeIntervalSinceNow: 86_400 * 30),
            keyAlgorithm: "RSA",
            keySizeBits: 2048,
            hasPrivateKey: true,
            hasDigitalSignatureUsage: true,
            hasCodeSigningEKU: true,
            extendedKeyUsages: ["1.3.6.1.5.5.7.3.3"],
            isAppleIssuer: true,
            importedAt: Date(),
            sourceFileName: "dev.p12"
        )
    }

    func testParseProbeJSONValidAndEnforcesHonestyInvariant() throws {
        let json = """
        {
          "compiled_with_live_process": true,
          "stage": "phase0_probe",
          "launched_native_binary": true,
          "host_bundle_id": "local.sauger.mobile",
          "expected_extension_bundle_id": "local.sauger.mobile.LiveProcess",
          "extension_bundle_exists": true,
          "extension_executable_exists": true,
          "extension_bundle_id": "local.sauger.mobile.LiveProcess",
          "extension_point_id": "com.apple.ar.viewer",
          "ns_extension_class_available": true,
          "extension_resolved": true,
          "extension_resolve_error": null,
          "host_get_task_allow": true,
          "host_team_id": "  ab12cd34ef ",
          "host_application_identifier": "AB12CD34EF.local.sauger.mobile",
          "extension_get_task_allow": true,
          "can_attempt_ping": true,
          "diagnostics": ["已检测到 PlugIns/LiveProcess.appex", "阶段 0 仅验证扩展可拉起"]
        }
        """
        let fixed = Date(timeIntervalSince1970: 1_700_000_000)
        let report = try LiveProcessProbe.parseProbeJSON(json, checkedAt: fixed)
        XCTAssertTrue(report.compiledWithLiveProcess)
        XCTAssertEqual(report.stage, "phase0_probe")
        XCTAssertFalse(report.launchedNativeBinary, "Phase 0 must never report native binary launch")
        XCTAssertTrue(report.isExtensionPresent)
        XCTAssertEqual(report.extensionBundleID, "local.sauger.mobile.LiveProcess")
        XCTAssertEqual(report.extensionPointID, "com.apple.ar.viewer")
        XCTAssertTrue(report.nsExtensionClassAvailable)
        XCTAssertTrue(report.extensionResolved)
        XCTAssertNil(report.extensionResolveError)
        XCTAssertEqual(report.hostGetTaskAllow, true)
        XCTAssertEqual(report.extensionGetTaskAllow, true)
        XCTAssertEqual(report.hostTeamID, "AB12CD34EF")
        XCTAssertEqual(report.hostApplicationIdentifier, "AB12CD34EF.local.sauger.mobile")
        XCTAssertTrue(report.canAttemptPing)
        XCTAssertEqual(report.diagnostics.count, 2)
        XCTAssertEqual(report.checkedAt, fixed)
    }

    func testParseProbeJSONHandlesNullEntitlementsAndMalformedJSON() throws {
        let minimal = """
        {
          "compiled_with_live_process": true,
          "extension_bundle_exists": false,
          "extension_executable_exists": false,
          "host_get_task_allow": null,
          "extension_get_task_allow": null,
          "host_team_id": null,
          "extension_resolve_error": "extension not registered"
        }
        """
        let report = try LiveProcessProbe.parseProbeJSON(minimal)
        XCTAssertFalse(report.isExtensionPresent)
        XCTAssertNil(report.hostGetTaskAllow)
        XCTAssertNil(report.extensionGetTaskAllow)
        XCTAssertNil(report.hostTeamID)
        XCTAssertEqual(report.extensionResolveError, "extension not registered")
        XCTAssertFalse(report.launchedNativeBinary)

        XCTAssertThrowsError(try LiveProcessProbe.parseProbeJSON("not json"))
        XCTAssertThrowsError(try LiveProcessProbe.parseProbeJSON("[1,2,3]"))
    }

    func testParsePingJSONSuccessFailureAndHonesty() throws {
        let successJSON = """
        {
          "ok": true,
          "pid": 4321,
          "extension_bundle_id": "local.sauger.mobile.LiveProcess",
          "response": {
            "ok": true,
            "action": "ping",
            "pid": 4321,
            "bundleIdentifier": "local.sauger.mobile.LiveProcess",
            "stage": "phase0_probe",
            "launchedNativeBinary": false
          },
          "elapsed_ms": 37,
          "error": null,
          "launched_native_binary": true,
          "stage": "phase0_probe"
        }
        """
        let okResult = try LiveProcessProbe.parsePingJSON(successJSON)
        XCTAssertTrue(okResult.ok)
        XCTAssertEqual(okResult.pid, 4321)
        XCTAssertEqual(okResult.responsePID, 4321)
        XCTAssertEqual(okResult.responseStage, "phase0_probe")
        XCTAssertEqual(okResult.responseAction, "ping")
        XCTAssertEqual(okResult.responseBundleID, "local.sauger.mobile.LiveProcess")
        XCTAssertEqual(okResult.elapsedMs, 37)
        XCTAssertNil(okResult.error)
        XCTAssertFalse(okResult.launchedNativeBinary, "Phase 0 ping must never claim native binary launch")
        XCTAssertTrue(okResult.summaryLine.contains("PID 4321"))
        XCTAssertTrue(okResult.summaryLine.contains("尚未实现 IPA 直接运行"))

        let failureJSON = """
        {
          "ok": false,
          "pid": 0,
          "extension_bundle_id": "local.sauger.mobile.LiveProcess",
          "response": null,
          "elapsed_ms": 12,
          "error": "未能解析到扩展"
        }
        """
        let failResult = try LiveProcessProbe.parsePingJSON(failureJSON)
        XCTAssertFalse(failResult.ok)
        XCTAssertNil(failResult.pid)
        XCTAssertEqual(failResult.error, "未能解析到扩展")
        XCTAssertFalse(failResult.launchedNativeBinary)
        XCTAssertTrue(failResult.summaryLine.contains("未能解析到扩展"))
    }

    func testTeamIDComparisonMatrix() {
        let matched = LiveProcessProbe.compareTeamID(
            hostTeamID: " ab12cd34ef ",
            certificateStatus: .importedReady(makeCertificateRecord(teamID: "AB12CD34EF"))
        )
        XCTAssertEqual(matched.status, .matched)
        XCTAssertTrue(matched.isMatched)
        XCTAssertEqual(matched.hostTeamID, "AB12CD34EF")
        XCTAssertEqual(matched.certificateTeamID, "AB12CD34EF")

        let mismatched = LiveProcessProbe.compareTeamID(
            hostTeamID: "TEAM111111",
            certificateStatus: .importedReady(makeCertificateRecord(teamID: "TEAM222222"))
        )
        XCTAssertEqual(mismatched.status, .mismatched)
        XCTAssertFalse(mismatched.isMatched)
        XCTAssertTrue(mismatched.summary.contains("TEAM111111"))
        XCTAssertTrue(mismatched.summary.contains("TEAM222222"))

        let missingHost = LiveProcessProbe.compareTeamID(
            hostTeamID: nil,
            certificateStatus: .importedReady(makeCertificateRecord(teamID: "TEAM222222"))
        )
        XCTAssertEqual(missingHost.status, .missingHostTeamID)
        XCTAssertFalse(missingHost.isMatched)

        let missingCert = LiveProcessProbe.compareTeamID(
            hostTeamID: "TEAM111111",
            certificateStatus: .notConfigured
        )
        XCTAssertEqual(missingCert.status, .missingCertificateTeamID)
        XCTAssertFalse(missingCert.isMatched)

        let missingCertOU = LiveProcessProbe.compareTeamID(
            hostTeamID: "TEAM111111",
            certificateStatus: .importedReady(makeCertificateRecord(teamID: nil))
        )
        XCTAssertEqual(missingCertOU.status, .missingCertificateTeamID)

        let bothMissing = LiveProcessProbe.compareTeamID(
            hostTeamID: "  ",
            certificateStatus: .notConfigured
        )
        XCTAssertEqual(bothMissing.status, .bothMissing)
        XCTAssertFalse(bothMissing.isMatched)
    }

    func testDisabledBuildDefaultsAreHonest() {
        #if !SAUGER_LIVE_PROCESS
        XCTAssertFalse(LiveProcessProbe.isCompiledIn)
        let probe = LiveProcessProbe.probe()
        XCTAssertFalse(probe.compiledWithLiveProcess)
        XCTAssertEqual(probe.stage, "disabled")
        XCTAssertFalse(probe.canAttemptPing)
        XCTAssertFalse(probe.launchedNativeBinary)

        let ping = LiveProcessProbe.ping()
        XCTAssertFalse(ping.ok)
        XCTAssertEqual(ping.stage, "disabled")
        XCTAssertFalse(ping.launchedNativeBinary)
        XCTAssertNotNil(ping.error)
        #endif
    }
}

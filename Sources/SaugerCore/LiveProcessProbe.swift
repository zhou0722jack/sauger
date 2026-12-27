import Foundation
#if SAUGER_LIVE_PROCESS && os(iOS)
import DeviceShell
#endif

/// Result of comparing the running host app's Team ID with the Team ID of the
/// imported P12 signing certificate stored in Keychain.
enum LiveProcessTeamIDMatchStatus: String, Codable, Equatable, Sendable {
    case matched
    case mismatched
    case missingHostTeamID = "missing_host_team_id"
    case missingCertificateTeamID = "missing_certificate_team_id"
    case bothMissing = "both_missing"
}

struct LiveProcessTeamIDComparison: Equatable, Sendable {
    let status: LiveProcessTeamIDMatchStatus
    let hostTeamID: String?
    let certificateTeamID: String?
    let summary: String

    var isMatched: Bool { status == .matched }
}

/// Phase 0 diagnostic report for the optional LiveProcess.appex extension shell.
/// Strict honesty invariant: `launchedNativeBinary` is ALWAYS `false` in Phase 0.
struct LiveProcessProbeReport: Codable, Equatable, Sendable {
    let compiledWithLiveProcess: Bool
    let stage: String
    let launchedNativeBinary: Bool
    let hostBundleID: String
    let expectedExtensionBundleID: String
    let extensionBundleExists: Bool
    let extensionExecutableExists: Bool
    let extensionBundleID: String
    let extensionPointID: String
    let nsExtensionClassAvailable: Bool
    let extensionResolved: Bool
    let extensionResolveError: String?
    let hostGetTaskAllow: Bool?
    let hostTeamID: String?
    let hostApplicationIdentifier: String?
    let extensionGetTaskAllow: Bool?
    let canAttemptPing: Bool
    let diagnostics: [String]
    let checkedAt: Date

    var isExtensionPresent: Bool {
        extensionBundleExists && extensionExecutableExists
    }

    func compareTeamID(certificateStatus: SigningCertificateStatus) -> LiveProcessTeamIDComparison {
        LiveProcessProbe.compareTeamID(hostTeamID: hostTeamID, certificateStatus: certificateStatus)
    }

    func compareTeamID(certificateTeamID: String?) -> LiveProcessTeamIDComparison {
        LiveProcessProbe.compareTeamID(hostTeamID: hostTeamID, certificateTeamID: certificateTeamID)
    }
}

/// Phase 0 extension ping result. Verifies only that LiveProcess.appex can be
/// launched via NSExtension and answer a `ping` request — never reports a native IPA launch.
struct LiveProcessPingResult: Codable, Equatable, Sendable {
    let ok: Bool
    let pid: Int?
    let extensionBundleID: String
    let responseStage: String?
    let responseBundleID: String?
    let responsePID: Int?
    let responseAction: String?
    let elapsedMs: Int
    let error: String?
    let launchedNativeBinary: Bool
    let stage: String
    let checkedAt: Date

    var summaryLine: String {
        if ok {
            let pidLabel = (pid ?? responsePID).map { "PID \($0)" } ?? "PID 未知"
            return "阶段 0 扩展探针成功（\(pidLabel) · \(elapsedMs) ms）；仅验证扩展可拉起，尚未实现 IPA 直接运行"
        }
        return "阶段 0 扩展探针未通过：\(error ?? "未知错误")（\(elapsedMs) ms）"
    }
}

enum LiveProcessProbe {
    static var isCompiledIn: Bool {
        #if SAUGER_LIVE_PROCESS
        return true
        #else
        return false
        #endif
    }

    static func normalizeTeamID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    static func compareTeamID(hostTeamID: String?, certificateStatus: SigningCertificateStatus) -> LiveProcessTeamIDComparison {
        compareTeamID(hostTeamID: hostTeamID, certificateTeamID: certificateStatus.record?.organizationalUnit)
    }

    static func compareTeamID(hostTeamID: String?, certificateTeamID: String?) -> LiveProcessTeamIDComparison {
        let host = normalizeTeamID(hostTeamID)
        let cert = normalizeTeamID(certificateTeamID)
        switch (host, cert) {
        case let (h?, c?):
            if h == c {
                return LiveProcessTeamIDComparison(
                    status: .matched,
                    hostTeamID: h,
                    certificateTeamID: c,
                    summary: "宿主与 P12 证书 Team ID 一致（\(h)）"
                )
            }
            return LiveProcessTeamIDComparison(
                status: .mismatched,
                hostTeamID: h,
                certificateTeamID: c,
                summary: "Team ID 不一致：宿主 \(h) ≠ 证书 \(c)（后续容器重签需使用同一 Team ID）"
            )
        case (nil, let c?):
            return LiveProcessTeamIDComparison(
                status: .missingHostTeamID,
                hostTeamID: nil,
                certificateTeamID: c,
                summary: "未读取到宿主 Team ID（已导入证书 Team ID：\(c)）"
            )
        case (let h?, nil):
            return LiveProcessTeamIDComparison(
                status: .missingCertificateTeamID,
                hostTeamID: h,
                certificateTeamID: nil,
                summary: "宿主 Team ID 为 \(h)，尚未导入含 OU/Team ID 的 P12 签名证书"
            )
        case (nil, nil):
            return LiveProcessTeamIDComparison(
                status: .bothMissing,
                hostTeamID: nil,
                certificateTeamID: nil,
                summary: "尚未读取到宿主 Team ID，且未导入 P12 签名证书"
            )
        }
    }

    static func disabledReport(checkedAt: Date = Date()) -> LiveProcessProbeReport {
        LiveProcessProbeReport(
            compiledWithLiveProcess: false,
            stage: "disabled",
            launchedNativeBinary: false,
            hostBundleID: "",
            expectedExtensionBundleID: "",
            extensionBundleExists: false,
            extensionExecutableExists: false,
            extensionBundleID: "",
            extensionPointID: "",
            nsExtensionClassAvailable: false,
            extensionResolved: false,
            extensionResolveError: nil,
            hostGetTaskAllow: nil,
            hostTeamID: nil,
            hostApplicationIdentifier: nil,
            extensionGetTaskAllow: nil,
            canAttemptPing: false,
            diagnostics: [
                "当前构建未启用 SAUGER_LIVE_PROCESS（请使用 -LiveProcess 构建并在 iOS 真机测试）。",
                "阶段 0 仅验证扩展可拉起，尚未实现 IPA 直接运行。"
            ],
            checkedAt: checkedAt
        )
    }

    static func disabledPingResult(checkedAt: Date = Date()) -> LiveProcessPingResult {
        LiveProcessPingResult(
            ok: false,
            pid: nil,
            extensionBundleID: "",
            responseStage: nil,
            responseBundleID: nil,
            responsePID: nil,
            responseAction: nil,
            elapsedMs: 0,
            error: "当前构建未启用 SAUGER_LIVE_PROCESS，仅支持在 -LiveProcess iOS 构建中拉起阶段 0 扩展探针。",
            launchedNativeBinary: false,
            stage: "disabled",
            checkedAt: checkedAt
        )
    }

    static func parseProbeJSON(_ json: String, checkedAt: Date = Date()) throws -> LiveProcessProbeReport {
        guard let data = json.data(using: .utf8),
              let raw = try JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            throw Failure("无法解析 LiveProcess 探针 JSON")
        }

        func boolValue(_ key: String) -> Bool {
            (raw[key] as? Bool) ?? ((raw[key] as? NSNumber)?.boolValue ?? false)
        }
        func optionalBool(_ key: String) -> Bool? {
            guard let val = raw[key], !(val is NSNull) else { return nil }
            if let b = val as? Bool { return b }
            if let n = val as? NSNumber { return n.boolValue }
            return nil
        }
        func stringValue(_ key: String) -> String {
            (raw[key] as? String) ?? ""
        }
        func optionalString(_ key: String) -> String? {
            guard let s = raw[key] as? String, !s.isEmpty else { return nil }
            return s
        }

        let diagnostics = (raw["diagnostics"] as? [Any])?.compactMap { $0 as? String } ?? []

        return LiveProcessProbeReport(
            compiledWithLiveProcess: boolValue("compiled_with_live_process"),
            stage: optionalString("stage") ?? "phase0_probe",
            // Honesty invariant: Phase 0 probe can NEVER claim native binary launch.
            launchedNativeBinary: false,
            hostBundleID: stringValue("host_bundle_id"),
            expectedExtensionBundleID: stringValue("expected_extension_bundle_id"),
            extensionBundleExists: boolValue("extension_bundle_exists"),
            extensionExecutableExists: boolValue("extension_executable_exists"),
            extensionBundleID: stringValue("extension_bundle_id"),
            extensionPointID: stringValue("extension_point_id"),
            nsExtensionClassAvailable: boolValue("ns_extension_class_available"),
            extensionResolved: boolValue("extension_resolved"),
            extensionResolveError: optionalString("extension_resolve_error"),
            hostGetTaskAllow: optionalBool("host_get_task_allow"),
            hostTeamID: normalizeTeamID(optionalString("host_team_id")),
            hostApplicationIdentifier: optionalString("host_application_identifier"),
            extensionGetTaskAllow: optionalBool("extension_get_task_allow"),
            canAttemptPing: boolValue("can_attempt_ping"),
            diagnostics: diagnostics,
            checkedAt: checkedAt
        )
    }

    static func parsePingJSON(_ json: String, checkedAt: Date = Date()) throws -> LiveProcessPingResult {
        guard let data = json.data(using: .utf8),
              let raw = try JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            throw Failure("无法解析 LiveProcess Ping 响应 JSON")
        }

        let ok = (raw["ok"] as? Bool) ?? ((raw["ok"] as? NSNumber)?.boolValue ?? false)
        let rawPID = (raw["pid"] as? Int) ?? (raw["pid"] as? NSNumber)?.intValue
        let pid = (rawPID ?? 0) > 0 ? rawPID : nil
        let extBundleID = (raw["extension_bundle_id"] as? String) ?? ""
        let elapsedMs = max(0, (raw["elapsed_ms"] as? Int) ?? (raw["elapsed_ms"] as? NSNumber)?.intValue ?? 0)
        let errorMsg: String? = {
            guard let s = raw["error"] as? String, !s.isEmpty else { return nil }
            return s
        }()
        let stage = (raw["stage"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "phase0_probe"

        let responseDict = raw["response"] as? [String: Any]
        let responseStage = responseDict?["stage"] as? String
        let responseBundleID = responseDict?["bundleIdentifier"] as? String
        let rawRespPID = (responseDict?["pid"] as? Int) ?? (responseDict?["pid"] as? NSNumber)?.intValue
        let responsePID = (rawRespPID ?? 0) > 0 ? rawRespPID : nil
        let responseAction = responseDict?["action"] as? String

        return LiveProcessPingResult(
            ok: ok,
            pid: pid ?? responsePID,
            extensionBundleID: extBundleID,
            responseStage: responseStage,
            responseBundleID: responseBundleID,
            responsePID: responsePID,
            responseAction: responseAction,
            elapsedMs: elapsedMs,
            error: errorMsg,
            // Honesty invariant: Phase 0 ping NEVER represents native app launch.
            launchedNativeBinary: false,
            stage: stage,
            checkedAt: checkedAt
        )
    }

    static func probe(now: Date = Date()) -> LiveProcessProbeReport {
        #if SAUGER_LIVE_PROCESS && os(iOS)
        guard let raw = sg_liveprocess_probe_json() else {
            return LiveProcessProbeReport(
                compiledWithLiveProcess: true,
                stage: "phase0_probe",
                launchedNativeBinary: false,
                hostBundleID: Bundle.main.bundleIdentifier ?? "",
                expectedExtensionBundleID: "",
                extensionBundleExists: false,
                extensionExecutableExists: false,
                extensionBundleID: "",
                extensionPointID: "",
                nsExtensionClassAvailable: false,
                extensionResolved: false,
                extensionResolveError: "sg_liveprocess_probe_json 返回空指针",
                hostGetTaskAllow: nil,
                hostTeamID: nil,
                hostApplicationIdentifier: nil,
                extensionGetTaskAllow: nil,
                canAttemptPing: false,
                diagnostics: ["宿主桥接 sg_liveprocess_probe_json 未返回数据。", "阶段 0 仅验证扩展可拉起，尚未实现 IPA 直接运行。"],
                checkedAt: now
            )
        }
        defer { free(raw) }
        let text = String(cString: raw)
        do {
            return try parseProbeJSON(text, checkedAt: now)
        } catch {
            return LiveProcessProbeReport(
                compiledWithLiveProcess: true,
                stage: "phase0_probe",
                launchedNativeBinary: false,
                hostBundleID: Bundle.main.bundleIdentifier ?? "",
                expectedExtensionBundleID: "",
                extensionBundleExists: false,
                extensionExecutableExists: false,
                extensionBundleID: "",
                extensionPointID: "",
                nsExtensionClassAvailable: false,
                extensionResolved: false,
                extensionResolveError: error.localizedDescription,
                hostGetTaskAllow: nil,
                hostTeamID: nil,
                hostApplicationIdentifier: nil,
                extensionGetTaskAllow: nil,
                canAttemptPing: false,
                diagnostics: ["解析探针输出失败：\(error.localizedDescription)", "阶段 0 仅验证扩展可拉起，尚未实现 IPA 直接运行。"],
                checkedAt: now
            )
        }
        #else
        return disabledReport(checkedAt: now)
        #endif
    }

    static func ping(now: Date = Date()) -> LiveProcessPingResult {
        #if SAUGER_LIVE_PROCESS && os(iOS)
        guard let raw = sg_liveprocess_ping_json() else {
            return LiveProcessPingResult(
                ok: false,
                pid: nil,
                extensionBundleID: "",
                responseStage: nil,
                responseBundleID: nil,
                responsePID: nil,
                responseAction: nil,
                elapsedMs: 0,
                error: "sg_liveprocess_ping_json 返回空指针",
                launchedNativeBinary: false,
                stage: "phase0_probe",
                checkedAt: now
            )
        }
        defer { free(raw) }
        let text = String(cString: raw)
        do {
            return try parsePingJSON(text, checkedAt: now)
        } catch {
            return LiveProcessPingResult(
                ok: false,
                pid: nil,
                extensionBundleID: "",
                responseStage: nil,
                responseBundleID: nil,
                responsePID: nil,
                responseAction: nil,
                elapsedMs: 0,
                error: "解析 Ping 响应失败：\(error.localizedDescription)",
                launchedNativeBinary: false,
                stage: "phase0_probe",
                checkedAt: now
            )
        }
        #else
        return disabledPingResult(checkedAt: now)
        #endif
    }
}

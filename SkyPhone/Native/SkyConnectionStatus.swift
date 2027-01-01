import Foundation
import CellUse
import CellUseRuntime
import DeviceHubCore
import DeviceHubTransport

/// Only closed enums and counters cross the diagnostics/UI boundary. Never
/// include device names, identifiers, endpoint addresses, PINs or error text.
struct SkyConnectionStatus {
    var stage: SaugerConnectionStage = .route
    var retry = 0
    var pairedThisTime = false
    var receivedFrame = false
    var reachedReady = false
    var foregroundRequired = false
    var libraryMismatch = false
    private(set) var firstFailure: String?
    private(set) var lastFailure: String?
    private(set) var nativeRetries = 0
    private(set) var timedOut = false
    private var displayHint: String?
    private var localEvidence: SkyInspectionEvidence?

    mutating func beginRetry() {
        receivedFrame = false
        displayHint = nil
        stage = .route
    }

    // NativeSessionFailure validates *both* attempts against DeviceHub's
    // closed vocabulary. No free-form Error, PIN, URL or device metadata.
    mutating func record(_ issue: PhoneSetupIssue, native: NativeSessionFailure?,
                         hub: DeviceHubError?, timeout: Bool, eof: Bool) {
        if let native {
            if let code = native.firstCode, let phase = native.firstStage {
                append(code, phase, timeout:native.firstTimeout)
            }
            nativeRetries += Int(native.retryCount)
            switch native.stage {
            case "keyboard_create", "keyboard_input": stage = .keyboard
            case "rotation": stage = .orientation
            case "display_info", "display_connect", "display_reconnect", "display_request",
                 "display_response", "display_field_missing", "display_field_invalid", "display_selection":
                stage = .displayInfo
                switch native.stage {
                case "display_connect", "display_reconnect":
                    displayHint = "无法连接显示信息服务。请保持设备解锁，检查本机回环和开发者服务。"
                case "display_request":
                    displayHint = native.timeout || timeout
                        ? "显示信息请求超时。请保持设备亮屏，在前台重试。"
                        : "显示信息请求失败。请复制下方诊断，检查开发者服务。"
                case "display_response", "display_field_missing", "display_field_invalid":
                    switch native.code {
                    case "display_integrated_backlight":
                        displayHint = "内置屏幕未报告背光和活动状态。已禁用输入，无需重复配对。可在独立测试版选择「仅自检本人设备画面」。"
                    case "display_wireless_backlight":
                        displayHint = "无线副屏未报告背光和活动状态。请结束投屏后重试。"
                    default:
                        displayHint = "系统返回的显示信息不完整或格式不兼容。请复制下方诊断。"
                    }
                case "display_selection":
                    switch native.code {
                    case "display_mirrored":
                        displayHint = "发现镜像显示，已停止自检和输入。请断开投屏或镜像。"
                    case "display_check_orientation", "display_orientation":
                        displayHint = "内屏与方向服务不一致。请关闭方向锁，立起设备，保持正向竖屏或 iPad 左右横屏后重试。"
                    case "display_check_direction":
                        displayHint = "界面与设备朝向不一致。请关闭方向锁，等画面转正后重新确认。"
                    case "display_check_dimensions":
                        displayHint = "画面宽高与设备方向不符。请停止旋转，恢复全屏后重试。"
                    case "display_check_changed":
                        displayHint = "两次采样期间显示目标或状态变化，已丢弃画面。"
                    case "display_check_expired":
                        displayHint = "未能在有效期内确认前台刷新和新画面，已停止自检。"
                    case "display_state_conflict":
                        displayHint = "屏幕活动状态与背光状态冲突。请保持亮屏，结束投屏后重试。"
                    case "display_no_active":
                        displayHint = "没有可确认处于活动状态的内置屏幕。请解锁并保持亮屏后重试。"
                    default:
                        displayHint = "无法确认唯一可用的内置屏幕。请保持亮屏，断开外接显示或投屏后重试。"
                    }
                default: displayHint = nil
                }
            case "touch_input", "universal_hid", "indigo_hid", "input", "png_input": stage = .input
            case "screenshot", "screenshot_attempt": stage = .screenshot
            default: break
            }
            append(native.code, native.stage, timeout:timeout || native.timeout ||
                   native.stage == "pair_verify_timeout" || native.code.hasSuffix("_timeout"))
        } else if eof && lastFailure != nil {
            return
        } else {
            // Both enums are payload-free. Never stringify the underlying Error.
            let code = hub.map { String(describing:$0) } ?? (eof ? "streamEnded" : String(describing:issue))
            if timeout && issue == .screenUnavailable && !receivedFrame &&
                [.display,.screenshot,.firstFrame].contains(stage) { stage = .firstFrame }
            append(code, stage.rawValue, timeout:timeout || hub == .pairingTimedOut)
        }
    }

    private mutating func append(_ code: String, _ phase: String, timeout: Bool) {
        if timeout { timedOut = true }
        let detail = phase + "/" + code + (timeout ? "（超时）" : "")
        if firstFailure == nil { firstFailure = detail }
        lastFailure = detail
    }

    mutating func inspectionFailure(_ reason: SkyInspectionIssue, evidence: SkyInspectionEvidence) {
        stage = .displayInfo
        displayHint = reason.message
        localEvidence = evidence
        append(reason.rawValue, "local_check", timeout:reason == .expired)
    }

    mutating func advance(_ next: SaugerConnectionStage) {
        // A bare EOF has no diagnosis of its own. Retain the last gate reached.
        if next == .streamEnded { return }
        stage = next
        if next == .saved { pairedThisTime = true }
    }

    var title: String {
        switch stage {
        case .route: return "校验本机回环"
        case .storage: return "读取本机配对"
        case .pairing: return "系统带码配对"
        case .saved: return "配对已保存"
        case .discovery: return "发现已配对设备"
        case .verification: return "验证配对身份"
        case .transport: return "建立安全连接"
        case .services: return "发现开发者服务"
        case .developer: return "检查开发者模式和镜像"
        case .notPrepared: return "设备尚未准备"
        case .incompleteServices: return "开发者服务不完整"
        case .preparationUnknown: return "准备状态不明"
        case .display: return "打开输入服务"
        case .input: return "触控与输入服务"
        case .orientation: return "设备方向服务"
        case .keyboard: return "键盘服务"
        case .displayInfo: return "读取显示信息"
        case .screenshot: return "获取截图"
        case .firstFrame: return "等待首张画面"
        case .touch: return "等待触控就绪"
        case .ready: return "设备已准备，画面与触控就绪"
        case .streamEnded: return "设备会话已结束"
        case .secureFailure: return "设备安全连接"
        }
    }

    func mayRetry(_ issue: PhoneSetupIssue) -> Bool {
        guard !reachedReady, retry < 1, !foregroundRequired, !libraryMismatch else { return false }
        switch issue {
        case .unreachable: return stage == .discovery || stage == .verification
        case .connectionLost, .screenUnavailable, .inputUnavailable:
            return ![.pairing,.storage,.route].contains(stage)
        default: return false
        }
    }

    func explanation(_ issue: PhoneSetupIssue) -> String {
        if libraryMismatch { return "当前原生库不支持所需的本机来源或准备状态校验，已拒绝连接。请更新安装版本。" }
        if foregroundRequired { return "请解锁并回到 Sauger 前台，等系统共享完全结束后再连接。" }
        let hint: String
        switch issue {
        case .tunnel: hint = "可手动开启本机回环，或使用兼容的外部回环。"
        case .pairing:
            hint = stage == .pairing
                ? "带码配对未完成或等待已结束。请保持本机解锁，在系统设置中选择 Sauger 并输入本轮配对码，完成后立即返回。"
                : "未通过设备身份验证。请检查本机配对记录。"
        case .developerMode: hint = "请在「设置 → 隐私与安全性 → 开发者模式」启用并完成系统重启确认。"
        case .unlockPhone: hint = "请解锁本机，保持亮屏，并回到 Sauger 重试。"
        case .prepareServices:
            switch stage {
            case .notPrepared:
                hint = "未检测到开发者镜像登记、挂载或控制服务。请先用 Mac 上兼容的 Xcode 完成设备准备，再返回重新检查。"
            case .incompleteServices:
                hint = "截图、方向或输入服务尚未齐备。请保持解锁并重新检查，若仍不完整，请用 Mac 上兼容的 Xcode 检查设备。无需先清除配对。"
            default: hint = "暂时无法确认开发者服务状态。请解锁后重新检查。"
            }
        case .localNetwork: hint = "请在「设置 → 隐私与安全性 → 本地网络」允许 Sauger，再重试。"
        case .unreachable: hint = "未找到可验证的本机。请检查 Wi-Fi、本地网络权限和本机回环。"
        case .anotherSession: hint = "设备正在被其他连接使用。请先结束另一设备控制会话，再重试。"
        case .incompatibleRuntime: hint = stage == .preparationUnknown
            ? "系统未返回可识别的开发者状态。请重新检查，必要时通过 Mac 上兼容的 Xcode 核实。"
            : "系统服务版本不匹配。请检查当前系统、Xcode 和 Sauger 的版本。"
        case .screenUnavailable:
            hint = stage == .developer
                ? "等待开发者服务检查超时。请用兼容的 Xcode 检查本机准备状态，再重新发现。"
                : "没有收到新画面。请解锁设备，保持屏幕点亮和方向稳定，再检查开发者服务。"
        case .inputUnavailable: hint = "画面和触控尚未同时就绪。请保持全屏和方向稳定，检查开发者模式及设备连接，回到前台重试。"
        case .portraitRequired: hint = "画面方向或尺寸未通过核对。请恢复全屏，保持正向竖屏或 iPad 左右横屏后重新连接。"
        case .invalidSelection: hint = "未找到唯一匹配的本机记录。请断开并核实配对是否保存、是否包含多台设备，再决定是否替换。"
        case .connectionLost:
            hint = "连接中断，已停止操作。请检查本机回环。"
        case .failed:
            switch stage {
            case .storage: hint = "无法确认配对记录已保存。请先解锁，确认安装版本可访问原有钥匙串，再重新发现。"
            case .pairing: hint = "系统配对未完成。请检查本地网络权限、开发者模式并从本机选择 Sauger。"
            case .secureFailure, .verification: hint = "无法验证连接，请保持解锁并检查本机回环。"
            case .transport, .services: hint = "请检查本机回环、系统版本和开发者模式。"
            case .developer, .preparationUnknown:
                hint = "无法可靠读取开发者状态。请保持解锁并检查本机回环，必要时用 Xcode 核实。"
            case .orientation: hint = "请立起设备，保持正向竖屏或 iPad 左右横屏后重试。"
            case .displayInfo: hint = displayHint ?? "请解锁并检查开发者服务。"
            case .keyboard,.input,.display,.screenshot,.firstFrame,.touch:
                hint = "请解锁并检查开发者服务。"
            default: hint = "连接失败，请检查本机回环和开发者服务。"
            }
        }
        return title + " · " + hint
    }

    var diagnostic: String {
        var text = "本次配对\(pairedThisTime ? "已保存" : "未新增") · 首帧\(receivedFrame ? "已收到" : "未收到") · 就绪\(reachedReady ? "是" : "否") · 重连 \(retry) · 服务重试 \(nativeRetries)"
        if timedOut {
            text += lastFailure?.hasSuffix("（超时）") == true ? " · 最后一步超时" : " · 先前发生超时"
        }
        if let firstFailure, let lastFailure {
            text += "\n首次 \(firstFailure)\n最后 \(lastFailure)"
        }
        if let localEvidence { text += "\n" + localEvidence.summary }
        return text
    }
}

// A closed description of a failed inspection. No identifiers, exact panel
// dimensions, challenge bits, sample values, clocks or captured content.
struct SkyInspectionEvidence {
    enum Step: String { case setup, layout, first, second }
    enum Direction: String { case unknown, portrait, inverted, left, right }
    enum Grid: String { case unknown, standard, scaled }
    var step = Step.setup
    var direction = Direction.unknown
    var grid = Grid.unknown
    var summary: String { "自检阶段 \(step.rawValue) · 方向 \(direction.rawValue) · 像素 \(grid.rawValue)" }
}

enum SkyInspectionIssue: String, Error {
    case locked, foreground, brightness, mirrored, orientation, expired, target, input, pairing, cancelled
    case external, captured, inverted, phoneLandscape, window, coordinates, scale, unstable
    case changed, direction, dimensions, decode, pattern, refresh
    case hostDetached, anchorChanged, hostHidden, sceneInactive, multipleScenes
    case screenChanged, resizing, coverDetached, coverMoved, coverHidden
    var message: String {
        switch self {
        case .locked: return "请解锁本机，回到前台重新授权自检。"
        case .foreground: return "请只保留本应用一个活动窗口，回到前台重新确认。"
        case .brightness: return "请调高本机亮度并保持亮屏后重试。"
        case .external: return "无法确认唯一内屏。请断开外接显示器和无线副屏后重试。"
        case .mirrored: return "请结束屏幕镜像后重新确认。"
        case .captured: return "无法排除录屏或共享。请停止录屏、投屏和共享后重试。"
        case .orientation: return "界面方向尚未确定。请关闭方向锁，等旋转结束后重试。"
        case .inverted: return "不支持倒竖屏。请转为正向竖屏或 iPad 左右横屏。"
        case .phoneLandscape: return "横屏自检仅支持 iPad。请将手机转回正向竖屏。"
        case .window: return "窗口未铺满内屏。请退出分屏、浮窗或台前调度，恢复全屏。"
        case .coordinates: return "场景与屏幕坐标不一致。请退出窗口模式，等旋转结束再试。"
        case .scale: return "无法核对显示缩放和原生像素。请在显示设置中恢复默认缩放再试。"
        case .unstable: return "窗口布局仍在变化。请等画面稳定后重试。"
        case .changed: return "自检时方向、窗口或缩放改变。请固定方向并恢复全屏后重新确认。"
        case .hostDetached,.anchorChanged: return "发起自检的页面或窗口已改变。请返回控制页重新确认。"
        case .hostHidden: return "发起窗口不可完全看见。请恢复全屏后重试。"
        case .sceneInactive,.multipleScenes: return "无法确认唯一活动场景。请只保留一个全屏控制页。"
        case .screenChanged: return "发起自检的显示屏已改变。请回到本机内屏重新授权。"
        case .resizing: return "正在调整窗口大小。请恢复全屏再试。"
        case .coverDetached,.coverMoved,.coverHidden: return "测试画布已离开原窗口、移动或隐藏。请恢复全屏后重试。"
        case .direction: return "本轮画面与界面方向不一致。请解除方向锁，保持设备直立后重试。"
        case .dimensions: return "画面尺寸与已核验的像素网格不一致。请恢复全屏和默认显示缩放再试。"
        case .decode: return "无法读取图案采样点。请保持全屏，重新自检。"
        case .pattern: return "本轮随机图案不匹配。请关闭遮挡，核实配对目标后重新确认。"
        case .refresh: return "前台刷新中断。请保持亮屏并留在本页重新确认。"
        case .expired: return "测试画面已过期。请保持亮屏和连接稳定后重试。"
        case .target: return "无法确认本机连接身份。请核对回环和已保存的配对后重试。"
        case .input: return "只读自检收到意外的输入就绪信号，已断开。"
        case .pairing: return "自检需要已保存的唯一配对。请先完成系统带码配对。"
        case .cancelled: return "已取消本次自检。"
        }
    }
}

import Foundation

/// Session values and payloads never enter diagnostic records.
enum SkyIssue: Error, LocalizedError, Equatable, CaseIterable {
    case quota, microphone, recording, history, paste
    case displayGeometry, displayMismatch, obscured, displayExpired
    case configuration, changed, denied, unsupported, offline, invalid, stale, uncertain, unstable, limit, screen, focus, launch

    static func safeBackgroundMessage(_ text: String) -> String {
        allCases.first(where:{ $0.localizedDescription == text })?.localizedDescription ??
            "手机助手在后台中断，已停止。请检查麦克风、共享与设备连接后重新授权。"
    }

    var errorDescription: String? {
        switch self {
        case .displayGeometry: return "无法核实本机屏幕或方向已改变。请断开外接显示器，关闭镜像或分屏，保持全屏后重新连接和共享。"
        case .displayMismatch: return "系统共享与本机复核画面不一致，可能已切屏或部分内容受保护。已阻止操作。"
        case .obscured: return "系统共享画面为空、受保护或缺少可核验的内容，已阻止操作。"
        case .displayExpired: return "系统共享已取消、中断或缺少新的完整画面。已停止，请重新共享。"
        case .quota: return "当前中转站请求受限或额度不足，已停止。"
        case .microphone: return "麦克风不可用或权限未授予，未启动录音。"
        case .recording: return "音频设备或实时流中断，已关闭麦克风。请检查设备并重新授权。"
        case .history: return "本机回复历史读写失败，请解锁设备后重试。"
        case .paste: return "系统不允许本次粘贴或未授权长文本输入。可以手动复制后粘贴。"
        case .configuration: return "请先在当前聊天中配置中转站、密钥与模型，并检查 Bot 是否启用。"
        case .changed: return "聊天、Bot、模型或凭据已变化。已停止，请核对发送目标后重新授权。"
        case .denied: return "当前中转站鉴权失败或拒绝访问。请检查该站密钥和模型权限。"
        case .unsupported: return "当前接口或模型不支持所请求的图像、语音或工具能力。请在聊天中检查模型。"
        case .offline: return "连接中断或中转站未完成响应。请重新连接并发送新指令。"
        case .invalid: return "模型指令或实时事件不完整、越界或不支持，已停止。"
        case .stale: return "画面或指令已过期，未继续操作。请重新下达指令。"
        case .uncertain: return "无法确认操作结果，已停止且不会重试。请检查设备。"
        case .unstable: return "画面尚未稳定，已停止后续操作。"
        case .limit: return "本次指令已达到步数或时间上限。"
        case .screen: return "没有可用的完整画面。请检查共享、解锁状态、方向和连接。"
        case .focus: return "为保护授权和设置界面，不能在 Sauger 内执行触控和输入。"
        case .launch: return "系统无法打开此应用，或名称未列入本机启动列表。"
        }
    }
}

struct SkyBinding {
    let connection: Connection
    let chat: String?
    let bot: String?
    let project: String?
    var profileModel: String = ""
    var secondary = false

    func check(_ next: SkyBinding) throws {
        guard chat == next.chat, bot == next.bot, project == next.project,
              profileModel == next.profileModel, secondary == next.secondary,
              connection.endpoint == next.connection.endpoint,
              connection.model == next.connection.model, connection.key == next.connection.key,
              connection.customPatch == next.connection.customPatch,
              connection.options == next.connection.options, connection.fast == next.connection.fast else {
            throw SkyIssue.changed
        }
    }
}

/// DeviceHub device orientation. UIKit's interface names use the opposite
/// landscape direction. All JPEGs are already upright in display space.
enum SkyOrientation: Equatable, Sendable {
    case portrait, landscapeLeft, landscapeRight

    func accepts(width: Int, height: Int) -> Bool {
        width > 0 && height > 0 && (self == .portrait ? height > width : width > height)
    }
}

struct SkyFrame {
    let id: UUID
    let session: UUID
    let time: Double
    let jpeg: Data
    let width: Int
    let height: Int
    private(set) var orientation: SkyOrientation = .portrait
    // id identifies the actual camera sample. Preserve the model's original
    // observation separately, and only after comparing two independent samples.
    private(set) var origin: (id: UUID, time: Double)? = nil

    func rechecked(with sample: SkyFrame, now: Double) throws -> SkyFrame {
        try sample.check(now)
        guard origin == nil, sample.origin == nil, sample.id != id, sample.time > time,
              matches(sample), (0...20).contains(now - time) else { throw SkyIssue.stale }
        var result = sample
        result.origin = (id,time)
        return result
    }

    func checkDelivery(_ now: Double) throws {
        try check(now)
        guard let origin, origin.id != id, time > origin.time, (0...20).contains(now - origin.time)
        else { throw SkyIssue.stale }
    }

    func matches(_ next: SkyFrame) -> Bool {
        next.session == session && orientation == next.orientation &&
            width == next.width && height == next.height && jpeg == next.jpeg
    }

    func check(_ now: Double) throws {
        guard !jpeg.isEmpty, jpeg.count <= 4_194_304, orientation.accepts(width:width,height:height),
              (0...2).contains(now - time) else { throw SkyIssue.screen }
    }
}

struct SkyStep: Decodable, Equatable {
    enum Kind: String, Codable, CaseIterable {
        case tap, hold, swipe, scroll, drag, type, home, launch, wait, finish
    }
    let observation: UUID
    let kind: Kind
    var x: Double?
    var y: Double?
    var endX: Double?
    var endY: Double?
    var seconds: Double?
    var text: String?

    func validate(for frame: SkyFrame) throws {
        guard observation == (frame.origin?.id ?? frame.id) else { throw SkyIssue.stale }
        func valid(_ x: Double?, _ y: Double?) -> Bool {
            guard let x, let y else { return false }
            return (0.01...0.99).contains(x) && (0.055...0.95).contains(y)
        }
        let start = valid(x,y)
        let end = valid(endX,endY)
        let still = endX == nil && endY == nil
        let noPoint = x == nil && y == nil && still
        let duration = seconds ?? -1
        let empty = text == nil
        let ok: Bool
        switch kind {
        case .tap: ok = start && still && seconds == nil && empty
        case .hold: ok = start && still && (0.45...1.5).contains(duration) && empty
        case .swipe, .scroll, .drag:
            ok = start && end && (x != endX || y != endY) && (0.2...1).contains(duration) && empty
        case .wait: ok = noPoint && (0.2...3).contains(duration) && empty
        case .home: ok = noPoint && seconds == nil && empty
        case .type, .launch, .finish:
            guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  noPoint, seconds == nil else { throw SkyIssue.invalid }
            switch kind {
            case .type: ok = SkyPastePermit.valid(text)
            case .launch: ok = text.count <= 64 && !text.contains(":") && !text.contains("/")
            default: ok = text.count <= 4096
            }
        }
        guard ok else { throw SkyIssue.invalid }
    }
}

struct SkyCounts: Equatable {
    var requests = 0
    var images = 0
    var duplicates = 0
    var accepted = 0
    var confirmedChanges = 0
    var dropped = 0
    var waits = 0
    var uncertain = 0
    var cancelled = 0

    mutating func add(_ delta: Self) {
        requests += delta.requests; images += delta.images; duplicates += delta.duplicates
        accepted += delta.accepted; confirmedChanges += delta.confirmedChanges
        dropped += delta.dropped; waits += delta.waits; uncertain += delta.uncertain; cancelled += delta.cancelled
    }

    var report: String {
        "模型请求 \(requests) · 图片 \(images) · 重复帧 \(duplicates) · 已受理 \(accepted) · 画面变化 \(confirmedChanges) · 等待 \(waits) · 结果待确认 \(uncertain) · 已丢弃 \(dropped) · 取消 \(cancelled)"
    }
}

@MainActor
protocol SkyDevice: AnyObject {
    func discardSamples()
    func frame(after: Double) async throws -> SkyFrame
    func deliver(_ step: SkyStep, on frame: SkyFrame, check: @escaping @MainActor () throws -> Void) async throws
}

extension SkyDevice {
    func discardSamples() {}
}

/// One command owns one generation. Never replay input, even when delivery fails
/// after key-down or when the model connection is interrupted after a swipe.
@MainActor
final class SkyRunner {
    typealias Decision = (SkyFrame, [SkyStep.Kind]) async throws -> SkyStep
    private let now: () -> Double
    private let validate: () throws -> Void
    private let update: (SkyCounts) -> Void
    private(set) var counts = SkyCounts()
    private var generation = UUID()
    private var emitted = SkyCounts()
    private func publish() {
        var delta = counts
        delta.requests -= emitted.requests; delta.images -= emitted.images; delta.duplicates -= emitted.duplicates
        delta.accepted -= emitted.accepted; delta.confirmedChanges -= emitted.confirmedChanges
        delta.dropped -= emitted.dropped; delta.waits -= emitted.waits
        delta.uncertain -= emitted.uncertain; delta.cancelled -= emitted.cancelled
        emitted = counts
        update(delta)
    }

    init(now: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
         validate: @escaping () throws -> Void, update: @escaping (SkyCounts) -> Void = { _ in }) {
        self.now = now
        self.validate = validate
        self.update = update
    }

    func cancel() { generation = UUID() }

    func run(device: SkyDevice, decide: Decision) async throws -> String {
        defer { publish() }
        do { return try await execute(device:device,decide:decide) }
        catch {
            switch error {
            case is CancellationError: counts.cancelled += 1
            case SkyIssue.uncertain, SkyIssue.unstable: counts.uncertain += 1
            default: counts.dropped += 1
            }
            throw error
        }
    }

    private func execute(device: SkyDevice, decide: Decision) async throws -> String {
        cancel()
        let token = generation
        let start = now()
        func check() throws {
            try Task.checkCancellation()
            guard token == generation else { throw CancellationError() }
            guard now() - start < 110 else { throw SkyIssue.limit }
            try validate()
        }
        var geometry: (SkyOrientation,Int,Int)?
        func frame(after: Double, session: UUID?) async throws -> SkyFrame {
            try check()
            let result = try await device.frame(after: after)
            try check()
            try result.check(now())
            guard result.time > after, session == nil || result.session == session else { throw SkyIssue.stale }
            let current = (result.orientation,result.width,result.height)
            if let geometry, geometry != current { throw SkyIssue.displayGeometry }
            geometry = current
            return result
        }
        var steps = [SkyStep.Kind]()
        // Never upload a frame from setup, a previous command or before consent.
        var current = try await frame(after: start + 0.35, session: nil)
        var observations = Set<UUID>()
        for _ in 0..<12 {
            try check()
            guard observations.insert(current.id).inserted else { throw SkyIssue.stale }
            counts.images += 1
            counts.requests += 1
            publish()
            let step = try await decide(current, steps)
            try check()
            try step.validate(for: current)
            guard now() - current.time <= 20 else { throw SkyIssue.stale }
            let sample = try await frame(after:max(current.time,now()), session: current.session)
            let fresh = try current.rechecked(with:sample,now:now())
            counts.duplicates += 1
            if step.kind == .finish, let text = step.text { return text }
            if step.kind == .wait {
                try await Task.sleep(for: .seconds(step.seconds ?? 1))
                let next = try await frame(after:max(now(),fresh.time),session:current.session)
                if current.matches(next) { counts.duplicates += 1 }
                current = next
                counts.waits += 1
                steps.append(.wait)
                continue
            } else {
                try check()
                do { try await device.deliver(step, on: fresh, check: check) }
                catch let issue as SkyIssue { throw issue }
                catch { try check(); throw SkyIssue.uncertain }
                counts.accepted += 1
                publish()
            }
            try check()
            let sent = now()
            let motion = [.scroll, .drag, .swipe].contains(step.kind)
            var previous: SkyFrame?
            var settled: SkyFrame?
            for _ in 0..<20 {
                let firstTime = sent + (motion ? 0.35 : 0.15)
                let next = try await frame(after: previous.map { $0.time + 0.15 } ?? firstTime, session: current.session)
                guard now() - sent <= 5 else { break }
                let changed = !current.matches(next)
                if !changed { counts.duplicates += 1 }
                if changed && (!motion || previous?.matches(next) == true) {
                    settled = next
                    break
                }
                previous = next
            }
            guard let settled else { throw motion ? SkyIssue.unstable : SkyIssue.uncertain }
            counts.confirmedChanges += 1
            current = settled
            steps.append(step.kind)
        }
        throw SkyIssue.limit
    }
}

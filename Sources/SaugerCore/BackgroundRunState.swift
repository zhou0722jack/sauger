import Foundation

/// Each OS callback is bound to the run that requested it. A late grant or
/// expiration for a finished program must never cancel its successor.
struct BackgroundRunState: Equatable {
    enum Mode: Equatable { case foreground, limited, continued }
    enum Outcome: Equatable { case completed, stopped, expired }

    private(set) var id: UUID?
    private(set) var mode: Mode = .foreground
    private(set) var outcome: Outcome?
    private(set) var leftForeground = false
    private(set) var waiting = false
    private(set) var sawOutput = false

    mutating func begin(shortLease: Bool) -> UUID {
        self = Self()
        let key = UUID()
        id = key
        mode = shortLease ? .limited : .foreground
        return key
    }

    mutating func grant(_ key: UUID) -> Bool {
        guard id == key, mode != .continued else { return false }
        mode = .continued
        return true
    }

    mutating func didEnterBackground() {
        if id != nil { leftForeground = true }
    }

    /// Report observed milestones only. A quiet program may not produce
    /// output until exit. Its elapsed time is not an estimate of progress.
    mutating func update(waiting: Bool, outputBytes: Int) -> Bool {
        guard id != nil else { return false }
        let output = sawOutput || outputBytes > 0
        guard self.waiting != waiting || sawOutput != output else { return false }
        self.waiting = waiting
        sawOutput = output
        return true
    }

    var progress: Int64 {
        if outcome == .completed { return 3 }
        if sawOutput { return 2 }
        return id == nil ? 0 : 1
    }

    mutating func expire(_ key: UUID, mode source: Mode) -> Bool {
        guard id == key, mode == source, mode != .foreground else { return false }
        id = nil
        outcome = .expired
        return true
    }

    mutating func finish(success: Bool) {
        guard id != nil else { return }
        id = nil
        outcome = success ? .completed : .stopped
    }

    var message: String {
        switch outcome {
        case .expired: return "系统后台时间已到或任务已被取消。已停止程序并保留收到的输出。"
        case .completed: return leftForeground ? "程序已完成，可在下方查看结果。" : ""
        case .stopped: return leftForeground ? "程序已结束，请查看退出码和已有输出。" : ""
        case nil: break
        }
        guard id != nil else { return "" }
        if waiting { return "程序等待输入，请回到运行页继续。" }
        switch mode {
        case .continued: return "系统已允许本次任务在后台继续处理。"
        case .limited: return "当前仅获短时后台执行。系统到期后将停止程序。"
        case .foreground: return "本次任务未获得后台时间，切出应用时可能暂停。"
        }
    }
}

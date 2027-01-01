import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// No runnable command, access grant, agent handle or upload is persisted here.
/// The user explicitly submits a new turn against the last complete history.
struct TaskRecovery: Equatable, Sendable {
    enum Reason: String, Sendable {
        case crash, cancelled, failure

        var title: String {
            switch self {
            case .crash: return "上次任务意外中断"
            case .cancelled: return "已停止任务"
            case .failure: return "上次任务未完成"
            }
        }
    }

    let prompt: String
    let reason: Reason
    let checkpoints: Int

    var continuation: String {
        // Repeated interruptions should not recursively quote the entire prompt.
        let marker = "【继续中断任务】"
        if prompt.hasPrefix(marker) { return prompt }
        return """
        \(marker)
        原任务：
        \(prompt)

        已恢复最近的完整上下文。中断前的部分操作可能已生效。先检查当前文件、Git 状态和相关外部任务，核实已完成的步骤，只继续未完成的部分。不要重复提交、推送、触发构建或执行已成功的操作。旧终端与子代理会话可能已结束。若缺少附件或无法确认操作结果，先询问我。
        """
    }

    /// Reject truncated call batches rather than handing them back to a model.
    static func validate(_ history: [Object]) throws {
        var pending = [String:String]()
        for item in history {
            guard let type = item["type"] as? String else { continue }
            switch type {
            case "function_call", "custom_tool_call":
                guard let id = item["call_id"] as? String, !id.isEmpty, pending[id] == nil
                else { throw Failure("工具调用编号无效，已保留原检查点") }
                pending[id] = type + "_output"
            case "function_call_output", "custom_tool_call_output":
                guard let id = item["call_id"] as? String, pending.removeValue(forKey:id) == type,
                      item["output"] != nil else { throw Failure("工具结果与调用不匹配，已保留原检查点") }
            default: break
            }
        }
        guard pending.isEmpty else { throw Failure("工具结果不完整，已保留原检查点") }
    }
}

/// HTTP rejection before the response stream starts. Never parse localized
/// strings to infer retryability or copy a server error body into a prompt.
struct RelayHTTPFailure: LocalizedError {
    let status: Int
    let retryAfter: String?
    let message: String
    var errorDescription: String? { message }
}

/// Nested model requests (summary, fallback, transport retries) inherit the
/// current turn's live validation, without modifying the transport protocol.
enum ModelRequestAccess {
    @TaskLocal static var check: (() async throws -> Void)?
}

/// Retry just the model request. Tool dispatch, approvals, commits and GitHub
/// requests all sit outside this boundary and cannot be replayed by this loop.
struct RetryingTransport: Transport {
    private let base: Transport
    private let sleep: (Int) async throws -> Void
    private let onRetry: (String) -> Void

    init(_ base: Transport,
         sleep: @escaping (Int) async throws -> Void = { try await Task.sleep(for:.seconds($0)) },
         onRetry: @escaping (String) -> Void = { _ in }) {
        self.base = base
        self.sleep = sleep
        self.onRetry = onRetry
    }

    private static func delay(for error: Error, attempt: Int) -> Int? {
        guard attempt < 2 else { return nil }
        let backoff = 1 << attempt
        if let http = error as? RelayHTTPFailure {
            guard [429,500,502,503,504].contains(http.status) else { return nil }
            guard let value = http.retryAfter?.trimmingCharacters(in:.whitespacesAndNewlines),
                  !value.isEmpty else { return backoff }
            // If the server asks for a longer delay, stop instead of retrying early.
            if let seconds = Int(value) {
                guard (0...30).contains(seconds) else { return nil }
                return max(seconds,backoff)
            }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier:"en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT:0)
            formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss zzz"
            guard let deadline = formatter.date(from:value) else { return nil }
            let delay = deadline.timeIntervalSinceNow.rounded(.up)
            return delay <= 30 ? max(backoff,Int(delay)) : nil
        }
        guard let issue = error as? URLError else { return nil }
        switch issue.code {
        case .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
             .networkConnectionLost, .timedOut:
            return backoff
        default: return nil
        }
    }

    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            try await ModelRequestAccess.check?()
            var began = false
            do {
                let items = try await base.send(request) { text in
                    began = true
                    delta(text)
                }
                try Task.checkCancellation()
                return items
            } catch {
                try Task.checkCancellation()
                guard !began, let seconds = Self.delay(for:error,attempt:attempt) else { throw error }
                attempt += 1
                onRetry("模型请求暂时失败，\(seconds) 秒后重试（\(attempt)/2）")
                try await sleep(seconds)
            }
        }
    }
}

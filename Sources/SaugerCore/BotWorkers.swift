import Foundation

/// A durable conversation belongs to one bot, project, and normalized endpoint.
/// The turn UUID fences delayed completion callbacks from older attempts.
struct BotWorker: Codable, Identifiable, Equatable, Sendable {
    enum Status: String, Codable, Sendable {
        case running, completed, interrupted, failed

        var title: String {
            switch self {
            case .running: return "进行中"
            case .completed: return "已完成"
            case .interrupted: return "已中断"
            case .failed: return "失败"
            }
        }
    }

    let id: String
    let botID: String
    let taskName: String
    let project: String
    let endpoint: String
    let model: String
    let writable: Bool
    let created: Date
    fileprivate(set) var updated: Date
    fileprivate(set) var attempt: String
    fileprivate(set) var message: String
    fileprivate(set) var status: Status
    fileprivate(set) var issue: String?
    fileprivate(set) var turns: Int
    fileprivate var process: String
    fileprivate var payload: Data

    /// Preserve the original JSON rather than reconstructing it from transcript
    /// text. This retains tool IDs and provider-specific continuation fields.
    var history: [Object] {
        get throws {
            guard let items = try JSONSerialization.jsonObject(with:payload) as? [Object] else {
                throw Failure("子代理历史记录不可用")
            }
            try TaskRecovery.validate(items)
            return items
        }
    }

    func followUp(message: String) throws -> AgentPool.Request {
        guard status != .running else { throw Failure("请等待当前子任务完成") }
        try Self.check(message)
        return try AgentPool.Request(id:id,taskName:taskName,message:message,
                                     model:model,history:history,writable:writable)
    }

    fileprivate static func check(_ text: String) throws {
        guard !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              !text.contains("\0"), text.utf8.count <= 16384 else {
            throw Failure("跟进内容不能为空或超过 16 KiB")
        }
    }

    fileprivate static func encodeHistory(_ history: [Object]) throws -> Data {
        try TaskRecovery.validate(history)
        guard JSONSerialization.isValidJSONObject(history) else { throw Failure("无法保存子代理历史") }
        let data = try JSONSerialization.data(withJSONObject:history,options:.sortedKeys)
        guard data.count <= 4 * 1024 * 1024 else { throw Failure("子代理历史超过单会话 4 MiB 上限") }
        return data
    }

    struct Line: Identifiable {
        let id: Int
        let title: String
        let body: String
        let isTool: Bool
    }

    /// Render text and locally inspectable tool records only. Opaque reasoning,
    /// encrypted provider fields and image data remain out of the interface.
    func transcript() throws -> [Line] {
        var names = [String:String]()
        var lines = [Line]()
        for (index,item) in try history.enumerated() {
            let id = item["call_id"] as? String ?? ""
            switch item["type"] as? String ?? "message" {
            case "message":
                guard let role = item["role"] as? String, ["user","assistant"].contains(role) else { continue }
                let content = (item["content"] as? [Object] ?? []).compactMap { part -> String? in
                    guard let type = part["type"] as? String, ["input_text","output_text","text","refusal"].contains(type)
                    else { return nil }
                    return part["text"] as? String ?? part["refusal"] as? String
                }
                let text = item["content"] as? String ?? content.joined(separator:"\n")
                if !text.isEmpty {
                    lines.append(Line(id:index,title:role == "user" ? "任务" : taskName,body:text,isTool:false))
                }
            case "function_call","custom_tool_call":
                names[id] = item["name"] as? String ?? "工具调用"
            case "function_call_output","custom_tool_call_output":
                let result = item["output"] as? String ?? "非文本结果"
                lines.append(Line(id:index,title:names[id] ?? "工具结果",body:result,isTool:true))
            default: break
            }
        }
        return lines
    }
}

/// Tool output can contain project data, so never recover the conversation into
/// a different project or endpoint. The UI may list all scopes for inspection.
struct BotWorkers: Sendable {
    private static let launch = Foundation.UUID().uuidString
    private let process: String
    private let store: BotStore
    private let botID: String
    private let project: String
    private let endpoint: String

    init(botID: String, project: String, endpoint: String,
         store: BotStore = .shared, process: String? = nil) {
        self.botID = botID
        self.project = project
        self.endpoint = endpoint
        self.store = store
        self.process = process ?? Self.launch
    }

    private var key: String { "workers-" + botID }

    private func read() throws -> [BotWorker] {
        var records = try store.load(key,as:[BotWorker].self) ?? []
        guard records.allSatisfy({$0.botID == botID}),
              Set(records.map(\.id)).count == records.count else {
            throw Failure("子代理所属记录异常")
        }
        // No RAM-backed work from an earlier app launch is still running.
        // Never replay commands automatically or expose an uncommitted history.
        for i in records.indices where records[i].process != process && records[i].status == .running {
            records[i].status = .interrupted
            records[i].issue = "应用重启时任务尚未结束。请先核对已写入的文件，再决定是否跟进。"
        }
        return records
    }

    private func checkScope(_ worker: BotWorker) throws {
        guard worker.botID == botID, worker.project == project, worker.endpoint == endpoint
        else { throw Failure("项目、中转站或 Bot 已变化，不能继续此子任务") }
    }

    /// The application can inspect other projects' records, never execute them.
    func list(allScopes: Bool = false) throws -> [BotWorker] {
        try store.transaction {
            try read().filter { allScopes || ($0.project == project && $0.endpoint == endpoint) }
                .sorted { $0.updated > $1.updated }
        }
    }

    func begin(_ request: AgentPool.Request, model: String) throws -> BotWorker {
        try Task.checkCancellation()
        try BotWorker.check(request.message)
        let selected = request.model ?? model
        guard !request.id.isEmpty, !request.taskName.isEmpty, !selected.isEmpty,
              !project.isEmpty, !botID.isEmpty,
              let address = URLComponents(string:endpoint),
              address.scheme?.lowercased() == "https", address.host?.isEmpty == false,
              address.password == nil, address.user == nil, address.query == nil, address.fragment == nil
        else { throw Failure("缺少有效的子任务或连接配置") }
        let data = try BotWorker.encodeHistory(request.history)
        return try store.transaction {
            var records = try read()
            let now = Date()
            let attempt = Foundation.UUID().uuidString
            let record: BotWorker
            if let i = records.firstIndex(where:{ $0.id == request.id }) {
                let prior = records[i]
                try checkScope(prior)
                guard prior.status != .running else { throw Failure("子任务正在执行") }
                guard prior.model == selected, prior.taskName == request.taskName,
                      prior.writable == request.writable, prior.payload == data else {
                    throw Failure("子代理权限、模型或会话内容已变化，请刷新后重试")
                }
                records[i].message = request.message
                records[i].process = process
                records[i].attempt = attempt
                records[i].updated = now
                records[i].issue = nil
                records[i].status = .running
                record = records[i]
            } else {
                guard request.history.isEmpty else { throw Failure("原子代理会话已不存在") }
                record = BotWorker(id:request.id,botID:botID,taskName:request.taskName,
                                   project:project,endpoint:endpoint,model:selected,writable:request.writable,
                                   created:now,updated:now,attempt:attempt,message:request.message,
                                   status:.running,issue:nil,turns:0,process:process,payload:data)
                records.append(record)
            }
            try store.save(records,for:key)
            return record
        }
    }

    private func settle(_ worker: BotWorker, edit:(inout BotWorker) -> Void) throws {
        try checkScope(worker)
        try store.transaction {
            var records = try read()
            guard let i = records.firstIndex(where:{ $0.id == worker.id }),
                  records[i].attempt == worker.attempt, records[i].status == .running else {
                throw Failure("此任务已结束或有新的执行记录")
            }
            edit(&records[i])
            records[i].updated = Date()
            try store.save(records,for:key)
        }
    }

    func finish(_ worker: BotWorker, history: [Object]) throws {
        let data = try BotWorker.encodeHistory(history)
        guard let last = history.last, last["role"] as? String == "assistant" ||
                (last["role"] == nil && last["type"] as? String == "message") else {
            throw Failure("缺少子代理最终答复，未替换已有历史")
        }
        try settle(worker) {
            $0.payload = data
            $0.turns += 1
            $0.status = .completed
        }
    }

    func fail(_ worker: BotWorker, error: Error) throws {
        let cancelled = error is CancellationError || Task.isCancelled
        try settle(worker) {
            $0.status = cancelled ? .interrupted : .failed
            $0.issue = cancelled ? "已中断，继续前请核对实际项目状态。" :
                String(((error as? Failure)?.errorDescription ?? "子任务失败，请检查连接或权限后重试。").prefix(1024))
        }
    }

    func remove(_ worker: BotWorker) throws {
        try checkScope(worker)
        try store.transaction {
            var records = try read()
            guard let i = records.firstIndex(where:{ $0.id == worker.id }),
                  records[i].status != .running, records[i].attempt == worker.attempt else {
                throw Failure("子任务正在运行或已变化，请刷新")
            }
            records.remove(at:i)
            try store.save(records,for:key)
        }
    }
}

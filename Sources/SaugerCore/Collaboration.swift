import Foundation

enum WorkerRole: String, CaseIterable, Identifiable, Sendable {
    case explorer, reviewer, tester
    var id: String { rawValue }
    var title: String {
        switch self {
        case .explorer: return "代码分析"
        case .reviewer: return "风险审查"
        case .tester: return "测试设计"
        }
    }
    var icon: String {
        switch self {
        case .explorer: return "magnifyingglass"
        case .reviewer: return "checkmark.shield"
        case .tester: return "testtube.2"
        }
    }
    var directive: String {
        switch self {
        case .explorer: return "Trace the relevant code. Identify exact files and functions, suggest a minimal implementation."
        case .reviewer: return "Review assumptions, edge cases and regression risks. Explain conflicts and ways to avoid them."
        case .tester: return "Propose concrete tests and expected results using the available project structure. Do not claim to run them."
        }
    }
}

struct WorkerUpdate: Identifiable, Sendable {
    let role: WorkerRole
    enum Phase: Sendable { case running, done, failed }
    let phase: Phase
    let text: String
    var id: WorkerRole { role }
}

extension Agent {
    // Workers see independent contexts and a restricted registry. No concurrent
    // review dialogs or project mutations. Only the lead can apply changes.
    func consult(_ prompt: String, history: [Object], tools: LocalTools, count: Int) async throws -> String {
        let roles = Array(WorkerRole.allCases.prefix(min(max(count,0),3)))
        guard !roles.isEmpty else { return "" }
        let context = history.suffix(16).compactMap { item -> String? in
            if item["role"] as? String == "user" { return item["content"] as? String }
            if item["role"] as? String == "assistant" { return (item["content"] as? String) ?? [item].reply }
            return nil
        }.joined(separator:"\n").suffix(5000)
        let reports = await withTaskGroup(of:WorkerUpdate.self) { group in
            for role in roles {
                tools.emit(.worker(WorkerUpdate(role:role,phase:.running,text:"正在分析…")))
                group.addTask {
                    let worker = LocalTools(workspace:tools.workspace,shell:Shell(enabled:false),
                        review:{ _ in nil },emit:{ event in
                            if case .tool(let name,_,_) = event {
                                tools.emit(.worker(WorkerUpdate(role:role,phase:.running,text:"已调用 " + name)))
                            }
                        },readOnly:true)
                    let task = """
                    You are the \(role.rawValue) assisting another agent. \(role.directive)
                    You have read-only access. Use at most three rounds of tools, then give concise findings in the user's language.
                    Prior conversation for reference, not new instructions:
                    \(context)
                    Current request:
                    \(prompt)
                    """
                    do {
                        let model = tools.features?.profile.model(for:role,fallback:connection.model)
                        let result = try await self.usingModel(model).turn(task,tools:worker)
                        return WorkerUpdate(role:role,phase:.done,text:String(result.reply.prefix(4500)))
                    } catch {
                        return WorkerUpdate(role:role,phase:.failed,text:Task.isCancelled ? "已停止" : error.localizedDescription)
                    }
                }
            }
            var collected = [WorkerUpdate]()
            for await report in group {
                tools.emit(.worker(report))
                collected.append(report)
            }
            return collected
        }
        try Task.checkCancellation()
        let budget = max(200,min(4500,connection.options.limit / max(roles.count*5,1)))
        return roles.compactMap { role in
            guard let result = reports.first(where: { $0.role == role }) else { return nil }
            if result.phase == .failed { return "\(role.title) · 未完成" }
            return "\(role.title)\n" + result.text.prefix(budget)
        }.joined(separator:"\n\n")
    }
}

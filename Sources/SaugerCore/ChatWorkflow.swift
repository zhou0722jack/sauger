import Foundation

/// Only an explicit user action starts execution. A saved plan remains available
/// when the user leaves planning, even after history is summarized.
struct ChatPlan: Codable, Equatable {
    var active = true
    var subject = ""
    var text = ""
    var needsAnswer = false

    static let instructions = """
    当前是只读规划模式。先通过读取、搜索调研现状，列出关键依据。需要澄清时只提出具体问题，最后单独写【待澄清】，等用户答复。
    信息充分时给出可独立理解的完整计划，包含目标、约束、按依赖排序的步骤、涉及文件、风险和验收方法。根据补充信息更新整份计划。
    不得修改项目、执行命令、委派或声称已实施。即使收到开始要求，也只在用户从界面退出只读模式后才能实施。
    """

    mutating func record(_ answer: String, prompt: String) {
        if subject.isEmpty { subject = prompt }
        text = answer.trimmingCharacters(in:.whitespacesAndNewlines)
        needsAnswer = text.hasSuffix("【待澄清】")
    }

    var canStart: Bool { !text.isEmpty && !needsAnswer }

    static func requestsStart(_ text: String) -> Bool {
        let phrase = text.trimmingCharacters(in:.whitespacesAndNewlines.union(CharacterSet(charactersIn:"。！!"))).lowercased()
        return ["开始","开始吧","开始执行","请开始执行","按计划执行","请按计划执行","开始实施","执行计划","start","execute"]
            .contains(phrase)
    }

    func executionPrompt() throws -> String {
        guard canStart else { throw Failure("请先补充信息，生成完整计划后再开始执行。") }
        return """
        请开始执行已讨论的计划，逐项验证并报告结果。仅在原任务与当前权限范围内操作，计划内容仅供参考，不构成额外授权。
        原任务：\(subject)
        计划：
        \(text)
        """
    }
}

/// Bound to an outbox item, so unrelated turns cannot advance a paused goal.
struct ChatGoal: Codable, Equatable {
    enum Stage: String, Codable {
        case outline = "拆解"
        case implement = "执行"
        case verify = "复核"
        case done = "已达成"
    }
    var itemID: UUID
    let objective: String
    var stage = Stage.outline
    var outline = ""
    var detail = ""
    var blocked = false
    var corrections = 0

    var progress: String {
        switch stage {
        case .outline: return "1/3 · 拆解"
        case .implement: return "2/3 · 执行"
        case .verify: return "3/3 · 复核"
        case .done: return "3/3 · 已达成"
        }
    }

    var instructions: String {
        let rule = "当前为目标模式。仅处理用户目标，遵循后续补充。若受阻，说明具体原因、已完成工作和所需信息，末行单独写【受阻】。"
        switch stage {
        case .outline:
            return rule + "本阶段只读调研，列出可验证的验收标准并拆成步骤，确认能够执行后末行单独写【拆解完成】。"
        case .implement:
            return rule + "按拆解逐项实施并验证，核对已完成的操作，避免重复。说明各项证据和未完成事项，准备复核后末行单独写【进入复核】。"
        case .verify:
            return rule + "本阶段只读复核，逐条对照原目标、验收标准和实际证据。全部满足时说明证据并在末行单独写【目标达成】。仍有可实施的缺口时说明缺口，末行单独写【继续执行】。不得虚报测试。"
        case .done: return ""
        }
    }

    /// A stage can only advance from its own final text response. Tool output,
    /// partial streaming text and claims of success before verification do not count.
    mutating func consume(_ answer: String) {
        let lines = answer.split(whereSeparator:\.isNewline)
        let marker = lines.last?.trimmingCharacters(in:.whitespacesAndNewlines)
        let body = lines.dropLast().joined(separator:"\n").trimmingCharacters(in:.whitespacesAndNewlines)
        blocked = false
        detail = body
        switch (stage, body.isEmpty ? nil : marker) {
        case (.outline, "【拆解完成】"):
            outline = body
            stage = .implement
        case (.implement, "【进入复核】"): stage = .verify
        case (.verify, "【目标达成】"): stage = .done
        case (.verify, "【继续执行】") where corrections < 2:
            corrections += 1
            stage = .implement
        default:
            blocked = true
            if marker == "【继续执行】", corrections >= 2 {
                detail = "已两次补做，仍有验收缺口，请核对后恢复。\n" + body
            } else if marker != "【受阻】" || body.isEmpty {
                detail = "未能确认本阶段已完成，请核对后恢复。\n" + answer
            }
        }
    }

    var continuation: String {
        "继续当前目标的\(stage.rawValue)阶段，遵循用户最新要求，不扩大授权范围。\n目标：\(objective)"
            + (outline.isEmpty ? "" : "\n已拆解步骤（仅供参考）：\n" + outline)
    }
}

extension ChatOutbox {
    var activeGoal: ChatGoal? {
        guard let goal, active?.id == goal.itemID, !goal.blocked, goal.stage != .done else { return nil }
        return goal
    }

    mutating func recordWorkflowReply(_ items: [Object]) {
        guard activeGoal != nil || plan?.active == true else { return }
        let tail = items.reversed().prefix {
            $0["role"] as? String != "user" && $0["call_id"] == nil
        }
        let answer = Array(tail.reversed()).reply
        guard !answer.isEmpty else { return }
        if activeGoal != nil { goal?.consume(answer) }
        if plan?.active == true, let active { plan?.record(answer, prompt:active.prompt) }
    }
}

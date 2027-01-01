import Foundation

/// A Bot can show and send the decorated message, but only the current
/// user's input can select execution mode or answer a pending decision.
struct BotChatInput {
    let userText: String
    let modelPrompt: String

    var planningOnly: Bool {
        BotItemTools.planningOnly(userText)
    }

    func recordDecision(in runtime: BotRuntime) throws -> BotGate? {
        guard !userText.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { return nil }
        return try runtime.answerDecision(userText)
    }
}

extension ChatSlashCommandParser {
    /// Existing queue rows and edited messages may contain rendered quotes
    /// and skill hints. Do not let such prefixes hide a local command, and
    /// never interpret commands inside the reference itself.
    static func isReferenceLine(_ line: String) -> Bool {
        line == ">" || line.hasPrefix("> ") ||
            (line.hasPrefix("[已选内置技能：") && line.hasSuffix("]"))
    }

    static func requireOrdinaryMessage(_ text: String) throws {
        for line in text.split(whereSeparator:\.isNewline) {
            let body = line.trimmingCharacters(in:.whitespaces)
            if body.isEmpty || isReferenceLine(body) { continue }
            // A pre-outbox recovery row can store the rendered $skill tags.
            if body.hasPrefix("$"), body.split(whereSeparator:\.isWhitespace).allSatisfy({ $0.hasPrefix("$") }) {
                continue
            }
            switch parseSubmission(body) {
            case .notACommand: return
            case .command(let invocation):
                throw Failure("\(invocation.command.commandName) 是本地命令，不能排队、合并或插话。请在聊天输入框单独使用。")
            case .removedConnectorCommand(let name):
                throw Failure("已移除 /\(name)，请删除该命令后再发送。")
            case .passThroughBuiltInSyntax(let name):
                throw Failure("/\(name) 仅用于 Bot 决策，请在对应 Bot 的输入框单独使用。")
            }
        }
    }
}

import Foundation

/// Only the current outbox owns these receipts. Never execute the stored
/// arguments. They are compared with fresh model calls after an interruption.
extension ChatOutbox.Tool {
    static func identity(_ call: Object) -> Data? {
        guard let name = call["name"] as? String,
              ["apply_patch","exec_command","github_push","git_commit","actions_dispatch","actions_rerun"].contains(name)
        else { return nil }
        var args: Object
        if name == "apply_patch", let patch = call["input"] as? String { args = ["patch":patch] }
        else if let parsed = try? object(call["arguments"] as? String ?? "") { args = parsed }
        else { return nil }
        if name == "exec_command" {
            guard let cmd = args["cmd"] as? String else { return nil }
            let inspect = cmd.trimmingCharacters(in:.whitespacesAndNewlines)
            if ["git status","git status --short","git diff","git diff --cached","git log -1","pwd","ls"].contains(inspect) {
                return nil
            }
            // Mirror LocalTools.run. Waiting and output budgets don't affect
            // the operation. Preserve the actual command bytes and tty mode.
            args = ["cmd":cmd, "workdir":args["workdir"] as? String ?? ".", "tty":args["tty"] as? Bool ?? false]
        } else if name == "actions_dispatch" {
            let raw = args["inputs"] as? String ?? ""
            guard let values = try? object(raw.isEmpty ? "{}" : raw) else { return nil }
            args["inputs"] = values
        }
        return try? JSONSerialization.data(withJSONObject:[name,args],options:.sortedKeys)
    }

    static func started(_ call: Object) -> Self {
        var tool = Self(id:call["call_id"] as? String ?? "",name:call["name"] as? String ?? "")
        tool.operation = identity(call)
        if tool.name == "write_stdin", let args = try? object(call["arguments"] as? String ?? "") {
            tool.sessionID = args["session_id"] as? Int
        }
        return tool
    }

    var isShell: Bool { name == "exec_command" || name == "write_stdin" }

    func returned(_ value: Any, failed: Bool, shellOutput: String? = nil) -> Self {
        var tool = self
        tool.failed = failed
        // Keep the same text receipt as the checkpoint, never binary image data.
        tool.output = value as? String ?? "已返回非文本结果"
        guard isShell else { return tool }
        let header = (shellOutput ?? tool.output ?? "").prefix { !$0.isWhitespace }
        if header.hasPrefix("exit_code="), let code = Int(header.dropFirst("exit_code=".count)) {
            tool.exitCode = code
            tool.failed = code != 0
        } else if header.hasPrefix("session_id="), let sid = Int(header.dropFirst("session_id=".count)) {
            if name == "exec_command" { tool.sessionID = sid }
            tool.failed = nil
        } else if !failed { tool.failed = nil }
        return tool
    }
}

/// Legacy snapshots only carried call IDs. Recover matches only from a
/// confirmed pair and retain them for the lifetime of this control if the
/// caller subsequently supplies compacted history.
final class ChatLegacyReceipts {
    private let lock = NSLock()
    private var operations = [String:Data]()

    func matches(_ operation: Data, completed: Set<String>, history: [Object]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var present = Set<String>()
        var calls = [String:Object]()
        for item in history {
            guard let id = item["call_id"] as? String, completed.contains(id) else { continue }
            present.insert(id)
            if item["name"] != nil { calls[id] = item }
            if let call = calls[id], let output = item["output"] as? String {
                let result = ChatOutbox.Tool.started(call).returned(output,failed:false)
                if result.failed == false || (result.isShell && result.sessionID == nil && result.exitCode == nil &&
                                              !Entry.unsuccessfulResult(result.name,output)) {
                    operations[id] = result.operation
                    if result.operation == operation { return true }
                }
            }
        }
        return operations.contains { completed.contains($0.key) && !present.contains($0.key) && $0.value == operation }
    }
}

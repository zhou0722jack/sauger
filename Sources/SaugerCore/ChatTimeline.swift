import Foundation

/// Counters come from the accepted patch, including lines of deleted files.
/// Never parse terminal output as a patch or duplicate file contents in the journal.
struct PatchSummary: Codable, Identifiable, Equatable {
    let path: String
    var additions: Int
    var deletions: Int
    var id: String { path }
    var kind: String? = nil
    var uncounted: Bool? = nil

    static let turnTitle = "本轮变更"

    static func from(_ change:TurnSnapshot.Change) -> Self {
        let kind = change.before == nil ? "新增" : change.after == nil ? "删除" : "修改"
        guard let diff = LineEdits(change) else {
            return Self(path:change.path,additions:0,deletions:0,kind:kind,uncounted:true)
        }
        return Self(path:change.path,additions:diff.insertions.count,deletions:diff.removals.count,kind:kind)
    }

    static func describe(_ patch: String, changes: [Workspace.Change]) -> [Self] {
        var diff = [String:(Int,Int)]()
        var current: String?
        for line in patch.replacingOccurrences(of:"\r\n",with:"\n").components(separatedBy:"\n") {
            if line.hasPrefix("*** Update File: ") { current = String(line.dropFirst(17)) }
            else if line.hasPrefix("*** ") { current = nil }
            else if let key = current {
                if line.hasPrefix("+") { diff[key,default:(0,0)].0 += 1 }
                if line.hasPrefix("-") { diff[key,default:(0,0)].1 += 1 }
            }
        }
        func lines(_ text:String?) -> Int {
            guard let text, !text.isEmpty else { return 0 }
            return text.utf8.filter { $0 == 10 }.count + (text.utf8.last == 10 ? 0 : 1)
        }
        return changes.map { change in
            let counts = change.before != nil && change.after != nil ? diff[change.path] : nil
            return Self(path:change.path,additions:counts?.0 ?? lines(change.after),
                        deletions:counts?.1 ?? lines(change.before))
        }
    }
}

struct TimelineBlock: Identifiable {
    let entries: ArraySlice<Entry>
    let commands: Bool
    let elapsed: TimeInterval?
    let finalReply: Bool
    var id: UUID { entries[entries.startIndex].id }
    var first: Entry { entries[entries.startIndex] }
    var fileCount: Int { Set(entries.flatMap(\.files).map(\.path)).count }
    var toolCount: Int { entries.lazy.filter { $0.kind == .tool }.count }
    var commandSummary: String { "调用了 \(toolCount) 次命令" }
    var commandCount: Int { entries.filter { $0.title == "exec_command" }.count }
    var failures: Int { entries.filter(\.failed).count }

    static func group(_ entries: [Entry]) -> [Self] {
        var result = [Self]()
        var start: Date?
        var index = 0
        while index < entries.count {
            let entry = entries[index]
            if !entry.isActivity && entry.title == "你" { start = entry.created }
            var end = index+1
            var elapsed: TimeInterval?
            if entry.isActivity {
                while end < entries.count && entries[end].isActivity { end += 1 }
                if let date = entry.created, let started = start, date >= started {
                    elapsed = date.timeIntervalSince(started)
                }
                start = nil
            }
            let last = end == entries.count || (!entries[end].isActivity && ["你",PatchSummary.turnTitle].contains(entries[end].title))
            result.append(Self(entries:entries[index..<end],commands:entry.isActivity,
                               elapsed:elapsed,finalReply:last))
            index = end
        }
        return result
    }
}

extension Entry {
    // Old journals have only a title. Reserve the app's own rows, never
    // enumerate tool names: extensions and renamed tools must collapse too.
    static func legacyKind(_ title:String) -> Kind {
        switch title {
        case "你","Sauger",PatchSummary.turnTitle,"已停止","撤销","快照","上下文": return .message
        case "思考摘要": return .thinking
        case "计划","网络重试": return .activity
        default:
            return ["合并 · ","子代理 · ","协作 · "].contains(where:title.hasPrefix) ? .activity : .tool
        }
    }
    var isActivity: Bool { kind != .message }
    var isCommand: Bool { title == "exec_command" || title == "write_stdin" }
    /// Whether tapping this entry opens the side-by-side command (left) + output (right) viewer.
    var hasSplitCommandView: Bool { isCommand || title == "native_build" }
    var commandExecution: CommandExecutionSummary {
        CommandExecutionSummary(entry: self)
    }
    var failed: Bool {
        if let failure { return failure }
        guard kind == .tool else { return false }
        return text.hasPrefix("error:") || Self.unsuccessfulResult(title,text)
    }
    static func unsuccessfulResult(_ title:String,_ text:String) -> Bool {
        if title == "mcp_call_tool", let line = text.firstIndex(of:"\n"),
           let result = try? object(String(text[text.index(after:line)...])) {
            return result["isError"] as? Bool == true
        }
        guard ["exec_command","write_stdin","native_build"].contains(title), text.hasPrefix("exit_code=") else { return false }
        return Int(text.dropFirst(10).prefix { $0 == "-" || $0.isNumber }).map { $0 != 0 } ?? false
    }
    var commandLabel: String {
        if let command, !command.isEmpty { return command }
        if title == "write_stdin" { return "终端输入与输出" }
        return "终端命令 · " + String(text.prefix(96).prefix { !$0.isNewline })
    }
}

/// Structured command + output view model used by the split command inspector
/// (left pane: executed command, right pane: command output).
struct CommandExecutionSummary: Equatable, Sendable {
    let commandText: String?
    let outputText: String
    let exitCode: Int?
    let isRunningSession: Bool
    let isFailure: Bool

    init(entry: Entry) {
        let trimmedCmd = entry.command?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedCmd, !trimmedCmd.isEmpty {
            commandText = trimmedCmd
        } else {
            commandText = nil
        }
        outputText = entry.text
        if entry.text.hasPrefix("exit_code=") {
            let digits = entry.text.dropFirst("exit_code=".count).prefix { $0 == "-" || $0.isNumber }
            exitCode = Int(digits)
        } else {
            exitCode = nil
        }
        isRunningSession = (exitCode == nil) && (entry.text == "处理中…" || entry.text.contains("session_id="))
        isFailure = entry.failed
    }

    var statusLabel: String {
        if let exitCode {
            return exitCode == 0 ? "exit 0" : "失败 · exit \(exitCode)"
        }
        if isFailure { return "失败" }
        if isRunningSession { return "运行中" }
        return "已完成"
    }
}


/// Bounded comparison for the timeline. A large rewrite or binary file is
/// still listed even if computing a line-by-line difference is impractical.
struct LineEdits {
    let before: [String]
    let after: [String]
    let removals: Set<Int>
    let insertions: Set<Int>

    init?(_ change:TurnSnapshot.Change) {
        func lines(_ data:Data?) -> [String]? {
            guard let data, !data.isEmpty else { return [] }
            guard data.count <= 1_048_576, !data.contains(0),
                  let text = String(data:data,encoding:.utf8) else { return nil }
            var values = text.replacingOccurrences(of:"\r\n",with:"\n").components(separatedBy:"\n")
            if values.last == "" { values.removeLast() }
            return values
        }
        guard let left = lines(change.before), let right = lines(change.after),
              left.count + right.count <= 40000 else { return nil }
        before = left
        after = right
        var start = 0, tail = 0
        while start < min(left.count,right.count) && left[start] == right[start] { start += 1 }
        while tail < min(left.count,right.count)-start && left[left.count-tail-1] == right[right.count-tail-1] { tail += 1 }
        let a = left[start..<(left.count-tail)], b = right[start..<(right.count-tail)]
        if a.isEmpty || b.isEmpty {
            removals = Set(a.indices)
            insertions = Set(b.indices)
            return
        }
        guard a.count + b.count <= 2400 else { return nil }
        let diff = b.difference(from:a)
        var added = Set<Int>(), removed = Set<Int>()
        for edit in diff {
            switch edit {
            case let .insert(offset,_,_): added.insert(start+offset)
            case let .remove(offset,_,_): removed.insert(start+offset)
            }
        }
        removals = removed
        insertions = added
    }
}

extension TimelineBlock {
    /// Use provisional patch counts until the durable before/after snapshot
    /// is ready. The snapshot replaces these counters, including net zero.
    static func pendingFiles(_ entries:[Entry]) -> [PatchSummary] {
        var byPath = [String:PatchSummary]()
        for entry in entries.reversed() {
            if !entry.isActivity {
                if entry.title == PatchSummary.turnTitle || entry.title == "撤销" { return [] }
                if entry.title == "你" { break }
            }
            for file in entry.files {
                var item = byPath[file.path] ?? PatchSummary(path:file.path,additions:0,deletions:0)
                item.additions += file.additions
                item.deletions += file.deletions
                byPath[file.path] = item
            }
        }
        return byPath.values.sorted { $0.path < $1.path }
    }
}

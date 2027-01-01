import Foundation

/// Positions refer to the ordered visible journal, never to model item counts.
/// Tool calls, steering receipts and summaries can all change that mapping.
enum ChatBranch {
    static func isPrompt(_ entry: Entry) -> Bool {
        entry.kind == .message && entry.title == "你" && !entry.text.hasPrefix("插话已送达 · ")
    }

    static func replyIndices(_ entries: [Entry], unfinished: Bool) -> Set<Int> {
        var result = Set<Int>()
        var candidate: Int?
        for (i, entry) in entries.enumerated() {
            if isPrompt(entry) || [PatchSummary.turnTitle,"上下文","上下文已清除","撤销"].contains(entry.title) {
                if let candidate { result.insert(candidate) }
                candidate = nil
            } else if entry.title == "Sauger", entry.kind == .message {
                candidate = i
            } else if entry.kind == .tool || entry.title == "已停止" || entry.title == "你" {
                candidate = nil
            }
        }
        if !unfinished, let candidate { result.insert(candidate) }
        return result
    }

    /// A legacy journal has no durable turn boundaries. Rebuild only the
    /// visible prefix. Matching the last text in today's raw history could
    /// accidentally import a later identical reply or a future summary.
    static func visibleHistory(_ entries: ArraySlice<Entry>) -> [Object] {
        var items = [Object]()
        for entry in entries where entry.kind == .message {
            switch entry.title {
            case "上下文已清除": items.removeAll()
            case "你", "撤销": items.append(["role":"user","content":entry.text])
            case "Sauger": items.append(["role":"assistant","content":entry.text])
            default: break
            }
        }
        return items
    }

    /// The first request can be in flight before a tool checkpoint exists.
    /// Never read the composer's draft, waiting queue, or live response stream.
    static func sideHistory(_ state: ConversationState, pending: Bool) -> [Object] {
        var history = state.history
        if pending, let task = state.recovery, task.checkpoints == 0 {
            history.append(["role":"user","content":task.prompt])
        }
        return history
    }

    static func matches(_ entries: [Entry], _ stored: [Entry]) -> Bool {
        entries.count == stored.count && zip(entries,stored).allSatisfy {
            $0.title == $1.title && $0.text == $1.text && $0.kind == $1.kind && $0.files == $1.files
        }
    }
}

struct ChatRewind: Identifiable {
    let id = UUID()
    let scope: String
    let conversation: String
    let position: Int
    let entries: [Entry]
    let draft: String
    let revision: Int
    let expectedHistory: [Object]
    let history: [Object]
    let legacy: Bool
    let planning: Bool
    let snapshotIDs: [String]

    var removedCount: Int { entries.count - position }

    func previewFiles(root: URL, directory: URL? = nil) throws -> TurnUndo? {
        let removed = entries[position...]
        guard !removed.contains(where:{ ["快照","撤销"].contains($0.title) }) else {
            throw Failure("所选范围有缺失或已撤销的快照，只能回退会话。")
        }
        guard !snapshotIDs.isEmpty else { return nil }
        return try TurnUndo.range(root:root,conversation:conversation,ids:snapshotIDs,directory:directory)
    }
}

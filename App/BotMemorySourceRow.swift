import SwiftUI

struct BotMemorySourceRow: View {
    let entry: BotMemory
    var correct: ((String) throws -> Void)? = nil
    @State private var draft = ""
    @State private var issue = ""
    @State private var editing = false

    var body: some View {
        DisclosureGroup {
            VStack(alignment:.leading,spacing:8) {
                Text(entry.date.formatted(date:.abbreviated,time:.standard))
                if let chat = entry.source.chatID {
                    Text(entry.source.fromTool == true ? "聊天工具写入 · \(chat.uuidString)" : "聊天中确认 · \(chat.uuidString)")
                    if let item = entry.source.itemID {
                        Text("已完成待办 · \(item.uuidString) · 版本 \(entry.source.revision)")
                    }
                } else if let run = entry.source.runID {
                    Text("决策答复 · \(entry.source.id)")
                    Text("任务组 · \(run)")
                } else {
                    Text("待办标题 · \(entry.source.id)")
                    Text("待办版本 \(entry.source.revision)")
                }
                if let original = entry.originalText {
                    if let chat = entry.correctionChatID { Text("修正会话 · \(chat.uuidString)") }
                    Text("已修正，原文如下").foregroundStyle(.secondary)
                    Text(verbatim:original)
                }
            }
            .font(.caption).textSelection(.enabled)
            if let correct {
                if editing {
                    TextField("修正记忆",text:$draft,axis:.vertical)
                        .autocorrectionDisabled().accessibilityIdentifier("bot-memory-correction")
                    if !issue.isEmpty { Text(issue).font(.footnote).foregroundStyle(.orange) }
                    HStack {
                        Button("取消") { editing = false }
                        Spacer()
                        Button("保存修正") {
                            do { try correct(draft); editing = false }
                            catch { issue = error.localizedDescription }
                        }.disabled(draft == entry.text).accessibilityIdentifier("bot-memory-correct-save")
                    }.buttonStyle(.borderless)
                } else {
                    Button("修正这条记忆",systemImage:"pencil") {
                        draft = entry.text
                        issue = ""
                        editing = true
                    }.accessibilityIdentifier("bot-memory-correct")
                }
            }
        } label: {
            VStack(alignment:.leading,spacing:4) {
                Text(entry.heading).font(.caption).foregroundStyle(.secondary)
                Text(verbatim:entry.text).foregroundStyle(.primary)
            }
        }.accessibilityIdentifier("bot-memory-source")
    }
}

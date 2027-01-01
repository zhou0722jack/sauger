import SwiftUI

struct BotUpkeepView: View {
    let bot: BotIdentity
    @ObservedObject var session: Session
    private let upkeep = BotUpkeep()
    @State private var overview: BotUpkeep.Overview?
    @State private var draft = ""
    @State private var issue = ""
    @State private var notice = ""
    @State private var confirmation: Action?
    @FocusState private var editing: Bool

    private enum Action: String, Identifiable {
        case apply = "保存到 MEMORY.md"
        case undo = "撤销上次整理"
        case discard = "忽略这份建议"
        case refresh = "重新生成建议"
        var id: String { rawValue }
        var detail: String {
            switch self {
            case .apply: return "保存审阅框中的完整文本。以后该 Bot 的会话可将这些内容发送给所选模型。"
            case .undo: return "恢复上次整理之前的记忆。若文档在其他地方被修改，撤销会停止。"
            case .discard: return "放弃当前草稿。这些任务的当前版本不会再次加入整理建议。"
            case .refresh: return "将替换待审阅的建议和未保存的编辑，已保存的记忆保持不变。"
            }
        }
    }

    var body: some View {
        Form {
            if !issue.isEmpty {
                Section {
                    Text(issue).foregroundStyle(.orange)
                    Button("重新载入") { reload() }
                }
            }
            if let data = overview {
                schedule(data)
                Section {
                    NavigationLink("查看来源、修正与恢复历史") { BotDocumentsView(bot:bot) }
                        .accessibilityIdentifier("bot-upkeep-documents")
                }
                if let proposal = data.proposal { review(proposal) }
                if data.canUndo {
                    Section {
                        Button(Action.undo.rawValue,systemImage:"arrow.uturn.backward") { confirmation = .undo }
                            .disabled(session.busy)
                            .accessibilityIdentifier("bot-upkeep-undo")
                    }
                }
            }
        }
        .navigationTitle("记忆整理").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement:.keyboard) {
                Spacer()
                Button("收起键盘") { editing = false }
            }
        }
        .onAppear { act { try read(preserveDraft:true) } }
        .onChange(of:bot.id) { _,_ in
            overview = nil
            confirmation = nil
            draft = ""
            reload()
        }
        .alert(item:$confirmation) { action in
            Alert(title:Text(action.rawValue + "？"), message:Text(action.detail),
                  primaryButton:.default(Text("确认")) { perform(action) },
                  secondaryButton:.cancel(Text("取消")))
        }
    }

    private func schedule(_ data: BotUpkeep.Overview) -> some View {
        Section {
            Picker("定期检查",selection:Binding(get:{ data.frequency },set:{ value in
                act {
                    try upkeep.setFrequency(value,botID:bot.id)
                    try read(preserveDraft:true)
                }
            })) {
                ForEach(BotUpkeep.Frequency.allCases,id:\.self) { choice in
                    Text(choice.title).tag(choice)
                }
            }.disabled(session.busy).accessibilityIdentifier("bot-upkeep-frequency")
            if data.frequency != .off {
                Toggle("自动保存明确要求记住的答复",isOn:Binding(get:{ data.automatic },set:{ enabled in
                    act {
                        try upkeep.setAutomatic(enabled,botID:bot.id)
                        try read(preserveDraft:true)
                    }
                })).disabled(session.busy).accessibilityIdentifier("bot-upkeep-automatic")
                if data.automatic {
                    Text("开启后，定期检查只追加新答复中以“记住偏好：”“记住项目约定：”或“记住任务结论：”开头的单行内容。下轮会话可发送给所选模型。立即检查仍需审阅。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let checked = data.checked {
                LabeledContent("上次检查",value:checked.formatted(date:.abbreviated,time:.shortened))
            }
            if data.stale {
                Text("记忆或关联任务已变化，请重新生成建议。").foregroundStyle(.orange)
            } else if data.proposal != nil {
                Text("等待审阅。处理后才会继续定期检查。").foregroundStyle(.secondary)
            } else if let next = data.next {
                LabeledContent("下次检查",value:next.formatted(date:.abbreviated,time:.shortened))
            }
            Button(data.proposal == nil ? "立即检查" : Action.refresh.rawValue,systemImage:"arrow.clockwise") {
                if data.proposal != nil { confirmation = .refresh }
                else { perform(.refresh) }
            }.disabled(session.busy).accessibilityIdentifier("bot-upkeep-generate")
            if !notice.isEmpty { Text(notice).foregroundStyle(.secondary) }
        } header: {
            Text(bot.name)
        } footer: {
            Text("在任务决策中自由答复，例如“偏好：回复用中文”“项目约定：使用四格缩进”“任务结论：导出采用 UTF-8”。结论等任务完成后收录。定期检查按本机时间凌晨 3 点运行，回到前台时最多补查一次。每次最多 8 条，全程本机整理。")
        }
    }

    private func review(_ proposal: BotUpkeep.Proposal) -> some View {
        Section {
            Text("建议移除 \(proposal.duplicates) 条重复记录，加入 \(proposal.additions) 条记忆。")
            if !proposal.sources.isEmpty {
                DisclosureGroup("查看建议来源") {
                    ForEach(proposal.sources,id:\.source) { BotMemorySourceRow(entry:$0) }
                }
            }
            if proposal.skipped > 0 {
                Text("有 \(proposal.skipped) 条因空间不足或 Markdown 代码块未闭合而跳过。").foregroundStyle(.orange)
            }
            DisclosureGroup("查看原文") {
                Text(verbatim:proposal.previous.isEmpty ? "空白记忆" : proposal.previous)
                    .textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)
            }
            TextEditor(text:$draft).frame(minHeight:220).font(.body.monospaced()).focused($editing)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
                .accessibilityIdentifier("bot-upkeep-draft")
            LabeledContent("UTF-8 字节",value:"\(draft.utf8.count) / \(BotDocuments.maxBytes)")
                .foregroundStyle(draft.utf8.count > BotDocuments.maxBytes ? Color.orange : Color.secondary)
            Button(Action.apply.rawValue) { confirmation = .apply }
                .disabled(session.busy || draft == proposal.previous || draft.utf8.count > BotDocuments.maxBytes)
                .accessibilityIdentifier("bot-upkeep-approve")
            Button(Action.discard.rawValue,role:.destructive) { confirmation = .discard }
                .disabled(session.busy).accessibilityIdentifier("bot-upkeep-discard")
        } header: {
            Text("审阅完整记忆")
        } footer: {
            Text("待办标题仅供审阅。请删除无长期价值、敏感或不可信的内容。直接改写条目后将视为手写内容，要保留来源可先保存再逐条修正。")
        }
    }

    private func read(preserveDraft: Bool = false) throws {
        let latest = try upkeep.overview(botID:bot.id)
        if !preserveDraft || overview?.proposal?.id != latest.proposal?.id {
            draft = latest.proposal?.suggested ?? ""
        }
        overview = latest
    }

    private func act(_ body: () throws -> Void) {
        issue = ""
        notice = ""
        do { try body() } catch { issue = error.localizedDescription }
    }

    private func reload() { act { try read() } }

    private func perform(_ action: Action) {
        guard !session.busy else { return }
        editing = false
        act {
            switch action {
            case .refresh:
                let changed = try upkeep.generate(botID:bot.id)
                notice = changed ? "已生成建议，尚未保存。" : "没有需要整理的内容。"
            case .apply:
                guard let proposal = overview?.proposal else { return }
                try upkeep.approve(proposal,botID:bot.id,edited:draft)
                notice = "已更新长期记忆。"
            case .undo:
                try upkeep.undo(botID:bot.id)
                notice = "已恢复上次整理前的记忆。"
            case .discard:
                guard let proposal = overview?.proposal else { return }
                try upkeep.discard(proposal,botID:bot.id)
                notice = "已忽略建议。"
            }
            try read()
        }
    }
}

import SwiftUI

/// The same form accepts an existing bot, a new template draft, or a blank bot.
@MainActor
struct BotIdentityEditor: View {
    @ObservedObject var session: Session
    @Environment(\.dismiss) private var dismiss
    private let initial: BotIdentity
    private let template: BotTemplates.Template?
    private let onDelete: (String) -> Void
    private let onSave: (BotIdentity) -> Void
    @State private var draft: BotIdentity
    @State private var editing = false
    @State private var loaded = false
    @State private var selectingModel = false
    @State private var selectingAvatar = false
    @State private var selectingWorkspace = false
    @State private var workspaceTarget: BotWorkspaceTarget?
    @State private var initialWorkspaceFolderID: String?
    @State private var workspaceResolution: BotWorkspaceResolution?
    @State private var workspaceChanged = false
    @State private var deleting = false
    @State private var discarding = false
    @State private var issue = ""
    @State private var savedModels = [String]()

    init(bot: BotIdentity?, session: Session,
         template: BotTemplates.Template? = nil,
         onDelete: @escaping (String) -> Void = { _ in },
         onSave: @escaping (BotIdentity) -> Void) {
        let seed = bot ?? BotIdentity(name:"")
        self.session = session
        self.initial = seed
        self.template = template
        self.onSave = onSave
        self.onDelete = onDelete
        _draft = State(initialValue:seed)
    }

    private var models: [ModelInfo] {
        ModelCatalog.choices(session.availableModels,current:session.activeModel,saved:savedModels)
    }

    private var efforts: [ReasoningEffort] {
        let target = draft.model.isEmpty ? session.activeModel : draft.model
        let reported = session.availableModels.first(where:{ $0.id == target })?.efforts
        return ReasoningEffort.allCases.filter { $0 == .automatic || reported?.contains($0) != false }
    }

    private var canSave: Bool {
        loaded && !session.busy && (!editing || draft != initial || workspaceChanged)
            && !draft.name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                identity
                workspaceSection
                parameters
                Section {
                    Toggle("启用 Bot",isOn:$draft.enabled)
                        .accessibilityIdentifier("bot-enabled")
                } footer: {
                    Text("保存后生效。暂停会保留身份和历史记录。")
                }
                if editing {
                    Section {
                        Button("删除 Bot",role:.destructive) { deleting = true }
                            .accessibilityIdentifier("bot-delete")
                    }
                }
            }
            .disabled(session.busy || !loaded)
            .navigationTitle(editing ? "编辑 Bot" : "新建 Bot")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) {
                    Button("取消") {
                        if initial != draft || workspaceChanged { discarding = true } else { dismiss() }
                    }.accessibilityIdentifier("bot-cancel")
                }
                ToolbarItem(placement:.confirmationAction) {
                    Button(editing ? "保存" : "创建") { commit() }
                        .disabled(!canSave).accessibilityIdentifier("bot-save")
                }
            }
            .interactiveDismissDisabled(draft != initial || workspaceChanged)
            .onAppear { load() }
            .sheet(isPresented:$selectingModel) {
                ModelList(models:models,selected:draft.model) { draft.model = $0.id }
            }
            .sheet(isPresented:$selectingAvatar) {
                BotAvatarPickerSheet(avatar:$draft.avatar,colorHex:$draft.avatarColor)
                    .presentationDetents([.medium,.large])
                    .presentationDragIndicator(.visible)
            }
            .sheet(isPresented:$selectingWorkspace) {
                BotWorkspacePickerSheet(
                    session: session,
                    selectedFolderID: workspaceChanged ? workspaceTarget?.folderID : initialWorkspaceFolderID,
                    brokenResolution: workspaceChanged ? nil : workspaceResolution,
                    onSelect: { target in
                        workspaceTarget = target
                        workspaceChanged = target?.folderID != initialWorkspaceFolderID
                    },
                    onRebindReplaced: editing ? {
                        do {
                            try session.rebindReplacedBot(initial.id)
                            let res = session.resolveBotWorkspace(for: initial.id)
                            workspaceResolution = res
                            initialWorkspaceFolderID = res.binding?.folderID
                            workspaceChanged = false
                        } catch { issue = error.localizedDescription }
                    } : nil
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
            .alert("删除“\(initial.name)”？",isPresented:$deleting) {
                Button("取消",role:.cancel) {}
                Button("删除",role:.destructive) { commit(delete:true) }
            } message: {
                Text("将删除 Bot、人格记忆、消息、自动化和 Worker 记录。旧主会话与任务历史仍存于本机。此操作无法撤销。")
            }
            .alert("放弃本次修改？",isPresented:$discarding) {
                Button("继续编辑",role:.cancel) {}
                Button("放弃",role:.destructive) { dismiss() }
            }
            .alert("无法更新 Bot",isPresented:Binding(get:{ !issue.isEmpty },set:{ if !$0 { issue = "" } })) {
                Button("知道了",role:.cancel) {}
            } message: { Text(issue) }
        }
    }

    private var identity: some View {
        Section {
            HStack(spacing:14) {
                ZStack(alignment:.bottomTrailing) {
                    Button { selectingAvatar = true } label: {
                        BotAvatarView(avatar:draft.avatar,colorHex:draft.avatarColor,size:56,circular:false)
                    }.buttonStyle(.plain).accessibilityLabel("选择头像").accessibilityIdentifier("bot-avatar")
                    Button {
                        draft.avatar = BotAvatar.randomMascot(excluding:draft.avatar)
                    } label: {
                        Image(systemName:"shuffle").font(.system(size:10,weight:.semibold))
                            .frame(width:22,height:22)
                            .background(Color.white,in:Circle())
                            .overlay(Circle().stroke(Color.black.opacity(0.1),lineWidth:0.7))
                    }.buttonStyle(.plain).offset(x:4,y:4).accessibilityLabel("随机换头像")
                }
                TextField("Bot 名称",text:$draft.name)
                    .font(.headline).accessibilityIdentifier("bot-name")
            }
            ScrollView(.horizontal,showsIndicators:false) {
                HStack(spacing:8) {
                    ForEach(BotAvatar.pickableMascotIDs.prefix(12),id:\.self) { id in
                        let value = BotAvatar.mascotValue(id)
                        Button {
                            draft.avatar = value
                        } label: {
                            BotAvatarView(avatar:value,colorHex:draft.avatarColor,size:40,circular:false)
                                .overlay(
                                    RoundedRectangle(cornerRadius:10,style:.continuous)
                                        .stroke(draft.avatar == value ? Color.primary : Color.clear,lineWidth:2)
                                )
                        }.buttonStyle(.plain).accessibilityAddTraits(draft.avatar == value ? .isSelected : [])
                    }
                    Button("更多头像…") { selectingAvatar = true }
                        .font(.caption.weight(.medium))
                        .padding(.horizontal,10).frame(height:36)
                        .background(surface,in:Capsule())
                }.padding(.vertical,2)
            }
            TextField("描述职责和风格，例如：审查代码，并用中文说明测试结果。",text:$draft.purpose,axis:.vertical)
                .lineLimit(4...12).accessibilityIdentifier("bot-purpose")
            Text("\(draft.purpose.utf8.count) / \(BotIdentity.purposeLimit) 字节")
                .font(.caption.monospacedDigit())
                .foregroundStyle(draft.purpose.utf8.count > BotIdentity.purposeLimit ? Color.red : Color.secondary)
        } header: { Text("身份与职责") } footer: {
            Text("可点头像自选吉祥物、背景色或表情符号。职责会随 Bot 的请求发送给模型，请勿填写密钥或隐私。")
        }
    }

    private var workspaceSection: some View {
        let label: String = {
            if workspaceChanged {
                return workspaceTarget?.displayLocation ?? "不绑定（独立空间）"
            }
            if let res = workspaceResolution {
                return res.displayLocation
            }
            return "不绑定（独立空间）"
        }()
        return Section {
            Button {
                selectingWorkspace = true
            } label: {
                LabeledContent("工作空间", value: label)
            }
            .accessibilityIdentifier("bot-editor-workspace")
            if !workspaceChanged, let res = workspaceResolution, res.isBrokenBinding {
                Text(res.issueMessage ?? "绑定目录不可用")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text("工作空间与绑定项目")
        } footer: {
            Text("可选绑定主工作树或指定工作树；不绑定时仅在 Bot 独立隔离目录中工作，不借用其他项目。")
        }
    }

    private var parameters: some View {
        Section {
            HStack {
                TextField("模型 ID，留空跟随当前模型",text:$draft.model)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("bot-model")
                if !draft.model.isEmpty {
                    Button("跟随当前") { draft.model = "" }.buttonStyle(.borderless)
                }
                if !models.isEmpty {
                    Button { selectingModel = true } label: {
                        Image(systemName:"list.bullet").frame(width:40,height:40)
                    }.buttonStyle(.borderless).accessibilityLabel("选择模型")
                }
            }
            if Connection.detect(session.endpoint) == .anthropic {
                Text("当前 Anthropic 接口使用模型默认思考设置。").font(.footnote).foregroundStyle(.secondary)
            } else {
                EffortPicker(effort:$draft.effort,choices:efforts)
                    .accessibilityIdentifier("bot-effort")
            }
        } header: { Text("运行设置") } footer: {
            Text("使用当前中转站。只需填写模型 ID，密钥由连接设置管理。")
        }
        .onChange(of:draft.model) { _,_ in
            if !efforts.contains(draft.effort) { draft.effort = .automatic }
        }
    }

    private func load() {
        guard !loaded else { return }
        do {
            let existing = try BotStore.shared.bots().first { $0.id == initial.id }
            guard existing == nil || existing == initial else { throw Failure("Bot 已更新，请重新打开编辑器") }
            editing = existing != nil
            if editing {
                let res = session.resolveBotWorkspace(for: initial.id)
                workspaceResolution = res
                initialWorkspaceFolderID = res.binding?.folderID
            } else {
                workspaceResolution = nil
                initialWorkspaceFolderID = nil
            }
            savedModels = ((try? RelayProfiles.list()) ?? []).filter { $0.endpoint == session.endpoint }.map(\.model)
            loaded = true
        } catch { issue = error.localizedDescription }
    }

    private func commit(delete: Bool = false) {
        guard loaded, !session.busy, delete ? editing : canSave else { return }
        do {
            let store = BotStore.shared
            let value = try store.transaction { () throws -> BotIdentity in
                let current = try store.bots().first { $0.id == initial.id }
                guard editing ? current == initial : current == nil else {
                    throw Failure("Bot 已被修改或删除，请重新打开编辑器")
                }
                if delete {
                    try store.deleteBot(initial.id)
                    return initial
                }
                let item = try draft.validated()
                guard Connection.detect(session.endpoint) == .anthropic || efforts.contains(item.effort)
                else { throw Failure("当前模型不支持该思考强度，请重新选择") }
                try store.upsert(item)
                return item
            }
            if delete {
                onDelete(value.id)
            } else {
                if !editing, let template, template.isComponentTemplate {
                    try BotTemplates.applyTemplateArtifacts(template, toBotID: value.id, botStore: store)
                }
                if workspaceChanged {
                    if let target = workspaceTarget {
                        try session.bindBot(value.id, to: target)
                    } else {
                        try session.unbindBot(value.id)
                    }
                }
                onSave(value)
            }
            dismiss()
        } catch { issue = error.localizedDescription }
    }
}

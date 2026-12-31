import SwiftUI

/// White rounded modal sheet for creating a Bot (aligned with reference screenshot 1).
/// Supports real device subtitle, mascot shuffle & custom picker, name, multiline purpose,
/// agent/model picker, and template catalog (no import from other apps / no create from link).
@MainActor
struct NewBotSheet: View {
    @ObservedObject var session: Session
    var onCreated: (BotIdentity) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var purpose = ""
    @State private var avatar = BotAvatar.randomMascot()
    @State private var avatarColor: String? = BotAvatar.defaultColorHex
    @State private var model = ""
    @State private var effort: ReasoningEffort = .automatic
    @State private var selectedWorkspaceTarget: BotWorkspaceTarget? = nil
    @State private var appliedTemplate: BotTemplates.Template?
    @State private var showAvatarPicker = false
    @State private var showModelPicker = false
    @State private var showWorkspacePicker = false
    @State private var showTemplates = false
    @State private var issue = ""

    private let sheetSurface = Color(red: 0.955, green: 0.955, blue: 0.965)

    private var canCreate: Bool {
        !session.busy && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var effectiveModelLabel: String {
        if !model.isEmpty { return model }
        if !session.model.isEmpty { return session.model }
        return "跟随当前模型"
    }

    private var modelChoices: [ModelInfo] {
        session.catalogModelChoices()
    }

    private var efforts: [ReasoningEffort] {
        let target = model.isEmpty ? session.activeModel : model
        let reported = session.availableModels.first(where: { $0.id == target })?.efforts
        return ReasoningEffort.allCases.filter { $0 == .automatic || reported?.contains($0) != false }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(spacing: 16) {
                    avatarHero
                    mainFormCard
                    templateCard
                    if !issue.isEmpty {
                        SettingsNotice(tone: .warning, text: issue)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 28)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .background(sheetSurface.ignoresSafeArea())
        .tint(Color(white: 0.09))
        .preferredColorScheme(.light)
        .sheet(isPresented: $showAvatarPicker) {
            BotAvatarPickerSheet(avatar: $avatar, colorHex: $avatarColor)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showModelPicker) {
            NewBotModelSheet(
                models: modelChoices,
                selectedModel: $model,
                effort: $effort,
                efforts: efforts,
                isAnthropic: Connection.detect(session.endpoint) == .anthropic,
                currentDefaultModel: session.model
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showWorkspacePicker) {
            BotWorkspacePickerSheet(
                session: session,
                selectedFolderID: selectedWorkspaceTarget?.folderID,
                brokenResolution: nil
            ) { target in
                selectedWorkspaceTarget = target
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showTemplates) {
            BotTemplatePickerSheet(existingBots: session.bots) { selected in
                if let template = selected {
                    applyTemplate(template)
                } else {
                    clearTemplate()
                }
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
    }

    private var header: some View {
        ZStack {
            HStack {
                Button("取消") { dismiss() }
                    .font(.system(size: 16))
                    .foregroundStyle(Color.primary)
                    .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                    .accessibilityIdentifier("new-bot-cancel")
                Spacer()
                Button("创建") { createBot() }
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(canCreate ? Color.primary : muted.opacity(0.6))
                    .disabled(!canCreate)
                    .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                    .accessibilityIdentifier("new-bot-create")
            }
            VStack(spacing: 2) {
                Text("新建 bot")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.primary)
                Text(verbatim: "在 \(BotDeviceInfo.currentName) 上运行")
                    .font(.system(size: 12))
                    .foregroundStyle(muted)
                    .lineLimit(1)
            }
            .padding(.horizontal, 68)
            .allowsHitTesting(false)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    private var avatarHero: some View {
        ZStack(alignment: .bottomTrailing) {
            Button {
                showAvatarPicker = true
            } label: {
                BotAvatarView(avatar: avatar, colorHex: avatarColor, size: 84, circular: false)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("自选 Bot 头像")
            .accessibilityIdentifier("new-bot-avatar")

            Button {
                avatar = BotAvatar.randomMascot(excluding: avatar)
            } label: {
                Image(systemName: "shuffle")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color(white: 0.2))
                    .frame(width: 28, height: 28)
                    .background(Color.white, in: Circle())
                    .overlay(Circle().stroke(Color.black.opacity(0.08), lineWidth: 0.8))
                    .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
            }
            .buttonStyle(.plain)
            .offset(x: 6, y: 6)
            .accessibilityLabel("随机换头像")
            .accessibilityIdentifier("new-bot-shuffle-avatar")
        }
        .padding(.vertical, 8)
    }

    private var mainFormCard: some View {
        VStack(spacing: 0) {
            TextField("为你的 bot 命名", text: $name)
                .font(.system(size: 16))
                .padding(.horizontal, 16)
                .frame(height: 50)
                .accessibilityIdentifier("new-bot-name")

            Divider().padding(.leading, 16).opacity(0.6)

            ZStack(alignment: .topLeading) {
                if purpose.isEmpty {
                    Text("它是谁，负责做什么")
                        .font(.system(size: 15))
                        .foregroundStyle(muted.opacity(0.75))
                        .padding(.horizontal, 16)
                        .padding(.top, 14)
                        .allowsHitTesting(false)
                }
                TextEditor(text: $purpose)
                    .font(.system(size: 15))
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .frame(minHeight: 96, maxHeight: 168)
                    .accessibilityLabel("职责说明")
                    .accessibilityIdentifier("new-bot-purpose")
            }

            Divider().padding(.leading, 16).opacity(0.6)

            Button {
                showModelPicker = true
            } label: {
                HStack(spacing: 10) {
                    Text("智能体")
                        .font(.system(size: 15.5, weight: .medium))
                        .foregroundStyle(Color.primary)
                    Spacer(minLength: 8)
                    HStack(spacing: 6) {
                        ModelFamilyIcon(modelID: model.isEmpty ? session.model : model, accented: false)
                            .frame(width: 16, height: 16)
                        Text(verbatim: effectiveModelLabel)
                            .font(.system(size: 15))
                            .foregroundStyle(Color(white: 0.25))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(muted)
                    }
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 50)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("new-bot-agent")

            Divider().padding(.leading, 16).opacity(0.6)

            Button {
                showWorkspacePicker = true
            } label: {
                HStack(spacing: 10) {
                    Text("绑定项目")
                        .font(.system(size: 15.5, weight: .medium))
                        .foregroundStyle(Color.primary)
                    Spacer(minLength: 8)
                    HStack(spacing: 6) {
                        Image(systemName: selectedWorkspaceTarget == nil ? "tray.full" : (selectedWorkspaceTarget?.isMainWorktree == false ? "arrow.triangle.branch" : "folder"))
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(muted)
                        Text(verbatim: selectedWorkspaceTarget?.displayLocation ?? "不绑定（独立空间）")
                            .font(.system(size: 15))
                            .foregroundStyle(Color(white: 0.25))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(muted)
                    }
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 50)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("new-bot-workspace")
        }
        .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var templateCard: some View {
        VStack(spacing: 0) {
            Button {
                showTemplates = true
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(Color(white: 0.28))
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(appliedTemplate == nil ? "使用模板" : "已套用模板：\(appliedTemplate?.name ?? "")")
                            .font(.system(size: 15.5, weight: .medium))
                            .foregroundStyle(Color.primary)
                        if appliedTemplate != nil {
                            Text("预填内容可自由编辑，不会自动开启外部动作")
                                .font(.caption)
                                .foregroundStyle(muted)
                        }
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(muted.opacity(0.75))
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 52)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("new-bot-use-template")

            if let appliedTemplate, appliedTemplate.isComponentTemplate {
                let status = BotTemplates.recommendedComponentStatus(for: appliedTemplate)
                if !status.installed.isEmpty || !status.missing.isEmpty {
                    Divider().padding(.leading, 16).opacity(0.6)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("预设推荐组件（不自动开启写/委派或连接器）")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(muted)
                        if !status.installed.isEmpty {
                            Text("创建时自动启用：\(status.installed.joined(separator: "、"))")
                                .font(.caption)
                                .foregroundStyle(Color(red: 0.12, green: 0.50, blue: 0.32))
                        }
                        if !status.missing.isEmpty {
                            Text("尚未安装（可在组件中心导入）：\(status.missing.joined(separator: "、"))")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }
            }

            if appliedTemplate != nil {
                Divider().padding(.leading, 16).opacity(0.6)
                Button(role: .destructive) {
                    clearTemplate()
                } label: {
                    HStack {
                        Text("清除模板预填")
                            .font(.system(size: 14.5))
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .frame(height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("new-bot-clear-template")
            }
        }
        .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func applyTemplate(_ template: BotTemplates.Template) {
        let draft = template.draft(existing: session.bots)
        appliedTemplate = template
        name = draft.name
        purpose = draft.purpose
        avatar = draft.avatar
        avatarColor = draft.avatarColor ?? BotAvatar.defaultColorHex
        issue = ""
    }

    private func clearTemplate() {
        appliedTemplate = nil
        name = ""
        purpose = ""
        avatar = BotAvatar.randomMascot(excluding: avatar)
        avatarColor = BotAvatar.defaultColorHex
        issue = ""
    }

    private func createBot() {
        guard canCreate else { return }
        do {
            let store = BotStore.shared
            let created = try store.transaction { () throws -> BotIdentity in
                let existing = try store.bots()
                let draft = BotIdentity(
                    name: name,
                    avatar: avatar,
                    purpose: purpose,
                    model: model,
                    effort: effort,
                    enabled: true,
                    avatarColor: avatarColor
                )
                let checked = try draft.validated(among: existing)
                try store.upsert(checked)
                return checked
            }
            if let template = appliedTemplate, template.isComponentTemplate {
                do {
                    try BotTemplates.applyTemplateArtifacts(template, toBotID: created.id, botStore: store)
                } catch {
                    try? store.deleteBot(created.id)
                    throw error
                }
            }
            if let target = selectedWorkspaceTarget {
                do {
                    try session.bindBot(created.id, to: target)
                } catch {
                    try? store.deleteBot(created.id)
                    throw error
                }
            }
            session.refreshBots()
            dismiss()
            onCreated(created)
        } catch {
            issue = error.localizedDescription
        }
    }
}

/// Sheet for picking the Bot's agent/model and optional reasoning effort.
@MainActor
private struct NewBotModelSheet: View {
    let models: [ModelInfo]
    @Binding var selectedModel: String
    @Binding var effort: ReasoningEffort
    let efforts: [ReasoningEffort]
    let isAnthropic: Bool
    let currentDefaultModel: String
    @Environment(\.dismiss) private var dismiss
    @State private var customModel = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        selectedModel = ""
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("跟随当前模型")
                                    .foregroundStyle(Color.primary)
                                if !currentDefaultModel.isEmpty {
                                    Text(verbatim: currentDefaultModel)
                                        .font(.caption)
                                        .foregroundStyle(muted)
                                }
                            }
                            Spacer()
                            if selectedModel.isEmpty {
                                Image(systemName: "checkmark")
                                    .font(.subheadline.weight(.semibold))
                            }
                        }
                    }
                    ForEach(models, id: \.id) { item in
                        Button {
                            selectedModel = item.id
                        } label: {
                            HStack(spacing: 10) {
                                ModelFamilyIcon(modelID: item.id, accented: selectedModel == item.id)
                                    .frame(width: 16, height: 16)
                                Text(verbatim: item.id)
                                    .foregroundStyle(Color.primary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                if selectedModel == item.id {
                                    Image(systemName: "checkmark")
                                        .font(.subheadline.weight(.semibold))
                                }
                            }
                        }
                    }
                } header: {
                    Text("可用模型")
                }

                Section {
                    HStack {
                        TextField("自定义模型 ID", text: $customModel)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("使用") {
                            let clean = customModel.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !clean.isEmpty { selectedModel = clean }
                        }
                        .disabled(customModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                } header: {
                    Text("手动指定")
                }

                if !isAnthropic {
                    Section("思考强度") {
                        EffortPicker(effort: $effort, choices: efforts)
                    }
                }
            }
            .settingsFormSurface()
            .navigationTitle("选择智能体与模型")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear { customModel = selectedModel }
        }
        .settingsTheme()
    }
}

/// Template catalog browser & preview sheet adapted from stablyai/orca MobileBotTemplatesSheet.
@MainActor
struct BotTemplatePickerSheet: View {
    let existingBots: [BotIdentity]
    let onPick: (BotTemplates.Template?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selectedCategory: BotTemplates.Category? = nil
    @State private var previewing: BotTemplates.Template?

    private let sheetSurface = Color(red: 0.955, green: 0.955, blue: 0.965)

    private var filteredTemplates: [BotTemplates.Template] {
        BotTemplates.allTemplates().filter { template in
            (selectedCategory == nil || template.category == selectedCategory) && template.matches(query)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                searchBar
                categoryPills
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if filteredTemplates.isEmpty {
                            VStack(spacing: 8) {
                                Text("没有匹配的模板")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(Color.primary)
                                Button("清除搜索") {
                                    query = ""
                                    selectedCategory = nil
                                }
                                .font(.subheadline)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 36)
                        } else {
                            ForEach(BotTemplates.Category.allCases, id: \.rawValue) { category in
                                let items = filteredTemplates.filter { $0.category == category }
                                if !items.isEmpty {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text("\(category.rawValue) · \(items.count)")
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(muted)
                                            .padding(.horizontal, 6)
                                        VStack(spacing: 0) {
                                            ForEach(Array(items.enumerated()), id: \.element.id) { index, template in
                                                Button {
                                                    previewing = template
                                                } label: {
                                                    HStack(spacing: 12) {
                                                        BotAvatarView(
                                                            avatar: template.avatar,
                                                            colorHex: BotAvatar.defaultColorHex,
                                                            size: 38,
                                                            circular: false
                                                        )
                                                        VStack(alignment: .leading, spacing: 2) {
                                                            HStack(spacing: 6) {
                                                                Text(verbatim: template.name)
                                                                    .font(.system(size: 15, weight: .medium))
                                                                    .foregroundStyle(Color.primary)
                                                                if template.isComponentTemplate {
                                                                    SettingsBadge(text: "组件", tone: .positive)
                                                                }
                                                            }
                                                            Text(verbatim: template.tagline)
                                                                .font(.caption)
                                                                .foregroundStyle(muted)
                                                                .lineLimit(2)
                                                        }
                                                        Spacer(minLength: 6)
                                                        Image(systemName: "chevron.right")
                                                            .font(.system(size: 12, weight: .semibold))
                                                            .foregroundStyle(muted.opacity(0.65))
                                                    }
                                                    .padding(.horizontal, 14)
                                                    .padding(.vertical, 10)
                                                    .contentShape(Rectangle())
                                                }
                                                .buttonStyle(.plain)
                                                .accessibilityIdentifier("template-picker-row-" + template.id)
                                                if index < items.count - 1 {
                                                    Divider().padding(.leading, 64).opacity(0.6)
                                                }
                                            }
                                        }
                                        .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                    }
                                }
                            }
                        }

                        Button {
                            onPick(nil)
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "plus")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(muted)
                                    .frame(width: 38, height: 38)
                                    .background(sheetSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("空白 Bot")
                                        .font(.system(size: 15, weight: .medium))
                                        .foregroundStyle(Color.primary)
                                    Text("从头自定义名称与职责，不使用模板")
                                        .font(.caption)
                                        .foregroundStyle(muted)
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("template-picker-blank")
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 28)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .background(sheetSurface.ignoresSafeArea())
            .navigationTitle("Bot 模板")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .navigationDestination(item: $previewing) { template in
                BotTemplatePreviewPage(template: template) {
                    onPick(template)
                    dismiss()
                }
            }
        }
        .tint(Color(white: 0.09))
        .preferredColorScheme(.light)
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14))
                .foregroundStyle(muted)
            TextField("搜索模板、场景或关键词", text: $query)
                .font(.system(size: 14.5))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier("template-picker-search")
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(muted)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(Color.white, in: Capsule())
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private var categoryPills: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                categoryChip(nil, title: "全部")
                ForEach(BotTemplates.Category.allCases, id: \.rawValue) { category in
                    categoryChip(category, title: category.rawValue)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    private func categoryChip(_ category: BotTemplates.Category?, title: String) -> some View {
        let active = selectedCategory == category
        return Button {
            selectedCategory = category
        } label: {
            Text(title)
                .font(.system(size: 13.5, weight: active ? .semibold : .regular))
                .foregroundStyle(active ? Color.white : Color.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(active ? Color(white: 0.12) : Color.white, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("template-category-" + (category?.rawValue ?? "all"))
    }
}

@MainActor
private struct BotTemplatePreviewPage: View {
    let template: BotTemplates.Template
    let onApply: () -> Void
    private let sheetSurface = Color(red: 0.955, green: 0.955, blue: 0.965)

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                VStack(spacing: 10) {
                    BotAvatarView(
                        avatar: template.avatar,
                        colorHex: BotAvatar.defaultColorHex,
                        size: 76,
                        circular: false
                    )
                    Text(verbatim: template.name)
                        .font(.title3.weight(.semibold))
                    Text(verbatim: template.tagline)
                        .font(.subheadline)
                        .foregroundStyle(muted)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 8)

                VStack(alignment: .leading, spacing: 12) {
                    detailRow("关注范围", value: template.watches)
                    Divider().opacity(0.5)
                    detailRow("主要职责", value: template.purpose)
                    Divider().opacity(0.5)
                    detailRow("汇报时机", value: template.reports)
                    Divider().opacity(0.5)
                    detailRow("所需资料", value: template.needs)
                    if !template.suggestedConnectors.isEmpty || template.suggestedSchedule != nil {
                        Divider().opacity(0.5)
                        VStack(alignment: .leading, spacing: 6) {
                            Text("参考能力（不会自动开启）")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(muted)
                            HStack(spacing: 6) {
                                ForEach(template.suggestedConnectors, id: \.self) { name in
                                    SettingsBadge(text: name, tone: .neutral)
                                }
                                if let schedule = template.suggestedSchedule {
                                    SettingsBadge(text: schedule, tone: .neutral)
                                }
                            }
                        }
                    }
                    if template.isComponentTemplate {
                        Divider().opacity(0.5)
                        let status = BotTemplates.recommendedComponentStatus(for: template)
                        VStack(alignment: .leading, spacing: 6) {
                            Text("来源组件")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(muted)
                            HStack(spacing: 6) {
                                SettingsBadge(text: template.sourceComponentID ?? "", tone: .positive)
                                if let ver = template.sourceComponentVersion {
                                    SettingsBadge(text: "v\(ver)", tone: .neutral)
                                }
                            }
                            if !template.recommendedComponents.isEmpty {
                                Text("推荐组件")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(muted)
                                    .padding(.top, 4)
                                if !status.installed.isEmpty {
                                    Text("已安装（创建时自动启用）：\(status.installed.joined(separator: "、"))")
                                        .font(.caption)
                                        .foregroundStyle(Color(red: 0.12, green: 0.50, blue: 0.32))
                                }
                                if !status.missing.isEmpty {
                                    Text("未安装（仅提示，可在组件中心导入）：\(status.missing.joined(separator: "、"))")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                    if let setup = template.needsSetup {
                        Divider().opacity(0.5)
                        SettingsNotice(tone: .info, text: setup)
                    }
                }
                .padding(16)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                VStack(alignment: .leading, spacing: 8) {
                    Text("示例汇报")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(muted)
                    ForEach(template.exampleLines, id: \.self) { line in
                        Text(verbatim: line)
                            .font(.subheadline)
                            .foregroundStyle(Color.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(16)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                Text("应用模板后可在创建表单中继续修改名称、头像和职责，不会自动授权连接器或开启任何外部动作。")
                    .font(.caption)
                    .foregroundStyle(muted)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)

                Button(action: onApply) {
                    Text("使用此模板")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .background(Color(white: 0.1), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("bot-template-apply-" + template.id)
            }
            .padding(16)
        }
        .background(sheetSurface.ignoresSafeArea())
        .navigationTitle(template.category.rawValue)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func detailRow(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(muted)
            Text(verbatim: value)
                .font(.subheadline)
                .foregroundStyle(Color.primary)
        }
    }
}

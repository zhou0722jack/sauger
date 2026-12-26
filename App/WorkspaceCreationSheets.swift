import SwiftUI

// MARK: - Shared Model Picker Sheet for Project / Worktree Creation

struct WorkspaceModelPickerSheet: View {
    @EnvironmentObject private var app: Session
    @Environment(\.dismiss) private var dismiss

    let title: String
    let defaultTitle: String
    let defaultSubtitle: String
    let selected: String?
    let choose: (String?) -> Void

    @State private var search = ""
    @State private var loading = false
    @State private var issue = ""
    @State private var fetchTask: Task<Void, Never>?

    private var models: [ModelInfo] {
        let all = app.catalogModelChoices()
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return all }
        return all.filter { $0.id.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        choose(nil)
                        dismiss()
                    } label: {
                        HStack(spacing: 10) {
                            ModelFamilyIcon(modelID: defaultSubtitle)
                                .frame(width: 16, height: 16)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(defaultTitle)
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text(verbatim: defaultSubtitle.isEmpty ? "尚未在设置中配置默认模型" : defaultSubtitle)
                                    .font(.caption)
                                    .foregroundStyle(muted)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer(minLength: 8)
                            if selected == nil {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(mint)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .accessibilityIdentifier("workspace-model-default")
                }

                Section {
                    if !issue.isEmpty {
                        SettingsNotice(tone: .warning, text: issue)
                    }
                    if models.isEmpty {
                        if loading {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("正在拉取模型列表…").font(.subheadline).foregroundStyle(muted)
                            }
                        } else {
                            Text(app.endpoint.isEmpty
                                 ? "尚未配置中转站地址，可先在「设置」中连接模型接口。"
                                 : "没有可选模型，可点击右上角刷新拉取。")
                                .font(.subheadline)
                                .foregroundStyle(muted)
                        }
                    } else {
                        ForEach(models) { item in
                            Button {
                                choose(item.id)
                                dismiss()
                            } label: {
                                HStack(spacing: 10) {
                                    ModelFamilyIcon(modelID: item.id)
                                        .frame(width: 16, height: 16)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(verbatim: item.id)
                                            .font(.body.monospaced())
                                            .foregroundStyle(.primary)
                                            .lineLimit(2)
                                            .truncationMode(.middle)
                                        if let size = item.context {
                                            Text("上下文 \(size.formatted()) tokens")
                                                .font(.caption)
                                                .foregroundStyle(muted)
                                        }
                                    }
                                    Spacer(minLength: 8)
                                    if selected == item.id {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(mint)
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                            .accessibilityIdentifier("workspace-model-option-" + item.id)
                        }
                    }
                } header: {
                    Text("可用模型 · \(models.count)")
                }
            }
            .scrollContentBackground(.hidden)
            .background(surface)
            .searchable(text: $search, prompt: "搜索模型 ID")
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                if !app.endpoint.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        if loading {
                            ProgressView().controlSize(.small)
                        } else {
                            Button {
                                refresh()
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .accessibilityLabel("刷新模型列表")
                        }
                    }
                }
            }
            .onAppear {
                if app.availableModels.isEmpty && !app.endpoint.isEmpty {
                    refresh()
                }
            }
            .onDisappear {
                fetchTask?.cancel()
            }
        }
        .settingsTheme()
    }

    private func refresh() {
        guard !loading, !app.endpoint.isEmpty else { return }
        issue = ""
        loading = true
        fetchTask = Task { @MainActor in
            defer { loading = false }
            do {
                try await app.refreshModels()
            } catch {
                if !Task.isCancelled {
                    issue = error.localizedDescription
                }
            }
        }
    }
}

// MARK: - New Project Sheet

@MainActor
struct NewProjectSheet: View {
    @EnvironmentObject private var app: Session
    @Environment(\.dismiss) private var dismiss

    let openChatOnCreate: Bool
    var onCreated: ((ProjectStore.CreationResult) -> Void)? = nil

    @State private var name = ""
    @State private var selectedModel: String? = nil
    @State private var makeInitialCommit = false
    @State private var editingAuthor = false
    @State private var authorName = ""
    @State private var authorEmail = ""
    @State private var saveAuthorToSettings = true
    @State private var showModelPicker = false
    @State private var submitting = false
    @State private var issue = ""
    @State private var initialized = false

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var nameError: String? {
        guard !trimmedName.isEmpty else { return nil }
        do {
            let valid = try ProjectStore.validateNameFormat(trimmedName)
            if app.projects.contains(where: { $0.id.caseInsensitiveCompare(valid) == .orderedSame }) {
                return "该名称已存在，请换一个名称"
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private var draftAuthor: GitAuthor {
        GitAuthor(name: authorName, email: authorEmail)
    }

    private var splitConflict: Bool {
        app.splitSession?.busy == true
    }

    private var canSubmit: Bool {
        !submitting &&
        !app.busy &&
        !app.workspaceOperationBusy &&
        !splitConflict &&
        !trimmedName.isEmpty &&
        nameError == nil &&
        (!makeInitialCommit || draftAuthor.isValid)
    }

    private var modelSummary: String {
        if let selectedModel, !selectedModel.isEmpty {
            return selectedModel
        }
        return app.model.isEmpty ? "跟随默认（未配置）" : "跟随默认 · \(app.model)"
    }

    var body: some View {
        NavigationStack {
            Form {
                if app.busy || splitConflict {
                    Section {
                        SettingsNotice(
                            tone: .warning,
                            text: splitConflict
                                ? "分屏会话正在运行，请先停止或关闭分屏后再新建项目。"
                                : "当前会话正在运行，请等待完成后再新建项目。"
                        )
                    }
                }

                Section {
                    TextField("项目名称", text: $name)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("new-project-name")
                    if let nameError {
                        SettingsNotice(tone: .warning, text: nameError)
                    }
                } header: {
                    Text("项目名称")
                } footer: {
                    Text("在 Sauger 文稿中新建本地 Git 仓库，默认分支为 main。仓库根目录即主工作树（侧栏显示为 master 和房子标记），不另建 master 分支或目录，也不推送远端。")
                }

                Section {
                    Button {
                        showModelPicker = true
                    } label: {
                        HStack(spacing: 10) {
                            ModelFamilyIcon(modelID: selectedModel ?? app.model)
                                .frame(width: 16, height: 16)
                            Text("默认模型")
                                .foregroundStyle(.primary)
                            Spacer(minLength: 8)
                            Text(verbatim: modelSummary)
                                .font(.subheadline)
                                .foregroundStyle(selectedModel == nil ? muted : mint)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(muted.opacity(0.7))
                        }
                    }
                    .accessibilityIdentifier("new-project-model")
                } header: {
                    Text("模型设置（可选）")
                } footer: {
                    Text("将作为该项目首个对话及后续新对话的默认模型，跨重启保存；不会修改全局模型、已有会话或 Bots。")
                }

                Section {
                    Toggle("创建后提交 README.md（本地首次提交）", isOn: $makeInitialCommit)
                        .accessibilityIdentifier("new-project-initial-commit")

                    if makeInitialCommit {
                        if app.author.isValid && !editingAuthor {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("使用已保存的 Git 身份")
                                        .font(.subheadline.weight(.medium))
                                    Text(verbatim: "\(authorName) <\(authorEmail)>")
                                        .font(.caption)
                                        .foregroundStyle(muted)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer(minLength: 8)
                                Button("修改") { editingAuthor = true }
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(mint)
                            }
                        } else {
                            TextField("Git 提交者姓名", text: $authorName)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                                .accessibilityIdentifier("new-project-author-name")
                            TextField("Git 提交邮箱", text: $authorEmail)
                                .keyboardType(.emailAddress)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                                .accessibilityIdentifier("new-project-author-email")
                            Toggle("保存到本机 Git 身份设置", isOn: $saveAuthorToSettings)
                            if !draftAuthor.isValid {
                                SettingsNotice(
                                    tone: .warning,
                                    text: "请填写有效的 Git 姓名与包含 @ 的邮箱（不会虚构身份），或关闭上方开关先创建未提交仓库。"
                                )
                            }
                        }
                    } else {
                        SettingsNotice(
                            tone: .info,
                            text: app.author.isValid
                                ? "将初始化尚无提交（unborn）的 main 仓库，暂无法直接派生工作树；之后可在源代码控制中提交 README.md 完成首次提交。"
                                : "尚未设置 Git 身份。可直接先创建项目（main 尚无提交）；如需立即派生工作树，可开启上方开关填写 Git 身份，或在创建后前往「设置 → Git 身份」配置并在源代码控制中提交 README.md。"
                        )
                    }
                } header: {
                    Text("Git 首次提交")
                } footer: {
                    Text("仅对本次新建时生成的 README.md 做本地首次提交，让 main 可立即派生工作树；绝不虚构 Git 身份，也绝不自动提交任何已有文件。")
                }

                if !issue.isEmpty {
                    Section {
                        SettingsNotice(tone: .error, text: issue)
                    }
                }
            }
            .disabled(submitting)
            .settingsFormSurface()
            .navigationTitle("新建项目")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(submitting)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .disabled(submitting)
                        .accessibilityIdentifier("new-project-cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    if submitting {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("创建") { submit() }
                            .fontWeight(.semibold)
                            .disabled(!canSubmit)
                            .accessibilityIdentifier("new-project-submit")
                    }
                }
            }
            .sheet(isPresented: $showModelPicker) {
                WorkspaceModelPickerSheet(
                    title: "选择项目默认模型",
                    defaultTitle: "使用全局默认模型",
                    defaultSubtitle: app.model,
                    selected: selectedModel
                ) { chosen in
                    selectedModel = chosen
                }
                .environmentObject(app)
            }
            .onAppear {
                guard !initialized else { return }
                initialized = true
                authorName = app.authorName
                authorEmail = app.authorEmail
                makeInitialCommit = app.author.isValid
                editingAuthor = !app.author.isValid
            }
        }
        .settingsTheme()
    }

    private func submit() {
        guard canSubmit else { return }
        issue = ""
        submitting = true
        let projectName = name
        let chosenModel = selectedModel
        let commitAuthor: GitAuthor? = makeInitialCommit ? draftAuthor.normalized : nil
        let persistAuthor = makeInitialCommit && saveAuthorToSettings &&
            (draftAuthor.trimmedName != app.authorName || draftAuthor.trimmedEmail != app.authorEmail || !app.author.isValid)

        Task { @MainActor in
            defer { submitting = false }
            do {
                let result = try await app.createProject(
                    name: projectName,
                    defaultModel: chosenModel,
                    initialCommitAuthor: commitAuthor,
                    saveAuthorToSettings: persistAuthor,
                    openChat: openChatOnCreate
                )
                onCreated?(result)
                dismiss()
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}

// MARK: - New Worktree Sheet

@MainActor
struct NewWorktreeSheet: View {
    @EnvironmentObject private var app: Session
    @Environment(\.dismiss) private var dismiss

    let group: SidebarProjectGroup
    var onCreated: ((GitWorktrees.Created) -> Void)? = nil

    @State private var inspection: WorktreeSourceInspection?
    @State private var loading = true
    @State private var folderName = ""
    @State private var branchName = ""
    @State private var lastSuggestedBranch = ""
    @State private var branchEditedManually = false
    @State private var selectedModel: String? = nil
    @State private var showModelPicker = false
    @State private var submitting = false
    @State private var issue = ""

    private var sourceNode: SidebarWorktreeNode {
        inspection?.sourceWorktree ?? app.sourceWorktree(for: group)
    }

    private var inheritedProjectModel: String {
        WorkspaceModelDefaults.defaultModel(
            folderID: group.id,
            projectID: group.id,
            endpoint: app.endpoint,
            globalModel: app.model
        )
    }

    private var modelSummary: String {
        if let selectedModel, !selectedModel.isEmpty {
            return selectedModel
        }
        let fallback = inheritedProjectModel
        return fallback.isEmpty ? "跟随项目默认（未配置）" : "跟随项目默认 · \(fallback)"
    }

    private var splitConflict: Bool {
        app.splitSession?.busy == true
    }

    private var inputValidation: Result<(folderName: String, branchName: String), Error>? {
        guard let inspection, inspection.readiness.canCreate else { return nil }
        return Result {
            try WorktreeNaming.resolveAndValidate(
                folderInput: folderName,
                branchInput: branchName,
                projectID: group.id,
                existingFolders: inspection.existingFolderNames,
                existingBranches: inspection.existingBranches
            )
        }
    }

    private var previewResolved: (folderName: String, branchName: String)? {
        if case .success(let pair) = inputValidation { return pair }
        return nil
    }

    private var inputValidationError: String? {
        if case .failure(let error) = inputValidation { return error.localizedDescription }
        return nil
    }

    private var canSubmit: Bool {
        !loading &&
        !submitting &&
        !app.busy &&
        !app.workspaceOperationBusy &&
        !splitConflict &&
        inspection?.readiness.canCreate == true &&
        previewResolved != nil
    }

    var body: some View {
        NavigationStack {
            Form {
                if app.busy || splitConflict {
                    Section {
                        SettingsNotice(
                            tone: .warning,
                            text: splitConflict
                                ? "分屏会话正在运行，请先停止或关闭分屏后再创建工作树。"
                                : "当前会话正在运行，请等待完成后再创建工作树。"
                        )
                    }
                }

                sourceSection

                if let inspection, inspection.readiness.canCreate {
                    namingSection(inspection)
                    modelSection
                }

                if !issue.isEmpty {
                    Section {
                        SettingsNotice(tone: .error, text: issue)
                    }
                }
            }
            .disabled(submitting)
            .settingsFormSurface()
            .navigationTitle("新建工作树")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(submitting)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .disabled(submitting)
                        .accessibilityIdentifier("new-worktree-cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    if submitting {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("创建") { submit() }
                            .fontWeight(.semibold)
                            .disabled(!canSubmit)
                            .accessibilityIdentifier("new-worktree-submit")
                    }
                }
            }
            .sheet(isPresented: $showModelPicker) {
                WorkspaceModelPickerSheet(
                    title: "选择工作树默认模型",
                    defaultTitle: "跟随项目默认",
                    defaultSubtitle: inheritedProjectModel,
                    selected: selectedModel
                ) { chosen in
                    selectedModel = chosen
                }
                .environmentObject(app)
            }
            .task {
                await loadSource()
            }
            .onChange(of: folderName) { _, newValue in
                guard !branchEditedManually, let inspection else { return }
                let suggested = WorktreeNaming.suggestBranchName(
                    fromFolderName: newValue,
                    existingBranches: inspection.existingBranches
                )
                lastSuggestedBranch = suggested
                branchName = suggested
            }
            .onChange(of: branchName) { _, newValue in
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if newValue == lastSuggestedBranch {
                    branchEditedManually = false
                } else if trimmed.isEmpty {
                    branchEditedManually = false
                } else {
                    branchEditedManually = true
                }
            }
        }
        .settingsTheme()
    }

    private var sourceSection: some View {
        Section {
            LabeledContent("所属项目", value: group.id)
            HStack(spacing: 6) {
                Text("来源工作树")
                Spacer()
                HStack(spacing: 5) {
                    Text(verbatim: sourceNode.displayName)
                        .foregroundStyle(.secondary)
                    if sourceNode.isMain {
                        Image(systemName: "house")
                            .font(.caption)
                            .foregroundStyle(muted)
                    }
                }
            }
            if loading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在检查来源分支与最新提交…")
                        .font(.subheadline)
                        .foregroundStyle(muted)
                }
            } else if let inspection {
                HStack(spacing: 6) {
                    Text("来源分支")
                    Spacer()
                    switch inspection.readiness {
                    case .ready(let branch, let sha, _):
                        Text(verbatim: "\(branch) · \(sha.prefix(7))")
                            .font(.subheadline.monospaced())
                            .foregroundStyle(mint)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    case .emptyRepository(let branch):
                        Text(verbatim: "\(branch ?? "main") · 尚无提交")
                            .font(.subheadline)
                            .foregroundStyle(.orange)
                    case .detachedHEAD:
                        Text("分离 HEAD")
                            .font(.subheadline)
                            .foregroundStyle(.orange)
                    case .notGitRepository:
                        Text("非 Git 目录")
                            .font(.subheadline)
                            .foregroundStyle(.orange)
                    case .repositoryBusy(let state):
                        Text("Git 操作中（\(state)）")
                            .font(.subheadline)
                            .foregroundStyle(.orange)
                    case .invalid:
                        Text("不可用")
                            .font(.subheadline)
                            .foregroundStyle(.red)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("new-worktree-source-branch")

                if let msg = inspection.readiness.issueMessage {
                    SettingsNotice(tone: .warning, text: msg)
                    if case .emptyRepository = inspection.readiness {
                        Button("前往设置填写 Git 身份") {
                            dismiss()
                            app.shelf = false
                            app.tab = 3
                        }
                        .foregroundStyle(mint)
                    }
                } else if inspection.readiness.hasUncommittedChanges {
                    SettingsNotice(
                        tone: .info,
                        text: "来源工作树当前有未提交修改；新工作树基于来源分支最新提交创建，未提交内容不会自动带入。"
                    )
                }
            }
        } header: {
            Text("来源分支")
        } footer: {
            Text("从该项目当前选中的工作树（非活动项目取上次选中工作树或主工作树）的实际本地分支最新提交创建独立 linked worktree，未提交改动不会自动带入。")
        }
    }

    private func namingSection(_ inspection: WorktreeSourceInspection) -> some View {
        Section {
            TextField("工作树名称（可选，留空自动命名）", text: $folderName)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .accessibilityIdentifier("new-worktree-name")

            TextField("新分支名（可编辑）", text: $branchName)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .accessibilityIdentifier("new-worktree-branch")

            if let error = inputValidationError {
                SettingsNotice(tone: .warning, text: error)
            } else if let resolved = previewResolved {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: "将创建工作树目录：\(resolved.folderName)")
                    Text(verbatim: "将新建本地分支：\(resolved.branchName)")
                }
                .font(.caption)
                .foregroundStyle(muted)
            }
        } header: {
            Text("名称与分支")
        } footer: {
            Text("工作树名称可留空自动生成；新分支名随名称自动建议，也可直接编辑。不会覆盖已有目录或分支。")
        }
    }

    private var modelSection: some View {
        Section {
            Button {
                showModelPicker = true
            } label: {
                HStack(spacing: 10) {
                    ModelFamilyIcon(modelID: selectedModel ?? inheritedProjectModel)
                        .frame(width: 16, height: 16)
                    Text("默认模型")
                        .foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    Text(verbatim: modelSummary)
                        .font(.subheadline)
                        .foregroundStyle(selectedModel == nil ? muted : mint)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(muted.opacity(0.7))
                }
            }
            .accessibilityIdentifier("new-worktree-model")
        } header: {
            Text("模型设置（可选）")
        } footer: {
            Text("仅用于该工作树的首个及后续新对话，跨重启保存；不会影响主项目、其他工作树、全局默认模型或 Bots。")
        }
    }

    private func loadSource() async {
        loading = true
        issue = ""
        let result = await app.inspectWorktreeSource(for: group)
        guard !Task.isCancelled else { return }
        inspection = result
        loading = false
        if !branchEditedManually && result.readiness.canCreate {
            let suggested = WorktreeNaming.suggestBranchName(
                fromFolderName: folderName,
                existingBranches: result.existingBranches
            )
            lastSuggestedBranch = suggested
            branchName = suggested
        }
    }

    private func submit() {
        guard canSubmit, let inspection else { return }
        issue = ""
        submitting = true
        let folderText = folderName
        let branchText = branchName
        let chosenModel = selectedModel
        let source = inspection.sourceWorktree

        Task { @MainActor in
            defer { submitting = false }
            do {
                let created = try await app.createWorktree(
                    in: group,
                    source: source,
                    folderInput: folderText,
                    branchInput: branchText,
                    defaultModel: chosenModel
                )
                onCreated?(created)
                dismiss()
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}

import SwiftUI
import UIKit
import AppIntents

let mint = Color(red:0.065,green:0.38,blue:0.31)
let ink = Color.white
let surface = Color(white:0.96)
let diffDivider = Color.black.opacity(0.10)
let muted = Color(white:0.435)

@main
struct SaugerApp: App {
    init() {
        Toolchains.activate()
        SkyPhoneAlerts.shared.install()
        SkyPhoneShortcuts.updateAppShortcutParameters()
        Task.detached(priority: .utility) {
            ComponentCore.shared.syncEngineAssets()
        }
    }
    @StateObject private var session = Session()
    @Environment(\.scenePhase) private var phase
    private func resolveProjectSigning() {
        guard let folder = session.folder else { return }
        Task.detached(priority: .utility) {
            guard let project = try? Workspace(folder) else { return }
            _ = LocalAppRuntimeService().signingPreflight(workspace: project, folder: ".")
        }
    }

    var body: some Scene {
        WindowGroup {
            WorkspaceLayout()
            .onOpenURL { url in SkyPresentation.shared.active?.openReply(url) }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.white, ignoresSafeAreaEdges: .all)
            .tint(Color(white:0.09)).preferredColorScheme(.light)
            .task(id:phase) {
                guard phase == .active else { return }
                await SaugerStartupPermissions.shared.prepare()
            }
            .onChange(of: session.folder, initial: true) { _, _ in resolveProjectSigning() }
            .onReceive(NotificationCenter.default.publisher(for: .signingMaterialsChanged)) { _ in
                if session.splitSimulator == nil { resolveProjectSigning() }
            }
            .onChange(of:phase) { _, value in
                if value == .active {
                    session.restoreRelayStorage()
                    session.refreshProjects()
                } else { session.flushDraft(); session.splitSession?.flushDraft() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                session.restoreRelayStorage()
                if phase == .active { Task { await SaugerStartupPermissions.shared.prepare() } }
            }
            .sheet(isPresented:Binding(get:{ session.review != nil },set:{ if !$0 { session.answer(nil) } })) {
                if let review = session.review { QuestionSheet(item:review).id(review.id).interactiveDismissDisabled() }
            }
            .alert("Sauger",isPresented:Binding(get:{ session.error != nil },set:{ if !$0 { session.error = nil } })) {
                Button("知道了") { session.error = nil }
            } message: { Text(session.error ?? "") }
            .environmentObject(session)
        }
    }
}

struct QuestionSheet: View {
    @EnvironmentObject var app: Session
    let item: Review
    @State private var answer = ""
    var body: some View {
        NavigationStack {
            VStack(spacing:16) {
                ScrollView {
                    Text(item.detail).font(.callout.monospaced()).textSelection(.enabled)
                        .frame(maxWidth:.infinity,alignment:.leading)
                }
                if let gate = item.decision {
                    ScrollView {
                        VStack(alignment:.leading,spacing:12) { BotDecisionChoices(gate:gate,answer:$answer) }
                            .frame(maxWidth:.infinity,alignment:.leading)
                    }
                } else {
                    ForEach(item.options.indices,id:\.self) { index in
                        Button(item.options[index]) { app.answer(item.options[index]) }
                            .buttonStyle(.bordered)
                    }
                    TextField("输入回答",text:$answer,axis:.vertical).textFieldStyle(.roundedBorder)
                }
                HStack {
                    Button("跳过",role:.cancel) { app.answer(nil) }
                    Spacer()
                    Button("回复") { app.answer(answer) }
                        .disabled(item.decision != nil && answer.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                        .buttonStyle(.borderedProminent).foregroundStyle(ink)
                }.controlSize(.large)
            }.padding().navigationTitle(item.title).navigationBarTitleDisplayMode(.inline)
        }.tint(mint)
    }
}

struct Project: View {
    @EnvironmentObject var app: Session
    @State private var console = false
    @State private var runner = false
    @State private var naming = false
    @State private var editor = false
    @State private var server = false
    @State private var database = false
    @State private var migratingProjectID: String?
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        naming = true
                    } label: {
                        Label("新建 Git 项目",systemImage:"plus.circle.fill").font(.headline)
                    }.disabled(app.busy || app.workspaceOperationBusy).accessibilityIdentifier("new-project")
                    NavigationLink {
                        GitHubSyncView(session:app,cloning:true)
                    } label: {
                        Label("从 GitHub 克隆",systemImage:"arrow.down.to.line.circle")
                    }.disabled(app.busy).accessibilityIdentifier("github-clone")
                    if !app.creationReport.isEmpty {
                        Text(app.creationReport).font(.footnote).textSelection(.enabled)
                    }
                } footer: {
                    Text("文件 → 我的 \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone") → Sauger → 项目\n把已有项目文件夹复制到这里，再返回应用即可打开。")
                }
                Section("我的项目 · \(app.projectGroups.isEmpty ? app.projects.count : app.projectGroups.count)") {
                    let groups = app.projectGroups.isEmpty && !app.projects.isEmpty
                        ? ProjectWorktreeGrouper.provisionalGroups(
                            projects: app.projects,
                            previous: [],
                            branches: app.branches,
                            cachedParents: WorkspaceModelDefaults.allCachedParentProjects()
                        )
                        : app.projectGroups
                    if groups.isEmpty {
                        Text("还没有项目。新建项目将创建 main 分支和 README.md。")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    ForEach(groups) { group in
                        let main = group.mainProject
                        let mainBranch = group.mainWorktree.actualBranch ?? app.branches[main.id]
                        HStack(spacing: 8) {
                            Button {
                                do { try app.select(main.id) }
                                catch { app.error = error.localizedDescription }
                            } label: {
                                HStack(spacing:14) {
                                    ProjectMonogramBadge(name: group.id)
                                        .frame(width:32,height:36)
                                    VStack(alignment:.leading,spacing:4) {
                                        Text(main.id).font(.headline).foregroundStyle(.primary)
                                        Text(main.isRepository
                                             ? ((main.isLegacyMigratable ? "旧版 Git 仓库" : "Git 仓库") + (mainBranch.map { " · \($0)" } ?? (group.mainWorktree.detached ? " · 分离 HEAD" : "")))
                                             : "本地目录")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if main.url == app.folder { Image(systemName:"checkmark.circle.fill") }
                                }
                                .frame(maxWidth:.infinity,minHeight:44,alignment:.leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(app.busy)
                            if main.isLegacyMigratable {
                                Button("安全迁移") {
                                    migratingProjectID = main.id
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(app.busy || app.workspaceOperationBusy)
                                .accessibilityIdentifier("migrate-project-" + main.id)
                            }
                        }
                        ForEach(group.worktrees.dropFirst()) { wt in
                            let wtBranch = wt.actualBranch ?? app.branches[wt.folderID]
                            Button {
                                do { try app.select(wt.folderID) }
                                catch { app.error = error.localizedDescription }
                            } label: {
                                HStack(spacing:12) {
                                    Image(systemName:"arrow.triangle.branch")
                                        .font(.subheadline)
                                        .foregroundStyle(muted)
                                        .frame(width:24,height:32)
                                    VStack(alignment:.leading,spacing:3) {
                                        Text(wt.folderID).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                                        Text("工作树 · " + (wtBranch ?? (wt.detached ? "分离 HEAD" : "已关联")))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if wt.url == app.folder { Image(systemName:"checkmark.circle.fill") }
                                }
                                .padding(.leading,18)
                                .frame(maxWidth:.infinity,minHeight:44,alignment:.leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(app.busy)
                        }
                    }
                }
                if let folder = app.folder {
                    let activeName = ProjectLayout.projectID(for: folder)
                    let activeProject = app.projects.first { $0.url == folder }
                    HStack(spacing:4) {
                        projectAction("编辑器","doc.text","project-editor") { editor = true }
                        Divider()
                        projectAction("运行与测试","play.circle","project-runner") { runner = true }
                        Divider()
                        projectAction("终端","terminal","project-terminal") { console = true }
                    }.buttonStyle(.borderless).disabled(app.busy)
                    Button("打开 \(activeName) 的会话") { app.tab = 0 }
                    if let activeProject, activeProject.isLegacyMigratable {
                        Section {
                            Button {
                                migratingProjectID = activeProject.id
                            } label: {
                                Label("可选：安全迁移到新目录布局（git / main / Builds / IPA）", systemImage: "folder.badge.gearshape")
                            }
                            .disabled(app.busy || app.workspaceOperationBusy)
                            .accessibilityIdentifier("migrate-active-project")
                        } footer: {
                            Text("旧布局可直接继续使用，无需强制迁移。如需在苹果「文件」App 中分目录查看 git / main / Builds / IPA，可随时通过安全迁移入口完成（含预检、隔离备份、校验与失败自动回滚）。")
                        }
                    }
                    if activeProject?.isRepository == true {
                        Section("Git · \(activeName)") {
                            NavigationLink {
                                LocalGitView(session:app).id(app.folder)
                            } label: {
                                Label("分支、合并与储藏",systemImage:"arrow.triangle.branch")
                            }.accessibilityIdentifier("local-git")
                            NavigationLink {
                                GitHubSyncView(session:app,cloning:false).id(app.folder)
                            } label: {
                                Label("GitHub 同步与 Actions",systemImage:"arrow.triangle.2.circlepath")
                            }.accessibilityIdentifier("github-sync")
                        }.disabled(app.busy)
                    }
                }
                Section {
                    Button("HTTP 开发服务器",systemImage:"network") { server = true }
                        .disabled(app.busy || app.folder == nil).accessibilityIdentifier("project-http")
                    Button("SQLite 数据库",systemImage:"cylinder.split.1x2") { database = true }
                        .disabled(app.busy || app.folder == nil).accessibilityIdentifier("project-sqlite")
                    Button("运行单进程自检") { app.local("check") }.disabled(app.busy || app.folder == nil)
                    Button("检查 Git 仓库") { app.local("native") }.disabled(app.busy || app.folder == nil)
                    if !app.diagnostics.isEmpty { Text(app.diagnostics).font(.callout.monospaced()).textSelection(.enabled) }
                } header: {
                    Text("内置命令 · 单进程")
                } footer: {
                    Text("直接执行项目内命令和本地 Git 操作。输入 help 查看支持的语法，无需 Bash 或 JIT。")
                }
            }.scrollContentBackground(.hidden).background(ink, ignoresSafeAreaEdges: .all).navigationTitle("项目").navigationBarTitleDisplayMode(.inline)
                .fullScreenCover(isPresented:$editor,onDismiss:{ app.changes = "" }) {
                    if let folder = app.folder { ProjectEditor(root:folder) }
                }
                .sheet(isPresented:$console) {
                    if let folder = app.folder { Console(folder:folder,author:app.author) }
                }
                .sheet(isPresented:$server) {
                    if let folder = app.folder { DevelopmentServerView(root:folder) }
                }
                .sheet(isPresented:$database,onDismiss:{ app.changes = "" }) {
                    if let folder = app.folder { DatabaseView(root:folder) }
                }
                .sheet(isPresented:$runner) {
                    if let folder = app.folder { ProjectRunner(folder:folder) }
                }
                .onAppear { app.refreshProjects() }
                .refreshable { app.refreshProjects() }
                .toolbar {
                    Button("刷新",systemImage:"arrow.clockwise") { app.refreshProjects() }.disabled(app.busy)
                }
                .sheet(isPresented:$naming) {
                    NewProjectSheet(openChatOnCreate: false)
                        .environmentObject(app)
                }
                .sheet(isPresented: Binding(
                    get: { migratingProjectID != nil },
                    set: { if !$0 { migratingProjectID = nil } }
                )) {
                    if let projectID = migratingProjectID {
                        ProjectMigrationSheet(projectID: projectID)
                            .environmentObject(app)
                    }
                }
        }
    }
    private func projectAction(_ title: String, _ icon: String, _ id: String,
                               action: @escaping () -> Void) -> some View {
        Button(action:action) {
            VStack(spacing:5) {
                Image(systemName:icon).font(.title3)
                Text(title).font(.subheadline).lineLimit(1).minimumScaleFactor(0.8)
            }.frame(maxWidth:.infinity,minHeight:52).contentShape(Rectangle())
        }.accessibilityIdentifier(id)
    }
}

struct ProjectMigrationSheet: View {
    @EnvironmentObject var app: Session
    @Environment(\.dismiss) private var dismiss
    let projectID: String

    @State private var preflight: ProjectMigration.Preflight?
    @State private var migrating = false
    @State private var resultReport = ""
    @State private var failureMessage = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("目标布局") {
                    LabeledContent("项目", value: projectID)
                    Text("Documents/项目/\(projectID)/\n  git/       Git 元数据（HEAD、对象、分支、配置、工作树）\n  main/      主工作区源码（main/.git → ../git）\n  Builds/    原生编译与链接产物\n  IPA/       导出与导入的 IPA 副本")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }

                Section("安全机制说明") {
                    Text("1. 预检：检查符号链接、合并/变基/锁文件、自定义 core.worktree、链接工作树完整性与 Bot 忙碌状态。\n2. 备份：迁移前在项目外创建完整隔离备份。\n3. 迁移：同卷原子移动保留原工作目录节点、完整 Git 历史、远端、分支、索引、未提交/未跟踪文件、旧 NativeBuild-*、聊天记录、签名与 Bot 绑定，并将已有链接工作树更新为相对路径指针。\n4. 校验与回滚：迁移后校验 HEAD、索引、文件清单及工作树指向；任何阶段出错自动回滚并保留原旧布局。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                if let preflight {
                    Section("预检结果") {
                        Label(
                            preflight.canMigrate ? "预检通过，可安全迁移" : "暂无法安全迁移（已保留可用旧布局）",
                            systemImage: preflight.canMigrate ? "checkmark.shield.fill" : "exclamationmark.shield.fill"
                        )
                        .foregroundStyle(preflight.canMigrate ? mint : .orange)
                        if let branch = preflight.currentBranch {
                            LabeledContent("当前分支", value: branch)
                        }
                        LabeledContent("链接工作树", value: preflight.linkedWorktrees.isEmpty ? "无" : "\(preflight.linkedWorktrees.count) 个（\(preflight.linkedWorktrees.map(\.folderName).joined(separator: "、"))）")
                        ForEach(preflight.blockingReasons, id: \.self) { reason in
                            Text("阻断：" + reason).font(.footnote).foregroundStyle(.red)
                        }
                        ForEach(preflight.warnings, id: \.self) { note in
                            Text("提示：" + note).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Section("预检结果") {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在执行迁移前只读预检…").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                }

                if !resultReport.isEmpty {
                    Section("迁移完成") {
                        Text(resultReport).font(.footnote).textSelection(.enabled)
                    }
                }
                if !failureMessage.isEmpty {
                    Section("未完成迁移") {
                        Text(failureMessage).font(.footnote).foregroundStyle(.red).textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("安全迁移旧项目")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(migrating)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(resultReport.isEmpty ? "取消" : "完成") { dismiss() }
                        .disabled(migrating)
                }
                if resultReport.isEmpty {
                    ToolbarItem(placement: .confirmationAction) {
                        if migrating {
                            ProgressView().controlSize(.small)
                        } else {
                            Button("确认迁移") { runMigration() }
                                .fontWeight(.semibold)
                                .disabled(preflight?.canMigrate != true || app.busy || app.workspaceOperationBusy)
                                .accessibilityIdentifier("confirm-project-migration")
                        }
                    }
                }
            }
            .onAppear {
                preflight = app.preflightLegacyMigration(projectID: projectID)
            }
        }
        .tint(mint)
    }

    private func runMigration() {
        guard preflight?.canMigrate == true, !migrating else { return }
        migrating = true
        failureMessage = ""
        Task { @MainActor in
            defer { migrating = false }
            do {
                let res = try await app.migrateLegacyProject(projectID)
                resultReport = res.report
                preflight = app.preflightLegacyMigration(projectID: projectID)
            } catch {
                failureMessage = error.localizedDescription
                preflight = app.preflightLegacyMigration(projectID: projectID)
            }
        }
    }
}

struct Changes: View {
    @EnvironmentObject var app: Session
    var body: some View {
        NavigationStack {
            ChangeList().background(ink, ignoresSafeAreaEdges: .all).navigationTitle("变更").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement:.topBarLeading) {
                        NavigationLink {
                            LocalGitView(session:app).id(app.folder)
                        } label: { Label("分支",systemImage:"arrow.triangle.branch") }
                            .disabled(app.busy || app.folder == nil)
                    }
                    ToolbarItem(placement:.topBarTrailing) {
                        Button("刷新",systemImage:"arrow.clockwise") { app.local("git") }.disabled(app.busy || app.folder == nil)
                    }
                }
        }
    }
}

@MainActor
struct SettingsPage: View {
    @EnvironmentObject var app: Session
    @AppStorage("showSummary") private var showSummary = true
    @State private var initialized = false
    @State private var syncedEndpoint = ""
    @State private var syncedModel = ""
    @State private var syncedCustom = false
    @State private var syncedRevision = ""
    @State private var url = ""
    @State private var model = ""
    @State private var key = ""
    @State private var author = ""
    @State private var email = ""
    @State private var authorSaved = false
    @State private var custom = false
    @State private var saved = false
    @State private var modelDraft = SettingsModelDraft()
    @State private var baselineOptions = ModelOptions()
    @State private var models: [ModelInfo] = []
    @State private var fetchedAt: URL?
    @State private var showModels = false
    @State private var api: ModelProtocol = .responses
    @State private var extensions = false
    @State private var profiles = false
    @State private var usage = false
    @State private var toolchains = false
    @State private var components = false
    @State private var componentCounts = (active: 0, total: 0, needsAttention: 0)
    @State private var fetching = false
    @State private var lookupError = ""
    @State private var statusMessage = ""
    @State private var lookup: Task<Void,Never>?
    @State private var generation = UUID()
    @State private var showAdvancedConnection = false
    @State private var showGitIdentity = false
    @State private var confirmDeleteKey = false
    @State private var hasSavedKey = false
    @State private var keyReadError = ""
    @State private var profileCount = 0
    @State private var githubLogin: String?
    @State private var webProvider = WebTools.Provider.selected
    @State private var mcpCounts = (enabled: 0, total: 0)

    private var target: URL? { try? Connection.resolve(url, using: api) }

    private var componentCenterValue: String {
        if componentCounts.needsAttention > 0 {
            return "\(componentCounts.needsAttention) 项待处理"
        }
        if componentCounts.total > 0 {
            return "\(componentCounts.active)/\(componentCounts.total) 激活"
        }
        return "导入 ZIP"
    }

    private var overview: SettingsConnectionOverview {
        SettingsPresentation.connectionOverview(
            api: api,
            url: url,
            key: key,
            model: model,
            customPatch: custom,
            options: modelDraft.options,
            limitText: modelDraft.limitText,
            savedEndpoint: app.endpoint,
            savedModel: app.model,
            savedCustomPatch: app.customPatch,
            savedOptions: baselineOptions,
            hasSavedKey: hasSavedKey,
            keyReadFailed: !keyReadError.isEmpty
        )
    }

    private var hasUnsavedGit: Bool {
        SettingsPresentation.hasUnsavedGitIdentity(
            draftName: author,
            draftEmail: email,
            savedName: app.authorName,
            savedEmail: app.authorEmail
        )
    }

    private var draftOptions: ModelOptions {
        SettingsModelDraft.resolved(target, model: model, usingSavedKey: key.isEmpty,
                                    fetchedAt: fetchedAt, fetched: models)
    }

    private func restoreOptions() {
        modelDraft = SettingsModelDraft(draftOptions)
    }

    private func syncBaselineFromSession() {
        let savedEndpoint = try? Connection.resolve(app.endpoint)
        baselineOptions = SettingsModelDraft.resolved(savedEndpoint, model: app.model)
        let same = key.isEmpty && target?.absoluteString == savedEndpoint?.absoluteString &&
            model.trimmingCharacters(in: .whitespacesAndNewlines) == app.model
        modelDraft.refresh(same ? baselineOptions : draftOptions)
        syncedEndpoint = app.endpoint
        syncedModel = app.model
        syncedCustom = app.customPatch
        syncedRevision = app.relayStorage.revision
    }

    private func refreshConnection() {
        let identityChanged = syncedEndpoint != app.endpoint || syncedModel != app.model
        let changed = identityChanged || syncedRevision != app.relayStorage.revision || syncedCustom != app.customPatch
        if changed {
            // Compare against the previous snapshot before adopting a new one.
            let edited = SettingsPresentation.hasUnsavedModelChanges(
                api: api, url: url, key: key, model: model, customPatch: custom,
                options: modelDraft.options, limitText: modelDraft.limitText,
                savedEndpoint: syncedEndpoint, savedModel: syncedModel,
                savedCustomPatch: syncedCustom, savedOptions: baselineOptions)
            if !edited {
                discardConnectionChanges()
                return
            }
            if key.isEmpty { resetLookup() }
            if !identityChanged && custom == syncedCustom { custom = app.customPatch }
        }
        syncBaselineFromSession()
        refreshKeyState()
    }

    private func discardConnectionChanges() {
        resetLookup()
        key = ""
        statusMessage = ""
        loadFromSession()
    }

    private func refreshKeyState() {
        keyReadError = ""
        guard let target else { hasSavedKey = false; return }
        do { hasSavedKey = try !Vault.read(target).isEmpty }
        catch {
            hasSavedKey = false
            keyReadError = error.localizedDescription
        }
    }

    private func refreshSummaries() {
        profileCount = ((try? RelayProfiles.list()) ?? []).count
        githubLogin = try? GitHubAccount.login()
        webProvider = WebTools.Provider.selected
        let servers = (try? MCPRegistry.list()) ?? []
        mcpCounts = (servers.filter(\.enabled).count, servers.count)
        componentCounts = ComponentCore.shared.summaryCounts()
        refreshKeyState()
    }

    private func loadFromSession() {
        api = Connection.detect(app.endpoint) ?? .responses
        url = app.endpoint
        model = app.model
        if !initialized {
            author = app.authorName
            email = app.authorEmail
        }
        custom = app.customPatch
        modelDraft = SettingsModelDraft()
        syncBaselineFromSession()
        refreshSummaries()
    }

    private func resetLookup() {
        generation = UUID()
        lookup?.cancel()
        fetching = false
        models = []
        fetchedAt = nil
        lookupError = ""
        saved = false
    }

    private func fetchModels() {
        resetLookup()
        statusMessage = ""
        let token = generation
        let address = url
        let enteredKey = key
        fetching = true
        lookup = Task { @MainActor in
            defer { if generation == token { fetching = false } }
            do {
                let endpoint = try Connection.resolve(address, using: api)
                let secret = try enteredKey.isEmpty ? Vault.read(endpoint) : enteredKey
                let result = try await Relay().models(endpoint.absoluteString, key: secret)
                guard !Task.isCancelled, token == generation else { return }
                try app.rememberModels(result, address: endpoint, secret: secret)
                models = result
                fetchedAt = endpoint
                syncBaselineFromSession()
                showModels = true
            } catch {
                guard !Task.isCancelled, token == generation else { return }
                lookupError = error.localizedDescription
            }
        }
    }

    func save(test: Bool) {
        do {
            let address = try Connection.resolve(url, using: api)
            let secret = try key.isEmpty ? Vault.read(address) : key
            guard let limit = SettingsPresentation.parseContextLimit(modelDraft.limitText) else {
                throw Failure("上下文长度需为 1,024 至 10,000,000 之间的整数")
            }
            var chosen = modelDraft.options
            chosen.limit = limit
            let config = try Connection(address.absoluteString, model: model, key: secret, customPatch: custom, options: chosen)
            try app.configure(config)
            if fetchedAt?.absoluteString == address.absoluteString && !key.isEmpty {
                try app.rememberModels(models, address: address, secret: config.key)
            }
            key = ""
            modelDraft = SettingsModelDraft()
            syncBaselineFromSession()
            saved = true
            statusMessage = ""
            refreshSummaries()
            if test { app.checkRelay() }
        } catch { app.error = error.localizedDescription }
    }

    private func removeSavedKey() {
        do {
            let address = try Connection.resolve(url, using: api)
            try app.manageRelayStorage { try $0.removeKey(address) }
            app.forgetModels(address)
            resetLookup()
            syncBaselineFromSession()
            refreshSummaries()
            statusMessage = "已删除该地址的密钥"
        } catch { app.error = error.localizedDescription }
    }

    var body: some View {
        NavigationStack {
            Form {
                connectionSection
                ContextSettings(options: $modelDraft.options, limitText: $modelDraft.limitText, supportsEffort: api != .anthropic)
                saveAndAdvancedSection
                RelayStorageSection(session: app) { endpoint in
                    key = ""
                    resetLookup()
                    loadFromSession()
                    url = endpoint
                    model = ""
                    custom = false
                }
                capabilitiesSection
                displayAndGitSection
            }
            .disabled(app.busy)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .settingsFormSurface()
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $extensions, onDismiss: refreshSummaries) {
                AgentSettings(session: app)
            }
            .sheet(isPresented: $profiles, onDismiss: {
                refreshConnection()
                refreshSummaries()
            }) {
                RelayProfileView(session: app)
            }
            .sheet(isPresented: $usage) { UsageView(session: app) }
            .sheet(isPresented: $toolchains) { ToolchainView() }
            .sheet(isPresented: $components, onDismiss: refreshSummaries) {
                ComponentCenterView()
            }
            .sheet(isPresented: $showModels) {
                ModelList(models: models, selected: model) { selected in
                    model = selected.id
                }
            }
            .alert("删除该地址的密钥？", isPresented: $confirmDeleteKey) {
                Button("取消", role: .cancel) {}
                Button("删除密钥", role: .destructive) { removeSavedKey() }
            } message: {
                Text((target?.absoluteString ?? url) + "\n将移除此地址共用的密钥，并清除模型缓存。" +
                     (app.relayStorage.sync ? "删除将同步到已开启同步的设备。" : "仅影响本机。"))
            }
            .onChange(of: app.relayStorage) { _, _ in refreshConnection() }
            .onChange(of: app.availableModels) { _, _ in refreshConnection() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
                hasSavedKey = false
                keyReadError = RelayVaultError.locked.localizedDescription
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                refreshConnection()
            }
            .onChange(of: overview.state) { _, state in
                if state == .unsaved { saved = false; statusMessage = "" }
            }
            .onChange(of: custom) { _, _ in saved = false; statusMessage = "" }
            .onChange(of: author) { _, _ in authorSaved = false }
            .onChange(of: email) { _, _ in authorSaved = false }
            .onChange(of: app.folder) { _, _ in refreshSummaries() }
            .onDisappear {
                if fetching { resetLookup() }
            }
            .onAppear {
                if !initialized {
                    loadFromSession()
                    initialized = true
                } else {
                    refreshConnection()
                    refreshSummaries()
                }
            }
        }
    }

    private var connectionSection: some View {
        Section {
            connectionOverviewRow
            if app.busy {
                SettingsNotice(tone: .info, text: "当前有任务正在运行，完成后可修改设置。")
            }
            ProtocolPicker(selection: $api)
                .onChange(of: api) { _, _ in
                    key = ""
                    statusMessage = ""
                    resetLookup()
                    restoreOptions()
                    refreshKeyState()
                }
            TextField("中转站地址", text: $url, prompt: Text(verbatim: "https://relay.example/v1"))
                .keyboardType(.URL)
                .onChange(of: url) { _, value in
                    if let detected = Connection.detect(value) { api = detected }
                    key = ""
                    statusMessage = ""
                    resetLookup()
                    restoreOptions()
                    refreshKeyState()
                }
            HStack(spacing: 8) {
                SecureField(hasSavedKey ? "API Key · 留空使用已存密钥" : "输入 API Key", text: $key)
                    .onChange(of: key) { _, newKey in
                        if !newKey.isEmpty || !saved { resetLookup() }
                        syncBaselineFromSession()
                        if !newKey.isEmpty { statusMessage = "" }
                    }
                if hasSavedKey && key.isEmpty {
                    SettingsBadge(text: "已存密钥", tone: .positive)
                }
            }
            TextField("模型 ID", text: $model)
                .onChange(of: model) { _, _ in
                    saved = false
                    statusMessage = ""
                    restoreOptions()
                }
            modelLookupRow
            if !keyReadError.isEmpty {
                SettingsNotice(tone: .warning, text: keyReadError)
            }
            if !lookupError.isEmpty {
                SettingsNotice(tone: .warning, text: lookupError)
            }
        } header: {
            Text("模型连接")
        } footer: {
            Text("密钥按完整接口地址保存在钥匙串中。相同端点的多个模型共用密钥。")
        }
    }

    private var connectionOverviewRow: some View {
        let state = overview
        let badgeTone: SettingsBadgeTone = {
            switch state.state {
            case .configured: return .positive
            case .unsaved, .missingKey, .keyUnavailable: return .warning
            case .unconfigured: return .neutral
            }
        }()
        let dotColor: Color = {
            switch state.state {
            case .configured: return mint
            case .unsaved, .missingKey, .keyUnavailable: return .orange
            case .unconfigured: return Color(white: 0.72)
            }
        }()
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(verbatim: state.modelTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                SettingsBadge(text: state.state.badgeTitle, tone: badgeTone)
            }
            Text(verbatim: "\(state.protocolShortTitle) · \(state.hostSummary) · \(state.contextSummary)")
                .font(.caption)
                .foregroundStyle(muted)
                .lineLimit(2)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings-connection-overview")
    }

    private var modelLookupRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                fetchModelsButton
                Spacer(minLength: 8)
                if !models.isEmpty {
                    chooseModelsButton
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                fetchModelsButton
                if !models.isEmpty {
                    chooseModelsButton
                }
            }
        }
        .buttonStyle(.borderless)
    }

    private var fetchModelsButton: some View {
        Button { fetchModels() } label: {
            if fetching {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在获取模型…")
                }
            } else {
                Label(models.isEmpty ? "拉取模型列表" : "刷新模型列表", systemImage: "arrow.down.circle")
            }
        }
        .disabled(fetching || target == nil)
        .accessibilityIdentifier("fetch-models")
    }

    private var chooseModelsButton: some View {
        Button("选择模型（\(models.count)）") { showModels = true }
            .foregroundStyle(mint)
    }

    private var saveAndAdvancedSection: some View {
        Section {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    savePrimaryButton
                    saveAndTestButton(compact: false)
                }
                VStack(spacing: 10) {
                    savePrimaryButton
                    saveAndTestButton(compact: true)
                }
            }
            .padding(.vertical, 2)

            if overview.state == .unsaved {
                Button("取消连接更改") { discardConnectionChanges() }
                    .accessibilityIdentifier("discard-connection-changes")
            } else if hasSavedKey && app.busy && !app.probe.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(verbatim: app.probe).font(.footnote).foregroundStyle(muted)
                }
            } else if saved && hasSavedKey {
                SettingsNotice(
                    tone: app.probe.isEmpty ? .success : .info,
                    text: app.probe.isEmpty ? "已保存模型与上下文设置" : app.probe
                )
            } else if !statusMessage.isEmpty {
                SettingsNotice(tone: .info, text: statusMessage)
            }

            DisclosureGroup(isExpanded: $showAdvancedConnection) {
                if api == .responses {
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("自由格式补丁", isOn: $custom)
                        Text("默认使用 JSON 函数补丁，仅在兼容接口需要时开启。")
                            .font(.caption)
                            .foregroundStyle(muted)
                    }
                }
                if let target {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("完整接口地址").font(.caption).foregroundStyle(muted)
                        Text(verbatim: target.absoluteString)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 2)
                }
                Button("删除该地址的密钥", systemImage: "trash", role: .destructive) {
                    confirmDeleteKey = true
                }
                .disabled(target == nil)
                .accessibilityIdentifier("delete-relay-key")
            } label: {
                HStack(spacing: 8) {
                    Text("高级连接选项")
                        .foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    Text(SettingsPresentation.advancedConnectionSummary(api: api, customPatch: custom, hasSavedKey: hasSavedKey))
                        .font(.caption)
                        .foregroundStyle(api == .responses && custom ? mint : muted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .accessibilityIdentifier("advanced-connection-group")
        } header: {
            Text("应用与高级选项")
        } footer: {
            Text("连接测试只发送合成内容，会发起两次模型请求，可能产生费用。")
        }
    }

    private var savePrimaryButton: some View {
        Button { save(test: false) } label: {
            Label("保存设置", systemImage: "checkmark.circle.fill")
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 32)
        }
        .buttonStyle(.borderedProminent)
        .tint(Color(white: 0.09))
        .foregroundStyle(.white)
        .disabled(fetching)
        .accessibilityIdentifier("save-settings")
    }

    private func saveAndTestButton(compact: Bool) -> some View {
        Button { save(test: true) } label: {
            Label(compact ? "保存并测试工具回传" : "保存并测试", systemImage: "bolt.horizontal")
                .font(.subheadline.weight(.medium))
                .frame(maxWidth: .infinity, minHeight: 32)
        }
        .buttonStyle(.bordered)
        .disabled(fetching)
        .accessibilityLabel("保存并测试工具回传")
        .accessibilityIdentifier("save-and-test")
    }

    private var capabilitiesSection: some View {
        Section {
            Button { extensions = true } label: {
                SettingsNavRowContent(
                    icon: "sparkles",
                    title: "Agent 工具与记忆",
                    subtitle: SettingsPresentation.agentToolsSummary(
                        projectName: app.activeProjectID,
                        webProvider: webProvider,
                        mcpEnabledCount: mcpCounts.enabled,
                        mcpTotalCount: mcpCounts.total
                    ),
                    showsChevron: true
                )
            }
            .accessibilityIdentifier("agent-settings")

            Button { profiles = true } label: {
                SettingsNavRowContent(
                    icon: "server.rack",
                    title: "中转站管理",
                    subtitle: "管理并快速切换已保存的接口与模型",
                    value: SettingsPresentation.relayProfilesSummary(count: profileCount),
                    accentValue: profileCount > 0,
                    showsChevron: true
                )
            }
            .disabled(fetching)
            .accessibilityIdentifier("manage-relays")

            Button { usage = true } label: {
                SettingsNavRowContent(
                    icon: "chart.bar",
                    title: "用量与费用",
                    subtitle: "查看 Token 统计与自定义单价估算",
                    showsChevron: true
                )
            }
            .accessibilityIdentifier("usage-stats")

            Button { components = true } label: {
                SettingsNavRowContent(
                    icon: "puzzlepiece.extension",
                    title: "组件中心",
                    subtitle: "按需导入 Skill、MCP、运行时、工具链与 Bot 组件包",
                    value: componentCenterValue,
                    accentValue: componentCounts.active > 0 || componentCounts.needsAttention > 0,
                    showsChevron: true
                )
            }
            .accessibilityIdentifier("manage-components")

            Button { toolchains = true } label: {
                SettingsNavRowContent(
                    icon: "wrench.and.screwdriver",
                    title: "开发工具链",
                    subtitle: "管理 iPhoneOS SDK 26.5、签名证书与离线工具链",
                    showsChevron: true
                )
            }
            .accessibilityIdentifier("manage-tools")
        } header: {
            Text("能力与管理")
        }
    }

    private var displayAndGitSection: some View {
        Section {
            Toggle(isOn: $showSummary) {
                HStack(spacing: 12) {
                    SettingsRowIcon(systemName: "text.alignleft", active: showSummary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("显示模型思考摘要")
                            .font(.body)
                            .foregroundStyle(.primary)
                        Text("仅显示服务返回的公开摘要")
                            .font(.caption)
                            .foregroundStyle(muted)
                    }
                }
            }
            .accessibilityIdentifier("settings-reasoning-summaries")

            NavigationLink {
                GitHubAccountView()
            } label: {
                SettingsNavRowContent(
                    icon: "person.crop.circle",
                    title: "GitHub 账号",
                    subtitle: "仓库克隆、同步与 Actions 授权",
                    value: SettingsPresentation.githubStatusSummary(login: githubLogin),
                    accentValue: githubLogin != nil,
                    showsChevron: false
                )
            }
            .accessibilityIdentifier("settings-github-account")

            DisclosureGroup(isExpanded: $showGitIdentity) {
                TextField("提交者姓名", text: $author)
                    .accessibilityIdentifier("git-author-name")
                TextField("提交邮箱", text: $email)
                    .keyboardType(.emailAddress)
                    .accessibilityIdentifier("git-author-email")
                HStack(spacing: 10) {
                    Button {
                        do {
                            try app.saveAuthor(author, email)
                            authorSaved = true
                        } catch { app.error = error.localizedDescription }
                    } label: {
                        Text(authorSaved && !hasUnsavedGit ? "已保存 Git 身份" : "保存 Git 身份")
                            .font(.subheadline.weight(.medium))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(white: 0.09))
                    .foregroundStyle(.white)
                    .accessibilityIdentifier("save-git-author")
                    Spacer(minLength: 8)
                    if authorSaved && !hasUnsavedGit {
                        SettingsBadge(text: "已保存", tone: .positive)
                    } else if hasUnsavedGit {
                        SettingsBadge(text: "未保存", tone: .warning)
                    }
                }
                .padding(.vertical, 2)
            } label: {
                SettingsNavRowContent(
                    icon: "person.text.rectangle",
                    title: "Git 提交身份",
                    subtitle: "仅提交时写入本地 Git 记录",
                    value: SettingsPresentation.gitIdentitySummary(name: app.authorName, email: app.authorEmail),
                    accentValue: !app.authorName.isEmpty && !app.authorEmail.isEmpty,
                    showsChevron: false
                )
            }
            .accessibilityIdentifier("git-identity-group")
        } header: {
            Text("显示与 Git 账号")
        }
    }
}

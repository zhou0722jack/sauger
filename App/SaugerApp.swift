import SwiftUI
import UIKit

private let mint = Color(red:0.38,green:0.91,blue:0.76)
private let ink = Color(red:0.048,green:0.069,blue:0.094)
private let surface = Color(red:0.095,green:0.124,blue:0.159)

@main
struct SaugerApp: App {
    @StateObject private var session = Session()
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            WorkspaceLayout()
            .tint(mint).preferredColorScheme(.dark)
            .onChange(of:phase) { _, value in
                if value == .active { session.refreshProjects() }
            }
            .sheet(isPresented:Binding(get:{ session.review != nil },set:{ if !$0 { session.answer(nil) } })) {
                if let review = session.review { Approval(item:review).id(review.id).interactiveDismissDisabled() }
            }
            .alert("Sauger",isPresented:Binding(get:{ session.error != nil },set:{ if !$0 { session.error = nil } })) {
                Button("知道了") { session.error = nil }
            } message: { Text(session.error ?? "") }
            .environmentObject(session)
        }
    }
}

private struct WorkspaceLayout: View {
    @EnvironmentObject private var app: Session
    @Environment(\.horizontalSizeClass) private var widthClass
    @State private var columns: NavigationSplitViewVisibility = .all
    private let sections = [("会话", "bubble.left.and.text.bubble.right"), ("项目", "folder"),
                            ("变更", "arrow.triangle.branch"), ("设置", "slider.horizontal.3")]

    @ViewBuilder private func page(_ id: Int) -> some View {
        switch id {
        case 1: Project()
        case 2: Changes()
        case 3: SettingsPage()
        default: Chat()
        }
    }

    var body: some View {
        if UIDevice.current.userInterfaceIdiom == .pad && widthClass == .regular {
            NavigationSplitView(columnVisibility:$columns) {
                List {
                    Section {
                        ForEach(sections.indices,id:\.self) { index in
                            Button { app.tab = index } label: {
                                Label(sections[index].0,systemImage:sections[index].1)
                                    .font(.body.weight(app.tab == index ? .semibold : .regular))
                                    .foregroundStyle(app.tab == index ? mint : Color.primary)
                                    .frame(maxWidth:.infinity,alignment:.leading)
                                    .padding(.vertical,5).contentShape(Rectangle())
                            }
                            .keyboardShortcut(KeyEquivalent(Character(String(index+1))),modifiers:.command)
                            .accessibilityIdentifier("sidebar-\(index)")
                            .listRowBackground(app.tab == index ? mint.opacity(0.12) : Color.clear)
                            .accessibilityAddTraits(app.tab == index ? .isSelected : [])
                        }
                    }
                    Section("项目快捷切换") {
                        if app.projects.isEmpty {
                            Button("管理项目",systemImage:"folder.badge.plus") { app.tab = 1 }
                        }
                        ForEach(app.projects) { project in
                            Button {
                                do { try app.select(project.id) }
                                catch { app.error = error.localizedDescription }
                            } label: {
                                HStack {
                                    Image(systemName:project.isRepository ? "arrow.triangle.branch" : "folder")
                                    Text(project.id).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    if project.url == app.folder { Image(systemName:"checkmark") }
                                }.foregroundStyle(project.url == app.folder ? mint : Color.secondary)
                            }.disabled(app.busy)
                        }
                    }
                }
                .listStyle(.sidebar)
                .navigationTitle("Sauger")
                .navigationSplitViewColumnWidth(min:215,ideal:250,max:310)
                .safeAreaInset(edge:.bottom) {
                    Button { app.tab = 3 } label: {
                        Label(app.model.isEmpty ? "连接模型" : app.model,systemImage:"cpu")
                            .font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth:.infinity,alignment:.leading).padding(18)
                    }
                }
            } detail: {
                page(app.tab)
            }.navigationSplitViewStyle(.balanced)
        } else {
            TabView(selection:$app.tab) {
                ForEach(sections.indices,id:\.self) { id in
                    page(id).tabItem { Label(sections[id].0,systemImage:sections[id].1) }.tag(id)
                }
            }
        }
    }
}

private struct Chat: View {
    @EnvironmentObject var app: Session
    @State private var confirming = false
    var body: some View {
        NavigationStack {
            VStack(spacing:0) {
                HStack(spacing:8) {
                    Button { app.tab = 1 } label: {
                        Label(app.folder?.lastPathComponent ?? "选择项目",systemImage:"folder.fill")
                    }
                    Spacer()
                    Button(app.model.isEmpty ? "连接模型" : app.model) { app.tab = 3 }
                        .foregroundStyle(.secondary)
                }.lineLimit(1).font(.caption.monospaced()).padding(.horizontal,18).padding(.vertical,12)
                Divider()
                if app.entries.isEmpty {
                    GeometryReader { area in
                        ScrollView {
                            welcome.frame(maxWidth:620)
                                .frame(maxWidth:.infinity,minHeight:area.size.height)
                        }.scrollBounceBehavior(.basedOnSize).scrollDismissesKeyboard(.interactively)
                    }
                } else {
                    ScrollViewReader { reader in
                        ScrollView {
                            LazyVStack(alignment:.leading,spacing:20) {
                                ForEach(app.entries) { entry in EntryRow(item:entry) }
                                if !app.live.isEmpty { Text(app.live).textSelection(.enabled) }
                                if app.busy { ProgressView().controlSize(.small) }
                                Color.clear.frame(height:2).id("end")
                            }.padding(18).frame(maxWidth:860,alignment:.leading).frame(maxWidth:.infinity)
                        }.scrollDismissesKeyboard(.interactively)
                            .onChange(of:app.entries.count,initial:true) { _,_ in reader.scrollTo("end",anchor:.bottom) }
                            .onChange(of:app.live) { _,_ in reader.scrollTo("end",anchor:.bottom) }
                    }
                }
                if !app.model.isEmpty {
                    ContextBar().frame(maxWidth:860)
                }
                VStack(spacing:0) {
                    composer
                    Toggle(isOn:$app.fullAccess) {
                        Label("完全访问权限",systemImage:app.fullAccess ? "lock.open.fill" : "lock.fill")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(app.fullAccess ? Color.orange : Color.secondary)
                    }
                    .toggleStyle(.switch)
                    .tint(.orange)
                    .disabled(app.folder == nil)
                    .accessibilityIdentifier("full-access")
                    .accessibilityHint("在当前会话自动批准内置命令、文件修改与删除、Git 提交和向模型发送工具结果")
                    .padding(.horizontal,22)
                    if app.fullAccess {
                        Text("本会话自动执行命令、改删文件、提交所有暂存更改，并向模型发送图片和工具结果。")
                            .accessibilityIdentifier("automatic-approval-note")
                            .font(.caption).foregroundStyle(.orange)
                            .frame(maxWidth:.infinity,alignment:.leading)
                            .padding(.horizontal,22).padding(.top,4)
                    }
                }.frame(maxWidth:860).padding(.bottom,8)
            }.background(ink).navigationTitle("会话").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement:.topBarTrailing) {
                        Button("清空",systemImage:"trash") { confirming = true }.disabled(app.busy || app.entries.isEmpty)
                    }
                }
                .confirmationDialog("清空当前项目与模型的会话记录？",isPresented:$confirming,titleVisibility:.visible) {
                    Button("清空记录",role:.destructive) { app.clear() }
                }
        }
    }

    private var welcome: some View {
        VStack(alignment:.leading,spacing:14) {
            Image(systemName:"terminal.fill").font(.system(size:42)).foregroundStyle(mint)
            Text("从哪里开始？").font(.largeTitle.bold()).accessibilityIdentifier("chat-welcome")
            Text("选择项目和模型，然后描述你想做的修改。").font(.subheadline).foregroundStyle(.secondary)
            ForEach(["梳理这个项目的目录结构","检查尚未提交的改动","运行测试并找出失败原因"],id:\.self) { prompt in
                Button { app.draft = prompt } label: {
                    HStack {
                        Text(prompt).foregroundStyle(.white)
                        Spacer()
                        Image(systemName:"arrow.up.left")
                    }.padding(15).background(surface,in:RoundedRectangle(cornerRadius:14))
                }
            }
        }.padding(22)
    }

    private var composer: some View {
        HStack(alignment:.bottom) {
            TextField("描述任务…",text:$app.draft,axis:.vertical)
                .lineLimit(1...5).padding(.vertical,11).padding(.leading,8)
            Button { if app.busy { app.stop() } else { app.send() } } label: {
                Image(systemName:app.busy ? "stop.fill" : "arrow.up")
                    .bold().frame(width:42,height:42).foregroundStyle(ink)
                    .background(app.busy ? Color.orange : mint,in:Circle())
            }.accessibilityLabel(app.busy ? "停止" : "发送")
            .disabled(!app.busy && app.draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
        }.padding(8).background(surface,in:RoundedRectangle(cornerRadius:24))
            .overlay(RoundedRectangle(cornerRadius:24).stroke(.white.opacity(0.1)))
            .padding(.horizontal,14).padding(.top,10).padding(.bottom,5)
    }
}

private struct EntryRow: View {
    let item: Entry
    var body: some View {
        if item.title == "你" {
            Text(item.text).padding(13).background(surface,in:RoundedRectangle(cornerRadius:16))
                .frame(maxWidth:.infinity,alignment:.trailing).textSelection(.enabled)
        } else if ["Sauger","计划","已停止","本地历史"].contains(item.title) {
            VStack(alignment:.leading,spacing:6) {
                Text(item.title).font(.caption.bold()).foregroundStyle(item.title == "已停止" ? .orange : mint)
                Text(item.text).lineSpacing(4).textSelection(.enabled)
            }
        } else {
            DisclosureGroup {
                Text(item.text).font(.caption.monospaced()).textSelection(.enabled)
                    .frame(maxWidth:.infinity,alignment:.leading).padding(.top,8)
            } label: {
                Label(item.title,systemImage:"terminal").font(.subheadline.monospaced())
            }.padding(12).background(surface,in:RoundedRectangle(cornerRadius:12))
        }
    }
}

private struct Approval: View {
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
                if item.needsText {
                    ForEach(item.options.indices,id:\.self) { index in
                        Button(item.options[index]) { app.answer(item.options[index]) }
                            .buttonStyle(.bordered)
                    }
                    TextField("输入回答",text:$answer,axis:.vertical).textFieldStyle(.roundedBorder)
                }
                HStack {
                    Button("拒绝",role:.destructive) { app.answer(nil) }
                    Spacer()
                    Button(item.needsText ? "回复" : "允许这一次") { app.answer(answer) }
                        .buttonStyle(.borderedProminent).foregroundStyle(ink)
                }.controlSize(.large)
            }.padding().navigationTitle(item.title).navigationBarTitleDisplayMode(.inline)
        }.tint(mint)
    }
}

private struct Project: View {
    @EnvironmentObject var app: Session
    @State private var console = false
    @State private var runner = false
    @State private var naming = false
    @State private var name = ""
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        name = ""
                        naming = true
                    } label: {
                        Label("新建 Git 项目",systemImage:"plus.circle.fill").font(.headline)
                    }.disabled(app.busy).accessibilityIdentifier("new-project")
                    if !app.creationReport.isEmpty {
                        Text(app.creationReport).font(.footnote).textSelection(.enabled)
                    }
                } footer: {
                    Text("文件 → 我的 \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone") → Sauger → 项目\n把已有项目文件夹复制到这里，再返回应用即可打开。")
                }
                Section("我的项目 · \(app.projects.count)") {
                    if app.projects.isEmpty {
                        Text("还没有项目。新建项目将创建 main 分支和 README.md。")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    ForEach(app.projects) { project in
                        Button {
                            do { try app.select(project.id) }
                            catch { app.error = error.localizedDescription }
                        } label: {
                            HStack(spacing:14) {
                                Image(systemName:project.isRepository ? "arrow.triangle.branch" : "folder")
                                    .frame(width:32,height:36)
                                VStack(alignment:.leading,spacing:4) {
                                    Text(project.id).font(.headline).foregroundStyle(.primary)
                                    Text(project.isRepository ? "Git 仓库" : "本地目录")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if project.url == app.folder { Image(systemName:"checkmark.circle.fill") }
                            }
                        }.disabled(app.busy)
                    }
                }
                if let folder = app.folder {
                    Button("打开 \(folder.lastPathComponent) 的会话") { app.tab = 0 }
                }
                Section {
                    Button {
                        runner = true
                    } label: {
                        Label("运行与测试",systemImage:"play.circle.fill").font(.headline)
                    }.disabled(app.busy || app.folder == nil).accessibilityIdentifier("project-runner")
                    Button {
                        console = true
                    } label: {
                        Label("打开项目终端",systemImage:"terminal.fill")
                    }.disabled(app.busy || app.folder == nil).accessibilityIdentifier("project-terminal")
                    Button("运行单进程自检") { app.local("check") }.disabled(app.busy || app.folder == nil)
                    Button("检查 Git 仓库") { app.local("native") }.disabled(app.busy || app.folder == nil)
                    if !app.diagnostics.isEmpty { Text(app.diagnostics).font(.callout.monospaced()).textSelection(.enabled) }
                } header: {
                    Text("内置命令 · 单进程")
                } footer: {
                    Text("直接执行项目内命令和本地 Git 操作。输入 help 查看支持的语法，无需 Bash 或 JIT。")
                }
            }.navigationTitle("项目")
                .sheet(isPresented:$console) {
                    if let folder = app.folder { Console(folder:folder,author:app.author) }
                }
                .sheet(isPresented:$runner) {
                    if let folder = app.folder { ProjectRunner(folder:folder) }
                }
                .onAppear { app.refreshProjects() }
                .refreshable { app.refreshProjects() }
                .toolbar {
                    Button("刷新",systemImage:"arrow.clockwise") { app.refreshProjects() }.disabled(app.busy)
                }
                .alert("新建 Git 项目",isPresented:$naming) {
                    TextField("项目名称",text:$name).autocorrectionDisabled().textInputAutocapitalization(.never)
                    Button("取消",role:.cancel) {}
                    Button("创建") { app.createProject(name) }
                        .disabled(name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                } message: {
                    Text("项目保存在 Sauger 文稿中。默认分支为 main，不会推送到远端。")
                }
        }
    }
}

private struct Changes: View {
    @EnvironmentObject var app: Session
    var body: some View {
        NavigationStack {
            Group {
                if app.changes.isEmpty {
                    ContentUnavailableView("查看工作树",systemImage:"arrow.triangle.branch",
                        description:Text("选择项目后刷新即可查看本地 Git 状态和差异，无需启动 Bash。"))
                } else {
                    ScrollView([.horizontal,.vertical]) {
                        LazyVStack(alignment:.leading,spacing:4) {
                            ForEach(Array(app.changes.components(separatedBy:"\n").enumerated()),id:\.offset) { _,line in
                                Text(line).font(.caption.monospaced())
                                    .foregroundStyle(line.hasPrefix("+") ? mint : line.hasPrefix("-") ? .orange : .white)
                            }
                        }.textSelection(.enabled).padding()
                    }
                }
            }.navigationTitle("变更")
                .toolbar { Button("刷新",systemImage:"arrow.clockwise") { app.local("git") }.disabled(app.busy || app.folder == nil) }
        }
    }
}

private struct SettingsPage: View {
    @EnvironmentObject var app: Session
    @State private var url = ""
    @State private var model = ""
    @State private var key = ""
    @State private var author = ""
    @State private var email = ""
    @State private var authorSaved = false
    @State private var custom = false
    @State private var saved = false
    @State private var options = ModelOptions()
    @State private var limitText = "128000"
    @State private var models: [ModelInfo] = []
    @State private var showModels = false
    @State private var fetching = false
    @State private var lookupError = ""
    @State private var lookup: Task<Void,Never>?
    @State private var generation = UUID()
    private var target: URL? { try? Connection.resolve(url) }

    private func restoreOptions() {
        var draft = target.map { ModelOptions.load($0,model) } ?? ModelOptions()
        if let info = models.first(where:{ $0.id == model }) { draft.apply(info) }
        options = draft
        limitText = String(draft.limit)
    }

    private func resetLookup() {
        generation = UUID()
        lookup?.cancel()
        fetching = false
        models = []
        lookupError = ""
        saved = false
    }

    private func fetchModels() {
        resetLookup()
        let token = generation
        let address = url
        let enteredKey = key
        fetching = true
        lookup = Task { @MainActor in
            defer { if generation == token { fetching = false } }
            do {
                let endpoint = try Connection.resolve(address)
                let secret = try enteredKey.isEmpty ? Vault.read(endpoint) : enteredKey
                let result = try await Relay().models(address,key:secret)
                guard !Task.isCancelled, token == generation else { return }
                models = result
                if let match = result.first(where:{ $0.id == model }) {
                    let previous = options.limit
                    options.apply(match)
                    if Int(limitText) == previous { limitText = String(options.limit) }
                }
                showModels = true
            } catch {
                guard !Task.isCancelled, token == generation else { return }
                lookupError = error.localizedDescription
            }
        }
    }

    func save(test: Bool) {
        do {
            let address = try Connection.resolve(url)
            let secret = try key.isEmpty ? Vault.read(address) : key
            guard let limit = Int(limitText), ModelOptions.valid.contains(limit) else {
                throw Failure("上下文长度需为 1,024 至 10,000,000 之间的整数")
            }
            var chosen = options
            chosen.limit = limit
            let config = try Connection(url,model:model,key:secret,customPatch:custom,options:chosen)
            try app.configure(config)
            options = chosen
            key = ""
            saved = true
            if test { app.checkRelay() }
        } catch { app.error = error.localizedDescription }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("中转站地址",text:$url,prompt:Text(verbatim:"https://relay.example/v1")).keyboardType(.URL)
                        .onChange(of:url) { _,_ in key = ""; resetLookup(); restoreOptions() }
                    SecureField("API Key · 留空使用该地址已保存的密钥",text:$key)
                        .onChange(of:key) { _,newKey in if !newKey.isEmpty || !saved { resetLookup() } }
                    HStack {
                        Button { fetchModels() } label: {
                            if fetching { ProgressView("正在获取模型…") }
                            else { Label(models.isEmpty ? "拉取模型列表" : "刷新列表",systemImage:"arrow.down.circle") }
                        }.disabled(fetching || target == nil).accessibilityIdentifier("fetch-models")
                        Spacer()
                        if !models.isEmpty { Button("选择模型（\(models.count)）") { showModels = true } }
                    }.buttonStyle(.borderless)
                    if !lookupError.isEmpty { Text(lookupError).font(.footnote).foregroundStyle(.orange) }
                    TextField("模型 ID",text:$model)
                        .onChange(of:model) { _,_ in saved = false; restoreOptions() }
                    Toggle("自由格式补丁",isOn:$custom)
                } header: { Text("Responses API") }
                footer: {
                    Text(target?.absoluteString ?? "输入 HTTPS 中转站地址") +
                    Text("\n密钥仅保存在当前设备的钥匙串。更换地址需绑定对应密钥。默认使用 JSON 函数补丁。")
                }
                ContextSettings(options:$options,limitText:$limitText)
                Section {
                    Button("保存设置") { save(test:false) }.disabled(fetching)
                    Button("保存并测试工具回传") { save(test:true) }.disabled(fetching)
                    if saved { Text(app.probe.isEmpty ? "已保存" : app.probe).font(.footnote) }
                } footer: { Text("连接测试只发送合成内容，会向中转站发起两次模型请求，可能产生费用。") }
                Section {
                    TextField("提交者姓名",text:$author)
                    TextField("提交邮箱",text:$email).keyboardType(.emailAddress)
                    Button(authorSaved ? "已保存 Git 身份" : "保存 Git 身份") {
                        do { try app.saveAuthor(author,email); authorSaved = true }
                        catch { app.error = error.localizedDescription }
                    }
                } header: { Text("本地 Git") }
                footer: { Text("仅提交时使用。姓名和邮箱会写入 Git 提交记录。") }
                .onChange(of:author) { _,_ in authorSaved = false }
                .onChange(of:email) { _,_ in authorSaved = false }
                Section {
                    Button("删除该地址的密钥",role:.destructive) {
                        do {
                            try Vault.remove(Connection.resolve(url))
                            key = ""; resetLookup(); app.reset()
                        } catch { app.error = error.localizedDescription }
                    }
                }
            }.disabled(app.busy).autocorrectionDisabled().textInputAutocapitalization(.never)
                .sheet(isPresented:$showModels) {
                    ModelList(models:models,selected:model) { selected in
                        model = selected.id
                    }
                }
                .onChange(of:limitText) { _,_ in saved = false }
                .onChange(of:options) { _,_ in if options != app.options { saved = false } }
                .onChange(of:custom) { _,_ in saved = false }
                .onDisappear {
                    if fetching { resetLookup() }
                }
                .navigationTitle("设置").onAppear {
                    url = app.endpoint; model = app.model; author = app.authorName; email = app.authorEmail; custom = app.customPatch
                    restoreOptions()
                }
        }
    }
}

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
                composer.frame(maxWidth:860)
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
            .padding(14)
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
                    }.disabled(app.busy)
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
                Section("本机运行环境") {
                    Label(app.shellEnabled ? "本地工具与 Bash" : "本地工具模式",systemImage:"checkmark.circle.fill")
                        .foregroundStyle(mint)
                    Text("可直接浏览、搜索和修改文件，查看 Git 状态与差异。")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Button("检查本地 Git（无需 Bash）") { app.local("native") }.disabled(app.busy || app.folder == nil)
                    if !app.diagnostics.isEmpty { Text(app.diagnostics).font(.caption.monospaced()).textSelection(.enabled) }
                }
                Section {
                    DisclosureGroup("高级选项 · Bash 与 RootHide Git") {
                        Text(app.bash == Shell.bundledPath ? "内置 Bash · RootHide Git" : app.bash)
                            .font(.caption.monospaced())
                        Button("检查并启用 Bash") { app.local("check") }.disabled(app.busy || app.folder == nil)
                        if app.shellEnabled {
                            Button("测试交互式终端") { app.local("pty") }.disabled(app.busy || app.folder == nil)
                            Button("仅使用本地工具") { app.useNativeTools() }.disabled(app.busy)
                        }
                        if !app.shellDiagnostic.isEmpty {
                            Text(app.shellDiagnostic).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                } footer: {
                    Text("默认不启动子进程。仅在系统允许且检查通过后，Agent 才可请求执行命令。")
                }
            }.navigationTitle("项目")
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
    @State private var bash = ""
    @State private var custom = false
    @State private var saved = false
    private var target: URL? { try? Connection.resolve(url) }

    func save(test: Bool) {
        do {
            let address = try Connection.resolve(url)
            let secret = try key.isEmpty ? Vault.read(address) : key
            let config = try Connection(url,model:model,key:secret,customPatch:custom)
            try app.configure(config,path:bash)
            key = ""
            saved = true
            if test { app.checkRelay() }
        } catch { app.error = error.localizedDescription }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://relay.example/v1",text:$url).keyboardType(.URL)
                        .onChange(of:url) { _,_ in key = ""; saved = false }
                    SecureField("API Key · 留空使用该地址已保存的密钥",text:$key)
                    TextField("模型 ID",text:$model)
                    Toggle("自由格式补丁",isOn:$custom)
                } header: { Text("Responses API") }
                footer: {
                    Text(target?.absoluteString ?? "输入 HTTPS 中转站地址") +
                    Text("\n密钥仅保存在当前设备的钥匙串。更换地址需绑定对应密钥。默认使用 JSON 函数补丁。")
                }
                Section("RootHide") {
                    Button("使用内置 Bash 和 Git") {
                        bash = Shell.bundledPath
                        do { try app.saveBash(bash) }
                        catch { app.error = error.localizedDescription }
                    }
                    TextField("Bash 绝对路径",text:$bash)
                    Button("只保存 Bash 路径") {
                        do { try app.saveBash(bash); app.tab = 1 }
                        catch { app.error = error.localizedDescription }
                    }
                }
                Section {
                    Button("保存") { save(test:false) }
                    Button("保存并测试工具回传") { save(test:true) }
                    if saved { Text(app.probe.isEmpty ? "已保存" : app.probe).font(.footnote) }
                    Button("删除该地址的密钥",role:.destructive) {
                        do {
                            try Vault.remove(Connection.resolve(url))
                            key = ""; saved = false; app.reset()
                        } catch { app.error = error.localizedDescription }
                    }
                } footer: { Text("测试只发送合成内容，会向中转站发起两次模型请求，可能产生费用。") }
            }.disabled(app.busy).autocorrectionDisabled().textInputAutocapitalization(.never)
                .navigationTitle("设置").onAppear {
                    url = app.endpoint; model = app.model; bash = app.bash; custom = app.customPatch
                }
        }
    }
}

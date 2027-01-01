import SwiftUI

struct WorkspaceSource: View {
    @EnvironmentObject private var app: Session
    let root: URL
    let tool: WorkspaceTool
    let close: () -> Void
    @State private var git: PanelGitStatus?
    @State private var origin: GitHubProject?
    @State private var message = ""
    @State private var issue = ""
    @State private var revision = 0
    @State private var updating = false
    @State private var showPR = false
    @State private var sheet: Sheet?
    private enum Sheet: Identifiable {
        case branches, sync, actions, diff(String,String,Bool), file(String)
        var id: String {
            switch self {
            case .branches: return "branches"
            case .sync: return "sync"
            case .actions: return "actions"
            case .diff: return "diff"
            case .file: return "file"
            }
        }
    }
    private var branch: String { git?.branch ?? app.branch ?? ProjectLayout.projectID(for: root) }
    private var blocked: Bool { updating || app.busy }
    private var commitMessage: String { message.trimmingCharacters(in:.whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing:0) {
            WorkspacePanelHeader(title:"源代码控制",subtitle:branch,close:close) {
                Menu {
                    Button("刷新",systemImage:"arrow.clockwise") { revision += 1 }
                    Button("差异与批注", systemImage: "text.bubble") { inspectDiff() }.disabled(blocked)
                    if let git, !git.pending.isEmpty {
                        Button("全部暂存",systemImage:"plus") { apply(paths:git.pending.map(\.path)) }.disabled(blocked)
                    }
                    Button("分支和储藏",systemImage:"arrow.triangle.branch") { sheet = .branches }.disabled(blocked)
                    Button("GitHub 同步",systemImage:"arrow.triangle.2.circlepath") { sheet = .sync }.disabled(blocked)
                    Button("GitHub Actions",systemImage:"hammer") { sheet = .actions }.disabled(origin == nil)
                } label: { Image(systemName:"ellipsis").frame(width:44,height:44) }
            }
            Picker("源代码控制",selection:$showPR) {
                Text("更改").tag(false)
                Text("PR").tag(true)
            }.pickerStyle(.segmented).padding(.horizontal,15).padding(.vertical,9)
            Divider()
            if !issue.isEmpty {
                Text(verbatim:issue).font(.caption).foregroundStyle(.red).padding(10)
                    .frame(maxWidth:.infinity,alignment:.leading)
            }
            if showPR {
                WorkspacePulls(repository:origin,branch:branch,revision:revision) { sheet = .sync }
                    .id((origin?.slug ?? "") + ":" + branch)
            } else if let git {
                changes(git)
            } else {
                Spacer()
                if issue.isEmpty { ProgressView() }
                Spacer()
            }
            if let git { composer(git) }
        }.font(.system(size:14)).buttonStyle(.plain)
        .background(showPR ? surface : .white)
        .onChange(of:tool,initial:true) { _,value in showPR = value == .checks }
        .onChange(of:app.busy) { _,busy in if !busy { revision += 1 } }
        .task(id:revision) { await reload() }
        .sheet(item:$sheet,onDismiss:{
            app.updateSidebar()
            app.changes = ""
            revision += 1
        }) { item in
            switch item {
            case .diff(let report,let path,let staged):
                GitDiffView(report:report,initialFile:path,initialStaged:staged,root:root)
            case .file(let path):
                ProjectEditor(root:root,initialPath:path)
            default:
                NavigationStack {
                    Group {
                        switch item {
                        case .branches: LocalGitView(session:app)
                        case .sync: GitHubSyncView(session:app,cloning:false)
                        case .actions:
                            if let origin { GitHubActionsView(repository:origin.slug) }
                        default: EmptyView()
                        }
                    }.toolbar {
                        ToolbarItem(placement:.cancellationAction) { Button("完成") { sheet = nil } }
                    }
                }
            }
        }
    }

    private func changes(_ git: PanelGitStatus) -> some View {
        ScrollView {
            LazyVStack(alignment:.leading,spacing:0) {
                HStack {
                    Button { sheet = .branches } label: {
                        HStack(spacing:6) {
                            Image(systemName:"arrow.triangle.branch")
                            Text(verbatim:git.branch).lineLimit(1).fontWeight(.medium)
                            Image(systemName:"chevron.down").font(.caption)
                        }
                    }.disabled(blocked)
                    Spacer()
                    if updating { ProgressView().controlSize(.small) }
                    else { Button("刷新") { revision += 1 }.font(.caption).foregroundStyle(muted) }
                }.frame(height:50)
                if git.files.isEmpty {
                    Label("工作区干净",systemImage:"checkmark.circle").foregroundStyle(muted).padding(.top,12)
                }
                section("未提交",files:git.pending,staged:false)
                section("已暂存",files:git.staged,staged:true)
            }.padding(.horizontal,16)
        }.refreshable { revision += 1 }
    }

    @ViewBuilder private func section(_ title:String,files:[PanelGitStatus.File],staged:Bool) -> some View {
        if !files.isEmpty {
            Text("\(title)  \(files.count)").font(.subheadline).foregroundStyle(muted).padding(.top,13)
            ForEach(files) { item in
                HStack(spacing:8) {
                    Button { inspect(item,staged:staged) } label: {
                        HStack(spacing:12) {
                            Text(staged ? item.index : item.badge).font(.caption.monospaced().bold())
                                .foregroundStyle(staged ? mint : .orange).frame(width:19)
                            Text(verbatim:item.path).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength:0)
                        }.frame(minHeight:44).contentShape(Rectangle())
                    }
                    if !staged {
                        Button { apply(paths:[item.path]) } label: {
                            Image(systemName:"plus").frame(width:38,height:44)
                        }.accessibilityLabel("暂存 " + item.path).disabled(blocked || item.work == "U")
                    }
                }
                Divider().padding(.leading,31)
            }
        }
    }

    private func composer(_ git:PanelGitStatus) -> some View {
        let stage = git.staged.isEmpty
        let detached = git.branch == "HEAD" || (root == app.folder && app.isActiveWorktreeDetached)
        return VStack(spacing:8) {
            if detached {
                HStack(alignment:.top,spacing:6) {
                    Image(systemName:"info.circle").font(.caption).foregroundStyle(muted).padding(.top,1)
                    Text("当前处于分离 HEAD；在此提交会保留在当前工作树，如需长期保存或推送，请在「分支和储藏」中新建本地分支。")
                        .font(.caption2).foregroundStyle(muted)
                        .frame(maxWidth:.infinity,alignment:.leading)
                }
                .padding(.horizontal,16)
            }
            VStack(spacing:10) {
                TextField("提交信息",text:$message,axis:.vertical).lineLimit(1...4).padding(.horizontal,6)
                    .disabled(updating)
                HStack {
                    Spacer()
                    Button(stage ? "全部暂存" : "提交") {
                        if stage { apply(paths:git.pending.map(\.path)) }
                        else { apply(paths:[],commit:commitMessage) }
                    }.font(.system(size:13,weight:.medium)).foregroundStyle(.white).padding(.horizontal,16)
                        .frame(height:37).background(Color(white:0.09),in:Capsule())
                        .disabled(blocked || (stage ? git.pending.isEmpty : commitMessage.isEmpty))
                        .opacity(blocked || (stage ? git.pending.isEmpty : commitMessage.isEmpty) ? 0.45 : 1)
                }
            }.padding(12).background(.white,in:RoundedRectangle(cornerRadius:22))
                .overlay(RoundedRectangle(cornerRadius:22).stroke(diffDivider)).padding(.horizontal,15).padding(.bottom,15)
        }
    }

    private func reload() async {
        #if SAUGER_NATIVE_GIT
        do {
            let data = try await Task.detached(priority:.userInitiated) { [root] in
                let value = try PanelGitStatus.load(root)
                let repo = try? GitHubProject(GitOperations.remote(root,"origin"))
                return (value,repo)
            }.value
            try Task.checkCancellation()
            git = data.0
            origin = data.1
            issue = ""
        } catch {
            guard !Task.isCancelled else { return }
            git = nil
            origin = nil
            issue = error.localizedDescription
        }
        #else
        issue = "当前构建未启用 Git"
        #endif
    }

    private func apply(paths:[String],commit:String? = nil) {
        #if SAUGER_NATIVE_GIT
        guard let git, !blocked, root == app.activeBoundProjectURL else { return }
        let author = app.author
        updating = true
        Task {
            defer { updating = false }
            do {
                _ = try await Task.detached(priority:.userInitiated) { [root] in
                    try git.apply(root,paths:paths,message:commit,author:author)
                }.value
                if commit != nil { message = "" }
                if root == app.activeBoundProjectURL { app.changes = "" }
                revision += 1
            } catch { issue = error.localizedDescription }
        }
        #endif
    }

    private func inspect(_ item:PanelGitStatus.File,staged:Bool) {
        #if SAUGER_NATIVE_GIT
        if item.work == "?" { sheet = .file(item.path); return }
        inspectDiff(path: item.path, staged: staged)
        #endif
    }

    private func inspectDiff(path: String = "", staged: Bool = false) {
        #if SAUGER_NATIVE_GIT
        Task {
            do {
                let report = try await RepositoryReport.read(root,includeDiff:true)
                guard root == app.activeBoundProjectURL else { return }
                sheet = .diff(report,path,staged)
            } catch { issue = error.localizedDescription }
        }
        #endif
    }
}

private struct WorkspacePulls: View {
    let repository: GitHubProject?
    let branch: String
    let revision: Int
    let connect: () -> Void
    @EnvironmentObject private var app: Session
    @State private var linking = false
    @State private var number = ""
    @State private var requested: Int?
    @State private var lookup = 0
    @State private var pulls = [PanelPull]()
    @State private var issue = ""
    @State private var loading = false
    @State private var runs = [GitHubActions.Run]()
    @State private var checksIssue = ""
    private var key: String { "workspace.pull." + (repository?.slug ?? "") + ":" + branch }

    var body: some View {
        VStack(spacing:0) {
            if repository == nil {
                Spacer()
                Text("未关联 GitHub 仓库").foregroundStyle(muted)
                Button("配置 origin",action:connect).disabled(app.busy).padding()
                Spacer()
            } else if loading {
                Spacer()
                ProgressView()
                Spacer()
            } else if pulls.isEmpty {
                Spacer()
                Image(systemName:"arrow.triangle.branch").font(.title2).foregroundStyle(muted)
                Text(issue.isEmpty ? "还没有 PR" : "未能读取 PR").font(.headline).padding(.vertical,6)
                Text(verbatim:issue.isEmpty ? "\(branch) 未关联到开放的 PR" : issue)
                    .multilineTextAlignment(.center).foregroundStyle(muted).padding(.horizontal)
                Spacer()
            } else if let repository {
                ScrollView {
                    VStack(alignment:.leading,spacing:12) {
                        ForEach(pulls) { item in
                            if let url = URL(string:"https://github.com/\(repository.slug)/pull/\(item.number)") {
                                Link(destination:url) {
                                    Label("#\(item.number)  \(item.title)",systemImage:"arrow.up.right.square")
                                        .frame(maxWidth:.infinity,alignment:.leading)
                                }
                            }
                            Text(verbatim:item.head.ref).font(.caption).foregroundStyle(muted)
                        }
                        Divider()
                        Text("检查项").font(.headline)
                        if !checksIssue.isEmpty { Text(verbatim:checksIssue).foregroundStyle(muted) }
                        else if runs.isEmpty { Text("暂无构建记录").foregroundStyle(muted) }
                        ForEach(runs) { run in
                            if let url = URL(string:"https://github.com/\(repository.slug)/actions/runs/\(run.id)") {
                                Link(destination:url) {
                                    VStack(alignment:.leading,spacing:4) {
                                        Text(verbatim:run.name ?? "构建 #\(run.runNumber)")
                                        Text(verbatim:run.conclusion ?? run.status).font(.caption)
                                            .foregroundStyle(run.conclusion == "failure" ? Color.red : muted)
                                    }
                                }
                            }
                        }
                    }.padding()
                }
            }
            if repository != nil {
                Button {
                    number = ""
                    linking = true
                } label: {
                    Label("关联 PR",systemImage:"link").frame(maxWidth:.infinity,alignment:.leading)
                        .padding().background(.white,in:RoundedRectangle(cornerRadius:15))
                }.padding(.horizontal,15).padding(.bottom,2)
            }
        }
        .alert("关联 PR",isPresented:$linking) {
            TextField("PR 编号",text:$number).keyboardType(.numberPad)
            Button("取消",role:.cancel) {}
            Button("按分支查找") { requested = nil; UserDefaults.standard.removeObject(forKey:key); lookup += 1 }
            Button("关联") { requested = Int(number); lookup += 1 }.disabled((Int(number) ?? 0) < 1)
        } message: { Text("关联保存在本机，仅用于此仓库的当前分支。") }
        .task(id:"\(key)/\(revision)/\(lookup)") {
            if lookup == 0 { requested = UserDefaults.standard.object(forKey:key) as? Int }
            await refresh()
        }
    }

    private func refresh() async {
        guard let repository else { return }
        loading = true
        issue = ""
        checksIssue = ""
        pulls = []
        runs = []
        defer { if !Task.isCancelled { loading = false } }
        do {
            let api = try GitHubAPI(token:GitHubAccount.token())
            let number = requested
            let list = try await PanelPull.fetch(repository,branch:branch,number:number,api:api)
            try Task.checkCancellation()
            if let number { UserDefaults.standard.set(number,forKey:key) }
            pulls = list
            guard let first = list.first else { return }
            do {
                let actions = try GitHubActions(repository:repository.slug,token:GitHubAccount.token())
                let recent = try await actions.runs(headSHA:first.head.sha)
                try Task.checkCancellation()
                runs = recent.filter { $0.headSha == first.head.sha }
            } catch { if !Task.isCancelled { checksIssue = error.localizedDescription } }
        } catch { if !Task.isCancelled { issue = error.localizedDescription } }
    }
}

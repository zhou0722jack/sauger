import SwiftUI

@MainActor
struct GitHubSyncView: View {
    @ObservedObject var session: Session
    let cloning: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var login: String?
    @State private var input = ""
    @State private var destination = ""
    @State private var origin: GitHubProject?
    @State private var branch = ""
    @State private var pending: Operation?
    @State private var report = ""
    @State private var error = ""
    @State private var progress = ""
    @State private var submitting = false
    @State private var picking = false
    private var project: GitHubProject? { try? GitHubProject(input) }

    private enum Operation: String, Identifiable {
        case bind = "set-origin", clone, push, pull, fetch
        var id: String { rawValue }
        var title: String {
            switch self {
            case .bind: return "设置 origin"
            case .clone: return "克隆到项目"
            case .push: return "推送当前分支"
            case .pull: return "拉取并快进"
            case .fetch: return "获取远端更新"
            }
        }
    }

    var body: some View {
        Form {
            Section {
                NavigationLink {
                    GitHubAccountView()
                } label: { LabeledContent("GitHub 账号",value:login ?? "登录") }
                if !cloning {
                    LabeledContent("项目",value:session.activeProjectID ?? "未选择")
                    LabeledContent("本地分支",value:branch.isEmpty ? "未检出分支" : branch)
                    LabeledContent("origin",value:origin?.slug ?? "未配置 GitHub HTTPS")
                }
            } footer: {
                if login == nil { Text("公开仓库可匿名读取。私有仓库、推送与 Actions 需要登录。") }
            }
            Section {
                if login != nil {
                    Button("从我的仓库选择",systemImage:"list.bullet") { picking = true }
                }
                TextField("用户名/仓库名 或 HTTPS 地址",text:$input)
                    .keyboardType(.URL).accessibilityIdentifier("github-repository")
                if cloning {
                    TextField("项目名（默认使用仓库名）",text:$destination)
                    Button(Operation.clone.title,systemImage:"arrow.down.to.line") { execute(.clone) }
                        .disabled(project == nil).accessibilityIdentifier("github-checkout")
                } else if origin == nil || project != origin {
                    Button(Operation.bind.title) {
                        if origin == nil { execute(.bind) }
                        else { pending = .bind }
                    }.disabled(project == nil)
                }
            } header: { Text(cloning ? "克隆 GitHub 仓库" : "关联现有仓库") }
              footer: {
                  if let project {
                      Text(origin != nil && project != origin ? "\(project.url)（替换已有 origin 需二次确认）" : project.url)
                          .textSelection(.enabled)
                  }
                  else if !input.isEmpty { Text("请核对仓库名，仅支持 github.com。") }
              }
            if !progress.isEmpty { ProgressView(progress) }
            if !error.isEmpty { Text(error).foregroundStyle(.orange).textSelection(.enabled) }
            if !report.isEmpty { Text(report).textSelection(.enabled) }
            if !cloning, let origin, origin == project {
                Section {
                    Button(Operation.fetch.title,systemImage:"arrow.down.circle") { execute(.fetch) }
                    Button(Operation.pull.title,systemImage:"arrow.down.to.line") { execute(.pull) }
                        .disabled(branch.isEmpty)
                    Button(Operation.push.title,systemImage:"arrow.up.to.line") { execute(.push) }
                        .disabled(login == nil || branch.isEmpty)
                    NavigationLink {
                        LocalGitView(session:session)
                    } label: { Label("分支、合并与储藏",systemImage:"arrow.triangle.branch") }
                } header: { Text("同步") }
                  footer: {
                      Text("目标：\(origin.slug) · 分支 \(branch.isEmpty ? "未检出" : branch)。获取只更新远端引用；拉取仅快进本地同名分支（若历史分叉需手动合并或变基）；推送会将本地当前分支提交发至远端同名分支（不会强制推送），可能触发 Actions 构建。")
                  }
            }
            if let project {
                NavigationLink {
                    GitHubActionsView(repository:project.slug)
                } label: {
                    Label("GitHub Actions · " + project.slug,systemImage:"play.rectangle")
                }.disabled(login == nil)
            }
        }
        .autocorrectionDisabled().textInputAutocapitalization(.never)
        .disabled(session.busy || submitting)
        .navigationTitle(cloning ? "从 GitHub 克隆" : "GitHub 同步")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(!progress.isEmpty)
        .toolbar {
            if !cloning {
                Button("刷新",systemImage:"arrow.clockwise") { reload() }.disabled(session.busy || submitting)
            }
        }
        .sheet(isPresented:$picking) { RepositoryPicker { input = $0 } }
        .onAppear { reload() }
        .alert(pending?.title ?? "GitHub",isPresented:Binding(get:{ pending != nil },set:{ if !$0 { pending = nil } }),
               presenting:pending) { op in
            Button("取消",role:.cancel) {}
            Button("确认") { execute(op) }
        } message: { _ in
            Text("将 \(session.activeProjectID ?? "") 的 origin 替换为 \(project?.url ?? "")。原有远端地址将被覆盖。")
        }
    }

    private func reload() {
        guard !session.busy, !submitting else { return }
        do { login = try GitHubAccount.login() } catch { self.error = error.localizedDescription }
        guard !cloning, let root = session.folder else { return }
        branch = (try? GitOperations.run(root,"current")) ?? ""
        origin = try? GitHubProject(GitOperations.remote(root,"origin"))
        input = origin?.slug ?? ""
    }

    private func execute(_ op: Operation) {
        guard !session.busy, !submitting, let project else { return }
        if op == .push {
            guard login != nil, !branch.isEmpty, origin == project else { return }
        } else if op == .pull {
            guard !branch.isEmpty, origin == project else { return }
        }
        let root = session.folder
        let ref = op == .pull || op == .push ? branch : ""
        let name = destination.isEmpty ? project.name : destination
        let key: String
        do { key = op == .bind || login == nil ? "" : try GitHubAccount.token() }
        catch { self.error = error.localizedDescription; return }
        submitting = true
        progress = op.title + "…"
        report = ""
        error = ""
        session.task = Task {
            defer { submitting = false; session.task = nil; progress = ""; reload() }
            do {
                if op == .clone {
                    let docs = try FileManager.default.url(for:.documentDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
                    let url = try await Task.detached(priority:.userInitiated) {
                        try ProjectStore(documents:docs).clone(project,as:name,token:key)
                    }.value
                    try session.select(ProjectLayout.projectID(for: url),openChat:false)
                    session.creationReport = "已克隆 " + project.slug
                    session.task = nil
                    session.refreshProjects()
                    dismiss()
                } else if let root {
                    report = try await Task.detached(priority:.userInitiated) {
                        try GitOperations.remote(root,op.rawValue,repository:project.slug,branch:ref,token:key)
                    }.value
                    session.changes = ""
                }
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct RepositoryPicker: View {
    struct Repo: Decodable, Identifiable {
        let id: Int
        let full_name: String
        let isPrivate: Bool
        enum CodingKeys: String, CodingKey { case id, full_name, isPrivate = "private" }
    }
    let choose: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var items = [Repo]()
    @State private var page = 1
    @State private var more = true
    @State private var loading = false
    @State private var error = ""
    @State private var search = ""

    var body: some View {
        NavigationStack {
            List {
                ForEach(items.filter { search.isEmpty || $0.full_name.localizedCaseInsensitiveContains(search) }) { repo in
                    Button {
                        choose(repo.full_name)
                        dismiss()
                    } label: {
                        Label(repo.full_name,systemImage:repo.isPrivate ? "lock" : "book.closed")
                    }
                }
                if !error.isEmpty { Text(error).foregroundStyle(.orange) }
                if loading { ProgressView() }
                else if more { Button("加载更多") { Task { await load() } } }
                else if items.isEmpty { Text("当前令牌没有可见的仓库，也可以直接输入地址。") }
            }
            .navigationTitle("我的仓库")
            .searchable(text:$search,prompt:"筛选已加载的仓库")
            .toolbar { Button("关闭") { dismiss() } }
            .task { await load() }
        }
    }

    @MainActor private func load() async {
        guard !loading else { return }
        loading = true
        error = ""
        defer { loading = false }
        do {
            let api = GitHubAPI(token:try GitHubAccount.token())
            let data = try await api.request("/user/repos?sort=updated&per_page=50&page=\(page)")
            let batch = try JSONDecoder().decode([Repo].self,from:data)
            let existing = Set(items.map(\.id))
            items += batch.filter { !existing.contains($0.id) }
            page += 1
            more = batch.count == 50
        } catch { self.error = error.localizedDescription }
    }
}

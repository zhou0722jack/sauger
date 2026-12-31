import SwiftUI

struct WorkspaceFiles: View {
    @EnvironmentObject private var app: Session
    let root: URL
    let close: () -> Void
    @State private var path = "."
    @State private var search = ""
    @State private var rows = [ProjectTreeModel.Item]()
    @State private var badges = [String:String]()
    @State private var selected: ProjectTreeModel.Item?
    @State private var issue = ""
    @State private var naming = false
    @State private var directory = false
    @State private var name = ""
    @State private var revision = 0
    @State private var loading = false
    private var query: String { search.trimmingCharacters(in:.whitespacesAndNewlines) }
    private var location: String { path == "." ? ProjectLayout.projectID(for: root) : path }
    private struct Key: Equatable {
        let path, query: String
        let revision: Int
        let busy: Bool
    }

    var body: some View {
        VStack(spacing:0) {
            WorkspacePanelHeader(title:"文件",subtitle:location,close:close) {
                Menu {
                    Button("新建文件",systemImage:"doc.badge.plus") { begin(false) }.disabled(app.busy)
                    Button("新建文件夹",systemImage:"folder.badge.plus") { begin(true) }.disabled(app.busy)
                    Button("刷新",systemImage:"arrow.clockwise") { revision += 1 }
                } label: { Image(systemName:"plus").frame(width:44,height:44) }
            }
            Divider()
            ScrollView {
                LazyVStack(alignment:.leading,spacing:0) {
                    if path != "." {
                        Button {
                            path = ProjectTreeModel.ancestors(of:path).last ?? "."
                            search = ""
                        } label: { Label("上级目录",systemImage:"chevron.left").frame(height:44) }
                    }
                    if !issue.isEmpty { Text(issue).font(.caption).foregroundStyle(.red) }
                    if loading { ProgressView().frame(maxWidth:.infinity).padding() }
                    else if rows.isEmpty && issue.isEmpty {
                        Text(query.isEmpty ? "空文件夹" : "未找到文件").foregroundStyle(muted).padding(.vertical)
                    }
                    ForEach(rows) { item in
                        Button {
                            if item.folder { search = ""; path = item.path }
                            else { selected = item }
                        } label: {
                            HStack(spacing:14) {
                                Image(systemName:item.folder ? "folder" : "doc").frame(width:20)
                                VStack(alignment:.leading,spacing:3) {
                                    Text(verbatim:item.name).lineLimit(1).truncationMode(.middle)
                                    if !query.isEmpty, item.depth > 0 {
                                        Text(verbatim:item.path).font(.caption).foregroundStyle(muted).lineLimit(1)
                                    }
                                }
                                Spacer(minLength:0)
                                if let badge = badges[item.path] {
                                    Text(badge).font(.caption.bold()).foregroundStyle(.orange)
                                }
                                if item.folder { Image(systemName:"chevron.right").font(.caption).foregroundStyle(muted) }
                            }.frame(minHeight:46).contentShape(Rectangle())
                        }
                    }
                }.padding(.horizontal,18).padding(.top,7)
            }.id(path).scrollDismissesKeyboard(.interactively)
            HStack(spacing:6) {
                Image(systemName:"magnifyingglass").foregroundStyle(muted)
                TextField("搜索文件",text:$search).autocorrectionDisabled().textInputAutocapitalization(.never)
                if !search.isEmpty { Button { search = "" } label: { Image(systemName:"xmark.circle.fill").foregroundStyle(muted) } }
            }.padding(.horizontal,14).frame(height:43).background(surface,in:Capsule()).padding(11)
        }.font(.system(size:15)).buttonStyle(.plain)
        .task(id:Key(path:path,query:query,revision:revision,busy:app.busy)) { await reload() }
        .alert(directory ? "新建文件夹" : "新建文件",isPresented:$naming) {
            TextField("名称",text:$name).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("取消",role:.cancel) {}
            Button("创建") { create() }.disabled(name.isEmpty || app.busy)
        } message: { Text(verbatim:location) }
        .fullScreenCover(item:$selected,onDismiss:{ revision += 1; app.changes = "" }) { item in
            ProjectEditor(root:root,initialPath:item.path)
        }
    }

    private func begin(_ folder:Bool) {
        name = ""
        directory = folder
        naming = true
    }

    private func create() {
        guard !app.busy, root == app.activeWorkspaceRoot else { return }
        do {
            let key = try ProjectTreeModel(root:root).create(name,in:path,folder:directory)
            search = ""
            revision += 1
            if !directory { selected = .init(path:key,folder:false,depth:0) }
        } catch { issue = error.localizedDescription }
    }

    private func reload() async {
        loading = true
        issue = ""
        rows = []
        let query = self.query, path = self.path, root = self.root
        do {
            if !query.isEmpty { try await Task.sleep(for:.milliseconds(200)) }
            let task = Task.detached(priority:.userInitiated) { () throws -> ([ProjectTreeModel.Item],[String:String]) in
                let list = try ProjectTreeModel(root:root).listing(in:path,search:query)
                var badges = [String:String]()
                #if SAUGER_NATIVE_GIT
                if let git = try? PanelGitStatus.load(root) {
                    for file in git.files { badges[file.path] = file.badge }
                }
                #endif
                return (list,badges)
            }
            let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            try Task.checkCancellation()
            rows = result.0
            badges = result.1
        } catch {
            guard !Task.isCancelled else { return }
            issue = error.localizedDescription
        }
        loading = false
    }
}

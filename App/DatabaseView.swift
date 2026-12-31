import SwiftUI

@MainActor
struct DatabaseView: View {
    let root: URL
    @Environment(\.dismiss) private var dismiss
    @State private var files = [String]()
    @State private var name = ""
    @State private var selected = ""
    @State private var objects = DatabaseStore.Result()
    @State private var sql = "SELECT name, type FROM sqlite_master ORDER BY name;"
    @State private var output: DatabaseStore.Result?
    @State private var pending: DatabaseStore.Write?
    @State private var table = ""
    @State private var page = 0
    @State private var title = ""
    @State private var issue = ""
    @State private var task: Task<Void,Never>?
    private var store: DatabaseStore { DatabaseStore(root:root) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if !files.isEmpty {
                        Picker("数据库",selection:Binding(get:{ selected },set:{ open($0) })) {
                            Text("请选择").tag("")
                            ForEach(files,id:\.self) { Text(verbatim:$0).tag($0) }
                        }.accessibilityIdentifier("database-picker")
                    }
                    HStack {
                        TextField("新数据库名",text:$name).accessibilityIdentifier("database-name")
                        Button("新建") { create() }.buttonStyle(.borderless)
                            .accessibilityIdentifier("database-create")
                            .disabled(name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                    }
                } header: {
                    Text(ProjectLayout.projectID(for: root))
                } footer: {
                    Text("新数据库保存在项目根目录，可打开项目中的 .sqlite、.sqlite3、.db、.db3 文件。")
                }
                if !selected.isEmpty {
                    objectList
                    query
                }
                if let output {
                    Section {
                        if !table.isEmpty { pages(output) }
                        DatabaseGrid(result:output)
                    } header: { Text(title) }
                }
            }
            .autocorrectionDisabled().textInputAutocapitalization(.never)
            .disabled(task != nil)
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge:.bottom) { status }
            .navigationTitle("SQLite 数据库").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) {
                    Button("完成") { dismiss() }.disabled(task != nil)
                        .accessibilityIdentifier("database-close")
                }
                ToolbarItem(placement:.primaryAction) {
                    Button("刷新",systemImage:"arrow.clockwise") { refresh() }.disabled(task != nil)
                }
            }
            .sheet(item:$pending) { write in
                NavigationStack {
                    ScrollView {
                        VStack(alignment:.leading,spacing:16) {
                            Text(verbatim:write.path).font(.headline)
                            Text("这条语句可能修改或删除数据。确认后立即提交，无法通过 AI 会话撤销。请先备份重要数据。")
                                .foregroundStyle(.orange)
                            Text(verbatim:write.sql).font(.body.monospaced()).textSelection(.enabled)
                        }.frame(maxWidth:.infinity,alignment:.leading).padding()
                    }
                    .navigationTitle("确认写入数据库").navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement:.cancellationAction) { Button("取消") { pending = nil } }
                        ToolbarItem(placement:.confirmationAction) {
                            Button("确认执行",role:.destructive) {
                                pending = nil
                                confirm(write)
                            }.accessibilityIdentifier("database-confirm")
                        }
                    }
                }
            }
            .onAppear { if files.isEmpty { refresh() } }
        }
        .interactiveDismissDisabled(task != nil)
    }

    private var objectList: some View {
        Section {
            if objects.rows.isEmpty {
                Text("暂无表或视图，可以用下方的 SQL 创建表。").foregroundStyle(.secondary)
            }
            ForEach(objects.rows.indices,id:\.self) { i in
                let row = objects.rows[i]
                if row.count == 3 {
                    DisclosureGroup {
                        Text(verbatim:row[2]).font(.caption.monospaced()).textSelection(.enabled)
                        HStack {
                            Button("浏览数据") { browse(row[0],0) }
                            Spacer()
                            Button("查看列结构") { schema(row[0]) }
                        }.buttonStyle(.borderless)
                    } label: {
                        Label(row[0],systemImage:row[1] == "view" ? "eye" : "tablecells")
                    }
                }
            }
            if objects.truncated { Text("列表或建表语句过长，已截断。").foregroundStyle(.orange) }
        } header: { Text("表与视图") }
    }

    private var query: some View {
        Section {
            TextEditor(text:$sql).font(.body.monospaced()).frame(minHeight:116)
                .accessibilityIdentifier("database-sql")
            HStack {
                Menu("示例") {
                    Button("建表") { sql = "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL);" }
                    Button("插入") { sql = "INSERT INTO notes (body) VALUES ('示例');" }
                    Button("查询") { sql = "SELECT * FROM notes ORDER BY id DESC LIMIT 100;" }
                }
                Spacer()
                Button("运行 SQL",systemImage:"play.fill") { execute() }
                    .accessibilityIdentifier("database-run")
                    .disabled(sql.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            }.buttonStyle(.borderless)
        } header: { Text("SQL") }
          footer: { Text("每次一条语句，写入前需确认。查询最多显示 200 行，长文本会截断。") }
    }

    private func pages(_ values: DatabaseStore.Result) -> some View {
        HStack {
            Button("上一页") { browse(table,page-1) }.disabled(page == 0)
            Spacer()
            Text("第 \(page+1) 页").foregroundStyle(.secondary)
            Spacer()
            Button("下一页") { browse(table,page+1) }.disabled(values.rows.count < 100 && !values.truncated)
        }.buttonStyle(.borderless)
    }

    @ViewBuilder private var status: some View {
        if let task {
            HStack {
                ProgressView("正在处理数据库…")
                Spacer()
                Button("停止") { task.cancel() }
            }.padding().background(.regularMaterial)
        } else if !issue.isEmpty {
            HStack {
                Text(verbatim:issue).foregroundStyle(.orange).font(.callout)
                    .frame(maxWidth:.infinity,alignment:.leading).textSelection(.enabled)
                Button("关闭") { issue = "" }
            }.padding().background(.regularMaterial)
        }
    }

    private func run<T: Sendable>(_ work: @escaping @Sendable (DatabaseStore) throws -> T,
                                  then: @escaping (T) -> Void) {
        guard task == nil else { return }
        issue = ""
        let database = store
        task = Task {
            let operation = Task.detached(priority:.userInitiated) { try work(database) }
            do {
                let value = try await withTaskCancellationHandler {
                    try await operation.value
                } onCancel: { operation.cancel() }
                task = nil
                then(value)
            } catch {
                task = nil
                issue = error is CancellationError ? "已停止" : error.localizedDescription
            }
        }
    }

    private func refresh() {
        run({ try $0.databases() }) { list in
            files = list
            open(list.contains(selected) ? selected : "")
        }
    }

    private func create() {
        let raw = name
        run({ try $0.create(raw) }) { path in
            name = ""
            files.append(path)
            open(path)
        }
    }

    private func open(_ path: String) {
        selected = path
        output = nil
        table = ""
        objects = .init()
        guard !path.isEmpty else { return }
        run({ try $0.objects(path) }) { objects = $0 }
    }

    private func schema(_ name: String) {
        let path = selected
        run({ try $0.schema(path,name:name) }) { data in
            table = ""
            title = name + " · 列结构"
            output = data
        }
    }

    private func browse(_ name: String, _ index: Int) {
        let path = selected
        run({ try $0.browse(path,name:name,page:index) }) { data in
            table = name
            page = index
            title = name
            output = data
        }
    }

    private func execute() {
        let path = selected, source = sql
        output = nil
        table = ""
        run({ try $0.execute(path,sql:source) }) { execution in
            switch execution {
            case .rows(let data):
                title = "查询结果"
                output = data
            case .confirm(let write):
                pending = write
            }
        }
    }

    private func confirm(_ write: DatabaseStore.Write) {
        guard write.path == selected else { return }
        run({ try $0.confirm(write) }) { data in
            title = "执行结果"
            output = data
            objects = .init()
            run({ try $0.objects(write.path) }) { objects = $0 }
        }
    }
}

private struct DatabaseGrid: View {
    let result: DatabaseStore.Result

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            if let writes = result.writes {
                Text("已提交 · 影响 \(writes) 行").foregroundStyle(.mint)
            }
            if !result.columns.isEmpty {
                Text("显示 \(result.rows.count) 行").font(.caption).foregroundStyle(.secondary)
                ScrollView([.vertical,.horizontal]) {
                    LazyVStack(alignment:.leading,spacing:0,pinnedViews:[.sectionHeaders]) {
                        Section {
                            ForEach(result.rows.indices,id:\.self) { i in
                                row(result.rows[i]).background(i.isMultiple(of:2) ? Color.secondary.opacity(0.09) : Color.clear)
                            }
                        } header: {
                            row(result.columns).bold().background(Color(uiColor:.secondarySystemGroupedBackground))
                        }
                    }
                }.frame(height:min(380,CGFloat(result.rows.count+1)*48))
            }
            if result.truncated {
                Text("内容已截断，可用 SQL 选择较少的列或行。").font(.caption).foregroundStyle(.orange)
            }
        }.accessibilityIdentifier("database-result")
    }

    private func row(_ values: [String]) -> some View {
        HStack(spacing:0) {
            ForEach(values.indices,id:\.self) { i in
                Text(verbatim:values[i]).font(.caption.monospaced())
                    .lineLimit(2).textSelection(.enabled)
                    .frame(width:144,height:44,alignment:.leading).padding(.horizontal,6)
            }
        }
    }
}

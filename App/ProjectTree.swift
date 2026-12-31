import SwiftUI

struct ProjectTree: View {
    let root: URL
    let selected: String?
    let open: (String) -> Void

    @Environment(\.scenePhase) private var phase
    @State private var expanded = Set<String>()
    @State private var search = ""
    @State private var revision = 0
    @State private var rows = [ProjectTreeModel.Item]()
    @State private var loading = false
    @State private var error = ""
    @State private var reveal: String?
    @State private var parent = "."
    @State private var newFolder = false
    @State private var naming = false
    @State private var name = ""

    private struct Listing: Equatable {
        let root: URL
        let expanded: Set<String>
        let search: String
        let revision: Int

        func read() async throws -> [ProjectTreeModel.Item] {
            if !search.isEmpty { try await Task.sleep(for: .milliseconds(180)) }
            return try ProjectTreeModel(root: root).visible(expanded: expanded, search: search)
        }
    }

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let listing = Listing(root: root, expanded: expanded, search: query, revision: revision)
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text(ProjectLayout.projectID(for: root)).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                Button { expanded.removeAll(); search = "" } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: 38, height: 44)
                }.accessibilityLabel("全部折叠").accessibilityIdentifier("tree-collapse")
                Button { revision += 1 } label: {
                    Image(systemName: "arrow.clockwise").frame(width: 38, height: 44)
                }.accessibilityLabel("刷新文件树").accessibilityIdentifier("tree-refresh")
                Menu { createButtons(in: ".") } label: {
                    Image(systemName: "plus").frame(width: 38, height: 44)
                }.accessibilityLabel("在项目中新建").accessibilityIdentifier("tree-add")
            }.padding(.leading, 14).padding(.trailing, 4)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索文件或目录", text: $search)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                    .accessibilityIdentifier("tree-search")
                if !search.isEmpty {
                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .accessibilityLabel("清空搜索")
                }
            }
            .font(.subheadline).padding(9)
            .background(surface, in: RoundedRectangle(cornerRadius: 9))
            .padding(.horizontal, 10).padding(.bottom, 8)
            if !error.isEmpty {
                HStack {
                    Text(error).font(.caption).foregroundStyle(.orange)
                    Spacer()
                    Button("知道了") { error = "" }.font(.caption)
                }.padding(.horizontal, 12).padding(.bottom, 8)
            }
            Divider()
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(rows) { item in row(item, searching: !query.isEmpty).id(item.path) }
                    }.padding(6)
                }
                .overlay {
                    if rows.isEmpty && !loading && error.isEmpty {
                        Text(query.isEmpty ? "目录为空，可点 + 新建文件" : "没有匹配的路径")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .task(id: listing) {
                    loading = true
                    do {
                        let result = try await listing.read()
                        guard !Task.isCancelled else { return }
                        rows = result
                        error = ""
                        if let reveal, query.isEmpty {
                            self.reveal = nil
                            await Task.yield()
                            if !Task.isCancelled { reader.scrollTo(reveal, anchor: .center) }
                        }
                    } catch {
                        guard !Task.isCancelled else { return }
                        rows = []
                        self.error = error.localizedDescription
                    }
                    if !Task.isCancelled { loading = false }
                }
            }
        }
        .background(Color(white: 0.13))
        .onChange(of: phase) { _, value in if value == .active { revision += 1 } }
        .onChange(of: selected, initial: true) { _, path in
            if let path { show(path, folder: false) }
        }
        .alert(newFolder ? "新建目录" : "新建文件", isPresented: $naming) {
            TextField("名称", text: $name)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
                .accessibilityIdentifier("tree-new-name")
            Button("取消", role: .cancel) {}
            Button("创建") { create() }.disabled(name.isEmpty)
        } message: {
            Text(parent == "." ? ProjectLayout.projectID(for: root) : parent)
        }
    }

    private func row(_ item: ProjectTreeModel.Item, searching: Bool) -> some View {
        let isOpen = expanded.contains(item.path)
        let chosen = selected == item.path && !item.folder
        return HStack(spacing: 0) {
            Button {
                if !item.folder { open(item.path) }
                else if searching { show(item.path, folder: true) }
                else if isOpen { expanded.remove(item.path) }
                else { expanded.insert(item.path) }
            } label: {
                HStack(spacing: 7) {
                    if item.folder {
                        Image(systemName: isOpen && !searching ? "chevron.down" : "chevron.right")
                            .font(.caption2).foregroundStyle(.secondary).frame(width: 10)
                    }
                    Image(systemName: item.folder ? (isOpen ? "folder.fill" : "folder") : "doc.text")
                        .foregroundStyle(item.folder || chosen ? mint : muted)
                        .frame(width: 17)
                    Text(verbatim: searching ? item.path : item.name)
                        .lineLimit(searching ? 2 : 1).truncationMode(.middle).font(.subheadline)
                    Spacer(minLength: 0)
                }
                .padding(.leading, 8 + CGFloat(searching ? 0 : min(6, item.depth)) * 13)
                .frame(minHeight: 42).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.path)
            .accessibilityIdentifier((item.folder ? "tree-folder-" : "tree-open-") + item.path)
            if item.folder {
                Menu { createButtons(in: item.path) } label: {
                    Image(systemName: "ellipsis").frame(width: 38, height: 42)
                }.accessibilityLabel("在 \(item.name) 中新建")
            }
        }
        .background(chosen ? mint.opacity(0.16) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder private func createButtons(in directory: String) -> some View {
        Button("新建文件", systemImage: "doc.badge.plus") { begin(directory, folder: false) }
        Button("新建目录", systemImage: "folder.badge.plus") { begin(directory, folder: true) }
    }

    private func begin(_ directory: String, folder: Bool) {
        name = ""
        parent = directory
        newFolder = folder
        naming = true
    }

    private func show(_ path: String, folder: Bool) {
        search = ""
        expanded.formUnion(ProjectTreeModel.ancestors(of: path))
        if folder { expanded.insert(path) }
        reveal = path
        revision += 1
    }

    private func create() {
        do {
            let path = try ProjectTreeModel(root: root).create(name, in: parent, folder: newFolder)
            show(path, folder: newFolder)
            if !newFolder { open(path) }
        } catch { self.error = error.localizedDescription }
    }
}

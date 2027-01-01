import SwiftUI

@MainActor
struct ProjectEditor: View {
    private enum Prompt {
        case close(String), finish, reload(String), error(String)
        var title: String {
            switch self {
            case .close: return "要保存此文件的修改吗？"
            case .finish: return "要保存修改再退出吗？"
            case .reload: return "重新载入文件？"
            case .error: return "操作未完成"
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var session: Session
    @State private var documents: EditorDocuments
    @State private var treeVisible = true
    @State private var prompt: Prompt?
    @State private var saving = false

    init(root: URL, initialPath: String? = nil) {
        var initial = EditorDocuments(root:root)
        if let initialPath {
            do {
                try initial.open(initialPath)
                _treeVisible = State(initialValue:false)
            } catch { _prompt = State(initialValue:.error(error.localizedDescription)) }
        }
        _documents = State(initialValue:initial)
    }

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                let compact = proxy.size.width < 650
                let treeWidth = compact ? min(340,proxy.size.width * 0.87) : min(320,proxy.size.width * 0.33)
                ZStack(alignment:.leading) {
                    content
                        .padding(.leading,treeVisible && !compact ? treeWidth + 1 : 0)
                        .accessibilityHidden(compact && treeVisible)
                    if compact && treeVisible {
                        Color.black.opacity(0.46)
                            .onTapGesture { treeVisible = false }
                    }
                    if treeVisible {
                        HStack(spacing:0) {
                            ProjectTree(root:documents.root,selected:documents.selected) { path in
                                perform {
                                    try documents.open(path)
                                    if compact { treeVisible = false }
                                }
                            }.frame(width:treeWidth)
                            Divider()
                        }.frame(width:treeWidth + 1).transition(.move(edge:.leading))
                    }
                }
            }
            .background(ink)
            .navigationTitle(ProjectLayout.projectID(for: documents.root))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement:.topBarLeading) {
                    Button("完成") { finish() }.accessibilityIdentifier("editor-done")
                    Button("文件树",systemImage:"sidebar.left") {
                        withAnimation(.easeInOut(duration:0.16)) { treeVisible.toggle() }
                    }.accessibilityIdentifier("editor-tree")
                }
                ToolbarItemGroup(placement:.topBarTrailing) {
                    Button("保存") { save(documents.selected) }
                        .keyboardShortcut("s",modifiers:.command)
                        .disabled(documents.current?.changed != true)
                        .accessibilityIdentifier("editor-save")
                    Menu {
                        Button("全部保存",systemImage:"square.and.arrow.down.on.square") { save(nil) }
                            .disabled(documents.dirty.isEmpty)
                            .keyboardShortcut("s",modifiers:[.shift,.command])
                        if let current = documents.current {
                            Button("从磁盘重新载入",systemImage:"arrow.clockwise") {
                                if current.changed { prompt = .reload(current.path) }
                                else { perform { try documents.reload(current.path) } }
                            }
                            Button("关闭当前标签页",systemImage:"xmark") { close(current) }
                                .keyboardShortcut("w",modifiers:.command)
                        }
                    } label: { Label("编辑选项",systemImage:"ellipsis.circle") }
                    .accessibilityIdentifier("editor-menu")
                }
            }
        }
        .disabled(saving)
        .overlay {
            if saving { ProgressView("正在保存…").padding().background(.regularMaterial,in:RoundedRectangle(cornerRadius:12)) }
        }
        .interactiveDismissDisabled(saving || !documents.dirty.isEmpty)
        .alert(prompt?.title ?? "",isPresented:Binding(get:{ prompt != nil },set:{ if !$0 { prompt = nil } }),
               presenting:prompt) { item in
            switch item {
            case .error:
                Button("知道了",role:.cancel) {}
            case .reload(let path):
                Button("重新载入",role:.destructive) {
                    perform { try documents.reload(path,discard:true) }
                }
                Button("取消",role:.cancel) {}
            case .close(let path):
                Button("保存并关闭") { save(path,closeAfterSave:true) }
                Button("放弃并关闭",role:.destructive) {
                    perform { try documents.close(path,discard:true) }
                }
                Button("继续编辑",role:.cancel) {}
            case .finish:
                Button("全部保存并退出") { save(nil,closeAfterSave:true) }
                Button("全部放弃并退出",role:.destructive) { dismiss() }
                Button("继续编辑",role:.cancel) {}
            }
        } message: { item in
            switch item {
            case .error(let message): Text(message)
            case .reload(let path): Text("将放弃 \(path) 中未保存的修改。")
            case .close(let path): Text(path)
            case .finish: Text("还有 \(documents.dirty.count) 个文件未保存。")
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        VStack(spacing:0) {
            if let current = documents.current {
                tabBar
                Divider()
                HStack {
                    Text(current.path).lineLimit(1).truncationMode(.middle)
                    BotDeliveryBacklinks(session:session,source:.file(ProjectLayout.projectID(for:documents.root),current.path))
                        .id(current.path)
                    Spacer()
                    Text(current.changed ? "未保存" : "已保存").foregroundStyle(current.changed ? Color.orange : muted)
                }.font(.caption).foregroundStyle(muted).padding(.horizontal,12).padding(.vertical,6)
                let path = current.path
                CodeEditor(path:path,text:Binding(get:{
                    documents.tabs.first { $0.path == path }?.text ?? ""
                },set:{ newValue in
                    documents.edit(path,text:newValue)
                }),projectKey:ProjectLayout.projectID(for: documents.root)).id(path)
            } else {
                ContentUnavailableView {
                    Label("选择文件",systemImage:"doc.text")
                } description: {
                    Text("从文件树打开项目中的文本文件，支持同时编辑多个文件。")
                } actions: {
                    if !treeVisible { Button("打开文件树") { treeVisible = true } }
                }
            }
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
    }

    private var tabBar: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal,showsIndicators:false) {
                HStack(spacing:0) {
                    ForEach(documents.tabs) { tab in
                        let selected = tab.path == documents.selected
                        let sharedName = documents.tabs.contains { $0.filename == tab.filename && $0.path != tab.path }
                        HStack(spacing:0) {
                            Button {
                                perform { try documents.open(tab.path) }
                            } label: {
                                HStack(spacing:7) {
                                    if tab.changed {
                                        Circle().fill(.orange).frame(width:7,height:7)
                                    }
                                    Text(sharedName ? tab.path : tab.filename)
                                        .font(.subheadline.weight(selected ? .semibold : .regular))
                                        .lineLimit(1).truncationMode(.middle).frame(maxWidth:210)
                                        .fixedSize(horizontal:true,vertical:false)
                                }.padding(.leading,12).frame(height:44).contentShape(Rectangle())
                            }
                            .foregroundStyle(selected ? mint : muted)
                            .accessibilityLabel(tab.path + (tab.changed ? "，未保存" : ""))
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .accessibilityIdentifier("editor-tab-" + tab.path)
                            Button { close(tab) } label: {
                                Image(systemName:"xmark").font(.caption).foregroundStyle(muted)
                                    .frame(width:40,height:44).contentShape(Rectangle())
                            }
                            .accessibilityLabel("关闭 " + tab.path)
                            .accessibilityIdentifier("editor-close-" + tab.path)
                        }
                        .buttonStyle(.plain)
                        .background(selected ? surface : Color.clear)
                        .overlay(alignment:.bottom) {
                            if selected { Rectangle().fill(mint).frame(height:2) }
                        }
                        .id(tab.id)
                    }
                }
            }.background(Color.white.opacity(0.025))
            .onChange(of:documents.selected) { _, id in
                if let id { withAnimation { reader.scrollTo(id,anchor:.center) } }
            }
        }
    }

    private func perform(_ action: () throws -> Void) {
        guard !saving else { return }
        do { try action() }
        catch { prompt = .error(error.localizedDescription) }
    }

    private func save(_ path: String?, closeAfterSave: Bool = false) {
        guard !saving else { return }
        let snapshot = documents
        saving = true
        Task {
            defer { saving = false }
            do {
                let saved = try await Task.detached(priority:.userInitiated) {
                    try snapshot.write(path)
                }.value
                documents.acknowledge(saved)
                if closeAfterSave {
                    if let path { try documents.close(path) }
                    else if documents.dirty.isEmpty { dismiss() }
                }
            } catch { prompt = .error(error.localizedDescription) }
        }
    }

    private func close(_ document: EditorDocuments.Document) {
        if document.changed { prompt = .close(document.path) }
        else { perform { try documents.close(document.path) } }
    }

    private func finish() {
        if documents.dirty.isEmpty { dismiss() }
        else { prompt = .finish }
    }
}

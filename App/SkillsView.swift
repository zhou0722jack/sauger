import SwiftUI

@MainActor
struct SkillsView: View {
    let root: URL
    @Environment(\.dismiss) private var dismiss
    @State private var catalog = ProjectSkills.Catalog()
    @State private var editor: ProjectSkillDraft?
    @State private var problem = ""
    @State private var loading = true
    @State private var revision = 0
    @State private var hasOverride = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        edit(.instructions)
                    } label: {
                        Label("项目指令 · AGENTS.md",systemImage:"doc.text")
                    }.accessibilityIdentifier("skills-agents")
                    if hasOverride {
                        Text("存在 AGENTS.override.md。如果内容非空，将优先使用它。可在项目编辑器中打开。")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                } header: { Text(root.lastPathComponent) }
                footer: {
                    Text("根目录指令随提问提供给模型。模型可按文件路径从根目录向下读取各级指令。")
                }
                Section {
                    Button {
                        editor = ProjectSkillDraft(name:"",original:nil)
                    } label: {
                        Label("新建技能",systemImage:"plus.circle")
                    }.accessibilityIdentifier("skills-add")
                    if loading { ProgressView() }
                    if !problem.isEmpty { Text(problem).foregroundStyle(.orange).textSelection(.enabled) }
                    ForEach(catalog.entries) { skill in
                        Button {
                            edit(.skill(skill.id))
                        } label: {
                            VStack(alignment:.leading,spacing:4) {
                                Text(verbatim:"$" + skill.id).font(.body.monospaced())
                                if !skill.summary.isEmpty {
                                    Text(verbatim:skill.summary).font(.subheadline).foregroundStyle(.secondary)
                                }
                            }.frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("skill-" + skill.id)
                    }
                    if catalog.skipped > 0 {
                        Text("已跳过 \(catalog.skipped) 个无效、不可读或超出上限的项目。")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                } header: { Text("项目技能 · \(catalog.entries.count)") }
                footer: {
                    Text("在聊天中输入 $技能ID 引用技能。技能保存在 .agents/skills/<ID>/SKILL.md，最多列出 64 个。模型会看到目录与简介，可按需读取正文。请勿填写密钥或隐私信息。加载技能不会自动执行脚本。")
                }
            }
            .navigationTitle("技能与项目指令")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) {
                    Button("关闭") { dismiss() }.accessibilityIdentifier("skills-close")
                }
                ToolbarItem(placement:.primaryAction) {
                    Button("刷新",systemImage:"arrow.clockwise") { revision += 1 }.disabled(loading)
                }
            }
            .task(id:revision) { await refresh() }
            .sheet(item:$editor,onDismiss:{ revision += 1 }) {
                ProjectSkillEditor(root:root,draft:$0)
            }
        }
    }

    fileprivate static func checked(_ root: URL) throws -> Workspace {
        guard try FileManager.default.attributesOfItem(atPath:root.path)[.type] as? FileAttributeType == .typeDirectory
        else { throw Failure("项目目录已改变，请重新打开") }
        return try Workspace(root)
    }

    private func refresh() async {
        loading = true
        catalog = ProjectSkills.Catalog()
        problem = ""
        defer { loading = false }
        do {
            let ws = try Self.checked(root)
            hasOverride = try FileManager.default.fileExists(atPath:ws.url("AGENTS.override.md").path)
            catalog = try await Task.detached(priority:.userInitiated) { try ProjectSkills.catalog(ws) }.value
        } catch { problem = error.localizedDescription }
    }

    private func edit(_ doc:ProjectSkills.Document) {
        do {
            let original = try ProjectSkills.open(doc,in:Self.checked(root))
            switch doc {
            case .instructions: editor = ProjectSkillDraft(name:nil,original:original)
            case .skill(let id):
                guard original != nil else { throw Failure("技能已被移除，请刷新") }
                editor = ProjectSkillDraft(name:id,original:original)
            }
        } catch { problem = error.localizedDescription }
    }
}

private struct ProjectSkillDraft: Identifiable {
    let id = UUID()
    let name: String?
    let original: String?
}

@MainActor
private struct ProjectSkillEditor: View {
    let root: URL
    let draft: ProjectSkillDraft
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var content: String
    @State private var problem = ""
    @State private var deleting = false
    @State private var discarding = false
    @State private var saving = false

    init(root:URL,draft:ProjectSkillDraft) {
        self.root = root
        self.draft = draft
        _name = State(initialValue:draft.name ?? "")
        _content = State(initialValue:draft.original ?? "")
    }

    private var changed: Bool {
        !content.utf8.elementsEqual((draft.original ?? "").utf8) || name != (draft.name ?? "")
    }
    private var title: String {
        if draft.name == nil { return "AGENTS.md" }
        return draft.original == nil ? "新建技能" : "$" + name
    }
    private var document: ProjectSkills.Document { draft.name == nil ? .instructions : .skill(name) }

    var body: some View {
        NavigationStack {
            VStack(alignment:.leading,spacing:12) {
                if draft.name != nil && draft.original == nil {
                    TextField("技能 ID，例如 review",text:$name)
                        .textFieldStyle(.roundedBorder).accessibilityIdentifier("skill-id")
                    Text("1 至 64 位英文字母、数字、下划线或连字符，以字母或数字开头。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if draft.name != nil {
                    Text("用 Markdown 编写说明。首个一级标题或 YAML 头部的 description 将作为简介。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if !problem.isEmpty { Text(problem).foregroundStyle(.orange).font(.footnote) }
                TextEditor(text:$content)
                    .font(.body.monospaced()).accessibilityIdentifier("skill-body")
                    .overlay(RoundedRectangle(cornerRadius:8).stroke(.secondary.opacity(0.3)))
                HStack {
                    Text("\(content.utf8.count) / \(ProjectSkills.maxBytes) 字节")
                        .font(.caption).foregroundStyle(content.utf8.count > ProjectSkills.maxBytes ? Color.orange : Color.secondary)
                    Spacer()
                    if draft.original != nil {
                        Button("删除文件",role:.destructive) { deleting = true }.accessibilityIdentifier("skill-delete")
                    }
                }
            }
            .padding()
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) {
                    Button("取消") { if changed { discarding = true } else { dismiss() } }
                }
                ToolbarItem(placement:.confirmationAction) {
                    Button("保存") { write(content) }
                        .disabled(!changed || content.utf8.count > ProjectSkills.maxBytes || content.isEmpty)
                        .accessibilityIdentifier("skill-save")
                }
            }
            .disabled(saving)
            .alert("确认删除文件？",isPresented:$deleting) {
                Button("取消",role:.cancel) {}
                Button("删除",role:.destructive) { write(nil) }
            } message: {
                Text((try? document.path) ?? title)
            }
            .alert("放弃未保存的修改？",isPresented:$discarding) {
                Button("继续编辑",role:.cancel) {}
                Button("放弃",role:.destructive) { dismiss() }
            }
        }
        .interactiveDismissDisabled(changed || saving)
    }

    private func write(_ text: String?) {
        guard !saving else { return }
        saving = true
        let doc = document, original = draft.original
        Task {
            defer { saving = false }
            do {
                let ws = try SkillsView.checked(root)
                try await Task.detached(priority:.userInitiated) {
                    try ProjectSkills.save(doc,in:ws,original:original,text:text)
                }.value
                dismiss()
            } catch { problem = error.localizedDescription }
        }
    }
}

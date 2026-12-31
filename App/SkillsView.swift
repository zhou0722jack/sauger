import SwiftUI

@MainActor
struct SkillsView: View {
    let root: URL
    var embedded = false
    @Environment(\.dismiss) private var dismiss
    @State private var catalog = ProjectSkills.Catalog()
    @State private var editor: ProjectSkillDraft?
    @State private var problem = ""
    @State private var loading = true
    @State private var revision = 0
    @State private var hasOverride = false

    var body: some View {
        Group {
            if embedded {
                content
            } else {
                NavigationStack { content }
                    .settingsTheme()
            }
        }
    }

    private var content: some View {
        List {
            Section {
                Button {
                    edit(.instructions)
                } label: {
                    SettingsNavRowContent(
                        icon: "doc.text",
                        title: "项目指令 · AGENTS.md",
                        subtitle: "随每次提问提供给模型的根目录约定",
                        showsChevron: true
                    )
                }
                .accessibilityIdentifier("skills-agents")
                if hasOverride {
                    SettingsNotice(
                        tone: .warning,
                        text: "存在 AGENTS.override.md，内容非空时将优先使用，可在项目编辑器中打开。"
                    )
                }
            } header: {
                Text(ProjectLayout.projectID(for: root))
            } footer: {
                Text("模型可按文件路径从根目录向下读取各级指令。")
            }

            Section {
                Button {
                    editor = ProjectSkillDraft(name: "", original: nil)
                } label: {
                    SettingsNavRowContent(
                        icon: "plus",
                        title: "新建技能",
                        subtitle: "保存在 .agents/skills/<ID>/SKILL.md",
                        accentValue: true,
                        showsChevron: true
                    )
                }
                .accessibilityIdentifier("skills-add")

                if loading {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在读取技能列表…").font(.footnote).foregroundStyle(muted)
                    }
                }
                if !problem.isEmpty {
                    SettingsNotice(tone: .warning, text: problem)
                }
                if !loading && catalog.entries.isEmpty && problem.isEmpty {
                    Text("还没有项目技能，点击上方新建后即可在聊天中用 $技能ID 引用。")
                        .font(.subheadline)
                        .foregroundStyle(muted)
                }
                ForEach(catalog.entries) { skill in
                    if skill.source == .component {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(verbatim: "$" + skill.id)
                                        .font(.body.monospaced())
                                        .foregroundStyle(.primary)
                                    SettingsBadge(text: "组件", tone: .positive)
                                }
                                if !skill.summary.isEmpty {
                                    Text(verbatim: skill.summary)
                                        .font(.caption)
                                        .foregroundStyle(muted)
                                        .lineLimit(2)
                                }
                                Text("来自组件中心（只读挂载，可在组件中心启停或管理）")
                                    .font(.caption2)
                                    .foregroundStyle(muted)
                            }
                            Spacer(minLength: 8)
                        }
                        .padding(.vertical, 2)
                        .accessibilityIdentifier("skill-" + skill.id)
                    } else {
                        Button {
                            edit(.skill(skill.id))
                        } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(verbatim: "$" + skill.id)
                                            .font(.body.monospaced())
                                            .foregroundStyle(.primary)
                                        SettingsBadge(text: "项目", tone: .neutral)
                                    }
                                    if !skill.summary.isEmpty {
                                        Text(verbatim: skill.summary)
                                            .font(.caption)
                                            .foregroundStyle(muted)
                                            .lineLimit(2)
                                    }
                                }
                                Spacer(minLength: 8)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(muted.opacity(0.65))
                                    .accessibilityHidden(true)
                            }
                            .padding(.vertical, 2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("skill-" + skill.id)
                    }
                }
                if catalog.skipped > 0 {
                    SettingsNotice(
                        tone: .warning,
                        text: "已跳过 \(catalog.skipped) 个无效、不可读或超出上限的项目。"
                    )
                }
            } header: {
                Text("项目技能 · \(catalog.entries.count)")
            } footer: {
                Text("在聊天中输入 $技能ID 引用，最多列出 64 个。请勿填写密钥或隐私，加载不会自动执行脚本。")
            }
        }
        .settingsFormSurface()
        .navigationTitle("技能与项目指令")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(embedded)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button { dismiss() } label: {
                    if embedded { SettingsBackButtonLabel(title: "返回") }
                    else { Text("关闭") }
                }
                .accessibilityIdentifier("skills-close")
            }
            ToolbarItem(placement: .primaryAction) {
                Button("刷新", systemImage: "arrow.clockwise") { revision += 1 }
                    .disabled(loading)
            }
        }
        .task(id: revision) { await refresh() }
        .navigationDestination(isPresented: Binding(
            get: { editor != nil },
            set: { if !$0 { editor = nil } }
        )) {
            if let draft = editor {
                ProjectSkillEditor(root: root, draft: draft)
            }
        }
        .onChange(of: editor?.id) { previous, current in
            if previous != nil && current == nil { revision += 1 }
        }
    }

    fileprivate static func checked(_ root: URL) throws -> Workspace {
        guard try FileManager.default.attributesOfItem(atPath: root.path)[.type] as? FileAttributeType == .typeDirectory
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
            hasOverride = try FileManager.default.fileExists(atPath: ws.url("AGENTS.override.md").path)
            catalog = try await Task.detached(priority: .userInitiated) { try ProjectSkills.catalog(ws) }.value
        } catch { problem = error.localizedDescription }
    }

    private func edit(_ doc: ProjectSkills.Document) {
        do {
            let original = try ProjectSkills.open(doc, in: Self.checked(root))
            switch doc {
            case .instructions: editor = ProjectSkillDraft(name: nil, original: original)
            case .skill(let id):
                guard original != nil else { throw Failure("技能已被移除，请刷新") }
                editor = ProjectSkillDraft(name: id, original: original)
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

    init(root: URL, draft: ProjectSkillDraft) {
        self.root = root
        self.draft = draft
        _name = State(initialValue: draft.name ?? "")
        _content = State(initialValue: draft.original ?? "")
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
        VStack(alignment: .leading, spacing: 12) {
            if draft.name != nil && draft.original == nil {
                TextField("技能 ID，例如 review", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("skill-id")
                Text("1 至 64 位英文字母、数字、下划线或连字符，以字母或数字开头。")
                    .font(.footnote)
                    .foregroundStyle(muted)
            }
            if draft.name != nil {
                Text("用 Markdown 编写说明，首个一级标题或 YAML 头部的 description 将作为简介。")
                    .font(.footnote)
                    .foregroundStyle(muted)
            }
            if !problem.isEmpty {
                SettingsNotice(tone: .warning, text: problem)
            }
            TextEditor(text: $content)
                .font(.body.monospaced())
                .accessibilityIdentifier("skill-body")
                .scrollContentBackground(.hidden)
                .padding(8)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(diffDivider, lineWidth: 1))
            HStack {
                Text("\(content.utf8.count) / \(ProjectSkills.maxBytes) 字节")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(content.utf8.count > ProjectSkills.maxBytes ? Color.orange : muted)
                Spacer()
                if draft.original != nil {
                    Button("删除文件", role: .destructive) { deleting = true }
                        .accessibilityIdentifier("skill-delete")
                }
            }
        }
        .padding()
        .background(surface.ignoresSafeArea())
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { if changed { discarding = true } else { dismiss() } }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") { write(content) }
                    .disabled(!changed || content.utf8.count > ProjectSkills.maxBytes || content.isEmpty)
                    .accessibilityIdentifier("skill-save")
            }
        }
        .disabled(saving)
        .alert("确认删除文件？", isPresented: $deleting) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) { write(nil) }
        } message: {
            Text((try? document.path) ?? title)
        }
        .alert("放弃未保存的修改？", isPresented: $discarding) {
            Button("继续编辑", role: .cancel) {}
            Button("放弃", role: .destructive) { dismiss() }
        }
    }

    private func write(_ text: String?) {
        guard !saving else { return }
        saving = true
        let doc = document, original = draft.original
        Task {
            defer { saving = false }
            do {
                let ws = try SkillsView.checked(root)
                try await Task.detached(priority: .userInitiated) {
                    try ProjectSkills.save(doc, in: ws, original: original, text: text)
                }.value
                dismiss()
            } catch { problem = error.localizedDescription }
        }
    }
}

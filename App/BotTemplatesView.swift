import SwiftUI

@MainActor
struct BotTemplatesView: View {
    @ObservedObject var session: Session
    let onSelect: (BotIdentity) -> Void
    var onSelectTemplate: ((BotIdentity, BotTemplates.Template) -> Void)? = nil
    @State private var query = ""
    @State private var issue = ""

    private var results: [BotTemplates.Template] {
        BotTemplates.allTemplates().filter { $0.matches(query) }
    }

    var body: some View {
        let matches = results
        List {
            if !matches.isEmpty {
                Section {
                    Text("展开模板查看职责和示例。选用后可修改名称、头像与模型，点“创建”才会保存。")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            ForEach(BotTemplates.Category.allCases, id:\.rawValue) { category in
                let templates = matches.filter { $0.category == category }
                if !templates.isEmpty {
                    Section {
                        ForEach(templates) { template in
                            row(template)
                        }
                    } header: {
                        Text("\(category.rawValue) · \(templates.count)")
                    }
                }
            }
        }
        .accessibilityIdentifier("bot-template-list")
        .navigationTitle("Bot 模板 · \(matches.count)")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text:$query,prompt:"搜索模板、场景或所需资料")
        .overlay {
            if matches.isEmpty { ContentUnavailableView.search(text:query) }
        }
        .alert("无法使用模板",isPresented:Binding(get:{ !issue.isEmpty },set:{ if !$0 { issue = "" } })) {
            Button("知道了",role:.cancel) {}
        } message: { Text(issue) }
    }

    private func row(_ template: BotTemplates.Template) -> some View {
        DisclosureGroup {
            VStack(alignment:.leading,spacing:12) {
                Text(template.purpose).font(.subheadline)
                VStack(alignment:.leading,spacing:4) {
                    Text("所需资料或权限").font(.caption).foregroundStyle(.secondary)
                    Text(template.needs).font(.subheadline)
                }
                VStack(alignment:.leading,spacing:4) {
                    Text("可以这样问").font(.caption).foregroundStyle(.secondary)
                    Text(template.example).font(.subheadline).textSelection(.enabled)
                }
                if template.isComponentTemplate {
                    let status = BotTemplates.recommendedComponentStatus(for: template)
                    VStack(alignment:.leading,spacing:4) {
                        Text("组件来源").font(.caption).foregroundStyle(.secondary)
                        Text(verbatim: "\(template.sourceComponentID ?? "") · v\(template.sourceComponentVersion ?? "")")
                            .font(.caption.monospaced())
                    }
                    if !template.recommendedComponents.isEmpty {
                        VStack(alignment:.leading,spacing:4) {
                            Text("推荐组件（创建时自动为该 Bot 启用已安装项）").font(.caption).foregroundStyle(.secondary)
                            if !status.installed.isEmpty {
                                Text("已安装：\(status.installed.joined(separator: "、"))")
                                    .font(.caption).foregroundStyle(.green)
                            }
                            if !status.missing.isEmpty {
                                Text("未安装（仅提示，可在组件中心导入）：\(status.missing.joined(separator: "、"))")
                                    .font(.caption).foregroundStyle(.orange)
                            }
                        }
                    }
                }
                Text("创建 Bot 不会连接外部账号、授予写/委派权限或开启自动化。")
                    .font(.caption).foregroundStyle(.secondary)
                Button {
                    do {
                        let bots = try BotStore.shared.bots()
                        let drafted = try template.draft(existing:bots).validated(among:bots)
                        if let onSelectTemplate {
                            onSelectTemplate(drafted, template)
                        } else {
                            onSelect(drafted)
                        }
                    } catch { issue = error.localizedDescription }
                } label: {
                    Label("使用此模板",systemImage:"plus.circle.fill")
                        .frame(maxWidth:.infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(session.busy)
                .accessibilityIdentifier("bot-template-use-" + template.id)
            }.padding(.vertical,8)
        } label: {
            HStack(spacing:12) {
                BotAvatarView(avatar:template.avatar,colorHex:BotAvatar.defaultColorHex,size:34,circular:false)
                VStack(alignment:.leading,spacing:2) {
                    HStack(spacing:6) {
                        Text(template.name).font(.body.weight(.medium))
                        if template.isComponentTemplate {
                            Text("组件")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal,6)
                                .padding(.vertical,2)
                                .background(Color.accentColor.opacity(0.12), in: Capsule())
                        }
                    }
                    Text(template.tagline).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .accessibilityIdentifier("bot-template-" + template.id)
        }
    }
}

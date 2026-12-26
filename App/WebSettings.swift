import SwiftUI

struct WebSettings: View {
    var embedded = false
    @Environment(\.dismiss) private var dismiss
    @State private var provider = WebTools.Provider.selected
    @State private var key = ""
    @State private var hasKey = false
    @State private var status = ""
    @State private var problem = ""
    @State private var remove = false
    @State private var showReadRules = false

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
        Form {
            Section {
                Picker("搜索服务", selection: $provider) {
                    ForEach(WebTools.Provider.allCases, id: \.rawValue) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("web-provider")

                if provider == .brave {
                    HStack(spacing: 8) {
                        SecureField(hasKey ? "留空沿用已存密钥" : "Brave Search API 密钥", text: $key)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .accessibilityIdentifier("web-key")
                        if hasKey && key.isEmpty {
                            SettingsBadge(text: "已存密钥", tone: .positive)
                        }
                    }
                    Link("管理 Brave Search API 密钥", destination: URL(string: "https://api-dashboard.search.brave.com/")!)
                        .font(.subheadline)
                }

                Button {
                    save()
                } label: {
                    Label("保存设置", systemImage: "checkmark.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(white: 0.09))
                .foregroundStyle(.white)
                .accessibilityIdentifier("web-save")

                if !problem.isEmpty {
                    SettingsNotice(tone: .warning, text: problem)
                } else if !status.isEmpty {
                    SettingsNotice(tone: .success, text: status)
                }
            } header: {
                Text("联网搜索")
            } footer: {
                Text(provider == .wiki
                    ? "免密搜索中英文维基百科条目。"
                    : "Brave 提供通用网页搜索，可能按请求计费；密钥保存在本机钥匙串。")
            }

            Section {
                DisclosureGroup("网页读取规则与限制", isExpanded: $showReadRules) {
                    LabeledContent("访问范围", value: "仅公开 HTTPS")
                    LabeledContent("单次上限", value: "1 MiB · 约 1.2 万字符")
                    LabeledContent("隐私保护", value: "不跳转 · 不带登录态 · 不执行脚本")
                }
            } header: {
                Text("读取网页")
            } footer: {
                Text("搜索和网页摘录会自动执行并发送给当前模型，请勿在查询或网址中包含密钥或私密内容。")
            }

            if hasKey {
                Section("密钥管理") {
                    Button("删除 Brave 密钥", systemImage: "trash", role: .destructive) { remove = true }
                }
            }
        }
        .settingsFormSurface()
        .navigationTitle("联网搜索与网页")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(embedded)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button { dismiss() } label: {
                    if embedded { SettingsBackButtonLabel(title: "返回") }
                    else { Text("完成") }
                }
                .accessibilityIdentifier("web-settings-done")
            }
        }
        .onAppear { hasKey = (try? WebSecret.read()) != nil }
        .onChange(of: provider) { _, _ in
            status = ""
            problem = ""
            key = ""
        }
        .alert("删除密钥并改用维基百科？", isPresented: $remove) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                do {
                    try WebSecret.clear()
                    key = ""
                    hasKey = false
                    provider = .wiki
                    provider.save()
                    problem = ""
                    status = "密钥已删除，已切换为维基百科"
                } catch {
                    status = ""
                    problem = error.localizedDescription
                }
            }
        }
    }

    private func save() {
        do {
            if provider == .brave {
                if key.isEmpty { _ = try WebSecret.read() }
                else { try WebSecret.save(key.trimmingCharacters(in: .whitespacesAndNewlines)) }
                hasKey = true
            }
            provider.save()
            key = ""
            problem = ""
            status = "已保存 · \(provider.title)"
        } catch {
            status = ""
            problem = error.localizedDescription
        }
    }
}

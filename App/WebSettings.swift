import SwiftUI

struct WebSettings: View {
    @Environment(\.dismiss) private var dismiss
    @State private var provider = WebTools.Provider.selected
    @State private var key = ""
    @State private var hasKey = false
    @State private var status = ""
    @State private var remove = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("搜索服务",selection:$provider) {
                        ForEach(WebTools.Provider.allCases,id:\.rawValue) { item in
                            Text(item.title).tag(item)
                        }
                    }.pickerStyle(.segmented).accessibilityIdentifier("web-provider")
                    if provider == .brave {
                        SecureField(hasKey ? "留空使用已保存的密钥" : "Brave Search API 密钥",text:$key)
                            .autocorrectionDisabled().textInputAutocapitalization(.never)
                            .accessibilityIdentifier("web-key")
                        Link("管理 Brave Search API 密钥",destination:URL(string:"https://api-dashboard.search.brave.com/")!)
                    }
                    Button("保存设置") {
                        do {
                            if provider == .brave {
                                if key.isEmpty { _ = try WebSecret.read() }
                                else { try WebSecret.save(key.trimmingCharacters(in:.whitespacesAndNewlines)) }
                                hasKey = true
                            }
                            provider.save()
                            key = ""
                            status = "已保存 · \(provider.title)"
                        } catch { status = error.localizedDescription }
                    }.accessibilityIdentifier("web-save")
                    if !status.isEmpty { Text(status).foregroundStyle(.secondary) }
                } header: {
                    Text("联网搜索")
                } footer: {
                    Text(provider == .wiki
                        ? "免密搜索中文或英文维基百科，只覆盖百科条目。"
                        : "Brave 提供通用网页搜索，可能按请求收费。使用独立密钥并存储在本机钥匙串中。")
                }
                Section("读取网页") {
                    Text("每次搜索和读取都需确认，结果会发给当前模型。不要在网址或搜索词中包含密钥、私有源码等敏感内容。")
                    Text("支持直接访问公开 HTTPS 地址，只读取 1 MiB 以内的 UTF-8 文本、网页和 JSON。拒绝重定向，不发送登录信息，不运行页面脚本。每次最多返回约 1.2 万字符。")
                }
                if hasKey {
                    Button("删除 Brave 密钥",role:.destructive) { remove = true }
                }
            }
            .navigationTitle("联网搜索与网页").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) {
                    Button("完成") { dismiss() }.accessibilityIdentifier("web-settings-done")
                }
            }
            .onAppear { hasKey = (try? WebSecret.read()) != nil }
            .onChange(of:provider) { _,_ in status = ""; key = "" }
            .alert("删除密钥并改用维基百科？",isPresented:$remove) {
                Button("取消",role:.cancel) {}
                Button("删除",role:.destructive) {
                    do {
                        try WebSecret.clear()
                        key = ""
                        hasKey = false
                        provider = .wiki
                        provider.save()
                        status = "密钥已删除"
                    } catch { status = error.localizedDescription }
                }
            }
        }
    }
}

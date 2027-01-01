import SwiftUI

/// Only probe known, documented deep links after a user gesture. No app database,
/// private frameworks, user files or arbitrary URLs supplied by a model.
@MainActor final class SkyNativeAccess: ObservableObject {
    private let catalog = [
        "地图":"maps", "音乐":"music", "快捷指令":"shortcuts", "微信":"weixin", "支付宝":"alipays",
        "Chrome":"googlechrome","Google 地图":"comgooglemaps","YouTube":"youtube","Spotify":"spotify",
        "Telegram":"tg","WhatsApp":"whatsapp","Slack":"slack","Teams":"msteams","Notion":"notion",
        "Zoom":"zoomus","Gmail":"googlegmail"
    ]
    @Published private(set) var available: [String]?
    @Published var allowed = Set<String>()
    @Published private(set) var staged = false
    @Published var status = ""
    private var lease = SkyPasteLease()
    private var expiry: Task<Void,Never>?
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    private func link(_ name: String) -> URL? {
        guard let scheme = catalog[name] else { return nil }
        return URL(string:scheme + "://")
    }

    func query() {
        guard UIApplication.shared.applicationState == .active else { return }
        available = catalog.keys.filter { name in
            guard let url = link(name) else { return false }
            return UIApplication.shared.canOpenURL(url)
        }.sorted()
        allowed.formIntersection(available ?? [])
    }

    func launch(_ name: String) async throws {
        guard let match = allowed.first(where:{ $0.lowercased() == name.lowercased() }),
              let url = link(match),
              await UIApplication.shared.open(url) else { throw SkyIssue.launch }
    }

    func stage(_ text: String) {
        revoke()
        guard UIApplication.shared.applicationState == .active, UIApplication.shared.isProtectedDataAvailable,
              SkyPasteLease.eligible(text) else {
            status = SkyPastePermit.viaKeys(text) ? "短英文及数字可以直接输入，无需授权粘贴。" : "请输入不超过 4096 字节的单行文字，不能含控制符或双向格式符。"
            return
        }
        let board = UIPasteboard.general
        let prior = board.changeCount
        board.setItems([["public.utf8-plain-text":text]],options:[.localOnly:true,.expirationDate:Date().addingTimeInterval(90)])
        let revision = board.changeCount
        guard revision != prior, (try? lease.stage(text,revision:revision,now:now)) != nil else {
            status = "系统未确认剪贴板更新，未授权粘贴。"
            return
        }
        staged = true
        status = "已授权一次，90 秒内有效。目标应用可能要求你确认粘贴。"
        expiry?.cancel()
        expiry = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(90)) } catch { return }
            self?.revoke()
        }
    }

    func consume(_ value: String) throws {
        do {
            guard UIApplication.shared.isProtectedDataAvailable else { throw SkyIssue.paste }
            try lease.consume(value,revision:UIPasteboard.general.changeCount,now:now)
            staged = false
            status = "授权已使用。请在目标应用确认是否粘贴成功。"
        } catch { revoke(); throw SkyIssue.paste }
    }

    func didPaste() {
        // Command-V returns before the system paste prompt is answered.
        // Leave time for confirmation; the original system expiry still
        // applies even if iOS suspends this task in the background.
        guard !staged, lease.revision != nil else { return }
        expiry?.cancel()
        expiry = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(15)) } catch { return }
            self?.revoke()
        }
    }

    func revoke() {
        expiry?.cancel()
        expiry = nil
        if lease.revision != nil {
            let active = UIApplication.shared.applicationState == .active
            // Background processes cannot reliably observe another app's
            // clipboard updates. Rely on the local item's OS expiry there.
            if lease.revoke(current:active ? UIPasteboard.general.changeCount : nil) {
                UIPasteboard.general.items = []
            }
        }
        staged = false
        status = ""
    }

    func clear() { revoke(); allowed = []; available = nil }
}

struct SkyNativeAccessView: View {
    @ObservedObject var access: SkyNativeAccess
    @State private var search = ""
    @State private var text = ""

    var body: some View {
        Section("按名称允许启动") {
            Button("检查支持的已安装应用") { access.query() }
            Text("仅本机检查登记的链接。只将勾选的名称提供给模型。系统不提供完整应用清单，其他应用请从主屏选择。")
                .font(.footnote).foregroundStyle(.secondary)
            if let available = access.available {
                TextField("按应用名称筛选",text:$search)
                if available.isEmpty { Text("未检测到可打开的应用。") }
                ForEach(available.filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) },id:\.self) { name in
                    Toggle(name,isOn:Binding(get:{access.allowed.contains(name)},set:{ enabled in
                        if enabled { access.allowed.insert(name) } else { access.allowed.remove(name) }
                    }))
                }
            }
        }
        Section("中文与长文本 · 单次授权") {
            TextField("粘贴内容须与指令原文一致",text:$text,axis:.vertical)
                .lineLimit(2...6).autocorrectionDisabled().textInputAutocapitalization(.never)
                .privacySensitive()
                .onDisappear { text = "" }
                .onReceive(NotificationCenter.default.publisher(for:UIApplication.didEnterBackgroundNotification)) { _ in text = "" }
            Text("\(text.utf8.count) / 4096 字节 · 限单行，短英文和数字可直接输入。")
                .font(.footnote).foregroundStyle(.secondary)
            Text("会覆盖系统剪贴板，仅本机保留最多 90 秒。授权不会上传剪贴板，请在指令中提供完全相同的文字。请确认目标输入框，切勿填写密码或验证码。")
                .font(.footnote).foregroundStyle(.secondary)
            Button("复制到本机并授权一次") { access.stage(text); if access.staged { text = "" } }
                .disabled(!SkyPasteLease.eligible(text))
            if !access.status.isEmpty { Text(access.status).font(.footnote) }
            if access.staged { Button("撤销粘贴授权") { access.revoke() } }
        }
    }
}

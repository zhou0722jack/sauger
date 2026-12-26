import Security
import SwiftUI
import SafariServices
import UIKit

@MainActor
enum GitHubAccount {
    private struct Record: Codable {
        let login: String
        let token: String
        let expiresAt: Date?
    }

    // Keep identity and credential in the same item so switching accounts is atomic.
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "Sauger.GitHub",
         kSecAttrAccount as String: "github.com"]
    }

    private static func read() throws -> Record? {
        var attributes = query
        attributes[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data,
              let record = try? JSONDecoder().decode(Record.self, from: data) else {
            throw Failure("无法读取 GitHub 钥匙串记录 · \(status)")
        }
        if let expiry = record.expiresAt, expiry <= Date() { return nil }
        return record
    }

    static func token() throws -> String {
        guard let record = try read() else { throw Failure("请先登录 GitHub") }
        return record.token
    }

    static func login() throws -> String? { try read()?.login }

    static func signIn(_ candidate: String, expiresAt: Date? = nil) async throws -> String {
        struct User: Decodable { let login: String }
        let token = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        let data = try await GitHubAPI(token: token).request("/user")
        guard let user = try? JSONDecoder().decode(User.self, from: data), !user.login.isEmpty else {
            throw Failure("未能确认 GitHub 用户身份")
        }
        try Task.checkCancellation()
        let attributes: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(Record(login: user.login, token: token, expiresAt:expiresAt)),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure("GitHub 令牌保存失败 · \(status)") }
        return user.login
    }

    static func signOut() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw Failure("GitHub 令牌移除失败 · \(status)")
        }
    }
}

struct GitHubAccountView: View {
    @State private var login: String?
    @State private var candidate = ""
    @State private var problem: String?
    @State private var task: Task<Void,Never>?
    @State private var attempt = UUID()
    @State private var challenge: GitHubDeviceFlow.Challenge?
    @State private var browser = false
    @State private var progress = ""
    @State private var privateRepos = false
    @State private var workflows = false
    @State private var manual = false
    @State private var customID = UserDefaults.standard.string(forKey:"github.oauth.publicClientID") ?? ""

    private var builtInID: String {
        let value = Bundle.main.object(forInfoDictionaryKey:"SaugerGitHubClientID") as? String ?? ""
        return value.hasPrefix("$(") ? "" : value
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 10) {
                    Text("GitHub.com")
                    Spacer(minLength: 8)
                    if let login {
                        Text(verbatim: "@" + login)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(mint)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        SettingsBadge(text: "已登录", tone: .positive)
                    } else {
                        SettingsBadge(text: "未登录", tone: .neutral)
                    }
                }
                if login != nil {
                    Button("退出登录", role: .destructive) {
                        do {
                            try GitHubAccount.signOut()
                            login = nil
                            candidate = ""
                            problem = nil
                        } catch { problem = error.localizedDescription }
                    }
                    .disabled(task != nil)
                }
            } header: {
                Text("账号状态")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("凭据仅保存在本机钥匙串，退出只清除本机记录。")
                    Link("管理已授权的应用", destination: URL(string: "https://github.com/settings/applications")!)
                }
            }
            Section {
                if task != nil {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(progress).font(.footnote).foregroundStyle(muted)
                    }
                    if let challenge {
                        Text(challenge.userCode).font(.title.monospaced().bold()).textSelection(.enabled)
                        Button("复制验证码并打开 GitHub") { present(challenge) }
                        Text("验证码有效至 \(challenge.expiresAt.formatted(date: .omitted, time: .standard))")
                            .font(.caption)
                            .foregroundStyle(muted)
                    }
                    Button("取消登录", role: .cancel) { cancel() }
                } else {
                    if builtInID.isEmpty {
                        TextField("OAuth App Client ID", text: $customID)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Text("此构建未预设 Client ID，请填写开启 Device Flow 的公开 ID，切勿填写密钥或令牌。")
                            .font(.caption)
                            .foregroundStyle(muted)
                    }
                    Button(action: signInWithBrowser) {
                        Label(login == nil ? "使用 GitHub 登录" : "使用 GitHub 切换账号", systemImage: "safari")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 32)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(white: 0.09))
                    .foregroundStyle(.white)
                    .disabled(builtInID.isEmpty && customID.isEmpty)
                    .accessibilityIdentifier("github-web-login")
                    DisclosureGroup("授权范围 · " + (privateRepos ? "含私有仓库" : "公开仓库") + (workflows ? "和工作流" : "")) {
                        Toggle("包含私有仓库", isOn: $privateRepos)
                        Toggle("允许修改工作流文件", isOn: $workflows)
                    }
                }
                if let problem {
                    SettingsNotice(tone: .error, text: problem)
                }
            } header: {
                Text("网页授权")
            } footer: {
                Text("会复制一次性验证码并打开 GitHub 官方授权页。默认申请公开仓库读写权限，已启用的 Agent 可直接执行仓库操作。")
            }
            Section {
                DisclosureGroup("使用个人访问令牌 (PAT)", isExpanded: $manual) {
                    SecureField("个人访问令牌 (PAT)", text: $candidate)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("github-token")
                    Button(login == nil ? "验证并登录" : "验证并更换令牌") {
                        let token = candidate
                        candidate = ""
                        start("正在验证账号…") { try await GitHubAccount.signIn(token) }
                    }
                    .disabled(candidate.isEmpty)
                    Link("在 GitHub 创建细粒度令牌", destination: URL(string: "https://github.com/settings/personal-access-tokens/new")!)
                    Text("仅勾选需要的仓库：推送需 Contents 写入，修改工作流需 Workflows 写入，触发构建需 Actions 写入。")
                        .font(.caption)
                        .foregroundStyle(muted)
                }
                .disabled(task != nil)
            } header: {
                Text("高级登录方式")
            }
        }
        .settingsFormSurface()
        .navigationTitle("GitHub 账号")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            do { login = try GitHubAccount.login() }
            catch { problem = error.localizedDescription }
        }
        .sheet(isPresented:$browser) {
            if let challenge {
                VStack(spacing:0) {
                    HStack {
                        Text(challenge.userCode).font(.headline.monospaced())
                        Spacer()
                        Button("复制验证码") { copyCode(challenge) }
                        Button("返回") { browser = false }
                    }.padding()
                    GitHubAuthorizationPage().ignoresSafeArea(edges:.bottom)
                }
            }
        }
        .onDisappear { cancel() }
    }

    private func copyCode(_ value:GitHubDeviceFlow.Challenge) {
        UIPasteboard.general.setItems([["public.utf8-plain-text":value.userCode]],
            options:[.localOnly:true,.expirationDate:value.expiresAt])
    }

    private func present(_ value:GitHubDeviceFlow.Challenge) {
        copyCode(value)
        browser = true
    }

    private func signInWithBrowser() {
        start("正在获取验证码…") {
            let flow = try GitHubDeviceFlow(clientID:builtInID.isEmpty ? customID : builtInID)
            let value = try await flow.start(privateRepos:privateRepos,workflows:workflows)
            try Task.checkCancellation()
            if builtInID.isEmpty { UserDefaults.standard.set(customID,forKey:"github.oauth.publicClientID") }
            challenge = value
            progress = "正在等待 GitHub 授权…"
            present(value)
            let grant = try await flow.authorize(value)
            try Task.checkCancellation()
            progress = "正在验证账号…"
            return try await GitHubAccount.signIn(grant.token,expiresAt:grant.expiresAt)
        }
    }

    private func start(_ text:String,operation:@escaping @MainActor () async throws -> String) {
        guard task == nil else { return }
        problem = nil
        progress = text
        candidate = ""
        let id = UUID()
        attempt = id
        task = Task { @MainActor in
            defer {
                if id == attempt { task = nil; browser = false; challenge = nil }
            }
            do {
                let account = try await operation()
                if id == attempt { login = account; manual = false }
            } catch is CancellationError { }
            catch { if id == attempt { problem = error.localizedDescription } }
        }
    }

    private func cancel() {
        attempt = UUID()
        task?.cancel()
        task = nil
        browser = false
        challenge = nil
        candidate = ""
    }
}

private struct GitHubAuthorizationPage: UIViewControllerRepresentable {
    func makeUIViewController(context:Context) -> SFSafariViewController {
        SFSafariViewController(url:GitHubDeviceFlow.verificationURL)
    }

    func updateUIViewController(_ controller:SFSafariViewController, context:Context) {}
}

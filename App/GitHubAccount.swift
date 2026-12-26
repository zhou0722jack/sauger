import Security
import SwiftUI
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

/// Coordinates device-flow polling cleanly across external system browser switches.
/// Pauses polling while backgrounded and wakes immediately upon returning to foreground.
@MainActor
private final class GitHubAuthLifecycle: ObservableObject {
    private var isActive = true
    private var activeWaiters = [UUID: CheckedContinuation<Void, Error>]()
    private var sleepWaiters = [UUID: CheckedContinuation<Void, Error>]()
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid

    func setActive(_ active: Bool) {
        let becameActive = !isActive && active
        isActive = active
        if active {
            let waiters = activeWaiters
            activeWaiters.removeAll()
            for waiter in waiters.values { waiter.resume() }
            if becameActive {
                let sleepers = sleepWaiters
                sleepWaiters.removeAll()
                for sleeper in sleepers.values { sleeper.resume() }
            }
        }
    }

    func beginBackgroundGrace() {
        endBackgroundGrace()
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "Sauger.GitHubDeviceAuth") { [weak self] in
            Task { @MainActor in self?.endBackgroundGrace() }
        }
    }

    func endBackgroundGrace() {
        guard backgroundTaskID != .invalid else { return }
        let id = backgroundTaskID
        backgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    func cancelAll() {
        endBackgroundGrace()
        let active = activeWaiters
        activeWaiters.removeAll()
        for waiter in active.values { waiter.resume(throwing: CancellationError()) }
        let sleepers = sleepWaiters
        sleepWaiters.removeAll()
        for sleeper in sleepers.values { sleeper.resume(throwing: CancellationError()) }
    }

    func waitUntilActive() async throws {
        try Task.checkCancellation()
        guard !isActive else { return }
        let token = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if isActive {
                    continuation.resume()
                } else {
                    activeWaiters[token] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor in
                if let waiter = self.activeWaiters.removeValue(forKey: token) {
                    waiter.resume(throwing: CancellationError())
                }
            }
        }
    }

    func sleepOrWakeOnForeground(seconds: Int) async throws {
        try Task.checkCancellation()
        let token = UUID()
        let timer = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(seconds))
                if let waiter = self?.sleepWaiters.removeValue(forKey: token) {
                    waiter.resume()
                }
            } catch {
                if let waiter = self?.sleepWaiters.removeValue(forKey: token) {
                    waiter.resume(throwing: CancellationError())
                }
            }
        }
        defer { timer.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                sleepWaiters[token] = continuation
            }
        } onCancel: {
            timer.cancel()
            Task { @MainActor in
                if let waiter = self.sleepWaiters.removeValue(forKey: token) {
                    waiter.resume(throwing: CancellationError())
                }
            }
        }
    }
}

struct GitHubAccountView: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var lifecycle = GitHubAuthLifecycle()

    @State private var login: String?
    @State private var candidate = ""
    @State private var problem: String?
    @State private var browserLaunchNotice: String?
    @State private var copiedFeedback = false
    @State private var task: Task<Void, Never>?
    @State private var attempt = UUID()
    @State private var challenge: GitHubDeviceFlow.Challenge?
    @State private var progress = ""
    @State private var privateRepos = false
    @State private var workflows = false
    @State private var manual = false
    @State private var customID = UserDefaults.standard.string(forKey: "github.oauth.publicClientID") ?? ""

    private var builtInID: String {
        let value = Bundle.main.object(forInfoDictionaryKey: "SaugerGitHubClientID") as? String ?? ""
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
                            browserLaunchNotice = nil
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
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                Text(challenge.userCode)
                                    .font(.title.monospaced().bold())
                                    .textSelection(.enabled)
                                    .accessibilityIdentifier("github-device-code")
                                Spacer(minLength: 8)
                                if copiedFeedback {
                                    SettingsBadge(text: "已复制", tone: .positive)
                                }
                            }
                            Text("验证码有效至 \(challenge.expiresAt.formatted(date: .omitted, time: .standard))")
                                .font(.caption)
                                .foregroundStyle(muted)
                        }
                        .padding(.vertical, 2)

                        Button {
                            openExternalAuthorization(challenge)
                        } label: {
                            Label("复制验证码并在系统浏览器打开 GitHub", systemImage: "arrow.up.right.square")
                        }
                        .accessibilityIdentifier("github-open-external")

                        Button {
                            copyCode(challenge)
                        } label: {
                            Label("仅复制验证码", systemImage: "doc.on.doc")
                        }
                        .accessibilityIdentifier("github-copy-code")

                        if let browserLaunchNotice {
                            SettingsNotice(tone: .warning, text: browserLaunchNotice)
                        }
                    }
                    Button("取消登录", role: .cancel) { cancel() }
                        .accessibilityIdentifier("github-cancel-login")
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
                Text("会复制一次性验证码并调用系统外部浏览器打开 GitHub 官方授权页（github.com/login/device）。完成授权后返回 Sauger 即可自动继续登录。")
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
            lifecycle.setActive(scenePhase == .active)
            do { login = try GitHubAccount.login() }
            catch { problem = error.localizedDescription }
        }
        .onChange(of: scenePhase) { _, phase in
            lifecycle.setActive(phase == .active)
            if phase != .active, task != nil, challenge != nil {
                lifecycle.beginBackgroundGrace()
            } else if phase == .active {
                lifecycle.endBackgroundGrace()
                if task != nil && challenge != nil {
                    progress = "已返回应用，正在确认 GitHub 授权…"
                }
            }
        }
        .onDisappear { cancel() }
    }

    private func copyCode(_ value: GitHubDeviceFlow.Challenge) {
        UIPasteboard.general.setItems([["public.utf8-plain-text": value.userCode]],
            options: [.localOnly: true, .expirationDate: value.expiresAt])
        copiedFeedback = true
    }

    private func openExternalAuthorization(_ value: GitHubDeviceFlow.Challenge) {
        copyCode(value)
        browserLaunchNotice = nil
        lifecycle.beginBackgroundGrace()
        openURL(GitHubDeviceFlow.verificationURL) { accepted in
            Task { @MainActor in
                if !accepted {
                    lifecycle.endBackgroundGrace()
                    browserLaunchNotice = "无法自动打开系统浏览器，请手动复制上方验证码并在系统浏览器访问 \(GitHubDeviceFlow.verificationURL.absoluteString)。"
                }
            }
        }
    }

    private func signInWithBrowser() {
        start("正在获取验证码…") {
            let flow = try GitHubDeviceFlow(
                clientID: builtInID.isEmpty ? customID : builtInID,
                wait: { seconds in
                    try await lifecycle.sleepOrWakeOnForeground(seconds: seconds)
                },
                waitUntilActive: {
                    try await lifecycle.waitUntilActive()
                }
            )
            let value = try await flow.start(privateRepos: privateRepos, workflows: workflows)
            try Task.checkCancellation()
            if builtInID.isEmpty { UserDefaults.standard.set(customID, forKey: "github.oauth.publicClientID") }
            challenge = value
            progress = "请在系统浏览器中粘贴验证码并完成授权，完成后返回 Sauger…"
            openExternalAuthorization(value)
            let grant = try await flow.authorize(value)
            try Task.checkCancellation()
            progress = "正在验证账号…"
            return try await GitHubAccount.signIn(grant.token, expiresAt: grant.expiresAt)
        }
    }

    private func start(_ text: String, operation: @escaping @MainActor () async throws -> String) {
        guard task == nil else { return }
        problem = nil
        browserLaunchNotice = nil
        copiedFeedback = false
        progress = text
        candidate = ""
        let id = UUID()
        attempt = id
        task = Task { @MainActor in
            defer {
                if id == attempt {
                    task = nil
                    challenge = nil
                    copiedFeedback = false
                    browserLaunchNotice = nil
                    lifecycle.endBackgroundGrace()
                }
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
        challenge = nil
        copiedFeedback = false
        browserLaunchNotice = nil
        candidate = ""
        lifecycle.cancelAll()
    }
}

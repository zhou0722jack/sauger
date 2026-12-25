import Security
import SwiftUI

@MainActor
enum GitHubAccount {
    private struct Record: Codable {
        let login: String
        let token: String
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
        return record
    }

    static func token() throws -> String {
        guard let record = try read() else { throw Failure("请先登录 GitHub") }
        return record.token
    }

    static func login() throws -> String? { try read()?.login }

    static func signIn(_ candidate: String) async throws -> String {
        struct User: Decodable { let login: String }
        let token = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        let data = try await GitHubAPI(token: token).request("/user")
        guard let user = try? JSONDecoder().decode(User.self, from: data), !user.login.isEmpty else {
            throw Failure("未能确认 GitHub 用户身份")
        }
        try Task.checkCancellation()
        let attributes: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(Record(login: user.login, token: token)),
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
    @State private var task: Task<Void, Never>?

    var body: some View {
        Form {
            Section {
                LabeledContent("GitHub.com", value: login.map { "@" + $0 } ?? "未登录")
                if login != nil {
                    Button("退出登录", role: .destructive) {
                        do {
                            try GitHubAccount.signOut()
                            login = nil
                            candidate = ""
                            problem = nil
                        } catch { problem = error.localizedDescription }
                    }
                }
            } footer: {
                Text("令牌单独保存在本机钥匙串中。退出会移除本机保存的令牌，已发出的请求仍可能完成。")
            }
            Section {
                SecureField("个人访问令牌 (PAT)", text: $candidate)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("github-token")
                if task != nil {
                    ProgressView("正在验证账号…")
                } else {
                    Button(login == nil ? "验证并登录" : "验证并更换令牌") {
                        problem = nil
                        let value = candidate
                        candidate = ""
                        task = Task { @MainActor in
                            defer { task = nil }
                            do { login = try await GitHubAccount.signIn(value) }
                            catch is CancellationError { }
                            catch { problem = error.localizedDescription }
                        }
                    }.disabled(candidate.isEmpty)
                }
                if let problem { Text(problem).foregroundStyle(.red) }
            } header: {
                Text("个人访问令牌")
            } footer: {
                Text("登录会向 GitHub 验证身份。可访问哪些仓库取决于令牌权限。")
            }
            Section("建议权限") {
                Link("在 GitHub 创建细粒度令牌", destination: URL(string: "https://github.com/settings/personal-access-tokens/new")!)
                Text("仅选择需要访问的仓库。克隆和拉取私有仓库需要 Contents 读取权限，推送需要写入权限。修改工作流文件还需 Workflows 写入权限。")
                Text("查看构建需要 Actions 读取权限。触发、取消和重新运行构建需要 Actions 写入权限。")
            }
        }
        .disabled(task != nil)
        .navigationTitle("GitHub 账号")
        .onAppear {
            do { login = try GitHubAccount.login() }
            catch { problem = error.localizedDescription }
        }
        .onDisappear {
            task?.cancel()
            candidate = ""
        }
    }
}

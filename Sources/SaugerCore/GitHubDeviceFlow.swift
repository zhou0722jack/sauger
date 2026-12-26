import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Public-client OAuth. Only the short user code and GitHub's fixed URL belong in the UI.
struct GitHubDeviceFlow {
    static let verificationURL = URL(string:"https://github.com/login/device")!
    private static let session = GitHubAPI.makeSession()
    private let clientID: String
    private let request: (URLRequest) async throws -> (Data,Int)
    private let wait: (Int) async throws -> Void
    private let waitUntilActive: (() async throws -> Void)?

    private enum TransportError: Error {
        case disconnected
    }

    struct Challenge {
        let userCode: String
        let expiresAt: Date
        fileprivate let deviceCode: String
        fileprivate let interval: Int
        fileprivate let deadline: ContinuousClock.Instant
    }

    struct Grant {
        let token: String
        let expiresAt: Date?
    }

    private struct Reply: Decodable {
        let device_code, user_code, verification_uri, access_token, token_type, error: String?
        let expires_in, interval: Int?
    }

    init(clientID: String, request: ((URLRequest) async throws -> (Data,Int))? = nil,
         wait: @escaping (Int) async throws -> Void = { try await Task.sleep(for:.seconds($0)) },
         waitUntilActive: (() async throws -> Void)? = nil) throws {
        let value = clientID.trimmingCharacters(in:.whitespacesAndNewlines)
        guard (8...32).contains(value.utf8.count),
              value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            throw Failure("缺少有效的 GitHub OAuth Client ID，请检查应用配置。")
        }
        self.clientID = value
        self.wait = wait
        self.waitUntilActive = waitUntilActive
        self.request = request ?? { req in
            let (data,response) = try await Self.session.data(for:req)
            return (data,(response as? HTTPURLResponse)?.statusCode ?? 0)
        }
    }

    func start(privateRepos: Bool, workflows: Bool) async throws -> Challenge {
        let scope = (privateRepos ? "repo" : "public_repo") + (workflows ? " workflow" : "")
        let reply = try await post("device/code",["scope":scope])
        guard let user = reply.user_code, user.utf8.count == 9, user.dropFirst(4).first == "-",
              user.enumerated().allSatisfy({ i,c in i == 4 || (c.isASCII && (c.isUppercase || c.isNumber)) }),
              let code = reply.device_code, Self.valid(code),
              reply.verification_uri == Self.verificationURL.absoluteString,
              let seconds = reply.expires_in, (1...3600).contains(seconds),
              (1...300).contains(reply.interval ?? 5) else { throw Failure("GitHub 返回的授权信息无效") }
        return Challenge(userCode:user,expiresAt:Date().addingTimeInterval(Double(seconds)),
                         deviceCode:code,interval:reply.interval ?? 5,
                         deadline:ContinuousClock.now.advanced(by:.seconds(seconds)))
    }

    func authorize(_ challenge: Challenge) async throws -> Grant {
        var interval = challenge.interval
        var consecutiveTransportDrops = 0
        while ContinuousClock.now < challenge.deadline {
            try Task.checkCancellation()
            try await wait(interval)
            try Task.checkCancellation()
            if let waitUntilActive {
                try await waitUntilActive()
                try Task.checkCancellation()
            }
            guard ContinuousClock.now < challenge.deadline else { break }
            let reply: Reply
            do {
                reply = try await post("oauth/access_token",[
                    "device_code":challenge.deviceCode,
                    "grant_type":"urn:ietf:params:oauth:grant-type:device_code"
                ], allowTransportRetry: true)
                consecutiveTransportDrops = 0
            } catch TransportError.disconnected {
                consecutiveTransportDrops += 1
                if consecutiveTransportDrops >= 5 {
                    throw Failure("无法连接 GitHub，请检查网络后重试。")
                }
                continue
            }
            switch reply.error {
            case "authorization_pending": continue
            case "slow_down":
                interval = max(interval + 5,min(reply.interval ?? 0,3600))
                continue
            default:
                guard let token = reply.access_token, Self.valid(token),
                      reply.token_type?.lowercased() == "bearer", (reply.expires_in ?? 1) > 0
                else { throw Failure("GitHub 未返回有效的授权，请重新登录。") }
                return Grant(token:token,expiresAt:reply.expires_in.map { Date().addingTimeInterval(Double($0)) })
            }
        }
        throw Failure("验证码已过期，请重新登录。")
    }

    private static func valid(_ value:String) -> Bool {
        (1...4096).contains(value.utf8.count) && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    private func post(_ path:String,_ fields:[String:String], allowTransportRetry: Bool = false) async throws -> Reply {
        try Task.checkCancellation()
        var request = URLRequest(url:URL(string:"https://github.com/login/" + path)!,timeoutInterval:30)
        request.httpMethod = "POST"
        request.setValue("application/json",forHTTPHeaderField:"Accept")
        request.setValue("application/x-www-form-urlencoded",forHTTPHeaderField:"Content-Type")
        request.setValue("Sauger-iOS",forHTTPHeaderField:"User-Agent")
        var body = fields
        body["client_id"] = clientID
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn:"-._~"))
        request.httpBody = Data(try body.sorted { $0.key < $1.key }.map { key,value in
            guard let escaped = value.addingPercentEncoding(withAllowedCharacters:allowed)
            else { throw Failure("GitHub 请求参数无效") }
            return key + "=" + escaped
        }.joined(separator:"&").utf8)
        let data: Data, status: Int
        do { (data,status) = try await self.request(request) }
        catch {
            try Task.checkCancellation()
            if allowTransportRetry { throw TransportError.disconnected }
            throw Failure("无法连接 GitHub，请检查网络后重试。")
        }
        try Task.checkCancellation()
        guard (status == 200 || status == 400 || status == 401 || status == 403 || status == 429),
              data.count <= 65536, let reply = try? JSONDecoder().decode(Reply.self,from:data) else {
            throw Failure("GitHub 网页授权失败，请检查网络和 OAuth 配置。")
        }
        switch reply.error {
        case nil where status == 200: return reply
        case "authorization_pending" where path == "oauth/access_token",
             "slow_down" where path == "oauth/access_token": return reply
        case "expired_token", "incorrect_device_code": throw Failure("验证码已过期或失效，请重新登录。")
        case "access_denied": throw Failure("已取消 GitHub 授权。")
        case "device_flow_disabled": throw Failure("请在 GitHub 的 OAuth App 设置中开启 Device Flow。")
        case "incorrect_client_credentials": throw Failure("GitHub 未识别此应用，请核对 OAuth Client ID。")
        default: throw Failure("GitHub 未接受授权请求，请稍后重试。")
        }
    }
}

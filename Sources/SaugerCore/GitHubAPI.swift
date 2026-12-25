import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private final class GitHubRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct GitHubAPI {
    private let token: String
    private let session: URLSession

    static func makeSession(protocolClasses: [AnyClass]? = nil) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForResource = 90
        if let protocolClasses { config.protocolClasses = protocolClasses }
        return URLSession(configuration: config, delegate: GitHubRedirectPolicy(), delegateQueue: nil)
    }

    private static let shared = makeSession()
    init(token: String, session: URLSession? = nil) {
        self.token = token
        self.session = session ?? Self.shared
    }

    func request(_ path: String, method: String = "GET", body: Data? = nil) async throws -> Data {
        guard path.hasPrefix("/"), !path.hasPrefix("//"), !path.contains("\\"),
              !path.contains("#"), !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let url = URL(string: "https://api.github.com" + path),
              url.scheme == "https", url.host == "api.github.com", url.user == nil, url.password == nil,
              url.port == nil, ["GET", "POST", "PUT", "PATCH", "DELETE"].contains(method) else {
            throw Failure("GitHub 请求地址或方法无效")
        }
        guard !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw Failure("请检查 GitHub 访问令牌")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        request.setValue("Sauger-iOS", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2026-03-10", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        try Task.checkCancellation()
        let result: (Data, URLResponse)
        do {
            result = try await session.data(for: request)
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw Failure("GitHub 连接失败，请检查网络后重试")
        }
        try Task.checkCancellation()
        guard let http = result.1 as? HTTPURLResponse else { throw Failure("GitHub 响应无效") }
        // Do not echo response bodies, signed URLs or request headers into the UI.
        let reason: String
        switch http.statusCode {
        case 200...299: return result.0
        case 300...399: reason = "已阻止重定向，请核对地址"
        case 401: reason = "令牌无效或已过期，请重新登录"
        case 403 where http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0",
             429: reason = "请求过于频繁，请稍后重试"
        case 403: reason = "请检查令牌权限以及组织授权"
        case 404: reason = "资源不存在或当前账号无权访问"
        case 409: reason = "资源状态已改变，请刷新后重试"
        case 422: reason = "请检查分支、工作流和输入参数"
        default: reason = "请求失败"
        }
        throw Failure("GitHub HTTP \(http.statusCode) · \(reason)")
    }
}

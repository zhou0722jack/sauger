import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private final class PublicGET: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession,task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession,task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        #if canImport(FoundationNetworking)
        completionHandler(.cancelAuthenticationChallenge,nil)
        #else
        completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust ?
                              .performDefaultHandling : .cancelAuthenticationChallenge,nil)
        #endif
    }
}

enum ShellFetch {
    static let hosts: Set<String> = ["raw.githubusercontent.com","api.github.com","registry.npmjs.org","pypi.org",
                                     "docs.python.org","developer.apple.com","developer.mozilla.org","www.swift.org"]
    static func request(_ args:[String]) throws -> URLRequest {
        guard let raw = args.last,raw.utf8.count <= 2048,
              args.dropLast().allSatisfy({ $0.hasPrefix("-") && $0.dropFirst().allSatisfy("fsS".contains) }),
              let url = URL(string:raw), url.scheme == "https", let host = url.host,
              hosts.contains(host),url.port == nil,url.user == nil,url.password == nil,
              url.query == nil,url.fragment == nil,raw.hasPrefix("https://"+host+"/"),
              !raw.contains("\\"), !raw.contains("%") else {
            throw Failure("curl 仅支持 -fsS 与静态 HTTPS GET，无参数、认证或重定向。可用域名：" + hosts.sorted().joined(separator:", "))
        }
        var req = URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:15)
        req.httpMethod = "GET"
        req.httpShouldHandleCookies = false
        req.setValue("text/plain, application/json, text/html",forHTTPHeaderField:"Accept")
        return req
    }

    static func get(_ args: [String]) async throws -> CommandOutput {
        let req = try request(args)
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForResource = 20
        let session = URLSession(configuration:config,delegate:PublicGET(),delegateQueue:nil)
        defer { session.invalidateAndCancel() }
        #if canImport(FoundationNetworking)
        let (bytes,response) = try await session.data(for:req)
        #else
        let (bytes,response) = try await session.bytes(for:req)
        #endif
        guard let http = response as? HTTPURLResponse,http.statusCode >= 200,http.statusCode < 300 else {
            return CommandOutput("HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)\n",22)
        }
        guard response.expectedContentLength <= 1048576 else { throw Failure("下载上限 1 MiB") }
        #if canImport(FoundationNetworking)
        guard bytes.count <= 1048576 else { throw Failure("下载上限 1 MiB") }
        let data = bytes
        #else
        var data = Data()
        for try await byte in bytes {
            guard data.count < 1048576 else { throw Failure("下载上限 1 MiB") }
            data.append(byte)
        }
        #endif
        guard let value = String(data:data,encoding:.utf8), !value.contains("\0") else {
            throw Failure("仅支持 UTF-8 文本")
        }
        return CommandOutput(value)
    }
}

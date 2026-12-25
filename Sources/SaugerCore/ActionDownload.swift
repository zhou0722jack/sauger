import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif

enum ActionDownload {
    case artifact(Int, name: String, digest: String?)
    case log(Int)

    var limit: Int {
        switch self {
        case .artifact: return 512 * 1024 * 1024
        case .log: return 8 * 1024 * 1024
        }
    }

    func request(repository: String, token: String) throws -> URLRequest {
        let components = repository.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count == 2, components.allSatisfy({ part in
            !part.isEmpty && part != "." && part != ".." &&
            part.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) ||
                (48...57).contains($0) || [45, 46, 95].contains($0) }
        }) else { throw Failure("GitHub 仓库名无效") }
        let path: String
        switch self {
        case .artifact(let id, _, _) where id > 0: path = "artifacts/\(id)/zip"
        case .log(let id) where id > 0: path = "jobs/\(id)/logs"
        default: throw Failure("下载编号无效")
        }
        guard let url = URL(string: "https://api.github.com/repos/\(repository)/actions/\(path)"),
              !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw Failure("请重新登录 GitHub")
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Sauger", forHTTPHeaderField: "User-Agent")
        return request
    }

    // Only the initial api.github.com request gets credentials. Never reuse
    // Foundation's proposed request, cookies or headers on a signed URL.
    static func redirect(to url: URL) -> URLRequest? {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let host = url.host?.lowercased(),
              [".blob.core.windows.net", ".githubusercontent.com",
               ".actions.github.com"].contains(where: { host.hasSuffix($0) }) else { return nil }
        return URLRequest(url: url)
    }

    func check(status: Int, length: Int64) throws {
        switch status {
        case 200: break
        case 401, 403: throw Failure("请检查 GitHub 登录及 Actions 读取权限")
        case 404, 410: throw Failure("文件不存在、已过期或无访问权限")
        default: throw Failure("GitHub 下载失败（HTTP \(status)）")
        }
        guard length <= Int64(limit) else { throw Failure("下载超过 \(limit >> 20) MiB 限制") }
    }

    // Keep archives intact. Older workflows may wrap an IPA in an outer ZIP.
    func filename(prefix: Data) throws -> String {
        guard case .artifact(let id, let name, _) = self else { return "job.log" }
        guard prefix.starts(with: [80,75,3,4]) || prefix.starts(with: [80,75,5,6]) else {
            throw Failure("产物不是 ZIP 或 IPA 文件")
        }
        let ipa = name.lowercased().hasSuffix(".ipa") &&
            prefix.dropFirst(30).starts(with: "Payload/".utf8)
        var stem = name
        if [".zip", ".ipa"].contains(String(name.suffix(4)).lowercased()) { stem.removeLast(4) }
        let safe = stem.prefix(60).map { c -> String in
            c.isLetter || c.isNumber || "-_.".contains(c) ? String(c) : "_"
        }.joined().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return (safe.isEmpty ? "artifact-\(id)" : safe) + (ipa ? ".ipa" : ".zip")
    }

    func verify(file: URL) throws {
        guard case .artifact(_, _, let digest?) = self else { return }
        #if canImport(CryptoKit)
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        var hash = SHA256()
        while let data = try reader.read(upToCount: 1 << 20), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        let hex = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest.lowercased() == "sha256:" + hex else {
            throw Failure("产物 SHA-256 校验失败，已取消导出")
        }
        #else
        throw Failure("此平台不支持下载校验")
        #endif
    }

    // Caller owns the returned file and its unique temporary directory.
    func fetch(repository: String, token: String) async throws -> URL {
        let request = try request(repository: repository, token: token)
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("Sauger-" + UUID().uuidString)
        let file = directory.appendingPathComponent("download.part")
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: false)
            try Data().write(to: file)
            let transfer = try ActionTransfer(source: self, file: file)
            try await transfer.run(request)
            try Task.checkCancellation()
            try verify(file: file)
            let reader = try FileHandle(forReadingFrom: file)
            defer { try? reader.close() }
            let prefix = try reader.read(upToCount: 64) ?? Data()
            let final = directory.appendingPathComponent(try filename(prefix: prefix))
            try fm.moveItem(at: file, to: final)
            return final
        } catch {
            try? fm.removeItem(at: directory)
            if Task.isCancelled { throw CancellationError() }
            // Network errors can contain the entire signed temporary URL.
            throw (error as? Failure) ?? Failure("下载失败，请检查网络与存储空间")
        }
    }
}

// One instance per transfer. URLSession serializes delegate calls. Stream to
// disk so that unknown content lengths and compressed bodies are also capped.
private final class ActionTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let source: ActionDownload
    private let writer: FileHandle
    private var received = 0
    private var redirected = false
    private var accepted = false
    private var failure: Error?
    private var completion: CheckedContinuation<Void, Error>?
    private let startLock = NSLock()
    private var started = false

    init(source: ActionDownload, file: URL) throws {
        self.source = source
        writer = try FileHandle(forWritingTo: file)
    }

    func run(_ request: URLRequest) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 900
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                startLock.lock()
                defer { startLock.unlock() }
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                completion = continuation
                started = true
                task.resume()
            }
        } onCancel: {
            self.startLock.lock()
            defer { self.startLock.unlock() }
            if self.started { task.cancel() }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard !redirected, response.statusCode == 302, let url = request.url,
              let transfer = ActionDownload.redirect(to: url) else {
            failure = Failure("GitHub 返回了不受支持的下载地址")
            completionHandler(nil)
            return
        }
        redirected = true
        completionHandler(transfer)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        do {
            try source.check(status: (response as? HTTPURLResponse)?.statusCode ?? 0,
                             length: response.expectedContentLength)
            accepted = true
            completionHandler(.allow)
        } catch {
            failure = failure ?? error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard accepted, failure == nil else { return }
        do {
            received += data.count
            try source.check(status: 200, length: Int64(received))
            try writer.write(contentsOf: data)
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        do {
            try writer.close()
            if let failure = failure ?? error { throw failure }
            guard accepted, received > 0 else { throw Failure("GitHub 返回了空文件") }
            completion?.resume()
        } catch {
            completion?.resume(throwing: error)
        }
        completion = nil
    }
}

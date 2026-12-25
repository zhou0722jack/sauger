import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(DeviceShell)
import DeviceShell
#endif

enum Toolchains {
    enum State: Equatable { case missing, available, corrupted }

    enum Pack: String, CaseIterable, Identifiable, Sendable {
        case swift, objc, rust
        var id: String { rawValue }
        var title: String {
            switch self {
            case .swift: return "Swift"
            case .objc: return "Objective-C / Objective-C++"
            case .rust: return "Rust"
            }
        }

        // Pin the same archives as ci/extra-languages.py and Engine/install.go.
        private var package: String {
            switch self {
            case .swift: return "swift-wasm"
            case .objc: return "clang-wasm"
            case .rust: return "wasm-rustc"
            }
        }
        var version: String { self == .objc ? "0.3.0" : "0.1.0" }
        var bytes: Int64 {
            switch self {
            case .swift: return 73_582_969
            case .objc: return 29_217_895
            case .rust: return 113_430_271
            }
        }
        var sha256: String {
            switch self {
            case .swift: return "b1cce23311377901d09df9737b6e0f55293ee44313180b41113bfbf03764a437"
            case .objc: return "a6f2d6b79dd938c52f12b8daa2a08f71494445eba24accdcc2e06d2bd49e0ec3"
            case .rust: return "fd80c81ec74ea3d1393a196c164a874be5471d5f4aaa6d1ac2d54e6702696625"
            }
        }
        var request: URLRequest {
            let url = URL(string:"https://registry.npmjs.org/@live-codes/\(package)/-/\(package)-\(version).tgz")!
            var request = URLRequest(url:url)
            request.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
            return request
        }

        func validate(_ url: URL, response: URLResponse) throws {
            guard response.url == request.url, (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw Failure("下载地址或服务器响应异常")
            }
            let attributes = try FileManager.default.attributesOfItem(atPath:url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.size] as? NSNumber)?.int64Value == bytes else {
                throw Failure("工具链文件大小异常，已停止安装")
            }
            #if canImport(CryptoKit)
            let reader = try FileHandle(forReadingFrom:url)
            defer { try? reader.close() }
            var hash = SHA256()
            while let data = try reader.read(upToCount:1 << 20), !data.isEmpty {
                try Task.checkCancellation()
                hash.update(data:data)
            }
            guard hash.finalize().map({ String(format:"%02x",$0) }).joined() == sha256 else {
                throw Failure("SHA-256 校验失败，已停止安装")
            }
            #else
            throw Failure("当前环境缺少 SHA-256 校验支持")
            #endif
        }
    }

    // A single, persistent location outside Documents and all project snapshots.
    @discardableResult
    static func activate() -> Bool {
        #if SAUGER_WASI
        do {
            let fm = FileManager.default
            let support = try fm.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
            var root = support.appendingPathComponent("SaugerToolchains",isDirectory:true)
            try fm.createDirectory(at:root,withIntermediateDirectories:true)
            guard try fm.attributesOfItem(atPath:root.path)[.type] as? FileAttributeType == .typeDirectory
            else { return false }
            #if os(iOS)
            var settings = URLResourceValues()
            settings.isExcludedFromBackup = true
            try root.setResourceValues(settings)
            #endif
            return sg_toolchain_root(root.path) == 0
        } catch { return false }
        #else
        return false
        #endif
    }

    static func state(for pack: Pack) async throws -> State {
        try manage(pack,"check")
    }

    static func remove(_ pack: Pack) async throws {
        _ = try manage(pack,"remove")
    }

    private static func manage(_ pack: Pack, _ operation: String, _ archive: String = "") throws -> State {
        #if SAUGER_WASI
        switch sg_toolchain_manage(pack.rawValue,operation,archive) {
        case 0: return .missing
        case 1: return .available
        case -2 where operation == "check": return .corrupted
        case -2: throw Failure("离线工具链校验失败，请重新下载")
        case -3: throw Failure("工具链正在使用，请稍后再试")
        case -4: throw Failure("处理工具链失败，请检查可用空间与文件权限")
        default: throw Failure("工具链目录不可用，请重新打开设置")
        }
        #else
        throw Failure("当前构建未包含工具链安装器")
        #endif
    }

    static func install(_ pack: Pack, progress: @escaping @Sendable (Double) -> Void) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 900
        let delegate = PackTransfer(size:pack.bytes,progress:progress)
        let session = URLSession(configuration:config,delegate:delegate,delegateQueue:nil)
        defer { session.invalidateAndCancel() }
        let result = try await delegate.receive(pack.request,session:session)
        defer { try? FileManager.default.removeItem(at:result.0) }
        try Task.checkCancellation()
        progress(1)
        try pack.validate(result.0,response:result.1)
        try Task.checkCancellation()
        _ = try manage(pack,"install",result.0.path)
    }
}

private final class PackTransfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let size: Int64
    private let report: @Sendable (Double) -> Void
    private var lastReport: Int64 = 0
    private var pending: CheckedContinuation<(URL,URLResponse), Error>?
    private var downloaded: (URL, URLResponse)?
    private var issue: Failure?
    private let startLock = NSLock()
    private var started = false

    init(size: Int64, progress: @escaping @Sendable (Double) -> Void) {
        self.size = size
        self.report = progress
    }

    // Completion-handler downloads do not reliably receive progress callbacks.
    // A serial delegate queue owns all state after the task starts.
    func receive(_ request: URLRequest, session: URLSession) async throws -> (URL,URLResponse) {
        let task = session.downloadTask(with:request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                startLock.lock()
                defer { startLock.unlock() }
                if Task.isCancelled {
                    continuation.resume(throwing:CancellationError())
                    return
                }
                pending = continuation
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
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > size || totalBytesExpectedToWrite > size {
            issue = Failure("工具链下载超过预期大小")
            downloadTask.cancel()
        } else if totalBytesWritten - lastReport >= 256 * 1024 {
            lastReport = totalBytesWritten
            report(Double(totalBytesWritten) / Double(size))
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard issue == nil, let response = downloadTask.response else { return }
        let archive = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            try FileManager.default.moveItem(at:location,to:archive)
            downloaded = (archive,response)
        } catch { issue = Failure("无法保存工具链，请检查可用空间") }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { pending = nil }
        if let downloaded, error == nil, issue == nil {
            pending?.resume(returning:downloaded)
        } else {
            if let downloaded { try? FileManager.default.removeItem(at:downloaded.0) }
            if issue == nil && (error as? URLError)?.code == .cancelled {
                pending?.resume(throwing:CancellationError())
            } else {
                pending?.resume(throwing:issue ?? Failure("下载中断，请检查网络后重试"))
            }
        }
    }
}

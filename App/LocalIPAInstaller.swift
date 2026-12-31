import SwiftUI
import Network
import Security
import UniformTypeIdentifiers
import UIKit

/// Separate TLS and developer identities. Only the user can install a system trust anchor.
struct InstallTLS: @unchecked Sendable {
    let options: NWProtocolTLS.Options
    let hosts: [String]
    let leaf: Data

    static func load(url: URL?, password: String, after last: String?) throws -> Self {
        guard let url else {
            guard let config = try LoopbackIdentity.load() else {
                throw Failure("请先生成并信任本机 HTTPS 身份。过期后请移除旧配置并重新生成。")
            }
            guard !config.needsRenewal else {
                throw Failure("当前本机证书仅支持旧 IP 地址或已过期，请在 HTTPS 设置中移除旧配置、重新生成并信任新证书。")
            }
            return try options(for: config.identity(), chain: [], after: last)
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let bytes = try IPAStage.run("读取 HTTPS 身份") { try NativePackage.read(url, limit: 2 << 20) }
        var imported: CFArray?
        let opts = [kSecImportExportPassphrase as String: password]
        var status = SecPKCS12Import(bytes as CFData, opts as CFDictionary, &imported)
        if status == errSecDecode || status == errSecInvalidData {
            var secret = PKCS12CompatTranscoder.generateEphemeralPassphraseBytes()
            defer { PKCS12CompatTranscoder.zeroize(&secret) }
            let temporary = String(decoding: secret, as: UTF8.self)
            var compatible = try PKCS12CompatTranscoder.transcodeToAppleCompatiblePKCS12(
                data: bytes, password: password, outputPassword: temporary)
            defer { PKCS12CompatTranscoder.zeroize(&compatible) }
            imported = nil
            status = SecPKCS12Import(compatible as CFData,
                [kSecImportExportPassphrase as String: temporary] as CFDictionary, &imported)
        }
        guard status == errSecSuccess, let bags = imported as? [[String: Any]], bags.count == 1,
              let raw = bags.first?[kSecImportItemIdentity as String],
              CFGetTypeID(raw as CFTypeRef) == SecIdentityGetTypeID() else {
            throw Failure("请检查本机 HTTPS 身份和密码（OSStatus=\(status)）。")
        }
        let chain = bags.first?[kSecImportItemCertChain as String] as? [SecCertificate] ?? []
        return try options(for: raw as! SecIdentity, chain: chain, after: last)
    }

    private static func options(for identity: SecIdentity, chain: [SecCertificate], after last: String?) throws -> Self {
        var leaf: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &leaf) == errSecSuccess, let leaf else {
            throw Failure("缺少 HTTPS 服务器证书。")
        }
        let candidates = [leaf] + chain.filter { !CFEqual($0, leaf) }
        var hosts = [String]()
        var intermediates = [SecCertificate]()
        var code = 0
        for host in InstallHost.candidates(after: last) {
            let policy = SecPolicyCreateSSL(true, host as CFString)
            var reference: SecTrust?
            guard SecTrustCreateWithCertificates(candidates as CFArray, policy, &reference) == errSecSuccess,
                  let trust = reference else { continue }
            SecTrustSetNetworkFetchAllowed(trust, false)
            var error: CFError?
            guard SecTrustEvaluateWithError(trust, &error),
                  let resolved = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                  resolved.count >= 2, CFEqual(leaf, resolved[0]) else {
                code = error.map { CFErrorGetCode($0) } ?? 0
                continue
            }
            if hosts.isEmpty { intermediates = Array(resolved.dropFirst().dropLast()) }
            hosts.append(host)
        }
        guard !hosts.isEmpty else {
            throw Failure("HTTPS 主机名未通过系统信任检查（SecTrust=\(code)）。请检查证书 DNS SAN、有效期、服务器用途和根证书信任。")
        }
        let handle = intermediates.isEmpty ? sec_identity_create(identity)
            : sec_identity_create_with_certificates(identity, ([leaf] + intermediates) as CFArray)
        guard let tlsIdentity = handle else { throw Failure("HTTPS 身份初始化失败。") }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, tlsIdentity)
        return Self(options: tls, hosts: hosts, leaf: SecCertificateCopyData(leaf) as Data)
    }
}

/// Never follow redirects or allow a changed DNS answer to receive the probe
/// URL via a different trusted TLS server. Keep default hostname/chain checks.
private final class InstallProbeDelegate: NSObject, URLSessionTaskDelegate {
    let leaf: Data?
    init(leaf: Data?) { self.leaf = leaf }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard let leaf, challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust, SecTrustEvaluateWithError(trust, nil),
              let certs = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let first = certs.first,
              SecCertificateCopyData(first) as Data == leaf else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }
}

/// One temporary server for the application, independent of the presenting
/// SwiftUI sheet. No password, package or token goes into observable diagnostics.
@MainActor
final class LocalIPAInstaller: ObservableObject {
    static let shared = LocalIPAInstaller()
    @Published private(set) var status = ""
    @Published private(set) var active = false
    @Published private(set) var diagnostics: [String] = []
    @Published private(set) var recordID: String?
    @Published private(set) var currentMode = InstallMode.local
    @Published private(set) var transferred = 0
    @Published private(set) var total = 0
    private var coverage = InstallCoverage()
    private var manifestCoverage = InstallCoverage()
    private var lastHost: String?
    private let localName = InstallLocalName()
    private var listeners: [NWListener] = []
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var awaitingHeaders = Set<ObjectIdentifier>()
    private var route: LocalInstallRoute?
    private var background: UIBackgroundTaskIdentifier = .invalid
    private var task: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var reminder: Task<Void, Never>?
    private var generation = UUID()
    private var submitted = false
    private var receivedRequest = false

    private func note(_ message: String) {
        diagnostics.append(message)
        if diagnostics.count > 18 { diagnostics.removeFirst() }
    }

    func start(package: LocalInstallPackage, recordID: String, mode: InstallMode, url: URL?, password: String) {
        guard !active else { return }
        if self.recordID != recordID { lastHost = nil }
        self.recordID = recordID
        currentMode = mode
        active = true
        diagnostics = []
        submitted = false
        receivedRequest = false
        coverage = InstallCoverage()
        manifestCoverage = InstallCoverage()
        transferred = 0
        total = package.bytes.count
        status = mode == .local ? "正在检查 HTTPS 身份和回环解析…" : "正在准备本机 IPA 下载…"
        let id = generation
        let previous = lastHost
        task = Task { [self] in
            do {
                let tls: InstallTLS?
                let host: String
                let addresses: Set<String>
                switch mode {
                case .local:
                    let result = try await Task.detached(priority: .userInitiated) {
                        try InstallTLS.load(url: url, password: password, after: previous)
                    }.value
                    guard generation == id, !Task.isCancelled else { return }
                    tls = result
                    var hosts = result.hosts
                    if hosts.contains(InstallHost.localName), !localName.register() {
                        hosts.removeAll { $0 == InstallHost.localName }
                    }
                    (host, addresses) = try await InstallResolver.choose(hosts)
                case .oneTap:
                    tls = nil
                    host = "127.0.0.1"
                    addresses = [host]
                }
                guard generation == id, !Task.isCancelled else { return }
                if host != InstallHost.localName { localName.stop() }
                if mode == .local {
                    lastHost = host
                    note("证书与 DNS 通过 · \(host) · \(addresses.count) 个回环地址")
                } else { note("一键安装 · 本机仅提供 IPA · 外部清单由系统请求") }
                let endpoints: [NWEndpoint.Host] = addresses.sorted().map {
                    $0 == "::1" ? .ipv6(.loopback) : .ipv4(.loopback)
                }
                for endpoint in endpoints {
                    let parameters = NWParameters(tls: tls?.options, tcp: NWProtocolTCP.Options())
                    parameters.requiredLocalEndpoint = .hostPort(host: endpoint, port: listeners.first?.port ?? .any)
                    parameters.requiredInterfaceType = .loopback
                    let server = try NWListener(using: parameters)
                    listeners.append(server)
                    server.newConnectionHandler = { [weak self] connection in
                        MainActor.assumeIsolated {
                            guard let self, self.generation == id else { connection.cancel(); return }
                            self.accept(connection)
                        }
                    }
                    server.stateUpdateHandler = { [weak self] state in
                        MainActor.assumeIsolated {
                            guard let self, self.generation == id else { return }
                            if case .failed(let error) = state {
                                self.stop("回环监听失败 · \(Self.reason(error))。请重试。")
                            }
                        }
                    }
                    server.start(queue: .main)
                    for _ in 0..<60 {
                        if case .ready = server.state { break }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    guard case .ready = server.state, server.port != nil else {
                        throw Failure("回环端口启动超时。请检查网络并重试。")
                    }
                }
                try Task.checkCancellation()
                guard let port = listeners.first?.port, listeners.allSatisfy({ $0.port == port }) else {
                    throw Failure("回环端口不一致，请重试。")
                }
                let origin = try LocalInstallRoute(package: package, port: port.rawValue, mode: mode, host: host)
                route = origin
                status = "正在自检本机下载…"
                try await probe(origin, expected: package.bytes.prefix(32), leaf: tls?.leaf)
                if mode == .local {
                    let current = await InstallResolver.resolve(host)
                    guard current == addresses else { throw Failure("DNS 在自检期间发生变化，请重新检查并重试。") }
                }
                guard generation == id, !Task.isCancelled, origin.expires > Date() else { return }
                background = UIApplication.shared.beginBackgroundTask(withName: "Local IPA download") { [weak self] in
                    guard self?.generation == id else { return }
                    self?.stop("系统后台时间已到。请回到前台，检查主屏幕后按需重试。")
                }
                guard UIApplication.shared.applicationState == .active else {
                    throw Failure("请保持 Sauger 在前台并重试。")
                }
                submitted = true
                status = "正在提交安装请求…"
                let accepted = await UIApplication.shared.open(origin.installURL)
                guard generation == id else { return }
                guard accepted else { stop("系统拒绝打开安装链接。请检查设备管理策略与分发类型。"); return }
                note("系统接受安装链接，安装结果未知。")
                if !receivedRequest {
                    status = mode == .oneTap
                        ? "已提交。外部清单下载不可见，正在等待本机 IPA 请求。"
                        : "已提交。正在等待系统请求本机清单。"
                }
                reminder = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(18)) } catch { return }
                    guard let self, self.generation == id, self.transferred == 0 else { return }
                    self.status = self.manifestCoverage.bytes > 0
                        ? "清单已请求，尚未发送 IPA。请查看系统确认提示和签名限制。"
                        : (mode == .oneTap ? "尚无 IPA 下载。请检查外部清单服务、联网与系统提示。"
                           : "未观察到清单下载。请检查 DNS、代理直连或系统限制，可停止后换回环域名重试。")
                }
            } catch {
                guard generation == id else { return }
                let message = (error as? Failure)?.localizedDescription ??
                    (error as? PKCS12TranscodeError)?.localizedDescription ??
                    "安装准备或回环自检失败（code=\((error as NSError).code)）。请检查网络与证书并重试。"
                stop(message)
            }
        }
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(180)) } catch { return }
            guard self?.generation == id else { return }
            self?.stop("三分钟已到，本机服务已停止。请在主屏幕核实结果，必要时重试。")
        }
    }

    private func probe(_ origin: LocalInstallRoute, expected: Data, leaf: Data?) async throws {
        let id = generation
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForResource = 12
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.httpAdditionalHeaders = ["X-Sauger-Probe": origin.probeID]
        let session = URLSession(configuration: config, delegate: InstallProbeDelegate(leaf: leaf), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        if origin.mode == .local {
            let (bytes, response) = try await session.data(from: origin.manifestURL)
            guard (response as? HTTPURLResponse)?.statusCode == 200, bytes == origin.manifest else {
                throw Failure("HTTPS 清单自检内容不符。")
            }
            guard generation == id else { throw CancellationError() }
            note("自检 · HTTPS 清单回读通过")
        }
        var request = URLRequest(url: origin.ipaURL)
        request.setValue("bytes=0-31", forHTTPHeaderField: "Range")
        let (bytes, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 206, bytes == expected else {
            throw Failure("本机 IPA 分段自检失败。")
        }
        guard generation == id else { throw CancellationError() }
        note("自检 · IPA 包头匹配，不计入系统下载")
    }

    private static func reason(_ error: NWError) -> String {
        switch error {
        case .posix(let code): return "errno=\(code.rawValue)"
        case .dns(let code): return "DNS=\(code)"
        case .tls(let code): return "TLS=\(code)"
        default: return "未知网络错误"
        }
    }

    private func accept(_ connection: NWConnection) {
        let loopback: Bool
        switch connection.endpoint {
        case .hostPort(.ipv4(let ip), _): loopback = ip.rawValue == IPv4Address.loopback.rawValue
        case .hostPort(.ipv6(let ip), _): loopback = ip.rawValue == IPv6Address.loopback.rawValue
        default: loopback = false
        }
        guard loopback, connections.count < 12, route != nil else { connection.cancel(); return }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, self.connections[id] != nil else { return }
                switch state {
                case .failed(let error):
                    self.note((self.submitted ? "提交后" : "自检期间") + " · 连接失败 · " + Self.reason(error))
                    self.awaitingHeaders.remove(id)
                    self.connections.removeValue(forKey: id)
                case .cancelled:
                    self.awaitingHeaders.remove(id)
                    self.connections.removeValue(forKey: id)
                default: break
                }
            }
        }
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self, weak connection] in
            guard let self, let connection, self.awaitingHeaders.remove(id) != nil else { return }
            connection.cancel()
        }
        awaitingHeaders.insert(id)
        receive(connection, Data())
    }

    private func receive(_ connection: NWConnection, _ prefix: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384 - prefix.count) {
            [weak self] block, _, complete, error in
            MainActor.assumeIsolated {
                guard let self, let block, !block.isEmpty, error == nil, let route = self.route,
                      self.connections[ObjectIdentifier(connection)] != nil else { connection.cancel(); return }
                let data = prefix + block
                if data.range(of: Data([13,10,13,10])) == nil, data.count < 16_384, !complete {
                    self.receive(connection, data)
                } else if let reply = route.response(to: data), reply.isProbe || self.submitted {
                    self.awaitingHeaders.remove(ObjectIdentifier(connection))
                    if !reply.isProbe {
                        self.receivedRequest = true
                        let action = reply.range.isEmpty ? "HEAD" : "GET"
                        self.note("提交后 · \(action) \(reply.isIPA ? "IPA" : "清单") · \(reply.range.count) B")
                    }
                    self.send(connection, reply, offset: nil)
                } else {
                    self.note((self.submitted ? "提交后" : "自检期间") + " · 拒绝无效请求或过期地址")
                    connection.cancel()
                }
            }
        }
    }

    // Apply backpressure and count only completed sends. Track retries by byte
    // range rather than adding the same transfer to progress twice.
    private func send(_ connection: NWConnection, _ reply: LocalInstallRoute.Response, offset: Int?) {
        guard let route, route.expires > Date() else { connection.cancel(); return }
        let start = offset ?? reply.range.lowerBound
        let end = offset == nil ? start : min(start + 256 * 1024, reply.range.upperBound)
        let last = end == reply.range.upperBound
        connection.send(content: offset == nil ? reply.header : reply.content[start..<end],
                        contentContext: last ? .finalMessage : .defaultMessage, isComplete: true,
                        completion: .contentProcessed { [weak self] error in
            MainActor.assumeIsolated {
                guard let self, self.connections[ObjectIdentifier(connection)] != nil else { connection.cancel(); return }
                if let error {
                    self.note((reply.isProbe ? "自检" : "提交后") + " · 发送中断 · " + Self.reason(error))
                    connection.cancel()
                    return
                }
                if !reply.isProbe, start < end {
                    if reply.isIPA {
                        self.coverage.insert(start..<end)
                        self.transferred = self.coverage.bytes
                        if last { self.note("提交后 · IPA 累计已发送 \(self.transferred)/\(self.total) B") }
                        self.status = self.transferred == self.total
                            ? "IPA 已发送完毕。请在主屏幕确认是否安装成功。"
                            : "正在发送 IPA…"
                    } else {
                        self.manifestCoverage.insert(start..<end)
                        self.note("提交后 · 清单已发送 \(self.manifestCoverage.bytes)/\(reply.content.count) B")
                        if self.transferred == 0 {
                            self.status = self.manifestCoverage.bytes == reply.content.count
                                ? "已发送清单，等待确认和 IPA 下载…" : "正在发送清单…"
                        }
                    }
                }
                if last { connection.cancel() }
                else { self.send(connection, reply, offset: end) }
            }
        })
    }

    func stop(_ reason: String = "本机安装服务已停止。") {
        generation = UUID()
        task?.cancel()
        task = nil
        timeout?.cancel()
        timeout = nil
        reminder?.cancel()
        reminder = nil
        localName.stop()
        listeners.forEach { $0.cancel() }
        listeners.removeAll()
        connections.values.forEach { $0.cancel() }
        connections.removeAll()
        awaitingHeaders.removeAll()
        route = nil
        if background != .invalid {
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
        }
        active = false
        status = reason
        note(reason)
    }
}

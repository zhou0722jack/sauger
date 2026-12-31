import SwiftUI
import Network
import Security
import UniformTypeIdentifiers
import UIKit

/// Separate TLS and developer identities. Only the user can install a system trust anchor.
enum InstallTLS {
    static func load(url: URL?, password: String) throws -> NWProtocolTLS.Options {
        guard let url else {
            guard let config = try LoopbackIdentity.load(), config.expires > Date() else {
                throw Failure("请先生成并信任本机 HTTPS 身份。过期后请移除旧配置并重新生成。")
            }
            return try options(for: config.identity(), chain: [])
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
        return try options(for: raw as! SecIdentity, chain: chain)
    }

    private static func options(for identity: SecIdentity, chain: [SecCertificate]) throws -> NWProtocolTLS.Options {
        var leaf: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &leaf) == errSecSuccess, let leaf else {
            throw Failure("缺少 HTTPS 服务器证书。")
        }
        let candidates = [leaf] + chain.filter { !CFEqual($0, leaf) }
        var reference: SecTrust?
        let policy = SecPolicyCreateSSL(true, "127.0.0.1" as CFString)
        guard SecTrustCreateWithCertificates(candidates as CFArray, policy, &reference) == errSecSuccess,
              let trust = reference else { throw Failure("初始化 HTTPS 信任检查失败。") }
        SecTrustSetNetworkFetchAllowed(trust, false)
        var error: CFError?
        guard SecTrustEvaluateWithError(trust, &error),
              let resolved = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              resolved.count >= 2, CFEqual(leaf, resolved[0]) else {
            throw Failure("HTTPS 身份未通过系统信任检查（SecTrust=\(error.map { CFErrorGetCode($0) } ?? 0)）。请检查 IP SAN 127.0.0.1、服务器用途、有效期和设备的根证书信任设置。")
        }
        let intermediates = Array(resolved.dropFirst().dropLast())
        let handle = intermediates.isEmpty ? sec_identity_create(identity)
            : sec_identity_create_with_certificates(identity, intermediates as CFArray)
        guard let tlsIdentity = handle else { throw Failure("HTTPS 身份初始化失败。") }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, tlsIdentity)
        return tls
    }
}

@MainActor
final class LocalIPAInstaller: ObservableObject {
    @Published private(set) var status = ""
    @Published private(set) var active = false
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var route: LocalInstallRoute?
    private var background: UIBackgroundTaskIdentifier = .invalid
    private var task: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var generation = UUID()

    func start(package: LocalInstallPackage, url: URL?, password: String) {
        guard !active else { return }
        active = true
        status = "正在检查本机 HTTPS 身份…"
        let id = generation
        task = Task { [self] in
            do {
                let tls = try await Task.detached { try InstallTLS.load(url: url, password: password) }.value
                guard generation == id else { return }
                let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
                parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
                parameters.requiredInterfaceType = .loopback
                let server = try NWListener(using: parameters)
                server.newConnectionHandler = { [weak self] connection in
                    MainActor.assumeIsolated {
                        guard let self, self.generation == id else { connection.cancel(); return }
                        self.accept(connection)
                    }
                }
                server.stateUpdateHandler = { [weak self, weak server] state in
                    MainActor.assumeIsolated {
                        guard let self, self.generation == id else { return }
                        switch state {
                        case .ready:
                            guard let port = server?.port else { self.stop("未取得本机端口。"); return }
                            self.probe(package: package, port: port.rawValue, id: id)
                        case .failed, .waiting: self.stop("无法在本机回环接口开启 HTTPS。")
                        default: break
                        }
                    }
                }
                listener = server
                server.start(queue: .main)
            } catch {
                guard generation == id else { return }
                stop((error as? Failure)?.localizedDescription ?? "无法启动本机 HTTPS 服务。")
            }
        }
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(120)) } catch { return }
            self?.stop("本机安装服务已到期，安装结果请在主屏幕确认。")
        }
    }

    private func probe(package: LocalInstallPackage, port: UInt16, id: UUID) {
        guard route == nil else { return }
        status = "正在通过本机 HTTPS 复核清单和 IPA…"
        task = Task { [self] in
            do {
                let origin = try LocalInstallRoute(package: package, port: port)
                route = origin
                let config = URLSessionConfiguration.ephemeral
                config.connectionProxyDictionary = [:]
                config.timeoutIntervalForRequest = 10
                config.urlCache = nil
                let session = URLSession(configuration: config)
                defer { session.invalidateAndCancel() }
                let (manifest, response) = try await session.data(from: origin.manifestURL)
                guard (response as? HTTPURLResponse)?.statusCode == 200, manifest == origin.manifest else {
                    throw Failure("本机清单回读失败。")
                }
                var request = URLRequest(url: origin.ipaURL)
                request.setValue("bytes=0-31", forHTTPHeaderField: "Range")
                let (bytes, check) = try await session.data(for: request)
                guard (check as? HTTPURLResponse)?.statusCode == 206, bytes == package.bytes.prefix(32) else {
                    throw Failure("本机 IPA 分段读取失败。")
                }
                guard generation == id, !Task.isCancelled else { return }
                background = UIApplication.shared.beginBackgroundTask(withName: "Local IPA download") { [weak self] in
                    self?.stop("系统后台时间已到，本机服务已停止。")
                }
                let accepted = await UIApplication.shared.open(origin.installURL)
                guard generation == id else { return }
                if accepted {
                    status = "已交给系统处理，请确认系统提示并在主屏幕检查结果。请保持 Sauger 开启，服务最长运行两分钟。"
                } else { stop("系统未接受安装请求，请检查设备策略与签名类型。") }
            } catch {
                guard generation == id else { return }
                stop("本机 HTTPS 复核失败（code=\((error as NSError).code)）。请检查设备是否信任本机服务器证书。")
            }
        }
    }

    private func accept(_ connection: NWConnection) {
        guard case .hostPort(.ipv4(let address), _) = connection.endpoint,
              address.rawValue == IPv4Address.loopback.rawValue, connections.count < 6, route != nil
        else { connection.cancel(); return }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                switch state {
                case .failed, .cancelled: self?.connections.removeValue(forKey: id)
                default: break
                }
            }
        }
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak connection] in connection?.cancel() }
        receive(connection, Data())
    }

    private func receive(_ connection: NWConnection, _ prefix: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384 - prefix.count) {
            [weak self] block, _, complete, error in
            MainActor.assumeIsolated {
                guard let self, let block, error == nil, let route = self.route,
                      self.connections[ObjectIdentifier(connection)] != nil else { connection.cancel(); return }
                let data = prefix + block
                if data.range(of: Data([13,10,13,10])) == nil, data.count < 16_384, !complete {
                    self.receive(connection, data)
                } else if let reply = route.response(to: data) {
                    connection.send(content: reply.header, completion: .contentProcessed { error in
                        guard error == nil else { connection.cancel(); return }
                        if reply.range.isEmpty {
                            connection.send(content: nil, contentContext: .finalMessage,
                                            isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
                            return
                        }
                        connection.send(content: reply.content[reply.range], contentContext: .finalMessage,
                                        isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
                    })
                } else { connection.cancel() }
            }
        }
    }

    func stop(_ reason: String = "本机安装服务已停止。") {
        generation = UUID()
        task?.cancel()
        task = nil
        timeout?.cancel()
        timeout = nil
        listener?.cancel()
        listener = nil
        connections.values.forEach { $0.cancel() }
        connections.removeAll()
        route = nil
        if background != .invalid {
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
        }
        active = false
        status = reason
    }
}

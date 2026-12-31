import SwiftUI
import Network
import UIKit

/// Bootstrap only. Safari can download one public CA profile for 90 seconds.
/// No IPA, manifest, credentials or project data are accessible here.
@MainActor
private final class ProfileDownload: ObservableObject {
    @Published var message = ""
    private var listener: NWListener?
    private var connections: [NWConnection] = []
    private var timer: Task<Void, Never>?
    private var background: UIBackgroundTaskIdentifier = .invalid

    func stop() {
        listener?.cancel()
        listener = nil
        timer?.cancel()
        timer = nil
        connections.forEach { $0.cancel() }
        connections = []
        if background != .invalid {
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
        }
    }

    func open(_ config: LoopbackIdentity) {
        stop()
        do {
            let data = try LoopbackCertificate.profile(root: config.root, name: config.name)
            let path = "/\(UUID().uuidString)/SaugerLocal.mobileconfig"
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
            parameters.requiredInterfaceType = .loopback
            let server = try NWListener(using: parameters)
            listener = server
            server.newConnectionHandler = { [weak self, weak server] connection in
                MainActor.assumeIsolated {
                    guard let self, let server, self.listener === server, let port = server.port,
                          case .hostPort(.ipv4(let ip), _) = connection.endpoint,
                          ip.rawValue == IPv4Address.loopback.rawValue, self.connections.count < 8 else {
                        connection.cancel()
                        return
                    }
                    self.connections.append(connection)
                    connection.start(queue: .main)
                    self.receive(connection, prefix: Data(), path: path, port: port.rawValue, data: data)
                }
            }
            server.stateUpdateHandler = { [weak self, weak server] state in
                MainActor.assumeIsolated {
                    guard let self, let server, self.listener === server else { return }
                    switch state {
                    case .ready:
                        guard let port = server.port, let url = URL(string: "http://127.0.0.1:\(port.rawValue)" + path)
                        else { self.stop(); return }
                        self.background = UIApplication.shared.beginBackgroundTask { [weak self] in self?.stop() }
                        self.message = "已请求浏览器打开本机公开配置，下载后请到设置安装。"
                        UIApplication.shared.open(url) { [weak self] opened in
                            if !opened { self?.message = "无法打开浏览器，请重试。"; self?.stop() }
                        }
                    case .failed, .waiting:
                        self.message = "本机配置下载服务不可用，请重试。"
                        self.stop()
                    default: break
                    }
                }
            }
            server.start(queue: .main)
            timer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(90)) } catch { return }
                self?.stop()
            }
        } catch { message = "无法生成本机公开配置下载，请重试。" }
    }

    private func receive(_ connection: NWConnection, prefix: Data, path: String, port: UInt16, data: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384 - prefix.count) {
            [weak self] chunk, _, complete, error in
            MainActor.assumeIsolated {
                guard let self, error == nil, let chunk else { connection.cancel(); return }
                let bytes = prefix + chunk
                if bytes.range(of: Data([13,10,13,10])) == nil, bytes.count < 16_384, !complete {
                    self.receive(connection, prefix: bytes, path: path, port: port, data: data)
                    return
                }
                let fields = String(decoding: bytes, as: UTF8.self).components(separatedBy: "\r\n")
                guard fields.first == "GET \(path) HTTP/1.1",
                      fields.map({ $0.lowercased() }).filter({ $0.hasPrefix("host:") }) == ["host: 127.0.0.1:\(port)"]
                else { connection.cancel(); return }
                let header = "HTTP/1.1 200 OK\r\nContent-Type: application/x-apple-aspen-config\r\n" +
                    "Content-Length: \(data.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(header.utf8) + data, contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }
}

struct LocalHTTPSSetup: View {
    @Binding var external: Bool
    @StateObject private var download = ProfileDownload()
    @State private var config: LoopbackIdentity?
    @State private var busy = false
    @State private var loadFailed = false
    @State private var status = ""
    @State private var deleting = false

    var body: some View {
        DisclosureGroup("本机安装 · HTTPS 设置") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("使用已有 HTTPS P12", isOn: $external)
                Text(InstallHost.names.joined(separator: "、")).font(.caption.monospaced()).textSelection(.enabled)
                if external {
                    Text("安装时选择受系统信任的服务器 P12 或 PFX，需含私钥、中间证书及服务器用途，并覆盖上列至少一个主机名。开发者签名证书不能替代服务器证书。")
                } else {
                    Text("无需电脑。为此设备生成独立身份，根私钥签发后即释放，仅本机服务器私钥存入此设备的钥匙串。安装根证书会影响全系统信任，请仅信任自己生成、指纹相符的配置。")
                    if let config {
                        Text("\(config.name) · 服务器证书有效至 \(config.expires.formatted())")
                        Text("根证书 SHA-256\n" + NativeZip.digest(config.root).uppercased())
                            .font(.caption2.monospaced()).textSelection(.enabled)
                        if config.needsRenewal {
                            Text("旧版仅覆盖 IP 或证书已到期。请先在设置中移除上方名称的旧描述文件，然后点下方删除身份并重新生成、安装和信任新证书。原有开发签名不受影响。")
                                .foregroundStyle(.orange)
                        } else {
                            Button("下载本机公开描述文件") { download.open(config) }
                            Text("1. 允许浏览器下载。建议使用 Safari。在「设置 → 已下载描述文件」核对名称、证书指纹与载荷，确认只有这一个根证书，再点安装。")
                            Text("2. 在「设置 → 通用 → 关于本机 → 证书信任设置」为此根证书启用完全信任。返回这里检查后再安装 IPA。")
                            Button("检查证书与主机名信任") {
                                perform {
                                    _ = try InstallTLS.load(url: nil, password: "", after: nil)
                                    return "本机 HTTPS 证书已受信任，安装时还将复测连接。"
                                }
                            }
                        }
                        Text("3. 使用完毕或到期后，先到「设置 → 通用 → VPN 与设备管理」移除此描述文件，再删除本机身份。删除应用不会撤销系统信任。")
                        Button("删除本机 HTTPS 身份", role: .destructive) { deleting = true }
                    } else {
                        Text("服务器证书有效期 30 天。生成操作仅写入本机钥匙串，不会自动安装描述文件或更改系统信任。")
                            .foregroundStyle(.secondary)
                        Button("生成设备专用 HTTPS 身份") {
                            perform {
                                _ = try LoopbackIdentity.create()
                                return "已生成。请下载并核对本机配置。"
                            }
                        }
                        .disabled(busy)
                        .accessibilityIdentifier("local-https-generate")
                    }
                }
                if loadFailed && !external {
                    Button("清理损坏的本机 HTTPS 身份", role: .destructive) { deleting = true }
                }
                if busy { ProgressView() }
                if !download.message.isEmpty { Text(download.message) }
                if !status.isEmpty { Text(status) }
            }
            .font(.footnote)
            .padding(.vertical, 8)
            .disabled(busy)
        }
        .task { perform { "" } }
        .onDisappear { download.stop() }
        .alert("删除本机 HTTPS 身份？", isPresented: $deleting) {
            Button("删除", role: .destructive) {
                download.stop()
                download.message = ""
                perform { try LoopbackIdentity.remove(); return "已删除本机身份。请确认已在设置移除根证书描述文件。" }
            }
            Button("取消", role: .cancel) {}
        } message: { Text("仅删除 Sauger 钥匙串内的 HTTPS 身份，系统根证书仍须在设置中手动移除。") }
    }

    private func perform(_ work: @escaping @Sendable () throws -> String) {
        guard !busy else { return }
        busy = true
        status = ""
        Task {
            defer { busy = false }
            do {
                let result = try await Task.detached { (try work(), try LoopbackIdentity.load()) }.value
                status = result.0
                config = result.1
                loadFailed = false
            } catch {
                loadFailed = config == nil
                status = (error as? Failure)?.localizedDescription ?? "本机 HTTPS 配置无法读取，请解锁设备后重试。"
            }
        }
    }
}

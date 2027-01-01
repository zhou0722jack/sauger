import SwiftUI

#if SAUGER_CELLUSE
import Darwin
@preconcurrency import NetworkExtension

/// Only the settings switch can issue commands. The assistant's lifetime never owns a VPN.
@MainActor private final class SkyLoopbackController: ObservableObject {
    static let shared = SkyLoopbackController()
    @Published private(set) var enabled = false
    @Published private(set) var busy = false
    @Published var failure: String?
    private var manager: NETunnelProviderManager?
    private var generation = UUID()
    private var pending: Task<Void,Never>?

    private enum Issue: String, Error {
        case bundle = "找不到匹配的 Sauger 回环扩展。请检查主应用与扩展标识及签名。"
        case profile = "Sauger 回环配置不唯一或不兼容。请在系统 VPN 设置中检查，未改动配置。"
        case conflict = "检测到其他隧道或无法确认路由空闲。请保留现有回环，或自行断开其他 VPN 后重试。"
        case disabled = "Sauger 配置未被选用。请在系统 VPN 设置中自行选择，应用不会切换其他 VPN。"
        case inactive = "操作已中断。返回设置后请手动重试。"
        case timeout = "系统尚未确认回环状态，请查看系统 VPN 设置。不会自动重试。"
        case disconnected = "系统已断开 Sauger 回环，未返回具体原因。请检查 VPN 设置与扩展签名。"
    }

    private var identifier: String? {
        guard let id = SkyLoopbackProfile.provider(host: Bundle.main.bundleIdentifier),
              let plugins = Bundle.main.builtInPlugInsURL,
              let ext = Bundle(url:plugins.appendingPathComponent("SkyPhoneTunnel.appex")),
              ext.bundleIdentifier == id,
              let registration = ext.infoDictionary?["NSExtension"] as? [String:String],
              registration["NSExtensionPointIdentifier"] == "com.apple.networkextension.packet-tunnel",
              registration["NSExtensionPrincipalClass"] == "SkyPhoneTunnel.PacketTunnelProvider"
        else { return nil }
        return id
    }

    private func read(_ id: String) async throws -> NETunnelProviderManager? {
        let all = try await NETunnelProviderManager.loadAllFromPreferences()
        let ours = all.filter { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == id }
        guard ours.count <= 1 else { throw Issue.profile }
        guard !ours.isEmpty || all.isEmpty else { throw Issue.profile }
        guard let item = ours.first else { return nil }
        guard let config = item.protocolConfiguration as? NETunnelProviderProtocol,
              config.serverAddress == SkyLoopbackProfile.peer,
              SkyLoopbackProfile.matches(config.providerConfiguration),
              !config.includeAllNetworks, !item.isOnDemandEnabled,
              item.onDemandRules?.isEmpty != false else { throw Issue.profile }
        return item
    }

    // Conservative check for active VPN-like interfaces. Never read other apps' preferences.
    private func competingRoute() -> Bool {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return true }
        defer { freeifaddrs(head) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let entry = cursor {
            let item = entry.pointee
            cursor = item.ifa_next
            guard item.ifa_flags & UInt32(IFF_UP) != 0, let address = item.ifa_addr else { continue }
            let name = String(cString:item.ifa_name)
            guard ["utun","ipsec","ppp","tun","tap"].contains(where:name.hasPrefix) else { continue }
            switch Int32(address.pointee.sa_family) {
            case AF_INET: return true
            case AF_INET6:
                let ip = address.withMemoryRebound(to:sockaddr_in6.self,capacity:1) { $0.pointee.sin6_addr }
                // iOS keeps dormant interfaces with link-local IPv6 addresses.
                if withUnsafeBytes(of:ip, { $0[0] != 0xfe || $0[1] & 0xc0 != 0x80 }) { return true }
            default: break
            }
        }
        return false
    }

    private func state(_ item: NETunnelProviderManager?) -> SkyLoopbackProfile.State {
        guard let item else { return .missing }
        switch item.connection.status {
        case .connected, .connecting, .reasserting: return .active
        case .disconnecting: return .changing
        case .disconnected: return item.isEnabled ? .idle : .disabled
        case .invalid: return .disabled
        @unknown default: return .changing
        }
    }

    private func check(_ ticket: UUID) throws {
        guard ticket == generation, !Task.isCancelled, UIApplication.shared.applicationState == .active
        else { throw Issue.inactive }
    }

    func cancelPending() {
        generation = UUID()
        pending?.cancel()
        pending = nil
        busy = false
    }

    func refresh() { perform(.inspect) }
    func userChanged(_ value: Bool) { perform(value ? .start : .stop) }

    private func perform(_ request: SkyLoopbackProfile.Request) {
        guard !busy else { return }
        busy = true
        if request != .inspect { failure = nil }
        let ticket = UUID()
        generation = ticket
        pending = Task {
            var operation = "读取配置"
            defer {
                if ticket == generation {
                    enabled = state(manager) == .active
                    busy = false
                    pending = nil
                }
            }
            do {
                try check(ticket)
                guard let id = identifier else { throw Issue.bundle }
                let saved = try await read(id)
                try check(ticket)
                manager = saved
                let action = SkyLoopbackProfile.decide(request, state:state(saved),
                                                       competingRoute:request == .start && competingRoute())
                switch action {
                case .conflict: throw Issue.conflict
                case .selectInSettings: throw Issue.disabled
                case .none:
                    if request == .start && state(saved) == .changing { throw Issue.conflict }
                    return
                case .disconnect:
                    guard let saved else { throw Issue.profile }
                    operation = "断开回环"
                    saved.connection.stopVPNTunnel()
                case .install, .connect:
                    if action == .install {
                        operation = "保存配置"
                        let item = NETunnelProviderManager()
                        let config = NETunnelProviderProtocol()
                        config.providerBundleIdentifier = id
                        config.serverAddress = SkyLoopbackProfile.peer
                        config.providerConfiguration = SkyLoopbackProfile.values
                        item.protocolConfiguration = config
                        item.localizedDescription = "Sauger 本机回环"
                        item.isOnDemandEnabled = false
                        item.isEnabled = true
                        try await item.saveToPreferences()
                        try check(ticket)
                        operation = "重新读取配置"
                        let reloaded = try await read(id)
                        try check(ticket)
                        manager = reloaded
                    }
                    guard let item = manager, state(item) == .idle else { throw Issue.disabled }
                    guard !competingRoute() else { throw Issue.conflict }
                    operation = "连接回环"
                    try item.connection.startVPNTunnel()
                }
                try await settle(request, ticket:ticket)
            } catch {
                guard ticket == generation, request != .inspect else { return }
                if let issue = error as? Issue { failure = issue.rawValue }
                else {
                    let cause = error as NSError
                    // Do not copy arbitrary NSError payloads (profiles, URLs, or underlying errors).
                    let reason = Self.reason(cause)
                    failure = "\(operation)失败：\(reason)（\(cause.domain) \(cause.code)）。"
                }
            }
        }
    }

    private static func reason(_ error: NSError) -> String {
        let message = (error.localizedFailureReason ?? error.localizedDescription).lowercased()
        if message.contains("entitlement") || message.contains("签名") {
            return "系统报告签名权限问题，请核对主应用和回环扩展的网络扩展权限"
        }
        if message.contains("denied") || message.contains("拒绝") || message.contains("not permitted") {
            return "系统拒绝了请求，请检查 VPN 授权和签名权限"
        }
        if error.domain == NEVPNErrorDomain {
            switch error.code {
            case 1: return "配置无效，请检查扩展标识及签名权限"
            case 2: return Issue.disabled.rawValue
            case 3: return "系统未能连接回环扩展"
            case 4: return "系统配置已变更，请重新打开设置"
            case 5: return "系统无法读写配置，请核对 VPN 授权和签名权限"
            default: break
            }
        }
        if error.domain == NEVPNConnectionErrorDomain {
            switch error.code {
            case 4: return "系统无法应用回环配置"
            case 12: return "回环扩展意外结束"
            case 13: return "系统找不到回环配置"
            case 14: return "扩展不可用，请检查安装和签名"
            default: break
            }
        }
        return "系统未提供可确认的原因，请核对 VPN 授权与主应用、扩展的签名权限"
    }

    private func settle(_ request: SkyLoopbackProfile.Request, ticket: UUID) async throws {
        guard let connection = manager?.connection else { throw Issue.profile }
        for attempt in 0..<60 {
            try await Task.sleep(for:.milliseconds(250))
            try check(ticket)
            switch connection.status {
            case .connected where request == .start: return
            case .disconnected, .invalid:
                if request == .stop { return }
                if attempt >= 3 {
                    let cause: Error? = await withCheckedContinuation { continuation in
                        connection.fetchLastDisconnectError { continuation.resume(returning:$0) }
                    }
                    if let cause { throw cause }
                    throw Issue.disconnected
                }
            default: break
            }
        }
        throw Issue.timeout
    }
}

@MainActor struct SkyLoopbackToggle: View {
    @ObservedObject private var controller = SkyLoopbackController.shared
    @Environment(\.scenePhase) private var phase
    @State private var confirm = false
    var body: some View {
        Toggle(isOn:Binding(get:{ controller.enabled },set:{ on in
            if on { confirm = true } else { controller.userChanged(false) }
        })) {
            HStack {
                Text("本机回环")
                if controller.busy { ProgressView().controlSize(.small) }
            }
        }
        .disabled(controller.busy)
        .accessibilityIdentifier("skyphone-loopback")
        .confirmationDialog("开启 Sauger 本机回环？",isPresented:$confirm,titleVisibility:.visible) {
            Button("手动开启") { controller.userChanged(true) }
            Button("取消",role:.cancel) {}
        } message: {
            Text("仅回送本机 10.7.0.1 的流量。首次添加需系统批准，可能改变系统选用的 VPN。已有外部回环无需开启。停止助手不会断开回环。")
        }
        .alert("本机回环",isPresented:Binding(get:{ controller.failure != nil },
              set:{ if !$0 { controller.failure = nil } }),presenting:controller.failure) { message in
            Button("复制错误") {
                UIPasteboard.general.setItems([["public.utf8-plain-text":message]],
                    options:[.localOnly:true,.expirationDate:Date().addingTimeInterval(120)])
            }
            Button("关闭",role:.cancel) {}
        } message: { Text($0) }
        .onAppear { controller.refresh() }
        .onDisappear { controller.cancelPending() }
        .onChange(of:phase) { _, value in
            if value == .background { confirm = false; controller.cancelPending() }
            if value == .active { controller.refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for:.NEVPNStatusDidChange).receive(on:RunLoop.main)) { _ in
            controller.refresh()
        }
    }
}
#else
struct SkyLoopbackToggle: View {
    var body: some View { EmptyView() }
}
#endif

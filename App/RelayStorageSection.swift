import SwiftUI

@MainActor
struct RelayStorageSection: View {
    @ObservedObject var session: Session
    let selectLegacy: (String) -> Void
    @State private var confirmation: Action?
    @State private var notice = ""

    private enum Action: String, Identifiable {
        case enable = "开启 iCloud 钥匙串同步"
        case clearLocal = "清除本机中转站配置与密钥"
        case clearSync = "清除 iCloud 中转站配置与密钥"
        var id: String { rawValue }
        var detail: String {
            switch self {
            case .enable:
                return "将全部中转站地址、名称、模型、参数和 API Key 交给系统钥匙串同步。按修改时间使用较新的一整份配置，可能替换本机或同步副本，包括删除。请确认各设备时间正确。"
            case .clearLocal:
                return "关闭本机同步并移除本机全部中转站、模型参数和密钥。保留 iCloud 副本、其他设备和本地会话。"
            case .clearSync:
                return "关闭本机同步并保留本机配置。向 iCloud 钥匙串写入清除标记，其他开启同步的设备收到后会移除较旧的配置和密钥。离线设备可能延迟处理。"
            }
        }
    }

    var body: some View {
        Section {
            Text(session.relayStorage.message).font(.footnote)
            if !notice.isEmpty { Text(notice).font(.footnote) }
            ForEach(session.relayStorage.unassigned, id: \.self) { endpoint in
                Button { selectLegacy(endpoint) } label: {
                    VStack(alignment: .leading) {
                        Text("使用已找回的地址和密钥，补选模型")
                        Text(verbatim: endpoint).font(.caption.monospaced())
                    }
                }
            }
            Button("重新读取钥匙串") {
                notice = ""
                session.restoreRelayStorage()
            }.accessibilityIdentifier("relay-vault-refresh")
            Toggle("iCloud 钥匙串同步", isOn: Binding(
                get: { session.relayStorage.sync },
                set: { enabled in
                    if enabled { confirmation = .enable }
                    else { perform(nil) }
                }
            )).accessibilityIdentifier("relay-vault-sync")
            Button(Action.clearLocal.rawValue, role: .destructive) { confirmation = .clearLocal }
                .accessibilityIdentifier("relay-vault-clear-local")
            Button(Action.clearSync.rawValue, role: .destructive) { confirmation = .clearSync }
                .accessibilityIdentifier("relay-vault-clear-sync")
        } header: {
            Text("中转站钥匙串")
        } footer: {
            Text("默认只存本机。重装后仅能恢复系统保留且当前签名可访问的记录。同步需在系统中启用 iCloud 钥匙串，送达时间由系统决定。关闭同步保留两份数据，之后的更改仅影响本机。清除操作不涉及聊天记录、GitHub 或其他服务。")
        }
        .disabled(session.splitSession?.busy == true)
        .alert(confirmation?.rawValue ?? "", isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), presenting: confirmation) { action in
            Button("取消", role: .cancel) {}
            Button(action == .enable ? "开启" : "确认清除", role: action == .enable ? nil : .destructive) {
                perform(action)
            }
        } message: { action in Text(action.detail) }
    }

    private func perform(_ action: Action?) {
        do {
            try session.manageRelayStorage { store in
                switch action {
                case .enable: try store.setSync(true)
                case nil: try store.setSync(false)
                case .clearLocal: try store.clearLocal()
                case .clearSync: try store.clearSync()
                }
            }
            switch action {
            case .clearSync: notice = "已向系统钥匙串写入清除标记，其他设备送达情况未知。"
            case .clearLocal: notice = "已清除本机中转站数据。"
            default: notice = ""
            }
        } catch { notice = error.localizedDescription }
    }
}

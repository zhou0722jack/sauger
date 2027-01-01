import SwiftUI
import AppIntents

@MainActor final class SkyPresentation: ObservableObject {
    static let shared = SkyPresentation()
    @Published var openRequested = false
    weak var active: SkyPhoneSession?
    // Whole-screen capture in a second scene must not include a pairing
    // document or PIN being handled in a different Sauger window.
    private var settings = Set<UUID>()
    var isConfiguring: Bool { !settings.isEmpty }
    func opened(_ ticket: UUID) { settings.insert(ticket) }
    func closed(_ ticket: UUID) { settings.remove(ticket) }

    func activate(_ phone: SkyPhoneSession) {
        if let prior = active, prior !== phone { prior.stop() }
        active = phone
    }
}

struct OpenSkyPhone: AppIntent {
    static var title: LocalizedStringResource = "打开手机助手"
    static var openAppWhenRun: Bool { true }
    @MainActor func perform() async throws -> some IntentResult {
        SkyPresentation.shared.openRequested = true
        return .result()
    }
}

struct StopSkyPhone: AppIntent {
    static var title: LocalizedStringResource = "停止手机助手"
    static var openAppWhenRun: Bool { true }
    @MainActor func perform() async throws -> some IntentResult {
        SkyPresentation.shared.active?.stop()
        return .result()
    }
}

struct PauseSkyPhone: AppIntent {
    static var title: LocalizedStringResource = "暂停手机助手"
    static var openAppWhenRun: Bool { true }
    @MainActor func perform() async throws -> some IntentResult {
        SkyPresentation.shared.active?.pause()
        return .result()
    }
}

struct SkyPhoneShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent:OpenSkyPhone(),phrases:["打开 \(.applicationName) 手机助手"],
                    shortTitle:"打开手机助手",systemImageName:"iphone")
        AppShortcut(intent:StopSkyPhone(),phrases:["停止 \(.applicationName) 手机助手"],
                    shortTitle:"停止手机助手",systemImageName:"stop.circle")
        AppShortcut(intent:PauseSkyPhone(),phrases:["暂停 \(.applicationName) 手机助手"],
                    shortTitle:"暂停手机助手",systemImageName:"pause.circle")
    }
}

/// Keep the form and its importer alive for the entire presentation.
struct SkyPhoneView: View {
    @ObservedObject var phone: SkyPhoneSession
    let onPicking: (Bool) -> Void
    let close: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("模式",selection:Binding(get:{ phone.mode },set:{ phone.choose($0) })) {
                        ForEach(SkyPhoneMode.allCases,id:\.self) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("skyphone-mode")
                    #if !SAUGER_CELLUSE
                    .disabled(true)
                    #endif
                } footer: {
                    #if SAUGER_CELLUSE
                    Text(phone.native ? "共享整屏供模型查看，另行授权触控。本人设备的配对截图只在本机复核。"
                                      : "语音问答与整屏共享，无需配对，不执行触控。")
                    #else
                    Text("仅共享整屏与语音问答。混合操控需要原生版。")
                    #endif
                }
                #if SAUGER_CELLUSE
                if phone.native { SkyNativeControls(device:phone.device,phone:phone,onPicking:onPicking) }
                #endif
                SkyLoopbackToggle()
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.confirmationAction) {
                    Button(action:close) { Image(systemName:"xmark") }
                        .accessibilityLabel("关闭")
                        .accessibilityIdentifier("skyphone-close")
                }
            }
        }
        .tint(mint)
    }
}

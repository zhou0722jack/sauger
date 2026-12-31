import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
struct ToolchainView: View {
    private struct PendingP12Import: Identifiable, Sendable {
        let id = UUID()
        let fileName: String
        let payload: Data
    }

    var focusSigningCertificate: Bool = false
    @Environment(\.dismiss) private var dismiss
    @State private var didFocusSigningSection = false

    // WASI on-demand packs
    @State private var state = [Toolchains.Pack: Toolchains.State]()
    @State private var inspecting = false
    @State private var task: Task<Void, Never>?
    @State private var current: Toolchains.Pack?
    @State private var removal: Toolchains.Pack?
    @State private var progress: Double = 0
    @State private var problem = ""
    @State private var showRequirements = false

    // Native iPhoneOS SDK 26.5 state
    private let sdkManager = NativeSDKManager()
    @State private var sdkState: NativeSDKManager.State = .missing
    @State private var sdkSourceConfig = NativeSDKManager.SourceConfig()
    @State private var sdkTask: Task<Void, Never>?
    @State private var sdkStage: NativeSDKManager.Stage?
    @State private var sdkNotice = ""
    @State private var sdkError = ""
    @State private var sdkFailedLast = false
    @State private var confirmSDKRemove = false
    @State private var showSDKSourceNotes = false

    // Signing certificate (.p12 / .pfx) state
    private let certManager = SigningCertificateManager.makeDefault()
    @State private var certStatus: SigningCertificateStatus = .notConfigured
    @State private var certTask: Task<Void, Never>?
    @State private var certNotice = ""
    @State private var certError = ""
    @State private var certPassword = ""
    @State private var confirmCertRemove = false
    @State private var showCertSecurityNotes = false

    // Provisioning profile (.mobileprovision) state
    private let profileStore = ProvisioningProfileStore.shared
    @State private var profiles: [ProvisioningProfileMetadata] = []
    @State private var profileTask: Task<Void, Never>?
    @State private var profileNotice = ""
    @State private var profileError = ""
    @State private var removingProfile: ProvisioningProfileMetadata?

    // Single password sheet state; file pickers present directly via UIKit UIDocumentPickerViewController
    // so SwiftUI never drops multi-fileImporter or nested-sheet presentations on iOS.
    @State private var pendingP12: PendingP12Import?

    private var busy: Bool { task != nil || sdkTask != nil || certTask != nil || profileTask != nil }

    private static var sdkContentTypes: [UTType] {
        [.folder, .zip, .item]
    }

    private static var pkcs12ContentTypes: [UTType] {
        // Use `.item` so iOS Files / iCloud / WeChat / QQ / Safari downloads
        // never grey out `.p12` / `.pfx` files with generic MIME/UTI metadata;
        // extension and PKCS#12 structure are strictly validated immediately after picking.
        [.item]
    }

    private static var mobileProvisionContentTypes: [UTType] {
        // `.mobileprovision` has no built-in system UTType on iOS; `.item` prevents
        // Files app from greying it out across all file providers.
        [.item]
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { scrollProxy in
                List {
                    nativeSDKSection
                    signingCertificateSection
                        .id("signing-certificate-section")
                    provisioningProfilesSection
                    Section("随应用内置") {
                    HStack(spacing: 10) {
                        SettingsRowIcon(systemName: "checkmark.circle.fill", active: true)
                        Text("Python、JavaScript、C / C++、Go")
                            .font(.subheadline.weight(.medium))
                        Spacer(minLength: 4)
                        SettingsBadge(text: "已内置", tone: .positive)
                    }
                }
                Section {
                    if inspecting {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在检查本机工具链…").font(.footnote).foregroundStyle(muted)
                        }
                    }
                    if !problem.isEmpty {
                        SettingsNotice(tone: .warning, text: problem)
                    }
                    ForEach(Toolchains.Pack.allCases) { pack in
                        row(pack)
                    }
                } header: {
                    Text("WASI 按需安装")
                } footer: {
                    Text("下载自 registry.npmjs.org 并验证 SHA-256，存储在应用私有目录，支持离线运行；移除后保留项目文件。")
                }
                Section {
                    DisclosureGroup("运行环境与内存要求", isExpanded: $showRequirements) {
                        LabeledContent("内存要求", value: "Swift 4400 MiB · OC/Rust 2050 MiB")
                        Text("Swift 与 Objective-C 支持单文件 WASI 编译，Rust 使用 Miri 解释执行，不含 Apple 平台 SDK 或 Cargo。")
                            .font(.caption)
                            .foregroundStyle(muted)
                    }
                } header: {
                    Text("说明")
                }
            }
                .settingsFormSurface()
                .onAppear {
                    if focusSigningCertificate, !didFocusSigningSection {
                        didFocusSigningSection = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            withAnimation(.easeInOut(duration: 0.25)) {
                                scrollProxy.scrollTo("signing-certificate-section", anchor: .top)
                            }
                        }
                    }
                }
            }
            .navigationTitle("开发工具链")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                        .disabled(busy)
                        .accessibilityIdentifier("toolchains-done")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("检查", systemImage: "arrow.clockwise") { Task { await inspect() } }
                        .disabled(inspecting || busy)
                }
            }
            .alert(item: $removal) { pack in
                Alert(
                    title: Text("移除 \(pack.title) 工具链？"),
                    message: Text("再次运行此语言需要重新下载。"),
                    primaryButton: .destructive(Text("移除")) { start(pack, removing: true) },
                    secondaryButton: .cancel(Text("取消"))
                )
            }
            .alert("安全移除 iPhoneOS SDK？", isPresented: $confirmSDKRemove) {
                Button("取消", role: .cancel) {}
                Button("移除", role: .destructive) { removeSDK() }
            } message: {
                Text("将移除 Documents/iPhoneOS.sdk，保留所有项目文件与代码。之后可重新下载或手动导入。")
            }
            .alert("移除已导入的签名证书？", isPresented: $confirmCertRemove) {
                Button("取消", role: .cancel) {}
                Button("移除证书", role: .destructive) { removeSigningCertificate() }
            } message: {
                Text("仅从本机钥匙串移除 Sauger 管理导入的签名身份与元数据，不影响其他系统记录或项目文件。")
            }
            .alert(
                "移除描述文件？",
                isPresented: Binding(get: { removingProfile != nil }, set: { if !$0 { removingProfile = nil } }),
                presenting: removingProfile
            ) { profile in
                Button("取消", role: .cancel) {}
                Button("移除", role: .destructive) { removeProvisioningProfile(profile) }
            } message: { profile in
                Text("将从 Sauger 私有配置中移除「\(profile.name)」，不影响任何项目文件。")
            }
            .sheet(item: $pendingP12) { pending in
                p12PasswordSheet(pending: pending)
            }
            .task {
                loadSDKConfig()
                loadSigningAndRunnerState()
                await inspect()
            }
        }
        .settingsTheme()
        .interactiveDismissDisabled(busy)
    }

    // MARK: - Signing Certificate (P12 / PFX) Section

    private var certBadge: (String, SettingsBadgeTone) {
        switch certStatus {
        case .notConfigured:
            return ("未导入", .neutral)
        case .importedReady:
            return ("本地已就绪", .positive)
        case .importedNeedsAttention(_, let reason):
            return (reason.contains("过期") ? "已过期" : "需检查", reason.contains("过期") ? .danger : .warning)
        case .unavailable:
            return ("暂不可用", .warning)
        }
    }

    private var signingCertificateSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    SettingsRowIcon(systemName: "key.fill", active: certStatus.isIdentityReady)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("签名证书")
                            .font(.headline)
                        Text("通过系统钥匙串安全保存你自己的 .p12 / .pfx 签名身份")
                            .font(.caption)
                            .foregroundStyle(muted)
                    }
                    Spacer(minLength: 4)
                    SettingsBadge(text: certBadge.0, tone: certBadge.1)
                }

                certDetailsView

                if !certNotice.isEmpty {
                    SettingsNotice(tone: .success, text: certNotice)
                }
                if !certError.isEmpty {
                    SettingsNotice(tone: .warning, text: certError)
                }

                if certTask != nil {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在校验并写入本机钥匙串…")
                            .font(.footnote)
                            .foregroundStyle(muted)
                    }
                } else {
                    HStack(spacing: 10) {
                        certImportButton
                        if certStatus.record != nil {
                            certRemoveButton
                        }
                    }
                    .padding(.top, 2)
                }

                DisclosureGroup("安全边界与签名状态说明", isExpanded: $showCertSecurityNotes) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("• 仅使用 Apple Security 框架（SecPKCS12Import）在内存中解析你选择的 .p12 / .pfx，校验私钥配对、有效期与代码签名用途。")
                        Text("• 签名身份通过系统 Keychain 持久化，保护级别为「仅本设备、解锁时可用」（kSecAttrAccessibleWhenUnlockedThisDeviceOnly），不随云备份迁移。")
                        Text("• 绝不保存明文密码，不保留原始 .p12 / .pfx 文件副本，不上传、不记录敏感材料，也不向 AI、终端、工作区或聊天附件暴露私钥或密码。")
                        Text("• 导入证书绝不会自动签名或启动任何应用，也不等同于可在 Sauger 内直接运行新编译的原生二进制。")
                    }
                    .font(.caption)
                    .foregroundStyle(muted)
                    .padding(.top, 4)
                }
            }
            .buttonStyle(.borderless)
            .padding(.vertical, 4)
        } header: {
            Text("签名证书（P12 / PFX）")
        } footer: {
            Text(SigningCertificateStatus.platformBoundaryNote)
        }
    }

    @ViewBuilder
    private var certDetailsView: some View {
        switch certStatus {
        case .notConfigured:
            Text("尚未导入签名证书。点击下方按钮从系统文件选择器导入你自己的 .p12 或 .pfx 文件。")
                .font(.caption)
                .foregroundStyle(muted)

        case .importedReady(let record):
            certMetadataCard(record: record, warningMessage: nil)

        case .importedNeedsAttention(let record, let reason):
            certMetadataCard(record: record, warningMessage: reason)

        case .unavailable(let reason):
            SettingsNotice(tone: .warning, text: reason)
        }
    }

    private func certMetadataCard(record: SigningCertificateRecord, warningMessage: String?) -> some View {
        let days = record.daysRemaining(from: Date())
        let expiryLabel = days >= 0
            ? "\(SigningCertificateRecord.formatDate(record.notAfter))（剩余 \(days) 天）"
            : "\(SigningCertificateRecord.formatDate(record.notAfter))（已过期）"
        return VStack(alignment: .leading, spacing: 5) {
            LabeledContent("证书名称", value: record.commonName)
            LabeledContent("颁发者", value: record.issuerName)
            if let org = record.organization, !org.isEmpty {
                LabeledContent("组织 / 团队", value: org)
            }
            LabeledContent("生效时间", value: SigningCertificateRecord.formatDate(record.notBefore))
            LabeledContent("到期时间", value: expiryLabel)
            LabeledContent("密钥与用途", value: "\(record.keySummary) · \(record.purposeSummary)")
            LabeledContent("证书指纹 (SHA-256)", value: record.shortFingerprint)
            LabeledContent("导入文件", value: record.sourceFileName)
            if let warningMessage {
                SettingsNotice(tone: warningMessage.contains("过期") ? .error : .warning, text: warningMessage)
            } else {
                SettingsNotice(
                    tone: .success,
                    text: "本机钥匙串签名身份已就绪（仅本设备解锁时可用）。导入不会自动签名或运行任何程序。"
                )
            }
        }
        .font(.caption)
        .padding(10)
        .background(surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityIdentifier("signing-cert-details")
    }

    private var certImportButton: some View {
        Button {
            presentCertFilePicker()
        } label: {
            Label(
                certStatus.record == nil ? "导入 P12 / PFX 证书" : "替换签名证书",
                systemImage: "doc.badge.plus"
            )
            .font(.subheadline.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 34)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderedProminent)
        .tint(Color(white: 0.1))
        .foregroundStyle(.white)
        .disabled(busy)
        .accessibilityIdentifier("signing-cert-import")
    }

    private var certRemoveButton: some View {
        Button(role: .destructive) {
            confirmCertRemove = true
        } label: {
            Label("移除证书", systemImage: "trash")
                .font(.subheadline.weight(.medium))
                .frame(maxWidth: .infinity, minHeight: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.bordered)
        .disabled(busy)
        .accessibilityIdentifier("signing-cert-remove")
    }

    private func p12PasswordSheet(pending: PendingP12Import) -> some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("已选文件", value: pending.fileName)
                    SecureField("输入 P12 / PFX 密码（无密码可留空）", text: $certPassword)
                        .textContentType(.password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit { commitPendingCertImport(pending) }
                        .accessibilityIdentifier("signing-cert-password")
                } header: {
                    Text("验证并导入到本机钥匙串")
                } footer: {
                    Text("密码仅临时在内存中使用，验证完成后立即清空，绝不保存明文密码或原始 .p12 文件副本。取消或导入失败会保留原有签名证书。")
                }

                Section {
                    Button {
                        commitPendingCertImport(pending)
                    } label: {
                        HStack {
                            Spacer()
                            Label("验证并导入证书", systemImage: "checkmark.shield.fill")
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                        }
                    }
                    .disabled(certTask != nil)
                    .accessibilityIdentifier("signing-cert-confirm-import")
                }
            }
            .settingsFormSurface()
            .navigationTitle("输入证书密码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { cancelPendingCertImport() }
                        .disabled(certTask != nil)
                        .accessibilityIdentifier("signing-cert-cancel-import")
                }
            }
        }
        .settingsTheme()
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(certTask != nil)
    }

    // MARK: - iPhoneOS SDK 26.5 Section

    private var sdkBadge: (String, SettingsBadgeTone) {
        switch sdkState {
        case .installed(let info):
            if info.compatibility.isCompatible {
                return ("已安装 · \(info.version)", .positive)
            } else if info.compatibility.isIncompatible {
                return ("不兼容 · \(info.version)", .danger)
            } else {
                return ("已安装 · \(info.version)", .warning)
            }
        case .invalid:
            return ("校验异常", .warning)
        case .missing:
            return ("未安装", .neutral)
        }
    }

    private var nativeSDKSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    SettingsRowIcon(
                        systemName: "hammer.fill",
                        active: {
                            if case .installed(let info) = sdkState { return info.compatibility.isCompatible }
                            return false
                        }()
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text("iPhoneOS SDK 26.5")
                            .font(.headline)
                        Text("安装路径：Documents/iPhoneOS.sdk（供 native_build 识别）")
                            .font(.caption)
                            .foregroundStyle(muted)
                    }
                    Spacer(minLength: 4)
                    SettingsBadge(text: sdkBadge.0, tone: sdkBadge.1)
                }

                sdkInstalledDetails

                if !sdkNotice.isEmpty {
                    SettingsNotice(tone: .success, text: sdkNotice)
                }
                if !sdkError.isEmpty {
                    SettingsNotice(tone: .warning, text: sdkError)
                }

                // Active transfer / extraction / validation progress
                if let stage = sdkStage {
                    VStack(alignment: .leading, spacing: 6) {
                        if let fraction = stage.fraction {
                            ProgressView(value: fraction)
                        } else {
                            ProgressView()
                        }
                        HStack {
                            Text(verbatim: stage.label)
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(muted)
                            Spacer()
                            Button("取消") { sdkTask?.cancel() }
                                .font(.footnote.weight(.medium))
                                .accessibilityIdentifier("sdk-cancel")
                        }
                    }
                    .padding(.top, 2)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("下载来源（HTTPS ZIP）")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(muted)
                        TextField("输入获准使用的 HTTPS 地址", text: Binding(
                            get: { sdkSourceConfig.urlString },
                            set: { sdkSourceConfig.editURL($0); persistSDKConfig() }
                        ))
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.subheadline)
                            .padding(.horizontal, 10)
                            .frame(height: 38)
                            .background(surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .accessibilityIdentifier("sdk-source-url")

                        TextField("可选 SHA-256 校验值（64 位十六进制）", text: $sdkSourceConfig.expectedSHA256)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.caption.monospaced())
                            .padding(.horizontal, 10)
                            .frame(height: 36)
                            .background(surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .onChange(of: sdkSourceConfig.expectedSHA256) { _, _ in persistSDKConfig() }
                            .accessibilityIdentifier("sdk-source-sha256")

                        Button("恢复默认来源并清除自定义校验值") {
                            sdkSourceConfig = .init()
                            persistSDKConfig()
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .disabled(busy || sdkSourceConfig == .init())
                        .accessibilityIdentifier("sdk-source-reset")

                        if sdkSourceConfig.isNyxian {
                            Text("Nyxian 第三方来源 · iPhoneOS 26.5 · 约 33.88 MB。非 Apple 官方分发，仅在有权使用时手动下载。校验值留空时，下载将使用预设 SHA-256。")
                                .font(.caption)
                                .foregroundStyle(muted)
                        } else if let host = sdkSourceConfig.displayHost {
                            Text(verbatim: "自定义来源：\(host) · 请确认有权使用。")
                                .font(.caption2)
                                .foregroundStyle(muted)
                        }
                    }

                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) {
                            sdkDownloadButton
                            sdkImportButton
                        }
                        VStack(spacing: 8) {
                            sdkDownloadButton
                            sdkImportButton
                        }
                    }
                    .padding(.top, 2)

                    if case .installed = sdkState {
                        Button("安全移除已安装的 SDK", role: .destructive) {
                            confirmSDKRemove = true
                        }
                        .font(.subheadline)
                        .disabled(busy)
                        .accessibilityIdentifier("sdk-remove")
                    } else if case .invalid = sdkState {
                        Button("安全清理异常 SDK 目录", role: .destructive) {
                            confirmSDKRemove = true
                        }
                        .font(.subheadline)
                        .disabled(busy)
                        .accessibilityIdentifier("sdk-remove")
                    }
                }

                DisclosureGroup("来源许可与 26.5 校验标准", isExpanded: $showSDKSourceNotes) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("• 应用不会自动下载 SDK，所有下载与导入均由你手动触发，应用不捆绑也不上传任何 SDK。")
                        Text("• 默认地址来自 Nyxian 0.11.4（NXBootstrap.m 第 325 行）。更换地址将清除旧校验值。自填校验值也用于手动导入 ZIP，预设值仅用于默认下载。")
                        Text("• 安装校验标准（参照本机已核验官方 26.5 SDK 元数据）：Version=26.5、CanonicalName=iphoneos26.5、arm64 架构、usr/include 与 libSystem.tbd、Swift/SwiftUI arm64/arm64e 接口（兼容 CoreCompiler Swift 6.3.3，拒绝不兼容的 Swift 6.4 接口）。")
                        Text("• 安全防护：仅允许 HTTPS 下载与重定向、单包上限 512 MiB、防 Zip Slip 路径穿越、拒绝逃逸符号链接、CRC32 校验与原子替换，失败时自动回滚保留原有 SDK。")
                    }
                    .font(.caption)
                    .foregroundStyle(muted)
                    .padding(.top, 4)
                }
            }
            .buttonStyle(.borderless)
            .padding(.vertical, 4)
        } header: {
            Text("iOS 原生编译 SDK")
        } footer: {
            Text("仅使用你有权部署的 iPhoneOS 26.5 SDK（详见 Apple Xcode 与 SDK 协议）。安装成功后可在 native_build probe 中看到 Documents/iPhoneOS.sdk=26.5。")
        }
    }

    @ViewBuilder
    private var sdkInstalledDetails: some View {
        switch sdkState {
        case .installed(let info):
            VStack(alignment: .leading, spacing: 5) {
                LabeledContent("已安装版本", value: "\(info.displayName)（\(info.canonicalName)）")
                LabeledContent("Swift / SwiftUI 接口", value: "\(info.swiftInterface) / \(info.swiftUIInterface)")
                LabeledContent("磁盘占用", value: "\(ByteCountFormatter.string(fromByteCount: info.diskBytes, countStyle: .file)) · \(info.fileCount) 项")
                LabeledContent("来源", value: info.sourceLabel)
                if info.matchesVerified265Settings {
                    Text("SDKSettings.json 与已核验的 26.5 官方元数据哈希一致。")
                        .font(.caption2)
                        .foregroundStyle(mint)
                }
                SettingsNotice(
                    tone: info.compatibility.isCompatible ? .success : (info.compatibility.isIncompatible ? .error : .warning),
                    text: info.compatibility.message
                )
            }
            .font(.caption)
            .padding(10)
            .background(surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .accessibilityIdentifier("sdk-installed-details")

        case .invalid(let reason):
            SettingsNotice(tone: .warning, text: "已存在 Documents/iPhoneOS.sdk，但校验未通过：\(reason)")

        case .missing:
            Text("尚未安装 Documents/iPhoneOS.sdk。请确认下载来源，或手动导入本机 ZIP / SDK 文件夹。")
                .font(.caption)
                .foregroundStyle(muted)
        }
    }

    private var sdkDownloadButton: some View {
        Button {
            startSDKDownload()
        } label: {
            Label(
                sdkFailedLast ? "重试下载并安装" : ({
                    if case .installed = sdkState { return "重新下载并替换" }
                    return "下载并安装 26.5"
                }()),
                systemImage: "arrow.down.circle.fill"
            )
            .font(.subheadline.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 34)
        }
        .buttonStyle(.borderedProminent)
        .tint(Color(white: 0.1))
        .foregroundStyle(.white)
        .disabled(busy || sdkSourceConfig.urlString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        .accessibilityIdentifier("sdk-download")
    }

    private var sdkImportButton: some View {
        Button {
            presentSDKFilePicker()
        } label: {
            Label("手动导入", systemImage: "folder.badge.plus")
                .font(.subheadline.weight(.medium))
                .frame(maxWidth: .infinity, minHeight: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.bordered)
        .disabled(busy)
        .accessibilityIdentifier("sdk-import")
    }

    // MARK: - WASI Pack Row

    private func row(_ pack: Toolchains.Pack) -> some View {
        let packState = state[pack]
        let badge: (String, SettingsBadgeTone) = {
            switch packState {
            case .available: return ("已安装", .positive)
            case .corrupted: return ("校验失败", .warning)
            case .missing: return ("未安装", .neutral)
            case nil: return ("检查中", .neutral)
            }
        }()
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(pack.title)
                    .font(.headline)
                    .lineLimit(2)
                SettingsBadge(text: badge.0, tone: badge.1)
                Spacer(minLength: 4)
                if current != pack {
                    if packState == .available {
                        Button("移除", role: .destructive) { removal = pack }
                            .accessibilityIdentifier("toolchain-remove-" + pack.id)
                    } else {
                        Button(packState == .corrupted ? "重新下载" : "下载") { start(pack) }
                            .accessibilityIdentifier("toolchain-install-" + pack.id)
                    }
                }
            }
            .disabled(busy || inspecting || packState == nil)
            if current == pack {
                if progress < 1 {
                    ProgressView(value: progress)
                    HStack {
                        Text(progress.formatted(.percent.precision(.fractionLength(0))))
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(muted)
                        Spacer()
                        Button("取消下载") { task?.cancel() }
                    }
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在处理离线文件…").font(.footnote).foregroundStyle(muted)
                    }
                }
            } else {
                let size = ByteCountFormatter.string(fromByteCount: pack.bytes, countStyle: .file)
                Text("v\(pack.version) · 下载 \(size)")
                    .font(.caption)
                    .foregroundStyle(muted)
            }
        }
        .buttonStyle(.borderless)
        .padding(.vertical, 4)
    }

    // MARK: - Actions

    private func loadSDKConfig() {
        sdkSourceConfig = sdkManager.loadSourceConfig()
    }

    private func persistSDKConfig() {
        sdkManager.saveSourceConfig(sdkSourceConfig)
    }

    private func inspectSDK() async {
        let manager = sdkManager
        let result = await Task.detached(priority: .userInitiated) {
            manager.inspectInstalled()
        }.value
        sdkState = result
    }

    private func startSDKDownload() {
        guard !busy else { return }
        let config = sdkSourceConfig
        persistSDKConfig()
        sdkNotice = ""
        sdkError = ""
        sdkFailedLast = false
        sdkStage = .downloading(received: 0, total: nil)
        let manager = sdkManager
        sdkTask = Task {
            defer { sdkTask = nil; sdkStage = nil }
            do {
                let info = try await manager.downloadAndInstall(
                    config: config,
                    requireVersion: NativeSDKManager.Reference.targetVersion
                ) { stage in
                    Task { @MainActor in
                        if sdkTask != nil { sdkStage = stage }
                    }
                }
                sdkState = .installed(info)
                sdkNotice = "已安装 iPhoneOS \(info.version) SDK 到 Documents/iPhoneOS.sdk（\(info.swiftInterface)）。"
            } catch is CancellationError {
                sdkError = "已取消下载，原有 SDK 未受影响。"
                sdkFailedLast = true
            } catch {
                sdkError = error.localizedDescription
                sdkFailedLast = true
            }
        }
    }

    private func handleSDKImport(_ result: Result<[URL], Error>) {
        guard !busy else { return }
        switch result {
        case .failure(let error):
            sdkError = "无法读取所选文件：\(error.localizedDescription)"
        case .success(let urls):
            guard let picked = urls.first else { return }
            sdkNotice = ""
            sdkError = ""
            sdkFailedLast = false
            sdkStage = .extracting(entries: 0)
            let expectedSHA = sdkSourceConfig.expectedSHA256
            let manager = sdkManager
            sdkTask = Task {
                defer { sdkTask = nil; sdkStage = nil }
                do {
                    let importing = Task.detached(priority: .userInitiated) {
                        let granted = picked.startAccessingSecurityScopedResource()
                        defer { if granted { picked.stopAccessingSecurityScopedResource() } }
                        return try manager.importLocal(
                            from: picked,
                            expectedSHA256: expectedSHA,
                            requireVersion: NativeSDKManager.Reference.targetVersion
                        ) { stage in
                            Task { @MainActor in
                                if sdkTask != nil { sdkStage = stage }
                            }
                        }
                    }
                    let info = try await withTaskCancellationHandler {
                        try await importing.value
                    } onCancel: { importing.cancel() }
                    sdkState = .installed(info)
                    sdkNotice = "已导入并安装 iPhoneOS \(info.version) SDK 到 Documents/iPhoneOS.sdk。"
                } catch is CancellationError {
                    sdkError = "已取消导入，原有 SDK 未受影响。"
                } catch {
                    sdkError = error.localizedDescription
                }
            }
        }
    }

    private func removeSDK() {
        guard !busy else { return }
        sdkNotice = ""
        sdkError = ""
        let manager = sdkManager
        sdkTask = Task {
            defer { sdkTask = nil }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try manager.removeInstalledSDK()
                }.value
                sdkState = .missing
                sdkNotice = "已安全移除 Documents/iPhoneOS.sdk。"
            } catch {
                sdkError = error.localizedDescription
            }
        }
    }

    private func inspectCertificate() async {
        let manager = certManager
        let status = await Task.detached(priority: .userInitiated) {
            manager.inspect()
        }.value
        certStatus = status
    }

    private func handleCertFilePicked(_ result: Result<[URL], Error>, isTemporaryCopy: Bool) {
        guard !busy else { return }
        switch result {
        case .failure(let error):
            certError = "无法读取所选证书文件：\(error.localizedDescription)"
        case .success(let urls):
            guard let picked = urls.first else { return }
            defer {
                if isTemporaryCopy {
                    try? FileManager.default.removeItem(at: picked)
                }
            }
            let ext = picked.pathExtension.lowercased()
            guard SigningCertificateManager.allowedExtensions.contains(ext) else {
                certError = "仅支持选择 .p12 或 .pfx 格式的证书文件（当前选择：\(picked.lastPathComponent)）。"
                return
            }
            let granted = picked.startAccessingSecurityScopedResource()
            defer { if granted { picked.stopAccessingSecurityScopedResource() } }
            do {
                let attrs = try FileManager.default.attributesOfItem(atPath: picked.path)
                let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
                guard size > 0, size <= SigningCertificateManager.maxPKCS12Bytes else {
                    certError = "证书文件为空或超过 4 MiB 上限。"
                    return
                }
                let payload = try Data(contentsOf: picked)
                certNotice = ""
                certError = ""
                certPassword = ""
                let pending = PendingP12Import(fileName: picked.lastPathComponent, payload: payload)
                presentPasswordSheetWhenReady(pending)
            } catch {
                certError = "无法读取所选证书文件：\(error.localizedDescription)"
            }
        }
    }

    private func presentSDKFilePicker() {
        guard !busy else { return }
        sdkNotice = ""
        sdkError = ""
        ToolchainSystemFilePicker.present(
            contentTypes: Self.sdkContentTypes,
            asCopy: false,
            onPick: { url in
                handleSDKImport(.success([url]))
            },
            onError: { message in
                sdkError = message
            }
        )
    }

    private func presentCertFilePicker() {
        guard !busy else { return }
        certNotice = ""
        certError = ""
        ToolchainSystemFilePicker.present(
            contentTypes: Self.pkcs12ContentTypes,
            asCopy: true,
            onPick: { url in
                handleCertFilePicked(.success([url]), isTemporaryCopy: true)
            },
            onError: { message in
                certError = message
            }
        )
    }

    private func presentProfileFilePicker() {
        guard !busy else { return }
        profileNotice = ""
        profileError = ""
        ToolchainSystemFilePicker.present(
            contentTypes: Self.mobileProvisionContentTypes,
            asCopy: true,
            onPick: { url in
                handleProfilePicked(.success([url]), isTemporaryCopy: true)
            },
            onError: { message in
                profileError = message
            }
        )
    }

    private func presentPasswordSheetWhenReady(_ pending: PendingP12Import, attemptsRemaining: Int = 12) {
        if ToolchainSystemFilePicker.isModalTransitionInProgress(), attemptsRemaining > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                presentPasswordSheetWhenReady(pending, attemptsRemaining: attemptsRemaining - 1)
            }
            return
        }
        pendingP12 = pending
    }

    private func cancelPendingCertImport() {
        certPassword = ""
        pendingP12 = nil
    }

    private func commitPendingCertImport(_ pending: PendingP12Import) {
        guard !busy else { return }
        let temporaryPassword = certPassword
        certPassword = ""
        pendingP12 = nil
        certNotice = ""
        certError = ""
        let manager = certManager
        certTask = Task {
            defer { certTask = nil }
            do {
                let record = try await Task.detached(priority: .userInitiated) {
                    try manager.importPKCS12(data: pending.payload, password: temporaryPassword, fileName: pending.fileName)
                }.value
                certStatus = await Task.detached(priority: .userInitiated) {
                    manager.inspect()
                }.value
                NotificationCenter.default.post(name: .signingMaterialsChanged, object: nil)
                certNotice = "已将「\(record.commonName)」安全保存到本机钥匙串（未自动签名或运行任何项目）。"
            } catch is CancellationError {
                certError = "已取消导入，原有签名证书未受影响。"
            } catch {
                certError = error.localizedDescription
                certStatus = await Task.detached(priority: .userInitiated) {
                    manager.inspect()
                }.value
            }
        }
    }

    private func removeSigningCertificate() {
        guard !busy else { return }
        certNotice = ""
        certError = ""
        let manager = certManager
        certTask = Task {
            defer { certTask = nil }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try manager.remove()
                }.value
                certStatus = .notConfigured
                NotificationCenter.default.post(name: .signingMaterialsChanged, object: nil)
                certNotice = "已从本机钥匙串移除 Sauger 管理的签名证书。"
            } catch {
                certError = error.localizedDescription
            }
        }
    }

    // MARK: - Provisioning Profiles (.mobileprovision) Section

    private var provisioningProfilesSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    SettingsRowIcon(systemName: "doc.badge.gearshape.fill", active: !profiles.isEmpty)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("描述文件 (.mobileprovision)")
                            .font(.headline)
                        Text("导入与你的开发者证书匹配的描述文件，供项目自动签名核验")
                            .font(.caption)
                            .foregroundStyle(muted)
                    }
                    Spacer(minLength: 4)
                    SettingsBadge(text: profiles.isEmpty ? "未导入" : "\(profiles.count) 份", tone: profiles.isEmpty ? .neutral : .positive)
                }

                if !profileNotice.isEmpty { SettingsNotice(tone: .success, text: profileNotice) }
                if !profileError.isEmpty { SettingsNotice(tone: .warning, text: profileError) }

                if profiles.isEmpty {
                    Text("尚未导入描述文件。导入后可在模拟器中为单个项目显式启用自动签名并校验 Bundle ID、团队、设备与授权范围。")
                        .font(.caption)
                        .foregroundStyle(muted)
                } else {
                    ForEach(profiles) { profile in
                        profileRow(profile)
                    }
                }

                if profileTask != nil {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在核验并导入描述文件…")
                            .font(.footnote)
                            .foregroundStyle(muted)
                    }
                } else {
                    Button {
                        presentProfileFilePicker()
                    } label: {
                        Label("导入 .mobileprovision 描述文件", systemImage: "doc.badge.plus")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(white: 0.1))
                    .foregroundStyle(.white)
                    .disabled(busy)
                    .accessibilityIdentifier("signing-profile-import")
                }
            }
            .buttonStyle(.borderless)
            .padding(.vertical, 4)
        } header: {
            Text("签名描述文件")
        } footer: {
            Text("描述文件保存在应用私有目录，不放入工作区或 Git 仓库，也不暴露给 AI 或聊天附件。")
        }
    }

    private func profileRow(_ profile: ProvisioningProfileMetadata) -> some View {
        let now = Date()
        let expiryIssue = profile.validityIssue(at: now)
        let certMatches = certStatus.record.map { profile.matchesCertificate($0) }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(verbatim: profile.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if expiryIssue != nil {
                    SettingsBadge(text: "已过期", tone: .danger)
                } else if certMatches == true {
                    SettingsBadge(text: "与证书匹配", tone: .positive)
                } else if certMatches == false {
                    SettingsBadge(text: "证书不匹配", tone: .warning)
                } else {
                    SettingsBadge(text: profile.profileKind.displayTitle, tone: .neutral)
                }
            }
            Text(verbatim: "类型：\(profile.profileKind.displayTitle) · 团队：\(profile.primaryTeamID ?? "未知") · App ID：\(profile.applicationIdentifier ?? "-")")
                .font(.caption)
                .foregroundStyle(muted)
            Text(verbatim: "有效期至 \(SigningCertificateRecord.formatDate(profile.expirationDate)) · 设备 \(profile.provisionsAllDevices ? "全部企业设备" : "\(profile.provisionedDevices.count) 台") · 授权 \(profile.entitlementKeys.count) 项")
                .font(.caption)
                .foregroundStyle(muted)
            HStack {
                Text(verbatim: "UUID: \(profile.id.prefix(12))…")
                    .font(.caption2.monospaced())
                    .foregroundStyle(muted)
                Spacer()
                Button("移除", role: .destructive) {
                    removingProfile = profile
                }
                .font(.caption.weight(.medium))
            }
        }
        .padding(10)
        .background(surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func loadSigningAndRunnerState() {
        profiles = profileStore.list()
    }

    private func handleProfilePicked(_ result: Result<[URL], Error>, isTemporaryCopy: Bool) {
        guard !busy else { return }
        switch result {
        case .failure(let error):
            profileError = "无法读取所选描述文件：\(error.localizedDescription)"
        case .success(let urls):
            guard let picked = urls.first else { return }
            defer {
                if isTemporaryCopy {
                    try? FileManager.default.removeItem(at: picked)
                }
            }
            let ext = picked.pathExtension.lowercased()
            guard ProvisioningProfileParser.allowedExtensions.contains(ext) else {
                profileError = "仅支持选择 .mobileprovision 描述文件（当前选择：\(picked.lastPathComponent)）。"
                return
            }
            let granted = picked.startAccessingSecurityScopedResource()
            defer { if granted { picked.stopAccessingSecurityScopedResource() } }
            let data: Data
            do {
                let attrs = try FileManager.default.attributesOfItem(atPath: picked.path)
                let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
                guard size > 0, size <= ProvisioningProfileParser.maxProfileBytes else {
                    profileError = "描述文件为空或超过 2 MiB 上限。"
                    return
                }
                data = try Data(contentsOf: picked)
            } catch {
                profileError = "无法读取所选描述文件：\(error.localizedDescription)"
                return
            }
            let fileName = picked.lastPathComponent
            profileNotice = ""
            profileError = ""
            let store = profileStore
            profileTask = Task {
                defer { profileTask = nil }
                do {
                    let imported = try await Task.detached(priority: .userInitiated) {
                        try store.importProfile(data: data, fileName: fileName)
                    }.value
                    profiles = store.list()
                    NotificationCenter.default.post(name: .signingMaterialsChanged, object: nil)
                    profileNotice = "已导入描述文件「\(imported.name)」（\(imported.profileKind.displayTitle)）。"
                } catch {
                    profileError = error.localizedDescription
                }
            }
        }
    }

    private func removeProvisioningProfile(_ profile: ProvisioningProfileMetadata) {
        removingProfile = nil
        profileNotice = ""
        profileError = ""
        do {
            try profileStore.remove(id: profile.id)
            profiles = profileStore.list()
            NotificationCenter.default.post(name: .signingMaterialsChanged, object: nil)
            profileNotice = "已移除描述文件「\(profile.name)」。"
        } catch {
            profileError = error.localizedDescription
        }
    }

    private func inspect() async {
        guard !inspecting, !busy else { return }
        inspecting = true
        defer { inspecting = false }
        problem = ""
        await inspectSDK()
        await inspectCertificate()
        do {
            guard Toolchains.activate() else { throw Failure("工具链目录暂不可用，请在程序结束后重试") }
            for pack in Toolchains.Pack.allCases {
                state[pack] = try await Toolchains.state(for: pack)
            }
        } catch { problem = error.localizedDescription }
    }

    private func start(_ pack: Toolchains.Pack, removing: Bool = false) {
        guard !inspecting, !busy else { return }
        current = pack
        progress = removing ? 1 : 0
        problem = ""
        task = Task {
            defer { task = nil; current = nil }
            do {
                if removing {
                    try await Toolchains.remove(pack)
                } else {
                    try await Toolchains.install(pack) { fraction in
                        Task { @MainActor in
                            if current == pack { progress = max(progress, fraction) }
                        }
                    }
                }
                state[pack] = try await Toolchains.state(for: pack)
            } catch is CancellationError {
                problem = "已取消下载"
            } catch { problem = error.localizedDescription }
        }
    }
}

/// Presents `UIDocumentPickerViewController` directly on the topmost UIKit view controller.
/// Avoids SwiftUI multi-`.fileImporter` presentation drops inside `.background {}` and
/// avoids `DOCRemoteViewController` child-VC hosting glitches inside SwiftUI `.sheet`.
@MainActor
final class ToolchainSystemFilePicker: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
    private static var activeSession: ToolchainSystemFilePicker?
    private weak var targetWindow: UIWindow?
    private var requiresTarget = false

    private let onPick: (URL) -> Void
    private let onCancel: () -> Void
    private let onError: (String) -> Void
    private var completed = false

    private init(
        onPick: @escaping (URL) -> Void,
        onCancel: @escaping () -> Void,
        onError: @escaping (String) -> Void
    ) {
        self.onPick = onPick
        self.onCancel = onCancel
        self.onError = onError
    }

    static func present(
        contentTypes: [UTType],
        asCopy: Bool,
        window: UIWindow? = nil,
        onPick: @escaping (URL) -> Void,
        onCancel: @escaping () -> Void = {},
        onError: @escaping (String) -> Void
    ) {
        guard activeSession == nil else {
            onError("已有文件选择器打开，请先完成选择或取消。")
            return
        }
        let session = ToolchainSystemFilePicker(onPick: onPick, onCancel: onCancel, onError: onError)
        session.requiresTarget = window != nil
        session.targetWindow = window
        activeSession = session
        session.presentWithRetry(contentTypes: contentTypes, asCopy: asCopy, attemptsRemaining: 5)
    }

    static func isModalTransitionInProgress() -> Bool {
        guard let presenter = topViewController() else { return false }
        if presenter is UIDocumentPickerViewController { return true }
        if presenter.isBeingPresented || presenter.isBeingDismissed { return true }
        if let presented = presenter.presentedViewController,
           presented is UIDocumentPickerViewController || presented.isBeingPresented || presented.isBeingDismissed {
            return true
        }
        return false
    }

    private func presentWithRetry(contentTypes: [UTType], asCopy: Bool, attemptsRemaining: Int) {
        guard !completed else { return }
        let host: UIViewController?
        if requiresTarget {
            host = targetWindow?.rootViewController.map { Self.deepestPresenter(from: $0) }
        } else {
            host = Self.topViewController()
        }
        guard let presenter = host else {
            finishWithError("无法定位当前界面以打开系统文件选择器，请返回重试。")
            return
        }
        if presenter is UIDocumentPickerViewController || presenter.isBeingPresented || presenter.isBeingDismissed ||
            presenter.presentedViewController != nil || presenter.viewIfLoaded?.window?.windowScene?.activationState != .foregroundActive {
            if attemptsRemaining > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                    self?.presentWithRetry(contentTypes: contentTypes, asCopy: asCopy, attemptsRemaining: attemptsRemaining - 1)
                }
                return
            }
            finishWithError("当前有其他弹窗正在切换，请稍后再点击一次。")
            return
        }

        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: asCopy)
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.delegate = self
        picker.presentationController?.delegate = self
        presenter.present(picker, animated: true)
        picker.presentationController?.delegate = self
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self, weak picker] in
            if picker?.presentingViewController == nil { self?.finishWithError("文件选择器未能打开，请重试。") }
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        finish(selection: urls.first)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finish(selection: nil)
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        finish(selection: nil)
    }

    private func finishWithError(_ message: String) {
        finish(selection: nil, error: message)
    }

    private func finish(selection: URL?, error: String? = nil) {
        // UIKit can deliver both delegate cancellation and interactive dismissal.
        // A late callback from a previous picker must not clear a retry.
        guard !completed, Self.activeSession === self else { return }
        completed = true
        Self.activeSession = nil
        if let error { onError(error) }
        else if let selection { onPick(selection) }
        else { onCancel() }
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .sorted { scenePriority($0.activationState) > scenePriority($1.activationState) }

        for scene in scenes {
            let windows = scene.windows.sorted { ($0.isKeyWindow ? 1 : 0) > ($1.isKeyWindow ? 1 : 0) }
            for window in windows where !window.isHidden && window.alpha > 0 {
                if let root = window.rootViewController {
                    return deepestPresenter(from: root)
                }
            }
        }
        return nil
    }

    private static func scenePriority(_ state: UIScene.ActivationState) -> Int {
        switch state {
        case .foregroundActive: return 3
        case .foregroundInactive: return 2
        case .background: return 1
        case .unattached: return 0
        @unknown default: return 0
        }
    }

    private static func deepestPresenter(from root: UIViewController) -> UIViewController {
        var current = root
        while let presented = current.presentedViewController, !presented.isBeingDismissed {
            current = presented
        }
        return current
    }
}

extension Notification.Name {
    static let signingMaterialsChanged = Notification.Name("Sauger.signingMaterialsChanged")
}

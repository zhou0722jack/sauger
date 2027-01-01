import Foundation

/// Custom simulator viewport device preset loaded from an active `simulator` Workspace component's `devices.json`.
struct SimulatorCustomDevicePreset: Identifiable, Equatable, Hashable, Sendable {
    static let validDimensionRange: ClosedRange<Double> = 240...1600
    static let validCornerRadiusRange: ClosedRange<Double> = 0...64
    static let validScaleRange: ClosedRange<Double> = 1...4
    static let maxDevicesPerComponent = 64

    let id: String
    let deviceID: String
    let componentID: String
    let componentName: String
    let name: String
    let widthPt: Double
    let heightPt: Double
    let cornerRadiusPt: Double
    let scale: Double
    let family: String

    var isPadFamily: Bool {
        family == "ipad" || family == "tablet"
    }

    var systemImage: String {
        isPadFamily ? "ipad" : "iphone"
    }

    var dimensionLabel: String {
        "\(Int(widthPt.rounded()))×\(Int(heightPt.rounded()))"
    }

    static func parseDevicesJSON(
        _ data: Data,
        componentID: String,
        componentName: String
    ) throws -> [SimulatorCustomDevicePreset] {
        guard data.count <= 512 * 1024 else {
            throw Failure("devices.json 体积超过 512 KiB 上限")
        }
        let rawObj: Any
        do {
            rawObj = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw Failure("devices.json 语法无效：\(error.localizedDescription)")
        }
        guard let root = rawObj as? [String: Any] else {
            throw Failure("devices.json 顶层必须是 JSON 对象")
        }
        if let schema = root["schema"] as? String, !schema.isEmpty {
            guard schema == "sauger.simulator.devices/v1" else {
                throw Failure("不支持的 devices.json schema：\(schema)")
            }
        }
        guard let list = root["devices"] as? [[String: Any]] else {
            throw Failure("devices.json 缺少 devices 数组")
        }
        var presets = [SimulatorCustomDevicePreset]()
        var seenDeviceIDs = Set<String>()
        for item in list.prefix(maxDevicesPerComponent) {
            guard let rawID = (item["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawID.isEmpty, rawID.count <= 64,
                  rawID.rangeOfCharacter(from: .controlCharacters) == nil,
                  seenDeviceIDs.insert(rawID.lowercased()).inserted else {
                continue
            }
            guard let rawName = (item["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawName.isEmpty, rawName.count <= 80,
                  rawName.rangeOfCharacter(from: .controlCharacters) == nil else {
                continue
            }
            guard let width = numericValue(item["width_pt"] ?? item["width"]),
                  let height = numericValue(item["height_pt"] ?? item["height"]),
                  width.isFinite, height.isFinite,
                  validDimensionRange.contains(width),
                  validDimensionRange.contains(height) else {
                continue
            }
            let family = ((item["family"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
                .flatMap { ["iphone", "ipad", "tablet", "other"].contains($0) ? $0 : nil }
                ?? (min(width, height) >= 600 ? "ipad" : "iphone")
            let defaultCorner: Double = (family == "ipad" || family == "tablet") ? 18 : 22
            let cornerRadius = numericValue(item["corner_radius_pt"] ?? item["cornerRadius"]) ?? defaultCorner
            guard cornerRadius.isFinite, validCornerRadiusRange.contains(cornerRadius) else {
                continue
            }
            let scale = numericValue(item["scale"]) ?? 2.0
            guard scale.isFinite, validScaleRange.contains(scale) else {
                continue
            }
            presets.append(SimulatorCustomDevicePreset(
                id: "\(componentID)::\(rawID)",
                deviceID: rawID,
                componentID: componentID,
                componentName: componentName,
                name: rawName,
                widthPt: width,
                heightPt: height,
                cornerRadiusPt: cornerRadius,
                scale: scale,
                family: family
            ))
        }
        return presets
    }

    private static func numericValue(_ raw: Any?) -> Double? {
        if let d = raw as? Double { return d }
        if let i = raw as? Int { return Double(i) }
        if let n = raw as? NSNumber, String(cString: n.objCType) != "c" {
            return n.doubleValue
        }
        return nil
    }
}

/// High-level project target kind discovered inside the active workspace or worktree.
enum SimulatorTargetKind: String, Equatable, Sendable {
    case swiftUIApp
    case swiftUIView
    case uikitApp
    case nativeNonUI

    var displayTitle: String {
        switch self {
        case .swiftUIApp: return "SwiftUI 应用"
        case .swiftUIView: return "SwiftUI 视图"
        case .uikitApp: return "UIKit 应用"
        case .nativeNonUI: return "原生源码"
        }
    }

    var badge: String {
        switch self {
        case .swiftUIApp: return "SwiftUI"
        case .swiftUIView: return "SwiftUI View"
        case .uikitApp: return "UIKit"
        case .nativeNonUI: return "C/ObjC/C++"
        }
    }

    var supportsInteractivePreview: Bool {
        switch self {
        case .swiftUIApp, .swiftUIView, .uikitApp: return true
        case .nativeNonUI: return false
        }
    }

    fileprivate var sortPriority: Int {
        switch self {
        case .swiftUIApp: return 0
        case .uikitApp: return 1
        case .swiftUIView: return 2
        case .nativeNonUI: return 3
        }
    }
}

/// Discovered entry point inside the active project / worktree / Bot workspace.
/// Scanning is strictly read-only and never auto-executes any source file.
struct SimulatorEntry: Identifiable, Equatable, Sendable {
    let id: String
    let displayName: String
    let folderPath: String
    let entryFile: String
    let rootTypeName: String?
    let kind: SimulatorTargetKind
    let sourceFiles: [String]
    let hasInfoPlist: Bool

    var supportsInteractivePreview: Bool {
        kind.supportsInteractivePreview
    }

    var subtitle: String {
        let location = folderPath == "." ? "根目录" : folderPath
        if let rootTypeName, !rootTypeName.isEmpty {
            return "\(kind.badge) · \(rootTypeName) · \(location)"
        }
        return "\(kind.badge) · \(location)"
    }
}

/// Read-only workspace scanner that locates SwiftUI / UIKit interactive preview entries
/// and native build targets strictly within `Workspace`'s confinement and Bot isolation rules.
enum SimulatorScanner {
    private static let ignoredDirectories: Set<String> = [
        "Resources", "Config", "Frameworks", "DerivedData", "Pods", "build", "dist",
        "Tests", "UITests", "Engine", "xtool", "docs", "ci", "node_modules", "__pycache__", "venv"
    ]
    private static let ignoredDirectoryExtensions: Set<String> = [
        "app", "sdk", "framework", "xcframework", "bundle", "xcodeproj", "xcworkspace", "xcassets"
    ]
    private static let sourceExtensions: Set<String> = ["swift", "c", "m", "cpp", "cc", "cxx", "mm"]

    // Keep full-project page discovery off the UI actor even for explicit selections.
    static func pages(in workspace: Workspace) async throws -> [SimulatorEntry] {
        try scan(workspace: workspace, includePages: true)
    }

    static func scan(workspace: Workspace, includePages: Bool = false) throws -> [SimulatorEntry] {
        var folderFiles = [String: [String]]()
        var folderHasPlist = Set<String>()
        var pending = ["."]
        var visited = 0

        while let dir = pending.popLast() {
            try Task.checkCancellation()
            let items: [String]
            do {
                items = try workspace.list(dir)
            } catch {
                continue
            }
            for key in items {
                visited += 1
                if visited > 6000 { break }
                guard let last = key.split(separator: "/").last else { continue }
                let name = String(last)
                if name.hasPrefix(".") || name.hasPrefix("NativeBuild-") { continue }
                let ext = (name as NSString).pathExtension.lowercased()
                if key.hasSuffix("/") {
                    if !ignoredDirectories.contains(name) && !ignoredDirectoryExtensions.contains(ext) {
                        pending.append(String(key.dropLast()))
                    }
                    continue
                }
                if name == "Info.plist" {
                    folderHasPlist.insert(dir)
                    continue
                }
                if sourceExtensions.contains(ext) {
                    folderFiles[dir, default: []].append(key)
                }
            }
            if visited > 6000 { break }
        }

        var entries = [SimulatorEntry]()
        for (folder, rawFiles) in folderFiles {
            try Task.checkCancellation()
            let files = rawFiles.sorted()
            let swiftFiles = files.filter { $0.lowercased().hasSuffix(".swift") }
            let hasPlist = folderHasPlist.contains(folder)

            if !swiftFiles.isEmpty {
                var discoveredForFolder = [SimulatorEntry]()
                var foundAppEntry: (file: String, typeName: String)?
                var foundUIKitEntry: (file: String, typeName: String)?
                var foundViewEntry: (file: String, typeName: String)?
                var pages = [(String, String, SimulatorTargetKind)]()

                for file in swiftFiles {
                    try Task.checkCancellation()
                    guard let content = try? workspace.read(file) else { continue }
                    if foundAppEntry == nil, content.contains("App"), let appType = detectSwiftUIApp(in: content) {
                        foundAppEntry = (file, appType)
                    }
                    if includePages {
                        guard content.contains("View") else { continue }
                        let source = stripCommentsLight(content) as NSString
                        for match in pageTypes.matches(in: source as String, range: NSRange(location: 0, length: source.length)) {
                            let name = source.substring(with: match.range(at: 1))
                            let kind: SimulatorTargetKind = source.substring(with: match.range(at: 2)) == "View" ? .swiftUIView : .uikitApp
                            pages.append((file, name, kind))
                        }
                        continue
                    }
                    if foundUIKitEntry == nil, let vcType = detectUIKitEntry(in: content) {
                        foundUIKitEntry = (file, vcType)
                    }
                    if foundViewEntry == nil, let viewType = detectSwiftUIView(in: content) {
                        foundViewEntry = (file, viewType)
                    }
                }

                if let app = foundAppEntry {
                    discoveredForFolder.append(SimulatorEntry(
                        id: "\(folder)::\(app.file)::swiftui-app",
                        displayName: entryDisplayName(folder: folder, fallback: app.typeName),
                        folderPath: folder,
                        entryFile: app.file,
                        rootTypeName: app.typeName,
                        kind: .swiftUIApp,
                        sourceFiles: files,
                        hasInfoPlist: hasPlist
                    ))
                }
                if let vc = foundUIKitEntry {
                    discoveredForFolder.append(SimulatorEntry(
                        id: "\(folder)::\(vc.file)::uikit-app",
                        displayName: entryDisplayName(folder: folder, fallback: vc.typeName),
                        folderPath: folder,
                        entryFile: vc.file,
                        rootTypeName: vc.typeName,
                        kind: .uikitApp,
                        sourceFiles: files,
                        hasInfoPlist: hasPlist
                    ))
                }
                if foundAppEntry == nil && foundUIKitEntry == nil, let view = foundViewEntry {
                    discoveredForFolder.append(SimulatorEntry(
                        id: "\(folder)::\(view.file)::swiftui-view",
                        displayName: entryDisplayName(folder: folder, fallback: view.typeName),
                        folderPath: folder,
                        entryFile: view.file,
                        rootTypeName: view.typeName,
                        kind: .swiftUIView,
                        sourceFiles: files,
                        hasInfoPlist: hasPlist
                    ))
                }
                // A page keeps the same ID when a file sorts before it or a new App is added.
                var pageIDs = Set<String>()
                for (file, name, kind) in pages {
                    let id = "\(folder)::\(file)::\(kind.rawValue)::\(name)"
                    guard pageIDs.insert(id).inserted else { continue }
                    discoveredForFolder.append(SimulatorEntry(
                        id: id, displayName: name,
                        folderPath: folder, entryFile: file, rootTypeName: name, kind: kind,
                        sourceFiles: files, hasInfoPlist: hasPlist
                    ))
                }
                entries.append(contentsOf: discoveredForFolder)
            } else if !files.isEmpty {
                let firstFile = files[0]
                entries.append(SimulatorEntry(
                    id: "\(folder)::\(firstFile)::native",
                    displayName: entryDisplayName(folder: folder, fallback: (firstFile as NSString).lastPathComponent),
                    folderPath: folder,
                    entryFile: firstFile,
                    rootTypeName: nil,
                    kind: .nativeNonUI,
                    sourceFiles: files,
                    hasInfoPlist: hasPlist
                ))
            }
        }

        return entries.sorted { lhs, rhs in
            if lhs.kind.sortPriority != rhs.kind.sortPriority {
                return lhs.kind.sortPriority < rhs.kind.sortPriority
            }
            let lhsIsRoot = lhs.folderPath == "."
            let rhsIsRoot = rhs.folderPath == "."
            if lhsIsRoot != rhsIsRoot {
                return lhsIsRoot
            }
            let order = lhs.folderPath.localizedStandardCompare(rhs.folderPath)
            if order != .orderedSame { return order == .orderedAscending }
            return lhs.id < rhs.id
        }
    }

    private static func entryDisplayName(folder: String, fallback: String) -> String {
        if folder == "." { return fallback }
        return (folder as NSString).lastPathComponent
    }

    private static func stripCommentsLight(_ text: String) -> String {
        var out = ""
        let chars = Array(text)
        var i = 0
        var inString = false
        while i < chars.count {
            let c = chars[i]
            if inString {
                out.append(c)
                if c == "\\" && i + 1 < chars.count {
                    i += 1
                    out.append(chars[i])
                } else if c == "\"" {
                    inString = false
                }
                i += 1
                continue
            }
            if c == "\"" {
                inString = true
                out.append(c)
                i += 1
            } else if c == "/" && i + 1 < chars.count && chars[i + 1] == "/" {
                while i < chars.count && chars[i] != "\n" { i += 1 }
            } else if c == "/" && i + 1 < chars.count && chars[i + 1] == "*" {
                i += 2
                var depth = 1
                while i < chars.count && depth > 0 {
                    if chars[i] == "/" && i + 1 < chars.count && chars[i + 1] == "*" {
                        depth += 1; i += 2
                    } else if chars[i] == "*" && i + 1 < chars.count && chars[i + 1] == "/" {
                        depth -= 1; i += 2
                    } else {
                        if chars[i] == "\n" { out.append("\n") }
                        i += 1
                    }
                }
            } else {
                out.append(c)
                i += 1
            }
        }
        return out
    }

    private static let pageTypes = try! NSRegularExpression(
        pattern: #"\b(?:struct|class)\s+([A-Za-z_][A-Za-z0-9_]*)\s*:\s*[^{]*?\b(View|UIViewController)\b"#
    )

    static func detectSwiftUIApp(in source: String) -> String? {
        let clean = stripCommentsLight(source)
        guard clean.contains("SwiftUI") || clean.contains(": App") else { return nil }
        let pattern = #"(?:@main\s+)?(?:public\s+|internal\s+|private\s+|final\s+)*struct\s+([A-Za-z_][A-Za-z0-9_]*)\s*:\s*[^{]*\bApp\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: clean, range: NSRange(location: 0, length: (clean as NSString).length)),
              match.range(at: 1).location != NSNotFound else {
            return nil
        }
        return (clean as NSString).substring(with: match.range(at: 1))
    }

    static func detectSwiftUIView(in source: String) -> String? {
        let clean = stripCommentsLight(source)
        guard clean.contains("SwiftUI") || clean.contains("some View") else { return nil }
        let pattern = #"(?:public\s+|internal\s+|private\s+)*struct\s+([A-Za-z_][A-Za-z0-9_]*)\s*:\s*[^{]*\bView\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: clean, range: NSRange(location: 0, length: (clean as NSString).length)),
              match.range(at: 1).location != NSNotFound else {
            return nil
        }
        return (clean as NSString).substring(with: match.range(at: 1))
    }

    static func detectUIKitEntry(in source: String) -> String? {
        let clean = stripCommentsLight(source)
        guard clean.contains("UIKit") || clean.contains("UIViewController") else { return nil }
        let vcPattern = #"(?:public\s+|internal\s+|private\s+|final\s+|open\s+)*class\s+([A-Za-z_][A-Za-z0-9_]*)\s*:\s*[^{]*\bUIViewController\b"#
        if let regex = try? NSRegularExpression(pattern: vcPattern),
           let match = regex.firstMatch(in: clean, range: NSRange(location: 0, length: (clean as NSString).length)),
           match.range(at: 1).location != NSNotFound {
            return (clean as NSString).substring(with: match.range(at: 1))
        }
        return nil
    }
}

/// Real environment and capability inspection shown in the Simulator's Environment tab.
/// Strictly distinguishes:
/// 1. Interactive Preview (runs in-app via public SwiftUI / UIKit APIs for supported user code)
/// 2. Native Typecheck & Unsigned IPA Export (CoreCompiler + MDK + iPhoneOS 26.5 SDK)
/// 3. In-app execution of newly compiled arbitrary native Mach-O binaries (blocked by iOS AMFI/Sandbox)
struct SimulatorCapabilityReport: Equatable, Sendable {
    let interactivePreviewSupported: Bool
    let interactivePreviewScope: String
    let nativeCompilerLinked: Bool
    let nativeCompilerSummary: String
    let sdkState: NativeSDKManager.State
    let signingStatus: SigningCertificateStatus
    let inAppNativeBinaryRunAllowed: Bool
    let inAppNativeBinaryBoundary: String
    let nyxianPathComparison: String
    let checkedAt: Date

    var isSDKReadyForSwift: Bool {
        if case .installed(let info) = sdkState {
            return info.compatibility.isCompatible
        }
        return false
    }

    var canNativeCheckSwift: Bool {
        nativeCompilerLinked && isSDKReadyForSwift
    }

    var canNativeCheckFreestandingClang: Bool {
        nativeCompilerLinked
    }

    var sdkShortStatus: String {
        switch sdkState {
        case .installed(let info):
            return info.compatibility.isCompatible
                ? "已就绪 · iPhoneOS \(info.version)（\(info.swiftInterface)）"
                : "不兼容 · iPhoneOS \(info.version)（\(info.compatibility.message)）"
        case .invalid(let reason):
            return "校验异常 · \(reason)"
        case .missing:
            return "未安装 Documents/iPhoneOS.sdk"
        }
    }

    static func inspect(
        sdkManager: NativeSDKManager = NativeSDKManager(),
        certificateManager: SigningCertificateManager = .makeDefault(),
        nativeDylibLoader: NativeDylibToolchainLoader = .shared,
        now: Date = Date()
    ) -> SimulatorCapabilityReport {
        #if SAUGER_NYXIAN
        let compilerLinked = true
        let compilerSummary = "已链接 CoreCompiler + MobileDevelopmentKit 0.11.4（LLVM-On-iOS Swift 6.3.3，支持 arm64 原生类型检查、链接与未签名 IPA 导出）"
        #else
        let compilerLinked: Bool
        let compilerSummary: String
        switch nativeDylibLoader.inspectStatus(now: now) {
        case .loaded(_, let name, let version, let teamID, let libCount):
            compilerLinked = true
            compilerSummary = "已动态加载原生编译器组件：\(name) \(version)（\(libCount) 个动态库 · Team \(teamID) 已重签验签，支持 arm64 原生编译与打包）"
        case .readyToLoad(_, let name, let version, let teamID, let libCount):
            compilerLinked = true
            compilerSummary = "已安装原生编译器组件：\(name) \(version)（\(libCount) 个动态库待首次编译时自动使用 Team \(teamID) 重签并动态加载）"
        case .installedBlocked(_, let name, let version, let reason):
            compilerLinked = false
            compilerSummary = "已安装原生编译器组件 \(name) \(version)，但前置条件尚未满足：\(reason)"
        case .notInstalled:
            compilerLinked = false
            compilerSummary = "当前版本未内置原生编译器（交互预览仍可用）；请前往「设置 → 组件中心」导入官方原生编译器组件包（official.ios-native-compiler-0.11.4.zip），或使用 -Nyxian 全量构建包。"
        }
        #endif

        #if SAUGER_LIVE_PROCESS
        let liveProcessAllowed = true
        let nativeBoundary = "当前构建已启用 AGPL-3.0 LiveProcess.appex 容器运行通道：在宿主与扩展具备 get-task-allow 且本机钥匙串 P12 证书与宿主 Team ID 一致时，可将源码编译打包或已导入 IPA 经隔离 Dylib 化与本机递归重签后，通过 LiveProcess.appex 与原生 FBScene 直接嵌进右侧分屏运行。仅当扩展进程真实拉起且场景激活后才标记为运行中，绝不伪造已启动。"
        let nyxianNote = "本构建采用路线 1（AGPL-3.0）单应用分屏容器方案：源码编译链接沿用内置 CoreCompiler / MDK 0.11.4；Guest 签名使用 Sauger 纯 Swift Keychain 引擎（零 OpenSSL / 零 ZSign / 绝不导出私钥）；进程与原生界面嵌入通过纯运行期动态加载的 LiveProcess.appex + FBScene 实现（零 .tbd / 零 EPSL / 零 APSL 私有头）。"
        #else
        let liveProcessAllowed = false
        let nativeBoundary = "本机开发签名与原生应用启动已解耦：Sauger 可使用系统钥匙串 SecIdentity / SecKeyCreateSignature 在纯本机完成 Sauger 自产包的开发签名与独立验签（不导出私钥）；但受 iOS / iPadOS 无纯离线本地安装公开 API、AMFI 沙盒保护与 ExtensionKit 仅支持静态预签名 .appex 限制，无法在应用内直接启动新编译或刚签名的原生 Mach-O App。Sauger 绝不绕过系统保护，也不将交互预览、预检、已签/未签 IPA 导出或外部跳转算作已启动。"
        let nyxianNote = "Nyxian 0.11.4 的 NXBuilder 区分两条路径：export 路径在设备本机编译并打包未签名 IPA（对应 Sauger 的 NativePlan / NativeBuild / NativePackage，现已进一步扩展支持纯本机钥匙串开发签名导出与独立验签）；run 路径依赖 AGPL-3.0-or-later 许可的 LiveContainer / ZSign（依赖 OpenSSL 读取原始 P12 私钥）与 LiveProcess 扩展（声明 com.apple.ar.viewer 与私有 XPCService 键，通过 MH_EXECUTE 改写为 MH_DYLIB、FoundationPrivate.h、litehook、dyld 内部配置指针改写与 TPRO 内存补丁执行）。Sauger 默认构建不启用容器运行，将「交互预览」「原生编译」「手动未签名导出」「本机开发签名导出与验签」「本机启动平台阻塞」明确分离。"
        #endif

        return SimulatorCapabilityReport(
            interactivePreviewSupported: true,
            interactivePreviewScope: "支持工作区内 SwiftUI（App / View / @State / @Binding / 常用容器、按钮、输入、开关、滑块、步进器、选择器、列表、导航与标签页）与 UIKit（UIViewController / UILabel / UIButton / UITextField / UISwitch / UISlider / UIStepper / UISegmentedControl / UIStackView / #selector 动作）的沙盒交互预览；遇不支持语法或系统框架会显式报错或提示，不伪造成功。",
            nativeCompilerLinked: compilerLinked,
            nativeCompilerSummary: compilerSummary,
            sdkState: sdkManager.inspectInstalled(),
            signingStatus: certificateManager.inspect(now: now),
            inAppNativeBinaryRunAllowed: liveProcessAllowed,
            inAppNativeBinaryBoundary: nativeBoundary,
            nyxianPathComparison: nyxianNote,
            checkedAt: now
        )
    }
}

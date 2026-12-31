import Foundation

/// The 6 orthogonal Sauger component domains installed under `Documents/Components/<folderName>/<id>/`.
enum ComponentDomain: String, Codable, CaseIterable, Hashable, Sendable, Identifiable {
    case skill
    case mcp
    case runtime
    case toolchain
    case workspace
    case agent

    var id: String { rawValue }

    var folderName: String {
        switch self {
        case .skill: return "skills"
        case .mcp: return "mcp"
        case .runtime: return "runtimes"
        case .toolchain: return "toolchains"
        case .workspace: return "workspace"
        case .agent: return "agents"
        }
    }

    var manifestFileName: String { "sauger.\(rawValue).json" }
    var expectedFormat: String { "sauger.component.\(rawValue)/v1" }

    var displayTitle: String {
        switch self {
        case .skill: return "技能与规范"
        case .mcp: return "MCP 与连接器"
        case .runtime: return "语言运行时"
        case .toolchain: return "编译与工具链"
        case .workspace: return "工作台插件"
        case .agent: return "Bot 角色预设"
        }
    }

    var systemImage: String {
        switch self {
        case .skill: return "text.book.closed"
        case .mcp: return "point.3.connected.trianglepath.dotted"
        case .runtime: return "cpu"
        case .toolchain: return "hammer"
        case .workspace: return "square.grid.2x2"
        case .agent: return "person.crop.circle.badge.checkmark"
        }
    }

    var excludeFromBackupByDefault: Bool {
        self == .runtime || self == .toolchain
    }
}

/// Package recognition kind for incoming archives (6 domains + bundle meta-package).
enum ComponentPackageKind: String, Codable, CaseIterable, Hashable, Sendable {
    case skill
    case mcp
    case runtime
    case toolchain
    case workspace
    case agent
    case bundle

    var manifestFileName: String { "sauger.\(rawValue).json" }
    var expectedFormat: String { "sauger.component.\(rawValue)/v1" }

    var domain: ComponentDomain? {
        ComponentDomain(rawValue: rawValue)
    }

    var displayTitle: String {
        if let domain { return domain.displayTitle }
        return "套装组合包 (Bundle)"
    }

    static func fromManifestFileName(_ name: String) -> ComponentPackageKind? {
        allCases.first { $0.manifestFileName == name }
    }

    static func fromFormat(_ format: String) -> ComponentPackageKind? {
        allCases.first { $0.expectedFormat == format }
    }

    /// Tiered ZIP safety bounds per specification v1.
    var zipLimits: SafeZipExtractor.Limits {
        switch self {
        case .skill, .mcp, .agent:
            return SafeZipExtractor.Limits(
                maxArchiveBytes: 16 << 20,
                maxEntries: 512,
                maxFileBytes: 4 << 20,
                maxTotalBytes: 16 << 20,
                maxSymlinkBytes: 0
            )
        case .workspace:
            return SafeZipExtractor.Limits(
                maxArchiveBytes: 64 << 20,
                maxEntries: 4_096,
                maxFileBytes: 16 << 20,
                maxTotalBytes: 64 << 20,
                maxSymlinkBytes: 0
            )
        case .runtime, .toolchain, .bundle:
            return SafeZipExtractor.Limits(
                maxArchiveBytes: 512 << 20,
                maxEntries: 100_000,
                maxFileBytes: 256 << 20,
                maxTotalBytes: 1024 << 20,
                maxSymlinkBytes: 4_096
            )
        }
    }
}

/// Strict whitelist of host runtime capabilities a component may declare in `requires_host`.
enum ComponentHostCapability: String, Codable, CaseIterable, Hashable, Sendable, Identifiable {
    case wasi
    case wkwebview
    case libgit2
    case packager
    case keychainSign = "keychain_sign"
    case liveProcess = "live_process"
    case nativeDylibResign = "native_dylib_resign"

    var id: String { rawValue }

    var displayTitle: String {
        switch self {
        case .wasi: return "WASI 沙盒引擎"
        case .wkwebview: return "WebKit 预览与浏览器"
        case .libgit2: return "Git (libgit2)"
        case .packager: return "IPA 打包器"
        case .keychainSign: return "钥匙串开发签名"
        case .liveProcess: return "LiveProcess 容器"
        case .nativeDylibResign: return "原生动态库重签"
        }
    }

    var systemImage: String {
        switch self {
        case .wasi: return "cube.transparent"
        case .wkwebview: return "safari"
        case .libgit2: return "arrow.triangle.branch"
        case .packager: return "shippingbox"
        case .keychainSign: return "signature"
        case .liveProcess: return "iphone.gen3"
        case .nativeDylibResign: return "cpu.fill"
        }
    }
}

/// Strict whitelist of permissions a component may declare in `permissions`.
enum ComponentPermission: String, Codable, CaseIterable, Hashable, Sendable, Identifiable {
    case workspaceRead = "workspace_read"
    case workspaceWrite = "workspace_write"
    case network
    case browserDOM = "browser_dom"
    case keychainSign = "keychain_sign"
    case simulatorHost = "simulator_host"

    var id: String { rawValue }

    var displayTitle: String {
        switch self {
        case .workspaceRead: return "读取项目文件"
        case .workspaceWrite: return "修改项目文件"
        case .network: return "发起 HTTPS 网络请求"
        case .browserDOM: return "读写内置浏览器页面"
        case .keychainSign: return "请求钥匙串执行签名"
        case .simulatorHost: return "与模拟器/容器交互"
        }
    }

    var detailDescription: String {
        switch self {
        case .workspaceRead: return "允许在当前项目工作区范围内只读访问源码与资源文件。"
        case .workspaceWrite: return "允许在当前项目工作区范围内创建、修改或写入文件。"
        case .network: return "允许向允许主机白名单发起外部 HTTPS 请求。"
        case .browserDOM: return "允许向内置浏览器注入脚本或读取页面结构。"
        case .keychainSign: return "允许使用本机钥匙串证书对产物执行开发签名。"
        case .simulatorHost: return "允许访问或扩展分屏模拟器与容器能力。"
        }
    }

    var isHighRisk: Bool {
        switch self {
        case .workspaceWrite, .network, .keychainSign, .simulatorHost:
            return true
        case .workspaceRead, .browserDOM:
            return false
        }
    }
}

/// Keychain secret slot declaration (NEVER holds secret values).
struct ComponentSecretSlot: Codable, Equatable, Hashable, Sendable, Identifiable {
    let key: String
    let label: String
    let required: Bool

    var id: String { key }

    init(key: String, label: String, required: Bool = true) {
        self.key = key
        self.label = label
        self.required = required
    }

    private enum CodingKeys: String, CodingKey {
        case key, label, required
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        label = try c.decode(String.self, forKey: .label)
        required = try c.decodeIfPresent(Bool.self, forKey: .required) ?? true
    }
}

// MARK: - Domain Payloads

struct SkillPayload: Codable, Equatable, Hashable, Sendable {
    struct Template: Codable, Equatable, Hashable, Sendable, Identifiable {
        let id: String
        let title: String
        let path: String
    }

    let entry: String
    let triggers: [String]
    let references: [String]
    let templates: [Template]

    init(entry: String, triggers: [String] = [], references: [String] = [], templates: [Template] = []) {
        self.entry = entry
        self.triggers = triggers
        self.references = references
        self.templates = templates
    }

    private enum CodingKeys: String, CodingKey {
        case entry, triggers, references, templates
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        entry = try c.decode(String.self, forKey: .entry)
        triggers = try c.decodeIfPresent([String].self, forKey: .triggers) ?? []
        references = try c.decodeIfPresent([String].self, forKey: .references) ?? []
        templates = try c.decodeIfPresent([Template].self, forKey: .templates) ?? []
    }
}

struct MCPPayload: Codable, Equatable, Hashable, Sendable {
    enum Transport: String, Codable, Equatable, Hashable, Sendable {
        case streamableHTTP = "streamable_http"
        case wasi
        case js
    }

    struct Auth: Codable, Equatable, Hashable, Sendable {
        enum AuthType: String, Codable, Equatable, Hashable, Sendable {
            case none
            case bearer
            case header
        }

        let type: AuthType
        let secretKey: String?
        let headerName: String?

        private enum CodingKeys: String, CodingKey {
            case type
            case secretKey = "secret_key"
            case headerName = "header_name"
        }

        init(type: AuthType, secretKey: String? = nil, headerName: String? = nil) {
            self.type = type
            self.secretKey = secretKey
            self.headerName = headerName
        }
    }

    let alias: String
    let transport: Transport
    let endpoint: String?
    let allowedHosts: [String]
    let auth: Auth?
    let entry: String?
    let timeoutSeconds: Int?
    let memoryLimitMB: Int?

    private enum CodingKeys: String, CodingKey {
        case alias, transport, endpoint, auth, entry
        case allowedHosts = "allowed_hosts"
        case timeoutSeconds = "timeout_seconds"
        case memoryLimitMB = "memory_limit_mb"
    }

    init(
        alias: String,
        transport: Transport,
        endpoint: String? = nil,
        allowedHosts: [String] = [],
        auth: Auth? = nil,
        entry: String? = nil,
        timeoutSeconds: Int? = nil,
        memoryLimitMB: Int? = nil
    ) {
        self.alias = alias
        self.transport = transport
        self.endpoint = endpoint
        self.allowedHosts = allowedHosts
        self.auth = auth
        self.entry = entry
        self.timeoutSeconds = timeoutSeconds
        self.memoryLimitMB = memoryLimitMB
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        alias = try c.decode(String.self, forKey: .alias)
        transport = try c.decode(Transport.self, forKey: .transport)
        endpoint = try c.decodeIfPresent(String.self, forKey: .endpoint)
        allowedHosts = try c.decodeIfPresent([String].self, forKey: .allowedHosts) ?? []
        auth = try c.decodeIfPresent(Auth.self, forKey: .auth)
        entry = try c.decodeIfPresent(String.self, forKey: .entry)
        timeoutSeconds = try c.decodeIfPresent(Int.self, forKey: .timeoutSeconds)
        memoryLimitMB = try c.decodeIfPresent(Int.self, forKey: .memoryLimitMB)
    }
}

struct RuntimePayload: Codable, Equatable, Hashable, Sendable {
    enum Engine: String, Codable, Equatable, Hashable, Sendable {
        case wasi
        case js
    }

    let language: String
    let engine: Engine
    let wasm: String
    let sysroot: String?
    let commands: [String]
    let fileExtensions: [String]
    let defaultTimeoutSeconds: Int?
    let memoryLimitMB: Int?

    private enum CodingKeys: String, CodingKey {
        case language, engine, wasm, sysroot, commands
        case fileExtensions = "file_extensions"
        case defaultTimeoutSeconds = "default_timeout_seconds"
        case memoryLimitMB = "memory_limit_mb"
    }

    init(
        language: String,
        engine: Engine,
        wasm: String,
        sysroot: String? = nil,
        commands: [String],
        fileExtensions: [String] = [],
        defaultTimeoutSeconds: Int? = nil,
        memoryLimitMB: Int? = nil
    ) {
        self.language = language
        self.engine = engine
        self.wasm = wasm
        self.sysroot = sysroot
        self.commands = commands
        self.fileExtensions = fileExtensions
        self.defaultTimeoutSeconds = defaultTimeoutSeconds
        self.memoryLimitMB = memoryLimitMB
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        language = try c.decode(String.self, forKey: .language)
        engine = try c.decode(Engine.self, forKey: .engine)
        wasm = try c.decode(String.self, forKey: .wasm)
        sysroot = try c.decodeIfPresent(String.self, forKey: .sysroot)
        commands = try c.decode([String].self, forKey: .commands)
        fileExtensions = try c.decodeIfPresent([String].self, forKey: .fileExtensions) ?? []
        defaultTimeoutSeconds = try c.decodeIfPresent(Int.self, forKey: .defaultTimeoutSeconds)
        memoryLimitMB = try c.decodeIfPresent(Int.self, forKey: .memoryLimitMB)
    }
}

struct ToolchainPayload: Codable, Equatable, Hashable, Sendable {
    enum Role: String, Codable, Equatable, Hashable, Sendable {
        case sdk
        case wasiCompiler = "wasi_compiler"
        case toolchainHeaders = "toolchain_headers"
        case linter
        case packager
        case nativeDylib = "native_dylib"
    }

    let role: Role
    let languages: [String]
    let compilerWasm: String?
    let linkerWasm: String?
    let sysroot: String?
    let entry: String?
    let targetFormat: String?
    let infoPlistTemplate: String?
    let entitlementsTemplate: String?
    let minimumOSVersion: String?
    let sdkSettings: String?
    let includeDirs: [String]
    let dylibs: [String]
    let libraries: [String]
    let nativeToolchain: String?

    var resolvedNativeLibraries: [String] {
        libraries.isEmpty ? dylibs : libraries
    }

    private enum CodingKeys: String, CodingKey {
        case role, languages, sysroot, entry, dylibs, libraries
        case compilerWasm = "compiler_wasm"
        case linkerWasm = "linker_wasm"
        case targetFormat = "target_format"
        case infoPlistTemplate = "info_plist_template"
        case entitlementsTemplate = "entitlements_template"
        case minimumOSVersion = "minimum_os_version"
        case sdkSettings = "sdk_settings"
        case includeDirs = "include_dirs"
        case nativeToolchain = "native_toolchain"
    }

    init(
        role: Role,
        languages: [String] = [],
        compilerWasm: String? = nil,
        linkerWasm: String? = nil,
        sysroot: String? = nil,
        entry: String? = nil,
        targetFormat: String? = nil,
        infoPlistTemplate: String? = nil,
        entitlementsTemplate: String? = nil,
        minimumOSVersion: String? = nil,
        sdkSettings: String? = nil,
        includeDirs: [String] = [],
        dylibs: [String] = [],
        libraries: [String] = [],
        nativeToolchain: String? = nil
    ) {
        self.role = role
        self.languages = languages
        self.compilerWasm = compilerWasm
        self.linkerWasm = linkerWasm
        self.sysroot = sysroot
        self.entry = entry
        self.targetFormat = targetFormat
        self.infoPlistTemplate = infoPlistTemplate
        self.entitlementsTemplate = entitlementsTemplate
        self.minimumOSVersion = minimumOSVersion
        self.sdkSettings = sdkSettings
        self.includeDirs = includeDirs
        self.dylibs = dylibs
        self.libraries = libraries
        self.nativeToolchain = nativeToolchain
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        role = try c.decode(Role.self, forKey: .role)
        languages = try c.decodeIfPresent([String].self, forKey: .languages) ?? []
        compilerWasm = try c.decodeIfPresent(String.self, forKey: .compilerWasm)
        linkerWasm = try c.decodeIfPresent(String.self, forKey: .linkerWasm)
        sysroot = try c.decodeIfPresent(String.self, forKey: .sysroot)
        entry = try c.decodeIfPresent(String.self, forKey: .entry)
        targetFormat = try c.decodeIfPresent(String.self, forKey: .targetFormat)
        infoPlistTemplate = try c.decodeIfPresent(String.self, forKey: .infoPlistTemplate)
        entitlementsTemplate = try c.decodeIfPresent(String.self, forKey: .entitlementsTemplate)
        minimumOSVersion = try c.decodeIfPresent(String.self, forKey: .minimumOSVersion)
        sdkSettings = try c.decodeIfPresent(String.self, forKey: .sdkSettings)
        includeDirs = try c.decodeIfPresent([String].self, forKey: .includeDirs) ?? []
        dylibs = try c.decodeIfPresent([String].self, forKey: .dylibs) ?? []
        libraries = try c.decodeIfPresent([String].self, forKey: .libraries) ?? []
        nativeToolchain = try c.decodeIfPresent(String.self, forKey: .nativeToolchain)
    }
}

struct WorkspacePayload: Codable, Equatable, Hashable, Sendable {
    enum Surface: String, Codable, Equatable, Hashable, Sendable {
        case editor
        case webPreview = "web_preview"
        case browser
        case simulator
    }

    struct UserScript: Codable, Equatable, Hashable, Sendable {
        let entry: String
        let runAt: String?

        private enum CodingKeys: String, CodingKey {
            case entry
            case runAt = "run_at"
        }

        init(entry: String, runAt: String? = nil) {
            self.entry = entry
            self.runAt = runAt
        }
    }

    struct ToolDef: Codable, Equatable, Hashable, Sendable {
        let name: String
        let description: String
        let script: String
    }

    struct GrammarDef: Codable, Equatable, Hashable, Sendable {
        let language: String
        let path: String
        let extensions: [String]

        init(language: String, path: String, extensions: [String] = []) {
            self.language = language
            self.path = path
            self.extensions = extensions
        }

        private enum CodingKeys: String, CodingKey {
            case language, path, extensions
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            language = try c.decode(String.self, forKey: .language)
            path = try c.decode(String.self, forKey: .path)
            extensions = try c.decodeIfPresent([String].self, forKey: .extensions) ?? []
        }
    }

    let surface: Surface
    let matchPatterns: [String]
    let userscripts: [UserScript]
    let tools: [ToolDef]
    let devicesFile: String?
    let grammars: [GrammarDef]
    let frontendAssets: [String]
    let themes: [String]

    private enum CodingKeys: String, CodingKey {
        case surface, userscripts, tools, grammars, themes
        case matchPatterns = "match_patterns"
        case devicesFile = "devices_file"
        case frontendAssets = "frontend_assets"
    }

    init(
        surface: Surface,
        matchPatterns: [String] = [],
        userscripts: [UserScript] = [],
        tools: [ToolDef] = [],
        devicesFile: String? = nil,
        grammars: [GrammarDef] = [],
        frontendAssets: [String] = [],
        themes: [String] = []
    ) {
        self.surface = surface
        self.matchPatterns = matchPatterns
        self.userscripts = userscripts
        self.tools = tools
        self.devicesFile = devicesFile
        self.grammars = grammars
        self.frontendAssets = frontendAssets
        self.themes = themes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        surface = try c.decode(Surface.self, forKey: .surface)
        matchPatterns = try c.decodeIfPresent([String].self, forKey: .matchPatterns) ?? []
        userscripts = try c.decodeIfPresent([UserScript].self, forKey: .userscripts) ?? []
        tools = try c.decodeIfPresent([ToolDef].self, forKey: .tools) ?? []
        devicesFile = try c.decodeIfPresent(String.self, forKey: .devicesFile)
        grammars = try c.decodeIfPresent([GrammarDef].self, forKey: .grammars) ?? []
        frontendAssets = try c.decodeIfPresent([String].self, forKey: .frontendAssets) ?? []
        themes = try c.decodeIfPresent([String].self, forKey: .themes) ?? []
    }
}

struct AgentPayload: Codable, Equatable, Hashable, Sendable {
    struct DefaultPolicy: Codable, Equatable, Hashable, Sendable {
        let canWrite: Bool
        let canDelegate: Bool
        let connectors: [String]

        private enum CodingKeys: String, CodingKey {
            case canWrite = "can_write"
            case canDelegate = "can_delegate"
            case connectors
        }

        init(canWrite: Bool = false, canDelegate: Bool = false, connectors: [String] = []) {
            self.canWrite = canWrite
            self.canDelegate = canDelegate
            self.connectors = connectors
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            canWrite = try c.decodeIfPresent(Bool.self, forKey: .canWrite) ?? false
            canDelegate = try c.decodeIfPresent(Bool.self, forKey: .canDelegate) ?? false
            connectors = try c.decodeIfPresent([String].self, forKey: .connectors) ?? []
        }
    }

    let soul: String
    let mascot: String?
    let category: String?
    let defaultPolicy: DefaultPolicy?
    let recommendedComponents: [String]

    private enum CodingKeys: String, CodingKey {
        case soul, mascot, category
        case defaultPolicy = "default_policy"
        case recommendedComponents = "recommended_components"
    }

    init(
        soul: String,
        mascot: String? = nil,
        category: String? = nil,
        defaultPolicy: DefaultPolicy? = nil,
        recommendedComponents: [String] = []
    ) {
        self.soul = soul
        self.mascot = mascot
        self.category = category
        self.defaultPolicy = defaultPolicy
        self.recommendedComponents = recommendedComponents
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        soul = try c.decode(String.self, forKey: .soul)
        mascot = try c.decodeIfPresent(String.self, forKey: .mascot)
        category = try c.decodeIfPresent(String.self, forKey: .category)
        defaultPolicy = try c.decodeIfPresent(DefaultPolicy.self, forKey: .defaultPolicy)
        recommendedComponents = try c.decodeIfPresent([String].self, forKey: .recommendedComponents) ?? []
    }
}

struct BundlePayload: Codable, Equatable, Hashable, Sendable {
    struct Entry: Codable, Equatable, Hashable, Sendable {
        let path: String
        let optional: Bool

        init(path: String, optional: Bool = false) {
            self.path = path
            self.optional = optional
        }

        private enum CodingKeys: String, CodingKey {
            case path, optional
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            path = try c.decode(String.self, forKey: .path)
            optional = try c.decodeIfPresent(Bool.self, forKey: .optional) ?? false
        }
    }

    let components: [Entry]
}

// MARK: - SemVer Helper

struct ComponentSemVer: Comparable, Equatable, Hashable, Sendable {
    let major: Int
    let minor: Int
    let patch: Int
    let prerelease: String?
    let build: String?

    static func parse(_ raw: String) -> ComponentSemVer? {
        guard !raw.isEmpty, raw.utf8.count <= 64 else { return nil }
        var rest = raw[...]
        var build: String?
        if let plus = rest.firstIndex(of: "+") {
            let b = String(rest[rest.index(after: plus)...])
            guard !b.isEmpty, isValidIdentifiers(b, forbidLeadingZeroNumeric: false) else { return nil }
            build = b
            rest = rest[..<plus]
        }
        var prerelease: String?
        if let hyphen = rest.firstIndex(of: "-") {
            let p = String(rest[rest.index(after: hyphen)...])
            guard !p.isEmpty, isValidIdentifiers(p, forbidLeadingZeroNumeric: true) else { return nil }
            prerelease = p
            rest = rest[..<hyphen]
        }
        let core = rest.split(separator: ".", omittingEmptySubsequences: false)
        guard core.count == 3 else { return nil }
        guard let major = parseNumericCore(core[0]),
              let minor = parseNumericCore(core[1]),
              let patch = parseNumericCore(core[2]) else {
            return nil
        }
        return ComponentSemVer(major: major, minor: minor, patch: patch, prerelease: prerelease, build: build)
    }

    private static func parseNumericCore(_ s: Substring) -> Int? {
        guard !s.isEmpty, s.allSatisfy({ $0 >= "0" && $0 <= "9" }) else { return nil }
        if s.count > 1 && s.first == "0" { return nil }
        return Int(s)
    }

    private static func isValidIdentifiers(_ text: String, forbidLeadingZeroNumeric: Bool) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return false }
        for part in parts {
            guard !part.isEmpty else { return false }
            let validChars = part.allSatisfy { ch in
                (ch >= "0" && ch <= "9") || (ch >= "A" && ch <= "Z") || (ch >= "a" && ch <= "z") || ch == "-"
            }
            guard validChars else { return false }
            if forbidLeadingZeroNumeric && part.count > 1 && part.first == "0" && part.allSatisfy({ $0 >= "0" && $0 <= "9" }) {
                return false
            }
        }
        return true
    }

    static func < (lhs: ComponentSemVer, rhs: ComponentSemVer) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil): return false
        case (_?, nil): return true
        case (nil, _?): return false
        case let (l?, r?): return l < r
        }
    }
}

// MARK: - Unified Component Manifest

struct ComponentManifest: Codable, Equatable, Hashable, Sendable {
    let format: String
    let id: String
    let name: String
    let version: String
    let summary: String
    let author: String?
    let license: String?
    let homepage: String?
    let minSaugerVersion: String
    let requiresHost: [ComponentHostCapability]
    let dependencies: [String]
    let permissions: [ComponentPermission]
    let secrets: [ComponentSecretSlot]
    let checksums: String?

    let skill: SkillPayload?
    let mcp: MCPPayload?
    let runtime: RuntimePayload?
    let toolchain: ToolchainPayload?
    let workspace: WorkspacePayload?
    let agent: AgentPayload?
    let bundle: BundlePayload?

    private enum CodingKeys: String, CodingKey {
        case format, id, name, version, summary, author, license, homepage
        case minSaugerVersion = "min_sauger_version"
        case requiresHost = "requires_host"
        case dependencies, permissions, secrets, checksums
        case skill, mcp, runtime, toolchain, workspace, agent, bundle
    }

    init(
        format: String,
        id: String,
        name: String,
        version: String,
        summary: String,
        author: String? = nil,
        license: String? = nil,
        homepage: String? = nil,
        minSaugerVersion: String = "1.2.0",
        requiresHost: [ComponentHostCapability] = [],
        dependencies: [String] = [],
        permissions: [ComponentPermission] = [],
        secrets: [ComponentSecretSlot] = [],
        checksums: String? = nil,
        skill: SkillPayload? = nil,
        mcp: MCPPayload? = nil,
        runtime: RuntimePayload? = nil,
        toolchain: ToolchainPayload? = nil,
        workspace: WorkspacePayload? = nil,
        agent: AgentPayload? = nil,
        bundle: BundlePayload? = nil
    ) {
        self.format = format
        self.id = id
        self.name = name
        self.version = version
        self.summary = summary
        self.author = author
        self.license = license
        self.homepage = homepage
        self.minSaugerVersion = minSaugerVersion
        self.requiresHost = requiresHost
        self.dependencies = dependencies
        self.permissions = permissions
        self.secrets = secrets
        self.checksums = checksums
        self.skill = skill
        self.mcp = mcp
        self.runtime = runtime
        self.toolchain = toolchain
        self.workspace = workspace
        self.agent = agent
        self.bundle = bundle
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decode(String.self, forKey: .format)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        version = try c.decode(String.self, forKey: .version)
        summary = try c.decode(String.self, forKey: .summary)
        author = try c.decodeIfPresent(String.self, forKey: .author)
        license = try c.decodeIfPresent(String.self, forKey: .license)
        homepage = try c.decodeIfPresent(String.self, forKey: .homepage)
        minSaugerVersion = try c.decode(String.self, forKey: .minSaugerVersion)
        requiresHost = try c.decodeIfPresent([ComponentHostCapability].self, forKey: .requiresHost) ?? []
        dependencies = try c.decodeIfPresent([String].self, forKey: .dependencies) ?? []
        permissions = try c.decodeIfPresent([ComponentPermission].self, forKey: .permissions) ?? []
        secrets = try c.decodeIfPresent([ComponentSecretSlot].self, forKey: .secrets) ?? []
        checksums = try c.decodeIfPresent(String.self, forKey: .checksums)
        skill = try c.decodeIfPresent(SkillPayload.self, forKey: .skill)
        mcp = try c.decodeIfPresent(MCPPayload.self, forKey: .mcp)
        runtime = try c.decodeIfPresent(RuntimePayload.self, forKey: .runtime)
        toolchain = try c.decodeIfPresent(ToolchainPayload.self, forKey: .toolchain)
        workspace = try c.decodeIfPresent(WorkspacePayload.self, forKey: .workspace)
        agent = try c.decodeIfPresent(AgentPayload.self, forKey: .agent)
        bundle = try c.decodeIfPresent(BundlePayload.self, forKey: .bundle)
    }

    var kind: ComponentPackageKind? {
        ComponentPackageKind.fromFormat(format)
    }

    var domain: ComponentDomain? {
        kind?.domain
    }

    var hasExecutablePayload: Bool {
        if runtime != nil { return true }
        if let mcp, mcp.transport == .wasi || mcp.transport == .js { return true }
        if let toolchain {
            switch toolchain.role {
            case .wasiCompiler, .linter, .nativeDylib:
                return true
            case .sdk, .toolchainHeaders, .packager:
                return false
            }
        }
        if let workspace {
            return !workspace.userscripts.isEmpty || !workspace.tools.isEmpty || !workspace.frontendAssets.isEmpty
        }
        return false
    }

    /// Relative paths that must point to regular files inside the component package.
    var referencedFilePaths: [String] {
        var paths = [String]()
        if let skill {
            paths.append(skill.entry)
            paths.append(contentsOf: skill.references)
        }
        if let mcp, let entry = mcp.entry {
            paths.append(entry)
        }
        if let runtime {
            paths.append(runtime.wasm)
            if let sysroot = runtime.sysroot { paths.append(sysroot) }
        }
        if let toolchain {
            if let v = toolchain.compilerWasm { paths.append(v) }
            if let v = toolchain.linkerWasm { paths.append(v) }
            if let v = toolchain.sysroot { paths.append(v) }
            if let v = toolchain.entry { paths.append(v) }
            if let v = toolchain.infoPlistTemplate { paths.append(v) }
            if let v = toolchain.entitlementsTemplate { paths.append(v) }
            if let v = toolchain.sdkSettings { paths.append(v) }
            paths.append(contentsOf: toolchain.dylibs)
            paths.append(contentsOf: toolchain.libraries)
        }
        if let workspace {
            paths.append(contentsOf: workspace.userscripts.map(\.entry))
            paths.append(contentsOf: workspace.tools.map(\.script))
            if let v = workspace.devicesFile { paths.append(v) }
            paths.append(contentsOf: workspace.grammars.map(\.path))
            paths.append(contentsOf: workspace.frontendAssets)
            paths.append(contentsOf: workspace.themes)
        }
        if let agent {
            paths.append(agent.soul)
        }
        return paths
    }

    /// Relative paths that may point to either a file or a directory inside the package.
    var referencedFlexiblePaths: [String] {
        var paths = [String]()
        if let skill {
            paths.append(contentsOf: skill.templates.map(\.path))
        }
        if let toolchain {
            paths.append(contentsOf: toolchain.includeDirs)
            if let nt = toolchain.nativeToolchain {
                paths.append(nt)
            }
        }
        return paths
    }

    /// Relative paths expected to carry valid WebAssembly (`\0asm`) binaries.
    var expectedWasmPaths: [String] {
        var paths = [String]()
        if let runtime, runtime.engine == .wasi {
            paths.append(runtime.wasm)
        }
        if let mcp, mcp.transport == .wasi, let entry = mcp.entry, entry.lowercased().hasSuffix(".wasm") {
            paths.append(entry)
        }
        if let toolchain, toolchain.role == .wasiCompiler {
            if let c = toolchain.compilerWasm, c.lowercased().hasSuffix(".wasm") { paths.append(c) }
            if let l = toolchain.linkerWasm, l.lowercased().hasSuffix(".wasm") { paths.append(l) }
        }
        return paths
    }

    // MARK: - Strict Decoding & Validation

    private static let forbiddenSecretFieldNames: Set<String> = [
        "value", "secret", "token", "password", "passwd",
        "api_key", "apikey", "access_token", "private_key",
        "bearer", "credential", "credentials"
    ]

    private static let reservedIDs: Set<String> = [
        "con", "prn", "aux", "nul", "components", "sauger", "builtin", "system", "default"
    ]

    static func decode(from data: Data, expectedFileName: String? = nil) throws -> ComponentManifest {
        guard data.count <= 512 * 1024 else {
            throw Failure("组件清单体积超过 512 KiB 安全上限")
        }
        let rawObj: Any
        do {
            rawObj = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw Failure("组件清单 JSON 语法无效：\(error.localizedDescription)")
        }
        guard let dict = rawObj as? [String: Any] else {
            throw Failure("组件清单顶层必须是 JSON 对象")
        }

        // Security gate 1: reject any plaintext secret field anywhere in the JSON object.
        try validateNoPlaintextSecretFields(dict, path: "$")

        // Security gate 2: strictly ensure `secrets` entries only carry `key`, `label`, `required`.
        if let rawSecrets = dict["secrets"] as? [Any] {
            let allowedSlotFields: Set<String> = ["key", "label", "required"]
            for (idx, item) in rawSecrets.enumerated() {
                guard let slotDict = item as? [String: Any] else {
                    throw Failure("secrets[\(idx)] 必须是 JSON 对象")
                }
                let unknown = Set(slotDict.keys).subtracting(allowedSlotFields)
                if !unknown.isEmpty {
                    throw Failure("secrets[\(idx)] 包含不允许的字段（禁止携带明文值）：\(unknown.sorted().joined(separator: ", "))")
                }
            }
        }

        let manifest: ComponentManifest
        do {
            manifest = try JSONDecoder().decode(ComponentManifest.self, from: data)
        } catch {
            throw Failure("组件清单字段解析失败（可能包含未知权限、宿主能力或类型错误）：\(error.localizedDescription)")
        }
        try manifest.validate(expectedFileName: expectedFileName)
        return manifest
    }

    private static func validateNoPlaintextSecretFields(_ node: Any, path: String) throws {
        if let dict = node as? [String: Any] {
            for (key, value) in dict {
                let lowered = key.lowercased()
                if forbiddenSecretFieldNames.contains(lowered) {
                    throw Failure("组件清单禁止包含明文密钥字段 \(path).\(key)")
                }
                try validateNoPlaintextSecretFields(value, path: "\(path).\(key)")
            }
        } else if let array = node as? [Any] {
            for (idx, item) in array.enumerated() {
                try validateNoPlaintextSecretFields(item, path: "\(path)[\(idx)]")
            }
        }
    }

    static func isValidComponentID(_ raw: String) -> Bool {
        guard (3...64).contains(raw.count), !raw.contains(".."), !reservedIDs.contains(raw) else {
            return false
        }
        let bytes = Array(raw.utf8)
        func isAlnum(_ b: UInt8) -> Bool {
            (b >= 97 && b <= 122) || (b >= 48 && b <= 57) // a-z, 0-9
        }
        func isMid(_ b: UInt8) -> Bool {
            isAlnum(b) || b == 46 || b == 95 || b == 45 // . _ -
        }
        guard let first = bytes.first, let last = bytes.last, isAlnum(first), isAlnum(last) else {
            return false
        }
        return bytes.allSatisfy(isMid)
    }

    static func isValidAlias(_ raw: String) -> Bool {
        guard (1...63).contains(raw.count) else { return false }
        let bytes = Array(raw.utf8)
        func isAlnum(_ b: UInt8) -> Bool {
            (b >= 97 && b <= 122) || (b >= 48 && b <= 57)
        }
        guard let first = bytes.first, isAlnum(first) else { return false }
        return bytes.allSatisfy { isAlnum($0) || $0 == 95 || $0 == 45 }
    }

    static func isValidSecretKey(_ raw: String) -> Bool {
        guard (2...64).contains(raw.count) else { return false }
        let bytes = Array(raw.utf8)
        guard let first = bytes.first, first >= 65 && first <= 90 else { return false } // A-Z
        return bytes.allSatisfy { ($0 >= 65 && $0 <= 90) || ($0 >= 48 && $0 <= 57) || $0 == 95 }
    }

    @discardableResult
    static func validateRelativePath(_ raw: String, fieldName: String = "path") throws -> String {
        guard !raw.isEmpty,
              !raw.hasPrefix("/"),
              !raw.hasSuffix("/"),
              !raw.contains("\\"),
              !raw.contains(":"),
              !raw.contains("\0"),
              raw.utf8.count <= 512,
              raw.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw Failure("清单字段 \(fieldName) 包含非法路径（禁止绝对路径、反斜杠或控制字符）：\(raw)")
        }
        let parts = raw.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty else {
            throw Failure("清单字段 \(fieldName) 路径不能为空")
        }
        for part in parts {
            guard !part.isEmpty, part != ".", part != ".." else {
                throw Failure("清单字段 \(fieldName) 检测到路径穿越：\(raw)")
            }
        }
        return raw
    }

    @discardableResult
    static func validateHTTPSURL(_ raw: String, fieldName: String) throws -> URLComponents {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed == raw,
              trimmed.utf8.count <= 2048,
              trimmed.rangeOfCharacter(from: .controlCharacters.union(.whitespacesAndNewlines)) == nil,
              let comps = URLComponents(string: trimmed),
              comps.scheme?.lowercased() == "https",
              let host = comps.host, !host.isEmpty else {
            throw Failure("\(fieldName) 必须是有效的 HTTPS 地址：\(raw)")
        }
        guard comps.user == nil && comps.password == nil else {
            throw Failure("\(fieldName) 禁止携带用户名或明文密码（userinfo）")
        }
        return comps
    }

    func validate(expectedFileName: String? = nil) throws {
        guard let kind = ComponentPackageKind.fromFormat(format) else {
            throw Failure("不支持的组件 format 魔数：\(format)")
        }
        if let expectedFileName {
            guard let expectedKind = ComponentPackageKind.fromManifestFileName(expectedFileName) else {
                throw Failure("不支持的组件清单文件名：\(expectedFileName)")
            }
            guard expectedKind == kind else {
                throw Failure("format 字段与文件名不匹配（文件：\(expectedFileName)，期望：\(expectedKind.expectedFormat)，实际：\(format)）")
            }
        }

        guard Self.isValidComponentID(id) else {
            throw Failure("组件 id 格式不合法（仅允许 3–64 位小写字母、数字及 ._- 且首尾为字母数字）：\(id)")
        }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, trimmedName.count <= 120,
              name.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw Failure("组件 name 必须为非空文本（≤120 字符）")
        }

        guard ComponentSemVer.parse(version) != nil else {
            throw Failure("组件 version 不是合法 SemVer：\(version)")
        }

        let trimmedSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSummary.isEmpty, trimmedSummary.count <= 160 else {
            throw Failure("组件 summary 必须为非空文本（≤160 字符）")
        }

        guard ComponentSemVer.parse(minSaugerVersion) != nil else {
            throw Failure("min_sauger_version 不是合法 SemVer：\(minSaugerVersion)")
        }

        if let homepage, !homepage.isEmpty {
            try Self.validateHTTPSURL(homepage, fieldName: "homepage")
        }

        for dep in dependencies {
            guard Self.isValidComponentID(dep), dep != id else {
                throw Failure("dependencies 包含非法或自引用组件 id：\(dep)")
            }
        }

        var seenSecrets = Set<String>()
        for slot in secrets {
            guard Self.isValidSecretKey(slot.key) else {
                throw Failure("secrets 键名非法（需大写字母开头且仅含 A-Z/0-9/_）：\(slot.key)")
            }
            guard !slot.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw Failure("secrets[\(slot.key)] 缺少显示标签 label")
            }
            guard seenSecrets.insert(slot.key).inserted else {
                throw Failure("secrets 存在重复键名：\(slot.key)")
            }
        }

        if let checksums {
            try Self.validateRelativePath(checksums, fieldName: "checksums")
        }

        // Ensure exactly the payload matching `kind` is present.
        let presentPayloads: [ComponentPackageKind] = [
            skill != nil ? .skill : nil,
            mcp != nil ? .mcp : nil,
            runtime != nil ? .runtime : nil,
            toolchain != nil ? .toolchain : nil,
            workspace != nil ? .workspace : nil,
            agent != nil ? .agent : nil,
            bundle != nil ? .bundle : nil
        ].compactMap { $0 }

        guard presentPayloads == [kind] else {
            throw Failure("清单主体字段与 \(kind.rawValue) 域不匹配（需且仅需提供 \(kind.rawValue) 对象）")
        }

        switch kind {
        case .skill:
            try validateSkillPayload(skill!)
        case .mcp:
            try validateMCPPayload(mcp!, declaredSecrets: seenSecrets)
        case .runtime:
            try validateRuntimePayload(runtime!)
        case .toolchain:
            try validateToolchainPayload(toolchain!)
        case .workspace:
            try validateWorkspacePayload(workspace!)
        case .agent:
            try validateAgentPayload(agent!)
        case .bundle:
            try validateBundlePayload(bundle!)
        }
    }

    private func validateSkillPayload(_ payload: SkillPayload) throws {
        try Self.validateRelativePath(payload.entry, fieldName: "skill.entry")
        for ref in payload.references {
            try Self.validateRelativePath(ref, fieldName: "skill.references")
        }
        for tpl in payload.templates {
            guard !tpl.id.isEmpty, !tpl.title.isEmpty else {
                throw Failure("skill.templates 条目缺少 id 或 title")
            }
            try Self.validateRelativePath(tpl.path, fieldName: "skill.templates.path")
        }
    }

    private func validateMCPPayload(_ payload: MCPPayload, declaredSecrets: Set<String>) throws {
        guard Self.isValidAlias(payload.alias) else {
            throw Failure("mcp.alias 格式不合法：\(payload.alias)")
        }
        if let timeout = payload.timeoutSeconds, !(1...600).contains(timeout) {
            throw Failure("mcp.timeout_seconds 需在 1–600 秒之间")
        }
        if let mem = payload.memoryLimitMB, !(16...4096).contains(mem) {
            throw Failure("mcp.memory_limit_mb 需在 16–4096 MiB 之间")
        }
        switch payload.transport {
        case .streamableHTTP:
            guard let endpoint = payload.endpoint else {
                throw Failure("streamable_http 模式 MCP 必须提供 https endpoint")
            }
            let comps = try Self.validateHTTPSURL(endpoint, fieldName: "mcp.endpoint")
            guard permissions.contains(.network) else {
                throw Failure("远端 streamable_http MCP 必须在 permissions 中声明 network")
            }
            if !payload.allowedHosts.isEmpty {
                let hostLower = (comps.host ?? "").lowercased()
                let allowedLower = Set(payload.allowedHosts.map { $0.lowercased() })
                guard allowedLower.contains(hostLower) else {
                    throw Failure("mcp.endpoint 主机 \(hostLower) 未包含在 allowed_hosts 白名单中")
                }
            }
            if let auth = payload.auth, auth.type == .bearer || auth.type == .header {
                guard let key = auth.secretKey, declaredSecrets.contains(key) else {
                    throw Failure("mcp.auth.secret_key 必须在顶层 secrets 槽位中声明")
                }
            }
        case .wasi:
            guard requiresHost.contains(.wasi) else {
                throw Failure("wasi 模式 MCP 必须在 requires_host 中声明 wasi")
            }
            guard let entry = payload.entry else {
                throw Failure("wasi 模式 MCP 必须指定 entry 文件路径")
            }
            try Self.validateRelativePath(entry, fieldName: "mcp.entry")
        case .js:
            guard let entry = payload.entry else {
                throw Failure("js 模式 MCP 必须指定 entry 文件路径")
            }
            try Self.validateRelativePath(entry, fieldName: "mcp.entry")
        }
    }

    private func validateRuntimePayload(_ payload: RuntimePayload) throws {
        guard !payload.language.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Failure("runtime.language 不能为空")
        }
        if payload.engine == .wasi {
            guard requiresHost.contains(.wasi) else {
                throw Failure("WASI 运行时必须在 requires_host 中声明 wasi")
            }
        }
        try Self.validateRelativePath(payload.wasm, fieldName: "runtime.wasm")
        if let sysroot = payload.sysroot {
            try Self.validateRelativePath(sysroot, fieldName: "runtime.sysroot")
        }
        guard !payload.commands.isEmpty,
              payload.commands.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw Failure("runtime.commands 必须提供至少一个命令名")
        }
        if let timeout = payload.defaultTimeoutSeconds, !(1...3600).contains(timeout) {
            throw Failure("runtime.default_timeout_seconds 需在 1–3600 秒之间")
        }
        if let mem = payload.memoryLimitMB, !(16...8192).contains(mem) {
            throw Failure("runtime.memory_limit_mb 需在 16–8192 MiB 之间")
        }
    }

    private func validateToolchainPayload(_ payload: ToolchainPayload) throws {
        switch payload.role {
        case .wasiCompiler:
            guard requiresHost.contains(.wasi) else {
                throw Failure("wasi_compiler 工具链必须在 requires_host 中声明 wasi")
            }
            guard let compiler = payload.compilerWasm else {
                throw Failure("wasi_compiler 必须指定 compiler_wasm")
            }
            try Self.validateRelativePath(compiler, fieldName: "toolchain.compiler_wasm")
            if let linker = payload.linkerWasm {
                try Self.validateRelativePath(linker, fieldName: "toolchain.linker_wasm")
            }
            if let sysroot = payload.sysroot {
                try Self.validateRelativePath(sysroot, fieldName: "toolchain.sysroot")
            }
        case .linter:
            guard let entry = payload.entry else {
                throw Failure("linter 工具链必须指定 entry")
            }
            try Self.validateRelativePath(entry, fieldName: "toolchain.entry")
        case .packager:
            if let p = payload.infoPlistTemplate {
                try Self.validateRelativePath(p, fieldName: "toolchain.info_plist_template")
            }
            if let e = payload.entitlementsTemplate {
                try Self.validateRelativePath(e, fieldName: "toolchain.entitlements_template")
            }
        case .nativeDylib:
            guard requiresHost.contains(.keychainSign) && requiresHost.contains(.nativeDylibResign) else {
                throw Failure("native_dylib 工具链必须在 requires_host 中同时声明 keychain_sign 与 native_dylib_resign")
            }
            guard !payload.resolvedNativeLibraries.isEmpty else {
                throw Failure("native_dylib 工具链必须声明至少一个 libraries（或 dylibs）路径")
            }
            for lib in payload.libraries {
                try Self.validateRelativePath(lib, fieldName: "toolchain.libraries")
            }
            for d in payload.dylibs {
                try Self.validateRelativePath(d, fieldName: "toolchain.dylibs")
            }
            if let nt = payload.nativeToolchain {
                try Self.validateRelativePath(nt, fieldName: "toolchain.native_toolchain")
            }
        case .sdk:
            if let settings = payload.sdkSettings {
                try Self.validateRelativePath(settings, fieldName: "toolchain.sdk_settings")
            }
        case .toolchainHeaders:
            for dir in payload.includeDirs {
                try Self.validateRelativePath(dir, fieldName: "toolchain.include_dirs")
            }
        }
    }

    private func validateWorkspacePayload(_ payload: WorkspacePayload) throws {
        for pattern in payload.matchPatterns {
            guard !pattern.isEmpty, pattern.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw Failure("workspace.match_patterns 包含非法匹配模式")
            }
        }
        for s in payload.userscripts {
            try Self.validateRelativePath(s.entry, fieldName: "workspace.userscripts.entry")
        }
        for t in payload.tools {
            guard !t.name.isEmpty, !t.description.isEmpty else {
                throw Failure("workspace.tools 缺少 name 或 description")
            }
            try Self.validateRelativePath(t.script, fieldName: "workspace.tools.script")
        }
        if let dev = payload.devicesFile {
            try Self.validateRelativePath(dev, fieldName: "workspace.devices_file")
        }
        for g in payload.grammars {
            try Self.validateRelativePath(g.path, fieldName: "workspace.grammars.path")
        }
        for asset in payload.frontendAssets {
            try Self.validateRelativePath(asset, fieldName: "workspace.frontend_assets")
        }
        for theme in payload.themes {
            try Self.validateRelativePath(theme, fieldName: "workspace.themes")
        }
    }

    private func validateAgentPayload(_ payload: AgentPayload) throws {
        try Self.validateRelativePath(payload.soul, fieldName: "agent.soul")
        if let policy = payload.defaultPolicy {
            guard !policy.canWrite && !policy.canDelegate && policy.connectors.isEmpty else {
                throw Failure("agent.default_policy 不允许默认开启写权限、委派权限或联网连接器")
            }
        }
        for comp in payload.recommendedComponents {
            guard Self.isValidComponentID(comp) else {
                throw Failure("agent.recommended_components 包含非法组件 id：\(comp)")
            }
        }
    }

    private func validateBundlePayload(_ payload: BundlePayload) throws {
        guard !payload.components.isEmpty else {
            throw Failure("bundle.components 至少需要包含一个子组件")
        }
        var seenPaths = Set<String>()
        for entry in payload.components {
            let clean = try Self.validateRelativePath(entry.path, fieldName: "bundle.components.path")
            guard seenPaths.insert(clean.lowercased()).inserted else {
                throw Failure("bundle.components 存在重复路径：\(clean)")
            }
        }
    }
}

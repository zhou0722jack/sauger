import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Generates and validates clickable in-app file share links (`sauger-share://file?...`)
/// for authorized project files and build artifacts.
///
/// Security & version-pinning invariants:
/// - Never embeds absolute device paths, uploads files, or creates public URLs.
/// - Every link pins `path`, `scope`, `ws` (workspace directory fingerprint token), and
///   `sha256` (exact file content digest). Missing `scope`, `ws`, or `sha256` is rejected
///   and never matches an arbitrary workspace.
/// - Re-validates workspace scope, directory identity, secret exclusions, symlinks,
///   hardlinks, existence, regular-file readability, and exact SHA-256 on every tap so
///   worktree switches, same-name directory replacements, moved/deleted files, or
///   overwritten same-name artifacts never silently share a different file.
/// - Streams the verified target into an isolated temporary snapshot preserving the exact
///   filename and extension so iOS/iPadOS `UIActivityViewController` receives the real file.
enum FileShareLink {
    static let scheme = "sauger-share"
    static let host = "file"
    static let toolName = "create_file_share_link"
    static let maxFileBytes: Int64 = 512 << 20
    static let maxPathBytes = 1024
    static let maxTitleBytes = 256
    static let maxURLBytes = 4096
    static let workspaceTokenHexLength = 24

    private static let fm = FileManager.default

    private static let forbiddenPathNames: Set<String> = [
        ".git", ".build", "node_modules", ".ssh", ".aws", ".gnupg", ".netrc",
        "id_rsa", "id_ed25519", "credentials", "auth.json", ".npmrc", ".git-credentials"
    ]

    private static let forbiddenFileSuffixes: [String] = [
        ".key", ".p12", ".pem", ".mobileprovision", ".pfx"
    ]

    private static let trailingSentencePunctuation: Set<Character> = [
        "。", "！", "？", "；", "，", "、", ".", ",", "!", "?", ";"
    ]

    private static let queryValueAllowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()

    /// Parsed in-app share target extracted from a `sauger-share://file?...` URL.
    /// All four identity fields (`path`, `scope`, `workspaceToken`, `sha256`) are required
    /// so incomplete links never silently match another workspace or replaced artifact.
    struct Target: Codable, Equatable, Hashable, Sendable {
        let path: String
        let scope: String
        let workspaceToken: String
        let sha256: String
    }

    /// Captures the active chat and workspace identity at tap time so any chat,
    /// Bot, worker-view, or worktree switch while preparing the share sheet aborts
    /// presentation and cleans up the temporary snapshot.
    struct SessionStamp: Equatable, Sendable {
        let conversationID: String?
        let botID: String?
        let workerRouteID: String?
        let scopeID: String
        let canonicalRootPath: String
        let workspaceToken: String
    }

    /// Platform-neutral rectangle used to calculate safe iPad/split-screen share popover anchors.
    struct PopoverRect: Equatable, Sendable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double
    }

    /// Validated local file metadata within an authorized workspace or build artifact root.
    struct ValidatedFile: Equatable, Sendable {
        let relativePath: String
        let url: URL
        let anchorRoot: URL
        let fileName: String
        let byteCount: Int64
        let sha256: String
        let isBuildArtifact: Bool
    }

    /// Output returned by `FileShareLink.create(...)` and serialized by `create_file_share_link`.
    struct LinkResult: Equatable, Sendable {
        let target: Target
        let title: String
        let fileName: String
        let byteCount: Int64
        let sha256: String
        let urlString: String
        let markdown: String
        let isBuildArtifact: Bool
    }

    /// Isolated temporary copy of a verified file, preserving the exact filename and
    /// extension for native iOS/iPadOS sharing. Removed on `cleanup()` or `deinit`.
    final class Snapshot: Identifiable, Sendable {
        let id = UUID()
        let url: URL
        let fileName: String
        let relativePath: String
        let byteCount: Int64
        let sha256: String
        private let directory: URL

        fileprivate init(
            url: URL,
            directory: URL,
            fileName: String,
            relativePath: String,
            byteCount: Int64,
            sha256: String
        ) {
            self.url = url
            self.directory = directory
            self.fileName = fileName
            self.relativePath = relativePath
            self.byteCount = byteCount
            self.sha256 = sha256
        }

        func cleanup() {
            try? FileManager.default.removeItem(at: directory)
        }

        deinit {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    // MARK: - Model Tool Contract & Guidance

    static let toolGuidance = """
    Share existing authorized project files or build artifacts using create_file_share_link(path, title?, expected_sha256?). For build artifacts with a known artifact_sha256, pass expected_sha256 to pin the exact version. Place the returned Markdown link directly inline in prose using the filename or a concise title. Keep sentence-ending punctuation outside the link and do not add extra "点击分享" text, buttons, or cards. Links stay local, bind to the current worktree and file SHA-256, never upload files, and open the iOS/iPadOS share sheet on tap.
    """

    static let builtInSkillGuide = """
    使用 create_file_share_link(path, title?, expected_sha256?) 为当前已授权工作空间内的项目文件或构建产物（源码、文档、图片、ZIP、IPA 等）生成可点击的应用内分享链接。
    - path 传工作空间相对路径，或项目构建产物相对路径（如 IPA/NativeBuild-<UUID>/CounterApp.ipa、Builds/NativeBuild-<UUID>/App、NativeBuild-<UUID>/CounterApp.ipa）。
    - title 为可选显示标题；省略时默认使用真实文件名和扩展名。
    - expected_sha256 为可选 64 位小写十六进制 SHA-256；构建产物已知校验值（如 native_build / app_runtime / 038 返回的 artifact_sha256）时建议传入，生成前严格核对版本，避免误链到已被替换的同名旧包。
    - 直接将工具返回的 Markdown 链接嵌入正文句子中，例如：已生成 [CounterApp.ipa](sauger-share://...)。
    - 仅链接文字带下划线，句末标点（如。、.、，、！、？）必须放在链接外部；不要追加“（点击分享）”文案、按钮或卡片。
    - 生成的链接会自动绑定当前工作空间 scope、工作树目录标识与文件 SHA-256。用户点按后才会弹出系统分享面板，取消后可再次点按；若切换工作树/聊天、文件被移动删除、或同名文件/产物被新版本替换，都会明确阻断并提示重新生成链接，绝不静默分享另一文件。
    """

    static var spec: Object {
        Tools.function(
            toolName,
            "Generate a clickable in-app file share link for an existing authorized workspace file or build artifact (source, docs, images, ZIP, IPA, etc.). Pins current workspace scope, worktree identity, and file SHA-256 (optionally verifying expected_sha256 for build artifacts). Never uploads or creates public URLs. Embed the returned Markdown link inline in prose with sentence-ending punctuation outside the link and no extra \"点击分享\" text, buttons, or cards.",
            ["path": "string", "title": "string", "expected_sha256": "string"],
            optional: ["title", "expected_sha256"]
        )
    }

    // MARK: - Popover Geometry Helper

    /// Computes a clamped popover anchor rectangle inside `container` (for iPad full-screen
    /// and split-screen panes) so `UIActivityViewController` anchors to the tapped chat pane
    /// without overflowing off-screen or passing an empty source rect.
    static func popoverAnchorRect(anchor: PopoverRect?, container: PopoverRect) -> PopoverRect {
        let fallback = PopoverRect(
            x: container.x + container.width / 2.0,
            y: container.y + container.height / 2.0,
            width: 1,
            height: 1
        )
        guard container.width > 1, container.height > 1, let anchor,
              anchor.width > 0, anchor.height > 0 else {
            return fallback
        }
        let margin = min(12.0, min(container.width, container.height) / 4.0)
        let safeMinX = container.x + margin
        let safeMinY = container.y + margin
        let safeMaxX = container.x + container.width - margin
        let safeMaxY = container.y + container.height - margin

        let interMinX = max(anchor.x, safeMinX)
        let interMinY = max(anchor.y, safeMinY)
        let interMaxX = min(anchor.x + anchor.width, safeMaxX)
        let interMaxY = min(anchor.y + anchor.height, safeMaxY)
        guard interMaxX > interMinX, interMaxY > interMinY else {
            return fallback
        }

        let targetWidth = min(max(interMaxX - interMinX, 1), 240)
        let targetHeight = min(max(interMaxY - interMinY, 1), 44)
        let maxOriginX = max(safeMinX, safeMaxX - targetWidth)
        let maxOriginY = max(safeMinY, safeMaxY - targetHeight)
        let originX = min(max(interMinX, safeMinX), maxOriginX)
        let midY = (interMinY + interMaxY) / 2.0
        let originY = min(max(midY - targetHeight / 2.0, safeMinY), maxOriginY)
        return PopoverRect(x: originX, y: originY, width: targetWidth, height: targetHeight)
    }

    // MARK: - Scope, Workspace Fingerprint, Digest & Path Validation

    static func scopeID(for workspace: Workspace) -> String {
        switch workspace.mode {
        case .project:
            return ProjectLayout.projectID(for: workspace.root)
        case .botIsolated:
            return BotWorkspace.standaloneScopeID(botID: workspace.root.lastPathComponent)
        }
    }

    /// Computes a short, non-reversible hex token from the workspace root's filesystem
    /// directory fingerprint (`BotWorkspace.directoryFingerprint`) so worktree switches
    /// and same-name directory replacements are caught without exposing raw paths/inodes.
    static func workspaceToken(for workspace: Workspace) throws -> String {
        let fingerprint = try BotWorkspace.directoryFingerprint(workspace.root)
        let full = NativeZip.digest(Data((workspace.mode.rawValue + "|" + fingerprint).utf8))
        return String(full.prefix(workspaceTokenHexLength))
    }

    static func validateScope(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed == raw,
              trimmed.utf8.count <= 256,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0"),
              trimmed != ".",
              trimmed != "..",
              trimmed.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
            throw Failure("分享链接的工作空间标识无效")
        }
        return trimmed
    }

    static func validateHex(_ raw: String, exactLength: Int, label: String) throws -> String {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard cleaned.utf8.count == exactLength,
              cleaned.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw Failure("\(label)格式无效")
        }
        return cleaned
    }

    static func validateSessionUnchanged(origin: SessionStamp, current: SessionStamp?) throws {
        guard let current else {
            throw Failure("原会话或工作空间已不可用，已取消本次分享。")
        }
        guard current.conversationID == origin.conversationID,
              current.botID == origin.botID,
              current.workerRouteID == origin.workerRouteID else {
            throw Failure("当前聊天会话已切换，已取消原会话的文件分享。")
        }
        guard current.scopeID == origin.scopeID,
              current.canonicalRootPath == origin.canonicalRootPath,
              current.workspaceToken == origin.workspaceToken else {
            throw Failure("当前工作空间或工作树已切换，已取消本次分享。")
        }
    }

    static func normalizePath(_ raw: String) throws -> String {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while path.hasPrefix("./") {
            path.removeFirst(2)
        }
        guard !path.isEmpty,
              path != ".",
              path.utf8.count <= maxPathBytes,
              !path.hasPrefix("/"),
              !path.contains("\\"),
              !path.contains(":"),
              !path.contains("\0"),
              path.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
            throw Failure("仅支持已授权工作空间内的相对文件路径")
        }
        let components = path.components(separatedBy: "/")
        guard !components.isEmpty else {
            throw Failure("仅支持已授权工作空间内的相对文件路径")
        }
        for component in components {
            let lower = component.lowercased()
            guard !lower.isEmpty,
                  lower != ".",
                  lower != "..",
                  !lower.hasSuffix(" "),
                  !lower.hasSuffix("."),
                  !forbiddenPathNames.contains(lower),
                  !lower.hasPrefix(".env"),
                  !forbiddenFileSuffixes.contains(where: lower.hasSuffix) else {
                throw Failure("不允许分享该路径或受保护文件")
            }
        }
        return components.joined(separator: "/")
    }

    static func sanitizeTitle(_ raw: String?, fallbackFileName: String) throws -> String {
        guard let raw else { return fallbackFileName }
        let collapsed = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if collapsed.isEmpty { return fallbackFileName }
        guard !collapsed.contains("\0"),
              collapsed.rangeOfCharacter(from: .controlCharacters) == nil,
              collapsed.utf8.count <= maxTitleBytes else {
            throw Failure("分享链接标题包含非法字符或超过 256 字节")
        }
        let (clean, _) = splitTrailingPunctuation(collapsed)
        return clean.isEmpty ? fallbackFileName : clean
    }

    /// Splits trailing sentence punctuation off a share-link display label when the
    /// remaining prefix is non-empty so only the link text carries an underline.
    static func splitTrailingPunctuation(_ text: String) -> (label: String, trailing: String) {
        guard !text.isEmpty else { return ("", "") }
        var end = text.endIndex
        while end > text.startIndex {
            let prev = text.index(before: end)
            if trailingSentencePunctuation.contains(text[prev]) {
                end = prev
            } else {
                break
            }
        }
        guard end > text.startIndex, end < text.endIndex else {
            return (text, "")
        }
        return (String(text[..<end]), String(text[end...]))
    }

    /// Escapes Markdown syntax triggers inside a link label only when needed so
    /// filenames with underscores, brackets, or stars render verbatim and remain
    /// clickable as a single link in `ChatMarkdown`.
    static func escapeMarkdownLabel(_ label: String) -> String {
        let needsDoubleUnderscoreEscape = label.contains("__")
        let needsDoubleStarEscape = label.contains("**")
        var out = ""
        out.reserveCapacity(label.count + 8)
        for char in label {
            switch char {
            case "\\", "[", "]", "`":
                out.append("\\")
                out.append(char)
            case "_" where needsDoubleUnderscoreEscape:
                out.append("\\_")
            case "*" where needsDoubleStarEscape:
                out.append("\\*")
            default:
                out.append(char)
            }
        }
        return out
    }

    // MARK: - URL Encoding & Parsing

    private static func percentEncodeQueryValue(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: queryValueAllowed) ?? value
    }

    static func makeURL(path: String, scope: String, workspaceToken: String, sha256: String) throws -> String {
        let cleanPath = try normalizePath(path)
        let cleanScope = try validateScope(scope)
        let cleanToken = try validateHex(workspaceToken, exactLength: workspaceTokenHexLength, label: "工作空间指纹")
        let cleanDigest = try validateHex(sha256, exactLength: 64, label: "文件 SHA-256")
        let query = "path=\(percentEncodeQueryValue(cleanPath))"
            + "&scope=\(percentEncodeQueryValue(cleanScope))"
            + "&ws=\(cleanToken)"
            + "&sha256=\(cleanDigest)"
        let result = "\(scheme)://\(host)?\(query)"
        guard result.utf8.count <= maxURLBytes else {
            throw Failure("分享链接过长")
        }
        return result
    }

    static func parseURL(_ raw: String) -> Target? {
        guard !raw.isEmpty,
              raw.utf8.count <= maxURLBytes,
              !raw.contains("\\"),
              raw.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
              let components = URLComponents(string: raw),
              components.scheme?.lowercased() == scheme,
              components.host?.lowercased() == host,
              components.path.isEmpty || components.path == "/",
              components.user == nil,
              components.password == nil,
              components.port == nil,
              components.fragment == nil,
              let items = components.queryItems,
              items.count == 4 else {
            return nil
        }

        var pathValue: String?
        var scopeValue: String?
        var wsValue: String?
        var digestValue: String?
        for item in items {
            switch item.name {
            case "path":
                guard pathValue == nil, let value = item.value, !value.isEmpty else { return nil }
                pathValue = value
            case "scope":
                guard scopeValue == nil, let value = item.value, !value.isEmpty else { return nil }
                scopeValue = value
            case "ws":
                guard wsValue == nil, let value = item.value, !value.isEmpty else { return nil }
                wsValue = value
            case "sha256":
                guard digestValue == nil, let value = item.value, !value.isEmpty else { return nil }
                digestValue = value
            default:
                return nil
            }
        }

        guard let rawPath = pathValue,
              let rawScope = scopeValue,
              let rawWS = wsValue,
              let rawDigest = digestValue,
              let cleanPath = try? normalizePath(rawPath),
              let cleanScope = try? validateScope(rawScope),
              let cleanWS = try? validateHex(rawWS, exactLength: workspaceTokenHexLength, label: "工作空间指纹"),
              let cleanDigest = try? validateHex(rawDigest, exactLength: 64, label: "文件 SHA-256") else {
            return nil
        }
        return Target(path: cleanPath, scope: cleanScope, workspaceToken: cleanWS, sha256: cleanDigest)
    }

    // MARK: - Authorized File Resolution & Verification

    private static func isContainerBuildArtifactCandidate(_ normalizedPath: String, in workspace: Workspace) -> Bool {
        guard workspace.mode == .project else { return false }
        let desc = ProjectLayout.descriptor(for: workspace.root)
        guard desc.layout == .containerGit else { return false }
        let parts = normalizedPath.components(separatedBy: "/")
        guard parts.count >= 2,
              parts[0] == ProjectLayout.containerBuildsName || parts[0] == ProjectLayout.containerIPAName,
              parts[1].hasPrefix("NativeBuild-"),
              UUID(uuidString: String(parts[1].dropFirst("NativeBuild-".count))) != nil else {
            return false
        }
        return true
    }

    static func resolveFile(_ rawPath: String, in workspace: Workspace) throws -> ValidatedFile {
        let normalizedPath = try normalizePath(rawPath)
        let resolvedURL: URL
        let anchorRoot: URL
        let isBuildArtifact: Bool

        if isContainerBuildArtifactCandidate(normalizedPath, in: workspace) {
            let artifact = try ProjectArtifacts.resolveArtifact(normalizedPath, for: workspace)
            resolvedURL = artifact.url
            anchorRoot = artifact.anchorRoot
            isBuildArtifact = true
        } else {
            resolvedURL = try workspace.url(normalizedPath)
            anchorRoot = workspace.root
            let first = normalizedPath.components(separatedBy: "/").first ?? ""
            isBuildArtifact = first.hasPrefix("NativeBuild-")
                && UUID(uuidString: String(first.dropFirst("NativeBuild-".count))) != nil
        }

        if ProjectLayout.isSymbolicLink(resolvedURL) {
            throw Failure("不允许分享符号链接文件「\(normalizedPath)」。")
        }
        guard fm.fileExists(atPath: resolvedURL.path) else {
            throw Failure("找不到文件「\(normalizedPath)」，文件可能已被移动或删除。")
        }

        let attrs: [FileAttributeKey: Any]
        do {
            attrs = try fm.attributesOfItem(atPath: resolvedURL.path)
        } catch {
            throw Failure("无法读取文件「\(normalizedPath)」，文件可能不可用或无读取权限。")
        }

        let fileType = attrs[.type] as? FileAttributeType
        if fileType == .typeDirectory {
            throw Failure("仅支持分享单个文件，不能分享目录「\(normalizedPath)」。")
        }
        guard fileType == .typeRegular else {
            throw Failure("文件「\(normalizedPath)」不是可分享的普通文件。")
        }
        #if os(Windows)
        let linkCount = (attrs[.referenceCount] as? NSNumber)?.intValue ?? 1
        #else
        let linkCount = (attrs[.referenceCount] as? NSNumber)?.intValue ?? 0
        #endif
        guard linkCount == 1 else {
            throw Failure("不允许分享硬链接文件「\(normalizedPath)」。")
        }
        guard let size = (attrs[.size] as? NSNumber)?.int64Value,
              (0...maxFileBytes).contains(size) else {
            throw Failure("文件「\(normalizedPath)」超过 512 MiB 分享上限或大小不可用。")
        }

        let fileName = resolvedURL.lastPathComponent
        guard !fileName.isEmpty,
              fileName != ".",
              fileName != "..",
              !fileName.contains("/"),
              !fileName.contains("\\"),
              !fileName.contains(":"),
              fileName.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
            throw Failure("文件名无效，无法分享。")
        }

        let streamed = try streamRead(
            from: resolvedURL,
            anchorRoot: anchorRoot,
            expectedSize: size,
            expectedInode: (attrs[.systemFileNumber] as? NSNumber)?.uint64Value,
            to: nil,
            relativePath: normalizedPath
        )

        return ValidatedFile(
            relativePath: normalizedPath,
            url: resolvedURL,
            anchorRoot: anchorRoot,
            fileName: fileName,
            byteCount: streamed.bytes,
            sha256: streamed.sha256,
            isBuildArtifact: isBuildArtifact
        )
    }

    /// Programmatic entry point (also reusable by downstream modules such as 038)
    /// to generate a verified, version-pinned inline Markdown share link.
    static func create(
        path: String,
        title: String? = nil,
        in workspace: Workspace,
        scope: String? = nil,
        expectedSHA256: String? = nil
    ) throws -> LinkResult {
        let validated = try resolveFile(path, in: workspace)
        if let expectedSHA256, !expectedSHA256.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let expected = try validateHex(expectedSHA256, exactLength: 64, label: "预期 SHA-256")
            guard validated.sha256 == expected else {
                throw Failure("文件「\(validated.relativePath)」的 SHA-256 与预期版本不符，产物可能已被替换，请重新核对后再生成分享链接。")
            }
        }
        let resolvedScope = try validateScope(scope ?? scopeID(for: workspace))
        let wsToken = try workspaceToken(for: workspace)
        let displayTitle = try sanitizeTitle(title, fallbackFileName: validated.fileName)
        let urlString = try makeURL(
            path: validated.relativePath,
            scope: resolvedScope,
            workspaceToken: wsToken,
            sha256: validated.sha256
        )
        let markdown = "[\(escapeMarkdownLabel(displayTitle))](\(urlString))"
        return LinkResult(
            target: Target(
                path: validated.relativePath,
                scope: resolvedScope,
                workspaceToken: wsToken,
                sha256: validated.sha256
            ),
            title: displayTitle,
            fileName: validated.fileName,
            byteCount: validated.byteCount,
            sha256: validated.sha256,
            urlString: urlString,
            markdown: markdown,
            isBuildArtifact: validated.isBuildArtifact
        )
    }

    /// Model tool execution handler for `create_file_share_link`.
    static func run(_ args: Object, workspace: Workspace, scope: String? = nil) throws -> String {
        try Tools.validate(args, against: spec)
        let rawPath = args["path"] as? String ?? ""
        let rawTitle = args["title"] as? String
        let rawExpectedDigest = args["expected_sha256"] as? String
        let created = try create(
            path: rawPath,
            title: rawTitle,
            in: workspace,
            scope: scope,
            expectedSHA256: rawExpectedDigest
        )
        let payload: Object = [
            "markdown": created.markdown,
            "url": created.urlString,
            "title": created.title,
            "path": created.target.path,
            "file_name": created.fileName,
            "bytes": created.byteCount,
            "sha256": created.sha256,
            "scope": created.target.scope,
            "workspace_token": created.target.workspaceToken,
            "is_build_artifact": created.isBuildArtifact
        ]
        return try json(payload)
    }

    // MARK: - Isolated Native Share Snapshot

    /// Re-validates workspace scope, worktree/directory identity, file integrity, and exact
    /// SHA-256, then streams the file into an isolated temporary directory keeping the exact
    /// original filename and extension.
    static func createSnapshot(
        for target: Target,
        in workspace: Workspace,
        activeScope: String? = nil
    ) throws -> Snapshot {
        try Task.checkCancellation()
        guard !target.scope.isEmpty,
              let cleanScope = try? validateScope(target.scope),
              let cleanWS = try? validateHex(target.workspaceToken, exactLength: workspaceTokenHexLength, label: "工作空间指纹"),
              let cleanDigest = try? validateHex(target.sha256, exactLength: 64, label: "文件 SHA-256") else {
            throw Failure("分享链接缺少有效的工作空间或版本校验信息，已阻止分享，请重新生成链接。")
        }

        let currentScope = activeScope ?? scopeID(for: workspace)
        guard cleanScope == currentScope else {
            throw Failure("此分享链接属于原工作空间「\(cleanScope)」，与当前工作空间不一致，已阻止跨工作树/跨空间分享。")
        }

        let currentToken = try workspaceToken(for: workspace)
        guard cleanWS == currentToken else {
            throw Failure("原工作空间或工作树目录已变化或被替换，为避免误分享另一文件已阻止本次分享，请重新生成分享链接。")
        }

        let validated = try resolveFile(target.path, in: workspace)
        guard validated.sha256 == cleanDigest else {
            throw Failure("文件「\(validated.relativePath)」内容已变化或已被同名新版本替换，为避免误分享旧目标已阻止分享，请重新生成分享链接。")
        }

        let stageDir = fm.temporaryDirectory.appendingPathComponent("SaugerShare-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let destination = stageDir.appendingPathComponent(validated.fileName, isDirectory: false)
        do {
            let attrs = try fm.attributesOfItem(atPath: validated.url.path)
            let expectedInode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value
            let copied = try streamRead(
                from: validated.url,
                anchorRoot: validated.anchorRoot,
                expectedSize: validated.byteCount,
                expectedInode: expectedInode,
                to: destination,
                relativePath: validated.relativePath
            )
            guard copied.sha256 == cleanDigest else {
                throw Failure("文件「\(validated.relativePath)」在准备分享期间内容已变化或被替换，已阻止分享，请重新生成分享链接。")
            }
            return Snapshot(
                url: destination,
                directory: stageDir,
                fileName: validated.fileName,
                relativePath: validated.relativePath,
                byteCount: copied.bytes,
                sha256: copied.sha256
            )
        } catch {
            try? fm.removeItem(at: stageDir)
            throw error
        }
    }

    // MARK: - Symlink-Safe Open & Streaming Read/Copy

    #if canImport(Darwin) || canImport(Glibc)
    private static func openConfinedReadOnly(
        url: URL,
        anchorRoot: URL,
        relativePath: String
    ) throws -> Int32 {
        let flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW
        func fail(_ code: Int32) -> Failure {
            if code == ENOENT {
                return Failure("找不到文件「\(relativePath)」，文件可能已被移动或删除。")
            }
            if code == ELOOP {
                return Failure("不允许分享符号链接文件「\(relativePath)」。")
            }
            if code == EACCES || code == EPERM {
                return Failure("无法读取文件「\(relativePath)」，缺少文件读取权限。")
            }
            return Failure("文件「\(relativePath)」当前不可用（errno=\(code)）。")
        }

        let canonicalRoot = anchorRoot.standardizedFileURL.resolvingSymlinksInPath()
        let canonicalFile = url.standardizedFileURL.resolvingSymlinksInPath()
        let relativeComponents = Array(canonicalFile.pathComponents.dropFirst(canonicalRoot.pathComponents.count))
        guard canonicalFile.pathComponents.starts(with: canonicalRoot.pathComponents),
              !relativeComponents.isEmpty,
              relativeComponents.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") }) else {
            throw Failure("文件路径超出当前已授权的工作空间范围。")
        }

        #if canImport(Darwin)
        var rootStat = stat()
        guard lstat(canonicalRoot.path, &rootStat) == 0 else { throw fail(errno) }
        guard (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            throw Failure("当前工作空间目录不可用或已被替换。")
        }
        guard let resolvedRootPtr = realpath(canonicalRoot.path, nil) else { throw fail(errno) }
        defer { free(resolvedRootPtr) }
        var parent = open(resolvedRootPtr, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        #else
        var parent = open(canonicalRoot.path, flags | O_DIRECTORY)
        #endif
        guard parent >= 0 else { throw fail(errno) }
        defer { close(parent) }

        #if canImport(Darwin)
        var openedRootStat = stat()
        guard fstat(parent, &openedRootStat) == 0,
              rootStat.st_dev == openedRootStat.st_dev,
              rootStat.st_ino == openedRootStat.st_ino else {
            throw Failure("读取文件时工作空间目录被替换。")
        }
        #endif

        for part in relativeComponents.dropLast() {
            let child = openat(parent, part, flags | O_DIRECTORY)
            guard child >= 0 else { throw fail(errno) }
            close(parent)
            parent = child
        }
        let fd = openat(parent, relativeComponents.last!, flags)
        guard fd >= 0 else { throw fail(errno) }
        return fd
    }

    private static func validateOpenDescriptor(
        _ fd: Int32,
        url: URL,
        expectedSize: Int64,
        expectedInode: UInt64?,
        relativePath: String
    ) throws {
        var opened = stat()
        var current = stat()
        guard fstat(fd, &opened) == 0,
              lstat(url.path, &current) == 0,
              (opened.st_mode & S_IFMT) == S_IFREG,
              opened.st_nlink == 1,
              Int64(opened.st_size) == expectedSize,
              opened.st_dev == current.st_dev,
              opened.st_ino == current.st_ino,
              expectedInode == nil || expectedInode == UInt64(opened.st_ino) else {
            throw Failure("文件「\(relativePath)」已变化、已被替换或不是可分享的普通文件，请重试。")
        }
    }
    #endif

    private static func streamRead(
        from sourceURL: URL,
        anchorRoot: URL,
        expectedSize: Int64,
        expectedInode: UInt64?,
        to destinationURL: URL?,
        relativePath: String
    ) throws -> (bytes: Int64, sha256: String) {
        let reader: FileHandle
        #if canImport(Darwin) || canImport(Glibc)
        let fd = try openConfinedReadOnly(url: sourceURL, anchorRoot: anchorRoot, relativePath: relativePath)
        reader = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try validateOpenDescriptor(
            fd,
            url: sourceURL,
            expectedSize: expectedSize,
            expectedInode: expectedInode,
            relativePath: relativePath
        )
        let writer: FileHandle?
        if let destinationURL {
            let outFD = open(destinationURL.path, O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_CREAT | O_EXCL, 0o600)
            guard outFD >= 0 else {
                throw Failure("准备分享副本失败（errno=\(errno)），请检查设备可用空间。")
            }
            writer = FileHandle(fileDescriptor: outFD, closeOnDealloc: true)
        } else {
            writer = nil
        }
        #else
        reader = try FileHandle(forReadingFrom: sourceURL)
        let writer: FileHandle?
        if let destinationURL {
            try Data().write(to: destinationURL, options: .withoutOverwriting)
            writer = try FileHandle(forWritingTo: destinationURL)
        } else {
            writer = nil
        }
        #endif
        defer {
            try? reader.close()
            try? writer?.close()
        }

        #if canImport(CryptoKit)
        var hasher = SHA256()
        #else
        var hasher = PureSHA256()
        #endif

        var total: Int64 = 0
        while let chunk = try reader.read(upToCount: 256 << 10), !chunk.isEmpty {
            try Task.checkCancellation()
            total += Int64(chunk.count)
            guard total <= expectedSize, total <= maxFileBytes else {
                throw Failure("读取文件时「\(relativePath)」内容已变化，请重试。")
            }
            hasher.update(data: chunk)
            try writer?.write(contentsOf: chunk)
        }
        guard total == expectedSize else {
            throw Failure("未能完整读取文件「\(relativePath)」，文件可能已变化或被移除。")
        }
        #if canImport(Darwin) || canImport(Glibc)
        try validateOpenDescriptor(
            fd,
            url: sourceURL,
            expectedSize: expectedSize,
            expectedInode: expectedInode,
            relativePath: relativePath
        )
        #endif
        try writer?.synchronize()
        #if canImport(CryptoKit)
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        #else
        let digest = hasher.finalizeHex()
        #endif
        return (total, digest)
    }
}

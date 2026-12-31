import Foundation

/// Custom syntax highlighting grammar loaded from an active `editor` Workspace component.
struct CustomSyntaxGrammar: Equatable, Hashable, Sendable {
    let componentID: String
    let language: String
    let extensions: [String]
    let keywords: Set<String>
    let types: Set<String>
    let lineComment: String?
    let blockCommentStart: String?
    let blockCommentEnd: String?
    let supportsBacktickStrings: Bool
}

/// Strict HTTPS-only browser URL match pattern (`https://<host>/<path*>`).
/// Rejects `http://`, `file://`, bare `*://*`, userinfo, ports, IP literals, localhost, and private/internal domains.
struct BrowserMatchPattern: Equatable, Hashable, Sendable {
    let raw: String
    let hostPattern: String
    let isSubdomainWildcard: Bool
    let baseHost: String
    let pathPattern: String

    private static let forbiddenTLDs: Set<String> = [
        "test", "invalid", "localhost", "local", "localdomain",
        "lan", "home", "internal", "intranet", "private", "corp", "onion", "arpa"
    ]

    static func parse(_ rawPattern: String) throws -> BrowserMatchPattern {
        let raw = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty,
              raw == rawPattern,
              raw.utf8.count <= 512,
              raw.rangeOfCharacter(from: .controlCharacters.union(.whitespacesAndNewlines)) == nil,
              !raw.contains("\\"),
              !raw.contains("?"),
              !raw.contains("#"),
              !raw.contains("@") else {
            throw Failure("浏览器匹配模式格式无效：\(rawPattern)")
        }

        // Strict HTTPS scheme only; explicitly reject http://, file://, *://, etc.
        guard raw.hasPrefix("https://") else {
            throw Failure("浏览器匹配模式仅允许 https:// 协议：\(rawPattern)")
        }

        let remainder = String(raw.dropFirst("https://".count))
        guard let slashIdx = remainder.firstIndex(of: "/") else {
            throw Failure("浏览器匹配模式必须包含路径部分（如 https://example.com/*）：\(rawPattern)")
        }

        let hostPart = String(remainder[..<slashIdx]).lowercased()
        let pathPart = String(remainder[slashIdx...])

        guard !hostPart.isEmpty, hostPart.count <= 253 else {
            throw Failure("浏览器匹配模式缺少有效主机名：\(rawPattern)")
        }
        // Reject ports, IPv6 brackets, bare wildcards.
        guard !hostPart.contains(":"),
              !hostPart.contains("["),
              !hostPart.contains("]"),
              hostPart != "*",
              hostPart != "*.*" else {
            throw Failure("浏览器匹配模式禁止端口、IP 字面量或裸通配主机：\(rawPattern)")
        }

        let isSubdomainWildcard: Bool
        let baseHost: String
        if hostPart.hasPrefix("*.") {
            isSubdomainWildcard = true
            baseHost = String(hostPart.dropFirst(2))
        } else {
            isSubdomainWildcard = false
            baseHost = hostPart
        }

        // Reject any remaining wildcard in host (e.g. `foo.*.com` or `example.*`).
        guard !baseHost.contains("*"), !baseHost.isEmpty else {
            throw Failure("浏览器匹配模式仅允许主域名前缀通配（*.example.com）：\(rawPattern)")
        }

        // Reject IPv4 literals (standard or numeric) and localhost / private / internal domains.
        guard !isIPv4OrNumericHost(baseHost) else {
            throw Failure("浏览器匹配模式禁止 IP 地址（含私网与环回地址）：\(rawPattern)")
        }

        let labels = baseHost.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else {
            throw Failure("浏览器匹配模式必须指定公开域名（禁止 localhost 或单段主机）：\(rawPattern)")
        }
        guard let tld = labels.last,
              tld.count >= 2,
              tld.allSatisfy({ $0.isASCII && $0.isLetter }),
              !forbiddenTLDs.contains(String(tld)) else {
            throw Failure("浏览器匹配模式禁止本地、保留或内部域名：\(rawPattern)")
        }
        for label in labels {
            guard (1...63).contains(label.count),
                  label.first != "-",
                  label.last != "-",
                  label.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }) else {
                throw Failure("浏览器匹配模式包含非法域名标签：\(rawPattern)")
            }
        }
        if labels.contains(where: { $0 == "localhost" }) {
            throw Failure("浏览器匹配模式禁止 localhost：\(rawPattern)")
        }

        // Validate path pattern.
        guard pathPart.hasPrefix("/"),
              !pathPart.contains("//"),
              !pathPart.split(separator: "/").contains("..") else {
            throw Failure("浏览器匹配模式路径部分无效：\(rawPattern)")
        }

        return BrowserMatchPattern(
            raw: raw,
            hostPattern: hostPart,
            isSubdomainWildcard: isSubdomainWildcard,
            baseHost: baseHost,
            pathPattern: pathPart
        )
    }

    func matches(urlString: String) -> Bool {
        guard let page = try? BrowserCommands.validatePageURL(urlString) else {
            return false
        }
        return matches(validatedPage: page)
    }

    func matches(url: URL) -> Bool {
        matches(urlString: url.absoluteString)
    }

    func matches(validatedPage page: BrowserCommands.ValidatedPage) -> Bool {
        guard let targetHost = page.url.host?.lowercased(), !targetHost.isEmpty else {
            return false
        }
        let hostMatches: Bool
        if isSubdomainWildcard {
            hostMatches = targetHost == baseHost || targetHost.hasSuffix("." + baseHost)
        } else {
            hostMatches = targetHost == baseHost
        }
        guard hostMatches else { return false }
        return Self.globMatch(pattern: pathPattern, text: page.path)
    }

    private static func isIPv4OrNumericHost(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        if parts.isEmpty { return true }
        // Numeric-only single host (e.g. decimal IP 2130706433 or hex 0x7f000001)
        if parts.count == 1 {
            return true
        }
        if parts.allSatisfy({ part in
            !part.isEmpty && (part.allSatisfy(\.isNumber) || part.lowercased().hasPrefix("0x"))
        }) {
            return true
        }
        return false
    }

    /// Linear-time wildcard `*` glob matcher (avoids catastrophic regex backtracking).
    private static func globMatch(pattern: String, text: String) -> Bool {
        let p = Array(pattern)
        let t = Array(text)
        var pi = 0
        var ti = 0
        var starIdx = -1
        var matchIdx = 0
        while ti < t.count {
            if pi < p.count && p[pi] == t[ti] {
                pi += 1
                ti += 1
            } else if pi < p.count && p[pi] == "*" {
                starIdx = pi
                matchIdx = ti
                pi += 1
            } else if starIdx != -1 {
                pi = starIdx + 1
                matchIdx += 1
                ti = matchIdx
            } else {
                return false
            }
        }
        while pi < p.count && p[pi] == "*" {
            pi += 1
        }
        return pi == p.count
    }
}

/// Pure-Foundation bridge connecting the 4 Workspace plugin surfaces (`editor`, `web_preview`,
/// `browser`, `simulator`) to `ComponentCore` with strict trust, scope, and integrity enforcement.
enum ComponentWorkspaceBridge {
    static let requiredFrontendAssetNames: [String] = [
        "compiler.js", "vue.js", "react.js", "jsx.js", "dom.js"
    ]
    private static let maxGrammarBytes = 256 * 1024
    private static let maxBrowserScriptBytes = 256 * 1024
    private static let maxFrontendAssetBytes = 8 * 1024 * 1024
    private static let maxDevicesJSONBytes = 512 * 1024

    // MARK: - 1. Editor Surface

    static func editorGrammars(
        componentCore: ComponentCore = .shared,
        projectKey: String? = nil,
        botID: String? = nil
    ) -> [CustomSyntaxGrammar] {
        let active = componentCore.activeWorkspacePlugins(
            surface: .editor,
            projectKey: projectKey,
            botID: botID
        )
        var result = [CustomSyntaxGrammar]()
        for component in active {
            guard let payload = component.manifest.workspace else { continue }
            for def in payload.grammars {
                guard let grammar = parseGrammar(def: def, in: component) else { continue }
                result.append(grammar)
            }
        }
        return result
    }

    static func editorGrammar(
        forPath path: String,
        componentCore: ComponentCore = .shared,
        projectKey: String? = nil,
        botID: String? = nil
    ) -> CustomSyntaxGrammar? {
        let ext = ((path as NSString).pathExtension).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !ext.isEmpty else { return nil }
        return editorGrammars(componentCore: componentCore, projectKey: projectKey, botID: botID)
            .first { $0.extensions.contains(ext) }
    }

    private static func parseGrammar(
        def: WorkspacePayload.GrammarDef,
        in component: ResolvedComponent
    ) -> CustomSyntaxGrammar? {
        guard let (data, _) = try? ComponentCore.readTrustedFileData(
            in: component,
            relativePath: def.path,
            maxBytes: maxGrammarBytes
        ),
              let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }

        let languageName = ((raw["language"] as? String) ?? def.language)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !languageName.isEmpty, languageName.count <= 64,
              languageName.rangeOfCharacter(from: .controlCharacters) == nil else {
            return nil
        }

        var extSet = Set<String>()
        let rawExtensions = (raw["extensions"] as? [String] ?? []) + def.extensions
        for item in rawExtensions.prefix(32) {
            var clean = item.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if clean.hasPrefix(".") { clean.removeFirst() }
            if (1...16).contains(clean.count),
               clean.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) {
                extSet.insert(clean)
            }
        }
        guard !extSet.isEmpty else { return nil }

        let keywords = Set(
            (raw["keywords"] as? [String] ?? [])
                .prefix(512)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { (1...64).contains($0.count) && $0.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil }
        )
        let types = Set(
            (raw["types"] as? [String] ?? [])
                .prefix(512)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { (1...64).contains($0.count) && $0.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil }
        )

        func cleanMarker(_ value: Any?) -> String? {
            guard let s = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  (1...8).contains(s.count),
                  s.utf8.allSatisfy({ (33...126).contains($0) }) else {
                return nil
            }
            return s
        }

        let lineComment = cleanMarker(raw["lineComment"] ?? raw["line_comment"])
        let blockStart = cleanMarker(raw["blockCommentStart"] ?? raw["block_comment_start"])
        let blockEnd = cleanMarker(raw["blockCommentEnd"] ?? raw["block_comment_end"])
        let backticks = (raw["backtickStrings"] as? Bool) ?? (raw["backtick_strings"] as? Bool) ?? false

        return CustomSyntaxGrammar(
            componentID: component.id,
            language: languageName,
            extensions: extSet.sorted(),
            keywords: keywords,
            types: types,
            lineComment: lineComment,
            blockCommentStart: (blockStart != nil && blockEnd != nil) ? blockStart : nil,
            blockCommentEnd: (blockStart != nil && blockEnd != nil) ? blockEnd : nil,
            supportsBacktickStrings: backticks
        )
    }

    // MARK: - 2. Web Preview Surface

    struct ResolvedFrontendAssets: Equatable, Sendable {
        let componentID: String
        let directory: URL
        let files: [String: URL]
    }

    static func resolveFrontendAssets(
        componentCore: ComponentCore = .shared,
        projectKey: String? = nil,
        botID: String? = nil
    ) -> ResolvedFrontendAssets? {
        let active = componentCore.activeWorkspacePlugins(
            surface: .webPreview,
            projectKey: projectKey,
            botID: botID
        )
        for component in active {
            guard let payload = component.manifest.workspace,
                  !payload.frontendAssets.isEmpty else {
                continue
            }
            var verifiedByName = [String: URL]()
            for relPath in payload.frontendAssets {
                let leaf = (relPath as NSString).lastPathComponent
                guard requiredFrontendAssetNames.contains(leaf) else { continue }
                guard let verified = try? ComponentCore.validatedTrustedFileURL(
                    in: component,
                    relativePath: relPath,
                    maxBytes: maxFrontendAssetBytes
                ), verified.size > 0 else {
                    verifiedByName.removeAll()
                    break
                }
                verifiedByName[leaf] = verified.url
            }
            guard requiredFrontendAssetNames.allSatisfy({ verifiedByName[$0] != nil }) else {
                continue
            }
            let parentDirs = Set(verifiedByName.values.map { $0.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath() })
            guard parentDirs.count == 1, let commonDir = parentDirs.first else {
                continue
            }
            let canonicalCompRoot = component.directory.standardizedFileURL.resolvingSymlinksInPath()
            guard commonDir.pathComponents.starts(with: canonicalCompRoot.pathComponents) else {
                continue
            }
            return ResolvedFrontendAssets(
                componentID: component.id,
                directory: commonDir,
                files: verifiedByName
            )
        }
        return nil
    }

    static func resolveFrontendAssetsDirectory(
        componentCore: ComponentCore = .shared,
        projectKey: String? = nil,
        botID: String? = nil
    ) -> URL? {
        resolveFrontendAssets(
            componentCore: componentCore,
            projectKey: projectKey,
            botID: botID
        )?.directory
    }

    // MARK: - 3. Browser Surface

    struct ResolvedBrowserUserscript: Equatable, Sendable {
        enum RunAt: String, Equatable, Sendable {
            case documentStart = "document_start"
            case documentEnd = "document_end"
        }

        let componentID: String
        let componentName: String
        let entryPath: String
        let runAt: RunAt
        let matchPatterns: [BrowserMatchPattern]
        let script: String

        func matches(url: URL) -> Bool {
            matchPatterns.contains { $0.matches(url: url) }
        }
    }

    struct ResolvedBrowserTool: Equatable, Sendable {
        let componentID: String
        let componentName: String
        let toolName: String
        let description: String
        let scriptPath: String
        let matchPatterns: [BrowserMatchPattern]
        let script: String

        func matches(url: URL) -> Bool {
            matchPatterns.contains { $0.matches(url: url) }
        }

        func matches(validatedPage page: BrowserCommands.ValidatedPage) -> Bool {
            matchPatterns.contains { $0.matches(validatedPage: page) }
        }
    }

    private static func approvedBrowserPatterns(for component: ResolvedComponent) -> [BrowserMatchPattern] {
        guard component.isActive,
              component.trustState == .trusted,
              component.manifest.permissions.contains(.browserDOM),
              component.trust?.approvedPermissions.contains(.browserDOM) ?? true,
              let payload = component.manifest.workspace,
              payload.surface == .browser else {
            return []
        }
        let rawPatterns = component.trust?.approvedMatchPatterns ?? payload.matchPatterns
        guard !rawPatterns.isEmpty else { return [] }
        return rawPatterns.compactMap { try? BrowserMatchPattern.parse($0) }
    }

    static func browserUserscripts(
        componentCore: ComponentCore = .shared,
        projectKey: String? = nil,
        botID: String? = nil
    ) -> [ResolvedBrowserUserscript] {
        let active = componentCore.activeWorkspacePlugins(
            surface: .browser,
            projectKey: projectKey,
            botID: botID
        )
        var scripts = [ResolvedBrowserUserscript]()
        for component in active {
            let patterns = approvedBrowserPatterns(for: component)
            guard !patterns.isEmpty, let payload = component.manifest.workspace else { continue }
            for def in payload.userscripts {
                guard let (source, cleanPath) = try? ComponentCore.readTrustedTextFile(
                    in: component,
                    relativePath: def.entry,
                    maxBytes: maxBrowserScriptBytes
                ) else {
                    continue
                }
                let runAt: ResolvedBrowserUserscript.RunAt = (def.runAt == "document_start") ? .documentStart : .documentEnd
                scripts.append(ResolvedBrowserUserscript(
                    componentID: component.id,
                    componentName: component.manifest.name,
                    entryPath: cleanPath,
                    runAt: runAt,
                    matchPatterns: patterns,
                    script: source
                ))
            }
        }
        return scripts
    }

    static func browserUserscripts(
        matching url: URL,
        runAt: ResolvedBrowserUserscript.RunAt? = nil,
        componentCore: ComponentCore = .shared,
        projectKey: String? = nil,
        botID: String? = nil
    ) -> [ResolvedBrowserUserscript] {
        guard (try? BrowserCommands.validatePageURL(url.absoluteString)) != nil else {
            return []
        }
        return browserUserscripts(componentCore: componentCore, projectKey: projectKey, botID: botID)
            .filter { script in
                (runAt == nil || script.runAt == runAt) && script.matches(url: url)
            }
    }

    static func browserTools(
        componentCore: ComponentCore = .shared,
        projectKey: String? = nil,
        botID: String? = nil
    ) -> [ResolvedBrowserTool] {
        let active = componentCore.activeWorkspacePlugins(
            surface: .browser,
            projectKey: projectKey,
            botID: botID
        )
        var tools = [ResolvedBrowserTool]()
        for component in active {
            let patterns = approvedBrowserPatterns(for: component)
            guard !patterns.isEmpty, let payload = component.manifest.workspace else { continue }
            for def in payload.tools {
                let cleanToolName = def.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard (1...64).contains(cleanToolName.count),
                      cleanToolName.rangeOfCharacter(from: .controlCharacters.union(.whitespacesAndNewlines)) == nil else {
                    continue
                }
                guard let (source, cleanPath) = try? ComponentCore.readTrustedTextFile(
                    in: component,
                    relativePath: def.script,
                    maxBytes: maxBrowserScriptBytes
                ) else {
                    continue
                }
                tools.append(ResolvedBrowserTool(
                    componentID: component.id,
                    componentName: component.manifest.name,
                    toolName: cleanToolName,
                    description: String(def.description.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200)),
                    scriptPath: cleanPath,
                    matchPatterns: patterns,
                    script: source
                ))
            }
        }
        return tools
    }

    // MARK: - 4. Simulator Surface

    static func simulatorDevicePresets(
        componentCore: ComponentCore = .shared,
        projectKey: String? = nil,
        botID: String? = nil
    ) -> [SimulatorCustomDevicePreset] {
        let active = componentCore.activeWorkspacePlugins(
            surface: .simulator,
            projectKey: projectKey,
            botID: botID
        )
        var presets = [SimulatorCustomDevicePreset]()
        for component in active {
            guard let devicesFile = component.manifest.workspace?.devicesFile else { continue }
            guard let (data, _) = try? ComponentCore.readTrustedFileData(
                in: component,
                relativePath: devicesFile,
                maxBytes: maxDevicesJSONBytes
            ) else {
                continue
            }
            if let parsed = try? SimulatorCustomDevicePreset.parseDevicesJSON(
                data,
                componentID: component.id,
                componentName: component.manifest.name
            ) {
                presets.append(contentsOf: parsed)
            }
        }
        return presets
    }
}

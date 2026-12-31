import Foundation
#if SAUGER_LIVE_PROCESS && os(iOS)
import DeviceShell
#endif

/// Honest status of a sideloaded `toolchain.role == "native_dylib"` compiler component.
enum NativeDylibCompilerStatus: Equatable, Sendable {
    case loaded(componentID: String, name: String, version: String, teamID: String, libraryCount: Int)
    case readyToLoad(componentID: String, name: String, version: String, teamID: String, libraryCount: Int)
    case installedBlocked(componentID: String, name: String, version: String, reason: String)
    case notInstalled

    var isUsable: Bool {
        switch self {
        case .loaded, .readyToLoad: return true
        case .installedBlocked, .notInstalled: return false
        }
    }
}

/// Pure-Swift sideloaded native compiler (`toolchain.role = "native_dylib"`) resigning cache
/// and dynamic loader.
///
/// Strict Fail-Closed guarantees:
/// - Requires `SAUGER_LIVE_PROCESS` compiled in and host `get-task-allow == true`.
/// - Requires an active Keychain P12 signing identity whose Team ID matches `hostTeamID`.
/// - Requires the component to be enabled, `.trusted`, and pass live on-disk SHA-256 verification.
/// - Re-signs all declared Mach-O libraries into private `Application Support/SaugerComponents/cache/native-dylib/<id>/<version>/<teamID>/`
///   using Sauger's pure-Swift `AppleCodeSigning` engine (zero OpenSSL, zero ZSign, zero key export),
///   verifies every signed binary cryptographically (+ `F_CHECK_LV` on iOS/macOS), and only then
///   invokes `sg_dynamic_compiler_load_json` in topological dependency order.
final class NativeDylibToolchainLoader: @unchecked Sendable {
    static let shared = NativeDylibToolchainLoader()

    struct LoadResult: Equatable, Sendable {
        let componentID: String
        let version: String
        let teamID: String
        let cacheDirectory: URL
        let orderedCachedLibraries: [URL]
        let orderedRelativeLibraries: [String]
        let nativeToolchainDirectory: URL?
        let reusedCache: Bool
        let resignedCount: Int
        let verifiedCount: Int
        let kernelLVResults: [GuestKernelLVResult]
    }

    private struct CacheManifest: Codable, Equatable {
        let schemaVersion: Int
        let componentID: String
        let version: String
        let teamID: String
        let certificateFingerprint: String
        let orderedLibraries: [String]
        let sourceDigests: [String: String]
        let resignedDigests: [String: String]
        let identifiers: [String: String]
        let signedAt: Date
    }

    private struct LoadedKey: Equatable {
        let componentID: String
        let version: String
        let teamID: String
        let certificateFingerprint: String
    }

    private static let maxLibraryBytes = 256 << 20
    private static let maxNativeToolchainFiles = 16_384

    let componentCore: ComponentCore
    let certificateManager: SigningCertificateManager
    private let liveProcessCompiledProvider: @Sendable () -> Bool
    private let probeProvider: @Sendable () -> LiveProcessProbeReport
    private let kernelLVVerifier: @Sendable (URL) -> GuestKernelLVResult
    private let loadLibrariesHandler: @Sendable ([String]) throws -> Void
    private let isLoadedHandler: @Sendable () -> Bool
    private let stepHandler: @Sendable (String) throws -> String

    private let lock = NSLock()
    private let fm = FileManager.default
    private var loadedKey: LoadedKey?
    private var lastLoadResult: LoadResult?

    init(
        componentCore: ComponentCore = .shared,
        certificateManager: SigningCertificateManager = .makeDefault(),
        liveProcessCompiledProvider: (@Sendable () -> Bool)? = nil,
        probeProvider: (@Sendable () -> LiveProcessProbeReport)? = nil,
        kernelLVVerifier: (@Sendable (URL) -> GuestKernelLVResult)? = nil,
        loadLibrariesHandler: (@Sendable ([String]) throws -> Void)? = nil,
        isLoadedHandler: (@Sendable () -> Bool)? = nil,
        stepHandler: (@Sendable (String) throws -> String)? = nil
    ) {
        self.componentCore = componentCore
        self.certificateManager = certificateManager
        self.liveProcessCompiledProvider = liveProcessCompiledProvider ?? { LiveProcessProbe.isCompiledIn }
        self.probeProvider = probeProvider ?? { LiveProcessProbe.probe() }
        self.kernelLVVerifier = kernelLVVerifier ?? { AppleGuestKernelVerifier.verifyLibraryValidation(at: $0) }
        self.loadLibrariesHandler = loadLibrariesHandler ?? { paths in
            try Self.defaultLoadLibraries(paths)
        }
        self.isLoadedHandler = isLoadedHandler ?? {
            Self.defaultIsLoaded()
        }
        self.stepHandler = stepHandler ?? { requestJSON in
            try Self.defaultStep(requestJSON)
        }
    }

    // MARK: - Default C Bridge Hooks

    private static func defaultIsLoaded() -> Bool {
        #if SAUGER_LIVE_PROCESS && os(iOS)
        return sg_dynamic_compiler_is_loaded() != 0
        #else
        return false
        #endif
    }

    private static func defaultLoadLibraries(_ paths: [String]) throws {
        #if SAUGER_LIVE_PROCESS && os(iOS)
        let data = try JSONSerialization.data(withJSONObject: paths, options: [])
        guard let jsonStr = String(data: data, encoding: .utf8) else {
            throw Failure("无法编码动态编译器路径列表 JSON。")
        }
        var errPtr: UnsafeMutablePointer<CChar>? = nil
        let ok: Int32 = jsonStr.withCString { cStr in
            sg_dynamic_compiler_load_json(cStr, &errPtr)
        }
        defer {
            if let errPtr { free(errPtr) }
        }
        guard ok != 0 else {
            let reason = errPtr.map { String(cString: $0) } ?? "未知 dlopen 错误"
            throw Failure("加载原生编译器动态库失败：\(reason)")
        }
        #else
        _ = paths
        throw Failure("当前构建未启用 SAUGER_LIVE_PROCESS，无法动态加载原生编译器组件。")
        #endif
    }

    private static func defaultStep(_ requestJSON: String) throws -> String {
        #if SAUGER_LIVE_PROCESS && os(iOS)
        let raw: UnsafeMutablePointer<CChar>? = requestJSON.withCString { cStr in
            sg_dynamic_compiler_step(cStr)
        }
        guard let raw else {
            throw Failure("动态编译器桥接 sg_dynamic_compiler_step 未返回数据。")
        }
        defer { free(raw) }
        return String(cString: raw)
        #else
        _ = requestJSON
        throw Failure("当前构建未启用 SAUGER_LIVE_PROCESS，无法调用动态原生编译器。")
        #endif
    }

    // MARK: - Cache Paths & Status Inspection

    func cacheDirectory(componentID: String, version: String, teamID: String) throws -> URL {
        guard ComponentManifest.isValidComponentID(componentID),
              ComponentSemVer.parse(version) != nil,
              !teamID.isEmpty,
              !teamID.contains("/"), !teamID.contains("\\"), !teamID.contains("..") else {
            throw Failure("原生动态库缓存路径参数无效。")
        }
        return componentCore.trustVault.supportDirectory
            .appendingPathComponent("cache", isDirectory: true)
            .appendingPathComponent("native-dylib", isDirectory: true)
            .appendingPathComponent(componentID, isDirectory: true)
            .appendingPathComponent(version, isDirectory: true)
            .appendingPathComponent(teamID, isDirectory: true)
    }

    /// Resolves the validated `NativeToolchain` directory from an active `.trusted` `native_dylib`
    /// component, rejecting symlinks, path traversal, or tampered files.
    func resolveNativeToolchainDirectory(projectKey: String? = nil, botID: String? = nil) -> URL? {
        let candidates = componentCore.activeToolchains(role: .nativeDylib, projectKey: projectKey, botID: botID)
        for component in candidates {
            guard let payload = component.manifest.toolchain,
                  let relDir = payload.nativeToolchain, !relDir.isEmpty else {
                continue
            }
            guard let integrity = try? componentCore.trustVault.verifyIntegrity(of: component.id, directory: component.directory),
                  integrity.state == .trusted else {
                continue
            }
            guard let validatedDir = try? validateNativeToolchainDirectory(in: component, relativeDirectory: relDir) else {
                continue
            }
            return validatedDir
        }
        return nil
    }

    /// Returns honest availability status for UI (`SimulatorCapabilityReport`) without triggering `dlopen`.
    func inspectStatus(
        projectKey: String? = nil,
        botID: String? = nil,
        now: Date = Date()
    ) -> NativeDylibCompilerStatus {
        let allNative = componentCore.allComponents(domain: .toolchain, projectKey: projectKey, botID: botID)
            .filter { $0.manifest.toolchain?.role == .nativeDylib }

        guard let candidate = allNative.first(where: \.isActive) ?? allNative.first else {
            return .notInstalled
        }
        let cid = candidate.id
        let name = candidate.manifest.name
        let version = candidate.manifest.version

        guard liveProcessCompiledProvider() else {
            return .installedBlocked(
                componentID: cid,
                name: name,
                version: version,
                reason: "当前构建未启用 SAUGER_LIVE_PROCESS（需要侧载 -LiveProcess 版本）"
            )
        }
        guard candidate.isActive, candidate.trustState == .trusted else {
            return .installedBlocked(
                componentID: cid,
                name: name,
                version: version,
                reason: candidate.inactiveReason ?? "组件未启用或未通过信任校验"
            )
        }
        if let integrity = try? componentCore.trustVault.verifyIntegrity(of: candidate.id, directory: candidate.directory),
           integrity.state != .trusted {
            return .installedBlocked(
                componentID: cid,
                name: name,
                version: version,
                reason: "组件文件完整性校验失败（\(integrity.reason)）"
            )
        }
        guard let payload = candidate.manifest.toolchain,
              candidate.manifest.requiresHost.contains(.keychainSign),
              candidate.manifest.requiresHost.contains(.nativeDylibResign),
              !payload.resolvedNativeLibraries.isEmpty else {
            return .installedBlocked(
                componentID: cid,
                name: name,
                version: version,
                reason: "组件清单缺少 keychain_sign / native_dylib_resign 声明或 libraries 列表为空"
            )
        }

        let probe = probeProvider()
        guard probe.hostGetTaskAllow == true else {
            return .installedBlocked(
                componentID: cid,
                name: name,
                version: version,
                reason: "宿主缺少 get-task-allow=true 侧载开发签名权限，无法加载重签后的动态库"
            )
        }
        guard let hostTeam = LiveProcessProbe.normalizeTeamID(probe.hostTeamID) else {
            return .installedBlocked(
                componentID: cid,
                name: name,
                version: version,
                reason: "未能读取宿主 Team ID"
            )
        }

        let certStatus = certificateManager.inspect(now: now)
        guard case .importedReady(let certRecord) = certStatus else {
            return .installedBlocked(
                componentID: cid,
                name: name,
                version: version,
                reason: "本机钥匙串缺少有效的 P12 签名证书（请前往「设置 → 开发工具链」导入）"
            )
        }
        let teamComp = LiveProcessProbe.compareTeamID(hostTeamID: hostTeam, certificateTeamID: certRecord.organizationalUnit)
        guard teamComp.isMatched else {
            return .installedBlocked(
                componentID: cid,
                name: name,
                version: version,
                reason: teamComp.summary
            )
        }

        lock.lock()
        let currentKey = loadedKey
        lock.unlock()
        if let currentKey,
           currentKey.componentID == cid,
           currentKey.version == version,
           currentKey.teamID == hostTeam,
           currentKey.certificateFingerprint == certRecord.sha256Fingerprint,
           isLoadedHandler() {
            return .loaded(
                componentID: cid,
                name: name,
                version: version,
                teamID: hostTeam,
                libraryCount: payload.resolvedNativeLibraries.count
            )
        }

        return .readyToLoad(
            componentID: cid,
            name: name,
            version: version,
            teamID: hostTeam,
            libraryCount: payload.resolvedNativeLibraries.count
        )
    }

    // MARK: - Fail-Closed Prepare, Resign, Verify & Load

    @discardableResult
    func prepareAndLoad(
        projectKey: String? = nil,
        botID: String? = nil,
        now: Date = Date()
    ) throws -> LoadResult {
        lock.lock()
        defer { lock.unlock() }

        // 1. Fail-closed host build check.
        guard liveProcessCompiledProvider() else {
            throw Failure("当前构建未启用 SAUGER_LIVE_PROCESS，已阻断动态加载原生编译器组件。")
        }

        // 2. Locate active trusted native_dylib component.
        let activeCandidates = componentCore.activeToolchains(role: .nativeDylib, projectKey: projectKey, botID: botID)
        guard let component = activeCandidates.first else {
            let installed = componentCore.allComponents(domain: .toolchain, projectKey: projectKey, botID: botID)
                .first { $0.manifest.toolchain?.role == .nativeDylib }
            if let installed {
                throw Failure("原生编译器组件「\(installed.manifest.name)」当前未激活（\(installed.inactiveReason ?? "信任或权限状态异常")），已阻断加载。")
            }
            throw Failure("尚未安装原生编译器组件，请前往「设置 → 组件中心」导入 official.ios-native-compiler-0.11.4.zip 后重试。")
        }
        guard component.trustState == .trusted else {
            throw Failure("原生编译器组件「\(component.id)」未处于已信任状态，已阻断加载。")
        }

        // 3. Validate manifest capabilities, declared libraries, and native_toolchain directory.
        let manifest = component.manifest
        guard manifest.requiresHost.contains(.keychainSign) && manifest.requiresHost.contains(.nativeDylibResign) else {
            throw Failure("原生编译器组件清单缺少 keychain_sign 或 native_dylib_resign 宿主能力声明，已拒绝加载。")
        }
        guard let payload = manifest.toolchain, payload.role == .nativeDylib else {
            throw Failure("组件清单 toolchain.role 不是 native_dylib。")
        }
        let declaredLibraries = payload.resolvedNativeLibraries
        guard !declaredLibraries.isEmpty else {
            throw Failure("原生编译器组件未声明任何可加载动态库（libraries）。")
        }

        // 4. Live on-disk SHA-256 tamper verification before touching any binary.
        let integrity = try componentCore.trustVault.verifyIntegrity(of: component.id, directory: component.directory, now: now)
        guard integrity.state == .trusted else {
            throw Failure("检测到原生编译器组件「\(component.id)」磁盘文件被篡改或缺失（\(integrity.reason)），已阻断 dlopen。")
        }

        // Validate every declared library file inside component (confinement, no symlink, SHA-256).
        var verifiedLibraryURLs = [String: URL]()
        var sourceDigests = [String: String]()
        var seenCleanLibs = Set<String>()
        var cleanDeclaredOrder = [String]()
        for rawRel in declaredLibraries {
            let verified = try ComponentCore.validatedTrustedFileURL(
                in: component,
                relativePath: rawRel,
                maxBytes: Self.maxLibraryBytes
            )
            guard seenCleanLibs.insert(verified.cleanPath).inserted else {
                throw Failure("原生编译器组件 libraries 存在重复路径：\(verified.cleanPath)")
            }
            verifiedLibraryURLs[verified.cleanPath] = verified.url
            guard let expectedDigest = component.trust?.fileDigests[verified.cleanPath] else {
                throw Failure("组件库文件缺少信任指纹记录：\(verified.cleanPath)")
            }
            sourceDigests[verified.cleanPath] = expectedDigest
            cleanDeclaredOrder.append(verified.cleanPath)
        }

        var nativeToolchainURL: URL?
        if let ntRel = payload.nativeToolchain, !ntRel.isEmpty {
            nativeToolchainURL = try validateNativeToolchainDirectory(in: component, relativeDirectory: ntRel)
        }

        // 5. Strict Fail-Closed host entitlement & Team ID checks.
        let probe = probeProvider()
        guard probe.hostGetTaskAllow == true else {
            throw Failure("宿主缺少 get-task-allow=true 侧载开发签名权限，系统禁止加载动态重签编译器库，已阻断 dlopen。")
        }
        guard let hostTeamID = LiveProcessProbe.normalizeTeamID(probe.hostTeamID) else {
            throw Failure("未能读取宿主 Team ID，无法核对证书一致性，已阻断 dlopen。")
        }

        let certStatus = certificateManager.inspect(now: now)
        guard case .importedReady(let certRecord) = certStatus else {
            throw Failure("本机钥匙串缺少有效 P12 签名证书（\(certStatus.shortSummary)），无法对原生编译器动态库执行本机重签。")
        }
        let teamComp = LiveProcessProbe.compareTeamID(hostTeamID: hostTeamID, certificateTeamID: certRecord.organizationalUnit)
        guard teamComp.isMatched else {
            throw Failure("本机 P12 证书与宿主 Team ID 不匹配（\(teamComp.summary)），已阻断动态编译器重签与加载。")
        }

        let session = try certificateManager.openActiveSigningSession(now: now)
        let verifyCtx = makeVerifierContext(session: session)

        // 6. Compute strict topological load order from Mach-O dependencies (preserving manifest order).
        let orderedRelLibs = try topologicalOrder(
            declaredOrder: cleanDeclaredOrder,
            urlByRelativePath: verifiedLibraryURLs
        )

        let targetCacheDir = try cacheDirectory(
            componentID: component.id,
            version: manifest.version,
            teamID: hostTeamID
        )
        let desiredKey = LoadedKey(
            componentID: component.id,
            version: manifest.version,
            teamID: hostTeamID,
            certificateFingerprint: certRecord.sha256Fingerprint
        )

        // 7. Attempt verified cache reuse (same component, version, team, cert, source digests, & valid signatures).
        if let reused = tryReuseVerifiedCache(
            cacheDir: targetCacheDir,
            componentID: component.id,
            version: manifest.version,
            teamID: hostTeamID,
            certificateFingerprint: certRecord.sha256Fingerprint,
            orderedRelLibs: orderedRelLibs,
            sourceDigests: sourceDigests,
            verifyContext: verifyCtx,
            now: now
        ) {
            if loadedKey != desiredKey || !isLoadedHandler() {
                try loadLibrariesHandler(reused.cachedURLs.map(\.path))
                loadedKey = desiredKey
            }
            let result = LoadResult(
                componentID: component.id,
                version: manifest.version,
                teamID: hostTeamID,
                cacheDirectory: targetCacheDir,
                orderedCachedLibraries: reused.cachedURLs,
                orderedRelativeLibraries: orderedRelLibs,
                nativeToolchainDirectory: nativeToolchainURL,
                reusedCache: true,
                resignedCount: 0,
                verifiedCount: reused.cachedURLs.count,
                kernelLVResults: reused.lvResults
            )
            lastLoadResult = result
            return result
        }

        // 8. Cache miss or invalidation: atomically copy, ensure relative @rpath, resign via Keychain,
        //    independently verify every library, and run F_CHECK_LV on Apple devices.
        let cacheParent = targetCacheDir.deletingLastPathComponent()
        try fm.createDirectory(at: cacheParent, withIntermediateDirectories: true)
        applyExcludeFromBackup(to: componentCore.trustVault.supportDirectory.appendingPathComponent("cache", isDirectory: true))
        applyExcludeFromBackup(to: cacheParent)

        let stagingDir = cacheParent.appendingPathComponent(".stage-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        var resignedDigests = [String: String]()
        var identifiers = [String: String]()
        var lvResults = [GuestKernelLVResult]()

        for rel in orderedRelLibs {
            try Task.checkCancellation()
            guard let srcURL = verifiedLibraryURLs[rel] else {
                throw Failure("无法定位待重签动态库：\(rel)")
            }
            let rawData = try Data(contentsOf: srcURL)
            let (preparedUnsigned, _) = try GuestMachOPatcher.prepareNestedLibrary(rawData)
            let requiredRPaths = Self.requiredCacheRPaths(for: rel)
            let rpathPatched = try GuestMachOPatcher.ensureRPaths(preparedUnsigned, requiredRPaths: requiredRPaths)

            let identifier = Self.signingIdentifier(for: rel)
            let signed = try AppleMachOCodeSigner.resignMachO(
                rpathPatched,
                identifier: identifier,
                teamID: hostTeamID,
                infoPlistData: nil,
                codeResourcesData: nil,
                entitlementsDict: nil,
                session: session,
                signingTime: now
            )

            // Mandatory independent cryptographic verification BEFORE writing/loading.
            let verification = AppleCodeSignatureVerifier.verifyStandaloneDylib(
                signed.signedData,
                expectedIdentifier: identifier,
                expectedTeamID: hostTeamID,
                context: verifyCtx,
                now: now
            )
            guard verification.verified else {
                throw Failure("原生编译器动态库 \(rel) 重签后独立验签未通过：\(verification.error ?? "未知错误")")
            }

            let stagedFileURL = stagingDir.appendingPathComponent(rel)
            try fm.createDirectory(at: stagedFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try signed.signedData.write(to: stagedFileURL, options: .atomic)
            #if !os(Windows)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stagedFileURL.path)
            #endif

            // Preserve sibling framework Info.plist if present inside the trusted component.
            copySiblingFrameworkInfoPlistIfPresent(for: rel, from: component, to: stagingDir)

            // On iOS/macOS, enforce kernel Library Validation (F_ADDFILESIGS_RETURN + F_CHECK_LV).
            let lv = kernelLVVerifier(stagedFileURL)
            lvResults.append(lv)
            if lv.evaluated && !lv.passed {
                throw Failure("原生编译器动态库 \(rel) 未通过内核 F_CHECK_LV 校验：\(lv.detail)")
            }

            resignedDigests[rel] = AppleCodeSigningDigest.sha256Hex(signed.signedData)
            identifiers[rel] = identifier
        }

        let cacheManifest = CacheManifest(
            schemaVersion: 1,
            componentID: component.id,
            version: manifest.version,
            teamID: hostTeamID,
            certificateFingerprint: certRecord.sha256Fingerprint,
            orderedLibraries: orderedRelLibs,
            sourceDigests: sourceDigests,
            resignedDigests: resignedDigests,
            identifiers: identifiers,
            signedAt: now
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        let manifestData = try enc.encode(cacheManifest)
        try manifestData.write(to: stagingDir.appendingPathComponent("cache-manifest.json"), options: .atomic)

        // Atomically swap staging directory into final cache path.
        let backupDir = cacheParent.appendingPathComponent(".bak-\(UUID().uuidString.prefix(8))", isDirectory: true)
        var hadExisting = false
        if fm.fileExists(atPath: targetCacheDir.path) {
            try fm.moveItem(at: targetCacheDir, to: backupDir)
            hadExisting = true
        }
        do {
            try fm.moveItem(at: stagingDir, to: targetCacheDir)
            applyExcludeFromBackup(to: targetCacheDir)
            if hadExisting { try? fm.removeItem(at: backupDir) }
        } catch {
            if hadExisting && fm.fileExists(atPath: backupDir.path) {
                try? fm.moveItem(at: backupDir, to: targetCacheDir)
            }
            throw Failure("写入原生动态库缓存失败：\(error.localizedDescription)")
        }

        let finalCachedURLs = orderedRelLibs.map { targetCacheDir.appendingPathComponent($0) }
        try loadLibrariesHandler(finalCachedURLs.map(\.path))
        loadedKey = desiredKey

        let result = LoadResult(
            componentID: component.id,
            version: manifest.version,
            teamID: hostTeamID,
            cacheDirectory: targetCacheDir,
            orderedCachedLibraries: finalCachedURLs,
            orderedRelativeLibraries: orderedRelLibs,
            nativeToolchainDirectory: nativeToolchainURL,
            reusedCache: false,
            resignedCount: finalCachedURLs.count,
            verifiedCount: finalCachedURLs.count,
            kernelLVResults: lvResults
        )
        lastLoadResult = result
        return result
    }

    /// Loads the sideloaded compiler dylibs (or reuses the verified session) and invokes
    /// `sg_dynamic_compiler_step` with a JSON request matching `NativeBuild`.
    func invoke(
        _ request: Object,
        projectKey: String? = nil,
        botID: String? = nil,
        now: Date = Date()
    ) throws -> Object {
        _ = try prepareAndLoad(projectKey: projectKey, botID: botID, now: now)
        let payloadData = try JSONSerialization.data(withJSONObject: request, options: [])
        guard let payload = String(data: payloadData, encoding: .utf8) else {
            throw Failure("无法编码原生编译器请求 JSON。")
        }
        let rawResponse = try stepHandler(payload)
        guard let responseData = rawResponse.data(using: .utf8),
              let dict = try JSONSerialization.jsonObject(with: responseData, options: []) as? Object else {
            throw Failure("动态原生编译器返回了无效 JSON。")
        }
        return dict
    }

    // MARK: - Internal Verification & Topological Sorting Helpers

    private func validateNativeToolchainDirectory(in component: ResolvedComponent, relativeDirectory: String) throws -> URL {
        let cleanRel = try ComponentManifest.validateRelativePath(relativeDirectory, fieldName: "toolchain.native_toolchain")
        let root = component.directory
        guard (try? fm.destinationOfSymbolicLink(atPath: root.path)) == nil else {
            throw Failure("组件根目录包含非法符号链接：\(component.id)")
        }
        let canonicalRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        var current = canonicalRoot
        for part in cleanRel.split(separator: "/") {
            current.appendPathComponent(String(part))
            if (try? fm.destinationOfSymbolicLink(atPath: current.path)) != nil {
                throw Failure("native_toolchain 路径禁止包含符号链接：\(cleanRel)")
            }
        }
        let canonicalDir = current.standardizedFileURL.resolvingSymlinksInPath()
        guard canonicalDir.pathComponents.starts(with: canonicalRoot.pathComponents),
              canonicalDir.pathComponents.count > canonicalRoot.pathComponents.count else {
            throw Failure("native_toolchain 路径超出组件安全范围：\(cleanRel)")
        }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: canonicalDir.path, isDirectory: &isDir), isDir.boolValue else {
            throw Failure("组件缺少 native_toolchain 目录：\(cleanRel)")
        }
        // Verify no symlinks inside native_toolchain and every regular file is recorded in trust digests.
        guard let enumerator = fm.enumerator(
            at: canonicalDir,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        ) else {
            throw Failure("无法遍历 native_toolchain 目录：\(cleanRel)")
        }
        let rootParts = canonicalRoot.pathComponents
        var visited = 0
        for case let entry as URL in enumerator {
            visited += 1
            guard visited <= Self.maxNativeToolchainFiles else {
                throw Failure("native_toolchain 目录文件数量超出安全上限")
            }
            let vals = try entry.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
            if vals.isSymbolicLink == true {
                throw Failure("native_toolchain 目录禁止包含符号链接：\(entry.lastPathComponent)")
            }
            if vals.isDirectory == true { continue }
            guard vals.isRegularFile == true else {
                throw Failure("native_toolchain 目录包含非法特殊文件：\(entry.lastPathComponent)")
            }
            let parts = entry.resolvingSymlinksInPath().pathComponents
            guard parts.starts(with: rootParts), parts.count > rootParts.count else {
                throw Failure("native_toolchain 文件越界：\(entry.lastPathComponent)")
            }
            let relPath = parts.dropFirst(rootParts.count).joined(separator: "/")
            if let trust = component.trust {
                guard trust.fileDigests[relPath] != nil else {
                    throw Failure("native_toolchain 包含未登记信任指纹的文件：\(relPath)")
                }
            }
        }
        return canonicalDir
    }

    /// Computes a deterministic topological load order using Mach-O `LC_LOAD_DYLIB` references
    /// among the component's own libraries, preserving the manifest's declared order as tie-breaker.
    func topologicalOrder(
        declaredOrder: [String],
        urlByRelativePath: [String: URL]
    ) throws -> [String] {
        var keyToRel = [String: String]()
        for rel in declaredOrder {
            keyToRel[rel] = rel
            if rel.hasPrefix("Frameworks/") {
                let stripped = String(rel.dropFirst("Frameworks/".count))
                keyToRel[stripped] = rel
            }
            let leaf = (rel as NSString).lastPathComponent
            if keyToRel[leaf] == nil {
                keyToRel[leaf] = rel
            }
        }

        var depsByLib = [String: [String]]()
        var inDegree = [String: Int]()
        var dependents = [String: [String]]()
        for rel in declaredOrder {
            inDegree[rel] = 0
            depsByLib[rel] = []
        }

        for rel in declaredOrder {
            guard let url = urlByRelativePath[rel] else { continue }
            let raw = try Data(contentsOf: url)
            let (thin, _, _) = try GuestMachOPatcher.extractArm64Slice(raw)
            let loadPaths = try GuestMachOPatcher.readDylibDependencies(thin)
            var matchedDeps = Set<String>()
            for depPath in loadPaths {
                let candidateKeys: [String]
                if depPath.hasPrefix("@rpath/") {
                    let tail = String(depPath.dropFirst("@rpath/".count))
                    candidateKeys = [tail, "Frameworks/\(tail)", (tail as NSString).lastPathComponent]
                } else if depPath.hasPrefix("@loader_path/") {
                    let tail = String(depPath.dropFirst("@loader_path/".count))
                    candidateKeys = [tail, "Frameworks/\(tail)", (tail as NSString).lastPathComponent]
                } else {
                    continue
                }
                for key in candidateKeys {
                    if let target = keyToRel[key], target != rel, matchedDeps.insert(target).inserted {
                        depsByLib[rel, default: []].append(target)
                        dependents[target, default: []].append(rel)
                        inDegree[rel, default: 0] += 1
                        break
                    }
                }
            }
        }

        let orderIndex = Dictionary(uniqueKeysWithValues: declaredOrder.enumerated().map { ($1, $0) })
        var ready = declaredOrder.filter { (inDegree[$0] ?? 0) == 0 }
        var result = [String]()
        result.reserveCapacity(declaredOrder.count)

        while !ready.isEmpty {
            ready.sort { (orderIndex[$0] ?? 0) < (orderIndex[$1] ?? 0) }
            let current = ready.removeFirst()
            result.append(current)
            for next in dependents[current] ?? [] {
                let remaining = (inDegree[next] ?? 1) - 1
                inDegree[next] = remaining
                if remaining == 0 {
                    ready.append(next)
                }
            }
        }

        guard result.count == declaredOrder.count else {
            throw Failure("原生编译器动态库之间存在循环依赖，无法确定拓扑加载顺序。")
        }
        return result
    }

    private func tryReuseVerifiedCache(
        cacheDir: URL,
        componentID: String,
        version: String,
        teamID: String,
        certificateFingerprint: String,
        orderedRelLibs: [String],
        sourceDigests: [String: String],
        verifyContext: AppleCodeSignatureVerifier.VerifierContext,
        now: Date
    ) -> (cachedURLs: [URL], lvResults: [GuestKernelLVResult])? {
        let manifestURL = cacheDir.appendingPathComponent("cache-manifest.json")
        guard fm.fileExists(atPath: manifestURL.path),
              let data = try? Data(contentsOf: manifestURL) else {
            return nil
        }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let cached = try? dec.decode(CacheManifest.self, from: data),
              cached.schemaVersion == 1,
              cached.componentID == componentID,
              cached.version == version,
              cached.teamID == teamID,
              cached.certificateFingerprint == certificateFingerprint,
              cached.orderedLibraries == orderedRelLibs,
              cached.sourceDigests == sourceDigests else {
            return nil
        }

        var urls = [URL]()
        var lvResults = [GuestKernelLVResult]()
        urls.reserveCapacity(orderedRelLibs.count)

        for rel in orderedRelLibs {
            let fileURL = cacheDir.appendingPathComponent(rel)
            guard (try? fm.destinationOfSymbolicLink(atPath: fileURL.path)) == nil,
                  fm.fileExists(atPath: fileURL.path),
                  let expectedResigned = cached.resignedDigests[rel],
                  let binaryData = try? Data(contentsOf: fileURL),
                  AppleCodeSigningDigest.sha256Hex(binaryData) == expectedResigned else {
                return nil
            }
            let identifier = cached.identifiers[rel] ?? Self.signingIdentifier(for: rel)
            let verification = AppleCodeSignatureVerifier.verifyStandaloneDylib(
                binaryData,
                expectedIdentifier: identifier,
                expectedTeamID: teamID,
                context: verifyContext,
                now: now
            )
            guard verification.verified else {
                return nil
            }
            let lv = kernelLVVerifier(fileURL)
            if lv.evaluated && !lv.passed {
                return nil
            }
            lvResults.append(lv)
            urls.append(fileURL)
        }
        return (urls, lvResults)
    }

    private func makeVerifierContext(
        session: SigningCertificateManager.ActiveSigningSession
    ) -> AppleCodeSignatureVerifier.VerifierContext {
        AppleCodeSignatureVerifier.VerifierContext(
            verifySignature: { cert, attrs, sig, alg in
                try session.verifyCodeDirectoryCMSSignature(
                    certificateDER: cert,
                    derSignedAttrsSet: attrs,
                    signature: sig,
                    algorithm: alg
                )
            },
            verifyCMSSignature: { cert, msg, sig, alg in
                try session.verifyCMSSignature(
                    certificateDER: cert,
                    message: msg,
                    signature: sig,
                    algorithm: alg
                )
            },
            evaluateTrust: { certs, date in
                session.evaluateCertificateChainTrust(certs, now: date)
            }
        )
    }

    private func copySiblingFrameworkInfoPlistIfPresent(
        for relativeLibraryPath: String,
        from component: ResolvedComponent,
        to stagingDir: URL
    ) {
        let parts = relativeLibraryPath.split(separator: "/")
        guard parts.count >= 2, parts[parts.count - 2].hasSuffix(".framework") else { return }
        let plistRel = parts.dropLast().joined(separator: "/") + "/Info.plist"
        guard let (data, cleanPath) = try? ComponentCore.readTrustedFileData(
            in: component,
            relativePath: plistRel,
            maxBytes: 256 * 1024
        ) else {
            return
        }
        let dst = stagingDir.appendingPathComponent(cleanPath)
        try? fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: dst, options: .atomic)
    }

    private static func requiredCacheRPaths(for relativeLibraryPath: String) -> [String] {
        let parts = relativeLibraryPath.split(separator: "/")
        if parts.count >= 2 && parts[parts.count - 2].hasSuffix(".framework") {
            return ["@loader_path/..", "@loader_path"]
        }
        return ["@loader_path"]
    }

    private static func signingIdentifier(for relativeLibraryPath: String) -> String {
        let clean = relativeLibraryPath.hasPrefix("Frameworks/")
            ? String(relativeLibraryPath.dropFirst("Frameworks/".count))
            : relativeLibraryPath
        let parts = clean.split(separator: "/")
        if parts.count >= 2 && parts[parts.count - 2].hasSuffix(".framework") {
            return String(parts[parts.count - 2].dropLast(".framework".count))
        }
        return (clean as NSString).lastPathComponent
    }

    private func applyExcludeFromBackup(to url: URL) {
        #if os(iOS) || os(macOS)
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
        #endif
    }
}

import Foundation
#if SAUGER_NYXIAN
import DeviceShell
import os
#elseif SAUGER_LIVE_PROCESS && os(iOS)
import DeviceShell
import os
#endif

extension Notification.Name {
    static let nativePackageProgress = Notification.Name("Sauger.nativePackageProgress")
}

enum NativeBuild {
    struct SigningDependencies: Sendable {
        let certificateManager: SigningCertificateManager
        let profileStore: ProvisioningProfileStore
        let projectSigningStore: ProjectSigningStore

        static func live() -> SigningDependencies {
            SigningDependencies(
                certificateManager: .makeDefault(),
                profileStore: .shared,
                projectSigningStore: .shared
            )
        }
    }

    static let buildGuidance = "native_build is build-only. Probe first. It never installs or launches artifacts. Check exit_code, signed, signing_verified and artifact paths."
    static let help = """
    \(buildGuidance) action=probe | plan | typecheck | compile | link | package.
    path is a relative source file or directory (up to 8 Swift/C/ObjC/C++/ObjC++ files).
    package also accepts an existing unsigned iPhoneOS arm64 .app. Project Info.plist and Resources/ are optional for source packages.
    sdk=none (default for freestanding Clang) or iphoneos (automatic for Swift, required for Apple APIs).
    signing=unsigned (default) | auto | signed (only for action=package; uses authorized Keychain SecIdentity/SecKey without exporting private keys, enforces per-project opt-in, restricted entitlements, and mandatory independent verification).
    For simulator execution of current workspace source, use app_runtime if available. Check action=capabilities before action=native_run (stage=auto or stage=live_process). Existing run/swift/objc use WASI.
    """
    static var spec: Object {
        Tools.function(
            "native_build",
            help,
            ["action":"string","path":"string","sdk":"string","signing":"string"],
            optional:["path","sdk","signing"]
        )
    }
    private static let gate = NSLock()
    private static let fm = FileManager.default
    private static let deadline = "Sauger.NativeBuild.deadline"

    static func checkCancellation() throws {
        try Task.checkCancellation()
        if Thread.current.isCancelled { throw CancellationError() }
        if let limit = Thread.current.threadDictionary[deadline] as? Double,
           ProcessInfo.processInfo.systemUptime >= limit { throw Failure("原生构建超过 180 秒，已停止后续阶段") }
    }

    static func run(
        _ args: Object,
        workspace: Workspace,
        signingDeps: SigningDependencies = .live(),
        now: Date = Date()
    ) async throws -> String {
        try Tools.validate(args,against:spec)
        let signingArg = (args["signing"] as? String ?? "unsigned").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let action = NativePlan.Action(rawValue:args["action"] as? String ?? ""),
              ["none","iphoneos"].contains(args["sdk"] as? String ?? "none"),
              ["unsigned","auto","signed"].contains(signingArg) else { throw Failure(help) }
        if signingArg != "unsigned" && action != .package {
            throw Failure("signing=\(signingArg) 仅适用于 action=package。")
        }
        let path = args["path"] as? String ?? "."
        _ = try workspace.url(path)
        guard path.utf8.count <= 512, path.rangeOfCharacter(from:.controlCharacters) == nil else {
            throw Failure("路径过长或包含控制字符")
        }
        try Task.checkCancellation()
        // The frontend needs more stack than an ordinary dispatch worker.
        // LLVM is process-global. Cancellation is cooperative between native calls.
        let worker = Worker()
        return try await withTaskCancellationHandler(operation:{
            try await withCheckedThrowingContinuation { result in
                worker.start {
                    do {
                        let output = try execute(
                            action,
                            path:path,
                            sdk:args["sdk"] as? String,
                            signingMode:signingArg,
                            workspace:workspace,
                            signingDeps:signingDeps,
                            now:now
                        )
                        result.resume(returning:output)
                    } catch { result.resume(throwing:error) }
                }
            }
        },onCancel:{ worker.cancel() })
    }

    private final class Worker: @unchecked Sendable {
        private let lock = NSLock()
        private var thread: Thread?
        private var cancelled = false
        func start(_ body: @escaping @Sendable ()->Void) {
            let item = Thread(block:body)
            item.stackSize = 16<<20
            lock.lock()
            thread = item
            if cancelled { item.cancel() }
            lock.unlock()
            item.start()
        }
        func cancel() {
            lock.lock()
            cancelled = true
            thread?.cancel()
            lock.unlock()
        }
    }

    private static func invoke(_ request: Object) throws -> Object {
        #if SAUGER_NYXIAN
        let payload = try json(request)
        guard let raw = sg_nyxian_step(payload) else { throw Failure("Nyxian 桥接没有返回值") }
        defer { free(raw) }
        return try object(String(cString:raw))
        #elseif SAUGER_LIVE_PROCESS
        return try NativeDylibToolchainLoader.shared.invoke(request)
        #else
        throw Failure("当前构建未链接内置原生编译器，也未启用 LiveProcess 动态编译器组件通道。请使用 -Nyxian 构建或 -Lite -LiveProcess 并在「设置 → 组件中心」导入原生编译器组件包。未调用 WASI。")
        #endif
    }

    static func redact(_ text: String, environment: NativeEnvironment, projectContainer: URL? = nil) -> String {
        var clean = text
        if let projectContainer {
            clean = clean.replacingOccurrences(of: projectContainer.path, with: "<project>")
        }
        for (url,alias) in [(environment.scratch,"<build>"),(environment.sdk,"<sdk>"),(environment.tools,"<tools>")] {
            clean = clean.replacingOccurrences(of:url.path,with:alias)
        }
        clean = clean.replacingOccurrences(of:NSHomeDirectory(),with:"<home>")
        clean = clean.replacingOccurrences(of:#"(?i)(bearer\s+|(?:token|api[_-]?key|password|secret)\s*[=:]\s*)[^\s,]+"#,
                                           with:"$1***",options:.regularExpression)
        return clean.replacingOccurrences(of:#"(?i)(sk-[a-z0-9_-]{10,}|gh[pousr]_[a-z0-9_]+|github_pat_[a-z0-9_]+)"#,
                                          with:"***",options:.regularExpression)
    }

    private static func execute(
        _ action: NativePlan.Action,
        path: String,
        sdk: String?,
        signingMode: String,
        workspace: Workspace,
        signingDeps: SigningDependencies,
        now: Date
    ) throws -> String {
        try checkCancellation()
        guard gate.try() else { throw Failure("另一项原生构建正在运行，请待其结束后重试") }
        defer { gate.unlock() }
        func progress(_ title: String) {
            guard action == .package else { return }
            let root = workspace.root.path
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .nativePackageProgress, object: title, userInfo: ["root": root])
            }
        }
        let start = ProcessInfo.processInfo.systemUptime
        Thread.current.threadDictionary[deadline] = start + 180
        defer { Thread.current.threadDictionary.removeObject(forKey:deadline) }
        func elapsed(_ from: TimeInterval) -> Int { Int((ProcessInfo.processInfo.systemUptime-from)*1000) }
        let temp = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let docs = fm.urls(for:.documentDirectory,in:.userDomainMask).first ?? URL(fileURLWithPath:NSHomeDirectory()).appendingPathComponent("Documents")
        let env = NativeEnvironment(tools:NativeEnvironment.resolveToolsDirectory(),
                                    sdk:docs.resolvingSymlinksInPath().appendingPathComponent("iPhoneOS.sdk"),scratch:temp)
        let projectContainer = ProjectLayout.descriptor(for: workspace.root).containerURL
        var log = ["native_build \(action.rawValue) · \(NativePlan.target) · input=\(path)"]
        func report(_ code: Int) -> String {
            "exit_code=\(code) elapsed_ms=\(elapsed(start))\n" + redact(log.joined(separator:"\n"),environment:env,projectContainer:projectContainer)
        }
        do {
            if action == .probe {
                log.append("package=可用 · 现有 run/swift/objc → WASI 独立路由")
                let result = try invoke(["route":"probe"])
                log.append("探测 \(result["stage"] as? String ?? "Nyxian") · CoreCompiler + MobileDevelopmentKit 0.11.4 · LLVM-On-iOS Swift 6.3.3")
                log.append(env.missing.isEmpty ? "Clang headers / Swift shims / compiler-rt 可用" : "资源缺失 \(env.missing)")
                log.append("Documents/iPhoneOS.sdk=\(env.sdkVersion ?? "未发现") · \(env.swiftInterface ?? "缺少 Swift interface") · 未执行编译")
                if let issue = env.swiftIssue { log.append("Swift 暂不可用 · " + issue) }
                if let diagnostics = result["diagnostics"] as? String, !diagnostics.isEmpty { log.append(diagnostics) }
                return report(result["ok"] as? Bool == true && env.missing.isEmpty ? 0 : 1)
            }
            let app = action == .package && path.hasSuffix(".app")
            guard !path.hasSuffix(".app") || app else { throw Failure("已有 .app 请使用 package") }
            let plan = try app ? nil : NativePlan(workspace,path:path,action:action,sdk:sdk)
            if let plan {
                log.append("计划 · SDK=\(plan.sdk ? "iphoneos" : "none") · " +
                    plan.jobs.map { $0.compiler + " " + $0.inputs.joined(separator:",") }.joined(separator:" → "))
                if action == .plan { log.append("仅计划，未调用编译器或链接器"); return report(0) }
            }
            try fm.createDirectory(at:temp,withIntermediateDirectories:false)
            defer { try? fm.removeItem(at:temp) }
            let bundle = try action == .package ? NativePackage(workspace:workspace,folder:plan?.folder ?? path,existing:app) : nil
            var outputs = [URL]()
            if let plan {
                #if !SAUGER_NYXIAN
                _ = try invoke(["route":"probe"])
                #endif
                progress("正在准备源码与 SDK…")
                try env.stage(plan)
                if plan.sdk { log.append("SDK \(env.sdkVersion ?? "?") · \(env.swiftInterface ?? "无 Swift 接口") · 编译器 6.3.3") }
                let libraries = try bundle?.stageFrameworks(in:temp.appendingPathComponent("Frameworks")) ?? []
                for step in plan.jobs {
                    try checkCancellation()
                    #if SAUGER_NYXIAN || (SAUGER_LIVE_PROCESS && os(iOS))
                    let available = os_proc_available_memory() / 1_048_576
                    let reserve = step.route == .swift ? 1024 : 256
                    guard available == 0 || available >= reserve else { throw Failure("当前可用内存 \(available) MiB，不足 \(reserve) MiB") }
                    #endif
                    let request = env.request(step,plan:plan,check:action == .typecheck,libraries:libraries)
                    let begin = ProcessInfo.processInfo.systemUptime
                    progress(step.route == .lld ? "正在链接 arm64 主程序…" : "正在编译源码…")
                    let response = try invoke(request)
                    let ok = response["ok"] as? Bool == true
                    let stage = response["stage"] as? String ?? "未知阶段"
                    let argv = response["argv"] as? [String]
                    log.append("\(stage) · \(argv == nil ? "未执行" : "调用 " + step.compiler) · \(elapsed(begin)) ms · result=\(ok)")
                    if let argv {
                        let command = argv.joined(separator:" ")
                        log.append("argv " + String(command.prefix(2500)) + (command.count > 2500 ? " …[截断]" : ""))
                    }
                    if let diagnostics = response["diagnostics"] as? String, !diagnostics.isEmpty {
                        log.append(String(diagnostics.prefix(4000)))
                    }
                    try checkCancellation()
                    guard ok else { return report(1) }
                    if action == .typecheck && step.route == .swift { continue }
                    let file = temp.appendingPathComponent(step.output)
                    guard fm.fileExists(atPath:file.path) else { throw Failure("编译器未生成 \(step.output)") }
                    _ = try NativeMachO(NativePackage.read(file),kind:step.route == .lld ? .executable : .object)
                    if action == .typecheck { log.append("Clang 以临时对象检查，完成后丢弃"); continue }
                    if step.route == .lld { outputs.removeAll() }
                    outputs.append(file)
                }
            }
            if let bundle {
                let begin = ProcessInfo.processInfo.systemUptime
                let projectKey = ProjectLayout.stableSigningKey(for: workspace.root)
                let signingConfig = signingDeps.projectSigningStore.load(workspaceRoot: workspace.root)
                let shouldSign: Bool
                switch signingMode {
                case "signed":
                    guard signingConfig.autoSignEnabled else {
                        throw Failure("当前项目未启用自动签名，请先在模拟器中为本项目显式开启「自动签名」，或使用 signing=unsigned 执行手动未签名导出。")
                    }
                    shouldSign = true
                case "auto":
                    shouldSign = signingConfig.autoSignEnabled
                default:
                    shouldSign = false
                }

                if shouldSign {
                    log.append("打包开始 · \(app ? "已有 .app" : "源码链接产物") · 本机开发签名（Keychain SecIdentity/SecKey，不导出私钥）")
                    progress("正在核验证书链与授权…")
                    let certStatus = signingDeps.certificateManager.inspect(now: now)
                    let profiles = signingDeps.profileStore.list()
                    let signingConfig = signingDeps.projectSigningStore.resolved(
                        workspaceRoot: workspace.root, status: certStatus, profiles: profiles, now: now)
                    let detectedBundle = SigningPreflightValidator.detectProjectBundleID(
                        workspace: workspace,
                        folder: plan?.folder ?? path
                    )
                    let preflight = SigningPreflightValidator.validate(
                        projectKey: projectKey,
                        config: signingConfig,
                        detectedBundleID: detectedBundle,
                        certificateStatus: certStatus,
                        profiles: profiles,
                        now: now, trustCheck: signingDeps.certificateManager.signingTrustCheck(status: certStatus, now: now)
                    )
                    guard preflight.allRequirementsMet,
                          let profileID = signingConfig.selectedProfileID,
                          let profile = profiles.first(where: { $0.id == profileID }) else {
                        throw Failure("本机开发签名预检未通过（已中止且未回退为未签名或伪签名）：\(preflight.summary)")
                    }
                    let rawProfileData = try signingDeps.profileStore.rawProfileData(id: profile.id)
                    let session = try signingDeps.certificateManager.openActiveSigningSession(now: now)
                    let signReq = AppleBundleCodeSigner.Request(
                        profile: profile,
                        rawProfileData: rawProfileData,
                        bundleIdentifier: preflight.effectiveBundleID,
                        requestedEntitlements: signingConfig.requestedEntitlements,
                        session: session,
                        signingTime: now
                    )
                    progress("正在签名并组装 IPA…")
                    let outcome = try AppleBundleCodeSigner.exportAndVerifySignedIPA(
                        package: bundle,
                        binary: outputs.last,
                        directory: temp,
                        request: signReq
                    ) { line in
                        log.append(line)
                        if line.hasPrefix("已签名 IPA 打包") { progress("正在独立验签…") }
                    }
                    outputs = [outcome.ipaURL]
                    log.append("signed=true signing_verified=true cdhash=\(outcome.verification.cdHashSHA256) team=\(outcome.verification.teamID) bundle_id=\(outcome.verification.bundleID) key_alg=\(outcome.verification.keyAlgorithm) frameworks_signed=\(outcome.diff.frameworksSigned.count) macho_delta=+\(outcome.diff.machOByteDelta)")
                    log.append("签名与独立验签完成 · \(elapsed(begin)) ms · 注意：仅产出已签名 IPA，不直接在 iOS 上启动该二进制")
                } else {
                    log.append("打包开始 · \(app ? "已有 .app" : "源码链接产物") · 未签名")
                    progress("正在生成未签名 IPA…")
                    outputs = [try bundle.export(binary:outputs.last,directory:temp) { log.append($0) }]
                    log.append("signed=false signing_verified=false")
                    log.append("打包完成 · \(elapsed(begin)) ms")
                }
            }
            guard !outputs.isEmpty else { return report(0) }
            progress("正在复核 SHA-256 并保存到项目…")
            let name = "NativeBuild-" + UUID().uuidString
            let isIPAOutput = action == .package || outputs.allSatisfy { $0.pathExtension.lowercased() == "ipa" }
            let publish = try ProjectArtifacts.publishTarget(for: workspace, buildFolderName: name, isIPA: isIPAOutput)
            var details = [String]()
            var total = 0
            for file in outputs {
                try checkCancellation()
                let data = try NativePackage.read(file,limit:100<<20)
                total += data.count
                guard total <= 100<<20 else { throw Failure("产物总大小超过 100 MiB") }
                details.append("artifact=\(publish.relativePrefix)/\(file.lastPathComponent) bytes=\(data.count) SHA256=\(NativeZip.digest(data))")
            }
            try ParallelWorkspace.serialized {
                try checkCancellation()
                // The project and temporary directory can be on different
                // volumes. Publish via a unique sibling for an atomic rename.
                let destination = publish.baseDir.appendingPathComponent(name, isDirectory: true)
                let staging = publish.baseDir.appendingPathComponent("." + name, isDirectory: true)
                guard !ProjectLayout.isSymbolicLink(publish.baseDir), ProjectLayout.isDirectory(publish.baseDir) else {
                    throw Failure("项目输出目录不可用或包含符号链接")
                }
                try fm.createDirectory(at:staging,withIntermediateDirectories:false)
                defer { try? fm.removeItem(at:staging) }
                for file in outputs {
                    try checkCancellation()
                    let leaf = file.lastPathComponent
                    guard !leaf.isEmpty, !leaf.contains("/"), !leaf.contains("\\"), leaf != ".", leaf != ".." else {
                        throw Failure("构建输出文件名无效")
                    }
                    let target = staging.appendingPathComponent(leaf, isDirectory: false)
                    try fm.copyItem(at:file,to:target)
                }
                try checkCancellation()
                try fm.moveItem(at:staging,to:destination)
            }
            log.insert(contentsOf:details,at:1)
            return report(0)
        } catch is CancellationError { throw CancellationError() }
        catch {
            let cleaned = error.localizedDescription
                .replacingOccurrences(of:workspace.root.path,with:"<project>")
                .replacingOccurrences(of:projectContainer.path,with:"<project>")
            log.append("失败 · " + cleaned)
            return report(1)
        }
    }
}

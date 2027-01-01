import Foundation

enum Tools {
    static func function(_ name: String, _ help: String, _ args: [String:String] = [:],
                         optional: [String] = []) -> Object {
        let fields = args.mapValues { type -> Object in
            if type == "questions" {
                let string = ["type":"string"]
                let choice: Object = ["type":"object","properties":["label":string,"description":string],
                                      "required":["label","description"],"additionalProperties":false]
                let options: Object = ["type":"array","items":choice,"minItems":2,"maxItems":3]
                let question: Object = ["type":"object","required":["id","header","question","options"],
                    "properties":["id":string,"header":string,"question":string,"options":options] as Object,
                    "additionalProperties":false]
                return ["type":"array","items":question,"minItems":1,"maxItems":3]
            }
            if type == "plan" {
                return ["type":"array","items":["type":"object","properties":[
                    "step":["type":"string"], "status":["type":"string","enum":["pending","in_progress","completed"] as [String]] as Object
                ], "required":["step","status"],"additionalProperties":false] as Object]
            }
            return ["type":type]
        }
        return ["type":"function","name":name,"description":help,"strict":false,
                "parameters":["type":"object","properties":fields,"additionalProperties":false,
                              "required":args.keys.filter { !optional.contains($0) }.sorted()] as Object]
    }

    static let linuxGuide = "Default: Debian Linux ARM64 (dash -c). Use apt-get update and apt-get install. Run commands directly, e.g. uname -m, without a linux prefix. linux alone opens an interactive PTY. /workspace mounts the authorized worktree with live writes. Packages persist per worktree and distribution. Use loopback for development services and stop them after testing. Never access credentials. Use lite <command> for the lightweight shell (lite help). Project git, run, swift, objc and test-python use host tools. Use native_build and app_runtime when available for iOS builds, signing and simulation."

    static let restrictedLinuxGuide = "Restricted Debian ARM64 checks run directly: uname -m, check FILE (dash -n), wc -l FILE, test -s FILE, sha256sum FILE. The old linux check FILE form also works. Each check gets a fresh offline guest with at most one relative UTF-8 file. No project mount, writes, pipes or PTY."
    static let lightweightGuide = "Linux unavailable in this context. Use the Sauger lightweight shell directly or via lite <command> (lite help). No PTY or system SDK. Supports basic file commands, pipelines, local run and test commands. Programs use project text snapshots and may write UTF-8 changes."
    static let workerGuide = "Lightweight fallback only for single fixed-argument local run/test commands. No shell scripts, pipes, redirection or pip. Edit the isolated copy with apply_patch."

    static func commandGuide(linuxEnabled: Bool, restrictedLinux: Bool, isolated: Bool) -> String {
        if isolated {
            return (restrictedLinux ? restrictedLinuxGuide : "Linux unavailable in this copy.") + " " + workerGuide
        }
        if restrictedLinux { return restrictedLinuxGuide + " Other commands use the isolated lightweight shell (lite help)." }
        return linuxEnabled ? linuxGuide : lightweightGuide
    }

    static func specs(customPatch: Bool, shellEnabled: Bool = true, linuxEnabled: Bool = false,
                      restrictedLinux: Bool = false, isolated: Bool = false) -> [Object] {
        let guest = commandGuide(linuxEnabled: linuxEnabled, restrictedLinux: restrictedLinux, isolated: isolated)
        let patch = "Edit UTF-8 files relative to project. Use *** Begin Patch, *** Add File: path (+ lines), *** Delete File: path, or *** Update File: path with optional *** Move to: path and @@ hunks (space context, - old, + new), then *** End Patch. Each directive on its own line."
        var specs: [Object] = [
            function("list_files", "List a project directory. Use . for root.", ["path":"string"]),
            function("read_file", "Read numbered lines. Offset starts at 1.", ["path":"string","offset":"integer","limit":"integer"],optional:["offset","limit"]),
            function("search_text","Find literal text in project UTF-8 files.",["query":"string"]),
            function("view_image","Inspect a local PNG or JPEG.",["path":"string"]),
            FileShareLink.spec,
            customPatch ? ["type":"custom","name":"apply_patch","description":patch,"format":["type":"text"]] :
                function("apply_patch",patch,["patch":"string"]),
            function("exec_command","\(guest) Use a relative workdir. Poll session_id via write_stdin until exit_code. Prefer yield_time_ms=30000. Never claim tests passed without a final result.",
                     ["cmd":"string","workdir":"string","yield_time_ms":"integer","tty":"boolean","max_output_tokens":"integer"],
                     optional:["workdir","yield_time_ms","tty","max_output_tokens"]),
            function("write_stdin","Write to your own running session. Empty chars polls output. Check exit_code." + (linuxEnabled ? " Linux PTY input is sent as typed; include newline for a command. Stop using a session after user takeover." : ""),
                     ["session_id":"integer","chars":"string","yield_time_ms":"integer","max_output_tokens":"integer"],
                     optional:["chars","yield_time_ms","max_output_tokens"]),
            function("update_plan","Update task steps. At most one in_progress.",["plan":"plan","explanation":"string"],optional:["explanation"]),
            function("request_user_input","Ask for missing task information or a genuine decision. Never request confirmation of an already authorized tool call. Provide one to three questions with choices and wait for actual answers.",["questions":"questions"]),
            function("send_message_to_user_async","Show progress to the user.",["message":"string"]),
            function("environment_info","Get the current OS and selected shell."),
            function("curr_time","Return current ISO 8601 time."),
            function("sleep","Pause briefly, at most 10 seconds.",["duration_ms":"integer"])
        ]
        #if SAUGER_NATIVE_GIT
        specs.append(function("git_status","Read the current branch and changed paths in-process without Bash. Prefer this to shell git status."))
        specs.append(function("git_diff","Read local status, staged and unstaged patches without Bash. Prefer this to shell git diff."))
        #endif
        if shellEnabled {
            specs.append(NativeBuild.spec)
            specs.append(AppRuntimeTool.spec)
        }
        if !shellEnabled {
            specs.removeAll { ["exec_command","write_stdin"].contains($0["name"] as? String ?? "") }
        }
        return specs
    }

    static func validate(_ args: Object, against spec: Object) throws {
        guard let parameters = spec["parameters"] as? Object,
              let fields = parameters["properties"] as? [String:Object],
              let required = parameters["required"] as? [String] else { throw Failure("工具参数定义无效") }
        let missing = required.filter { args[$0] == nil }
        guard missing.isEmpty else { throw Failure("工具参数缺失：" + missing.joined(separator:"、")) }
        for (key,value) in args {
            let valid: Bool
            switch fields[key]?["type"] as? String {
            case "string": valid = value is String
            case "integer": valid = value is Int && (value as? NSNumber).map { String(cString: $0.objCType) != "c" } == true
            case "boolean": valid = (value as? NSNumber).map { String(cString: $0.objCType) == "c" } ?? false
            case "array": valid = value is [Object]
            default: valid = false
            }
            if !valid { throw Failure("无效的工具参数 \(key)") }
        }
    }
}

/// The tool never selects a third-party manifest service. External HTTPS
/// identities always go through the system picker and password field.
enum IPAInstallAuthorization: Equatable {
    case submit, selectIdentity, requireUserSelection

    static func next(mode: InstallMode, externalIdentity: Bool, userInitiated: Bool) -> Self {
        switch mode {
        case .oneTap: return userInitiated ? .submit : .requireUserSelection
        case .local: return externalIdentity ? .selectIdentity : .submit
        }
    }
}

/// Owned by one mounted simulator and limited to the turn that listed the copies.
struct IPAListGrant {
    let turn: UUID
    let digests: [UUID: String]

    func matches(turn: UUID, id: UUID, digest: String) -> Bool {
        self.turn == turn && digests[id] == digest
    }
}

struct Review: Identifiable {
    let id = UUID()
    let title: String
    let detail: String
    var needsText = false
    var options: [String] = []
    var acceptsTurnGrant = true
    var decision: BotGate?

    // Compatibility with hosts that report a denial as text instead of nil.
    // Never apply this to question answers, where "no" is meaningful data.
    static func permitsOperation(_ response: String?) -> Bool {
        guard let response else { return false }
        let decision = response.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["拒绝", "取消", "deny", "reject", "no", "cancel"].contains(decision)
    }
}

enum Activity {
    case thinking(Bool)
    case summaryPreview(String)
    case summary(String,Int?,Int?)
    case activity(Entry)
    case runningTool(String,String?)
    case patchSummary([PatchSummary])
    case agent(String,String,String)
    case worker(WorkerUpdate)
    case checkpoint([Object])
    case context(String,Int)
    case usage(TokenUsage)
    case delta(String)
    case message(String)
    case tool(String,String,failed:Bool)
    case plan(String)
}

/// App-owned actions exist only on a user-initiated lead turn. Never pass
/// this capability to isolated copies, event readers or child chats.
struct ProjectActions {
    let specs: [Object]
    let guidance: String
    let coreGuidance: String
    let deferredGuidance: [DynamicToolsetID: String]
    let invoke: @MainActor (String,Object,String) async throws -> String

    init(
        specs: [Object],
        guidance: String,
        coreGuidance: String? = nil,
        deferredGuidance: [DynamicToolsetID: String] = [:],
        invoke: @escaping @MainActor (String,Object,String) async throws -> String
    ) {
        self.specs = specs
        self.guidance = guidance
        self.coreGuidance = coreGuidance ?? guidance
        self.deferredGuidance = deferredGuidance
        self.invoke = invoke
    }
}

struct LocalTools {
    let workspace: Workspace
    let shell: Shell
    let review: (Review) async -> String?
    let emit: (Activity) -> Void
    // Read again on every decision, including the staged-diff check inside a command.
    var fullAccess: () async -> Bool = { false }
    var readOnly = false
    var isolated = false
    var dynamicToolLoading = false
    var validateTarget: (@MainActor () throws -> Void)?
    var simulatorScope = SimulatorCallScope()
    var validateWorkerMerge: (() throws -> Void)?
    var validateWorkerAccess: (() throws -> Void)?
    var features: TurnTools?
    var projectActions: ProjectActions?
    var workerContext: WorkerContext?
    var workerID: String?
    var buildOwner: BotBuildRecovery.Scope?
    var allowCoordinatorReview: () async -> Bool = { false }
    var parentMessages: [Object] = []
    var componentCore: ComponentCore = .shared
    var localMCPExecutor: LocalMCPExecutor = DefaultLocalMCPExecutor()
    static let workerTools: Set<String> = ["list_files","read_file","search_text","curr_time","read_skill","read_agents","list_skills"]

    var linuxEnabled: Bool {
        guard !isolated, !readOnly, workerContext == nil, workerID == nil,
              shell.supportsProjectLinux(in: workspace) else { return false }
        guard let runtime = features?.botRuntime else { return true }
        guard let binding = runtime.expectedBinding else { return false }
        return runtime.policy.canWrite && runtime.workspaceMode == .project &&
            runtime.root.path == workspace.root.path && runtime.enforceBinding &&
            runtime.expectedRootFingerprint == binding.directoryFingerprint
    }

    var restrictedLinux: Bool {
        shell.restrictedLinuxAvailable && !readOnly &&
        (isolated || (workspace.mode == .botIsolated && features?.botRuntime?.policy.canWrite == true))
    }

    func validateAccess() async throws {
        try Task.checkCancellation()
        if let validateTarget { try await validateTarget() }
        try features?.botRuntime?.validate()
        try Task.checkCancellation()
    }

    // Serialize the final card check and the local read with pause/transfer.
    // No model, host callback or approval is awaited under the store lock.
    private func checkedRead<T>(_ body: () throws -> T) throws -> T {
        guard validateWorkerAccess != nil || features?.botRuntime?.followUp != nil else { return try body() }
        return try BotStore.shared.transaction {
            try validateWorkerAccess?()
            try features?.botRuntime?.validate()
            return try body()
        }
    }

    /// Evaluate the host grant at the point of use, including callbacks from
    /// an already running command. A prompt or tool argument cannot set it.
    func hasAutomaticAccess() async -> Bool {
        guard !readOnly, features?.botRuntime?.policy.autoApprove != false,
              await fullAccess() else { return false }
        return (try? await validateAccess()) != nil
    }

    /// A permission check has no user answer. Keep it separate from actual
    /// input, including gates, handoffs and grants for a different project.
    func permitsOperation(_ item: Review, policy: BotPolicy? = nil) async -> Bool {
        guard !item.needsText, !readOnly, (try? await validateAccess()) != nil else { return false }
        if item.acceptsTurnGrant, policy?.autoApprove != false, await hasAutomaticAccess() { return true }
        guard (try? await validateAccess()) != nil else { return false }
        let permitted = Review.permitsOperation(await review(item))
        guard (try? await validateAccess()) != nil else { return false }
        return permitted
    }

    /// Legacy callbacks expect a non-nil token for permission. Never return
    /// this token as the answer to a question.
    func operationReview(_ item: Review) async -> String? {
        if !item.needsText { return await permitsOperation(item) ? "" : nil }
        guard (try? await validateAccess()) != nil else { return nil }
        guard let answer = await review(item),
              !answer.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              (try? await validateAccess()) != nil else { return nil }
        return answer
    }

    private func approve(_ title: String, _ detail: String) async -> Bool {
        await permitsOperation(Review(title:title,detail:detail))
    }

    private func ask(_ title: String, _ detail: String) async throws {
        let accepted = await approve(title,detail)
        try Task.checkCancellation()
        guard accepted else {
            try await validateAccess()
            throw Failure("本次操作未获授权或已被拒绝，请勿重试")
        }
    }

    func run(_ name: String, _ args: Object, callID: String = "") async throws -> Any {
        try await validateAccess()
        guard features?.botRuntime?.finishingReview != true else { throw Failure("复核已收尾") }
        if let workerContext,let result = try await workerContext.run(name,args) { return result }
        if let runtime = features?.botRuntime {
            guard runtime.permits(name) else { throw Failure("此 Bot 没有操作权限") }
            if name.hasPrefix("github_") || name.hasPrefix("actions_") || name.hasPrefix("mcp_") ||
                name == "web_search" || name == "read_webpage" || name.hasPrefix("browser_") {
                try BotConnectors.authorize(
                    name,
                    args,
                    botID: runtime.bot.id,
                    store: runtime.store,
                    componentCore: runtime.componentCore,
                    projectKey: ComponentCore.projectKey(for: workspace)
                )
            }
        }
        guard !isolated || Self.isolatedTools.contains(name) else { throw Failure("副本无此权限") }
        guard !readOnly || Self.workerTools.contains(name) else { throw Failure("协作 Agent 仅可读取和搜索") }
        if let actions = projectActions, !readOnly, !isolated,
           let schema = actions.specs.first(where:{ $0["name"] as? String == name }) {
            try Tools.validate(args,against:schema)
            return try await actions.invoke(name,args,callID)
        }
        func str(_ key: String) -> String { args[key] as? String ?? "" }
        func number(_ key: String, _ fallback: Int) -> Int { args[key] as? Int ?? fallback }
        let path = str("path")
        let wait = number("yield_time_ms",1000)
        if ["exec_command","write_stdin","native_build"].contains(name), !shell.enabled {
            throw Failure("Command tools are disabled. Use native file and Git tools. No command was run.")
        }
        switch name {
        #if SAUGER_NATIVE_GIT
        case "git_status", "git_diff":
            let diff = name == "git_diff"
            let report = try await RepositoryReport.read(workspace.root, includeDiff:diff)
            try await ask(diff ? "将 Git 差异发送给模型？" : "将 Git 状态发送给模型？",report)
            return report
        #endif
        case "list_files": return try checkedRead { try workspace.list(path).joined(separator:"\n") }
        case "read_file":
            let lines = try checkedRead { try workspace.read(path) }.components(separatedBy:"\n")
            let start = max(1,number("offset",1))-1
            return lines.enumerated().dropFirst(min(start,lines.count)).prefix(min(800,max(1,number("limit",200))))
                .map { "\($0.offset+1)  \($0.element)" }.joined(separator:"\n")
        case "search_text": return try checkedRead { try workspace.search(str("query")) }
        case "view_image":
            let file = try workspace.url(path)
            let meta = try file.resourceValues(forKeys: [.fileSizeKey,.isRegularFileKey])
            guard meta.isRegularFile == true, let size = meta.fileSize, size <= 3_000_000 else { throw Failure("图片超过 3 MB 或文件不可用") }
            let data = try Data(contentsOf:file)
            let mime: String
            if data.starts(with: [137,80,78,71,13,10,26,10]) { mime = "image/png" }
            else if data.starts(with: [255,216,255]) { mime = "image/jpeg" }
            else { throw Failure("仅支持 PNG 和 JPEG") }
            try await ask("发送图片给模型",path)
            return [["type":"input_image","image_url":"data:\(mime);base64," + data.base64EncodedString()]]
        case "apply_patch":
            let patch = str("patch")
            let changes = try workspace.prepare(patch)
            try await ask("审阅 \(changes.count) 项文件变更", patch)
            try await validateAccess()
            try ParallelWorkspace.serialized {
                guard validateWorkerMerge != nil || features?.botRuntime != nil else {
                    try workspace.commit(changes)
                    return
                }
                try BotStore.shared.transaction {
                    try validateWorkerMerge?()
                    try features?.botRuntime?.validate()
                    try workspace.commit(changes)
                }
            }
            emit(.patchSummary(PatchSummary.describe(patch,changes:changes)))
            return "已写入 " + changes.map(\.path).joined(separator:", ")
        case "native_build":
            try Tools.validate(args,against:NativeBuild.spec)
            let nbAction = str("action")
            let nbSigning = (args["signing"] as? String ?? "unsigned").trimmingCharacters(in: .whitespacesAndNewlines)
            let usesSigning = nbAction == "package" && (
                nbSigning == "signed" ||
                (nbSigning == "auto" && ProjectSigningStore.shared.load(workspaceRoot: workspace.root).autoSignEnabled)
            )
            if usesSigning {
                try await ask(
                    "授权：本机开发签名并导出 IPA · " + (args["path"] as? String ?? "."),
                    "使用本机钥匙串已授权签名身份与项目所选 .mobileprovision 对 Sauger 构建产出的开发包执行标准开发签名与独立验签。不导出私钥、不上传源码、不启动产物。"
                )
            } else if nbAction != "probe" {
                try await ask("原生构建 · " + nbAction,
                    (args["path"] as? String ?? ".") + "\n读取项目源码、资源和依赖，编译或打包可能在项目内新建产物。诊断会发送给模型。不会执行、签名、安装或上传产物。")
            }
            return try await NativeBuild.run(args,workspace:workspace)
        case AppRuntimeTool.name:
            return try await AppRuntimeTool.run(
                args,
                workspace: workspace,
                shellEnabled: shell.enabled,
                approve: ask,
                simulatorScope: simulatorScope
            )
        case "exec_command":
            let command = try ModelCommand(str("cmd"), projectLinux: linuxEnabled,
                                           restrictedLinux: restrictedLinux, isolated: isolated)
            let relative = args["workdir"] as? String ?? "."
            let cwd = try workspace.url(relative)
            let scope: String
            switch command.backend {
            case .project: scope = "实时读写当前工作树，可联网和运行本机服务，软件包会保留。"
            case .restricted: scope = "一次性离线检查，最多只读一个文本文件。"
            case .lightweight: scope = "文件和 Git 操作可能修改项目，联网命令会访问网络。"
            }
            try await ask("运行命令 · \(relative)",str("cmd") + "\n\n\(command.backend.rawValue) · \(scope)工具输出将发往中转站。")
            let result = try await shell.start(command.line,cwd:cwd,tty:args["tty"] as? Bool ?? false,wait:wait,
                                               allowLinux:command.backend == .project,restrictedLinux:command.backend == .restricted) { diff in
                await approve(diff.hasPrefix("程序写入") ? "将程序输出写入项目？" :
                              diff.hasPrefix("本地 Git 操作") ? "确认本地 Git 操作" : "确认提交全部已暂存更改",diff)
            }
            return result.text
        case "write_stdin":
            let id = number("session_id",-1)
            if !str("chars").isEmpty { try await ask("向会话 \(id) 输入",str("chars")) }
            return try await shell.poll(id, chars:str("chars"), wait:wait).text
        case "update_plan":
            let plan = args["plan"] as? [Object] ?? []
            guard !plan.isEmpty, plan.filter({ $0["status"] as? String == "in_progress" }).count <= 1 else { throw Failure("计划格式有误") }
            let result = try plan.map { item -> String in
                guard let step = item["step"] as? String, let state = item["status"] as? String,
                      let icon = ["pending":"○","in_progress":"◉","completed":"✓"][state] else { throw Failure("计划状态有误") }
                return icon + " " + step
            }
            emit(.plan(result.joined(separator:"\n")))
            return "计划已更新"
        case "request_user_input":
            let questions = args["questions"] as? [Object] ?? []
            guard (1...3).contains(questions.count) else { throw Failure("问题数量无效") }
            var answers = [String:[String:[String]]]()
            for q in questions {
                try Task.checkCancellation()
                guard let id = q["id"] as? String, answers[id] == nil,
                      let header = q["header"] as? String, let question = q["question"] as? String,
                      let options = q["options"] as? [[String:String]], (2...3).contains(options.count),
                      options.allSatisfy({ $0["label"] != nil && $0["description"] != nil })
                else { throw Failure("问题格式无效") }
                let detail = question + "\n\n" + options.map {
                    ($0["label"] ?? "") + "  " + ($0["description"] ?? "")
                }.joined(separator:"\n")
                let request = Review(title:header,detail:detail,needsText:true,options:options.compactMap { $0["label"] })
                let response = await operationReview(request)
                try Task.checkCancellation()
                guard let response else { throw Failure("用户拒绝或未回答问题：\(header)（\(id)）") }
                answers[id] = ["answers":[response]]
            }
            return try json(["answers":answers])
        case "send_message_to_user_async": emit(.message(str("message"))); return "已展示"
        case "environment_info":
            if !shell.enabled || features?.botRuntime?.policy.canWrite == false {
                return "\(ProcessInfo.processInfo.operatingSystemVersionString) · cwd . · native tools only · no Bash or PTY"
            }
            let mode = await hasAutomaticAccess() ? "authorized tools run automatically" : "restricted access"
            let guide = Tools.commandGuide(linuxEnabled: linuxEnabled, restrictedLinux: restrictedLinux, isolated: isolated)
            return "\(ProcessInfo.processInfo.operatingSystemVersionString) · \(guide) · cwd . · \(mode)"
        case "curr_time": return ISO8601DateFormatter().string(from:Date())
        case "sleep":
            let ms = number("duration_ms",0)
            guard (1...10000).contains(ms) else { throw Failure("等待范围为 1 到 10000 毫秒") }
            try await Task.sleep(nanoseconds:UInt64(ms)*1_000_000)
            return "已等待 \(ms) 毫秒"
        case "list_skills","read_skill","read_agents":
            return try ProjectSkills.run(
                name,
                args,
                workspace: workspace,
                componentCore: componentCore,
                projectKey: ComponentCore.projectKey(for: workspace),
                botID: features?.botRuntime?.bot.id
            )
        case FileShareLink.toolName:
            let scope = features?.botRuntime?.project ?? FileShareLink.scopeID(for: workspace)
            return try FileShareLink.run(args, workspace: workspace, scope: scope)
        default:
            guard let features else { throw Failure("当前版本不支持 \(name)") }
            return try await features.run(name,args,tools:self)
        }
    }
}

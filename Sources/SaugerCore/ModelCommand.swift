import Foundation

/// Decide once, before approval. A failed guest command must never be replayed
/// by the lightweight interpreter (the guest may already have written files).
struct ModelCommand {
    enum Backend: String {
        case project = "Alpine Linux"
        case restricted = "受限 Linux"
        case lightweight = "轻量命令"
    }

    let backend: Backend
    let line: String

    init(_ input: String, projectLinux: Bool, restrictedLinux: Bool, isolated: Bool) throws {
        let fields = input.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard let first = fields.first else { throw Failure("请输入命令") }
        let lite = first == "lite"
        let explicit = LinuxTerminal.script(input) != nil
        if lite {
            guard fields.count == 2, LinuxTerminal.script(String(fields[1])) == nil else {
                throw Failure("请用 lite <轻量命令>，例如 lite help")
            }
            backend = .lightweight
            line = String(fields[1])
        } else if restrictedLinux && (explicit || ["uname", "check", "wc", "test", "sha256sum"].contains(first)) {
            backend = .restricted
            line = explicit ? input : "linux " + input
            try RestrictedLinux.validate(line)
        } else if explicit {
            guard projectLinux else { throw Failure("当前环境未授权或未提供 Linux，请用 lite <轻量命令>") }
            backend = .project
            line = input
        } else if projectLinux && ["xcodebuild", "codesign", "xcrun", "simctl", "native_build", "app_runtime"].contains(first) {
            throw Failure("iOS 编译、签名和模拟器请使用已授权的 native_build 或 app_runtime 专用工具")
        } else if projectLinux && !Self.usesHostCommand(input) {
            backend = .project
            line = "linux " + input
        } else {
            backend = .lightweight
            line = input
        }
        if isolated && backend == .lightweight { try LocalTools.checkIsolatedCommand(line) }
    }

    // Route whole pipelines through the existing host grammar, preserving Git
    // review and commit checks. A quoted argument containing "git" is just data.
    private static func usesHostCommand(_ input: String) -> Bool {
        let host: Set<String> = ["git", "run", "swift", "objc", "test-python", "help"]
        if let first = input.split(maxSplits: 1, whereSeparator: \.isWhitespace).first,
           host.contains(String(first)) { return true }
        guard input.contains("git"), let plan = try? CommandLine(input) else { return false }
        return plan.steps.contains { $0.pipeline.contains { $0.words.first?.constant == "git" } }
    }
}

#if SAUGER_NATIVE_GIT
import Foundation
#if canImport(DeviceShell)
import DeviceShell
#endif

enum RepositoryReport {
    static func read(_ root: URL, includeDiff: Bool) async throws -> String {
        try Task.checkCancellation()
        let fm = FileManager.default
        let git = root.appendingPathComponent(".git")
        guard (try? fm.attributesOfItem(atPath:git.path)[.type] as? FileAttributeType) == .typeDirectory
        else { throw Failure("本地只读模式需要项目内的 .git 目录。请检查项目是否完整。") }
        let capacity = 256 * 1024
        var chars = [CChar](repeating: 0, count: capacity)
        let result = sg_git_report(root.path, includeDiff ? 1 : 0, &chars, capacity)
        try Task.checkCancellation()
        let text = String(cString: chars)
        guard result == 0 else { throw Failure("Git 读取失败 · \(text)") }
        return text
    }
}
#endif

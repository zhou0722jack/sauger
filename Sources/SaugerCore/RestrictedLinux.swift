import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Fixed guest invocations with a single projected text file. Neither the
/// original path nor model-provided command text is passed to the guest shell.
struct RestrictedLinux: Sendable {
    let script: String
    let input: Data?

    static func isAuthorized(root: URL?, mode: Workspace.Mode, copy: ParallelWorkspace?) -> Bool {
        guard let root, root.isFileURL, UUID(uuidString: root.lastPathComponent) != nil else { return false }
        let fm = FileManager.default
        let parent = root.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        if let copy {
            let base = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("SaugerWorkerCopies-v1")
            return copy.root.path == root.path && parent.path == base.path
        }
        guard mode == .botIsolated, parent.lastPathComponent == "BotWorkspaces" else { return false }
        #if os(iOS)
        guard let support = try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                        appropriateFor: nil, create: false) else { return false }
        return parent.deletingLastPathComponent().path == support.resolvingSymlinksInPath().path
        #else
        return parent.pathComponents.starts(with: fm.temporaryDirectory.resolvingSymlinksInPath().pathComponents)
        #endif
    }

    static func validate(_ text: String) throws { _ = try parse(text) }

    private static func parse(_ text: String) throws -> (String, String?) {
        let parts = text.split(separator: " ").map(String.init)
        guard parts.first == "linux", text.utf8.count <= 1024 else { throw Failure("无效的受限 Linux 命令") }
        if parts == ["linux", "uname", "-m"] { return ("/bin/uname -m", nil) }
        let script: String
        switch Array(parts.dropLast()) {
        case ["linux", "check"]: script = "/bin/sh -n /workspace/input"
        case ["linux", "wc", "-l"]: script = "/usr/bin/wc -l /workspace/input"
        case ["linux", "test", "-s"]: script = "test -s /workspace/input"
        case ["linux", "sha256sum"]: script = "/usr/bin/sha256sum /workspace/input"
        default: throw Failure("受限 Linux 仅支持 uname -m、check 文件、wc -l 文件、test -s 文件、sha256sum 文件")
        }
        guard let name = parts.last, !name.hasPrefix("-"),
              name.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || "_-./".unicodeScalars.contains($0) }),
              name.components(separatedBy: "/").allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") }) else {
            throw Failure("仅接受单个固定的相对文件名")
        }
        return (script, name)
    }

    init(_ text: String, workspace: Workspace, folder: String) throws {
        let (script, name) = try Self.parse(text)
        self.script = script
        guard let name else { input = nil; return }
        let relative = folder == "." ? name : folder + "/" + name
        _ = try workspace.url(relative)
        let components = relative.components(separatedBy: "/")
        guard !components.contains(where: { $0.hasPrefix(".") }),
              !["memory", "skills"].contains(components[0].lowercased()) || workspace.mode != .botIsolated
        else { throw Failure("拒绝投影私有文件") }
        #if canImport(Darwin) || canImport(Glibc)
        // Pin each directory to a file descriptor and check the opened inode.
        var fd = open(workspace.root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw Failure("无法打开授权目录") }
        defer { close(fd) }
        for (index, component) in components.enumerated() {
            let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | (index < components.count - 1 ? O_DIRECTORY : 0)
            let next = openat(fd, component, flags)
            guard next >= 0 else { throw Failure("无法访问文件或路径包含链接") }
            close(fd)
            fd = next
        }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_size <= 1_048_576 else { throw Failure("只允许 1 MiB 以内的普通单链接文件") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let data = try handle.read(upToCount: 1_048_577) ?? Data()
        guard data.count == info.st_size, !data.contains(0), String(data: data, encoding: .utf8) != nil else {
            throw Failure("受限 Linux 只读取 UTF-8 文本")
        }
        input = data
        #else
        throw Failure("此设备不支持受限 Linux")
        #endif
    }
}

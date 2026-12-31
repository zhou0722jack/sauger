import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
// Swift's Glibc overlay does not expose Linux's exclusive rename.
@_silgen_name("renameat2")
private func renameExclusive(_ oldFD: Int32, _ old: UnsafePointer<CChar>,
                             _ newFD: Int32, _ new: UnsafePointer<CChar>, _ flags: UInt32) -> Int32
#endif

extension ProjectMigration {
    enum Backup {
        private static let fm = FileManager.default

        // Persist outside both the shared projects catalog and the purgeable tmp directory.
        // Custom Documents roots keep their own recovery data for isolated stores.
        static func base(_ root: URL) throws -> URL {
            var parent = root.deletingLastPathComponent()
            if parent.path == fm.urls(for: .documentDirectory, in: .userDomainMask).first?
                .standardizedFileURL.resolvingSymlinksInPath().path {
                parent = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: false)
            }
            let base = parent.appendingPathComponent(".SaugerMigration-v1", isDirectory: true)
            if ProjectLayout.entryExists(base), !ProjectLayout.isDirectory(base) {
                throw Failure("迁移备份目录不可用：\(base.path)")
            }
            return base
        }

        static func prepare(_ legacy: URL, hooks: Hooks) throws -> URL {
            let base = try base(legacy.deletingLastPathComponent())
            let bytes = try size(legacy)
            try fm.createDirectory(at: base.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !ProjectLayout.entryExists(base) { try create(base) }
            try requireSpace(bytes, at: base, hooks: hooks)
            let dir = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try create(dir)
            do {
                let copy = dir.appendingPathComponent("legacy-project")
                try fm.copyItem(at: legacy, to: copy)
                try hooks.injectFailure?(.afterBackupCopy)
                try compare(legacy, copy)
                try requireSpace(0, at: dir, hooks: hooks)
                return dir
            } catch {
                // This directory has never received an original. Do not recursively
                // delete a path that may have been replaced while copying.
                throw Failure("备份未通过校验，原仓库未改动。备份位置：\(dir.path)。\(error.localizedDescription)")
            }
        }

        static func create(_ dir: URL) throws {
            try fm.createDirectory(at: dir, withIntermediateDirectories: false,
                                   attributes: [.posixPermissions: 0o700])
        }

        private static func requireSpace(_ bytes: UInt64, at dir: URL, hooks: Hooks) throws {
            let available = try hooks.availableBytes?() ??
                (fm.attributesOfFileSystem(forPath: dir.path)[.systemFreeSize] as? NSNumber)?.uint64Value
            let reserve: UInt64 = 16 << 20
            guard let available, available >= reserve, bytes <= available - reserve else {
                throw Failure("磁盘可用空间不足或无法确认。请为完整备份及恢复预留至少 \(bytes / 1048576 + 17) MiB")
            }
        }

        private static func size(_ url: URL) throws -> UInt64 {
            let attributes = try fm.attributesOfItem(atPath: url.path)
            switch attributes[.type] as? FileAttributeType {
            case .typeDirectory:
                return try fm.contentsOfDirectory(atPath: url.path).reduce(UInt64(4096)) {
                    let (sum, overflow) = $0.addingReportingOverflow(try size(url.appendingPathComponent($1)))
                    guard !overflow else { throw Failure("项目过大，无法计算备份空间") }
                    return sum
                }
            case .typeSymbolicLink, .typeRegular:
                guard let bytes = attributes[.size] as? NSNumber else { throw Failure("无法读取文件大小") }
                return max(4096, bytes.uint64Value)
            default: throw Failure("项目包含无法备份的特殊文件：\(url.lastPathComponent)")
            }
        }

        // Check every entry (including hidden, ignored and untracked files), never
        // traverse symlink targets, and bound memory independently of pack/index size.
        static func compare(_ a: URL, _ b: URL) throws {
            let mismatch = Failure("迁移副本与原件不一致：\(a.lastPathComponent)")
            let left = try fm.attributesOfItem(atPath: a.path)
            let right = try fm.attributesOfItem(atPath: b.path)
            guard let kind = left[.type] as? FileAttributeType, kind == right[.type] as? FileAttributeType else {
                throw mismatch
            }
            switch kind {
            case .typeDirectory:
                let entries = try fm.contentsOfDirectory(atPath: a.path).sorted()
                guard try entries == fm.contentsOfDirectory(atPath: b.path).sorted() else { throw mismatch }
                for item in entries {
                    try compare(a.appendingPathComponent(item), b.appendingPathComponent(item))
                }
            case .typeSymbolicLink:
                guard try fm.destinationOfSymbolicLink(atPath: a.path) == fm.destinationOfSymbolicLink(atPath: b.path)
                else { throw mismatch }
            case .typeRegular:
                let source = try FileHandle(forReadingFrom: a)
                let copy = try FileHandle(forReadingFrom: b)
                while true {
                    let data = try source.read(upToCount: 256 << 10)
                    guard try data == copy.read(upToCount: 256 << 10) else { throw mismatch }
                    if data == nil || data?.isEmpty == true { break }
                }
                try source.close()
                try copy.close()
            default: throw mismatch
            }
        }

        static func write(_ bytes: Data, to url: URL) throws {
            try bytes.write(to: url, options: .withoutOverwriting)
            let handle = try FileHandle(forWritingTo: url)
            try handle.synchronize()
            try handle.close()
            guard try Data(contentsOf: url) == bytes else { throw Failure("迁移文件写入校验失败") }
        }

        // No copy/delete fallback across volumes and no overwriting even if Files
        // creates a same-name entry between the identity check and the rename.
        static func move(_ source: URL, _ destination: URL) throws {
            guard !ProjectLayout.entryExists(destination) else {
                throw Failure("同名路径冲突，已保留双方内容：\(destination.path)")
            }
            #if canImport(Darwin) || canImport(Glibc)
            let result = source.withUnsafeFileSystemRepresentation { old in
                destination.withUnsafeFileSystemRepresentation { new -> Int32 in
                    guard let old, let new else { return -1 }
                    #if canImport(Darwin)
                    return renamex_np(old, new, UInt32(RENAME_EXCL))
                    #else
                    return renameExclusive(AT_FDCWD, old, AT_FDCWD, new, 1) // RENAME_NOREPLACE
                    #endif
                }
            }
            guard result == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            #else
            try fm.moveItem(at: source, to: destination)
            #endif
        }
    }
}

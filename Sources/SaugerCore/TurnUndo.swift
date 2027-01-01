import Foundation

/// A preview is bound to a specific completed turn. Never substitute a newer
/// snapshot, even if the affected filenames happen to match.
struct TurnUndo: Sendable {
    let snapshot: TurnSnapshot
    let root: URL
    let conversation: String
    let mode: Workspace.Mode
    private let directory: URL?
    let rangeIDs: [String]

    static func range(root: URL, conversation: String, ids: [String], mode: Workspace.Mode = .project,
                      directory: URL? = nil) throws -> TurnUndo {
        try TurnSnapshot.withRange(root:root,conversation:conversation,ids:ids,directory:directory,consume:false) {
            TurnUndo(snapshot:$0,root:root,conversation:conversation,mode:mode,directory:directory,rangeIDs:ids)
        }
    }

    static func latest(root: URL, conversation: String, mode: Workspace.Mode = .project, directory: URL? = nil) throws -> TurnUndo? {
        guard let id = try TurnSnapshot.latest(root:root,conversation:conversation,directory:directory)?.id
        else { return nil }
        return try range(root:root,conversation:conversation,ids:[id],mode:mode,directory:directory)
    }

    private func workspace() throws -> Workspace {
        guard try FileManager.default.attributesOfItem(atPath: root.path)[.type] as? FileAttributeType == .typeDirectory
        else { throw Failure("项目目录已改变，请重新打开项目。") }
        return try Workspace(root, mode: mode)
    }

    private func verify(_ url: URL, data: Data?, mode: Int?, path: String) throws {
        let fm = FileManager.default
        let conflict = Failure("文件已改变，无法安全撤销 · \(path)")
        guard let data else {
            guard !fm.fileExists(atPath: url.path) else { throw conflict }
            return
        }
        let attributes = try fm.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.size] as? NSNumber)?.intValue == data.count,
              (attributes[.referenceCount] as? NSNumber)?.intValue ?? 1 == 1,
              try Data(contentsOf: url) == data else { throw conflict }
        #if !os(Windows)
        if let mode {
            guard let current = attributes[.posixPermissions] as? NSNumber,
                  current.intValue & 0o777 == mode else { throw conflict }
        }
        #endif
    }

    func conflicts() throws -> Set<String> {
        let ws = try workspace()
        var blocked = Set<String>()
        var seen = Set<String>()
        for change in snapshot.changes {
            try Task.checkCancellation()
            guard change.path != ".", seen.insert(change.path.lowercased()).inserted else {
                throw Failure("快照有重复或无效路径，无法安全撤销。")
            }
            do {
                try verify(ws.url(change.path), data: change.after, mode: change.afterMode, path: change.path)
            } catch {
                blocked.insert(change.path)
            }
        }
        return blocked
    }

    func apply() throws {
        try apply(commit:{})
    }

    func apply(commit: () throws -> Void) throws {
        try Task.checkCancellation()
        try TurnSnapshot.withRange(root:root,conversation:conversation,ids:rangeIDs,directory:directory,consume:true) {
            guard $0.changes == snapshot.changes else { throw Failure("快照在预览后已变化。") }
            try install(commit)
        }
    }

    /// Stage all replacement data before touching the working tree, then move
    /// originals aside so rollback does not depend on free space or permissions.
    private func install(_ commit: () throws -> Void) throws {
        if let path = try conflicts().sorted().first {
            throw Failure("文件已改变，未执行撤销 · \(path)")
        }
        let ws = try workspace()
        let fm = FileManager.default
        let stage = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        var keepBackups = false
        defer { if !keepBackups { try? fm.removeItem(at: stage) } }
        func staged(_ index: Int) -> URL { stage.appendingPathComponent("restore-\(index)") }
        for (index, change) in snapshot.changes.enumerated() {
            try Task.checkCancellation()
            if let bytes = change.before {
                let url = staged(index)
                try bytes.write(to: url)
                #if !os(Windows)
                if let mode = change.beforeMode {
                    try fm.setAttributes([.posixPermissions: mode & 0o777], ofItemAtPath: url.path)
                }
                #endif
            }
        }
        struct Step {
            let index: Int
            let backup: URL?
            var installed = false
        }
        var steps: [Step] = []
        do {
            for (index, change) in snapshot.changes.enumerated() {
                try Task.checkCancellation()
                let file = try ws.url(change.path)
                try verify(file, data: change.after, mode: change.afterMode, path: change.path)
                let backup = change.after == nil ? nil : stage.appendingPathComponent("original-\(index)")
                if let backup { try fm.moveItem(at: file, to: backup) }
                steps.append(Step(index: index, backup: backup))
                if let backup {
                    try verify(backup, data: change.after, mode: change.afterMode, path: change.path)
                }
                if change.before != nil {
                    try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(at: staged(index), to: ws.url(change.path))
                    steps[steps.count - 1].installed = true
                }
            }
            for change in snapshot.changes {
                try Task.checkCancellation()
                try verify(ws.url(change.path), data: change.before, mode: change.beforeMode, path: change.path)
            }
            try commit()
        } catch {
            var failures = [String]()
            for step in steps.reversed() {
                let change = snapshot.changes[step.index]
                do {
                    let file = try ws.url(change.path)
                    if step.installed {
                        try verify(file, data: change.before, mode: change.beforeMode, path: change.path)
                        try fm.moveItem(at: file, to: staged(step.index))
                    }
                    if let backup = step.backup { try fm.moveItem(at: backup, to: file) }
                } catch { failures.append(change.path) }
            }
            if !failures.isEmpty {
                keepBackups = true
                throw Failure("回滚遇到冲突，请检查 \(failures.joined(separator: "、"))。临时备份保留在 \(stage.path)")
            }
            throw error
        }
    }
}

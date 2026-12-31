import Foundation

extension ProjectMigration {
    /// Immutable intent, published before the first rename. Each moved directory and each
    /// old/new pointer has a distinct identity. A restart can therefore replay the inverse
    /// even when the process stopped between two renames or in the middle of recovery.
    struct Record: Codable {
        struct Linked: Codable {
            let folder, admin, directoryID, adminID: String
        }

        struct Change: Codable {
            enum Target: Codable {
                case main, config, common(Linked), gitdir(Linked), sibling(Linked)
            }
            let target: Target
            let originalID: String?
            let original: Data?
            let replacementID: String
            let replacement: Data
        }

        let project: String
        let rootID, recoveryID, stageID, mainID, gitID: String
        let links: [Linked]
        let changes: [Change]
        let bots: [String: BotProjectBinding]
        let signing: ProjectSigningStore.Migration?

        var folders: [String] { [project] + links.map(\.folder) }
    }

    struct Transaction {
        let root, directory: URL
        let record: Record
        var project: URL { root.appendingPathComponent(record.project, isDirectory: true) }
        var stage: URL { directory.appendingPathComponent("stage", isDirectory: true) }
        var backup: URL { directory.appendingPathComponent("legacy-project", isDirectory: true) }
        var pending: URL { directory.appendingPathComponent("pending.json") }
        var updates: URL { directory.appendingPathComponent("bindings.json") }

        static func prepare(_ check: Preflight, store: ProjectStore, botStore: BotStore?,
                            signingStore: ProjectSigningStore?, hooks: Hooks) throws -> Self {
            let root = store.root
            let legacy = root.appendingPathComponent(check.projectID, isDirectory: true)
            let git = legacy.appendingPathComponent(".git")
            let rootID = try BotWorkspace.directoryFingerprint(root, forMigration: true)
            let mainID = try BotWorkspace.directoryFingerprint(legacy, forMigration: true)
            let gitID = try BotWorkspace.directoryFingerprint(git, forMigration: true)
            let signing = try signingStore?.migrationSnapshot(for: legacy)
            let links = try check.linkedWorktrees.map {
                Record.Linked(folder: $0.folderName, admin: $0.adminName,
                              directoryID: try BotWorkspace.directoryFingerprint($0.worktreeURL, forMigration: true),
                              adminID: try BotWorkspace.directoryFingerprint($0.adminURL, forMigration: true))
            }
            let bots = try affectedBots([check.projectID] + links.map(\.folder), root: root, store: botStore)
            let dir = try Backup.prepare(legacy, hooks: hooks)
            let stage = dir.appendingPathComponent("stage")
            try Backup.create(stage)
            try Backup.create(stage.appendingPathComponent(ProjectLayout.containerBuildsName))
            try Backup.create(stage.appendingPathComponent(ProjectLayout.containerIPAName))
            var changes = [Record.Change]()
            func plan(_ target: Record.Change.Target, _ source: URL?, _ replacement: String) throws {
                let originalID = try source.map { try BotWorkspace.regularFileFingerprint($0, forMigration: true) }
                let original = try source.map { try Data(contentsOf: $0) }
                let bytes = Data(replacement.utf8)
                if original == bytes { return }
                let new = dir.appendingPathComponent("new-\(changes.count)")
                try Backup.write(bytes, to: new)
                changes.append(Record.Change(target: target, originalID: originalID, original: original,
                                             replacementID: try BotWorkspace.regularFileFingerprint(new, forMigration: true),
                                             replacement: bytes))
            }
            try plan(.main, nil, ProjectLayout.containerGitPointer)
            let config = git.appendingPathComponent("config")
            guard let text = ProjectLayout.readSmallUTF8File(config, maxBytes: 1 << 20) else {
                throw Failure("无法读取 Git 配置")
            }
            if ProjectLayout.readCoreWorktree(from: text) != nil {
                try plan(.config, config, ProjectLayout.stripCoreWorktree(from: text))
            }
            for link in links {
                let admin = git.appendingPathComponent("worktrees").appendingPathComponent(link.admin)
                try plan(.common(link), admin.appendingPathComponent("commondir"), "../..\n")
                try plan(.gitdir(link), admin.appendingPathComponent("gitdir"), "../../../../\(link.folder)/.git\n")
                try plan(.sibling(link), root.appendingPathComponent(link.folder).appendingPathComponent(".git"),
                         "gitdir: ../\(check.projectID)/git/worktrees/\(link.admin)\n")
            }
            let record = Record(project: check.projectID, rootID: rootID,
                                recoveryID: try BotWorkspace.directoryFingerprint(dir, forMigration: true),
                                stageID: try BotWorkspace.directoryFingerprint(stage, forMigration: true), mainID: mainID,
                                gitID: gitID, links: links, changes: changes, bots: bots, signing: signing)
            let tx = Self(root: root, directory: dir, record: record)
            try tx.validate()
            let intent = dir.appendingPathComponent("intent.json")
            try Backup.write(JSONEncoder().encode(record), to: intent)
            try Backup.move(intent, tx.pending)
            return tx
        }

        func require(_ url: URL, _ id: String) throws {
            guard try BotWorkspace.directoryFingerprint(url, forMigration: true) == id else {
                throw Failure("目录身份已改变，拒绝操作：\(url.path)")
            }
        }

        func validate() throws {
            try require(root, record.rootID)
            try require(directory, record.recoveryID)
            guard try ProjectStore.validateNameFormat(record.project) == record.project,
                  record.signing.map({ $0.config.projectKey == ProjectLayout.signingKeyPrefix + record.project }) ?? true,
                  record.bots.allSatisfy({ UUID(uuidString: $0.key) != nil && record.folders.contains($0.value.folderID) })
            else { throw Failure("迁移记录与项目不符") }
            for link in record.links {
                try GitWorktrees.validateFolderName(link.folder)
                try GitWorktrees.validateAdminName(link.admin)
            }
        }

        private func destination(_ change: Record.Change, main: URL, git: URL) throws -> URL {
            switch change.target {
            case .main:
                try require(main, record.mainID)
                return main.appendingPathComponent(".git")
            case .config:
                try require(git, record.gitID)
                return git.appendingPathComponent("config")
            case .sibling(let link):
                try GitWorktrees.validateFolderName(link.folder)
                let sibling = root.appendingPathComponent(link.folder)
                try require(sibling, link.directoryID)
                return sibling.appendingPathComponent(".git")
            case .common(let link), .gitdir(let link):
                try require(git, record.gitID)
                try GitWorktrees.validateAdminName(link.admin)
                let worktrees = git.appendingPathComponent("worktrees")
                guard ProjectLayout.isDirectory(worktrees) else { throw Failure("工作树管理目录不可用") }
                let admin = worktrees.appendingPathComponent(link.admin)
                try require(admin, link.adminID)
                if case .common = change.target { return admin.appendingPathComponent("commondir") }
                return admin.appendingPathComponent("gitdir")
            }
        }

        private func matches(_ url: URL, id: String?, bytes: Data?) throws -> Bool {
            guard let id, let bytes, ProjectLayout.isRegularSingleLinkFile(url, maxBytes: 1 << 20),
                  try BotWorkspace.regularFileFingerprint(url, forMigration: true) == id else { return false }
            return try Data(contentsOf: url) == bytes
        }

        func install(_ index: Int, hooks: Hooks) throws {
            try validate()
            try require(stage, record.stageID)
            let change = record.changes[index]
            let url = try destination(change, main: stage.appendingPathComponent("main"),
                                      git: stage.appendingPathComponent("git"))
            let new = directory.appendingPathComponent("new-\(index)")
            guard try matches(new, id: change.replacementID, bytes: change.replacement) else {
                throw Failure("预写文件已改变")
            }
            if let originalID = change.originalID {
                guard try matches(url, id: originalID, bytes: change.original) else {
                    throw Failure("迁移前文件已改变：\(url.path)")
                }
                try Backup.move(url, directory.appendingPathComponent("old-\(index)"))
                try hooks.injectFailure?(.afterOriginalParked)
            }
            try Backup.move(new, url)
            if case .sibling = change.target { try hooks.injectFailure?(.afterLinkedRewrite) }
        }

        private func restore(_ index: Int, main: URL, git: URL, hooks: Hooks) throws {
            let change = record.changes[index]
            let url = try destination(change, main: main, git: git)
            if try matches(url, id: change.originalID, bytes: change.original) { return }
            if ProjectLayout.entryExists(url) {
                guard try matches(url, id: change.replacementID, bytes: change.replacement) else {
                    throw Failure("文件已更换，拒绝覆盖：\(url.path)")
                }
                try Backup.move(url, directory.appendingPathComponent("new-\(index)"))
                try hooks.injectFailure?(.afterReplacementParked)
            }
            if let originalID = change.originalID {
                let old = directory.appendingPathComponent("old-\(index)")
                guard try matches(old, id: originalID, bytes: change.original) else {
                    throw Failure("无法确认原文件：\(old.path)")
                }
                try Backup.move(old, url)
            }
        }

        func verifyPublished() throws {
            try validate()
            try require(project, record.stageID)
            let main = project.appendingPathComponent("main")
            let git = project.appendingPathComponent("git")
            try require(main, record.mainID)
            try require(git, record.gitID)
            for change in record.changes {
                let file = try destination(change, main: main, git: git)
                guard try matches(file, id: change.replacementID, bytes: change.replacement) else {
                    throw Failure("迁移后文件校验失败：\(file.path)")
                }
            }
        }

        func updateMetadata(botStore: BotStore?, signingStore: ProjectSigningStore?, hooks: Hooks) throws {
            var bindings = [String: BotProjectBinding]()
            for (id, old) in record.bots {
                let url = old.folderID == record.project
                    ? project.appendingPathComponent("main") : root.appendingPathComponent(old.folderID)
                guard try BotWorkspace.directoryFingerprint(url) == old.directoryFingerprint else {
                    throw Failure("Bot 目录身份已改变")
                }
                bindings[id] = try BotProjectBinding(
                    folderID: old.folderID, projectID: old.projectID, isMainWorktree: old.isMainWorktree,
                    worktreeAdminName: old.worktreeAdminName, branchHint: old.branchHint,
                    directoryFingerprint: old.directoryFingerprint, gitFingerprint: BotWorkspace.gitFingerprint(url),
                    boundAt: old.boundAt).validated()
            }
            // Publish the exact expected after-images before the first Bot or signing write.
            let intent = directory.appendingPathComponent("bindings-intent.json")
            try Backup.write(JSONEncoder().encode(bindings), to: intent)
            try Backup.move(intent, updates)
            for (id, new) in bindings {
                guard let botStore, let old = record.bots[id] else { throw Failure("Bot 存储不可用") }
                try BotWorkspace.setMigrationBinding(botID: id, from: old, to: new, store: botStore)
                try hooks.injectFailure?(.afterBotWrite)
            }
            if let change = record.signing {
                guard let signingStore else { throw Failure("签名存储不可用") }
                try signingStore.applyMigration(change, restoring: false)
            }
        }

        private func restoreMetadata(botStore: BotStore?, signingStore: ProjectSigningStore?) throws {
            guard ProjectLayout.entryExists(updates) else { return }
            guard let data = ProjectLayout.readSmallFileData(updates, maxBytes: 64 << 20) else {
                throw Failure("无法读取绑定恢复记录")
            }
            let bindings = try JSONDecoder().decode([String: BotProjectBinding].self, from: data)
            var errors = [String]()
            if let change = record.signing, change.needsCopy {
                do {
                    guard let signingStore else { throw Failure("需原签名存储才能恢复") }
                    try signingStore.applyMigration(change, restoring: true)
                } catch { errors.append("签名：\(error.localizedDescription)") }
            }
            for (id, old) in record.bots {
                do {
                    guard let botStore, let new = bindings[id] else { throw Failure("需原 Bot 存储才能恢复") }
                    try BotWorkspace.setMigrationBinding(botID: id, from: new, to: old, store: botStore)
                } catch { errors.append("Bot（\(old.folderID)）：\(error.localizedDescription)") }
            }
            if !errors.isEmpty { throw Failure(errors.joined(separator: "；")) }
        }

        func finish(_ name: String) throws {
            try validate()
            try Backup.move(pending, directory.appendingPathComponent(name + ".json"))
        }

        func rollback(botStore: BotStore?, signingStore: ProjectSigningStore?, hooks: Hooks) throws {
            try validate()
            try hooks.injectFailure?(.beforeRollback)
            if !ProjectLayout.entryExists(stage) {
                try require(project, record.stageID)
                try Backup.move(project, stage)
                try hooks.injectFailure?(.afterUnpublish)
            }
            try require(stage, record.stageID)
            let stagedMain = stage.appendingPathComponent("main")
            let main = ProjectLayout.entryExists(stagedMain) ? stagedMain : project
            try require(main, record.mainID)
            let git = stage.appendingPathComponent("git")
            let originalGit = main.appendingPathComponent(".git")
            if ProjectLayout.entryExists(git) {
                try require(git, record.gitID)
                for index in record.changes.indices.reversed() {
                    try restore(index, main: main, git: git, hooks: hooks)
                }
                try require(main, record.mainID)
                try require(git, record.gitID)
                try Backup.move(git, originalGit)
                try hooks.injectFailure?(.afterGitRestored)
            }
            try require(originalGit, record.gitID)
            if main == stagedMain {
                try require(stagedMain, record.mainID)
                try Backup.move(stagedMain, project)
            }
            try require(project, record.mainID)
            let restoredGit = project.appendingPathComponent(".git")
            try require(restoredGit, record.gitID)
            // Also run this after a restart that found .git already restored.
            // Sibling pointer files are outside the tree compared to the backup.
            for change in record.changes where change.originalID != nil {
                let url = try destination(change, main: project, git: restoredGit)
                guard try matches(url, id: change.originalID, bytes: change.original) else {
                    throw Failure("原始文件身份或内容未恢复：\(url.path)")
                }
            }
            try restoreMetadata(botStore: botStore, signingStore: signingStore)
            guard ProjectLayout.inspectContainer(project).layout == .legacyGit else {
                throw Failure("旧仓库恢复校验失败")
            }
            try Backup.compare(project, backup)
            try finish("rolled-back")
        }
    }

    static func affectedBots(_ folders: [String], root: URL, store: BotStore?) throws -> [String: BotProjectBinding] {
        guard let store else { return [:] }
        return try store.transaction {
            var result = [String: BotProjectBinding]()
            for bot in try store.bots() {
                guard let binding = try BotWorkspace.loadBinding(botID: bot.id, store: store),
                      folders.contains(binding.folderID) else { continue }
                guard try !BotWorkspace.hasActiveWork(botID: bot.id, store: store) else {
                    throw Failure("绑定到此项目或其工作树的 Bot「\(bot.name)」有正在执行的任务")
                }
                let folder = root.appendingPathComponent(binding.folderID)
                guard try BotWorkspace.directoryFingerprint(folder) == binding.directoryFingerprint,
                      try BotWorkspace.gitFingerprint(folder) == binding.gitFingerprint else {
                    throw Failure("Bot「\(bot.name)」的绑定已失效，请先检查原项目身份")
                }
                result[bot.id] = binding
            }
            return result
        }
    }

    struct RecoveryIssue: Equatable, Sendable {
        let folders: [String]
        let directory: URL
        let reason: String
        var message: String {
            "「\(folders.joined(separator: "、"))」迁移恢复未完成：\(reason)。相关项目已暂时隐藏。"
            + "请勿删除或覆盖原件。如有同名冲突，请先将新建的同名项目另存并改名，再刷新项目列表重试。"
            + "如仍失败，请保留恢复目录（stage 内可能有原件，legacy-project 为完整备份）：\(directory.path)"
        }
    }

    static func pendingTransactions(root: URL) throws -> [Transaction] {
        let base = try Backup.base(root)
        guard ProjectLayout.entryExists(base) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil).compactMap { dir in
            guard UUID(uuidString: dir.lastPathComponent) != nil, ProjectLayout.isDirectory(dir) else { return nil }
            let file = dir.appendingPathComponent("pending.json")
            guard ProjectLayout.entryExists(file) else { return nil }
            do {
                guard let data = ProjectLayout.readSmallFileData(file, maxBytes: 64 << 20) else {
                    throw Failure("迁移记录不可读")
                }
                let record = try JSONDecoder().decode(Record.self, from: data)
                return Transaction(root: root, directory: dir, record: record)
            } catch {
                throw Failure("无法读取未完成的迁移，请保留此目录：\(dir.path)。\(error.localizedDescription)")
            }
        }
    }

    @discardableResult
    static func recoverPending(root: URL, botStore: BotStore? = .shared,
                               signingStore: ProjectSigningStore? = .shared) throws -> [RecoveryIssue] {
        guard ProjectLayout.entryExists(try Backup.base(root)) else { return [] }
        return try ParallelWorkspace.serialized {
            try pendingTransactions(root: root).compactMap { tx in
                do {
                    try tx.rollback(botStore: botStore, signingStore: signingStore, hooks: Hooks())
                    return nil
                } catch {
                    return RecoveryIssue(folders: tx.record.folders, directory: tx.directory, reason: error.localizedDescription)
                }
            }
        }
    }
}

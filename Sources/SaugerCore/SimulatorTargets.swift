import Foundation

/// One object per actual model invocation, including nested project chats. Only
/// that invocation retains its listing, and closing the pane invalidates it.
@MainActor final class SimulatorCallScope {
    nonisolated let turn = UUID()
    private var panelID: UUID?
    private var grant: IPAListGrant?

    nonisolated init() {}

    func listed(_ digests: [UUID: String], in panel: UUID) {
        panelID = panel
        grant = IPAListGrant(turn: turn, digests: digests)
    }

    func listing(in panel: UUID) -> IPAListGrant? {
        panel == panelID ? grant : nil
    }
}

/// Private, per-worktree lists. Neither project files nor scanning populate these.
struct SimulatorTargets {
    struct Page: Codable, Equatable, Identifiable {
        let name: String
        var entryID: String
        let rootType: String
        var id: String { name }

        init(name: String, entry: SimulatorEntry) throws {
            guard entry.supportsInteractivePreview, let root = entry.rootTypeName, !root.isEmpty else {
                throw Failure("请选择有效的 SwiftUI 或 UIKit 页面入口。")
            }
            self.name = try SimulatorTargets.validName(name)
            entryID = entry.id
            rootType = root
        }

        func resolve(in entries: [SimulatorEntry]) throws -> SimulatorEntry {
            guard let entry = entries.first(where: { $0.id == entryID }),
                  entry.supportsInteractivePreview, entry.rootTypeName == rootType else {
                throw Failure("页面「\(name)」入口已失效，请让助手重新登记。")
            }
            return entry
        }
    }

    struct Test: Codable, Equatable, Identifiable {
        let name: String
        let ipaID: UUID
        let bundleID: String
        let version: String
        let build: String
        let sha256: String
        var id: String { name }

        init(name: String, copy: IPAContainer, bundleID: String, sha256: String) throws {
            try SimulatorTargets.checkBundle(bundleID)
            guard copy.bundleID == bundleID, copy.sha256 == sha256, sha256.count == 64,
                  !copy.version.isEmpty, !copy.build.isEmpty else {
                throw Failure("IPA 标识或版本摘要不匹配，请核对本项目构建结果。")
            }
            self.name = try SimulatorTargets.validName(name)
            ipaID = copy.id
            self.bundleID = bundleID
            version = copy.version
            build = copy.build
            self.sha256 = sha256
        }

        func resolve(in copies: [IPAContainer]) throws -> IPAContainer {
            try SimulatorTargets.checkBundle(bundleID)
            guard let copy = copies.first(where: { $0.id == ipaID }),
                  copy.bundleID == bundleID, copy.version == version, copy.build == build,
                  copy.sha256 == sha256 else {
                throw Failure("「\(name)」指定的 IPA 副本或版本已失效，请让助手重新登记。")
            }
            return copy
        }
    }

    /// Pin a signed project export, never a library copy. Persisting a name
    /// does not restore the in-memory signing record after eviction or restart.
    struct Install: Codable, Equatable, Identifiable, Sendable {
        let name: String
        let runID: String
        let path: String
        let bundleID: String
        let version: String
        let build: String
        let sha256: String
        let cdHash: String
        var id: String { name }

        func record(in workspace: Workspace, registry: LocalRunSessionRegistry = .shared) throws -> LocalRunRecord {
            try SimulatorTargets.checkBundle(bundleID)
            guard let run = try? registry.record(runID: runID, workspaceRoot: workspace.root),
                  run.isVerifiedSignedExport, run.bundleID == bundleID, run.artifactPath == path,
                  run.artifactSHA256?.lowercased() == sha256, run.cdHashSHA256 == cdHash else {
                throw Failure("签名导出记录已失效，请让助手重新签名导出并更新安装清单。")
            }
            return run
        }
    }

    private let key: String
    private let defaults: UserDefaults

    init(root: URL, fingerprint: String, defaults: UserDefaults = .standard) {
        let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path + "/"
        let path = root.resolvingSymlinksInPath().path
        let scope = path.hasPrefix(home) ? "~/" + path.dropFirst(home.count) : path
        key = "simulator.v1." + NativeZip.digest(Data("\(fingerprint)|\(scope)".utf8))
        self.defaults = defaults
    }

    static func checkBundle(_ id: String, host: String? = Bundle.main.bundleIdentifier) throws {
        guard !id.isEmpty, id.lowercased() != "local.sauger.mobile", id.lowercased() != host?.lowercased() else {
            throw Failure("请选择目标应用的 Bundle ID，不能测试或安装 Sauger 自身。")
        }
    }

    static func validName(_ value: String?) throws -> String {
        guard let name = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty, name.count <= 60, name.utf8.count <= 240,
              name.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw Failure("请提供 1–60 字的清单名称 name。")
        }
        return name
    }

    private func read<T: Decodable>(_ suffix: String) throws -> [T] {
        guard let data = defaults.data(forKey: key + suffix) else { return [] }
        do { return try JSONDecoder().decode([T].self, from: data) }
        catch { throw Failure("当前项目的模拟器清单损坏，未选择任何目标。") }
    }

    func pages() throws -> [Page] {
        // Preserve older primary pages whose IDs omitted the saved root type.
        let stored: [Page] = try read(".pages")
        return stored.map { original in
            var page = original
            if page.entryID.hasSuffix("::swiftui-view") {
                page.entryID = String(page.entryID.dropLast("swiftui-view".count)) + "swiftUIView::" + page.rootType
            } else if page.entryID.hasSuffix("::uikit-app") {
                page.entryID = String(page.entryID.dropLast("uikit-app".count)) + "uikitApp::" + page.rootType
            }
            return page
        }
    }
    func tests() throws -> [Test] { try read(".tests") }
    func installs() throws -> [Install] { try read(".installs") }

    private func change<T: Codable & Identifiable>(_ suffix: String, name: String, value: T?) throws where T.ID == String {
        var list: [T] = try read(suffix)
        if let i = list.firstIndex(where: { $0.id == name }) {
            if let value { list[i] = value } else { list.remove(at: i) }
        } else if let value {
            guard list.count < 64 else { throw Failure("清单最多 64 项，请先移除不用的目标。") }
            list.append(value)
        } else {
            throw Failure("清单中没有「\(name)」。")
        }
        defaults.set(try JSONEncoder().encode(list), forKey: key + suffix)
    }

    func upsert(_ page: Page) throws { try change(".pages", name: page.name, value: page) }
    func upsert(_ test: Test) throws { try change(".tests", name: test.name, value: test) }
    func removePage(_ name: String) throws { try change(".pages", name: name, value: nil as Page?) }
    func removeTest(_ name: String) throws { try change(".tests", name: name, value: nil as Test?) }

    @MainActor
    func checkedInstalls(_ list: [Install]? = nil, in workspace: Workspace, store: IPAContainerStore = .shared,
                         registry: LocalRunSessionRegistry = .shared) async throws -> [(target: Install, valid: Bool)] {
        var results: [(Install, Bool)] = []
        for target in try list ?? installs() {
            try Task.checkCancellation()
            do {
                let run = try target.record(in: workspace, registry: registry)
                let actual = try await store.inspectInstall(name: target.name, run: run, in: workspace)
                results.append((target, actual == target && (try? target.record(in: workspace, registry: registry)) == run))
            } catch is CancellationError { throw CancellationError() }
            catch { results.append((target, false)) }
        }
        return results
    }

    /// All suspension points precede the commit. Revalidate unrelated edits
    /// after a concurrent write, but never replace a changed target by name.
    @MainActor
    private func installResponse(name: String?, run: LocalRunRecord?, in workspace: Workspace,
                                 store: IPAContainerStore, registry: LocalRunSessionRegistry,
                                 didChange: () -> Void, isCurrent: () -> Bool) async throws -> String {
        var before = try installs()
        let original = before.first { $0.name == name }
        while true {
            var retained = before
            let index = retained.firstIndex { $0.name == name }
            if let index {
                retained.remove(at: index)
            } else if let name, run == nil {
                throw Failure("清单中没有「\(name)」。")
            } else if run != nil, retained.count >= 64 {
                throw Failure("清单最多 64 项，请先移除不用的目标。")
            }

            var items = try await checkedInstalls(retained, in: workspace, store: store, registry: registry)
            guard isCurrent() else { throw Failure("当前项目或会话已变化。") }
            try Task.checkCancellation()
            // Inspect the requested file last so its identity is never inferred
            // from an old list entry, even on a same-name update.
            if let name, let run {
                let target = try await store.inspectInstall(name: name, run: run, in: workspace)
                items.insert((target, true), at: index ?? items.count)
            }
            guard isCurrent() else { throw Failure("当前项目或会话已变化。") }
            try Task.checkCancellation()
            let latest = try installs()
            if latest != before {
                guard latest.first(where: { $0.name == name }) == original else {
                    throw Failure("同名安装目标已变化，请重新查询安装清单。")
                }
                before = latest
                continue
            }
            // A retained export can be evicted while checking a later file.
            let response = try json(["installs": items.map { target, valid in
                let current = valid && (try? target.record(in: workspace, registry: registry)) != nil
                return ["name": target.name, "run_id": target.runID, "bundle_id": target.bundleID,
                        "version": target.version, "build": target.build, "sha256": target.sha256, "valid": current] as Object
            }])
            let data = name == nil ? nil : try JSONEncoder().encode(items.map(\.target))
            if let run, try registry.record(runID: run.id, workspaceRoot: workspace.root) != run {
                throw Failure("签名导出已变化，未更新安装清单。")
            }
            try Task.checkCancellation()
            if let data {
                defaults.set(data, forKey: key + ".installs")
                didChange()
            }
            return response
        }
    }

    var installMode: InstallMode {
        get { defaults.string(forKey: key + ".install") == "local" ? .local : .oneTap }
        nonmutating set { defaults.set(newValue.rawValue, forKey: key + ".install") }
    }

    @MainActor
    func perform(_ command: [String: String], in workspace: Workspace, turn: UUID, grant: IPAListGrant?,
                 store: IPAContainerStore = .shared, registry: LocalRunSessionRegistry = .shared,
                 didChange: () -> Void = {}, isCurrent: () -> Bool) async throws -> String {
        guard workspace.mode == .project, isCurrent() else { throw Failure("当前项目或会话已变化。") }
        try Task.checkCancellation()
        let action = command["action"] ?? ""
        switch action {
        case "preview_list", "preview_upsert", "preview_remove":
            if action == "preview_remove" {
                try removePage(Self.validName(command["name"]))
                didChange()
            } else if action == "preview_upsert" {
                let entries = try await SimulatorScanner.pages(in: workspace)
                try Task.checkCancellation()
                guard isCurrent() else { throw Failure("当前项目或会话已变化。") }
                guard let entry = entries.first(where: { $0.id == command["entry_id"] }),
                      entry.supportsInteractivePreview, !(try SimulatorSession(workspace: workspace, entry: entry)).hasErrors else {
                    throw Failure("页面入口无效或无法解析，请核对 capabilities 返回的 entry_id 和源码。")
                }
                try upsert(Page(name: Self.validName(command["name"]), entry: entry))
                didChange()
            }
            return try json(["pages": try pages().map { ["name": $0.name, "entry_id": $0.entryID, "root_type": $0.rootType] }])
        case "ipa_test_list", "ipa_test_upsert", "ipa_test_remove":
            if action == "ipa_test_remove" {
                try removeTest(Self.validName(command["name"]))
                didChange()
            } else if action == "ipa_test_upsert" {
                let name = try Self.validName(command["name"])
                let bundle = command["bundle_id"] ?? ""
                try Self.checkBundle(bundle)
                guard let digest = command["sha256"]?.lowercased(), digest.count == 64 else {
                    throw Failure("请提供此版本的完整 SHA-256。")
                }
                let copy: IPAContainer
                if let runID = command["run_id"], command["ipa_id"] == nil {
                    let run = try registry.record(runID: runID, workspaceRoot: workspace.root)
                    guard run.ok, run.stage == .completed, run.artifactSHA256?.lowercased() == digest,
                          let path = run.artifactPath, run.mode == .unsignedExport ||
                            (run.mode == .signedExport && run.signed && run.signingVerified && run.bundleID == bundle) else {
                        throw Failure("请核对当前项目已完成的导出记录和版本摘要。")
                    }
                    copy = try await store.importProjectArtifact(relativePath: path, expectedDigest: digest,
                                                                 expectedBundleID: bundle, in: workspace)
                } else if command["run_id"] == nil, let id = UUID(uuidString: command["ipa_id"] ?? ""),
                          grant?.matches(turn: turn, id: id, digest: digest) == true,
                          let listed = try await store.list(in: workspace).first(where: { $0.id == id }) {
                    let test = try Test(name: name, copy: listed, bundleID: bundle, sha256: digest)
                    copy = try await store.verifiedTest(test, in: workspace)
                } else {
                    throw Failure("请指定本项目导出的 run_id，或本轮 ipa_list 返回的确切 ipa_id。")
                }
                try Task.checkCancellation()
                guard isCurrent() else { throw Failure("项目或会话已变化，未更新清单。") }
                try upsert(Test(name: name, copy: copy, bundleID: bundle, sha256: digest))
                didChange()
            }
            return try json(["tests": try tests().map {
                ["name": $0.name, "ipa_id": $0.ipaID.uuidString, "bundle_id": $0.bundleID,
                 "version": $0.version, "build": $0.build, "sha256": $0.sha256]
            }])
        case "ipa_install_list", "ipa_install_upsert", "ipa_install_remove":
            let name = action == "ipa_install_list" ? nil : try Self.validName(command["name"])
            var export: LocalRunRecord?
            if action == "ipa_install_upsert" {
                guard let runID = command["run_id"], command["ipa_id"] == nil, command["path"] == nil,
                      let run = try? registry.record(runID: runID, workspaceRoot: workspace.root),
                      run.isVerifiedSignedExport, run.bundleID == command["bundle_id"],
                      run.artifactSHA256?.lowercased() == command["sha256"]?.lowercased() else {
                    throw Failure("请指定本项目已验签的签名导出 run_id、bundle_id 和完整 SHA-256。")
                }
                export = run
            }
            return try await installResponse(name: name, run: export, in: workspace, store: store, registry: registry,
                                             didChange: didChange, isCurrent: isCurrent)
        case "install_mode":
            switch command["install_mode"] {
            case "local": installMode = .local
            case "remote": installMode = .oneTap
            default: throw Failure("install_mode 仅支持 local 或 remote。")
            }
            didChange()
            return try json(["install_mode": installMode == .local ? "local" : "remote"])
        default: throw Failure("未知清单操作。")
        }
    }
}

extension IPAContainerStore {
    func inspectInstall(name: String, run: LocalRunRecord, in workspace: Workspace) throws -> SimulatorTargets.Install {
        try SimulatorTargets.checkBundle(run.bundleID)
        guard run.isVerifiedSignedExport, let path = run.artifactPath, let cdHash = run.cdHashSHA256 else {
            throw Failure("请先为当前项目签名导出并独立验签。")
        }
        let file = try snapshot(run, in: workspace)
        defer { withExtendedLifetime(file) {} }
        let actual = try IPAContainer.inspect(file.url, origin: .project, expectedDigest: run.artifactSHA256)
        guard actual.bundleID == run.bundleID, actual.hasSignatureCommand else {
            throw Failure("实际 IPA 的标识或签名与导出记录不符。")
        }
        return .init(name: name, runID: run.id, path: path, bundleID: actual.bundleID,
                     version: actual.version, build: actual.build, sha256: actual.sha256, cdHash: cdHash)
    }

    /// Files-visible metadata alone cannot establish the identity of the archive.
    func verifiedTest(_ test: SimulatorTargets.Test, in workspace: Workspace) throws -> IPAContainer {
        let copy = try test.resolve(in: list(in: workspace))
        let snapshot = try export(copy, in: workspace)
        defer { withExtendedLifetime(snapshot) {} }
        let actual = try IPAContainer.inspect(snapshot.url, origin: copy.origin, expectedDigest: test.sha256)
        guard actual.bundleID == test.bundleID, actual.version == test.version, actual.build == test.build,
              actual.executable == copy.executable, actual.name == copy.name else {
            throw Failure("IPA 内容与清单标识、版本或可执行文件不符，请重新登记。")
        }
        return copy
    }
}

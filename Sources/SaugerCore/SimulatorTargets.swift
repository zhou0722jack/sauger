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
        let exportID: String?
        var id: String { name }

        init(name: String, copy: IPAContainer, bundleID: String, sha256: String, exportID: String? = nil) throws {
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
            self.exportID = exportID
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

        func installRecord(in exports: [String: LocalRunRecord]) -> LocalRunRecord? {
            guard let exportID, let record = exports[exportID], record.bundleID == bundleID,
                  record.artifactSHA256?.lowercased() == sha256 else { return nil }
            return record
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

    var installMode: InstallMode {
        get { defaults.string(forKey: key + ".install") == "local" ? .local : .oneTap }
        nonmutating set { defaults.set(newValue.rawValue, forKey: key + ".install") }
    }

    @MainActor
    func perform(_ command: [String: String], in workspace: Workspace, turn: UUID, grant: IPAListGrant?,
                 store: IPAContainerStore = .shared, registry: LocalRunSessionRegistry = .shared,
                 isCurrent: () -> Bool) async throws -> String {
        guard workspace.mode == .project, isCurrent() else { throw Failure("当前项目或会话已变化。") }
        let action = command["action"] ?? ""
        switch action {
        case "preview_list", "preview_upsert", "preview_remove":
            if action == "preview_remove" {
                try removePage(Self.validName(command["name"]))
            } else if action == "preview_upsert" {
                let entries = try await SimulatorScanner.pages(in: workspace)
                try Task.checkCancellation()
                guard isCurrent() else { throw Failure("当前项目或会话已变化。") }
                guard let entry = entries.first(where: { $0.id == command["entry_id"] }),
                      entry.supportsInteractivePreview, !(try SimulatorSession(workspace: workspace, entry: entry)).hasErrors else {
                    throw Failure("页面入口无效或无法解析，请核对 capabilities 返回的 entry_id 和源码。")
                }
                try upsert(Page(name: Self.validName(command["name"]), entry: entry))
            }
            return try json(["pages": try pages().map { ["name": $0.name, "entry_id": $0.entryID, "root_type": $0.rootType] }])
        case "ipa_test_list", "ipa_test_upsert", "ipa_test_remove":
            if action == "ipa_test_remove" {
                try removeTest(Self.validName(command["name"]))
            } else if action == "ipa_test_upsert" {
                let name = try Self.validName(command["name"])
                let bundle = command["bundle_id"] ?? ""
                try Self.checkBundle(bundle)
                guard let digest = command["sha256"]?.lowercased(), digest.count == 64 else {
                    throw Failure("请提供此版本的完整 SHA-256。")
                }
                let copy: IPAContainer
                var signedExportID: String?
                if let runID = command["run_id"], command["ipa_id"] == nil {
                    let run = try registry.record(runID: runID, workspaceRoot: workspace.root)
                    guard run.ok, run.stage == .completed, run.artifactSHA256?.lowercased() == digest,
                          let path = run.artifactPath, run.mode == .unsignedExport ||
                            (run.mode == .signedExport && run.signed && run.signingVerified && run.bundleID == bundle) else {
                        throw Failure("请核对当前项目已完成的导出记录和版本摘要。")
                    }
                    copy = try await store.importProjectArtifact(relativePath: path, expectedDigest: digest,
                                                                 expectedBundleID: bundle, in: workspace)
                    if run.mode == .signedExport { signedExportID = run.id }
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
                try upsert(Test(name: name, copy: copy, bundleID: bundle, sha256: digest, exportID: signedExportID))
            }
            return try json(["tests": try tests().map {
                ["name": $0.name, "ipa_id": $0.ipaID.uuidString, "bundle_id": $0.bundleID,
                 "version": $0.version, "build": $0.build, "sha256": $0.sha256]
            }])
        case "install_mode":
            switch command["install_mode"] {
            case "local": installMode = .local
            case "remote": installMode = .oneTap
            default: throw Failure("install_mode 仅支持 local 或 remote。")
            }
            return try json(["install_mode": installMode == .local ? "local" : "remote"])
        default: throw Failure("未知清单操作。")
        }
    }
}

extension IPAContainerStore {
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

import Foundation

struct ProjectTreeModel {
    struct Item: Identifiable, Sendable {
        let path: String
        let folder: Bool
        let depth: Int
        var id: String { path }
        var name: String { path.split(separator: "/").last.map(String.init) ?? path }
    }

    private let workspace: Workspace

    init(root: URL) throws {
        guard try FileManager.default.attributesOfItem(atPath: root.path)[.type] as? FileAttributeType == .typeDirectory else {
            throw Failure("项目目录已改变，请重新选择项目")
        }
        workspace = try Workspace(root)
    }

    static func ancestors(of path: String) -> [String] {
        var result: [String] = []
        for component in path.split(separator: "/").dropLast() {
            result.append((result.last.map { $0 + "/" } ?? "") + component)
        }
        return result
    }

    private func children(of path: String, depth: Int) throws -> [Item] {
        try workspace.list(path).compactMap { key -> Item? in
            let folder = key.hasSuffix("/")
            let relative = folder ? String(key.dropLast()) : key
            guard relative.lowercased() != Packages.lockName else { return nil }
            return Item(path: relative, folder: folder, depth: depth)
        }.sorted {
            if $0.folder != $1.folder { return $0.folder }
            return $0.path.localizedStandardCompare($1.path) == .orderedAscending
        }
    }

    func listing(in parent: String, search: String) throws -> [Item] {
        if search.isEmpty { return try children(of:parent,depth:0) }
        return try visible(expanded:[],search:search)
    }

    // Inspect collapsed folders only for an explicit project-wide search.
    func visible(expanded: Set<String>, search: String) throws -> [Item] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        var pending = Array(try children(of: ".", depth: 0).reversed())
        var rows = [Item]()
        while let next = pending.popLast() {
            try Task.checkCancellation()
            if query.isEmpty || next.path.localizedCaseInsensitiveContains(query) {
                rows.append(next)
            }
            if next.folder && (!query.isEmpty || expanded.contains(next.path)) {
                pending.append(contentsOf: try children(of: next.path, depth: next.depth + 1).reversed())
            }
        }
        return rows
    }

    func create(_ name: String, in parent: String, folder: Bool) throws -> String {
        guard !name.isEmpty, name.trimmingCharacters(in: .whitespacesAndNewlines) == name,
              !name.contains("/"), !name.contains("\\"), name != ".", name != "..",
              name.rangeOfCharacter(from: .controlCharacters) == nil,
              name.lowercased() != Packages.lockName else { throw Failure("请输入单个有效名称") }
        let path = parent == "." ? name : parent + "/" + name
        let file = try workspace.url(path)
        let fm = FileManager.default
        guard !fm.fileExists(atPath: file.path) else { throw Failure("已存在同名文件或目录") }
        if folder {
            try fm.createDirectory(at: file, withIntermediateDirectories: false)
        } else {
            try Data().write(to: file, options: .withoutOverwriting)
        }
        return path
    }
}

import Foundation

/// Drafts belong to the project editor, never to a recycled text view.
struct EditorDocuments {
    struct Document: Identifiable {
        let path: String
        fileprivate var saved: String
        fileprivate(set) var text: String
        fileprivate(set) var changed = false
        var id: String { path }
        var filename: String { (path as NSString).lastPathComponent }
    }

    let root: URL
    private(set) var tabs = [Document]()
    private(set) var selected: String?
    var current: Document? { tabs.first { $0.path == selected } }
    var dirty: [Document] { tabs.filter(\.changed) }

    init(root: URL) { self.root = root }

    private func workspace() throws -> Workspace {
        let type = try FileManager.default.attributesOfItem(atPath: root.path)[.type] as? FileAttributeType
        guard type == .typeDirectory else { throw Failure("项目目录已改变，请重新打开。") }
        return try Workspace(root)
    }

    private func read(_ path: String, in workspace: Workspace) throws -> String {
        guard !path.contains(where: { $0.isNewline }),
              !path.lowercased().split(separator: "/").contains(Substring(Packages.lockName))
        else { throw Failure("不允许编辑该文件。") }
        let url = try workspace.url(path)
        let attributes = try FileManager.default.attributesOfItem(atPath:url.path)
        if let links = attributes[.referenceCount] as? NSNumber, links.intValue > 1 {
            throw Failure("不允许编辑硬链接文件。")
        }
        return try workspace.read(path)
    }

    mutating func open(_ path: String) throws {
        if tabs.contains(where: { $0.path == path }) {
            selected = path
            return
        }
        let content = try read(path, in: workspace())
        tabs.append(Document(path:path, saved:content, text:content))
        selected = path
    }

    mutating func edit(_ path: String, text: String) {
        guard let i = tabs.firstIndex(where: { $0.path == path }) else { return }
        tabs[i].text = text
        // String equality would consider different Unicode byte sequences equal.
        tabs[i].changed = !text.utf8.elementsEqual(tabs[i].saved.utf8)
    }

    func write(_ path: String? = nil) throws -> [Workspace.Change] {
        let documents = dirty.filter { path == nil || path == $0.path }
        guard !documents.isEmpty else { return [] }
        let workspace = try workspace()
        return try GitOperations.withLock {
            let edits = try documents.map { document -> Workspace.Change in
                guard document.text.utf8.count <= 1_048_576, !document.text.contains("\0") else {
                    throw Failure("\(document.path) 只能保存 1 MiB 以内的 UTF-8 文本。")
                }
                guard let disk = try? read(document.path, in:workspace),
                      disk.utf8.elementsEqual(document.saved.utf8) else {
                    throw Failure("\(document.path) 已在其他地方更改或无法读取。编辑内容仍保留在标签页中。请先复制修改，再重新载入。")
                }
                return .init(path:document.path, before:document.saved, after:document.text)
            }
            try TurnSnapshot.editorSave(root:root) { try workspace.commit(edits) }
            return edits
        }
    }

    // A keyboard may still deliver a change while the save is in flight.
    // Only update the on-disk baseline and preserve the current draft.
    mutating func acknowledge(_ edits: [Workspace.Change]) {
        for edit in edits {
            guard let value = edit.after, let i = tabs.firstIndex(where: { $0.path == edit.path }) else { continue }
            tabs[i].saved = value
            tabs[i].changed = !tabs[i].text.utf8.elementsEqual(value.utf8)
        }
    }

    mutating func reload(_ path: String, discard: Bool = false) throws {
        guard let i = tabs.firstIndex(where: { $0.path == path }) else { return }
        guard discard || !tabs[i].changed else { throw Failure("该文件还有未保存的修改。") }
        let disk = try read(path, in:workspace())
        tabs[i] = Document(path:path, saved:disk, text:disk)
    }

    mutating func close(_ path: String, discard: Bool = false) throws {
        guard let i = tabs.firstIndex(where: { $0.path == path }) else { return }
        guard discard || !tabs[i].changed else { throw Failure("该文件还有未保存的修改。") }
        tabs.remove(at:i)
        if selected == path {
            selected = tabs.isEmpty ? nil : tabs[min(i,tabs.count - 1)].path
        }
    }
}

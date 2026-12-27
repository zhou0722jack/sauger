import Foundation

struct Workspace {
    enum Mode: String, Codable, Equatable, Sendable {
        case project
        case botIsolated
    }

    let root: URL
    let mode: Mode
    private let fm = FileManager.default
    private let limit = 1_048_576

    init(_ url: URL, mode: Mode = .project) throws {
        self.mode = mode
        root = url.standardizedFileURL.resolvingSymlinksInPath()
        var dir: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &dir), dir.boolValue else {
            throw Failure(mode == .botIsolated ? "Bot 独立工作空间目录不可用" : "请选择有效的项目目录")
        }
    }

    func url(_ path: String) throws -> URL {
        if path == "." { return root }
        guard !path.isEmpty, !path.contains("\\"), !path.contains(":"),
              !path.contains("\0"), !path.hasPrefix("/") else { throw Failure("仅接受项目相对路径") }
        var result = root
        let components = path.components(separatedBy: "/")
        for (index, component) in components.enumerated() {
            let name = component.lowercased()
            guard !name.isEmpty, name != ".", name != "..", !name.hasSuffix(" "), !name.hasSuffix("."),
                  ![".git",".build","node_modules",".ssh",".aws",".gnupg",".netrc","id_rsa","id_ed25519",
                    "credentials","auth.json",".npmrc",".git-credentials"].contains(name),
                  !name.hasPrefix(".env"), ![".key",".p12",".pem",".mobileprovision",".pfx"].contains(where: name.hasSuffix)
            else { throw Failure("不允许访问该路径") }
            if mode == .botIsolated {
                guard !name.hasPrefix("."),
                      !(index == 0 && ["bot.json","soul.md","memory.md","config.json","bot-config.json",
                                       "prefs.json","binding.json","bots.json","vault.json"].contains(name)),
                      !["secrets","private_keys","keychain","token","tokens","vault"].contains(name),
                      !name.hasPrefix("credentials."), !name.hasPrefix("secrets."),
                      ![".plist",".sqlite",".sqlite3",".db",".db-wal",".db-shm",
                        ".sqlite-wal",".sqlite-shm",".keystore"].contains(where: name.hasSuffix)
                else { throw Failure("Bot 独立工作空间不允许工具访问或修改私有配置与凭据文件") }
            }
            result.appendPathComponent(component)
            if (try? fm.destinationOfSymbolicLink(atPath: result.path)) != nil {
                throw Failure("不允许通过符号链接访问项目")
            }
        }
        guard result.standardizedFileURL.resolvingSymlinksInPath().pathComponents.starts(with: root.pathComponents)
        else { throw Failure("超出项目目录") }
        return result
    }

    func read(_ path: String) throws -> String {
        let file = try url(path)
        let attr = try fm.attributesOfItem(atPath: file.path)
        guard attr[.type] as? FileAttributeType == .typeRegular,
              (attr[.size] as? NSNumber)?.intValue ?? Int.max <= limit,
              let value = String(data: try Data(contentsOf: file), encoding: .utf8),
              !value.contains("\0") else { throw Failure("仅支持 1 MiB 以内的 UTF-8 文本") }
        return value
    }

    func list(_ path: String) throws -> [String] {
        let dir = try url(path)
        return try fm.contentsOfDirectory(atPath: dir.path).sorted().compactMap { name in
            let key = path == "." ? name : path + "/" + name
            guard let entry = try? url(key) else { return nil }
            var folder: ObjCBool = false
            guard fm.fileExists(atPath: entry.path, isDirectory: &folder) else { return nil }
            return key + (folder.boolValue ? "/" : "")
        }
    }

    func search(_ query: String) throws -> String {
        guard !query.isEmpty else { throw Failure("搜索内容为空") }
        var paths = ["."], hits = [String](), count = 0
        while let folder = paths.popLast() {
            for path in try list(folder) {
                try Task.checkCancellation()
                count += 1
                if count > 2000 || hits.count >= 100 { return hits.joined(separator: "\n") + "\n[搜索已截断]" }
                if path.hasSuffix("/") { paths.append(String(path.dropLast())); continue }
                guard let value = try? read(path) else { continue }
                for (i,line) in value.components(separatedBy: "\n").enumerated() where line.contains(query) {
                    hits.append("\(path):\(i+1): \(line.prefix(250))")
                    if hits.count >= 100 { break }
                }
            }
        }
        return hits.joined(separator: "\n")
    }

    struct Change {
        let path: String
        let before: String?
        let after: String?
    }

    // Validate all hunks against the same snapshot before asking for permission.
    func prepare(_ patch: String) throws -> [Change] {
        guard patch.utf8.count < limit else { throw Failure("补丁过大") }
        var lines = patch.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        guard lines.first == "*** Begin Patch", lines.last == "*** End Patch", lines.count > 2 else {
            throw Failure("补丁缺少边界")
        }
        var changes = [Change](), seen = Set<String>()
        func reserve(_ path: String) throws {
            _ = try url(path)
            guard path != ".", seen.insert(path.lowercased()).inserted, seen.count <= 32 else {
                throw Failure("路径重复或文件数量超过限制")
            }
        }
        func add(_ path: String, _ value: String) throws {
            try reserve(path)
            guard !fm.fileExists(atPath: try url(path).path) else { throw Failure("目标已存在 \(path)") }
            changes.append(Change(path: path, before: nil, after: value))
        }
        var i = 1
        while i < lines.count-1 {
            let header = lines[i]
            i += 1
            let start = i
            while i < lines.count-1 && !lines[i].hasPrefix("*** ") { i += 1 }
            if header.hasPrefix("*** Add File: ") {
                let body = lines[start..<i]
                guard body.allSatisfy({ $0.hasPrefix("+") }) else { throw Failure("新增内容每行须以 + 开头") }
                try add(String(header.dropFirst(14)), body.map { String($0.dropFirst()) + "\n" }.joined())
            } else if header.hasPrefix("*** Delete File: ") {
                guard start == i else { throw Failure("删除格式错误") }
                let path = String(header.dropFirst(17))
                try reserve(path)
                changes.append(Change(path: path, before: try read(path), after: nil))
            } else if header.hasPrefix("*** Update File: ") {
                let path = String(header.dropFirst(17))
                try reserve(path)
                let old = try read(path)
                var move: String?
                if lines[start].hasPrefix("*** Move to: ") {
                    move = String(lines[start].dropFirst(13))
                    i += 1
                }
                let begin = move == nil ? start : start + 1
                while i < lines.count-1 && !lines[i].hasPrefix("*** ") { i += 1 }
                let end = lines[i] == "*** End of File"
                let new = try Self.update(old, Array(lines[begin..<i]), end: end)
                if end { i += 1 }
                changes.append(Change(path: path, before: old, after: move == nil ? new : nil))
                if let target = move { try add(target, new) }
            } else { throw Failure("无法识别的补丁指令") }
        }
        return changes
    }

    private static func update(_ original: String, _ body: [String], end: Bool) throws -> String {
        let eol = original.contains("\r\n") ? "\r\n" : "\n"
        let trailing = original.hasSuffix(eol)
        var text = original.components(separatedBy: eol)
        if trailing || original.isEmpty { text.removeLast() }
        var cursor = 0, i = 0
        while i < body.count {
            if body[i].hasPrefix("@@") {
                let anchor = String(body[i].dropFirst(2)).trimmingCharacters(in: .whitespaces)
                if !anchor.isEmpty && anchor != "@@" {
                    guard let at = text[cursor...].firstIndex(of: anchor) else { throw Failure("找不到补丁锚点") }
                    cursor = at
                }
                i += 1
            }
            var old = [String](), new = [String]()
            while i < body.count && !body[i].hasPrefix("@@") {
                let value = String(body[i].dropFirst())
                switch body[i].first {
                case " ": old.append(value); new.append(value)
                case "-": old.append(value)
                case "+": new.append(value)
                default: throw Failure("补丁行需要空格、+ 或 - 前缀")
                }
                i += 1
            }
            guard !old.isEmpty || !new.isEmpty, text.count >= cursor + old.count else { throw Failure("补丁上下文不匹配") }
            var positions: [Int] = []
            if old.isEmpty { positions = [text.count] }
            else {
                for p in cursor...(text.count-old.count) where text[p..<(p+old.count)].elementsEqual(old) {
                    if end && i == body.count && p+old.count != text.count { continue }
                    positions.append(p)
                    if positions.count > 1 { break }
                }
            }
            guard positions.count == 1, let at = positions.first else { throw Failure("补丁定位不唯一，请重新读取文件") }
            text.replaceSubrange(at..<(at+old.count), with: new)
            cursor = at + new.count
        }
        return text.joined(separator: eol) + (trailing && !text.isEmpty ? eol : "")
    }

    func commit(_ changes: [Change]) throws {
        func verify(_ c: Change) throws {
            let file = try url(c.path)
            if let old = c.before {
                guard try read(c.path).utf8.elementsEqual(old.utf8) else { throw Failure("文件已改变，请重新审阅") }
            } else if fm.fileExists(atPath: file.path) { throw Failure("文件已存在") }
        }
        func write(_ content: String?, _ path: String) throws {
            let file = try url(path)
            if let value = content {
                try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(value.utf8).write(to: file, options: .atomic)
            } else { try fm.removeItem(at: file) }
        }
        try changes.forEach(verify)
        var applied: [Change] = []
        do {
            for c in changes {
                try Task.checkCancellation()
                try verify(c)
                try write(c.after, c.path)
                applied.append(c)
            }
        } catch {
            for c in applied.reversed() {
                guard (try? read(c.path)) == c.after else { throw Failure("回滚出现冲突，请检查 \(c.path)") }
                try write(c.before, c.path)
            }
            throw error
        }
    }
}

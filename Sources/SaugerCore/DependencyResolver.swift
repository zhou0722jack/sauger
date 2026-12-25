import Foundation

struct DependencyRelease {
    let version: String
    let url: URL?
    let digest: String
    let dependencies: [String]
    let locked: Packages.Record?
    var extras: Set<String> = []
}

// This runtime has one import location per distribution. Solve the flat
// graph as a whole, backtracking on incompatible transitive constraints.
final class DependencyResolver {
    typealias Requirement = DependencyRequirement
    typealias Get = (URL, String, Bool) async throws -> Data
    private let get: Get
    private let kind: String
    private let pinned: [String:Packages.Record]
    private var catalogs = [String:[String]]()
    private var releases = [String:DependencyRelease]()
    private var attempts = 0
    private var downloads = 0
    private var transferred = 0
    private var conflict = "版本约束不兼容"

    init(kind: String, pinned: [Packages.Record], get: @escaping Get = Packages.get) {
        self.kind = kind
        self.get = get
        self.pinned = Dictionary(uniqueKeysWithValues:pinned.filter { $0.kind == kind }.map { ($0.name,$0) })
    }

    static func requirements(_ kind: String, _ raw: [String], extras: Set<String> = []) throws -> [Requirement] {
        guard raw.count <= 128 else { throw Failure("依赖声明超过 128 项") }
        return try raw.compactMap {
            if kind == "npm" { return try Requirement.npm($0) }
            return try Requirement.pip($0,active:extras)
        }
    }

    static func manifest(_ kind: String, args: [String], workspace: Workspace, folder: String) throws -> [Requirement] {
        func read(_ path: String) throws -> String {
            let relative = path.hasPrefix("./") ? String(path.dropFirst(2)) : path
            return try workspace.read(folder == "." ? relative : folder + "/" + relative)
        }
        if kind == "npm" && (args.isEmpty || args == ["--include=dev"]) {
            let manifest = try object(read("package.json"))
            var result = try npmDependencies(manifest)
            if args == ["--include=dev"] { result += try npmEntries(manifest,field:"devDependencies") }
            return try requirements(kind,result)
        }
        if kind == "pip" && (args.isEmpty || (args.count == 2 && ["-r","--requirement"].contains(args[0]))) {
            var lines = [String](), visited = Set<String>()
            func collect(_ file: String) throws {
                guard visited.insert(file).inserted else { return }
                guard visited.count <= 16 else { throw Failure("最多读取 16 个 requirements 文件") }
                let source = try read(file)
                for line in source.split(whereSeparator:\.isNewline) {
                    try Task.checkCancellation()
                    let value = line.prefix { $0 != "#" }.trimmingCharacters(in:.whitespaces)
                    guard !value.isEmpty else { continue }
                    let words = value.split(maxSplits:1,whereSeparator:\.isWhitespace)
                    if words.count == 2 && ["-r","--requirement"].contains(String(words[0])) {
                        let parent = file.lastIndex(of:"/").map { String(file[...$0]) } ?? ""
                        let child = String(words[1])
                        try collect(parent + (child.hasPrefix("./") ? String(child.dropFirst(2)) : child))
                    } else {
                        guard lines.count < 128 else { throw Failure("依赖声明超过 128 项") }
                        lines.append(value)
                    }
                }
            }
            try collect(args.last ?? "requirements.txt")
            return try requirements(kind, lines)
        }
        return try requirements(kind,args)
    }

    private static func npmEntries(_ manifest: Object, field: String) throws -> [String] {
        guard let value = manifest[field] else { return [] }
        guard let map = value as? [String:String], map.count <= 128 else { throw Failure("无效的 \(field) 依赖声明") }
        return try map.keys.sorted().map { name in
            let spec = map[name] ?? ""
            let req = try Requirement(kind:"npm",name:name,spec:spec)
            return req.name + (spec.isEmpty ? "" : "@" + spec)
        }
    }

    static func npmDependencies(_ manifest: Object) throws -> [String] {
        var dependencies = try npmEntries(manifest,field:"dependencies")
        let peers = manifest["peerDependenciesMeta"] as? Object
        for spec in try npmEntries(manifest,field:"peerDependencies") {
            let name = try Requirement.npm(spec).name
            if (peers?[name] as? Object)?["optional"] as? Bool != true { dependencies.append(spec) }
        }
        return dependencies
    }

    func solve(_ roots: [Requirement]) async throws -> [String:DependencyRelease] {
        guard let graph = try await resolve(roots, selected:[:]) else {
            throw Failure("无法统一依赖版本 · \(conflict)")
        }
        return graph
    }

    private func resolve(_ constraints: [Requirement], selected: [String:DependencyRelease]) async throws -> [String:DependencyRelease]? {
        try Task.checkCancellation()
        attempts += 1
        guard attempts <= 512 else { throw Failure("依赖冲突过多，请明确指定版本") }
        let byName = Dictionary(grouping:constraints,by:\.name)
        guard byName.count <= 32, constraints.count <= 512 else { throw Failure("项目依赖过多（最多 32 个包、512 条约束）") }
        for req in constraints {
            if let chosen = selected[req.name], !req.accepts(chosen.version) {
                conflict = "\(req.name) \(chosen.version) 不符合 \(req.spec)"
                return nil
            }
        }
        // A later dependency can activate an extra on a distribution already
        // chosen earlier in the graph. Expand only newly requested extras.
        if kind == "pip" {
            for req in constraints where !req.extras.isEmpty {
                guard var known = selected[req.name], !req.extras.isSubset(of:known.extras) else { continue }
                known.extras.formUnion(req.extras)
                guard known.extras.count <= 16 else { throw Failure("可选依赖过多") }
                var updated = selected
                updated[req.name] = known
                let children = try Self.requirements(kind,known.dependencies,extras:known.extras)
                return try await resolve(constraints + children,selected:updated)
            }
        }
        let pending = byName.keys.sorted().filter { selected[$0] == nil }
        guard let name = pending.first(where:{ byName[$0]!.contains(where:{ $0.pin != nil }) }) ?? pending.first else {
            return selected
        }
        let rules = byName[name]!
        func compatible(_ version: String) -> Bool { rules.allSatisfy { $0.accepts(version) } }
        func choose(_ release: DependencyRelease) async throws -> [String:DependencyRelease]? {
            var next = selected
            var release = release
            release.extras = Set(rules.flatMap(\.extras))
            guard release.extras.count <= 16 else { throw Failure("可选依赖过多") }
            next[name] = release
            let children = try Self.requirements(kind,release.dependencies,extras:release.extras)
            return try await resolve(constraints + children,selected:next)
        }

        let old = pinned[name]
        if let old, compatible(old.version) {
            let release = DependencyRelease(version:old.version,url:nil,digest:old.digest,
                                            dependencies:old.dependencies ?? [],locked:old)
            if let solution = try await choose(release) { return solution }
        }
        let candidates: [String]
        if let exact = rules.compactMap(\.pin).first { candidates = [exact] }
        else { candidates = try await versions(name) }
        var tested = 0
        for version in candidates where version != old?.version && compatible(version) {
            guard tested < 20 else { throw Failure("已尝试 \(name) 的 20 个候选版本，请明确指定版本") }
            tested += 1
            guard let release = try await release(name,version) else { continue }
            if let solution = try await choose(release) { return solution }
        }
        if tested == 0 && old == nil {
                conflict = name + " " + rules.map(\.spec).joined(separator:" & ") + " 没有可用版本"
        }
        return nil
    }

    private func metadata(_ name: String, version: String? = nil) async throws -> Object {
        downloads += 1
        guard downloads <= 100 else { throw Failure("依赖元数据请求超过 100 次") }
        let pip = kind == "pip"
        let host = pip ? "pypi.org" : "registry.npmjs.org"
        let suffix = version.map { "/" + $0 } ?? ""
        let path = pip ? "/pypi/" + name + suffix + "/json" :
                         "/" + name.replacingOccurrences(of:"/",with:"%2F") + suffix
        guard let url = URL(string:"https://" + host + path) else { throw Failure("依赖地址无效") }
        let data = try await get(url,host,!pip && version == nil)
        transferred += data.count
        guard transferred <= 40 << 20 else { throw Failure("依赖元数据总量超过 40 MiB") }
        guard let value = try JSONSerialization.jsonObject(with:data) as? Object else {
            throw Failure("无效的包元数据 · \(name)")
        }
        return value
    }

    private func versions(_ name: String) async throws -> [String] {
        if let values = catalogs[name] { return values }
        let manifest = try await metadata(name)
        let pip = kind == "pip"
        guard let map = manifest[pip ? "releases" : "versions"] as? Object,
              map.count <= 10000 else { throw Failure("无法获取版本清单 · \(name)") }
        let sorted = map.keys.compactMap { raw -> (String,DependencyVersion)? in
            guard let value = DependencyVersion(raw) else { return nil }
            if pip {
                guard let files = map[raw] as? [Object], files.contains(where:Self.compatibleWheel) else { return nil }
            } else if value.parts.count != 3 || value.post != -1 { return nil }
            return (raw,value)
        }.sorted { a,b in a.1 == b.1 ? a.0 < b.0 : a.1 > b.1 }
        var values = sorted.map { $0.0 }
        if !pip, let latest = (manifest["dist-tags"] as? Object)?["latest"] as? String,
           let i = values.firstIndex(of:latest) {
            values.remove(at:i)
            values.insert(latest,at:0)
        }
        catalogs[name] = values
        return values
    }

    private static func compatibleWheel(_ entry: Object) -> Bool {
        let file = entry["filename"] as? String ?? ""
        guard entry["yanked"] as? Bool != true,
              file.hasSuffix("-py3-none-any.whl") || file.hasSuffix("-py2.py3-none-any.whl") else { return false }
        if let python = entry["requires_python"] as? String, !python.isEmpty {
            return (try? Requirement(kind:"pip",name:"python",spec:python).accepts("3.11.3")) == true
        }
        return true
    }

    private func release(_ name: String, _ version: String) async throws -> DependencyRelease? {
        let key = name + "@" + version
        if let cached = releases[key] { return cached }
        let manifest = try await metadata(name,version:version)
        let url: URL, digest: String, dependencies: [String]
        if kind == "pip" {
            guard let info = manifest["info"] as? Object, let raw = info["name"] as? String,
                  try Packages.validate(kind,raw).0 == name, info["version"] as? String == version,
                  let entries = manifest["urls"] as? [Object] else { throw Failure("PyPI 包标识不匹配 · \(name)") }
            guard let wheel = entries.first(where:Self.compatibleWheel) else {
                conflict = "\(name) \(version) 缺少兼容 Python 3.11 的纯 Python wheel"
                return nil
            }
            guard let address = wheel["url"] as? String, let file = URL(string:address),
                  Packages.allowed(file,host:"files.pythonhosted.org"),
                  let checksum = (wheel["digests"] as? Object)?["sha256"] as? String,checksum.count == 64
            else { throw Failure("PyPI 包校验信息无效") }
            url = file
            digest = checksum
            if let list = info["requires_dist"], !(list is NSNull) {
                guard let specs = list as? [String] else { throw Failure("无效的 requires_dist") }
                dependencies = specs
            } else { dependencies = [] }
        } else {
            guard manifest["name"] as? String == name, manifest["version"] as? String == version,
                  let dist = manifest["dist"] as? Object,
                  let address = dist["tarball"] as? String,let file = URL(string:address),
                  Packages.allowed(file,host:"registry.npmjs.org"),
                  let checksum = dist["integrity"] as? String,checksum.hasPrefix("sha512-")
            else { throw Failure("npm 包标识或完整性信息无效 · \(name)") }
            url = file
            digest = checksum
            dependencies = try Self.npmDependencies(manifest)
        }
        let value = DependencyRelease(version:version,url:url,digest:digest,dependencies:dependencies,locked:nil)
        releases[key] = value
        return value
    }
}

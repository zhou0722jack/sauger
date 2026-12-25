import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(DeviceShell)
import DeviceShell
#endif

private final class RegistryDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
    func urlSession(_ session: URLSession,task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        #if canImport(FoundationNetworking)
        completionHandler(.cancelAuthenticationChallenge,nil)
        #else
        completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust ?
                          .performDefaultHandling : .cancelAuthenticationChallenge,nil)
        #endif
    }
}

// This cache holds verified archives rather than a tree of files that might be
// modified through symbolic links. The installed snapshot is validated again
// before every injection. There is no install-time script execution.
enum Packages {
    static let lockName = ".sauger-packages.json"
    private static let archiveLimit = 4 * 1024 * 1024
    private static let lockLimit = 12 * 1024 * 1024

    struct Record: Codable {
        let kind: String
        let name: String
        let version: String
        let digest: String
        let archive: Data
        // Older lock files contain only direct packages, with no dependency metadata.
        var dependencies: [String]? = nil
        var direct: Bool? = nil
        var extras: [String]? = nil
    }

    static func validate(_ kind: String, _ spec: String) throws -> (String,String?) {
        guard ["pip","npm"].contains(kind), spec.utf8.count <= 180,
              !spec.contains(".."), !spec.contains("\n"), !spec.contains("\r") else {
            throw Failure("无效的依赖名称")
        }
        let id = "[a-zA-Z0-9][a-zA-Z0-9._-]*"
        let pkg = kind == "pip" ? id : "(?:@"+id+"/)?"+id
        let sep = kind == "pip" ? "==" : "@"
        let pattern = "^(" + pkg + ")(?:" + sep + "([0-9][a-zA-Z0-9._+-]*))?$"
        guard let match = try NSRegularExpression(pattern:pattern).firstMatch(in:spec,range:NSRange(spec.startIndex...,in:spec)),
              let name = Range(match.range(at:1),in:spec) else {
            throw Failure("仅支持公开包名和确定版本，如 six==1.17.0 或 is-number@7.0.0")
        }
        let version = Range(match.range(at:2),in:spec).map { String(spec[$0]) }
        let raw = String(spec[name]).lowercased()
        let canonical = kind == "pip" ? raw.replacingOccurrences(of:"[-_.]+",with:"-",options:.regularExpression) : raw
        return (canonical,version)
    }

    private static func read(_ workspace: Workspace) throws -> (Data?,[Record]) {
        let url = try workspace.url(lockName)
        let fm = FileManager.default
        guard fm.fileExists(atPath:url.path) else { return (nil,[]) }
        let attr = try fm.attributesOfItem(atPath:url.path)
        guard attr[.type] as? FileAttributeType == .typeRegular,
              let size = (attr[.size] as? NSNumber)?.intValue, size <= lockLimit else { throw Failure("依赖缓存无效或过大") }
        let contents = try Data(contentsOf:url)
        let records = try JSONDecoder().decode([Record].self,from:contents)
        guard records.count <= 32, Set(records.map { $0.kind+"/"+$0.name }).count == records.count else { throw Failure("重复或过多的依赖") }
        for record in records {
            let (name,version) = try validate(record.kind,record.name + (record.kind == "pip" ? "==" : "@") + record.version)
            guard name == record.name, version == record.version, record.archive.count <= archiveLimit, record.digest.count <= 128,
                  (record.extras?.count ?? 0) <= 16, (record.dependencies?.count ?? 0) <= 128 else {
                throw Failure("无效的依赖锁定记录")
            }
        }
        return (contents,records)
    }

    static func inject(language: String,workspace: Workspace,folder: String,files: inout [String:String]) throws {
        let kind: String
        switch language {
        case "python","unittest": kind = "pip"
        case "node","js": kind = "npm"
        default: return
        }
        let (_,records) = try read(workspace)
        var bytes = files.values.reduce(0){ $0 + $1.utf8.count }
        for record in records where record.kind == kind {
            try Task.checkCancellation()
            let prefix = kind == "pip" ? ".sauger-lib/" : "node_modules/" + record.name + "/"
            for (path,text) in try unpack(record) {
                bytes += text.utf8.count
                guard bytes <= 12*1024*1024, files.count < 2000, files[prefix+path] == nil else {
                    throw Failure("依赖快照过大或重名，无法载入 \(record.name)")
                }
                files[prefix+path] = text
            }
        }
    }

    private static func unpack(_ record: Record) throws -> [String:String] {
        #if SAUGER_WASI
        let result = record.archive.withUnsafeBytes { bytes in
            sg_package_unpack(record.kind,record.digest,bytes.baseAddress,Int32(bytes.count))
        }
        guard let result else { throw Failure("解包失败") }
        defer { sg_runtime_free(result) }
        struct Unpacked: Decodable { let Files: [String:String]?; let Error: String }
        let content = try JSONDecoder().decode(Unpacked.self,from:Data(String(cString:result).utf8))
        guard content.Error.isEmpty, let files = content.Files else { throw Failure("依赖校验失败 · " + content.Error) }
        if record.kind == "npm" {
            let manifest = try object(files["package.json"] ?? "")
            guard manifest["name"] as? String == record.name,manifest["version"] as? String == record.version else {
                throw Failure("npm 包标识或版本不匹配")
            }
        }
        return files
        #else
        throw Failure("当前目标未编入依赖解包器")
        #endif
    }

    static func allowed(_ url: URL, host: String) -> Bool {
        url.scheme == "https" && url.host == host && ["registry.npmjs.org","files.pythonhosted.org","pypi.org"].contains(host) &&
        url.user == nil && url.password == nil && url.port == nil && url.query == nil && url.fragment == nil &&
        !url.path.contains("..") && !url.path.contains("\\")
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 40
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.urlCache = nil
        return URLSession(configuration:config,delegate:RegistryDelegate(),delegateQueue:nil)
    }()

    static func get(_ url: URL, host: String, abbreviated: Bool = false) async throws -> Data {
        guard allowed(url,host:host) else { throw Failure("依赖源地址不允许") }
        var request = URLRequest(url:url)
        if abbreviated { request.setValue("application/vnd.npm.install-v1+json",forHTTPHeaderField:"Accept") }
        request.setValue("Sauger/1.0",forHTTPHeaderField:"User-Agent")
        #if canImport(FoundationNetworking)
        let (body, response) = try await session.data(for:request)
        #else
        let (stream, response) = try await session.bytes(for:request)
        #endif
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw Failure("下载依赖失败 · HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        guard response.expectedContentLength <= archiveLimit else { throw Failure("下载超过 4 MiB") }
        #if !canImport(FoundationNetworking)
        var body = Data()
        for try await byte in stream {
            guard body.count < archiveLimit else { throw Failure("下载超过 4 MiB") }
            body.append(byte)
        }
        #endif
        guard body.count <= archiveLimit else { throw Failure("下载超过 4 MiB") }
        return body
    }

    static func command(_ command: String,args: [String],workspace: Workspace,folder: String) async throws -> CommandOutput {
        let kind = command == "npm" ? "npm" : "pip"
        let (original,previous) = try read(workspace)
        var records = previous
        let op = args.first ?? "list"
        if op == "list" || op == "ls" {
            return CommandOutput(records.filter{$0.kind == kind}.map{$0.name+" "+$0.version+"\n"}.joined())
        }
        guard ["install","i","uninstall","remove"].contains(op), args.count <= 33 else {
            throw Failure("用法：npm install [包名]、pip install -r requirements.txt、list 或 uninstall 包名")
        }
        var messages = [String]()
        let requested = Array(args.dropFirst())
        var installed = previous.filter { $0.kind == kind }
        if kind == "npm" {
            // Recover dependency declarations for pre-1.0 archives locally.
            for index in installed.indices where installed[index].dependencies == nil {
                let files = try unpack(installed[index])
                installed[index].dependencies = try DependencyResolver.npmDependencies(object(files["package.json"] ?? ""))
            }
        }
        if op == "install" || op == "i" {
            var roots = try DependencyResolver.manifest(kind,args:requested,workspace:workspace,folder:folder)
            let names = Set(roots.map(\.name))
            if roots.isEmpty { return CommandOutput("没有适用的依赖\n") }
            for old in installed where old.direct != false && !names.contains(old.name) {
                let exact = (kind == "npm" ? "" : "==") + old.version
                roots.append(try DependencyRequirement(kind:kind,name:old.name,spec:exact,extras:Set(old.extras ?? [])))
            }
            let direct = Set(roots.map(\.name))
            let resolver = DependencyResolver(kind:kind,pinned:installed)
            let graph = try await resolver.solve(roots)
            records.removeAll { $0.kind == kind }
            guard records.count + graph.count <= 32 else { throw Failure("依赖总数超过 32 个包") }
            var total = records.reduce(0) { $0 + $1.archive.count }
            var paths = Set<String>(), sources = 0
            for name in graph.keys.sorted() {
                try Task.checkCancellation()
                guard let release = graph[name] else { throw Failure("依赖图不完整") }
                var record: Record
                if let old = release.locked { record = old }
                else {
                    guard let url = release.url else { throw Failure("缺少下载地址") }
                    let data = try await get(url,host:kind == "pip" ? "files.pythonhosted.org" : "registry.npmjs.org")
                    record = Record(kind:kind,name:name,version:release.version,digest:release.digest,archive:data,
                                    dependencies:release.dependencies)
                }
                record.direct = direct.contains(name)
                record.extras = release.extras.isEmpty ? nil : release.extras.sorted()
                total += record.archive.count
                guard total <= 9 << 20 else { throw Failure("项目压缩依赖超过缓存限制") }
                for (file,text) in try unpack(record) {
                    let key = kind == "npm" ? name + "/" + file : file
                    sources += text.utf8.count
                    guard sources <= 12 << 20, paths.count < 2000, paths.insert(key).inserted else {
                        throw Failure("依赖源码过大或文件冲突 · \(key)")
                    }
                }
                records.append(record)
                let note = release.locked == nil ? "已安装" : "已锁定"
                messages.append("\(name) \(release.version) · \(note)" + (record.direct == true ? "" : "（间接依赖）"))
            }
        } else {
            guard !requested.isEmpty else { throw Failure("请指定要移除的包") }
            let targets = try Set(requested.map { spec -> String in
                let (name,pin) = try validate(kind,spec)
                guard installed.contains(where:{ $0.name == name && (pin == nil || pin == $0.version) }) else {
                    throw Failure("未安装 \(spec)")
                }
                return name
            })
            var keep = Set<String>()
            var stack = installed.filter { $0.direct != false && !targets.contains($0.name) }
            while let parent = stack.popLast() {
                guard keep.insert(parent.name).inserted else { continue }
                for child in try DependencyResolver.requirements(kind,parent.dependencies ?? [],extras:Set(parent.extras ?? [])) {
                    guard !targets.contains(child.name) else { throw Failure("\(parent.name) 仍依赖 \(child.name)") }
                    if let item = installed.first(where:{ $0.name == child.name }) { stack.append(item) }
                }
            }
            records.removeAll { $0.kind == kind && !keep.contains($0.name) }
            messages = installed.filter { !keep.contains($0.name) }.map { "\($0.name) · 已移除" }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
        let data = try encoder.encode(records)
        guard data.count <= lockLimit, records.count <= 32 else { throw Failure("项目依赖缓存上限为 12 MiB 和 32 个包") }
        try Task.checkCancellation()
        try persist(data,expected:original,workspace:workspace)
        return CommandOutput(messages.joined(separator:"\n")+"\n")
    }

    private static let lock = NSLock()
    private static func persist(_ data: Data, expected: Data?,workspace: Workspace) throws {
        lock.lock(); defer { lock.unlock() }
        guard try read(workspace).0 == expected else { throw Failure("依赖记录已更新，请重试") }
        try data.write(to:workspace.url(lockName),options:.atomic)
    }
}

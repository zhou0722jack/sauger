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
            guard name == record.name, version == record.version, record.archive.count <= archiveLimit, record.digest.count <= 128 else {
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

    private static func get(_ url: URL, host: String) async throws -> Data {
        guard allowed(url,host:host) else { throw Failure("依赖源地址不允许") }
        var request = URLRequest(url:url)
        request.setValue("Sauger/0.7",forHTTPHeaderField:"User-Agent")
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

    private static func download(_ kind: String,_ spec: String) async throws -> (Record,String) {
        let (name,pin) = try validate(kind,spec)
        let host = kind == "pip" ? "pypi.org" : "registry.npmjs.org"
        let path = kind == "pip" ? "/pypi/" + name + (pin.map { "/" + $0 } ?? "") + "/json" :
            "/" + name.replacingOccurrences(of:"/",with:"%2F") + "/" + (pin ?? "latest")
        guard let url = URL(string:"https://"+host+path) else { throw Failure("依赖地址无效") }
        let metadata = try await get(url,host:host)
        guard let manifest = try JSONSerialization.jsonObject(with:metadata) as? Object else { throw Failure("依赖元数据无效") }
        let archive: URL, digest: String, version: String, dependencies: [String]
        if kind == "pip" {
            guard let info = manifest["info"] as? Object, let release = info["version"] as? String,
                  let entries = manifest["urls"] as? [Object],
                  let wheel = entries.first(where:{ file in
                      let filename = file["filename"] as? String ?? ""
                      return file["yanked"] as? Bool != true &&
                          (filename.hasSuffix("-py3-none-any.whl") || filename.hasSuffix("-py2.py3-none-any.whl"))
                  }), let address = wheel["url"] as? String, let file = URL(string:address),
                  let checksum = (wheel["digests"] as? Object)?["sha256"] as? String,checksum.count == 64
            else { throw Failure("该版本没有兼容的纯 Python wheel") }
            archive=file; digest=checksum; version=release
            dependencies=(info["requires_dist"] as? [String] ?? []).filter { !$0.contains("extra ==") }
        } else {
            guard let release = manifest["version"] as? String,let dist = manifest["dist"] as? Object,
                  let address = dist["tarball"] as? String,let file = URL(string:address),
                  let checksum = dist["integrity"] as? String,checksum.hasPrefix("sha512-") else { throw Failure("npm 元数据缺少 SHA-512 或下载地址") }
            archive=file; digest=checksum; version=release
            dependencies=(manifest["dependencies"] as? Object ?? [:]).keys.sorted()
        }
        let (_,verified) = try validate(kind,name + (kind == "pip" ? "==" : "@") + version)
        guard verified == version, pin == nil || pin == version else {throw Failure("依赖版本不匹配")}
        let data = try await get(archive,host:kind == "pip" ? "files.pythonhosted.org" : host)
        let record = Record(kind:kind,name:name,version:version,digest:digest,archive:data)
        _ = try unpack(record)
        let warning = dependencies.isEmpty ? "" : "\n另需按项目要求手动安装依赖：" + dependencies.prefix(12).joined(separator:", ")
        return (record,warning)
    }

    static func command(_ command: String,args: [String],workspace: Workspace,folder: String) async throws -> CommandOutput {
        let kind = command == "npm" ? "npm" : "pip"
        let (original,previous) = try read(workspace)
        var records = previous
        let op = args.first ?? "list"
        if op == "list" || op == "ls" {
            return CommandOutput(records.filter{$0.kind == kind}.map{$0.name+" "+$0.version+"\n"}.joined())
        }
        guard ["install","i","uninstall","remove"].contains(op), args.count > 1,args.count <= 9 else {
            throw Failure("用法：\(kind) install 包名、list 或 uninstall 包名")
        }
        let installing = op == "install" || op == "i"
        var messages = [String]()
        for spec in args.dropFirst() {
            try Task.checkCancellation()
            let (name,pin) = try validate(kind,spec)
            if let i = records.firstIndex(where:{$0.kind == kind && $0.name == name}) {
                let record = records[i]
                if installing && (pin == nil || pin == record.version) {
                    _ = try unpack(record)
                    messages.append("\(name) \(record.version) · 已锁定")
                    continue
                }
                guard pin == nil || installing || pin == record.version else {throw Failure("未安装指定版本")}
                records.remove(at:i)
            } else if !installing {throw Failure("未安装 \(name)")}
            if installing {
                let (record,warning) = try await download(kind,spec)
                records.append(record)
                messages.append("\(name) \(record.version) · 已安装" + warning)
            } else {messages.append("\(name) · 已移除")}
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

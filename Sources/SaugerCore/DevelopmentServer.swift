import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// A server exposes one directory of web assets. Request targets are always
/// relative to an unguessable per-launch URL, never a project or device path.
struct DevelopmentSite {
    static let maxHeaders = 16 * 1024
    static let maxFile = 8 * 1024 * 1024
    private static let mime = [
        "html":"text/html; charset=utf-8", "htm":"text/html; charset=utf-8",
        "css":"text/css; charset=utf-8", "js":"text/javascript; charset=utf-8",
        "mjs":"text/javascript; charset=utf-8", "png":"image/png", "jpeg":"image/jpeg",
        "jpg":"image/jpeg", "webp":"image/webp", "avif":"image/avif", "gif":"image/gif",
        "svg":"image/svg+xml", "ico":"image/x-icon", "woff":"font/woff", "woff2":"font/woff2"
    ]
    private static let policy = "default-src 'none'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; connect-src 'self'; img-src 'self' data: blob:; font-src 'self' data:; frame-ancestors 'none'; base-uri 'none'; form-action 'none'; worker-src 'none'"
    private let workspace: Workspace
    private let prefix = "/" + UUID().uuidString.lowercased() + "/"
    #if canImport(Darwin)
    private let directory: FileHandle
    #endif

    init(root: URL, folder: String) throws {
        let fm = FileManager.default
        guard try fm.attributesOfItem(atPath:root.path)[.type] as? FileAttributeType == .typeDirectory,
              folder == "." || Self.permitted(folder) else { throw Failure("请选择项目内的公开网页目录") }
        let dir = try Workspace(root).url(folder)
        guard try fm.attributesOfItem(atPath:dir.path)[.type] as? FileAttributeType == .typeDirectory
        else { throw Failure("网页目录不存在") }
        workspace = try Workspace(dir)
        #if canImport(Darwin)
        let fd = Darwin.open(dir.path,O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw Failure("无法读取网页目录") }
        directory = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        #endif
    }

    static func permitted(_ path: String) -> Bool {
        !path.contains("\\") && !path.contains(":") &&
        path.rangeOfCharacter(from:.controlCharacters) == nil &&
        path.split(separator:"/",omittingEmptySubsequences:false).allSatisfy {
            !$0.isEmpty && !$0.hasPrefix(".") &&
            !["node_modules","pods","__pycache__","venv","deriveddata","credentials","secrets"].contains($0.lowercased())
        }
    }

    func address(port: UInt16) -> URL {
        URL(string:"http://127.0.0.1:\(port)\(prefix)")!
    }

    struct Response {
        let status: Int
        let message: String
        let bytes: Data
    }

    func handle(_ input: Data, port: UInt16) -> Response {
        var method = ""
        var file = ""
        func reply(_ status: Int, _ reason: String, _ type: String = "text/plain", _ data: Data = Data()) -> Response {
            var header = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(data.count)\r\n"
            header += "Connection: close\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\n"
            header += "X-Content-Type-Options: nosniff\r\nCross-Origin-Resource-Policy: same-origin\r\n"
            header += "Content-Security-Policy: \(Self.policy)\r\n"
            if status == 405 { header += "Allow: GET, HEAD\r\n" }
            var bytes = Data((header + "\r\n").utf8)
            if method != "HEAD" { bytes.append(data) }
            // Do not persist or display the random URL, queries or raw headers.
            return Response(status:status,message:"\(status)  \(method) \(file.prefix(128))",bytes:bytes)
        }
        guard input.count <= Self.maxHeaders else { return reply(431,"Headers Too Large") }
        guard let header = String(data:input,encoding:.utf8), header.hasSuffix("\r\n\r\n")
        else { return reply(400,"Bad Request") }
        let lines = header.components(separatedBy:"\r\n")
        let parts = lines[0].split(separator:" ",omittingEmptySubsequences:false)
        guard parts.count == 3, parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0"
        else { return reply(400,"Bad Request") }
        guard parts[0] == "GET" || parts[0] == "HEAD" else { return reply(405,"Method Not Allowed") }
        method = String(parts[0])
        var hostSeen = false
        let host = "127.0.0.1:\(port)"
        for line in lines.dropFirst().dropLast(2) {
            guard let colon = line.firstIndex(of:":"), !line.contains("\r"), !line.contains("\n")
            else { return reply(400,"Bad Request") }
            let key = line[..<colon].lowercased()
            let value = line[line.index(after:colon)...].trimmingCharacters(in:.whitespaces)
            switch key {
            case "host":
                guard !hostSeen, value == host else { return reply(403,"Forbidden") }
                hostSeen = true
            case "origin":
                guard value == "http://\(host)" else { return reply(403,"Forbidden") }
            case "sec-fetch-site":
                guard value == "none" || value == "same-origin" else { return reply(403,"Forbidden") }
            case "transfer-encoding","content-length": return reply(400,"Bad Request")
            default: continue
            }
        }
        guard hostSeen, parts[1].hasPrefix(prefix),
              let decoded = parts[1].dropFirst(prefix.count).prefix(while:{ $0 != "?" }).removingPercentEncoding,
              decoded.utf8.count <= 2048 else { return reply(404,"Not Found") }
        let path = decoded.isEmpty || decoded.hasSuffix("/") ? decoded + "index.html" : decoded
        guard Self.permitted(path), let type = Self.mime[(path as NSString).pathExtension.lowercased()],
              let url = try? workspace.url(path) else { return reply(404,"Not Found") }
        file = path
        do {
            let length: Int
            let reader: FileHandle
            #if canImport(Darwin)
            // Resolve each component relative to the original open directory.
            // A swap to a symlink or FIFO during a request must not escape it.
            let fd = openat(directory.fileDescriptor,path,O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK)
            guard fd >= 0 else { return reply(404,"Not Found") }
            reader = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
            var info = stat()
            guard fstat(fd,&info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_nlink == 1
            else { return reply(404,"Not Found") }
            length = Int(info.st_size)
            #else
            let attr = try FileManager.default.attributesOfItem(atPath:url.path)
            guard attr[.type] as? FileAttributeType == .typeRegular,
                  let size = attr[.size] as? NSNumber else { return reply(404,"Not Found") }
            length = size.intValue
            reader = try FileHandle(forReadingFrom:url)
            #endif
            defer { try? reader.close() }
            guard (0...Self.maxFile).contains(length) else { return reply(413,"Content Too Large") }
            let data = try reader.read(upToCount:length + 1) ?? Data()
            guard data.count == length else { return reply(409,"Conflict") }
            return reply(200,"OK",type,data)
        } catch { return reply(404,"Not Found") }
    }
}

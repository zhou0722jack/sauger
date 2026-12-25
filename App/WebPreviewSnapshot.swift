import Foundation

struct PreviewPage: Identifiable {
    struct Asset {
        let mime: String
        let data: Data
    }

    static let scheme = "sauger-preview"
    static let policy = """
    default-src 'none'; script-src 'unsafe-inline' sauger-preview:; style-src 'unsafe-inline' sauger-preview:; img-src data: blob: sauger-preview:; font-src data: sauger-preview:; connect-src 'none'; worker-src 'none'; base-uri 'none'; form-action 'none'; frame-src 'none'; object-src 'none'
    """
    private static let allowed = [
        "css":"text/css","js":"text/javascript","mjs":"text/javascript",
        "png":"image/png","jpg":"image/jpeg","jpeg":"image/jpeg","gif":"image/gif",
        "webp":"image/webp","svg":"image/svg+xml","ico":"image/x-icon","avif":"image/avif",
        "woff":"font/woff","woff2":"font/woff2"
    ]

    let id = UUID()
    let name: String
    let url: URL
    let resources: [String:Asset]

    init(folder: URL, name: String) throws {
        let workspace = try Workspace(folder)
        let entry = try workspace.url(name)
        guard ["html","htm"].contains(entry.pathExtension.lowercased()),
              let base = URL(string:"\(Self.scheme)://project/") else { throw Failure("请选择 HTML 文件") }
        let html = try workspace.read(name)
        self.name = name
        url = base.appendingPathComponent(entry.lastPathComponent)
        // The virtual root is the entry's own directory. No file:// or native paths.
        let directory = (name as NSString).deletingLastPathComponent
        var pending = [directory.isEmpty ? "." : directory]
        let prefix = directory.isEmpty ? "" : directory + "/"
        var files: [String:Asset] = [:]
        let markup = """
        <!doctype html><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(Self.policy)">
        <meta http-equiv="x-dns-prefetch-control" content="off">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        """ + html
        files[entry.lastPathComponent] = Asset(mime:"text/html",data:Data(markup.utf8))
        var total = markup.utf8.count, scanned = 0
        while let dir = pending.popLast() {
            for path in try workspace.list(dir) {
                try Task.checkCancellation()
                scanned += 1
                guard scanned <= 8000 else { throw Failure("预览目录过大，请将页面及其资源放入单独的子目录") }
                let leaf = (path as NSString).lastPathComponent
                if leaf.hasPrefix(".") || ["Pods","venv","DerivedData","__pycache__"].contains(leaf) { continue }
                if path.hasSuffix("/") { pending.append(String(path.dropLast())); continue }
                let ext = (leaf as NSString).pathExtension.lowercased()
                guard let mime = Self.allowed[ext] else { continue }
                let file = try workspace.url(path)
                let attr = try file.resourceValues(forKeys:[.isRegularFileKey,.fileSizeKey])
                guard attr.isRegularFile == true, let size = attr.fileSize, size <= 8*1024*1024 else { continue }
                guard files.count < 1000, total + size <= 24*1024*1024 else {
                    throw Failure("预览资源超过 24 MiB 或 1000 个文件，请缩小页面所在目录")
                }
                let data = try Data(contentsOf:file)
                guard data.count == size else { throw Failure("预览资源发生变化，请刷新") }
                total += size
                files[String(path.dropFirst(prefix.count))] = Asset(mime:mime,data:data)
            }
        }
        resources = files
    }

    func asset(_ request: URL) -> Asset? {
        guard request.scheme == Self.scheme, request.host == "project", request.user == nil,
              request.password == nil, request.port == nil,
              let path = request.path(percentEncoded:true).removingPercentEncoding,
              path.hasPrefix("/") else { return nil }
        return resources[String(path.dropFirst())]
    }
}

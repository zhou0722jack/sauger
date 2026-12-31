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
        let module = try Frontend.entry(html)
        self.name = name
        url = base.appendingPathComponent(entry.lastPathComponent)
        // The virtual root is the entry's own directory. No file:// or native paths.
        let directory = (name as NSString).deletingLastPathComponent
        var pending = [directory.isEmpty ? "." : directory]
        let prefix = directory.isEmpty ? "" : directory + "/"
        var files: [String:Asset] = [:]
        let header = """
        <!doctype html><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(Self.policy)">
        <meta http-equiv="x-dns-prefetch-control" content="off">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        """
        var sources = [String:String]()
        var total = header.utf8.count + html.utf8.count, scanned = 0, sourceBytes = 0
        while let dir = pending.popLast() {
            for path in try workspace.list(dir) {
                try Task.checkCancellation()
                scanned += 1
                guard scanned <= 8000 else { throw Failure("预览目录过大，请将页面及其资源放入单独的子目录") }
                let leaf = (path as NSString).lastPathComponent
                if leaf.hasPrefix(".") || ["Pods","venv","DerivedData","__pycache__"].contains(leaf) { continue }
                if path.hasSuffix("/") { pending.append(String(path.dropLast())); continue }
                let ext = (leaf as NSString).pathExtension.lowercased()
                let relative = String(path.dropFirst(prefix.count))
                if module != nil && ["js","mjs","jsx","ts","tsx","vue","css","json"].contains(ext) {
                    if let text = try? workspace.read(path) {
                        sourceBytes += text.utf8.count
                        guard sourceBytes <= 8 * 1024 * 1024 && sources.count < 1000 else { throw Failure("前端源码超过 8 MiB 或 1000 个文件") }
                        sources[relative] = text
                    }
                }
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
                files[relative] = Asset(mime:mime,data:data)
            }
        }
        var markup = header + html
        if let module {
            let page = try Frontend.bundle(
                module,
                files: sources,
                assets: files.keys.filter { sources[$0] == nil },
                projectKey: ComponentCore.projectKey(for: workspace)
            )
            let bundle = "__sauger_" + id.uuidString
            markup = header + "<link rel=\"stylesheet\" href=\"./\(bundle).css\"><script defer src=\"./\(bundle).js\"></script>" + page.html
            files[bundle + ".css"] = Asset(mime:"text/css",data:Data(page.css.utf8))
            files[bundle + ".js"] = Asset(mime:"text/javascript",data:Data(page.code.utf8))
            for (key,value) in Array(files) where key.hasPrefix("public/") {
                let alias = String(key.dropFirst(7))
                if files[alias] == nil { files[alias] = value }
            }
        }
        files[entry.lastPathComponent] = Asset(mime:"text/html",data:Data(markup.utf8))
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

import Foundation
#if canImport(DeviceShell)
import DeviceShell
#endif
#if canImport(JavaScriptCore)
import JavaScriptCore
#endif

/// Builds browser modules from the same in-memory snapshot as the offline HTML viewer.
/// No Vite config, plugin, npm script or project code runs in the host process.
enum Frontend {
    struct Page {
        let html: String
        let code: String
        let css: String
    }
    struct Entry {
        let html: String
        let names: [String]
        let inline: [String:String]
    }

    static let liteMissingFrontendMessage = ComponentCore.liteMissingFrontendMessage

    /// Queries an active `web_preview` component for a verified directory containing
    /// `compiler.js`, `vue.js`, `react.js`, `jsx.js`, and `dom.js` (Stage 3 externalization hook).
    static func resolveFrontendAssetsDirectory(
        componentCore: ComponentCore = .shared,
        projectKey: String? = nil,
        botID: String? = nil
    ) -> URL? {
        ComponentWorkspaceBridge.resolveFrontendAssetsDirectory(
            componentCore: componentCore,
            projectKey: projectKey,
            botID: botID
        )
    }

    static func validateLiteFrontendAvailability(
        files: [String: String],
        componentCore: ComponentCore = .shared,
        projectKey: String? = nil,
        botID: String? = nil,
        isLiteBuild: Bool = ComponentCore.isLiteBuild
    ) throws {
        guard isLiteBuild else { return }
        if resolveFrontendAssetsDirectory(componentCore: componentCore, projectKey: projectKey, botID: botID) != nil {
            return
        }
        let needsFramework = files.keys.contains { $0.hasSuffix(".vue") || $0.hasSuffix(".jsx") || $0.hasSuffix(".tsx") }
            || files.values.contains { body in
                body.contains("'vue'") || body.contains("\"vue\"")
                    || body.contains("'react'") || body.contains("\"react\"")
                    || body.contains("'react-dom") || body.contains("\"react-dom")
            }
        if needsFramework {
            throw Failure(Self.liteMissingFrontendMessage)
        }
    }

    private static func attribute(_ key: String, in attributes: String) throws -> String? {
        let expression = try NSRegularExpression(pattern:#"(?i)(?:^|\s)"# + key + #"\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#)
        let text = attributes as NSString
        guard let match = expression.firstMatch(in:attributes,range:NSRange(location:0,length:text.length)) else { return nil }
        for number in 1...3 where match.range(at:number).location != NSNotFound {
            return text.substring(with:match.range(at:number))
        }
        return nil
    }

    static func entry(_ html: String) throws -> Entry? {
        guard html.localizedCaseInsensitiveContains("module") else { return nil }
        let parser = try NSRegularExpression(pattern:#"(?is)<!--.*?-->|<script\b([^>]*)>(.*?)</script\s*>"#)
        let text = html as NSString
        var names = [String]()
        var inline = [String:String]()
        var markup = "", position = 0
        for item in parser.matches(in:html,range:NSRange(location:0,length:text.length)) {
            guard item.range(at:1).location != NSNotFound else { continue }
            let attributes = text.substring(with:item.range(at:1))
            guard try attribute("type",in:attributes)?.lowercased() == "module" else { continue }
            if let src = try attribute("src",in:attributes) {
                guard !src.isEmpty, !src.contains(":"), !src.hasPrefix("//") else { throw Failure("离线预览只允许本地入口模块") }
                names.append(src.hasPrefix("/") || src.hasPrefix("./") ? src : "./" + src)
            } else {
                let name = "__sauger_inline_\(names.count).js"
                inline[name] = text.substring(with:item.range(at:2))
                names.append("./"+name)
            }
            markup += text.substring(with:NSRange(location:position,length:item.range.location-position))
            position = NSMaxRange(item.range)
        }
        guard !names.isEmpty else { return nil }
        markup += text.substring(from:position)
        return Entry(html:markup,names:names,inline:inline)
    }

    static func bundle(
        _ input: Entry,
        files: [String:String],
        assets: [String],
        componentCore: ComponentCore = .shared,
        projectKey: String? = nil,
        botID: String? = nil
    ) throws -> Page {
        componentCore.syncEngineAssets(projectKey: projectKey, botID: botID)
        #if SAUGER_WASI && canImport(JavaScriptCore)
        var sources = files, styles = [String:String]()
        for (key,value) in input.inline {
            guard sources[key] == nil else { throw Failure("预览内联脚本重名") }
            sources[key] = value
        }
        let vue = files.keys.filter { $0.hasSuffix(".vue") }.sorted()
        guard vue.count <= 100 else { throw Failure("Vue 预览最多支持 100 个组件") }
        if !vue.isEmpty {
            guard let ptr = sg_frontend_compiler(), let js = JSContext() else { throw Failure("Vue 编译器初始化失败") }
            defer { sg_runtime_free(ptr) }
            let compilerSource = String(cString: ptr)
            if compilerSource.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw Failure(ComponentCore.isLiteBuild ? Self.liteMissingFrontendMessage : "Vue 编译器载入失败")
            }
            // This trusted function accepts source as data, produces code, and
            // never evaluates project expressions or exposes any native API.
            let compiler = js.evaluateScript(compilerSource)
            guard js.exception == nil, let compiler, !compiler.isUndefined else { throw Failure("Vue 编译器载入失败") }
            for (i,path) in vue.enumerated() {
                try Task.checkCancellation()
                let value = compiler.call(withArguments:[files[path]!,path,"s\(i)"])
                if let ex = js.exception { throw Failure("\(path) · \(ex.toString() ?? "编译错误")") }
                guard let content = value?.toString(), let item = try? object(content),
                      let code = item["code"] as? String, let css = item["css"] as? String else {
                    throw Failure("无法编译 Vue 组件 \(path)")
                }
                sources[path] = code
                if !css.isEmpty { styles[path] = css }
            }
        }
        try Task.checkCancellation()
        let request = try json(["entries":input.names,"files":sources,"styles":styles,"assets":assets] as Object)
        guard request.utf8.count <= 16 * 1024 * 1024, let reply = sg_frontend_build(request) else {
            throw Failure("预览模块过大，无法打包")
        }
        defer { sg_runtime_free(reply) }
        let result = try object(String(cString:reply))
        if let problem = result["Problem"] as? String, !problem.isEmpty { throw Failure("前端编译失败 · " + problem) }
        guard let code = result["Code"] as? String, let css = result["CSS"] as? String else { throw Failure("编译器响应无效") }
        return Page(html:input.html,code:code,css:css)
        #else
        throw Failure("当前构建不支持前端模块编译")
        #endif
    }
}

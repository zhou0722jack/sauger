import Foundation

struct NativePlan {
    enum Action: String { case probe, plan, typecheck, compile, link, package }
    enum Route: String { case swift, clang, lld }
    struct Job {
        let route: Route
        let inputs: [String]
        let output: String
        var compiler: String {
            switch route {
            case .swift: return "swift-frontend"
            case .lld: return "ld64.lld"
            case .clang:
                let language = ["m":"ObjC","cpp":"C++","mm":"ObjC++"][(inputs[0] as NSString).pathExtension] ?? "C"
                return "clang -cc1 (\(language))"
            }
        }
    }
    let folder: String
    let files: [String:String]
    let jobs: [Job]
    let sdk: Bool
    static let target = "arm64-apple-ios17.0"

    init(_ workspace: Workspace, path: String, action: Action, sdk requested: String?) throws {
        let fm = FileManager.default
        let root = try workspace.url(path)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath:root.path,isDirectory:&isDir) else { throw Failure("找不到项目输入 \(path)") }
        let parent = path.split(separator:"/").dropLast().joined(separator:"/")
        folder = isDir.boolValue ? path : (parent.isEmpty ? "." : parent)
        let single = isDir.boolValue ? nil : root.lastPathComponent
        var snapshot = [String:String](), swift = [String](), clang = [String]()
        var pending = [folder], visited = 0, bytes = 0
        while let dir = pending.popLast() {
            try NativeBuild.checkCancellation()
            for key in try workspace.list(dir) {
                visited += 1
                guard visited <= 8000 else { throw Failure("请缩小源码目录，最多扫描 8000 项") }
                guard let last = key.split(separator:"/").last else { continue }
                let name = String(last)
                if name.hasPrefix(".") || name.hasPrefix("NativeBuild-") { continue }
                let ext = (name as NSString).pathExtension
                if key.hasSuffix("/") {
                    if !["Resources","Config","Frameworks","DerivedData","Pods","build","dist"].contains(name),
                       !["app","sdk","framework","xcframework","bundle"].contains(ext) {
                        pending.append(String(key.dropLast()))
                    }
                    continue
                }
                let header = ["h","hpp","hh","hxx","inc"].contains(ext)
                let relative = folder == "." ? key : String(key.dropFirst(folder.count+1))
                if !header && (single != nil && single != relative) { continue }
                guard header || ["swift","c","m","cpp","cc","cxx","mm"].contains(ext) else { continue }
                guard relative.utf8.count <= 256, relative.rangeOfCharacter(from:.controlCharacters) == nil,
                      !relative.contains(",") else { throw Failure("无效的源码文件名") }
                guard let links = try fm.attributesOfItem(atPath:workspace.url(key).path)[.referenceCount] as? NSNumber,
                      links.intValue == 1 else { throw Failure("源码不允许硬链接") }
                let text = try workspace.read(key)
                bytes += text.utf8.count
                guard bytes <= 8<<20, snapshot.count < 1000 else { throw Failure("源码快照超过 8 MiB 或 1000 个文件") }
                let selected = ["cc","cxx"].contains(ext) ? relative + ".cpp" : relative
                guard snapshot[selected] == nil else { throw Failure("源码文件名冲突") }
                snapshot[selected] = text
                if header { continue }
                if ext == "swift" { swift.append(selected) } else { clang.append(selected) }
                guard swift.count + clang.count <= 8 else { throw Failure("原生编译最多 8 个源文件") }
            }
        }
        guard !swift.isEmpty || !clang.isEmpty else { throw Failure("没有可编译的 Swift、C、ObjC、C++ 或 ObjC++ 输入") }
        guard requested != "none" || swift.isEmpty else { throw Failure("Swift 需要 sdk=iphoneos，不会改用 WASI") }
        sdk = requested == "iphoneos" || !swift.isEmpty
        files = snapshot
        var steps = [Job]()
        if !swift.isEmpty { steps.append(Job(route:.swift,inputs:swift.sorted(),output:"Swift.o")) }
        for (i,file) in clang.sorted().enumerated() {
            steps.append(Job(route:.clang,inputs:[file],output:"Clang\(i).o"))
        }
        if [.plan,.link,.package].contains(action) {
            steps.append(Job(route:.lld,inputs:steps.map(\.output),output:"App"))
        }
        jobs = steps
    }
}

struct NativeEnvironment {
    let tools: URL
    let sdk: URL
    let scratch: URL
    let fm = FileManager.default
    var source: URL { scratch.appendingPathComponent("src") }
    var overlay: URL { scratch.appendingPathComponent("inputs.json") }
    var swift: URL { tools.appendingPathComponent("swift") }
    var builtins: URL { tools.appendingPathComponent("lib/libclang_rt.ios.a") }
    private func sdkFile(_ name: String) -> URL? {
        guard sdk.resolvingSymlinksInPath().path == sdk.path else { return nil }
        let file = sdk.appendingPathComponent(name).resolvingSymlinksInPath()
        guard file.pathComponents.starts(with:sdk.pathComponents) else { return nil }
        return file
    }
    var sdkVersion: String? {
        guard let file = sdkFile("SDKSettings.json"),
              let size = try? file.resourceValues(forKeys:[.fileSizeKey]).fileSize, size <= 1<<20,
              let data = try? Data(contentsOf:file),
              let info = try? JSONSerialization.jsonObject(with:data) as? Object,
              let version = info["Version"] as? String,
              version.range(of:"^[0-9]{1,2}([.][0-9]{1,2}){0,2}$",options:.regularExpression) != nil,
              (info["CanonicalName"] as? String)?.hasPrefix("iphoneos") == true else { return nil }
        return version
    }
    var swiftInterface: String? {
        for arch in ["arm64","arm64e"] {
            if let path = sdkFile("usr/lib/swift/Swift.swiftmodule/" + arch + "-apple-ios.swiftinterface"),
               let file = try? FileHandle(forReadingFrom:path) {
                defer { try? file.close() }
                let header = String(decoding:file.readData(ofLength:512),as:UTF8.self)
                if let range = header.range(of:"Swift version [0-9.]+",options:.regularExpression) {
                    return String(header[range])
                }
            }
        }
        return nil
    }
    var swiftIssue: String? {
        guard let sdkVersion else { return "需要 Documents/iPhoneOS.sdk，缺少有效的 SDKSettings.json" }
        guard let swiftInterface else { return "SDK 缺少 usr/lib/swift/Swift.swiftmodule 中的 arm64 或 arm64e swiftinterface" }
        // Reproduced with the upstream 6.3.3 frontend and the local 27.3 SDK.
        if swiftInterface.hasPrefix("Swift version 6.4.") && sdkVersion == "27.3" {
            return "iPhoneOS 27.3 的 \(swiftInterface) 标准库与 CoreCompiler Swift 6.3.3 不兼容，请提供匹配 Swift 6.3 的 SDK"
        }
        return nil
    }
    var missing: [String] {
        ["swift/clang/include/stddef.h","swift/shims/module.modulemap","swift/module.modulemap",
         "lib/libclang_rt.ios.a"].filter { !fm.fileExists(atPath:tools.appendingPathComponent($0).path) }
    }

    /// Locates the `NativeToolchain` support directory: prefers `Bundle.main/NativeToolchain`
    /// (full `-Nyxian` build), and falls back to an active `.trusted` `native_dylib` component's
    /// `NativeToolchain` directory (Stage 4 sideloaded lite build).
    static func resolveToolsDirectory(
        bundleURL: URL = Bundle.main.bundleURL,
        componentLoader: NativeDylibToolchainLoader = .shared
    ) -> URL {
        let bundled = bundleURL.appendingPathComponent("NativeToolchain")
        let dummy = URL(fileURLWithPath: NSTemporaryDirectory())
        if NativeEnvironment(tools: bundled, sdk: dummy, scratch: dummy).missing.isEmpty {
            return bundled
        }
        if let componentTools = componentLoader.resolveNativeToolchainDirectory() {
            return componentTools
        }
        return bundled
    }

    func stage(_ plan: NativePlan) throws {
        guard missing.isEmpty else { throw Failure("缺少 NativeToolchain/\(missing.joined(separator:", "))") }
        var roots = [scratch,tools]
        if plan.sdk {
            guard sdkVersion != nil, fm.fileExists(atPath:sdk.appendingPathComponent("usr/lib/libSystem.tbd").path)
            else { throw Failure("需要 Documents/iPhoneOS.sdk，缺少有效的 SDKSettings.json 或 usr/lib/libSystem.tbd") }
            if plan.jobs.contains(where:{ $0.route == .swift }), let swiftIssue { throw Failure(swiftIssue) }
            // SDK symlinks (e.g. libSystem.tbd) may only resolve inside this SDK.
            var unreadable = false
            guard let entries = fm.enumerator(at:sdk,includingPropertiesForKeys:[.isSymbolicLinkKey],
                                               errorHandler:{ _,_ in unreadable = true; return false })
            else { throw Failure("无法读取 SDK") }
            var count = 0
            for case let entry as URL in entries {
                try NativeBuild.checkCancellation()
                count += 1
                guard count <= 100000 else { throw Failure("SDK 文件过多") }
                if try entry.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink == true,
                   !entry.resolvingSymlinksInPath().pathComponents.starts(with:sdk.pathComponents) {
                    throw Failure("SDK 符号链接超出目录")
                }
            }
            guard !unreadable else { throw Failure("无法完成 SDK 路径检查") }
            roots.append(sdk)
        }
        try fm.createDirectory(at:source,withIntermediateDirectories:true)
        for (relative,text) in plan.files {
            try NativeBuild.checkCancellation()
            let dest = source.appendingPathComponent(relative)
            try fm.createDirectory(at:dest.deletingLastPathComponent(),withIntermediateDirectories:true)
            try Data(text.utf8).write(to:dest,options:.withoutOverwriting)
        }
        let mapping: Object = ["version":0, "redirecting-with":"redirect-only", "roots":roots.map {
            ["type":"directory-remap","name":$0.path,"external-contents":$0.path]
        }]
        try JSONSerialization.data(withJSONObject:mapping).write(to:overlay)
    }

    func request(_ step: NativePlan.Job, plan: NativePlan, check: Bool, libraries: [String]) -> Object {
        let target = NativePlan.target
        let root = step.route == .lld ? scratch : source
        let inputs = step.inputs.map { root.appendingPathComponent($0).path }
        let output = scratch.appendingPathComponent(step.output).path
        var flags = ["-target",target,"-c"]
        switch step.route {
        case .swift:
            flags += ["-module-name","SaugerModule","-whole-module-optimization","-sdk",sdk.path,"-resource-dir",swift.path,
                      "-module-cache-path",scratch.appendingPathComponent("modules").path,
                      "-Xfrontend","-enable-objc-interop","-vfsoverlay",overlay.path,
                      "-Xcc","-ivfsoverlay","-Xcc",overlay.path]
            if step.inputs.contains(where:{ plan.files[$0]?.contains("@main") == true }) {
                flags.append("-parse-as-library")
            }
        case .clang:
            let ext = (step.inputs[0] as NSString).pathExtension
            flags += ["-resource-dir",swift.appendingPathComponent("clang").path,"-ivfsoverlay",overlay.path,
                      "-I",source.path,"-fno-gnu-inline-asm","-ferror-limit=12"]
            if ["mm","cpp"].contains(ext) { flags.append("-std=c++17") }
            if plan.sdk {
                flags += ["-isysroot",sdk.path,"-fmodules"]
                if ["m","mm"].contains(ext) { flags.append("-fobjc-arc") }
            } else {
                flags += ["-nostdinc","-isystem",swift.appendingPathComponent("clang/include").path,
                          "-fno-stack-protector"]
            }
        case .lld:
            flags = ["-arch","arm64","-platform_version","ios","17.0",plan.sdk ? sdkVersion ?? "17.0" : "17.0",
                     "-e","_main","-no_adhoc_codesign","-rpath","@executable_path/Frameworks"]
            if plan.sdk {
                flags += ["-syslibroot",sdk.path,"-L" + sdk.path + "/usr/lib","-F" + sdk.path + "/System/Library/Frameworks",
                          "-L" + sdk.path + "/usr/lib/swift","-rpath","/usr/lib/swift","-lSystem","-lobjc"]
                if plan.jobs.contains(where:{ $0.route == .swift }) { flags.append("-lswiftCore") }
                if plan.files.keys.contains(where:{ $0.hasSuffix(".mm") || $0.hasSuffix(".cpp") }) { flags.append("-lc++") }
            }
            flags += inputs + libraries + [builtins.path,"-o",output]
        }
        if step.route != .lld { flags += inputs + ["-o", output] }
        return ["route":step.route.rawValue,"inputs":inputs,"sourceRoot":source.path,
                "output":output,"flags":flags,"overlay":overlay.path,"check":check]
    }
}

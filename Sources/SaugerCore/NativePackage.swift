import Foundation

/// Assemble only a project's selected assets and the libraries its executable loads.
struct NativePackage {
    let workspace: Workspace
    let folder: String
    let existing: Bool
    let name: String
    let plist: Data
    let frameworks: [String]
    private static let fm = FileManager.default

    static func validName(_ s: String) -> Bool {
        s.range(of:"^[A-Za-z][A-Za-z0-9_-]{0,79}$",options:.regularExpression) != nil &&
            s.rangeOfCharacter(from:.controlCharacters) == nil
    }

    static func read(_ file: URL, limit: Int = 64<<20) throws -> Data {
        let attributes = try fm.attributesOfItem(atPath:file.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.referenceCount] as? NSNumber)?.intValue ?? 1 == 1,
              let count = (attributes[.size] as? NSNumber)?.intValue, count <= limit else {
            throw Failure("拒绝链接、非普通文件或过大的输入")
        }
        let bytes = try Data(contentsOf:file)
        guard bytes.count == count else { throw Failure("读取时文件已改变") }
        return bytes
    }

    private static func metadata(_ data: Data) throws -> Object {
        guard let dict = try PropertyListSerialization.propertyList(from:data,format:nil) as? Object else {
            throw Failure("Info.plist 必须是字典")
        }
        func inspect(_ value: Any) throws {
            if let fields = value as? Object {
                for (key,item) in fields {
                    if key.range(of:"(?i)password|secret|api[_-]?key|authorization|access[_-]?token|private[_-]?key",
                                 options:.regularExpression) != nil {
                        throw Failure("Info.plist 疑似包含私密字段，已停止打包")
                    }
                    try inspect(item)
                }
            } else if let array = value as? [Any] { try array.forEach(inspect) }
            else if let text = value as? String, text.contains("$(") || text.contains("$" + "{") {
                throw Failure("请先展开 Info.plist 中的构建变量")
            }
        }
        try inspect(dict)
        return dict
    }

    init(workspace: Workspace, folder: String, existing: Bool) throws {
        self.workspace = workspace
        self.folder = folder
        self.existing = existing
        let file = try workspace.url((folder == "." ? "" : folder + "/") + "Info.plist")
        var info = Object()
        if Self.fm.fileExists(atPath:file.path) { info = try Self.metadata(Self.read(file,limit:256<<10)) }
        if !existing {
            let defaults: Object = [
                "CFBundleExecutable":"SaugerDemo", "CFBundleIdentifier":"local.sauger.demo",
                "CFBundleShortVersionString":"1.0", "CFBundleVersion":"1", "CFBundlePackageType":"APPL",
                "MinimumOSVersion":"17.0", "UIDeviceFamily":[1,2], "LSRequiresIPhoneOS":true,
                "CFBundleSupportedPlatforms":["iPhoneOS"], "UILaunchScreen":Object()
            ]
            info.merge(defaults) { old,_ in old }
            if info["CFBundleName"] == nil { info["CFBundleName"] = info["CFBundleExecutable"] }
            guard info["MinimumOSVersion"] as? String == "17.0" else { throw Failure("源码目标固定为 iOS 17.0") }
        }
        guard let executable = info["CFBundleExecutable"] as? String, Self.validName(executable),
              let id = info["CFBundleIdentifier"] as? String,
              id.range(of:"^[A-Za-z0-9-]+([.][A-Za-z0-9-]+)+$",options:.regularExpression) != nil,
              info["CFBundlePackageType"] as? String == "APPL",
              let version = info["CFBundleVersion"] as? String, !version.isEmpty,
              let short = info["CFBundleShortVersionString"] as? String, !short.isEmpty,
              (info["CFBundleSupportedPlatforms"] as? [String] ?? ["iPhoneOS"]) == ["iPhoneOS"],
              (info["DTPlatformName"] as? String ?? "iphoneos") == "iphoneos"
        else { throw Failure("缺少或无效的 iPhoneOS App Info.plist、可执行文件名、包标识或版本") }
        name = executable
        if let declared = info.removeValue(forKey:"SaugerFrameworks") {
            guard !existing, let values = declared as? [String], values.count <= 12,
                  values.allSatisfy(Self.validName) else { throw Failure("SaugerFrameworks 需要有效的框架名") }
            frameworks = values
        } else { frameworks = [] }
        plist = try PropertyListSerialization.data(fromPropertyList:info,format:.binary,options:0)
    }

    func url(_ relative: String) throws -> URL {
        try workspace.url(folder == "." ? relative : folder + "/" + relative)
    }

    func stageFrameworks(in root: URL) throws -> [String] {
        var paths = [String](), total = 0
        for framework in frameworks {
            let relative = framework + ".framework/" + framework
            let bytes = try Self.read(url("Frameworks/" + relative))
            total += bytes.count
            guard total <= 64<<20 else { throw Failure("框架超过 64 MiB") }
            let image = try NativeMachO(bytes,kind:.library)
            guard image.installName == "@rpath/" + relative else { throw Failure("框架安装名不匹配") }
            let dest = root.appendingPathComponent(relative)
            try Self.fm.createDirectory(at:dest.deletingLastPathComponent(),withIntermediateDirectories:true)
            try bytes.write(to:dest,options:.withoutOverwriting)
            paths.append(dest.path)
        }
        return paths
    }

    struct StagedFramework: Sendable {
        let folderName: String
        let executableName: String
        let bundleIdentifier: String
        let infoPlistData: Data
        let binaryData: Data
        let resources: [String: Data]
    }

    struct StagedDylib: Sendable {
        let fileName: String
        let binaryData: Data
    }

    struct StagedBundleContents: Sendable {
        let executableName: String
        let bundleIdentifier: String
        let infoPlistData: Data
        let mainBinaryData: Data
        let resources: [String: Data]
        let frameworks: [StagedFramework]
        let dylibs: [StagedDylib]
    }

    /// Collects and strictly validates all unsigned arm64 iPhoneOS bundle components
    /// (main executable, Info.plist, filtered resources, and closure of dynamic frameworks/dylibs)
    /// so `AppleBundleCodeSigner` can sign inside-out without touching files outside `Workspace`.
    func collectBundleContents(
        binary: URL?,
        bundleIdentifierOverride: String? = nil
    ) throws -> StagedBundleContents {
        let source = try binary ?? url(name)
        let main = try Self.read(source)
        let image = try NativeMachO(main, kind: .executable)

        var effectivePlistData = plist
        guard var infoDict = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
              var effectiveBundleID = infoDict["CFBundleIdentifier"] as? String else {
            throw Failure("Info.plist 缺少有效的 CFBundleIdentifier")
        }
        if let override = bundleIdentifierOverride?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty, override != effectiveBundleID {
            guard override.range(of: "^[A-Za-z0-9-]+([.][A-Za-z0-9-]+)+$", options: .regularExpression) != nil else {
                throw Failure("无效的 Bundle ID 覆盖值：\(override)")
            }
            infoDict["CFBundleIdentifier"] = override
            effectiveBundleID = override
            effectivePlistData = try PropertyListSerialization.data(fromPropertyList: infoDict, format: .binary, options: 0)
        }

        let allowed: Set<String> = ["png","jpg","jpeg","gif","webp","heic","icns","car","strings",
                                    "stringsdict","nib","ttf","otf","wav","mp3","mp4","pdf","svg"]
        var visited = 0
        func collectAssets(_ dir: String, _ targetPrefix: String, depth: Int = 0, into map: inout [String: Data]) throws {
            try NativeBuild.checkCancellation()
            guard depth < 16 else { throw Failure("资源目录过深") }
            let base = try dir.isEmpty ? workspace.url(folder) : url(dir)
            guard Self.fm.fileExists(atPath: base.path) else { return }
            for child in try Self.fm.contentsOfDirectory(atPath: base.path).sorted() {
                visited += 1
                guard visited <= 4096 else { throw Failure("资源目录超过 4096 项") }
                let key = child.lowercased()
                let ext = (key as NSString).pathExtension
                if key.hasPrefix(".") || ["info.plist","frameworks","headers","privateheaders","modules",
                    "_codesignature","sc_info","config","sdk","node_modules","nativetoolchain"].contains(key)
                    || ["sdk","framework","xcframework","xcodeproj","app"].contains(ext) { continue }
                if ["plugins","watch","appclips"].contains(key) { throw Failure("不支持含嵌套扩展的 App") }
                if key.range(of: "secret|credential|password|private[-_]?key|auth[-_]?token",
                             options: .regularExpression) != nil { continue }
                let relative = dir.isEmpty ? child : dir + "/" + child
                let file = try url(relative)
                let attrs = try Self.fm.attributesOfItem(atPath: file.path)
                if attrs[.type] as? FileAttributeType == .typeDirectory {
                    try collectAssets(relative, targetPrefix + child + "/", depth: depth + 1, into: &map)
                } else if allowed.contains(ext) {
                    let data = try Self.read(file)
                    guard !data.starts(with: [0xcf,0xfa,0xed,0xfe]), !data.starts(with: [0xca,0xfe,0xba,0xbe])
                    else { throw Failure("资源中包含未声明的二进制程序") }
                    map[targetPrefix + child] = data
                }
            }
        }

        var appResources = [String: Data]()
        try collectAssets(existing ? "" : "Resources", "", into: &appResources)

        var stagedFrameworks = [StagedFramework]()
        var stagedDylibs = [StagedDylib]()
        var pending = image.dependencies, seen = Set<String>()
        while let dependency = pending.popLast() {
            if !seen.insert(dependency).inserted { continue }
            guard seen.count <= 24, !dependency.contains("..") else { throw Failure("动态依赖越界或过多") }
            let key: String
            if dependency.hasPrefix("@rpath/"), image.frameworkPath {
                key = String(dependency.dropFirst(7))
            } else if dependency.hasPrefix("@executable_path/Frameworks/") {
                key = String(dependency.dropFirst("@executable_path/Frameworks/".count))
            } else { throw Failure("缺少 @executable_path/Frameworks 或不支持的动态依赖 \(dependency)") }
            let parts = key.components(separatedBy: "/")
            let isFramework = parts.count == 2 && Self.validName(parts[1]) && parts[0] == parts[1] + ".framework"
            guard isFramework || (parts.count == 1 && key.hasSuffix(".dylib") &&
                key.range(of: "^[A-Za-z][A-Za-z0-9_.-]+$", options: .regularExpression) != nil) else {
                throw Failure("无效的动态依赖 \(key)")
            }
            let relative = "Frameworks/" + key
            guard Self.fm.fileExists(atPath: try url(relative).path) else { throw Failure("缺少 \(relative)") }
            let bytes = try Self.read(url(relative))
            let library = try NativeMachO(bytes, kind: .library)
            guard library.installName == dependency, library.minimum <= image.minimum
            else { throw Failure("动态库安装名或最低系统版本不兼容 \(key)") }
            pending += library.dependencies

            if isFramework {
                let fwFolder = "Frameworks/" + parts[0]
                let meta = try Self.read(url(fwFolder + "/Info.plist"), limit: 256 << 10)
                let dict = try Self.metadata(meta)
                guard dict["CFBundleExecutable"] as? String == parts[1],
                      dict["CFBundlePackageType"] as? String == "FMWK" else {
                    throw Failure("框架 Info.plist 不匹配 \(key)")
                }
                let fwBundleID = (dict["CFBundleIdentifier"] as? String) ?? "local.sauger.framework.\(parts[1])"
                var fwRes = [String: Data]()
                try collectAssets(fwFolder, "", into: &fwRes)
                stagedFrameworks.append(StagedFramework(
                    folderName: parts[0],
                    executableName: parts[1],
                    bundleIdentifier: fwBundleID,
                    infoPlistData: meta,
                    binaryData: bytes,
                    resources: fwRes
                ))
            } else {
                stagedDylibs.append(StagedDylib(fileName: key, binaryData: bytes))
            }
        }

        return StagedBundleContents(
            executableName: name,
            bundleIdentifier: effectiveBundleID,
            infoPlistData: effectivePlistData,
            mainBinaryData: main,
            resources: appResources,
            frameworks: stagedFrameworks.sorted { $0.folderName < $1.folderName },
            dylibs: stagedDylibs.sorted { $0.fileName < $1.fileName }
        )
    }

    func export(
        binary: URL?,
        directory: URL,
        embeddedProvisioningProfile: Data? = nil,
        log: (String)->Void
    ) throws -> URL {
        let source = try binary ?? url(name)
        let main = try Self.read(source)
        let image = try NativeMachO(main,kind:.executable)
        let root = "Payload/\(name).app/"
        let destination = directory.appendingPathComponent(name + ".ipa")
        var zip = try NativeZip(destination)
        try zip.add(root + "Info.plist",plist)
        try zip.add(root + name,main,executable:true)
        if let embeddedProvisioningProfile, !embeddedProvisioningProfile.isEmpty {
            try zip.add(root + "embedded.mobileprovision", embeddedProvisioningProfile)
            log("Payload · embedded.mobileprovision · \(embeddedProvisioningProfile.count) bytes（仅嵌入已核验描述文件，未在 iOS 本机写入伪造 Mach-O 签名）")
        }
        log("Payload · \(name).app · arm64 iPhoneOS · Info.plist · \(name) 0755")
        var resources = 0, visited = 0
        let allowed: Set<String> = ["png","jpg","jpeg","gif","webp","heic","icns","car","strings",
                                    "stringsdict","nib","ttf","otf","wav","mp3","mp4","pdf","svg"]
        func assets(_ dir: String, _ target: String, depth: Int = 0) throws {
            try NativeBuild.checkCancellation()
            guard depth < 16 else { throw Failure("资源目录过深") }
            let base = try dir.isEmpty ? workspace.url(folder) : url(dir)
            guard Self.fm.fileExists(atPath:base.path) else { return }
            for child in try Self.fm.contentsOfDirectory(atPath:base.path).sorted() {
                visited += 1
                guard visited <= 4096 else { throw Failure("资源目录超过 4096 项") }
                let key = child.lowercased()
                let ext = (key as NSString).pathExtension
                if key.hasPrefix(".") || ["info.plist","frameworks","headers","privateheaders","modules",
                    "_codesignature","sc_info","config","sdk","node_modules","nativetoolchain"].contains(key)
                    || ["sdk","framework","xcframework","xcodeproj","app"].contains(ext) { continue }
                if ["plugins","watch","appclips"].contains(key) { throw Failure("不支持含嵌套扩展的 App") }
                if key.range(of:"secret|credential|password|private[-_]?key|auth[-_]?token",
                             options:.regularExpression) != nil { continue }
                let relative = dir.isEmpty ? child : dir + "/" + child
                let file = try url(relative)
                let attrs = try Self.fm.attributesOfItem(atPath:file.path)
                if attrs[.type] as? FileAttributeType == .typeDirectory {
                    try assets(relative,target + child + "/",depth:depth+1)
                } else if allowed.contains(ext) {
                    let data = try Self.read(file)
                    guard !data.starts(with:[0xcf,0xfa,0xed,0xfe]), !data.starts(with:[0xca,0xfe,0xba,0xbe])
                    else { throw Failure("资源中包含未声明的二进制程序") }
                    try zip.add(root + target + child,data)
                    resources += 1
                }
            }
        }
        try assets(existing ? "" : "Resources","")
        var pending = image.dependencies, seen = Set<String>()
        while let dependency = pending.popLast() {
            if !seen.insert(dependency).inserted { continue }
            guard seen.count <= 24, !dependency.contains("..") else { throw Failure("动态依赖越界或过多") }
            let key: String
            if dependency.hasPrefix("@rpath/"), image.frameworkPath {
                key = String(dependency.dropFirst(7))
            } else if dependency.hasPrefix("@executable_path/Frameworks/") {
                key = String(dependency.dropFirst("@executable_path/Frameworks/".count))
            } else { throw Failure("缺少 @executable_path/Frameworks 或不支持的动态依赖 \(dependency)") }
            let parts = key.components(separatedBy:"/")
            let framework = parts.count == 2 && Self.validName(parts[1]) && parts[0] == parts[1] + ".framework"
            guard framework || (parts.count == 1 && key.hasSuffix(".dylib") &&
                key.range(of:"^[A-Za-z][A-Za-z0-9_.-]+$",options:.regularExpression) != nil) else {
                throw Failure("无效的动态依赖 \(key)")
            }
            let relative = "Frameworks/" + key
            guard Self.fm.fileExists(atPath:try url(relative).path) else { throw Failure("缺少 \(relative)") }
            let bytes = try Self.read(url(relative))
            let library = try NativeMachO(bytes,kind:.library)
            guard library.installName == dependency, library.minimum <= image.minimum
            else { throw Failure("动态库安装名或最低系统版本不兼容 \(key)") }
            pending += library.dependencies
            try zip.add(root + relative,bytes,executable:true)
            if framework {
                let folder = "Frameworks/" + parts[0]
                let meta = try Self.read(url(folder + "/Info.plist"),limit:256<<10)
                let dict = try Self.metadata(meta)
                guard dict["CFBundleExecutable"] as? String == parts[1], dict["CFBundlePackageType"] as? String == "FMWK"
                else { throw Failure("框架 Info.plist 不匹配 \(key)") }
                try zip.add(root + folder + "/Info.plist",meta)
                try assets(folder,folder + "/")
            }
            log("Frameworks · \(key) 0755")
        }
        let count = try zip.finish()
        log("NativeZip · ZIP32 store · \(count) 项 · 资源 \(resources) · 动态库 \(seen.count) · 目录与 CRC32 通过")
        return destination
    }
}

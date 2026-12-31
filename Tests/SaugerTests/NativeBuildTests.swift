import Foundation
import XCTest
@testable import SaugerCore

final class NativeBuildTests: XCTestCase {
    private func project() throws -> Workspace {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        addTeardownBlock { try? FileManager.default.removeItem(at:root) }
        return try Workspace(root)
    }
    private func write(_ ws: Workspace, _ path: String, _ text: String) throws {
        let file = try ws.url(path)
        try FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
        try Data(text.utf8).write(to:file)
    }

    func testPlanRoutesAndDefaults() async throws {
        let ws = try project()
        for name in ["App.swift","View.swift","file.mm","a.c","lib.cpp","objc.m","lib.h",
                     "Resources/Ignored.swift","Config/Hidden.c"] {
            try write(ws,name,"// \(name)")
        }
        let plan = try NativePlan(ws,path:".",action:.link,sdk:nil)
        XCTAssertEqual(plan.jobs.map(\.route),[.swift,.clang,.clang,.clang,.clang,.lld])
        XCTAssertEqual(plan.jobs.first?.inputs,["App.swift","View.swift"])
        XCTAssertEqual(plan.jobs.last?.inputs.count,5)
        XCTAssertTrue(plan.sdk)
        XCTAssertEqual(plan.files.count,7)
        XCTAssertThrowsError(try NativePlan(ws,path:"App.swift",action:.typecheck,sdk:"none"))
        let clang = try NativePlan(ws,path:"a.c",action:.typecheck,sdk:nil)
        XCTAssertEqual(clang.jobs.count,1)
        XCTAssertFalse(clang.sdk)
        let output = try await NativeBuild.run(["action":"plan","path":"."],workspace:ws)
        XCTAssertTrue(output.contains("仅计划"))
        XCTAssertTrue(output.contains("ld64.lld"))
        XCTAssertFalse(output.contains("artifact="))
        XCTAssertFalse(output.contains(ws.root.path))
        XCTAssertTrue(CommandState.help.contains("native_build"))
        XCTAssertTrue(Entry.unsuccessfulResult("native_build","exit_code=1 elapsed_ms=4"))
    }

    func testIsolationAndLimits() throws {
        let ws = try project()
        for path in ["../a.c","/tmp/a.c",".env/test.c",".ssh/test.c",".git/a.swift"] {
            XCTAssertThrowsError(try NativePlan(ws,path:path,action:.compile,sdk:nil))
        }
        for index in 0..<9 { try write(ws,"\(index).c","int x;") }
        XCTAssertThrowsError(try NativePlan(ws,path:".",action:.compile,sdk:nil))
        XCTAssertThrowsError(try Tools.validate(["action":"compile","flags":"-load unsafe"],against:NativeBuild.spec))
        let env = NativeEnvironment(tools:ws.root.appendingPathComponent("tools"),
            sdk:ws.root.appendingPathComponent("SDK"),scratch:ws.root.appendingPathComponent("tmp"))
        let log = NativeBuild.redact("\(env.scratch.path) \(env.sdk.path) token=abcdef Bearer abc",environment:env)
        XCTAssertFalse(log.contains(ws.root.path))
        XCTAssertFalse(log.contains("abc"))
        #if !os(Windows)
        try FileManager.default.createSymbolicLink(at:ws.root.appendingPathComponent("link.c"),withDestinationURL:ws.url("1.c"))
        XCTAssertThrowsError(try NativePlan(ws,path:"link.c",action:.compile,sdk:nil))
        #endif
    }

    func testToolPermissionsAndUnavailableCompiler() async throws {
        let ws = try project()
        try write(ws,"main.c","int main(void){return 0;}")
        let args: Object = ["action":"link","path":"main.c"]
        XCTAssertFalse(Tools.specs(customPatch:false,shellEnabled:false).contains { $0["name"] as? String == "native_build" })
        XCTAssertTrue(Tools.specs(customPatch:false).contains { $0["name"] as? String == "native_build" })
        for variant in 0..<4 {
            let tools = LocalTools(workspace:ws,shell:Shell(root:ws.root,enabled:variant != 0),
                review:{ _ in nil },emit:{ _ in },fullAccess:{ variant != 1 },readOnly:variant == 2,isolated:variant == 3)
            do { _ = try await tools.run("native_build",args); XCTFail("unexpected permission") }
            catch { XCTAssertFalse(error.localizedDescription.isEmpty) }
        }
        #if !SAUGER_NYXIAN
        let result = try await NativeBuild.run(args,workspace:ws)
        XCTAssertTrue(result.contains("未链接内置原生编译器") && result.contains("-Nyxian"))
        XCTAssertTrue(result.hasPrefix("exit_code=1"))
        XCTAssertFalse(result.contains("artifact="))
        #endif
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await NativeBuild.run(args,workspace:ws)
        }
        do { _ = try await cancelled.value; XCTFail() } catch is CancellationError {}
    }

    func testRejectInvalidIPAAndSensitiveMetadata() async throws {
        let ws = try project()
        try write(ws,"Bad.app/Bad","not a Mach-O")
        let info = ["CFBundleExecutable":"Bad","CFBundleIdentifier":"local.sauger.test",
                    "CFBundleShortVersionString":"1.0","CFBundleVersion":"1","CFBundlePackageType":"APPL"]
        try PropertyListSerialization.data(fromPropertyList:info,format:.xml,options:0).write(to:ws.url("Bad.app/Info.plist"))
        let output = try await NativeBuild.run(["action":"package","path":"Bad.app"],workspace:ws)
        XCTAssertTrue(output.contains("arm64 Mach-O"),output)
        XCTAssertFalse(output.contains("artifact="))
        for (key,value) in [("CFBundleExecutable","../escape"),("API_KEY","private")] {
            var bad = info
            bad[key] = value
            try PropertyListSerialization.data(fromPropertyList:bad,format:.binary,options:0).write(to:ws.url("Bad.app/Info.plist"))
            XCTAssertThrowsError(try NativePackage(workspace:ws,folder:"Bad.app",existing:true))
        }
        XCTAssertEqual(try ws.list("."),["Bad.app/"])
    }

    func testZIPAndChecksum() throws {
        let ws = try project()
        let file = try ws.url("test.ipa")
        var zip = try NativeZip(file)
        let data = Data("abc".utf8)
        try zip.add("Payload/A.app/A",data,executable:true)
        XCTAssertThrowsError(try zip.add("Payload/A.app/a",data))
        XCTAssertThrowsError(try zip.add("Payload/../key",data))
        XCTAssertEqual(try zip.finish(),1)
        let bytes = try Data(contentsOf:file)
        XCTAssertEqual(Array(bytes.prefix(4)),[0x50,0x4b,3,4])
        XCTAssertEqual(Array(bytes[14..<18]),[0xc2,0x41,0x24,0x35])
        XCTAssertEqual(NativeZip.digest(data),"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    func testCompilerArgumentsAndSDKCompatibility() throws {
        let ws = try project()
        try write(ws,"src/App.swift","import SwiftUI\n@main struct Demo: App {}")
        try write(ws,"src/lib.mm","int value(){ return 1; }")
        let env = NativeEnvironment(tools:try ws.url("support"),sdk:try ws.url("iPhoneOS.sdk"),
                                    scratch:try ws.url("scratch"))
        let plan = try NativePlan(ws,path:"src",action:.link,sdk:"iphoneos")
        let jobs = plan.jobs.map { env.request($0,plan:plan,check:false,libraries:[]) }
        let flags = try jobs.map { try XCTUnwrap($0["flags"] as? [String]) }
        for i in 0...1 {
            let inputs = try XCTUnwrap(jobs[i]["inputs"] as? [String])
            let output = try XCTUnwrap(jobs[i]["output"] as? String)
            XCTAssertEqual(Array(flags[i].suffix(inputs.count + 2)), inputs + ["-o",output])
            XCTAssertTrue(inputs.allSatisfy { $0.hasPrefix(env.source.path + "/") })
        }
        XCTAssertTrue(flags[0].contains("-parse-as-library"))
        XCTAssertTrue(flags[0].contains("-vfsoverlay"))
        XCTAssertTrue(flags[1].contains("-ivfsoverlay"))
        XCTAssertTrue(flags[1].contains("-fobjc-arc"))
        XCTAssertTrue(flags[1].contains("-std=c++17"))
        XCTAssertTrue(flags[2].contains("-no_adhoc_codesign"))
        XCTAssertTrue(flags[2].contains("-lswiftCore"))
        XCTAssertTrue(flags[2].contains("-lc++"))
        XCTAssertTrue(flags[2].contains(env.builtins.path))
        XCTAssertTrue(env.swiftIssue?.contains("SDKSettings.json") == true)
        try write(ws,"iPhoneOS.sdk/SDKSettings.json",#"{"CanonicalName":"iphoneos27.3","Version":"27.3"}"#)
        let file = "iPhoneOS.sdk/usr/lib/swift/Swift.swiftmodule/arm64e-apple-ios.swiftinterface"
        try write(ws,file,"// swift-compiler-version: Apple Swift version 6.4.4")
        XCTAssertTrue(env.swiftIssue?.contains("不兼容") == true)
        try write(ws,file,"// swift-compiler-version: Apple Swift version 6.3.3")
        XCTAssertNil(env.swiftIssue)
    }

    #if os(Linux)
    // Run on the machine containing the SDK. Do not transfer the SDK to the fixtures.
    func testLocalSDKDiscovery() throws {
        let inputs = ProcessInfo.processInfo.environment
        guard let sdkPath = inputs["SAUGER_TEST_IPHONEOS_SDK"],
              let resources = inputs["SAUGER_TEST_NATIVE_TOOLS"] else {
            throw XCTSkip("Requires a local, authorized iPhoneOS 26.5 SDK and NativeToolchain")
        }
        let ws = try project()
        try write(ws,"App.swift","import SwiftUI\n@main struct HelloSauger: App {}")
        let sdk = URL(fileURLWithPath:sdkPath).resolvingSymlinksInPath()
        let env = NativeEnvironment(tools:URL(fileURLWithPath:resources),sdk:sdk,scratch:try ws.url("temp"))
        XCTAssertEqual(env.sdkVersion,"26.5")
        XCTAssertEqual(env.swiftInterface,"Swift version 6.3.2")
        XCTAssertNil(env.swiftIssue)
        let plan = try NativePlan(ws,path:"App.swift",action:.package,sdk:nil)
        XCTAssertTrue(plan.sdk)
        try env.stage(plan)
        let jobs = plan.jobs.map { env.request($0,plan:plan,check:false,libraries:[]) }
        let swift = try XCTUnwrap(jobs.first?["flags"] as? [String])
        let link = try XCTUnwrap(jobs.last?["flags"] as? [String])
        XCTAssertTrue(swift.contains(sdk.path))
        XCTAssertTrue(link.contains(sdk.path))
        XCTAssertTrue(link.contains("26.5"))
        print("NativeEnvironment: \(env.sdkVersion ?? "?") \(env.swiftInterface ?? "?") · VFS and SDK paths checked")
    }
    #endif

    // Set by xtool/test_native.py. These are real, locally linked arm64 binaries.
    func testRealDeviceImages() async throws {
        guard let fixture = ProcessInfo.processInfo.environment["SAUGER_NATIVE_FIXTURE"] else {
            throw XCTSkip("Use xtool/test_native.py for real arm64 fixtures")
        }
        let ws = try Workspace(URL(fileURLWithPath:fixture))
        for file in try ws.list("Objects") {
            _ = try NativeMachO(Data(contentsOf:ws.url(file)),kind:.object)
        }
        let tools = LocalTools(workspace:ws,shell:Shell(root:ws.root),review:{ _ in "yes" },emit:{ _ in })
        for path in ["Demo.app","WithKit.app"] {
            let args: Object = ["action":"package","path":path]
            let output = try await tools.run("native_build",args) as? String ?? ""
            print(output)
            XCTAssertTrue(output.hasPrefix("exit_code=0"),output)
            let artifact = try XCTUnwrap(output.split(separator:"\n").first(where: { $0.hasPrefix("artifact=") }))
            let key = String(artifact.dropFirst("artifact=".count).prefix { $0 != " " })
            let bytes = try Data(contentsOf:ws.url(key))
            XCTAssertTrue(output.contains("SHA256=" + NativeZip.digest(bytes)))
            XCTAssertFalse(output.contains(fixture))
        }
        let bundle = try NativePackage(workspace:ws,folder:"Source",existing:false)
        let direct = try bundle.export(binary:ws.url("Demo.app/Demo"),directory:ws.root,log:{ print($0) })
        XCTAssertEqual(direct.lastPathComponent,"HelloSauger.ipa")
        var bytes = try Data(contentsOf:ws.url("Demo.app/Demo"))
        bytes[4] = 7
        XCTAssertThrowsError(try NativeMachO(bytes,kind:.executable))
        for path in ["Missing.app","Simulator.app","Signed.app","Escaped.app"] {
            let output = try await NativeBuild.run(["action":"package","path":path],workspace:ws)
            XCTAssertTrue(output.hasPrefix("exit_code=1"),output)
            XCTAssertFalse(output.contains("artifact="))
        }
    }
}

import XCTest
import Foundation
@testable import SaugerCore

final class DependencyTests: XCTestCase {
    typealias Req = DependencyRequirement

    func testStableRanges() throws {
        XCTAssertTrue(try Req.npm("@team/util@^0.2.1").accepts("0.2.9"))
        XCTAssertFalse(try Req.npm("@team/util@^0.2.1").accepts("0.3.0"))
        XCTAssertTrue(try Req.npm("pkg@~1.4.2 || 3.x").accepts("3.8.2"))
        XCTAssertFalse(try Req.npm("pkg@^1.2.0").accepts("2.0.0"))
        XCTAssertTrue(try Req.npm("pkg@1.2 - 2.3").accepts("2.3.9"))
        XCTAssertFalse(try Req.npm("pkg@>=1.2 <2").accepts("2.0.0"))
        XCTAssertTrue(try XCTUnwrap(Req.pip("Date_Util (>=2.7,!=2.8.*,<3)")).accepts("2.9.0.post0"))
        XCTAssertFalse(try XCTUnwrap(Req.pip("foo~=1.3.1")).accepts("1.4.0"))
        XCTAssertFalse(try XCTUnwrap(Req.pip("foo!=1.2.*")).accepts("1.2.1"))
        XCTAssertNil(try Req.pip("typing_extensions; python_version < '3.10'"))
        XCTAssertNil(try Req.pip("optional; extra == \"dev\""))
        XCTAssertNotNil(try Req.pip("six>=1.5; python_version >= '3.8' and sys_platform != 'win32'"))
        for bad in ["pkg@git+ssh://host/x","a@../b","a@2 ||","a@1 |||2","pkg@npm:other"] {
            XCTAssertThrowsError(try Req.npm(bad))
        }
        XCTAssertThrowsError(try Req.pip("unsafe @ https://example.org"))
        XCTAssertEqual(try Req.pip("extra[security,foo]==1")?.extras,["security","foo"])
        XCTAssertThrowsError(try Req.pip("extra[security,]"))
        XCTAssertEqual(try Req.pip("opt>=1; extra == 'security'",active:["security"])?.name,"opt")
        XCTAssertThrowsError(try Req.pip("demo; bad == 'xx'"))
    }

    func testManifestPathsAndAtomicFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        try FileManager.default.createDirectory(at:root.appendingPathComponent("app"),withIntermediateDirectories:true)
        let ws = try Workspace(root)
        try Data(#"{"dependencies":{"alpha":"^1"},"devDependencies":{"test-tool":"~2.0"}}"#.utf8)
            .write(to:ws.url("app/package.json"))
        let deps = try DependencyResolver.manifest("npm",args:[],workspace:ws,folder:"app")
        XCTAssertEqual(deps.map(\.name),["alpha"])
        XCTAssertEqual(try DependencyResolver.manifest("npm",args:["--include=dev"],workspace:ws,folder:"app").count,2)
        try Data("six>=1,<2  # comment\r\n--invalid\r\n".utf8).write(to:ws.url("app/requirements.txt"))
        try Data("[]".utf8).write(to:ws.url(Packages.lockName))
        do {
            _ = try await Packages.command("pip",args:["install","-r","requirements.txt"],workspace:ws,folder:"app")
            XCTFail("Unsupported option must fail")
        } catch {}
        XCTAssertEqual(try ws.read(Packages.lockName),"[]")
        XCTAssertThrowsError(try DependencyResolver.manifest("pip",args:["-r","../file"],workspace:ws,folder:"app"))
        try Data("-r nested.txt\nfoo>=1  # comment".utf8).write(to:ws.url("app/requirements.txt"))
        try Data("-r requirements.txt\nbar==1.2".utf8).write(to:ws.url("app/nested.txt"))
        let nested = try DependencyResolver.manifest("pip",args:["-r","requirements.txt"],workspace:ws,folder:"app")
        XCTAssertEqual(nested.map(\.name),["bar","foo"])
    }

    func testMandatoryPeersAndLateExtras() async throws {
        let manifest: Object = ["peerDependencies":["react":"^18","unused":"^2"],
                                "peerDependenciesMeta":["unused":["optional":true]]]
        XCTAssertEqual(try DependencyResolver.npmDependencies(manifest),["react@^18"])
        let declarations: [(String,[String])] = [("alpha",["shared; extra == 'pdf'"]),("beta",["alpha[pdf]"]),("shared",[])]
        let lock = declarations.map {
            Packages.Record(kind:"pip",name:$0.0,version:"1.0",digest:"fixture",archive:Data(),dependencies:$0.1)
        }
        let resolver = DependencyResolver(kind:"pip",pinned:lock) { _,_,_ in
            XCTFail("Unexpected network")
            throw Failure("unexpected network")
        }
        let graph = try await resolver.solve(DependencyResolver.requirements("pip",["alpha","beta"]))
        XCTAssertEqual(graph["alpha"]?.extras,["pdf"])
        XCTAssertEqual(graph["shared"]?.version,"1.0")
    }

    func testBacktrackingAndCycles() async throws {
        let resolver = DependencyResolver(kind:"npm",pinned:[]) { url,_,catalog in
            let components = url.pathComponents
            let name = components[1]
            if catalog {
                let data: Object = ["versions":["1.0.0":Object(),"2.0.0":Object()]]
                return try JSONSerialization.data(withJSONObject:data)
            }
            let version = components[2]
            let dependencies: [String:String]
            switch name {
            case "alpha": dependencies = ["shared":version]
            case "beta": dependencies = ["shared":"^1.0.0"]
            default: dependencies = ["alpha":"*"]
            }
            let dist = ["tarball":"https://registry.npmjs.org/\(name)/-/package.tgz","integrity":"sha512-abc"]
            let data: Object = ["name":name,"version":version,"dependencies":dependencies,"dist":dist]
            return try JSONSerialization.data(withJSONObject:data)
        }
        let solution = try await resolver.solve([Req.npm("alpha"),Req.npm("beta@1.0.0")])
        XCTAssertEqual(solution["shared"]?.version,"1.0.0")
        XCTAssertEqual(solution["alpha"]?.version,"1.0.0")
        do {
            _ = try await resolver.solve([Req.npm("alpha@2.0.0"),Req.npm("beta@1.0.0")])
            XCTFail("Incompatible ranges")
        } catch { XCTAssertTrue(error.localizedDescription.contains("shared")) }
    }

    func testLockedGraphAndUninstall() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let ws = try Workspace(root)
        let entries = [
            Packages.Record(kind:"npm",name:"alpha",version:"1.0.0",digest:"fixture",archive:Data(),dependencies:["beta@^1"],direct:true),
            Packages.Record(kind:"npm",name:"beta",version:"1.3.0",digest:"fixture",archive:Data(),dependencies:[],direct:false)]
        let resolver = DependencyResolver(kind:"npm",pinned:entries) { _,_,_ in
            XCTFail("A complete lock should not access the network")
            throw Failure("unexpected network")
        }
        let graph = try await resolver.solve([Req.npm("alpha")])
        XCTAssertEqual(graph.count,2)
        try JSONEncoder().encode(entries).write(to:ws.url(Packages.lockName))
        do {
            _ = try await Packages.command("npm",args:["remove","beta"],workspace:ws,folder:".")
            XCTFail("Removing a required dependency must fail")
        } catch { XCTAssertTrue(error.localizedDescription.contains("alpha")) }
        _ = try await Packages.command("npm",args:["remove","alpha"],workspace:ws,folder:".")
        XCTAssertEqual(try ws.read(Packages.lockName),"[]")
    }

    func testPublicRegistries() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SAUGER_PACKAGE_LIVE"] == "1")
        for (kind,root,child) in [("npm","is-odd@3.0.1","is-number"),("pip","python-dateutil==2.9.0.post0","six")] {
            let resolver = DependencyResolver(kind:kind,pinned:[])
            let graph = try await resolver.solve(DependencyResolver.requirements(kind,[root]))
            XCTAssertNotNil(graph[child])
            #if SAUGER_WASI
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at:directory) }
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
            let workspace = try Workspace(directory)
            let result = try await Packages.command(kind,args:["install",root],workspace:workspace,folder:".")
            XCTAssertTrue(result.text.contains(child))
            var files = [String:String]()
            try Packages.inject(language:kind == "npm" ? "node" : "python",workspace:workspace,folder:".",files:&files)
            XCTAssertTrue(files.keys.contains(where: { $0.contains(child) }))
            #endif
        }
    }
}

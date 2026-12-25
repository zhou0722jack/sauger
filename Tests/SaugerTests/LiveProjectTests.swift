import XCTest
@testable import SaugerCore

final class LiveProjectTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at:root)
    }

    func testLiveRootIsNotInheritedFromRequestOrFullAccess() async throws {
        let ws = try Workspace(root)
        let request = ProgramRequest(language:"python",entry:"main.py",sources:[],files:[:],args:[],stdin:"",liveRoot:root.path)
        let full = ProgramIO(confirm:{ _ in true })
        let snapshot = try await request.authorized(for:full,workspace:ws,folder:".")
        XCTAssertNil(snapshot.liveRoot)
        XCTAssertTrue(snapshot.writable)
        let approved = ProgramIO(liveRoot:root)
        let live = try await request.authorized(for:approved,workspace:ws,folder:".")
        XCTAssertEqual(live.liveRoot,ws.root.path)
        XCTAssertFalse(live.writable)
        do {
            _ = try await request.authorized(for:approved,workspace:ws,folder:"other")
            XCTFail("authorized a different directory")
        } catch {}
        do {
            let unrelated = ProgramIO(liveRoot:root.deletingLastPathComponent())
            _ = try await request.authorized(for:unrelated,workspace:ws,folder:".")
            XCTFail("authorized a different project")
        } catch {}
    }

    #if SAUGER_WASI
    func testLiveBinaryWhileWaitingAndAfterFailure() async throws {
        let ws = try Workspace(root)
        let code = """
        open('data.bin','wb').write(bytes([255,0,66]))
        input("written")
        assert open('signal.txt').read() == 'updated'
        print("observed")
        raise ValueError("intentional")
        """
        try code.write(to:ws.url("main.py"),atomically:true,encoding:.utf8)
        let shell = Shell(root:root)
        var result = try await shell.start("run main.py",cwd:root,wait:20000,liveRoot:root)
        while let id = result.sessionID, !result.waiting {
            result = try await shell.poll(id,chars:"",wait:10000)
        }
        XCTAssertTrue(result.waiting,result.text)
        let bytes = Data([255,0,66])
        XCTAssertEqual(try Data(contentsOf:ws.url("data.bin")),bytes)
        try "updated".write(to:ws.url("signal.txt"),atomically:true,encoding:.utf8)
        var output = result.output
        var chars = "go\n"
        while let id = result.sessionID {
            result = try await shell.poll(id,chars:chars,wait:10000)
            chars = ""
            output += result.output
        }
        XCTAssertNotEqual(result.exitCode,0)
        XCTAssertTrue(output.contains("observed"),output)
        XCTAssertEqual(try Data(contentsOf:ws.url("data.bin")),bytes)
        await shell.stopAll()
    }
    #endif
}

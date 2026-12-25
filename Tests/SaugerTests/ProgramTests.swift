import XCTest
@testable import SaugerCore

final class ProgramTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root.appendingPathComponent("src"),withIntermediateDirectories:true)
        for (name,text) in ["src/demo.py":"from helper import inc\nprint(inc(int(input())))",
                            "src/helper.py":"def inc(x): return x+1", "src/.env":"secret", "secret.txt":"outside",
                            "demo.js":"console.log(6*7)", "src/main.c":"int main(void) {return 3;}", "src/more.c":"int f(void){return 2;}"] {
            try text.write(to:root.appendingPathComponent(name),atomically:true,encoding:.utf8)
        }
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at:root) }

    func testSnapshotAndArguments() throws {
        let state = CommandState(workspace:try Workspace(root),folder:"src",author:GitAuthor())
        let req = try ProgramRequest.prepare("run",args:["demo.py","hello world"],state:state,input:"41\n")
        XCTAssertEqual(req.files.keys.sorted(),["demo.py","helper.py","main.c","more.c"])
        XCTAssertEqual(req.entry,"demo.py")
        let multi = try ProgramRequest.prepare("run",args:["main.c","more.c","--","foo"],state:state,input:nil)
        XCTAssertEqual(multi.sources,["more.c"])
        XCTAssertEqual(multi.args,["foo"])
        XCTAssertEqual(req.args,["hello world"])
        XCTAssertEqual(req.stdin,"41\n")
        XCTAssertEqual(try ProgramRequest.prepare("python3",args:["-m","unittest","discover"],state:state,input:nil).language,"unittest")
        XCTAssertThrowsError(try ProgramRequest.prepare("run",args:["../demo.js"],state:state,input:nil))
        XCTAssertThrowsError(try ProgramRequest.prepare("run",args:[".env"],state:state,input:nil))
        XCTAssertThrowsError(try ProgramRequest.prepare("run",args:["main.c","-o","binary"],state:state,input:nil))
        XCTAssertThrowsError(try ProgramRequest.prepare("run",args:["absent.js"],state:state,input:nil))
    }

    func testProgramWritebackKeepsUserChangesAndRejectsExternalPaths() throws {
        let project = try Workspace(root)
        let originals = try ProgramRequest.snapshot(project)
        let patch = try ProgramDelta(files:originals,changes:["src/demo.py":"generated","notes/out.txt":"ok"],
                                     workspace:project,folder:".")
        try "user".write(to:project.url("src/demo.py"),atomically:true,encoding:.utf8)
        XCTAssertThrowsError(try project.commit(patch.edits))
        XCTAssertEqual(try project.read("src/demo.py"),"user")
        XCTAssertThrowsError(try project.read("notes/out.txt"))
        for path in ["../outside",".git/config",".env","a/.hidden","/absolute","src/demo.py"] {
            XCTAssertThrowsError(try ProgramDelta(files:[:],changes:[path:"bad"],workspace:project,folder:"."))
        }
    }

    #if SAUGER_WASI
    func testLiveInputAndReviewedWriteback() async throws {
        let ws = try Workspace(root)
        let code = "name = input('Name? ')\nwith open('out.txt', 'w') as f: f.write(name)\nprint('ready')\n"
        try code.write(to:ws.url("main.py"),atomically:true,encoding:.utf8)
        let shell = Shell(root:root)
        for approve in [false,true] {
            var result = try await shell.start("run main.py",cwd:root,wait:20000) { detail in
                detail.contains("out.txt") && approve
            }
            while result.sessionID != nil && !result.waiting {
                result = try await shell.poll(XCTUnwrap(result.sessionID),chars:"",wait:10000)
            }
            XCTAssertTrue(result.waiting,result.text)
            XCTAssertTrue(result.output.contains("Name?"),result.text)
            result = try await shell.poll(XCTUnwrap(result.sessionID),chars:"Sauger\n",wait:10000)
            while let id = result.sessionID { result = try await shell.poll(id,chars:"",wait:10000) }
            XCTAssertEqual(result.exitCode,approve ? 0 : 1,result.text)
            if approve { XCTAssertEqual(try ws.read("out.txt"),"Sauger") }
            else { XCTAssertThrowsError(try ws.read("out.txt")) }
        }
        await shell.stopAll()
    }

    private func execute(_ cmd: String, shell: Shell) async throws -> ShellResult {
        var reply = try await shell.start(cmd,cwd:root,wait:10000)
        while let id = reply.sessionID { reply = try await shell.poll(id,chars:"",wait:30000) }
        return reply
    }

    func testNativeBridge() async throws {
        let shell = Shell(root:root)
        let js = try await execute("run demo.js | grep 42",shell:shell)
        XCTAssertEqual(js.exitCode,0,js.text)
        XCTAssertTrue(js.output.contains("42"))
        let py = try await execute("cd src && echo 41 | python demo.py",shell:shell)
        XCTAssertEqual(py.exitCode,0,py.text)
        XCTAssertEqual(py.output,"42\n")
        let failure = try await execute("js -e 'throw Error(\"bad\")'",shell:shell)
        XCTAssertNotEqual(failure.exitCode,0)
        XCTAssertTrue(failure.output.contains("bad"))
        let c = try await execute("run src/main.c",shell:shell)
        XCTAssertEqual(c.exitCode,3,c.text)
        let wait = try await shell.start("js -e 'while(true){}'",cwd:root,wait:100)
        let stopped = try await shell.poll(XCTUnwrap(wait.sessionID),chars:"\u{3}",wait:1000)
        XCTAssertEqual(stopped.exitCode,130)
        await shell.stopAll()
    }
    #endif
}

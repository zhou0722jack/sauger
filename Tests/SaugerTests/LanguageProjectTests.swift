import XCTest
@testable import SaugerCore

final class LanguageProjectTests: XCTestCase {
    func testManifestsAndGuestArguments() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at:root) }
        try fm.createDirectory(at:root.appendingPathComponent("demo/src"),withIntermediateDirectories:true)
        for file in ["go.mod","main.go","Cargo.toml","src/main.rs","Package.swift",".env"] {
            try "text".write(to:root.appendingPathComponent("demo/"+file),atomically:true,encoding:.utf8)
        }
        let workspace = try Workspace(root)
        let state = CommandState(workspace:workspace,folder:"demo",author:GitAuthor())
        for (cmd, args, entry, language) in [
            ("go",["run","."],"go.mod","go"),
            ("go",["run","./cmd/tool","--","hello"],"go.mod","go"),
            ("swift",["run","Tool","--","42"],"Package.swift","swift"),
            ("cargo",["run","--bin","demo","--","42"],"Cargo.toml","rust")
        ] {
            let req = try ProgramRequest.prepare(cmd,args:args,state:state,input:"stdin")
            XCTAssertEqual(req.entry,entry)
            XCTAssertEqual(req.language,language)
            XCTAssertEqual(req.args,Array(args.dropFirst()))
            XCTAssertEqual(req.stdin,"stdin")
            XCTAssertFalse(req.files.keys.contains(".env"))
            XCTAssertNotNil(req.files["src/main.rs"])
            XCTAssertEqual(try ProgramRequest.prepare("run",args:[entry],state:state,input:nil).entry,entry)
        }
        XCTAssertThrowsError(try ProgramRequest.prepare("run",args:["../Cargo.toml"],state:state,input:nil))
        XCTAssertThrowsError(try ProgramRequest.prepare("cargo",args:["install","fake"],state:state,input:nil))
        XCTAssertThrowsError(try ProgramRequest.prepare("go",args:["run","../outside"],state:state,input:nil))
        XCTAssertEqual(try ProgramRequest.prepare("go",args:["run","main.go"],state:state,input:nil).entry,"main.go")
    }
}

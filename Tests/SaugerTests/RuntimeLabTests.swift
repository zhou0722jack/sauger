import Foundation
import XCTest
@testable import SaugerCore

final class RuntimeLabTests: XCTestCase {
    func testLabEntrypointsAndCommands() async throws {
        let dir = URL(fileURLWithPath:#filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Examples/SaugerLab")
        let state = CommandState(workspace:try Workspace(dir),folder:".",author:GitAuthor())
        for (entry, language) in [("Go/go.mod","go"),("Rust/Cargo.toml","rust"),("Swift/Package.swift","swift")] {
            let req = try ProgramRequest.prepare("run",args:[entry],state:state,input:nil)
            XCTAssertEqual(req.entry,entry)
            XCTAssertEqual(req.language,language)
            XCTAssertNotNil(req.files[entry])
        }
        let shell = Shell(root:dir)
        let result = try await shell.start("bash check.sh",cwd:dir,wait:10000)
        XCTAssertEqual(result.exitCode,0,result.text)
        XCTAssertEqual(result.output,"42\n")
        #if SAUGER_WASI
        for (cmd,args) in [("make",["run"]),("ctest",["-R","math"])] {
            let result = try await BuildDriver.command(cmd,args:args,state:state,input:nil)
            XCTAssertEqual(result.status,0,result.text)
            XCTAssertTrue(result.text.contains("42"),result.text)
        }
        #endif
    }
}

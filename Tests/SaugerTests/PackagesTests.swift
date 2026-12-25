import Foundation
import XCTest
@testable import SaugerCore

final class PackagesTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at:root) }

    func testNamesAndRegistry() throws {
        XCTAssertEqual(try Packages.validate("npm","@demo/pkg@1.2.3").0,"@demo/pkg")
        XCTAssertEqual(try Packages.validate("pip","Flask_Login==1.2.3").0,"flask-login")
        XCTAssertEqual(try Packages.validate("pip","six==1.17.0").1,"1.17.0")
        XCTAssertNil(try Packages.validate("npm","is-number").1)
        for pkg in ["../bad","x/y","-e","foo.tar.gz?x","a\n","https://example.org/x","name@*", "local;echo","a==1.2.3/../../bad"] {
            XCTAssertThrowsError(try Packages.validate("npm",pkg))
            XCTAssertThrowsError(try Packages.validate("pip",pkg))
        }
        for url in ["http://pypi.org/pkg","https://pypi.org.attacker.org/pkg","https://pypi.org:777/pkg",
                    "https://name@pypi.org/pkg","https://pypi.org/pkg?key=v","https://localhost/pkg"] {
            XCTAssertFalse(Packages.allowed(try XCTUnwrap(URL(string:url)),host:"pypi.org"))
        }
    }

    func testRejectMalformedLockAndNetworkFreeList() async throws {
        let w = try Workspace(root)
        let result = try await Packages.command("npm",args:["list"],workspace:w,folder:".")
        XCTAssertEqual(result.text,"")
        let unsafe = Packages.Record(kind:"npm",name:"../example",version:"1",digest:"bad",archive:Data())
        try JSONEncoder().encode([unsafe]).write(to:w.url(Packages.lockName))
        var files = [String:String]()
        XCTAssertThrowsError(try Packages.inject(language:"node",workspace:w,folder:".",files:&files))
        XCTAssertTrue(files.isEmpty)
    }

    func testPackageCommandsRejectDynamicArguments() async throws {
        let shell = Shell(root:root)
        for cmd in ["python -m pip list","npm ls"] {
            let result = try await shell.start(cmd,cwd:root)
            XCTAssertEqual(result.exitCode,0,result.text)
        }
        for cmd in ["pkg=demo; npm list $pkg", "sh -c 'pip list'", "echo data | pip list"] {
            let result = try await shell.start(cmd,cwd:root)
            XCTAssertNotEqual(result.exitCode,0,result.text)
        }
        await shell.stopAll()
    }

    #if SAUGER_WASI
    func testLocalPackageCacheAndGuestExecution() async throws {
        let w = try Workspace(root)
        // Tiny offline fixtures consisting of module.py and a two-file npm archive.
        let wheel = Packages.Record(kind:"pip",name:"module",version:"1.0",digest:"677e07c57ebb72263424e88292e27e15d628682bc263580c5729135a72a6a7f9",archive:try XCTUnwrap(Data(base64Encoded:"UEsDBBQAAAAAADSomV2RMm5wGAAAABgAAAAJAAAAbW9kdWxlLnB5ZGVmIHBsdXMoeCk6IHJldHVybiB4KzEKUEsBAhQAFAAAAAAANKiZXZEybnAYAAAAGAAAAAkAAAAAAAAAAAAAAIABAAAAAG1vZHVsZS5weVBLBQYAAAAAAQABADcAAAA/AAAAAAA=")))
        let npm = Packages.Record(kind:"npm",name:"demo",version:"1.2.3",digest:"sha512-ZLcpGFwfKUN/Dexdvl6D88ewrmqz3VQmZM6ehWnShCLfiKsM05NWbbSTFthR3CJnZte7Vwm0sK5QqQVCR/34og==",archive:try XCTUnwrap(Data(base64Encoded:"H4sIADRpLmsC/+3UQarCMBSF4SylZKrURKUDRfdSbNC+1yYlaaUg7t2rCIJz68D/m5xwMwgEzu3Kw395dIvaV27M/5L6ACOK9fqR4j2NWRav831urTErlRk1gSH1ZZTn1W9qQzU0LndjF2KfduNuP87sVuFHdM/+P1M2QPBT91/q/t7/whb0fwoX7cvW6Y2uXBv0XJ9dTHXwMrD5Ml/JJB1i3fVJby669vJZTSOX6RSGpsp86LM4eH290iQAAAAAAAAAAAAAAIDvuAGf9WSRACgAAA==")))
        let url = try w.url(Packages.lockName)
        try JSONEncoder().encode([wheel,npm]).write(to:url)
        let shell = Shell(root:root)
        for cmd in ["npm install demo@1.2.3", "pip install module==1.0"] {
            let result = try await shell.start(cmd,cwd:root,wait:5000)
            XCTAssertEqual(result.exitCode,0,result.text)
            XCTAssertTrue(result.output.contains("已锁定"))
        }
        for cmd in ["node -e 'console.log(require(\"demo\")(41))'", "python -c 'import module; print(module.plus(41))'"] {
            var result = try await shell.start(cmd,cwd:root,wait:10000)
            while let id = result.sessionID { result = try await shell.poll(id,chars:"",wait:10000) }
            XCTAssertEqual(result.exitCode,0,result.text)
            XCTAssertTrue(result.output.contains("42"),result.text)
        }
        _ = try await Packages.command("npm",args:["uninstall","demo"],workspace:w,folder:".")
        let after = try await Packages.command("npm",args:["list"],workspace:w,folder:".")
        XCTAssertEqual(after.text,"")
        let bad = Packages.Record(kind:"pip",name:"module",version:"1.0",digest:"bad",archive:wheel.archive)
        try JSONEncoder().encode([bad]).write(to:url)
        var files = [String:String]()
        XCTAssertThrowsError(try Packages.inject(language:"python",workspace:w,folder:".",files:&files))
        await shell.stopAll()
    }
    #endif
}

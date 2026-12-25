import Foundation
import XCTest
@testable import SaugerCore

final class BuildTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        try put("add.h","int add(int x,int y);\n")
        try put("add.c","#include \"add.h\"\nint add(int x,int y){return x+y;}\n")
        try put("main.c","#include <stdio.h>\n#include \"add.h\"\nint main(void){printf(\"%d\\n\",add(40,2)); return 0;}\n")
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at:root) }
    private var state: CommandState {
        get throws { CommandState(workspace:try Workspace(root),folder:".",author:GitAuthor()) }
    }
    private func put(_ name: String,_ value: String) throws {
        try value.write(to:root.appendingPathComponent(name),atomically:true,encoding:.utf8)
    }

    private let make = """
    .PHONY: all run test
    CC := clang
    TARGET = demo
    SRC = main.c add.c
    all: $(TARGET)
    $(TARGET): $(SRC)
    \t$(CC) $^ -o $@
    run: demo
    \t./demo
    test: demo
    \t./demo hello
    """
    private let cmake = """
    cmake_minimum_required(VERSION 3.18)
    project(demo C)
    set(SOURCES main.c)
    add_library(mathlib STATIC add.c add.h)
    add_executable(${PROJECT_NAME}
                   ${SOURCES})
    target_link_libraries(demo PRIVATE mathlib)
    enable_testing()
    add_test(NAME addition COMMAND demo)
    """

    func testMakeGraph() throws {
        try put("Makefile",make)
        var plan = try MakePlan(state:state)
        let jobs = try plan.parse([])
        XCTAssertEqual(jobs.first?.words,["run","main.c","add.c"])
        XCTAssertEqual(jobs.first?.buildOnly,true)
        var testPlan = try MakePlan(state:state)
        let tests = try testPlan.parse(["test"])
        XCTAssertEqual(tests.count,1)
        XCTAssertFalse(try XCTUnwrap(tests.first).buildOnly)
        XCTAssertEqual(tests.first?.words,["run","main.c","add.c","--","hello"])
        try put("Makefile","all: main.o add.o\n\tcc $^ -o demo\nmain.o: main.c\n\tcc -c $< -o $@\nadd.o: add.c\n\tcc -c $< -o $@")
        var objectPlan = try MakePlan(state:state)
        XCTAssertEqual(try objectPlan.parse([]).first?.words,["run","main.c","add.c"])
    }

    func testCMakeGraph() async throws {
        try put("CMakeLists.txt",cmake)
        let configuration = try await BuildDriver.command("cmake",args:["-S",".","-B","build"],state:state,input:nil)
        XCTAssertTrue(configuration.text.contains("demo"))
        XCTAssertFalse(FileManager.default.fileExists(atPath:root.appendingPathComponent("build").path))
        var plan = try CMakePlan(state:state)
        let job = try XCTUnwrap(plan.parse("cmake",["--build","build","--target","demo"]).first)
        XCTAssertTrue(job.buildOnly)
        XCTAssertEqual(job.words,["run","main.c","add.c"])
        var testPlan = try CMakePlan(state:state)
        let test = try XCTUnwrap(testPlan.parse("ctest",["--test-dir","build","--output-on-failure"]).first)
        XCTAssertEqual(test.label,"addition")
        XCTAssertFalse(test.buildOnly)
        XCTAssertEqual(test.words,["run","main.c","add.c","--"])
    }

    func testLimitsAndErrors() async throws {
        for bad in ["x: y\ny: x","x:\n\tmake test","x:\n\tcurl https://example.org","x:\n\trm main.c","x:\n\techo hi > main.c","x:\n\tcc ../foo.c -o demo","x:\n\t$(shell echo hi)","x:\n\trun script.sh"] {
            try put("Makefile",bad)
            var makePlan = try MakePlan(state:state)
            XCTAssertThrowsError(try makePlan.parse([]),bad)
        }
        for bad in ["execute_process(COMMAND cmd)","add_executable(evil ../bad.c)","add_executable(prog main.c)\ntarget_link_libraries(prog external)","add_executable(prog main.c)\nadd_library(A STATIC add.c)\ntarget_link_libraries(prog A)\ntarget_link_libraries(A A)"] {
            try put("CMakeLists.txt",bad)
            var cmakePlan = try CMakePlan(state:state)
            XCTAssertThrowsError(try cmakePlan.parse("cmake",["--build","build"]),bad)
        }
        try put("Makefile","test:\n\t@echo start\n\tfalse\n\techo never\n")
        let failure = try await BuildDriver.command("make",args:["test"],state:state,input:nil)
        XCTAssertEqual(failure.status,1)
        XCTAssertTrue(failure.text.contains("start"))
        XCTAssertFalse(failure.text.contains("never"))
    }

    #if SAUGER_WASI
    func testActualCompilationAndCTest() async throws {
        try put("Makefile",make)
        let built = try await BuildDriver.command("make",args:[],state:state,input:nil)
        XCTAssertEqual(built.status,0,built.text)
        XCTAssertFalse(built.text.contains("42"))
        let launched = try await BuildDriver.command("make",args:["run"],state:state,input:nil)
        XCTAssertEqual(launched.status,0,launched.text)
        XCTAssertTrue(launched.text.contains("42"))
        try put("CMakeLists.txt",cmake)
        let tested = try await BuildDriver.command("ctest",args:[],state:state,input:nil)
        XCTAssertEqual(tested.status,0,tested.text)
        XCTAssertTrue(tested.text.contains("42"))
        try put("main.c","int main(void) { syntax error }")
        let failed = try await BuildDriver.command("cmake",args:["--build","build"],state:state,input:nil)
        XCTAssertNotEqual(failed.status,0,failed.text)
    }
    #endif
}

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

    private func nestedProject() throws {
        for dir in ["client","lib","include"] {
            try FileManager.default.createDirectory(at:root.appendingPathComponent(dir),withIntermediateDirectories:true)
        }
        try put("include/math_demo.h","int plusOffset(int);\n")
        try put("client/main.c","#include <stdio.h>\n#include <math_demo.h>\n#ifdef OFFSET\n#error leaked private flag\n#endif\nint main(void){printf(\"%d\\n\",plusOffset(40)); return 0;}\n")
        try put("lib/math.c","#include <math_demo.h>\nint plusOffset(int x){return x+OFFSET;}\n")
        try put("shared.mk","AR := ar\nCPPFLAGS = -Iinclude\n")
        try put("Makefile","""
        include shared.mk
        OFFSET ?= 2
        LIBSRC := $(wildcard lib/*.c)
        OBJ = $(LIBSRC:.c=.o)
        .PHONY: all run
        all: demo
        lib/%.o: lib/%.c
        \t$(CC) $(CPPFLAGS) -DOFFSET=$(OFFSET) -c $< -o $@
        libmath.a: $(OBJ)
        \t$(AR) rcs $@ $^
        demo: client/main.c libmath.a
        \t$(CC) $(CPPFLAGS) $^ -o $@
        run: demo
        \t./demo
        """)
        try put("CMakeLists.txt","""
        project(demo C)
        include(config.cmake)
        add_subdirectory(lib)
        add_subdirectory(client)
        enable_testing()
        add_test(NAME math.check COMMAND demo)
        add_test(NAME skip COMMAND demo a)
        """)
        try put("config.cmake","set(CMAKE_C_STANDARD 11)\nset(VALUE 2)\n")
        try put("lib/CMakeLists.txt","""
        add_library(math STATIC math.c)
        target_include_directories(math PUBLIC ${CMAKE_SOURCE_DIR}/include)
        target_compile_definitions(math PRIVATE OFFSET=${VALUE})
        """)
        try put("client/CMakeLists.txt","""
        add_executable(demo)
        target_sources(demo PRIVATE main.c)
        target_link_libraries(demo PRIVATE math)
        target_compile_options(demo PRIVATE -Wall)
        """)
    }

    func testMakePatternsAndArchives() throws {
        try nestedProject()
        var plan = try MakePlan(state:state)
        let jobs = try plan.parse(["run","OFFSET=7"])
        XCTAssertEqual(jobs.count,1)
        let run = try XCTUnwrap(jobs.first)
        XCTAssertEqual(run.words,["run","client/main.c","lib/math.c","--"])
        XCTAssertEqual(run.flags["lib/math.c"],["-Iinclude","-DOFFSET=7"])
        XCTAssertEqual(run.flags["client/main.c"],["-Iinclude"])
        var library = try MakePlan(state:state)
        XCTAssertTrue(try XCTUnwrap(library.parse(["libmath.a"]).first).objectsOnly)
        var dryRun = try MakePlan(state:state)
        XCTAssertEqual(try dryRun.parse(["-n","run"]).count,4)
    }

    func testCMakeSubdirectoriesAndPublicUsage() throws {
        try nestedProject()
        var plan = try CMakePlan(state:state)
        let jobs = try plan.parse("ctest",["-R","^math","-E","^skip$"])
        XCTAssertEqual(jobs.count,1)
        XCTAssertEqual(jobs[0].words,["run","client/main.c","lib/math.c","--"])
        XCTAssertEqual(jobs[0].flags["lib/math.c"],["-std=c11","-Iinclude","-DOFFSET=2"])
        XCTAssertEqual(jobs[0].flags["client/main.c"],["-std=c11","-Wall","-Iinclude"])
        var library = try CMakePlan(state:state)
        XCTAssertTrue(try XCTUnwrap(library.parse("cmake",["--build","build","--target","math"]).first).objectsOnly)
        try put("CMakeLists.txt","add_executable(check main.c)\nadd_library(dep STATIC add.c)\nadd_dependencies(check dep)")
        var ordered = try CMakePlan(state:state)
        XCTAssertEqual(try ordered.parse("cmake",["--build","build","-t","check"]).map(\.label),["dep","check"])
    }

    func testImplicitMakeObjectsAndCMakeGlob() throws {
        try put("Makefile","SRC := main.c add.c\nOBJ = $(patsubst %.c,%.o,$(SRC))\ndemo: $(OBJ)\n\t$(CC) $^ -o $@")
        var makePlan = try MakePlan(state:state)
        XCTAssertEqual(try makePlan.parse([]).first?.words,["run","main.c","add.c"])
        try put("CMakeLists.txt","file(GLOB SOURCES CONFIGURE_DEPENDS *.c)\nadd_executable(example ${SOURCES})")
        var cmakePlan = try CMakePlan(state:state)
        XCTAssertEqual(try cmakePlan.parse("cmake",["--build","build"]).first?.words,["run","add.c","main.c"])
    }

    func testRejectUnsafeBuildExpressions() throws {
        for file in ["A=$(A)\nx:\n\techo $(A)", "include Makefile", "x:\n\tcc -I../ main.c", "x:\n\tcc -load main.c"] {
            try put("Makefile",file)
            var plan = try MakePlan(state:state)
            XCTAssertThrowsError(try plan.parse([]),file)
        }
        for file in ["add_subdirectory(..)","add_subdirectory(.)","add_executable(a main.c)\nadd_dependencies(a a)",
                     "add_executable(a main.c)\ntarget_compile_options(a PRIVATE -load)"] {
            try put("CMakeLists.txt",file)
            var plan = try CMakePlan(state:state)
            XCTAssertThrowsError(try plan.parse("cmake",[]),file)
        }
    }

    #if SAUGER_WASI
    func testNestedBuildsExecute() async throws {
        try nestedProject()
        for (cmd,args) in [("make",["run"]),("ctest",["-R","^math"])] {
            let result = try await BuildDriver.command(cmd,args:args,state:state,input:nil)
            XCTAssertEqual(result.status,0,result.text)
            XCTAssertTrue(result.text.contains("42"),result.text)
        }
    }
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

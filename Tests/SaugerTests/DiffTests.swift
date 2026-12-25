import XCTest
@testable import SaugerCore

final class DiffTests: XCTestCase {
    func testStagedAndUnstagedAreDistinctAndLinesStayAligned() throws {
        let report = """
        ## main
        MM A B.swift
        ?? new.txt

        未暂存
        diff --git a/A B.swift b/A B.swift
        --- a/A B.swift
        +++ b/A B.swift
        @@ -8,4 +10,3 @@ func test()
         shared
        -first
        -second
        +replacement
         end
        @@ -20 +40 @@
        --- old
        +++ new

        已暂存
        diff --git a/A B.swift b/A B.swift
        --- /dev/null
        +++ b/A B.swift
        @@ -0,0 +1,2 @@
        +未暂存
        +已暂存
        """
        let diff = SideBySideDiff(report:report)
        XCTAssertEqual(diff.untracked, 1)
        XCTAssertEqual(diff.files.count, 2)
        let a = try XCTUnwrap(diff.files.first)
        let b = try XCTUnwrap(diff.files.last)
        XCTAssertEqual(a.path, "A B.swift")
        XCTAssertEqual(b.path, a.path)
        XCTAssertEqual(a.stage, .unstaged)
        XCTAssertEqual(b.stage, .staged)
        XCTAssertEqual(a.additions, 2)
        XCTAssertEqual(a.deletions, 3)
        XCTAssertEqual(b.additions, 2)
        XCTAssertEqual(b.deletions, 0)
        XCTAssertEqual(a.rows, [
            .hunk("@@ -8,4 +10,3 @@ func test()"),
            .context(.init(number:8,text:"shared"),.init(number:10,text:"shared")),
            .change(.init(number:9,text:"first"),.init(number:11,text:"replacement")),
            .change(.init(number:10,text:"second"),nil),
            .context(.init(number:11,text:"end"),.init(number:12,text:"end")),
            .hunk("@@ -20 +40 @@"),
            .change(.init(number:20,text:"-- old"),.init(number:40,text:"++ new"))
        ])
    }

    func testNoFinalNewlineAndQuotedDeletedFile() throws {
        let report = """
        diff --git a/file b/file
        deleted file mode 100644
        --- "a/\\344\\270\\255.txt"
        +++ /dev/null
        @@ -1 +0,0 @@
        -内容
        \\ No newline at end of file
        """
        let file = try XCTUnwrap(SideBySideDiff(report:report).files.first)
        XCTAssertEqual(file.path,"中.txt")
        XCTAssertEqual(file.metadata,["deleted file mode 100644"])
        XCTAssertEqual(file.rows.last,.change(.init(number:1,text:"内容",noNewline:true),nil))
    }

    func testBinaryAndTruncatedChanges() throws {
        let report = """
        未暂存
        diff --git a/image.png b/image.png
        index 123..abc 100644
        Binary files a/image.png and b/image.png differ
        diff --git a/file b/file
        @@ -1 +1,3 @@
        -
        +    新增
        +
        [输出已截断]
        """.replacingOccurrences(of:"\n",with:"\r\n")
        let diff = SideBySideDiff(report:report)
        XCTAssertTrue(diff.truncated)
        XCTAssertEqual(diff.files.first?.path,"image.png")
        XCTAssertEqual(diff.files.first?.binary,true)
        let file = try XCTUnwrap(diff.files.last)
        XCTAssertEqual(file.rows,[
            .hunk("@@ -1 +1,3 @@"),
            .change(.init(number:1,text:""),.init(number:1,text:"    新增")),
            .change(nil,.init(number:2,text:""))
        ])
    }

    func testStatusOnlyAndUnsafeLineNumbers() {
        let diff = SideBySideDiff(report:"## main\n?? foo.txt\n")
        XCTAssertTrue(diff.files.isEmpty)
        XCTAssertEqual(diff.status,"## main\n?? foo.txt")
        XCTAssertFalse(diff.truncated)
        let invalid = SideBySideDiff(report:"diff --git a/a b/a\n@@ -\(Int.max) +1 @@\n-old\n+new")
        XCTAssertTrue(invalid.truncated)
        XCTAssertTrue(invalid.files.first?.rows.isEmpty == true)
    }

    #if SAUGER_NATIVE_GIT
    func testLiveRepositoryReport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let repo = try await ProjectStore(documents:root).create("diff").url
        _ = try RepositoryReport.action(repo,"add","README.md")
        try "first\nsecond".write(to:repo.appendingPathComponent("README.md"),atomically:true,encoding:.utf8)
        let report = try RepositoryReport.action(repo,"report")
        let diff = SideBySideDiff(report:report)
        XCTAssertEqual(diff.files.map(\.stage),[.unstaged,.staged], report)
        XCTAssertEqual(diff.files.map(\.path),["README.md","README.md"], report)
        XCTAssertEqual(diff.files.map(\.additions),[2,1], report)
        XCTAssertEqual(diff.files.map(\.deletions),[1,0], report)
    }
    #endif
}

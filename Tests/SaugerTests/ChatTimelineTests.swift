import XCTest
#if canImport(SQLite3)
import SQLite3
#endif
@testable import SaugerCore

final class ChatTimelineTests: XCTestCase {
    func testTimelineGroupsCommandsWithoutLosingOutput() {
        let date = Date(timeIntervalSince1970:100)
        let entries = [
            Entry("你","检查代码",created:date),
            Entry("Sauger","正在检查"),
            Entry("exec_command","exit_code=0\nok",created:date.addingTimeInterval(6),command:"git status"),
            Entry("exec_command","exit_code=1\nfail",command:"make test"),
            Entry("Sauger","检查完成"),
            Entry("exec_command","session_id=1\n"),
            Entry("write_stdin","exit_code=130 [输出已截断]\n"),
            Entry("Sauger","已停止"),
            Entry("你","再试"),
            Entry("exec_command","error: rejected")
        ]
        let blocks = TimelineBlock.group(entries)
        XCTAssertEqual(blocks.count,8)
        XCTAssertEqual(blocks[2].entries.count,2)
        XCTAssertEqual(blocks[2].first.commandLabel,"git status")
        XCTAssertEqual(blocks[2].elapsed,6)
        XCTAssertEqual(blocks[2].failures,1)
        XCTAssertNil(blocks[4].elapsed)
        XCTAssertTrue(blocks[5].finalReply)
        XCTAssertEqual(blocks[4].failures,1)
        XCTAssertEqual(blocks[4].commandCount,1)
        XCTAssertEqual(blocks.last?.failures,1)
        XCTAssertEqual(blocks.flatMap(\.entries).map(\.id),entries.map(\.id))
        XCTAssertTrue(TimelineBlock.group([]).isEmpty)
    }

    func testTurnFileCardUsesNetChangesAndExactSnapshot() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(Foundation.UUID().uuidString)
        let root = base.appendingPathComponent("project")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:base) }
        let file = root.appendingPathComponent("example.txt")
        let original = "shared\nold\nsame\nagain\ntail\n"
        try Data(original.utf8).write(to:file)
        let snapshot = try TurnSnapshot.begin(root:root,conversation:"test",directory:base)
        try Data("shared\nnew\nsame\nupdated\nextra\ntail\n".utf8).write(to:file)
        try Data([0,1,2]).write(to:root.appendingPathComponent("blob.bin"))
        let changes = try snapshot.finish()
        let summaries = changes.map(PatchSummary.from)
        XCTAssertEqual(summaries.map(\.path),["blob.bin","example.txt"])
        XCTAssertEqual(summaries.first?.uncounted,true)
        XCTAssertEqual(summaries.last?.additions,3)
        XCTAssertEqual(summaries.last?.deletions,2)
        let saved = try XCTUnwrap(TurnSnapshot.fileChange(root:root,conversation:"test",snapshotID:snapshot.id,path:"example.txt",directory:base))
        let edits = try XCTUnwrap(LineEdits(saved))
        XCTAssertEqual(edits.insertions,[1,3,4])
        XCTAssertEqual(edits.removals,[1,3])
        XCTAssertNil(try TurnSnapshot.fileChange(root:root,conversation:"other",snapshotID:snapshot.id,path:"example.txt",directory:base))
        let patch = Entry("apply_patch","ok",files:summaries)
        let feed = [Entry("你","test"),Entry("exec_command","exit_code=0"),patch,patch]
        let grouped = TimelineBlock.group(feed)
        XCTAssertEqual(grouped.last?.fileCount,2)
        XCTAssertEqual(grouped.last?.commandCount,1)
        XCTAssertEqual(TimelineBlock.pendingFiles(feed).last?.additions,6)
        XCTAssertTrue(TimelineBlock.pendingFiles(feed + [Entry(PatchSummary.turnTitle,snapshot.id,files:summaries)]).isEmpty)
        XCTAssertTrue(TimelineBlock.pendingFiles(feed + [Entry("你","next")]).isEmpty)
    }

    func testPatchSummaryMatchesActualChanges() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:dir) }
        let ws = try Workspace(dir)
        try "one\ntwo\n".write(to:ws.url("a.txt"),atomically:true,encoding:.utf8)
        try "a\r\nb".write(to:ws.url("remove.txt"),atomically:true,encoding:.utf8)
        let patch = """
        *** Begin Patch
        *** Update File: a.txt
        @@
         one
        -two
        +2
        +3
        *** Add File: src/b.txt
        +new
        *** Delete File: remove.txt
        *** End Patch
        """
        let changes = try ws.prepare(patch)
        let summary = PatchSummary.describe(patch,changes:changes)
        XCTAssertEqual(summary.map(\.path),["a.txt","src/b.txt","remove.txt"])
        XCTAssertEqual(summary.map(\.additions),[2,1,0])
        XCTAssertEqual(summary.map(\.deletions),[1,0,2])
    }

    #if canImport(SQLite3)
    func testExistingEntriesUpgradeWithoutInventedMetadata() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(Foundation.UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:dir) }
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dir.appendingPathComponent("activity.sqlite").path,&handle),SQLITE_OK)
        let old = """
        CREATE TABLE entries(scope TEXT,title TEXT,body TEXT);
        INSERT INTO entries VALUES ('old','你','以前的消息');
        INSERT INTO entries VALUES ('old','exec_command','exit_code=1');
        """
        XCTAssertEqual(sqlite3_exec(handle,old,nil,nil,nil),SQLITE_OK)
        sqlite3_close(handle)
        let oldState = try Journal(directory:dir).restore(scope:"old")
        XCTAssertEqual(oldState.entries.map(\.text),["以前的消息","exit_code=1"])
        XCTAssertTrue(oldState.entries.last?.failed == true)
        XCTAssertNil(oldState.entries.last?.command)
        XCTAssertNil(oldState.entries.first?.created)
    }

    func testDisplayDataSurvivesRelaunch() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:dir) }
        let timestamp = Date(timeIntervalSince1970:123456)
        let patch = PatchSummary(path:"lib/test.swift",additions:4,deletions:1)
        let id: String
        do {
            let store = try Journal(directory:dir)
            id = try store.create(scope:"demo")
            try store.write(Entry("exec_command","exit_code=1\n",created:timestamp,command:"make test"),id:id)
            try store.write(Entry("apply_patch","ok",files:[patch]),id:id)
        }
        let state = try Journal(directory:dir).restore(scope:"demo",id:id)
        XCTAssertEqual(state.entries.first?.command,"make test")
        XCTAssertEqual(state.entries.first?.created,timestamp)
        XCTAssertEqual(state.entries.last?.files,[patch])
    }
    #endif
}

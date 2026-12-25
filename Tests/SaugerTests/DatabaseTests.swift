#if canImport(SQLite3)
import XCTest
@testable import SaugerCore

final class DatabaseTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var store: DatabaseStore { DatabaseStore(root:root) }
    private let path = "测试.sqlite"

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        XCTAssertEqual(try store.create("测试"),path)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at:root)
    }

    private func proposal(_ sql: String) throws -> DatabaseStore.Write {
        guard case .confirm(let write) = try store.execute(path,sql:sql) else {
            XCTFail("Write must require confirmation")
            throw Failure("unexpected query")
        }
        return write
    }

    func testSchemaReadAndConfirmedWrites() throws {
        XCTAssertEqual(try store.databases(),[path])
        let create = try proposal("CREATE TABLE demo(id INTEGER PRIMARY KEY, name TEXT UNIQUE);")
        XCTAssertTrue(try store.objects(path).rows.isEmpty)
        _ = try store.confirm(create)
        XCTAssertEqual(try store.objects(path).rows.first?.first,"demo")
        XCTAssertEqual(try store.schema(path,name:"demo").rows.count,2)
        let insert = try proposal("INSERT INTO demo(name) VALUES('A'),('B');")
        XCTAssertTrue(try store.browse(path,name:"demo",page:0).rows.isEmpty)
        XCTAssertEqual(try store.confirm(insert).writes,2)
        XCTAssertThrowsError(try store.confirm(insert))
        let invalid = try proposal("INSERT INTO demo(name) VALUES('C'),('A')")
        XCTAssertThrowsError(try store.confirm(invalid))
        XCTAssertEqual(try store.browse(path,name:"demo",page:0).rows,[["1","A"],["2","B"]])
        XCTAssertThrowsError(try store.browse(path,name:"demo\"; DROP TABLE demo; --",page:0))
        XCTAssertEqual(try store.objects(path).rows.count,1)
    }

    func testNonSQLAndExternalAccess() throws {
        let outside = root.appendingPathComponent("other.db")
        for sql in ["BEGIN", "ATTACH DATABASE ':memory:' AS outside",
                    "PRAGMA writable_schema=ON", "PRAGMA journal_mode=WAL",
                    "SELECT load_extension('foo')", "SELECT readfile('/etc/passwd')",
                    "CREATE VIRTUAL TABLE test USING fts5(name)", "SELECT 1; DELETE FROM sqlite_master",
                    "SELECT 1\0; DROP TABLE Demo", "SELECT ?1", "VACUUM INTO '\(outside.path)'"] {
            XCTAssertThrowsError(try {
                if case .confirm(let write) = try store.execute(path,sql:sql) { _ = try store.confirm(write) }
            }(),sql)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath:outside.path))
    }

    func testNoPathEscapesOrOverwrites() throws {
        for name in [path,"../bad.db",".env.db","root.db/evil","tmp.txt"] {
            XCTAssertThrowsError(try store.create(name))
        }
        XCTAssertThrowsError(try store.objects("../bad.db"))
        XCTAssertThrowsError(try store.objects(".git/config.db"))
        #if !os(Windows)
        let fm = FileManager.default
        let outside = root.appendingPathComponent("other.sqlite")
        try Data("sample".utf8).write(to:outside)
        let hard = root.appendingPathComponent("hard.db")
        try fm.linkItem(at:outside,to:hard)
        XCTAssertThrowsError(try store.objects("hard.db"))
        try fm.createSymbolicLink(at:root.appendingPathComponent(path+"-wal"),withDestinationURL:outside)
        XCTAssertThrowsError(try store.objects(path))
        XCTAssertEqual(try Data(contentsOf:outside),Data("sample".utf8))
        #endif
    }

    func testLimits() throws {
        let sql = "WITH RECURSIVE seq(x) AS (VALUES(0) UNION ALL SELECT x+1 FROM seq WHERE x<500) SELECT x, NULL, X'12' FROM seq"
        guard case .rows(let data) = try store.execute(path,sql:sql) else { return XCTFail() }
        XCTAssertTrue(data.truncated)
        XCTAssertEqual(data.rows.count,200)
        XCTAssertEqual(data.rows[0],["0","NULL","BLOB · 1 B"])
    }
}
#endif

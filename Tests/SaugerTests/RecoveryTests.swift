import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SaugerCore

private final class RetryScript: Transport {
    private var failures: [Error]
    private let stream: Bool
    var requests = [URLRequest]()
    init(_ failures: [Error], stream: Bool = false) {
        self.failures = failures
        self.stream = stream
    }

    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        requests.append(request)
        if stream { delta("partial") }
        if !failures.isEmpty { throw failures.removeFirst() }
        return [["role":"assistant","content":"done"]]
    }
}

final class RecoveryTests: XCTestCase {
    private var request: URLRequest {
        var req = URLRequest(url:URL(string:"https://example.invalid/v1/responses")!)
        req.httpMethod = "POST"
        req.httpBody = Data("body".utf8)
        return req
    }

    private func http(_ status:Int, _ delay:String? = nil) -> RelayHTTPFailure {
        RelayHTTPFailure(status:status,retryAfter:delay,message:"HTTP \(status)")
    }

    func testBackoffPreservesRequestAndStopsAtSuccess() async throws {
        let script = RetryScript([URLError(.notConnectedToInternet),http(429,"6")])
        var pauses = [Int](), reports = [String]()
        let relay = RetryingTransport(script,sleep:{ pauses.append($0) },onRetry:{ reports.append($0) })
        let output = try await relay.send(request) { _ in XCTFail() }
        XCTAssertEqual(output.first?["content"] as? String,"done")
        XCTAssertEqual(pauses,[1,6])
        XCTAssertEqual(reports.count,2)
        XCTAssertEqual(script.requests.count,3)
        XCTAssertTrue(script.requests.allSatisfy { $0.httpBody == request.httpBody })
    }

    func testBoundedRetryAndNonRetryableErrors() async {
        for (error, expected) in [(http(503) as Error,3),(http(401),1),(http(429,"600"),1),
                                  (URLError(.cancelled),1),(URLError(.serverCertificateUntrusted),1),
                                  (Failure("未完成的响应"),1),(CancellationError(),1)] {
            let script = RetryScript([error,error,error])
            do {
                _ = try await RetryingTransport(script,sleep:{ _ in }).send(request) { _ in }
                XCTFail("unexpected retry")
            } catch { }
            XCTAssertEqual(script.requests.count,expected)
        }
    }

    func testPartialTextAndCancelledDelayAreNeverReplayed() async {
        let stream = RetryScript([URLError(.networkConnectionLost)],stream:true)
        var live = ""
        do {
            _ = try await RetryingTransport(stream,sleep:{ _ in XCTFail() }).send(request) { live += $0 }
            XCTFail()
        } catch { }
        XCTAssertEqual(stream.requests.count,1)
        XCTAssertEqual(live,"partial")
        let offline = RetryScript([URLError(.timedOut)])
        do {
            _ = try await RetryingTransport(offline,sleep:{ _ in throw CancellationError() }).send(request) { _ in }
            XCTFail()
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(offline.requests.count,1)
    }

    func testIncompleteCallBatchesRejected() throws {
        let call: Object = ["type":"function_call","call_id":"1"]
        let output: Object = ["type":"function_call_output","call_id":"1","output":"yes"]
        XCTAssertThrowsError(try TaskRecovery.validate([call]))
        XCTAssertThrowsError(try TaskRecovery.validate([output]))
        XCTAssertThrowsError(try TaskRecovery.validate([call,call,output]))
        XCTAssertThrowsError(try TaskRecovery.validate([call,["type":"custom_tool_call_output","call_id":"1","output":"x"]]))
        XCTAssertNoThrow(try TaskRecovery.validate([call,output]))
    }
}

#if canImport(SQLite3)
import SQLite3

final class RecoveryJournalTests: XCTestCase {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(Foundation.UUID().uuidString)
    let checkpoint: [Object] = [
        ["role":"user","content":"修改源码"],
        ["type":"custom_tool_call","call_id":"one","name":"apply_patch","input":"patch"],
        ["type":"custom_tool_call_output","call_id":"one","output":"ok"]
    ]

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at:folder) }

    func testCrashRestoresOnlyCompleteCheckpointAndKeepsPrompt() throws {
        let id: String
        do {
            let db = try Journal(directory:folder)
            id = try db.create(scope:"first")
            try db.begin("修改源码",id:id)
            XCTAssertThrowsError(try db.begin("another",id:id))
            try db.checkpoint(checkpoint,id:id,finished:false)
            let incomplete = checkpoint + [["type":"function_call","call_id":"two"]]
            XCTAssertThrowsError(try db.checkpoint(incomplete,id:id,finished:false))
            try db.saveDraft("另一个草稿",id:id)
        }
        let db = try Journal(directory:folder)
        let state = try db.restore(scope:"first")
        XCTAssertTrue(state.interrupted)
        XCTAssertEqual(state.draft,"另一个草稿")
        XCTAssertEqual(try json(state.history),try json(checkpoint))
        let task = try XCTUnwrap(state.recovery)
        XCTAssertEqual(task.prompt,"修改源码")
        XCTAssertEqual(task.checkpoints,1)
        XCTAssertEqual(task.reason,.crash)
        XCTAssertFalse(task.continuation.contains("apply_patch"))
        XCTAssertThrowsError(try db.checkpoint(checkpoint,id:id,finished:false))
        XCTAssertThrowsError(try db.restore(scope:"wrong",id:id))
        let again = try db.restore(scope:"first")
        XCTAssertEqual(again.entries.count,state.entries.count)
        XCTAssertFalse(again.interrupted)
        XCTAssertEqual(again.recovery,task)
        try db.checkpoint(checkpoint,id:id,finished:true)
        XCTAssertEqual(try db.restore(scope:"first").recovery,task)
        try db.begin(task.continuation,id:id)
        try db.checkpoint(checkpoint,id:id,finished:true)
        XCTAssertNil(try db.restore(scope:"first").recovery)
    }

    func testCancellationFailureDismissalAndDeletion() throws {
        let db = try Journal(directory:folder)
        let id = try db.create(scope:"example")
        try db.begin("first",id:id)
        let task = try XCTUnwrap(db.interrupt(id:id,draft:"edit",reason:.cancelled))
        XCTAssertEqual(task.reason,.cancelled)
        XCTAssertEqual(try db.restore(scope:"example").draft,"edit")
        try db.begin(task.continuation,id:id)
        let second = try XCTUnwrap(db.interrupt(id:id,draft:"",reason:.failure))
        XCTAssertEqual(second.reason,.failure)
        XCTAssertEqual(second.continuation,task.continuation)
        let reloaded = try Journal(directory:folder)
        XCTAssertEqual(try reloaded.restore(scope:"example").recovery,second)
        try reloaded.dismissRecovery(id:id)
        XCTAssertNil(try db.restore(scope:"example").recovery)
        try db.begin("next",id:id)
        try db.clear(id)
        XCTAssertNil(try db.restore(scope:"example").recovery)
        try db.begin("last",id:id)
        try db.remove(id)
        XCTAssertNil(try db.restore(scope:"example").recovery)
    }

    func testUpgradePendingTurnFromPreviousVersion() throws {
        do {
            let db = try Journal(directory:folder)
            let id = try db.create(scope:"old")
            try db.begin("original request",id:id)
            try db.checkpoint(checkpoint,id:id,finished:false)
            try db.saveDraft("draft",id:id)
        }
        var raw: OpaquePointer?
        let path = folder.appendingPathComponent("activity.sqlite").path
        XCTAssertEqual(sqlite3_open(path,&raw),SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(raw,"DROP TABLE task_recovery",nil,nil,nil),SQLITE_OK)
        sqlite3_close(raw)
        let db = try Journal(directory:folder)
        let old = try db.restore(scope:"old")
        XCTAssertTrue(old.interrupted)
        XCTAssertEqual(old.draft,"draft")
        XCTAssertEqual(old.recovery?.prompt,"original request")
        XCTAssertEqual(try json(old.history),try json(checkpoint))
        XCTAssertEqual(try db.restore(scope:"old").recovery,old.recovery)
    }
}
#endif

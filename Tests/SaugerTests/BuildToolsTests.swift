import Foundation
import XCTest
@testable import SaugerCore

final class BuildToolsTests: XCTestCase {
    private final class Mock {
        let key = "fixture-credential"
        let sha = String(repeating:"a",count:40)
        let other = String(repeating:"b",count:40)
        var phase = "failure"
        var wrongRun = false
        var branchMoved = false
        var receipt = #"{"workflow_run_id":123}"#
        var attempt = 1
        var writes = [String]()
        var approvals = [String]()
        var downloads = 0
        var refuse = 0
        var moveOnApproval = false
        var errorOnWrite = false

        lazy var build = BuildTools(access:.init(
            origin:{ _ in "https://github.com/example/project.git" },
            request:{ [unowned self] key,path,method,data in
                XCTAssertEqual(key,self.key)
                XCTAssertTrue(path.hasPrefix("/repos/example/project/"))
                let output: String
                if method == "POST" {
                    self.writes.append(path)
                    if self.errorOnWrite { throw Failure("unknown network state") }
                    if path.hasSuffix("/workflows/42/dispatches") {
                        let body = try XCTUnwrap(JSONSerialization.jsonObject(with:XCTUnwrap(data)) as? Object)
                        XCTAssertEqual(body["ref"] as? String,"main")
                        output = self.receipt
                    } else {
                        XCTAssertTrue(path.hasSuffix("/actions/runs/123/rerun"))
                        output = ""
                    }
                } else if path.hasSuffix("/actions/workflows?per_page=100") {
                    output = #"{"workflows":[{"id":42,"name":"iOS","path":".github/workflows/ios.yml","state":"active"}]}"#
                } else if path.hasSuffix("/branches/main") {
                    output = #"{"commit":{"sha":"\#(self.branchMoved ? self.other : self.sha)"}}"#
                } else if path.hasSuffix("/actions/runs/123") {
                    output = #"{"id":123,"workflow_id":42,"head_sha":"\#(self.wrongRun ? self.other : self.sha)","status":"completed","conclusion":"\#(self.phase)","event":"workflow_dispatch","run_attempt":\#(self.attempt)}"#
                } else if path.hasSuffix("/actions/runs/123/jobs?per_page=100") {
                    output = #"{"jobs":[{"id":21,"name":"compile","status":"completed","conclusion":"failure","steps":[{"number":1,"name":"Swift","status":"completed","conclusion":"failure"}]}]}"#
                } else if path.hasSuffix("/actions/runs/123/artifacts?per_page=100") {
                    output = #"{"artifacts":[{"id":33,"name":"app.ipa","size_in_bytes":300,"expired":false}]}"#
                } else if path.hasSuffix("/workflows/42/runs?per_page=30&page=1") {
                    output = #"{"workflow_runs":[{"id":124,"run_number":1,"head_branch":"beta","head_sha":"\#(self.other)","status":"queued","event":"push","created_at":"now"},{"id":123,"run_number":1,"head_branch":"main","head_sha":"\#(self.sha)","status":"completed","event":"push","created_at":"now"}]}"#
                } else { throw Failure("Unexpected fixture path: \(path)") }
                return Data(output.utf8)
            },
            log:{ [unowned self] key,repo,job in
                XCTAssertEqual(repo,"example/project")
                XCTAssertEqual(job,21)
                self.downloads += 1
                return Data("secret=topsecret\n\(key)\n\u{1b}[31merror: type mismatch\nhttps://example.org/?a=b\nAuthorization: Bearer xyz\n".utf8)
            }))
        func invoke(_ name:String,_ args:Object = [:]) async throws -> Object {
            let result = try await build.run(name,args,workspace:Workspace(FileManager.default.temporaryDirectory),
                                             token:{ self.key },review:{ value in
                self.approvals.append(value.title + "\n" + value.detail)
                if self.moveOnApproval && self.approvals.count == 2 { self.branchMoved = true }
                return self.approvals.count == self.refuse ? nil : ""
            })
            return try object(result)
        }
        func denied(_ name:String,_ args:Object, file:StaticString = #filePath,line:UInt = #line) async {
            do {
                _ = try await invoke(name,args)
                XCTFail("operation should fail",file:file,line:line)
            } catch { XCTAssertTrue(error is Failure,file:file,line:line) }
        }
    }

    private let dispatch: Object = ["workflow_id":42,"branch":"main","inputs":#"{"ipad_preview":true}"#]

    func testExactDispatchLogReviewAndRerun() async throws {
        let mock = Mock()
        let sent = try await mock.invoke("actions_dispatch",dispatch)
        XCTAssertEqual(sent["run_id"] as? Int,123)
        XCTAssertEqual(mock.approvals.count,2)
        XCTAssertTrue(mock.approvals[1].contains(mock.sha))
        await mock.denied("actions_dispatch",dispatch)
        XCTAssertEqual(mock.writes.count,1)
        mock.wrongRun = true
        await mock.denied("actions_wait",["run_id":123])
        mock.wrongRun = false
        let info = try await mock.invoke("actions_wait",["run_id":123])
        XCTAssertEqual((info["jobs"] as? [Object])?.first?["job_id"] as? Int,21)
        await mock.denied("actions_log",["run_id":123,"job_id":22])
        XCTAssertEqual(mock.downloads,0)
        let log = try await mock.invoke("actions_log",["run_id":123,"job_id":21])
        let text = try XCTUnwrap(log["untrusted_log_excerpt"] as? String)
        XCTAssertTrue(text.contains("error: type mismatch"))
        XCTAssertTrue(try XCTUnwrap(mock.approvals.last).contains(text))
        for item in ["Bearer","topsecret","https://",mock.key] { XCTAssertFalse(text.contains(item)) }
        _ = try await mock.invoke("actions_rerun",["run_id":123])
        let stale = try await mock.invoke("actions_wait",["run_id":123,"seconds":0])
        XCTAssertEqual(stale["status"] as? String,"awaiting_rerun")
        mock.attempt = 2
        await mock.denied("actions_rerun",["run_id":123])
        mock.phase = "success"
        let success = try await mock.invoke("actions_wait",["run_id":123,"seconds":0])
        XCTAssertEqual(success["conclusion"] as? String,"success")
        let assets = try await mock.invoke("actions_artifacts",["run_id":123])
        XCTAssertEqual((assets["artifacts"] as? [Object])?.first?["url"] as? String,
                       "https://github.com/example/project/actions/runs/123/artifacts/33")
        XCTAssertEqual(mock.writes.count,2)
    }

    func testListMatchesPushAndRefusesInvalidArguments() async throws {
        let mock = Mock()
        let list = try await mock.invoke("actions_runs",["workflow_id":42,"head_sha":mock.sha,"branch":"main"])
        let runs = try XCTUnwrap(list["runs"] as? [Object])
        XCTAssertEqual(runs.count,1)
        XCTAssertEqual(runs[0]["run_id"] as? Int,123)
        await mock.denied("actions_wait",["run_id":123,"expected_sha":mock.other])
        await mock.denied("actions_dispatch",["workflow_id":42,"branch":"../bad"])
        await mock.denied("actions_dispatch",["workflow_id":42,"branch":"main","token":"invalid"])
        await mock.denied("actions_log",["job_id":21,"run_id":0])
        XCTAssertTrue(mock.writes.isEmpty)
    }

    func testFailedApprovalsAndMovedRefDoNotPost() async throws {
        let rejected = Mock()
        rejected.refuse = 2
        await rejected.denied("actions_dispatch",dispatch)
        XCTAssertTrue(rejected.writes.isEmpty)
        let cancelled = Mock()
        cancelled.refuse = 3
        await cancelled.denied("actions_log",["run_id":123,"job_id":21])
        XCTAssertEqual(cancelled.downloads,1)
        let changed = Mock()
        changed.moveOnApproval = true
        await changed.denied("actions_dispatch",dispatch)
        XCTAssertTrue(changed.writes.isEmpty)
    }

    func testUnknownPostNeverBlindlyRetried() async throws {
        for dropped in [true,false] {
            let mock = Mock()
            mock.errorOnWrite = dropped
            mock.receipt = ""
            await mock.denied("actions_dispatch",dispatch)
            await mock.denied("actions_dispatch",dispatch)
            await mock.denied("actions_rerun",["run_id":123])
            XCTAssertEqual(mock.writes.count,1)
        }
    }

    func testLogLimitAndRedaction() throws {
        let raw = "-----BEGIN PRIVATE KEY-----\nvalue\n-----END PRIVATE KEY-----\n" +
            String(repeating:"error: details!\n",count:2000)
        let text = try BuildToolsLog.excerpt(Data(raw.utf8),credential:"example")
        XCTAssertFalse(text.contains("value"))
        XCTAssertLessThan(text.count,12500)
        XCTAssertThrowsError(try BuildToolsLog.excerpt(Data("GITHUB_TOKEN=123".utf8),credential:"example"))
    }
}

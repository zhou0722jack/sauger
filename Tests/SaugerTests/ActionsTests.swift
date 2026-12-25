import XCTest
import Foundation
@testable import SaugerCore

final class ActionsTests: XCTestCase {
    func testWorkflowHistoryAndDetails() async throws {
        let sample = #"{"id":51790492531,"run_number":27,"display_title":"build","name":"iOS","head_branch":null,"head_sha":"abcdef","event":"pull_request","status":"in_progress","conclusion":null,"created_at":"2026-12-25T12:00:00Z"}"#
        let api = try GitHubActions(repository: "org/sauger") { path, method, data in
            XCTAssertEqual(method, "GET")
            XCTAssertNil(data)
            let body: String
            switch path {
            case "/repos/org/sauger/actions/workflows?per_page=100":
                body = #"{"workflows":[{"id":3,"name":"iOS","state":"active","path":".github/workflows/ios.yml"}]}"#
            case "/repos/org/sauger/actions/workflows/3/runs?per_page=30&page=2",
                 "/repos/org/sauger/actions/runs?per_page=30&page=1":
                body = "{\"workflow_runs\":[\(sample)]}"
            case "/repos/org/sauger/actions/runs/51790492531":
                body = sample
            case "/repos/org/sauger/actions/runs/51790492531/jobs?per_page=100":
                body = #"{"jobs":[{"id":5,"name":"ipa","status":"in_progress","steps":[{"number":1,"name":"compile","status":"completed","conclusion":"success"}]}]}"#
            case "/repos/org/sauger/actions/runs/51790492531/artifacts?per_page=100":
                body = #"{"artifacts":[{"id":8,"name":"app.ipa","size_in_bytes":512,"expired":false,"digest":"sha256:abc"}]}"#
            default: throw Failure(path)
            }
            return Data(body.utf8)
        }
        let workflows = try await api.workflows()
        let filtered = try await api.runs(workflow: workflows.first?.id, page: 2)
        let all = try await api.runs(workflow: nil, page: 1)
        XCTAssertEqual(all.first?.displayTitle, "build")
        let id = try XCTUnwrap(filtered.first?.id)
        let run = try await api.run(id)
        XCTAssertEqual(run.runNumber, 27)
        let jobs = try await api.jobs(id)
        XCTAssertEqual(jobs.first?.steps?.first?.conclusion, "success")
        let artifacts = try await api.artifacts(id)
        XCTAssertEqual(artifacts.first?.sizeInBytes, 512)
        XCTAssertEqual(artifacts.first?.digest, "sha256:abc")
    }

    func testManualDispatchAndControls() async throws {
        var paths: [String] = []
        let api = try GitHubActions(repository: "org/sauger") { path, method, body in
            XCTAssertEqual(method, "POST")
            paths.append(path)
            if path.hasSuffix("dispatches") {
                let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(body)) as? [String: Any])
                XCTAssertEqual(json["ref"] as? String, "test/ci")
                let inputs = json["inputs"] as? [String: Any]
                XCTAssertEqual(inputs?["ipad_preview"] as? Bool, true)
            } else { XCTAssertNil(body) }
            return Data()
        }
        try await api.dispatch(workflow: 1, ref: " test/ci ", inputs: #"{"ipad_preview":true}"#)
        try await api.perform(.cancel, run: 88)
        try await api.perform(.rerun, run: 88)
        XCTAssertEqual(paths, [
            "/repos/org/sauger/actions/workflows/1/dispatches",
            "/repos/org/sauger/actions/runs/88/cancel",
            "/repos/org/sauger/actions/runs/88/rerun"
        ])
    }

    func testRejectInvalidRequestsBeforeSending() async throws {
        for bad in ["", "a", "a/..", "a/%2fb", "a/b/c", "a/b?query", "a/b#fragment"] {
            XCTAssertThrowsError(try GitHubActions(repository: bad, token: "unused"))
        }
        let api = try GitHubActions(repository: "me/repo") { _, _, _ in
            XCTFail("Unexpected request")
            return Data()
        }
        for (ref, inputs) in [(" ", "{}"), ("main", "[]"), ("v1", #"{"bad":[0]}"#)] {
            do {
                try await api.dispatch(workflow: 1, ref: ref, inputs: inputs)
                XCTFail("Accepted invalid workflow arguments")
            } catch is Failure {}
        }
    }
}

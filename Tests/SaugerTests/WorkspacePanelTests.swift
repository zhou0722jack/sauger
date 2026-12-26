import Foundation
import XCTest
@testable import SaugerCore

final class WorkspacePanelTests: XCTestCase {
    func testChangesKeepIndexAndWorktreeColumnsSeparate() throws {
        let status = try PanelGitStatus(status:"## feature/ui\n M 中文 路径.swift\nA  staged\nMM both\n?? new\n D removed\n")
        XCTAssertEqual(status.branch,"feature/ui")
        XCTAssertEqual(status.staged.map(\.path),["staged","both"])
        XCTAssertEqual(status.pending.map(\.path),["中文 路径.swift","both","new","removed"])
        XCTAssertEqual(status.pending.map(\.badge),["M","M","U","D"])
        let empty = try PanelGitStatus(status:"## main · 尚无提交\n工作区干净\n")
        XCTAssertEqual(empty.branch,"main")
        XCTAssertTrue(empty.files.isEmpty)
    }

    func testIncompleteOrAmbiguousStatusCannotBeStaged() {
        for text in ["## main\n[输出已截断]\n","## main\n?? duplicate\n M duplicate\n","## main\n?? part\nrest\n"] {
            XCTAssertThrowsError(try PanelGitStatus(status:text))
        }
    }

    func testChecksRequestMatchesPullHead() async throws {
        let sha = String(repeating:"b",count:40)
        let api = try GitHubActions(repository:"owner/demo") { path,method,_ in
            XCTAssertEqual(method,"GET")
            XCTAssertEqual(path,"/repos/owner/demo/actions/runs?head_sha=\(sha)&per_page=100")
            return Data(#"{"workflow_runs":[]}"#.utf8)
        }
        let results = try await api.runs(headSHA:sha)
        XCTAssertTrue(results.isEmpty)
    }
}

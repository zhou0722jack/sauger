import Foundation
import XCTest
@testable import SaugerCore

final class GitHubToolsTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let commit = String(repeating:"d",count:40)
    private let repo = "example/hello"

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath:directory.path) {
            try FileManager.default.removeItem(at:directory)
        }
    }

    private func project() async throws -> Workspace {
        let result = try await ProjectStore(documents:directory).create("demo")
        return try Workspace(result.url)
    }

    func testSynchronizationIsReviewedAndLocked() async throws {
        let ws = try await project()
        var git = GitHubTools.Operations()
        git.origin = { _ in "https://github.com/example/hello.git" }
        git.branch = { _ in "topic" }
        git.head = { _ in self.commit }
        var log = [String]()
        git.transfer = { root, operation, repository, branch, token in
            XCTAssertEqual(root,ws.root)
            XCTAssertEqual(repository,self.repo)
            XCTAssertEqual(branch,operation == "fetch" ? "" : "topic")
            XCTAssertEqual(token,"fixture")
            log.append("transfer")
            return "success"
        }
        for operation in ["fetch","push","pull"] {
            log = []
            let value = try await GitHubTools.run("github_" + operation,[:],workspace:ws,token:{
                log.append("token"); return "fixture"
            },review:{ item in
                log.append("review")
                XCTAssertTrue(item.detail.contains(self.repo))
                if operation != "fetch" {
                    XCTAssertTrue(item.detail.contains("origin/topic"))
                    XCTAssertTrue(item.detail.contains(self.commit))
                }
                XCTAssertFalse(item.detail.contains("fixture"))
                return ""
            },git:git)
            XCTAssertEqual(log,["review","token","transfer"])
            XCTAssertFalse(value.contains("fixture"))
            let result = try object(value)
            XCTAssertEqual(result["operation"] as? String,operation)
            if operation == "push" { XCTAssertEqual(result["commit"] as? String,commit) }
        }
    }

    func testChangedOriginBranchOrCommitAbortsPush() async throws {
        let ws = try await project()
        for key in ["origin","branch","commit"] {
            var reviewed = false
            var git = GitHubTools.Operations()
            git.origin = { _ in reviewed && key == "origin" ? "other/project" : self.repo }
            git.branch = { _ in reviewed && key == "branch" ? "other" : "main" }
            git.head = { _ in reviewed && key == "commit" ? String(repeating:"0",count:40) : self.commit }
            git.transfer = { _,_,_,_,_ in XCTFail("Changed target"); return "" }
            do {
                _ = try await GitHubTools.run("github_push",[:],workspace:ws,token:{ "fixture" },
                                                review:{ _ in reviewed = true; return "" },git:git)
                XCTFail("Unexpected success")
            } catch {
                XCTAssertTrue(reviewed)
                XCTAssertTrue(error.localizedDescription.contains("变化"))
            }
        }
    }

    func testRejectionsAndInvalidArgumentsNeverReachNetwork() async throws {
        let ws = try await project()
        var git = GitHubTools.Operations()
        git.origin = { _ in self.repo }
        git.branch = { _ in "main" }
        git.head = { _ in self.commit }
        git.transfer = { _,_,_,_,_ in XCTFail("Network"); return "" }
        git.get = { _,_ in XCTFail("API"); return Data() }
        git.clone = { _,_,_,_ in XCTFail("Clone"); return ws.root }
        let invalid: [(String,Object)] = [
            ("github_push",["force":true]), ("github_push",["token":"fixture"]),
            ("github_fetch",["repository":"other/repo"]), ("github_pull",["branch":"other"]),
            ("github_repo",["repository":"https://fixture@github.com/example/hello"]),
            ("github_branches",["page":0]), ("github_branches",["page":false]),
            ("github_clone",["repository":repo,"project_name":"../other"]),
            ("github_clone",["repository":repo,"project_name":"new\nfake"])
        ]
        let denied: [(String,Object)] = GitHubTools.specs().map { tool in
            let name = tool["name"] as! String
            return (name, name == "github_clone" ? ["repository":repo] : [:])
        }
        XCTAssertEqual(denied.count,7)
        for (index,item) in (invalid + denied).enumerated() {
            var prompted = false
            do {
                _ = try await GitHubTools.run(item.0,item.1,workspace:ws,token:{
                    XCTFail("Credential requested"); return ""
                },review:{ _ in prompted = true; return nil },git:git)
                XCTFail("Unexpected approval")
            } catch {
                XCTAssertFalse(error.localizedDescription.contains("fixture"))
                XCTAssertEqual(prompted,index >= invalid.count)
            }
        }
    }

    func testCloneCreatesSiblingWithoutSessionSwitchAndMetadataIsFiltered() async throws {
        let ws = try await project()
        var git = GitHubTools.Operations()
        git.clone = { store,repository,project,token in
            XCTAssertEqual(token,"")
            XCTAssertEqual(repository.slug,self.repo)
            XCTAssertEqual(project,"hello")
            let resolved = try Workspace(store.open("demo"))
            XCTAssertEqual(resolved.root.path,ws.root.path)
            XCTAssertEqual(store.root.lastPathComponent,"项目")
            return store.root.appendingPathComponent(project)
        }
        let value = try await GitHubTools.run("github_clone",["repository":repo],workspace:ws,
                                               token:{ "" },review:{ _ in "" },git:git)
        XCTAssertEqual(try object(value)["current_project"] as? String,"demo")
        XCTAssertEqual(try object(value)["new_project"] as? String,"hello")
        git.origin = { _ in self.repo }
        git.get = { path,token in
            XCTAssertEqual(token,"fixture")
            if path == "/repos/example/hello" {
                return Data(#"{"full_name":"example/hello","private":true,"default_branch":"main","archived":false,"other":"hidden"}"#.utf8)
            }
            XCTAssertEqual(path,"/repos/example/hello/branches?per_page=30&page=2")
            return Data(#"[{"name":"test","commit":{"sha":"hash","url":"hidden"},"protected":true}]"#.utf8)
        }
        for action in ["github_branches","github_repo"] {
            let args: Object = action == "github_branches" ? ["page":2] : ["repository":repo]
            let response = try await GitHubTools.run(action,args,workspace:ws,token:{ "fixture" },review:{ _ in "" },git:git)
            XCTAssertFalse(response.contains("hidden"))
            XCTAssertFalse(response.contains("fixture"))
            let result = try object(response)
            XCTAssertEqual(result["repository"] as? String,repo)
            if action == "github_branches" { XCTAssertEqual((result["branches"] as? [Object])?.first?["name"] as? String,"test") }
            else { XCTAssertEqual(result["default_branch"] as? String,"main") }
        }
    }

    #if SAUGER_NATIVE_GIT
    func testRealGitHeadMustMatchApproval() async throws {
        let ws = try await project()
        let author = GitAuthor(name:"Tester",email:"test@example.org")
        _ = try GitOperations.remote(ws.root,"set-origin",repository:repo)
        _ = try RepositoryReport.action(ws.root,"add","README.md")
        _ = try RepositoryReport.action(ws.root,"commit","one",author:author)
        let head = try RepositoryReport.action(ws.root,"head-oid")
        XCTAssertEqual(head.count,40)
        var git = GitHubTools.Operations()
        git.transfer = { _,_,_,_,_ in XCTFail("No upload after commit changed"); return "" }
        do {
            _ = try await GitHubTools.run("github_push",[:],workspace:ws,token:{ "fixture" },review:{ item in
                XCTAssertTrue(item.detail.contains(head))
                do {
                    try "updated".write(to:ws.url("README.md"),atomically:true,encoding:.utf8)
                    _ = try RepositoryReport.action(ws.root,"add","README.md")
                    _ = try RepositoryReport.action(ws.root,"commit","two",author:author)
                } catch { XCTFail(error.localizedDescription) }
                return ""
            },git:git)
            XCTFail("Unexpected push")
        } catch { XCTAssertTrue(error.localizedDescription.contains("变化")) }
    }
    #endif
}

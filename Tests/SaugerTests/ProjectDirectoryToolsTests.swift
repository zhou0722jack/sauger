import Foundation
import XCTest
@testable import SaugerCore

final class ProjectDirectoryToolsTests: XCTestCase {
    private var documents: URL!
    private var store: ProjectStore!

    override func setUpWithError() throws {
        documents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store = try ProjectStore(documents: documents)
    }

    override func tearDownWithError() throws {
        if let documents, FileManager.default.fileExists(atPath: documents.path) {
            try FileManager.default.removeItem(at: documents)
        }
    }

    private func makeFolder(_ name: String) throws -> URL {
        let url = store.root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func makeGitProject(_ name: String, head: String) async throws -> URL {
        let url = try await store.create(name).url
        let gitDir = try XCTUnwrap(ProjectLayout.descriptor(for: url).gitDirURL)
        try Data(head.utf8).write(to: gitDir.appendingPathComponent("HEAD"), options: .atomic)
        return url
    }

    func testSpecsExposeExpectedTools() {
        let specs = ProjectDirectoryTools.specs()
        let names = specs.compactMap { $0["name"] as? String }
        XCTAssertEqual(names, ["project_list", "project_search", "project_show"])
        for spec in specs {
            XCTAssertEqual(spec["type"] as? String, "function")
            let parameters = spec["parameters"] as? Object
            XCTAssertEqual(parameters?["additionalProperties"] as? Bool, false)
        }
    }

    func testListDistinguishesKindsBranchesPagingAndHidesPaths() async throws {
        _ = try await makeGitProject("alpha", head: "ref: refs/heads/main\n")
        _ = try await makeGitProject("beta", head: "ref: refs/heads/feature/login\n")
        _ = try await makeGitProject("detached", head: String(repeating: "a", count: 40) + "\n")
        _ = try makeFolder("notes")
        let gitfile = try makeFolder("linked-gitfile")
        try Data("gitdir: ../outside\n".utf8).write(to: gitfile.appendingPathComponent(".git"))

        var reviewedDetail = ""
        let raw = try await ProjectDirectoryTools.run(
            "project_list",
            ["offset": 0, "limit": 2],
            store: store,
            current: "alpha",
            review: { item in
                reviewedDetail = item.detail
                return "ok"
            }
        )
        XCTAssertFalse(reviewedDetail.contains(store.root.path))
        XCTAssertFalse(raw.contains(store.root.path))
        XCTAssertTrue(reviewedDetail.contains("beta"))
        XCTAssertTrue(reviewedDetail.contains("feature/login"))

        let page1 = try object(raw)
        XCTAssertEqual(page1["total"] as? Int, 5)
        XCTAssertEqual(page1["has_more"] as? Bool, true)
        XCTAssertEqual(page1["next_offset"] as? Int, 2)
        let items1 = try XCTUnwrap(page1["projects"] as? [Object])
        XCTAssertEqual(items1.compactMap { $0["id"] as? String }, ["alpha", "beta"])
        XCTAssertEqual(items1[0]["kind"] as? String, "git")
        XCTAssertEqual(items1[0]["is_git"] as? Bool, true)
        XCTAssertEqual(items1[0]["current"] as? Bool, true)
        XCTAssertEqual(items1[0]["branch"] as? String, "main")
        XCTAssertEqual(items1[1]["branch"] as? String, "feature/login")

        let onlyFoldersRaw = try await ProjectDirectoryTools.run(
            "project_list",
            ["kind": "folder"],
            store: store,
            current: "alpha",
            review: { _ in "ok" }
        )
        let onlyFolders = try object(onlyFoldersRaw)
        XCTAssertEqual((onlyFolders["projects"] as? [Object])?.compactMap { $0["id"] as? String }, ["notes"])

        let detachedRaw = try await ProjectDirectoryTools.run(
            "project_show",
            ["id": "detached"],
            store: store,
            current: "alpha",
            review: { _ in "ok" }
        )
        let detached = try object(detachedRaw)
        XCTAssertEqual(detached["is_git"] as? Bool, true)
        XCTAssertEqual(detached["detached"] as? Bool, true)
        XCTAssertNil(detached["branch"])

        let gitfileRaw = try await ProjectDirectoryTools.run(
            "project_show",
            ["id": "linked-gitfile"],
            store: store,
            current: "alpha",
            review: { _ in "ok" }
        )
        let gitfileInfo = try object(gitfileRaw)
        XCTAssertEqual(gitfileInfo["kind"] as? String, "git")
        XCTAssertNil(gitfileInfo["branch"])
        XCTAssertNil(gitfileInfo["detached"])
    }

    func testCurrentProjectSkipsReviewAndOtherRequiresReview() async throws {
        _ = try await makeGitProject("current-app", head: "ref: refs/heads/main\n")
        _ = try makeFolder("other-app")

        let selfRaw = try await ProjectDirectoryTools.run(
            "project_show",
            ["id": "current-app"],
            store: store,
            current: "current-app",
            review: { _ in
                XCTFail("Current project should not require review")
                return nil
            }
        )
        let selfInfo = try object(selfRaw)
        XCTAssertEqual(selfInfo["id"] as? String, "current-app")
        XCTAssertEqual(selfInfo["current"] as? Bool, true)

        var deniedPrompted = false
        do {
            _ = try await ProjectDirectoryTools.run(
                "project_show",
                ["id": "other-app"],
                store: store,
                current: "current-app",
                review: { item in
                    deniedPrompted = true
                    XCTAssertTrue(item.detail.contains("other-app"))
                    XCTAssertFalse(item.detail.contains(self.store.root.path))
                    return nil
                }
            )
            XCTFail("Expected denial")
        } catch {
            XCTAssertTrue(deniedPrompted)
        }

        // Exact case-sensitive ID matching and anti-oracle review for missing ID.
        var missingDeniedPrompted = false
        do {
            _ = try await ProjectDirectoryTools.run(
                "project_show",
                ["id": "OTHER-APP"],
                store: store,
                current: "current-app",
                review: { _ in
                    missingDeniedPrompted = true
                    return nil
                }
            )
            XCTFail("Expected denial")
        } catch {
            XCTAssertTrue(missingDeniedPrompted)
            XCTAssertTrue(error.localizedDescription.contains("拒绝"))
        }

        do {
            _ = try await ProjectDirectoryTools.run(
                "project_show",
                ["id": "OTHER-APP"],
                store: store,
                current: "current-app",
                review: { _ in "ok" }
            )
            XCTFail("Expected case mismatch not found")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("找不到"))
        }
    }

    func testSearchMatchesIDAndBranchAndOnlyProjectSkipsReview() async throws {
        _ = try await makeGitProject("solo", head: "ref: refs/heads/main\n")
        let soloSearch = try await ProjectDirectoryTools.run(
            "project_search",
            ["query": "SOL"],
            store: store,
            current: "solo",
            review: { _ in
                XCTFail("No other projects exist")
                return nil
            }
        )
        XCTAssertEqual((try object(soloSearch)["projects"] as? [Object])?.count, 1)

        _ = try await makeGitProject("other", head: "ref: refs/heads/topic/radar\n")
        let branchSearch = try await ProjectDirectoryTools.run(
            "project_search",
            ["query": "radar"],
            store: store,
            current: "solo",
            review: { item in
                XCTAssertTrue(item.detail.contains("other"))
                XCTAssertFalse(item.detail.contains(self.store.root.path))
                return "ok"
            }
        )
        let hits = try XCTUnwrap(try object(branchSearch)["projects"] as? [Object])
        XCTAssertEqual(hits.compactMap { $0["id"] as? String }, ["other"])
    }

    func testRejectsTraversalSeparatorsControlCharsAndInvalidArgs() async throws {
        _ = try makeFolder("valid")
        let badIDs = [
            "", ".", "..", "../outside", "..\\outside", "a/b", "a\\b",
            "a:b", ".hidden", "trail.", " lead", "trail ", "bad\nname",
            "bad\rname", "bad\tname", "bad\0name", "bad\u{202E}name"
        ]
        for id in badIDs {
            do {
                _ = try await ProjectDirectoryTools.run(
                    "project_show",
                    ["id": id],
                    store: store,
                    current: "valid",
                    review: { _ in
                        XCTFail("Invalid ID must fail before review: \(id.debugDescription)")
                        return "ok"
                    }
                )
                XCTFail("Accepted invalid ID: \(id.debugDescription)")
            } catch {
                XCTAssertTrue(error is Failure)
            }
        }

        let badCalls: [(String, Object)] = [
            ("project_list", ["limit": 0]),
            ("project_list", ["limit": 51]),
            ("project_list", ["offset": -1]),
            ("project_list", ["kind": "symlink"]),
            ("project_list", ["extra": "x"]),
            ("project_list", ["limit": false]),
            ("project_search", ["query": ""]),
            ("project_search", ["query": "../x"]),
            ("project_search", ["query": "a/b"]),
            ("project_search", ["query": "a\\b"]),
            ("project_search", ["query": "a:b"]),
            ("project_search", ["query": "a\nb"]),
            ("unknown", [:])
        ]
        for (name, args) in badCalls {
            do {
                _ = try await ProjectDirectoryTools.run(
                    name,
                    args,
                    store: store,
                    current: "valid",
                    review: { _ in
                        XCTFail("Invalid call must fail before review: \(name)")
                        return "ok"
                    }
                )
                XCTFail("Accepted invalid call: \(name)")
            } catch {
                XCTAssertTrue(error is Failure)
            }
        }
    }

    func testInvalidHeadNeverEchoesRawContent() async throws {
        _ = try await makeGitProject("bad-head", head: "secret-token-value\n")
        _ = try await makeGitProject("bad-ref", head: "ref: refs/heads/../escape\n")
        for id in ["bad-head", "bad-ref"] {
            let raw = try await ProjectDirectoryTools.run(
                "project_show",
                ["id": id],
                store: store,
                current: id,
                review: { _ in nil }
            )
            XCTAssertFalse(raw.contains("secret-token-value"))
            XCTAssertFalse(raw.contains("escape"))
            XCTAssertNil(try object(raw)["branch"])
        }
    }

    #if !os(Windows)
    func testRejectsAndSkipsSymlinks() async throws {
        let outside = documents.appendingPathComponent("outside-target", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        let symProject = store.root.appendingPathComponent("sym-project", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: symProject, withDestinationURL: outside)

        let headProject = try await makeGitProject("sym-head", head: "ref: refs/heads/main\n")
        let secret = documents.appendingPathComponent("secret-head")
        try Data("ref: refs/heads/leaked\n".utf8).write(to: secret)
        let headURL = try XCTUnwrap(ProjectLayout.descriptor(for: headProject).gitDirURL)
            .appendingPathComponent("HEAD")
        try FileManager.default.removeItem(at: headURL)
        try FileManager.default.createSymbolicLink(at: headURL, withDestinationURL: secret)

        // Also cover a legacy .git/HEAD symlink.
        let legacyHeadProject = store.root.appendingPathComponent("sym-head-legacy", isDirectory: true)
        let legacyGitDir = legacyHeadProject.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyGitDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: legacyGitDir.appendingPathComponent("HEAD"),
            withDestinationURL: secret
        )

        do {
            _ = try await ProjectDirectoryTools.run(
                "project_show",
                ["id": "sym-project"],
                store: store,
                current: "sym-head",
                review: { _ in
                    XCTFail("Symlink must fail before review")
                    return "ok"
                }
            )
            XCTFail("Expected symlink rejection")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("符号链接"))
        }

        let listRaw = try await ProjectDirectoryTools.run(
            "project_list",
            [:],
            store: store,
            current: "sym-head",
            review: { _ in "ok" }
        )
        let ids = (try object(listRaw)["projects"] as? [Object])?.compactMap { $0["id"] as? String }
        XCTAssertEqual(ids, ["sym-head", "sym-head-legacy"])
        XCTAssertFalse(listRaw.contains("leaked"))
    }
    #endif
}

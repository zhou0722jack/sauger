import Foundation
import XCTest
@testable import SaugerCore

final class BotDeliveryArtifactTests: XCTestCase {
    private let fm = FileManager.default
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let path = "IPA/NativeBuild-20000000-0000-4000-8000-000000000011/Sauger-unsigned.ipa"
    private var container: URL { base.appendingPathComponent("项目/Delivery") }
    private var file: URL { container.appendingPathComponent(path) }
    private let bot = BotIdentity(name:"Artifacts")
    private var tools: LocalTools!
    private var store: BotStore { BotStore(directory:base) }
    private var card: BotItem { get throws { try XCTUnwrap(BotItems.list(botID:bot.id,store:store).first) } }

    private func makeWorkspace(_ project: URL) throws -> Workspace {
        let main = project.appendingPathComponent("main")
        try fm.createDirectory(at:main,withIntermediateDirectories:true)
        try fm.createDirectory(at:project.appendingPathComponent("git/objects"),withIntermediateDirectories:true)
        try Data("ref: refs/heads/main\n".utf8).write(to:project.appendingPathComponent("git/HEAD"))
        try Data(ProjectLayout.containerGitPointer.utf8).write(to:main.appendingPathComponent(".git"))
        try fm.createDirectory(at:project.appendingPathComponent(path).deletingLastPathComponent(),withIntermediateDirectories:true)
        XCTAssertEqual(ProjectLayout.descriptor(for:main).layout,.containerGit)
        return try Workspace(main)
    }

    private func open(_ ws: Workspace) throws {
        let agent = Agent(connection:try Connection("https://example.invalid",model:"test",key:"mock"))
        let runtime = try BotRuntime(bot:bot,agent:agent,root:ws.root,store:store,documentsDirectory:base,
            conversation:"delivery",expectedRootFingerprint:BotWorkspace.directoryFingerprint(ws.root))
        tools = LocalTools(workspace:ws,shell:Shell(root:ws.root,enabled:false),review:{ _ in "yes" },emit:{ _ in })
        tools.features = try TurnTools(agent:agent,tools:tools,autonomous:false,botRuntime:runtime,memoryDirectory:base) { "" }
    }

    override func setUpWithError() throws {
        let workspace = try makeWorkspace(container)
        try store.upsert(bot)
        try open(workspace)
    }

    override func tearDownWithError() throws { try fm.removeItem(at:base) }

    @discardableResult private func call(_ name: String, _ args: Object = [:]) async throws -> Object {
        var args = args
        if name != "item_create" {
            let current = try card
            args["item_id"] = current.id
            if name != "item_show" { args["revision"] = current.revision }
        }
        let output = try await tools.run(name,args)
        return try object(XCTUnwrap(output as? String))
    }

    private func begin() async throws -> Object {
        try await call("item_create",["title":"交付","key":"artifact"])
        try await call("item_start")
        try await call("item_goal",["name":"IPA","criterion":"核对版本","steps":"检查摘要","level":"inspection"])
        return ["goal_id":try XCTUnwrap(card.delivery?.goals.first?.id),"level":"inspection",
                "passed":true,"evidence":"已检查文件","file":path]
    }

    private func denied(_ name: String, _ args: Object = [:]) async throws {
        let before = try card
        do { try await call(name,args); XCTFail("Unexpected success: \(name)") } catch {}
        XCTAssertEqual(try card,before)
    }

    func testPinnedIPAAfterRestartCrossProjectSameLengthReplacementAndDeletion() async throws {
        let digest: String
        if let source = ProcessInfo.processInfo.environment["SAUGER_TEST_IPA"] {
            try fm.copyItem(at:URL(fileURLWithPath:source),to:file)
            digest = try XCTUnwrap(ProcessInfo.processInfo.environment["SAUGER_TEST_IPA_SHA256"])
        } else {
            let bytes = Data(repeating:0x50,count:2048)
            try bytes.write(to:file)
            digest = NativeZip.digest(bytes)
        }
        let size = try XCTUnwrap(fm.attributesOfItem(atPath:file.path)[.size] as? NSNumber).int64Value
        let ws = tools.workspace
        var check = try await begin()
        check["expected_sha256"] = digest
        try await call("item_link",["kind":"file","value":path,"expected_sha256":digest])
        try await call("item_check",check)

        // Re-open the store, runtime and workspace. No process-local link registry is needed.
        try open(Workspace(ws.root))
        let linked = try XCTUnwrap(card.delivery?.files.first)
        XCTAssertEqual(linked.artifact?.sha256,digest)
        XCTAssertEqual(linked.size,size)
        XCTAssertEqual(try card.delivery?.goals.first?.checks.last?.file?.artifact,linked.artifact)
        let shown = try await call("item_show")
        let receipt = try XCTUnwrap((shown["artifacts"] as? [Object])?.first)
        XCTAssertEqual(receipt["sha256"] as? String,digest)
        XCTAssertEqual((receipt["bytes"] as? NSNumber)?.int64Value,size)
        XCTAssertEqual(receipt["current"] as? Bool,true)
        XCTAssertEqual(shown["gaps"] as? [String],[])
        let copy = try linked.snapshot(in:ws)
        defer { copy.cleanup() }
        XCTAssertEqual(copy.fileName,file.lastPathComponent)
        XCTAssertTrue(fm.contentsEqual(atPath:copy.url.path,andPath:file.path))

        for project in ["Other", "elsewhere/Delivery"] {
            let other = base.appendingPathComponent(project)
            let otherWS = try makeWorkspace(other)
            try fm.copyItem(at:file,to:other.appendingPathComponent(path))
            XCTAssertFalse(linked.current(in:otherWS))
            XCTAssertThrowsError(try linked.snapshot(in:otherWS))
            XCTAssertThrowsError(try BotDelivery.complete(card,workspace:otherWS,store:store))
        }
        let handle = try FileHandle(forUpdating:file)
        try handle.seek(toOffset:1024)
        let byte = try XCTUnwrap(handle.read(upToCount:1)?.first)
        try handle.seek(toOffset:1024)
        try handle.write(contentsOf:Data([byte ^ 1]))
        try handle.close()
        try fm.setAttributes([.modificationDate:linked.modified],ofItemAtPath:file.path)
        XCTAssertEqual((try fm.attributesOfItem(atPath:file.path)[.size] as? NSNumber)?.int64Value,size)
        try open(Workspace(ws.root))
        let stale = try await call("item_show")
        XCTAssertEqual((stale["artifacts"] as? [Object])?.first?["current"] as? Bool,false)
        XCTAssertFalse(try XCTUnwrap(stale["gaps"] as? [String]).isEmpty)
        XCTAssertThrowsError(try linked.snapshot(in:ws))
        try await denied("item_check",check)
        try await denied("item_complete")
        try fm.removeItem(at:file)
        try await denied("item_complete")
        XCTAssertThrowsError(try linked.snapshot(in:ws))
        XCTAssertEqual(try card.status,.working)
    }

    func testTextCannotReplaceReceiptAndNewVersionNeedsRecheck() async throws {
        try Data("v1".utf8).write(to:file)
        let check = try await begin()
        var text = check
        text["file"] = nil
        text["evidence"] = "\(path) 2 \(NativeZip.digest(Data("v1".utf8)))"
        try await denied("item_check",text)
        // A pre-upgrade check may already contain the textual fallback.
        try BotItems.mutate(card.id,revision:card.revision,store:store) { item in
            item.delivery?.goals[0].checks.append(.init(date:Date(),level:.inspection,passed:true,
                evidence:try XCTUnwrap(text["evidence"] as? String),file:nil))
            try item.record(.comment,"旧版文字验收")
        }
        XCTAssertEqual(try card.delivery?.goals[0].checks.count,1)
        try await denied("item_complete")
        let link: Object = ["kind":"file","value":path]
        try await call("item_link",link)
        try await call("item_check",check)
        try Data("v2".utf8).write(to:file)
        try await denied("item_check",check)
        try await call("item_link",link)
        try await denied("item_complete")
        try await call("item_check",check)
        XCTAssertEqual(try card.delivery?.files.count,1)
        try await call("item_complete")
        XCTAssertEqual(try card.status,.done)
    }

    func testArtifactBoundaryAndLegacyFileDecoding() throws {
        let ws = tools.workspace
        try Data("v1".utf8).write(to:file)
        let ordinary = ws.root.appendingPathComponent("notes")
        try Data("notes".utf8).write(to:ordinary)
        let old = try BotDelivery.File("notes",in:ws)
        let decoded = try JSONDecoder().decode(BotDelivery.File.self,from:JSONEncoder().encode(old))
        XCTAssertNil(decoded.artifact)
        XCTAssertTrue(decoded.current(in:ws))
        XCTAssertThrowsError(try BotDelivery.File.evidence(path,in:Workspace(ws.root,mode:.botIsolated)))
        for value in ["../"+path,file.path,"git/HEAD","IPA/outside.ipa","IPA/NativeBuild-invalid/name.ipa",
                      path + "/../other.ipa",path.replacingOccurrences(of:".ipa",with:".txt")] {
            XCTAssertThrowsError(try BotDelivery.File.evidence(value,in:ws),value)
        }
        let backup = container.appendingPathComponent("other.ipa")
        try fm.moveItem(at:file,to:backup)
        try fm.createSymbolicLink(at:file,withDestinationURL:backup)
        XCTAssertThrowsError(try BotDelivery.File.evidence(path,in:ws))
        try fm.removeItem(at:file)
        try fm.linkItem(at:backup,to:file)
        XCTAssertThrowsError(try BotDelivery.File.evidence(path,in:ws))
    }
}

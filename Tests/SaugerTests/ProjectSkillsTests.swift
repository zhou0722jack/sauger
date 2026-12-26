import XCTest
@testable import SaugerCore

final class ProjectSkillsTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var ws: Workspace { get throws { try Workspace(root) } }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at:root) }

    private func write(_ key:String, _ text:String) throws {
        let file = try ws.url(key)
        try FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
        try Data(text.utf8).write(to:file)
    }

    func testCatalogReadAndScope() throws {
        let workspace = try ws
        XCTAssertTrue(try ProjectSkills.guidance(workspace).isEmpty)
        try ProjectSkills.save(.instructions,in:workspace,original:nil,text:"Use small patches.")
        let raw = "---\r\nname: review\r\ndescription: >-\r\n  Inspect changes\r\n  for correctness\r\n---\r\nDo not echo this full body."
        try ProjectSkills.save(.skill("review"),in:workspace,original:nil,text:raw)
        try ProjectSkills.save(.skill("test"),in:workspace,original:nil,text:"# 测试\n运行测试")
        let guidance = try ProjectSkills.guidance(workspace)
        XCTAssertTrue(guidance.contains("Use small patches."))
        XCTAssertTrue(guidance.contains("$review — Inspect changes for correctness"),guidance)
        XCTAssertTrue(guidance.contains("$test — 测试"))
        XCTAssertFalse(guidance.contains("full body"))
        let specs = ProjectSkills.specs()
        XCTAssertEqual(Set(specs.compactMap { $0["name"] as? String }),["list_skills","read_skill","read_agents"])
        let read = try ProjectSkills.run("read_skill",["name":"review"],workspace:workspace)
        XCTAssertTrue(read.hasSuffix(raw))
        XCTAssertTrue(try ProjectSkills.run("list_skills",[:],workspace:workspace).contains("$test"))
        try write("Sources/AGENTS.md","Default")
        try write("Sources/AGENTS.override.md","Specific")
        try write("Sources/UI/AGENTS.md","UI rules")
        let instructions = try ProjectSkills.run("read_agents",["path":"Sources/UI/New.swift"],workspace:workspace)
        XCTAssertFalse(instructions.contains("Default"))
        XCTAssertTrue(instructions.contains("Specific"))
        XCTAssertTrue(instructions.contains("UI rules"))
        XCTAssertEqual(try ProjectSkills.scopedInstructions(for:"Sources/UI/",in:workspace),instructions)
        XCTAssertFalse(try ProjectSkills.scopedInstructions(for:"Sources/Other.swift",in:workspace).contains("UI rules"))
        try write("Sources/AGENTS.override.md","   \n")
        XCTAssertTrue(try ProjectSkills.scopedInstructions(for:"Sources",in:workspace).contains("Default"))
    }

    func testSafeUpdatesAndDeleteOnlyDocument() throws {
        let doc = ProjectSkills.Document.skill("lint")
        let workspace = try ws
        try ProjectSkills.save(doc,in:workspace,original:nil,text:"first")
        try write(".agents/skills/lint/notes.md","keep")
        XCTAssertThrowsError(try ProjectSkills.save(doc,in:workspace,original:nil,text:"oops"))
        try ProjectSkills.save(doc,in:workspace,original:"first",text:"second")
        XCTAssertThrowsError(try ProjectSkills.save(doc,in:workspace,original:"first",text:nil))
        XCTAssertEqual(try ProjectSkills.open(doc,in:workspace),"second")
        try ProjectSkills.save(doc,in:workspace,original:"second",text:nil)
        XCTAssertNil(try ProjectSkills.open(doc,in:workspace))
        XCTAssertEqual(try workspace.read(".agents/skills/lint/notes.md"),"keep")
    }

    func testRejectInvalidOrLargeInputs() throws {
        let workspace = try ws
        for id in ["",".","..","../../outside","A/B",".git","bad\\file","bad\nfield",String(repeating:"x",count:65)] {
            XCTAssertThrowsError(try ProjectSkills.run("read_skill",["name":id],workspace:workspace))
            XCTAssertThrowsError(try ProjectSkills.save(.skill(id),in:workspace,original:nil,text:"test"))
        }
        for path in ["","/","../test",".git/config","x/./f",".env/file"] {
            XCTAssertThrowsError(try ProjectSkills.run("read_agents",["path":path],workspace:workspace))
        }
        let big = String(repeating:"界",count:25000)
        XCTAssertThrowsError(try ProjectSkills.save(.instructions,in:workspace,original:nil,text:big))
        try write(".agents/skills/bad/SKILL.md",big)
        XCTAssertEqual(try ProjectSkills.catalog(workspace).skipped,1)
        XCTAssertThrowsError(try ProjectSkills.run("read_skill",["name":"bad"],workspace:workspace))
        try write("AGENTS.md",String(repeating:"你",count:5000))
        let prompt = try ProjectSkills.guidance(workspace)
        XCTAssertLessThan(prompt.utf8.count,11000)
        XCTAssertFalse(prompt.contains("�"))
    }

    #if !os(Windows)
    func testSymlinksAndHardlinks() throws {
        let workspace = try ws
        try write("other.md","unexpected")
        let file = try workspace.url("other.md")
        let link = try workspace.url("AGENTS.md")
        try FileManager.default.createSymbolicLink(at:link,withDestinationURL:file)
        XCTAssertThrowsError(try ProjectSkills.open(.instructions,in:workspace))
        XCTAssertFalse(try ProjectSkills.guidance(workspace).contains("unexpected"))
        try FileManager.default.removeItem(at:link)
        try FileManager.default.linkItem(at:file,to:link)
        XCTAssertThrowsError(try ProjectSkills.open(.instructions,in:workspace))
        let folder = try workspace.url(".agents")
        try FileManager.default.createSymbolicLink(at:folder,withDestinationURL:root)
        XCTAssertThrowsError(try ProjectSkills.save(.skill("oops"),in:workspace,original:nil,text:"unsafe"))
    }
    #endif
}

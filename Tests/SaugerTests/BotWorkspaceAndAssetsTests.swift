import XCTest
import Foundation
@testable import SaugerCore

final class BotWorkspaceAndAssetsTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("sauger-bot-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    func testBundledOrcaMascotWebPAssetsAndLicense() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let mascotsDir = repoRoot.appendingPathComponent("App/BotMascots", isDirectory: true)
        XCTAssertEqual(BotAvatar.mascotIDs.count, 20)

        for id in BotAvatar.mascotIDs {
            let file = mascotsDir.appendingPathComponent("\(id).webp")
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "Missing mascot asset \(id).webp")
            let data = try Data(contentsOf: file)
            XCTAssertGreaterThan(data.count, 100, "Empty mascot \(id).webp")
            XCTAssertEqual(String(decoding: data[0..<4], as: UTF8.self), "RIFF", "\(id).webp RIFF header")
            XCTAssertEqual(String(decoding: data[8..<12], as: UTF8.self), "WEBP", "\(id).webp WEBP header")
        }

        let license = mascotsDir.appendingPathComponent("Orca-Bot-Assets-LICENSE.txt")
        let licenseText = try String(contentsOf: license, encoding: .utf8)
        XCTAssertTrue(licenseText.contains("MIT License"))
        XCTAssertTrue(licenseText.contains("Lovecast Inc."))
        XCTAssertTrue(licenseText.contains("235ed560e75b2806086421047dcf685b413a5a39"))
    }

    func testMascotAndLegacyEmojiAvatarCompatibility() throws {
        // Every mascot ID is valid and round-trips through BotIdentity validation & Codable.
        for id in BotAvatar.mascotIDs {
            let value = BotAvatar.mascotValue(id)
            XCTAssertEqual(BotAvatar.parse(value), .mascot(id))
            let bot = try BotIdentity(name: "Bot-\(id)", avatar: value, avatarColor: "#C9B8E8").validated()
            XCTAssertEqual(bot.avatar, value)
            XCTAssertEqual(bot.avatarColor, "#c9b8e8")
        }

        // Random shuffle always picks a different mascot.
        let current = BotAvatar.mascotValue("A1")
        for _ in 0..<20 {
            let next = BotAvatar.randomMascot(excluding: current)
            XCTAssertNotEqual(next, current)
            XCTAssertTrue(BotAvatar.isValid(next))
        }

        // Legacy BotIdentity JSON without avatarColor decodes cleanly.
        let legacyJSON = """
        {"id":"\(UUID().uuidString)","name":"旧机器人","avatar":"🤖","purpose":"兼容测试","model":"","effort":"automatic","enabled":true}
        """
        let decoded = try JSONDecoder().decode(BotIdentity.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(decoded.avatarColor)
        XCTAssertEqual(decoded.avatar, "🤖")
        XCTAssertNoThrow(try decoded.validated())

        // Invalid mascot IDs and color strings are rejected.
        for bad in ["mascot:", "mascot:ZZ", "mascot:../A1", "mascot:a1", "ABC", ""] {
            XCTAssertThrowsError(try BotIdentity(name: "Bad", avatar: bad).validated(), "Should reject \(bad)")
        }
        for badColor in ["blue", "#12345", "#1234567", "#zzzzzz"] {
            XCTAssertThrowsError(try BotIdentity(name: "BadColor", avatar: "mascot:A1", avatarColor: badColor).validated())
        }
    }

    func testTemplatesProvideMascotsAndDoNotAutoAuthorize() throws {
        let store = BotStore(directory: root)
        XCTAssertEqual(BotTemplates.all.count, 24)
        for template in BotTemplates.all {
            XCTAssertTrue(BotAvatar.isValidMascotID(template.mascotID))
            XCTAssertEqual(template.avatar, BotAvatar.mascotValue(template.mascotID))
            XCTAssertFalse(template.tagline.isEmpty)
            XCTAssertFalse(template.watches.isEmpty)
            XCTAssertFalse(template.reports.isEmpty)

            let draft = try template.draft().validated()
            try store.upsert(draft)
            // Applying a template must NEVER auto-grant connectors or create schedules.
            let connectors = try BotConnectors.load(botID: draft.id, store: store)
            XCTAssertEqual(connectors, BotConnectors(github: false, web: false))
            XCTAssertTrue(try BotSchedules(store: store).list(botID: draft.id).isEmpty)
            try store.deleteBot(draft.id)
        }
    }

    func testBotFilesStrictIsolationAndSecurity() throws {
        let store = BotStore(directory: root)
        let botA = BotIdentity(name: "Alpha", avatar: "mascot:A1")
        let botB = BotIdentity(name: "Beta", avatar: "mascot:B1")
        try store.upsert(botA)
        try store.upsert(botB)

        let filesA = try BotFiles(botID: botA.id, directory: root)
        let filesB = try BotFiles(botID: botB.id, directory: root)

        // Root lists canonical SOUL.md, MEMORY.md, bot.json, memory/, skills/.
        let rootNamesA = Set(try filesA.list(in: ".", bot: botA).map(\.name))
        XCTAssertTrue(Set(["SOUL.md", "MEMORY.md", "bot.json", "memory", "skills"]).isSubset(of: rootNamesA))

        // Writing SOUL.md syncs with BotDocuments and stays isolated from Bot B.
        try filesA.writeFile("SOUL.md", text: "Alpha persona")
        XCTAssertEqual(try BotDocuments(botID: botA.id, directory: root).read().soul, "Alpha persona")
        XCTAssertEqual(try BotDocuments(botID: botB.id, directory: root).read().soul, "")

        // bot.json is read-only.
        let meta = try filesA.readFile("bot.json", bot: botA)
        XCTAssertTrue(meta.readOnly)
        XCTAssertTrue(meta.text.contains("Alpha"))
        XCTAssertThrowsError(try filesA.writeFile("bot.json", text: "{}"))

        // Create folder and note inside Bot A; invisible to Bot B.
        _ = try filesA.createFolder("notes", in: ".")
        let notePath = try filesA.createFile("plan.md", in: "notes", initialContent: "secret plan for A")
        XCTAssertEqual(notePath, "notes/plan.md")
        XCTAssertEqual(try filesA.readFile("notes/plan.md").text, "secret plan for A")
        XCTAssertEqual(try filesA.list(in: ".", search: "plan").map(\.path), ["notes/plan.md"])
        XCTAssertTrue(try filesB.list(in: ".", search: "plan").isEmpty)
        XCTAssertThrowsError(try filesB.readFile("notes/plan.md"))

        // Memory count reflects MEMORY.md + files in memory/.
        XCTAssertEqual(try filesA.memoryFileCount(), 1)
        _ = try filesA.createFile("2026-12.md", in: "memory", initialContent: "- note")
        XCTAssertEqual(try filesA.memoryFileCount(), 2)

        // Path traversal & escaping attempts are blocked.
        for bad in ["../\(botB.id)/SOUL.md", "/etc/passwd", "notes/../../escape.md", "a\\b.md", ".."] {
            XCTAssertThrowsError(try filesA.readFile(bad), "Should block read \(bad)")
            XCTAssertThrowsError(try filesA.writeFile(bad, text: "x"), "Should block write \(bad)")
        }
        XCTAssertThrowsError(try filesA.createFile("../bad.md", in: "."))
        XCTAssertThrowsError(try filesA.delete("SOUL.md"))
        XCTAssertThrowsError(try filesA.delete("memory"))

        #if !os(Windows)
        // Symlink escaping Bot A's workspace must be rejected.
        let outside = root.appendingPathComponent("outside.txt")
        try Data("outside".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(
            at: filesA.root.appendingPathComponent("escape.md"),
            withDestinationURL: outside
        )
        XCTAssertThrowsError(try filesA.readFile("escape.md"))
        #endif

        // Deleting Bot A cleans up its workspace and preferences.
        var prefs = BotPreferences()
        prefs.staleDays = .seven
        prefs.whoCanAsk = .groupBots
        prefs.notifications.taskComplete = false
        try prefs.save(botID: botA.id, store: store)
        XCTAssertEqual(try BotPreferences.load(botID: botA.id, store: store), prefs)

        try store.deleteBot(botA.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: filesA.root.path))
        XCTAssertEqual(try BotPreferences.load(botID: botA.id, store: store), BotPreferences())
    }

    func testBotGroupAvatarValidationBoundsAndRestartPersistence() throws {
        let store = BotStore(directory: root)
        var created = [BotIdentity]()
        for i in 1...9 {
            let bot = BotIdentity(name: "Member\(i)", avatar: BotAvatar.mascotValue(BotAvatar.mascotIDs[i]))
            try store.upsert(bot)
            created.append(bot)
        }
        let groups = BotGroups(project: "Demo", endpoint: "https://relay.example.invalid/v1/responses", store: store)

        // Enforce 2...8 members.
        XCTAssertThrowsError(try groups.save(nil, name: "TooSmall", members: [created[0].id]))
        XCTAssertThrowsError(try groups.save(nil, name: "TooBig", members: created.map(\.id)))

        // Valid group with custom mascot avatar and valid group with composite (nil) avatar.
        let room1 = try groups.save(nil, name: "核心评审组", members: [created[0].id, created[1].id], avatar: "mascot:G1")
        let room2 = try groups.save(nil, name: "组合头像组", members: created.prefix(8).map(\.id), avatar: nil)
        XCTAssertEqual(room1.avatar, "mascot:G1")
        XCTAssertNil(room2.avatar)

        // Invalid group avatar rejected.
        XCTAssertThrowsError(try groups.save(nil, name: "BadAvatar", members: [created[0].id, created[1].id], avatar: "mascot:NOPE"))

        // Simulate app restart with a fresh BotStore and BotGroups instance.
        let reopened = BotGroups(project: "Demo", endpoint: "https://relay.example.invalid/v1/responses", store: BotStore(directory: root))
        let listed = try reopened.list()
        XCTAssertEqual(listed.count, 2)
        XCTAssertEqual(listed.first(where: { $0.id == room1.id })?.avatar, "mascot:G1")
        XCTAssertEqual(listed.first(where: { $0.id == room2.id })?.members.count, 8)
    }

    func testStaleItemEvaluationRespectsPlannedGracePeriod() {
        let now = Date()
        var working = BotItem(botID: UUID().uuidString, title: "Active")
        // Freshly created items are not stale under 5-day policy.
        XCTAssertFalse(BotPreferences.StaleDays.five.isStale(working, now: now))
        // After 6 days, a working/needsYou item is stale, while planned needs 15 days (3x).
        let sixDaysLater = now.addingTimeInterval(6 * 86_400)
        let sixteenDaysLater = now.addingTimeInterval(16 * 86_400)
        XCTAssertFalse(BotPreferences.StaleDays.five.isStale(working, now: sixDaysLater)) // default status is .planned
        XCTAssertTrue(BotPreferences.StaleDays.five.isStale(working, now: sixteenDaysLater))
        XCTAssertFalse(BotPreferences.StaleDays.never.isStale(working, now: sixteenDaysLater))
        working = BotItem(botID: UUID().uuidString, title: "Needs you", status: .needsYou)
        XCTAssertTrue(BotPreferences.StaleDays.five.isStale(working, now: sixDaysLater))
    }

    #if canImport(SQLite3)
    func testBotHomeChatSingleInstanceDraftAndSummary() throws {
        let db = try Journal(directory: root)
        let base = "Demo\nhttps://relay.example.invalid/v1/responses\ngpt-5"
        let botA = UUID().uuidString
        let botB = UUID().uuidString

        // Before opening, summary reports 0 chats and does NOT create an empty chat.
        let initialSummary = try BotChats.summary(db, base: base, botID: botA)
        XCTAssertEqual(initialSummary.chatCount, 0)
        XCTAssertNil(initialSummary.homeID)
        XCTAssertNil(try BotChats.home(db, base: base, botID: botA))

        // Opening Bot A twice returns the exact same home chat without duplicating.
        let open1 = try BotChats.open(db, base: base, botID: botA)
        try db.saveDraft("草稿 A", id: open1.id)
        try db.write(Entry("你", "你好 Bot A"), id: open1.id)

        let openB = try BotChats.open(db, base: base, botID: botB)
        try db.saveDraft("草稿 B", id: openB.id)

        let open2 = try BotChats.open(db, base: base, botID: botA)
        XCTAssertEqual(open1.id, open2.id)
        XCTAssertEqual(open2.draft, "草稿 A")
        XCTAssertEqual(try BotChats.list(db, base: base, botID: botA).count, 1)

        let summaryA = try BotChats.summary(db, base: base, botID: botA)
        XCTAssertEqual(summaryA.homeID, open1.id)
        XCTAssertEqual(summaryA.chatCount, 1)
        XCTAssertEqual(summaryA.preview, "你好 Bot A")
        XCTAssertNotNil(summaryA.latestModified)
    }
    #endif
}

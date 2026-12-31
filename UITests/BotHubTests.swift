import XCTest

final class ZZBotHubTests: XCTestCase {
    @MainActor
    func testCreateBotDirectToChatRightPanelAndSettings() {
        continueAfterFailure = false
        let app = XCUIApplication()
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        app.launch()

        func find(_ id: String, timeout: TimeInterval = 25) -> XCUIElement {
            let result = app.descendants(matching: .any)[id].firstMatch
            XCTAssertTrue(result.waitForExistence(timeout: timeout), id)
            return result
        }

        // 1. Bots "+" menu offers New Bot & New Group without jumping straight to management.
        find("bots-add-menu").tap()
        find("bots-new-bot").tap()

        // New Bot sheet must NOT include "从其他应用导入" or "从链接创建".
        XCTAssertTrue(app.buttons["new-bot-use-template"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["从其他应用导入"].exists)
        XCTAssertFalse(app.staticTexts["从链接创建"].exists)

        // Shuffle avatar and open template picker to verify search/category/preview/apply.
        find("new-bot-shuffle-avatar").tap()
        find("new-bot-use-template").tap()
        let templateRow = find("template-picker-row-pull-request-review")
        templateRow.tap()
        find("bot-template-apply-pull-request-review").tap()

        // Template prefills name & purpose and remains editable.
        let nameField = app.textFields["new-bot-name"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 10))
        nameField.tap()
        let suffix = String(UUID().uuidString.prefix(5))
        nameField.typeText(" " + suffix)

        let createButton = find("new-bot-create")
        XCTAssertTrue(createButton.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        createButton.tap()

        // 2. Creating a Bot lands DIRECTLY in its chat (NOT settings or BotHub dashboard).
        XCTAssertTrue(find("bot-panel-toggle").exists)
        XCTAssertFalse(app.buttons["bot-home-chat"].exists)

        // 3. Toggle right Bot panel: Items / Chats / Files tabs and in-panel Settings + Back.
        find("bot-panel-toggle").tap()
        _ = find("bot-panel-root")
        find("bot-panel-tab-聊天").tap()
        _ = find("bot-panel-chats-search")
        find("bot-panel-tab-文件").tap()
        _ = find("bot-panel-files-search")
        _ = find("bot-file-SOUL.md")

        // Enter Settings inside panel, verify grouped rows, then Back restores Files tab.
        find("bot-panel-settings").tap()
        _ = find("bot-settings-identity")
        _ = find("bot-settings-enabled")
        _ = find("bot-panel-delete")
        find("bot-panel-settings-back").tap()
        XCTAssertTrue(app.textFields["bot-panel-files-search"].waitForExistence(timeout: 10))

        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "BotDirectChatAndRightPanel"
        shot.lifetime = .keepAlways
        add(shot)

        // 4. Relaunch and verify clicking left sidebar Bot row opens chat directly.
        app.terminate()
        app.launch()
        let botRow = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'bot-row-' AND label CONTAINS %@", suffix))
            .firstMatch
        XCTAssertTrue(botRow.waitForExistence(timeout: 20))
        botRow.tap()
        XCTAssertTrue(find("bot-panel-toggle").exists)
        XCTAssertFalse(app.buttons["bot-home-chat"].exists)

        // The Bot is the only disclosure. Home is a selectable chat, even without workers.
        let home = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH 'sidebar-bot-chat-' AND label CONTAINS '主聊天'"
        )).firstMatch
        XCTAssertTrue(home.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH 'sidebar-bot-subagents-toggle-'"
        )).firstMatch.exists)
        botRow.tap()
        XCTAssertTrue(home.wait(for: \.exists, toEqual: false, timeout: 5))
        botRow.tap()
        XCTAssertTrue(home.waitForExistence(timeout: 5))
        home.tap()
        XCTAssertTrue(find("chat-input").exists)

        // 5. Verify New Group sheet enforces 2-8 Bot selection hint.
        find("bots-add-menu").tap()
        find("bots-new-group").tap()
        XCTAssertTrue(find("new-group-name").exists)
        XCTAssertFalse(find("new-group-create").isEnabled)
        find("new-group-cancel").tap()

        // 6. Verify Settings -> Dev Toolchain exposes iPhoneOS SDK 26.5 manual flow (no forced download).
        find("sidebar-3").tap()
        find("manage-tools").tap()
        _ = find("sdk-source-url")
        _ = find("sdk-source-sha256")
        _ = find("sdk-import")
        _ = find("sdk-download")
        find("toolchains-done").tap()
    }
}

import XCTest

final class ZZBotHubTests: XCTestCase {
    @MainActor
    func testCreateAndReopenBot() {
        continueAfterFailure = false
        let app = XCUIApplication()
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        func find(_ id:String) -> XCUIElement {
            let result = app.descendants(matching:.any)[id].firstMatch
            XCTAssertTrue(result.waitForExistence(timeout:30),id)
            return result
        }
        find("bots-manage").tap()
        find("bot-hub-new").tap()
        let field = app.textFields["bot-name"]
        XCTAssertTrue(field.waitForExistence(timeout:20))
        field.tap()
        let name = "Atlas-" + String(UUID().uuidString.prefix(5))
        field.typeText(name)
        let save = find("bot-save")
        XCTAssertTrue(save.wait(for:\.isEnabled,toEqual:true,timeout:12))
        save.tap()
        _ = find("bot-home-chat")
        let shot = XCTAttachment(screenshot:XCUIScreen.main.screenshot())
        shot.name = "BotCenter"
        shot.lifetime = .keepAlways
        add(shot)
        app.terminate()
        app.launch()
        find("bots-manage").tap()
        let bot = app.descendants(matching:.any).matching(NSPredicate(format:"identifier BEGINSWITH 'bot-open-' AND label CONTAINS %@", name)).firstMatch
        XCTAssertTrue(bot.waitForExistence(timeout:20))
        bot.tap()
        _ = find("bot-home-chat")
    }
}

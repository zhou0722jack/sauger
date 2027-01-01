import XCTest

final class WorkspaceChatTabUITests: XCTestCase {
    @MainActor
    func testIndependentTabsAndDraftsSurviveDividerDragAndRotation() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        device.orientation = .landscapeLeft
        defer { device.orientation = .portrait }
        let app = XCUIApplication()
        app.launchArguments += ["-model", "gpt-5", "-endpoint", "https://relay.invalid/v1/responses"]
        app.launch()

        func item(_ id: String) -> XCUIElement {
            let element = app.descendants(matching: .any)[id].firstMatch
            XCTAssertTrue(element.waitForExistence(timeout: 15), "Missing \(id)")
            return element
        }
        func input(_ index: Int) -> XCUIElement {
            let element = app.descendants(matching: .any).matching(identifier: "chat-input").element(boundBy: index)
            XCTAssertTrue(element.waitForExistence(timeout: 10))
            return element
        }
        func selected(_ pane: String) -> XCUIElement {
            let query = NSPredicate(format: "identifier BEGINSWITH %@ AND selected == YES", "chat-tab-" + pane + "-")
            let result = app.buttons.matching(query).firstMatch
            XCTAssertTrue(result.waitForExistence(timeout: 10))
            return result
        }
        func add(_ pane: String) {
            item("chat-tab-add-" + pane).tap()
            item("chat-tab-new-" + pane).tap()
        }

        item("sidebar-new-project").tap()
        let name = item("new-project-name")
        name.tap()
        name.typeText("Tabs" + UUID().uuidString.prefix(8))
        item("new-project-submit").tap()
        XCTAssertTrue(name.waitForNonExistence(timeout: 15))
        if !app.buttons["chat-tab-add-primary"].exists {
            item("workspace-menu").tap()
            item("sidebar-0").tap()
        }
        let left = selected("primary").identifier
        XCTAssertEqual(item(left).label, "Codex Chat")
        input(0).tap()
        input(0).typeText("primary draft")
        item("chat-tab-add-primary").tap()
        item("chat-tab-split").tap()
        let right = selected("secondary").identifier
        input(1).tap()
        input(1).typeText("secondary draft")
        add("secondary")
        XCTAssertNotEqual(selected("secondary").identifier, right)
        XCTAssertEqual(selected("primary").identifier, left)
        item(right).tap()
        XCTAssertEqual(input(1).value as? String, "secondary draft")
        add("primary")
        XCTAssertNotEqual(selected("primary").identifier, left)
        XCTAssertEqual(selected("secondary").identifier, right)
        item("chat-tab-close-primary").tap()
        XCTAssertEqual(selected("primary").identifier, left)
        XCTAssertEqual(input(0).value as? String, "primary draft")

        let divider = item("chat-split-divider")
        let original = divider.frame.midX
        let origin = divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        origin.press(forDuration: 0.2, thenDragTo: origin.withOffset(CGVector(dx: 55, dy: 0)))
        XCTAssertGreaterThan(divider.frame.midX, original + 10)
        XCTAssertEqual(input(0).value as? String, "primary draft")
        XCTAssertEqual(input(1).value as? String, "secondary draft")
        device.orientation = .portrait
        XCTAssertTrue(item("chat-tab-add-primary").isHittable)
        XCTAssertTrue(item("chat-tab-add-secondary").isHittable)
        XCTAssertFalse(item("chat-tabs-primary").frame.intersects(item("chat-tabs-secondary").frame))
        item("chat-tab-close-secondary").tap()
        XCTAssertEqual(selected("primary").identifier, left)
        XCTAssertEqual(input(0).value as? String, "primary draft")
    }
}

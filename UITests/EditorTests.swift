import XCTest

final class WorkspaceEditorTests: XCTestCase {
    @MainActor
    func testEditorAndTools() {
        continueAfterFailure = false
        let app = XCUIApplication()
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        app.launch()
        func element(_ id: String) -> XCUIElement {
            let e = app.descendants(matching:.any)[id].firstMatch
            XCTAssertTrue(e.waitForExistence(timeout:20),id)
            return e
        }
        func shot(_ name: String) {
            let image = XCTAttachment(screenshot:XCUIScreen.main.screenshot())
            image.name = name
            image.lifetime = .keepAlways
            add(image)
        }
        element("sidebar-1").tap()
        element("new-project").tap()
        let field = app.alerts.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout:10))
        field.tap()
        field.typeText("Atlas")
        app.alerts.buttons["创建"].firstMatch.tap()
        let editor = element("project-editor")
        XCTAssertTrue(editor.wait(for:\.isEnabled,toEqual:true,timeout:15))
        editor.tap()
        element("tree-open-README.md").tap()
        let source = element("code-editor")
        source.tap()
        source.typeText("Hello")
        XCTAssertTrue(app.staticTexts["未保存"].waitForExistence(timeout:10))
        element("editor-save").tap()
        XCTAssertTrue(app.staticTexts["已保存"].waitForExistence(timeout:10))
        element("editor-keyboard").tap()
        shot("ProjectEditor")
        element("editor-done").tap()
        element("project-editor").tap()
        element("tree-open-README.md").tap()
        let reopened = app.textViews["code-editor"]
        XCTAssertTrue(reopened.waitForExistence(timeout:12))
        XCTAssertTrue((reopened.value as? String)?.contains("Hello") == true)
        element("editor-done").tap()
        element("sidebar-3").tap()
        for (open,close) in [("agent-settings","agent-settings-done"),("manage-relays","relay-profile-close"),("usage-stats","usage-done"),("manage-tools","toolchains-done")] {
            let button = app.buttons[open]
            if !button.isHittable { app.swipeUp() }
            XCTAssertTrue(button.waitForExistence(timeout:12))
            button.tap()
            let done = element(close)
            if open == "agent-settings" {
                for (tool,exit) in [("open-skills","skills-close"),("open-search","web-settings-done"),("open-mcp","mcp-done")] {
                    element(tool).tap()
                    let back = element(exit)
                    back.tap()
                    XCTAssertTrue(back.waitForNonExistence(timeout:12))
                }
            }
            shot(open)
            done.tap()
            XCTAssertTrue(done.waitForNonExistence(timeout:12))
        }
    }
}

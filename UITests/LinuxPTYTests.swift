import XCTest

/// Run against an iSH-enabled build on a disposable simulator/device.
final class LinuxPTYTests: XCTestCase {
    @MainActor
    func testInteractiveTerminalAndSessionIsolation() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let device = XCUIDevice.shared
        device.orientation = .portrait
        defer { device.orientation = .portrait }
        app.launchArguments += ["-model", "Demo"]
        app.launch()
        func find(_ id: String) -> XCUIElement {
            let element = app.descendants(matching: .any)[id].firstMatch
            XCTAssertTrue(element.waitForExistence(timeout: 15), id)
            return element
        }
        func output(_ text: String) {
            let screen = find("linux-screen")
            let match = NSPredicate(format: "value CONTAINS %@", text)
            let done = XCTNSPredicateExpectation(predicate: match, object: screen)
            XCTAssertEqual(XCTWaiter.wait(for: [done], timeout: 10), .completed, text)
        }
        func press(_ id: String) {
            let key = find(id)
            for _ in 0..<3 where !key.isHittable {
                find("linux-key-right").swipeLeft()
            }
            key.tap()
        }

        find("sidebar-1").tap()
        find("new-project").tap()
        let field = find("new-project-name")
        field.tap()
        let name = "PTY" + UUID().uuidString.prefix(6)
        field.typeText(name)
        find("new-project-submit").tap()
        let project = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        XCTAssertTrue(project.waitForExistence(timeout: 10))
        find("project-terminal").tap()
        try XCTSkipUnless(app.buttons["linux-new"].waitForExistence(timeout: 5), "Requires bundled Alpine")
        find("linux-new").tap()
        find("linux-screen").tap()
        app.typeText("echo first")
        output("echo first") // PTY echo before Return
        find("linux-key-left").tap()
        app.typeText("X\n")
        output("\nfirsXt")
        find("linux-key-up").tap()
        output("echo firsXt")
        press("terminal-interrupt")
        app.typeText("touch unique-file\necho uni")
        find("linux-key-tab").tap()
        output("echo unique-file")
        app.typeText("\n")
        device.orientation = .landscapeLeft
        XCTAssertTrue(find("linux-screen").isHittable)
        XCTAssertTrue(find("linux-keyboard").isHittable)
        find("linux-park").tap()
        XCTAssertFalse(app.staticTexts["linux-screen"].exists)
        let restore = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'linux-attach-'")).firstMatch
        XCTAssertTrue(restore.waitForExistence(timeout: 10))
        let firstID = restore.identifier
        find("linux-new").tap()
        find("linux-screen").tap()
        app.typeText("echo second\n")
        output("\nsecond")
        XCTAssertFalse((find("linux-screen").value as? String ?? "").contains("unique-file"))
        press("terminal-eof")
        find(firstID).tap()
        output("unique-file")
        XCTAssertFalse((find("linux-screen").value as? String ?? "").contains("second"))
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "Linux PTY after restore"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        find("terminal-stop").tap()
        find("terminal-close").tap()

        // The chat split uses a different controller and a narrower grid.
        find("workspace-menu").tap()
        find("sidebar-0").tap()
        find("chat-actions").tap()
        find("palette-terminal").tap()
        find("linux-new").tap()
        let split = find("linux-screen")
        XCTAssertLessThan(split.frame.width, app.windows.firstMatch.frame.width * 0.65)
        split.tap()
        app.typeText("echo split-only\n")
        output("\nsplit-only")
        XCTAssertFalse((split.value as? String ?? "").contains("unique-file"))
        XCTAssertTrue(find("linux-keyboard").isHittable)
        find("terminal-stop").tap()
        find("terminal-close").tap()
    }
}

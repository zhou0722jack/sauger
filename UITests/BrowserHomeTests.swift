import XCTest

final class BrowserHomeTests: XCTestCase {
    @MainActor
    func testHomeAndNewTabHaveOneInputAndBrowsingMovesItToTheTop() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-model", "Demo"]
        app.launch()

        func tap(_ identifier: String) {
            let element = app.descendants(matching: .any)[identifier].firstMatch
            XCTAssertTrue(element.waitForExistence(timeout: 20), identifier)
            element.tap()
        }
        tap("workspace-menu")
        tap("sidebar-0")
        tap("chat-actions")
        tap("palette-browser")

        let home = app.textFields["browser-home-search"]
        let address = app.textFields["browser-address"]
        func checkHome() {
            XCTAssertTrue(home.waitForExistence(timeout: 10))
            XCTAssertTrue(home.isHittable)
            XCTAssertFalse(address.exists)
            XCTAssertFalse(app.staticTexts["常用站点"].exists)
            XCTAssertFalse(app.buttons["Bing"].exists)
            XCTAssertFalse(app.buttons["DuckDuckGo"].exists)
            XCTAssertFalse(app.buttons["维基百科"].exists)
        }

        checkHome()
        home.tap()
        home.typeText("Swift C++\n")
        // Only the navigation state matters here. The remote page need not load.
        XCTAssertTrue(address.waitForExistence(timeout: 10))
        XCTAssertFalse(home.exists)
        tap("browser-new-tab")
        checkHome()
        home.tap()
        home.typeText("example.org\n")
        XCTAssertTrue(address.waitForExistence(timeout: 10))
        XCTAssertFalse(home.exists)
        tap("browser-home")
        checkHome()
    }
}

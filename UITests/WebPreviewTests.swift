import XCTest

final class WebPreviewTests: XCTestCase {
    @MainActor
    func testLocalScriptsAndReload() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let project = app.descendants(matching:.any)["sidebar-1"].firstMatch
        XCTAssertTrue(project.waitForExistence(timeout:30))
        project.tap()
        app.buttons["new-project"].tap()
        let field = app.alerts.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout:10))
        field.tap()
        field.typeText("WebDemo")
        app.alerts.buttons["创建"].firstMatch.tap()
        let terminal = app.buttons["project-terminal"]
        XCTAssertTrue(terminal.wait(for:\.isEnabled,toEqual:true,timeout:15))
        terminal.tap()
        let input = app.textFields["terminal-input"]
        XCTAssertTrue(input.waitForExistence(timeout:10))
        input.tap()
        input.typeText("echo '<button id=b>Start</button><script src=main.js></script>' > index.html && echo 'b.onclick=()=>{b.innerText=\"Clicked\";console.error(\"Sample\")}' > main.js")
        app.buttons["terminal-run"].tap()
        XCTAssertTrue(app.buttons["terminal-run"].wait(for:\.isEnabled,toEqual:true,timeout:10))
        app.buttons["terminal-close"].tap()
        app.buttons["project-runner"].tap()
        let run = app.buttons["run-source"]
        XCTAssertTrue(run.wait(for:\.isEnabled,toEqual:true,timeout:15))
        run.tap()
        let start = app.webViews.buttons["Start"]
        XCTAssertTrue(start.waitForExistence(timeout:25))
        start.tap()
        XCTAssertTrue(app.webViews.buttons["Clicked"].waitForExistence(timeout:10))
        let log = app.staticTexts["web-logs"]
        XCTAssertTrue(log.waitForExistence(timeout:10))
        XCTAssertTrue(log.label.contains("Sample"))
        app.buttons["web-reload"].tap()
        XCTAssertTrue(start.waitForExistence(timeout:15))
    }
}

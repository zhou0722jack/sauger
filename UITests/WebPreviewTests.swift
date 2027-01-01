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
        let field = app.descendants(matching:.any)["new-project-name"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout:10))
        field.tap()
        field.typeText("WebDemo")
        let submit = app.descendants(matching:.any)["new-project-submit"].firstMatch
        XCTAssertTrue(submit.waitForExistence(timeout:10))
        submit.tap()
        let terminal = app.buttons["project-terminal"]
        XCTAssertTrue(terminal.wait(for:\.isEnabled,toEqual:true,timeout:15))
        terminal.tap()
        if app.buttons["linux-park"].waitForExistence(timeout: 8) { app.buttons["linux-park"].tap() }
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
        app.buttons["web-done"].tap()
        let done = app.buttons["runner-done"]
        XCTAssertTrue(done.waitForExistence(timeout:10))
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout:10))
        let http = app.buttons["project-http"]
        if !http.isHittable || http.frame.maxY > app.frame.height - 50 {
            app.buttons["project-runner"].swipeUp()
        }
        XCTAssertTrue(http.waitForExistence(timeout:12))
        XCTAssertTrue(http.wait(for:\.isHittable,toEqual:true,timeout:12))
        http.tap()
        let launch = app.descendants(matching:.any)["server-start"].firstMatch
        XCTAssertTrue(launch.waitForExistence(timeout:20))
        launch.tap()
        XCTAssertTrue(app.buttons["server-stop"].waitForExistence(timeout:12))
        XCTAssertTrue(start.waitForExistence(timeout:20))
        app.buttons["server-done"].tap()
        let database = app.buttons["project-sqlite"]
        XCTAssertTrue(database.waitForExistence(timeout:12))
        database.tap()
        let name = app.textFields["database-name"]
        XCTAssertTrue(name.waitForExistence(timeout:12))
        name.tap()
        name.typeText("local.db")
        app.buttons["database-create"].tap()
        XCTAssertTrue(app.descendants(matching:.any)["database-picker"].firstMatch.waitForExistence(timeout:12))
    }
}

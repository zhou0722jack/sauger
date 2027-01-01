import XCTest

final class ZRuntimeTests: XCTestCase {
    @MainActor
    func testNativeNodeAndLocalTools() {
        continueAfterFailure = false
        let app = XCUIApplication()
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        func element(_ id: String) -> XCUIElement {
            let view = app.descendants(matching:.any)[id].firstMatch
            XCTAssertTrue(view.waitForExistence(timeout:20),id)
            return view
        }
        element("sidebar-1").tap()
        element("new-project").tap()
        let field = element("new-project-name")
        field.tap()
        field.typeText("LocalTools")
        element("new-project-submit").tap()
        // Allow the new project to replace any previous selection.
        XCTAssertTrue(app.buttons.matching(NSPredicate(format:"label CONTAINS 'LocalTools'")).firstMatch.waitForExistence(timeout:10))
        element("project-terminal").tap()
        if app.buttons["linux-park"].waitForExistence(timeout: 8) { app.buttons["linux-park"].tap() }
        let input = element("terminal-input")
        input.tap()
        input.typeText("echo 'setTimeout(()=>console.log(process.version, 42),20)' > app.cjs")
        element("terminal-run").tap()
        XCTAssertTrue(app.buttons["terminal-run"].wait(for:\.isEnabled,toEqual:true,timeout:10))
        element("terminal-close").tap()
        element("project-runner").tap()
        let toggle = app.switches["runner-native-node"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout:15))
        toggle.coordinate(withNormalizedOffset:CGVector(dx:1,dy:0.5)).withOffset(CGVector(dx:-20,dy:0)).tap()
        element("run-source").tap()
        let trust = app.alerts.buttons["信任并运行"].firstMatch
        XCTAssertTrue(trust.waitForExistence(timeout:10))
        trust.tap()
        let ready = NSPredicate(format:"label CONTAINS 'v18.20.4 42'")
        let output = element("runner-output")
        let done = expectation(for:ready,evaluatedWith:output)
        wait(for:[done],timeout:30)
        let shot = XCTAttachment(screenshot:XCUIScreen.main.screenshot())
        shot.name = "NativeNode"
        shot.lifetime = .keepAlways
        add(shot)
    }
}

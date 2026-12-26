import XCTest

final class TabletTests: XCTestCase {
    @MainActor
    func testFullWidthAndRotation() {
        let device = XCUIDevice.shared
        let app = XCUIApplication()
        app.launchArguments += ["-model", "Demo"]
        device.orientation = .portrait
        defer { device.orientation = .portrait }
        app.launch()
        let menu = app.descendants(matching:.any)["workspace-menu"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout:30))
        func openChat() {
            menu.tap()
            let chat = app.descendants(matching:.any)["sidebar-0"].firstMatch
            XCTAssertTrue(chat.waitForExistence(timeout:10))
            chat.tap()
        }
        let window = app.windows.firstMatch
        XCTAssertGreaterThan(window.frame.height,window.frame.width)
        XCTAssertGreaterThan(window.frame.width,650)
        capture("portrait")
        device.orientation = .landscapeLeft
        let deadline = Date().addingTimeInterval(20)
        while window.frame.width <= window.frame.height && Date() < deadline {
            RunLoop.current.run(until:Date().addingTimeInterval(0.3))
        }
        XCTAssertGreaterThan(window.frame.width,window.frame.height)
        XCTAssertTrue(menu.isHittable)
        openChat()
        let welcome = app.staticTexts["chat-welcome"]
        XCTAssertTrue(welcome.waitForExistence(timeout:15))
        XCTAssertGreaterThan(welcome.frame.minX,menu.frame.maxX)
        func controls() {
            let button = app.buttons["attach-file"]
            XCTAssertTrue(button.waitForExistence(timeout:10))
            button.tap()
            let action = app.descendants(matching:.any)["chat-controls"].firstMatch
            XCTAssertTrue(action.waitForExistence(timeout:10))
            action.tap()
            XCTAssertTrue(app.buttons["controls-done"].waitForExistence(timeout:10))
        }
        func closeControls() {
            app.buttons["controls-done"].tap()
            XCTAssertTrue(app.buttons["controls-done"].waitForNonExistence(timeout:10))
        }
        capture("landscape")
        let paletteButton = app.buttons["chat-actions"]
        XCTAssertTrue(paletteButton.waitForExistence(timeout:10))
        paletteButton.tap()
        XCTAssertTrue(app.textFields["palette-search"].waitForExistence(timeout:10))
        XCTAssertTrue(app.buttons["palette-new-chat"].waitForExistence(timeout:10))
        XCTAssertTrue(app.buttons["palette-terminal"].waitForExistence(timeout:10))
        XCTAssertTrue(app.buttons["palette-browser"].waitForExistence(timeout:10))
        XCTAssertFalse(app.descendants(matching:.any)["chat-controls"].exists)
        capture("action-palette")
        app.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:0.7)).tap()
        XCTAssertTrue(app.buttons["palette-new-chat"].waitForNonExistence(timeout:10))
        controls()
        let access = app.switches["full-access"]
        XCTAssertFalse(access.exists)
        app.buttons["context-details"].tap()
        // SwiftUI can expose a borderless control as a different AX role
        // inside a nested sheet. Test the identifier and the enabled state.
        let manual = app.descendants(matching:.any)["manual-compact"].firstMatch
        XCTAssertTrue(app.buttons["dismiss-context"].waitForExistence(timeout:20))
        XCTAssertTrue(manual.waitForExistence(timeout:15))
        if manual.exists { XCTAssertFalse(manual.isEnabled) }
        capture("context")
        app.buttons["dismiss-context"].tap()
        closeControls()
        app.descendants(matching:.any)["sidebar-3"].firstMatch.tap()
        let fetch = app.buttons["fetch-models"]
        XCTAssertTrue(fetch.waitForExistence(timeout:15))
        XCTAssertFalse(fetch.isEnabled)
        XCTAssertTrue(app.textFields["context-limit"].waitForExistence(timeout:10))
        capture("settings")
        app.descendants(matching:.any)["sidebar-1"].firstMatch.tap()
        let add = app.buttons["new-project"]
        XCTAssertTrue(add.waitForExistence(timeout:10))
        add.tap()
        let field = app.alerts.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout:10))
        field.tap()
        field.typeText("Demo")
        app.alerts.buttons["创建"].firstMatch.tap()
        let terminal = app.buttons["project-terminal"]
        XCTAssertTrue(terminal.wait(for:\.isEnabled,toEqual:true,timeout:15))
        let git = app.descendants(matching:.any)["local-git"].firstMatch
        XCTAssertTrue(git.waitForExistence(timeout:10))
        git.tap()
        XCTAssertTrue(app.textFields["新分支名称"].waitForExistence(timeout:15))
        capture("git-branches")
        app.navigationBars["本地 Git"].buttons.firstMatch.tap()
        let sync = app.descendants(matching:.any)["github-sync"].firstMatch
        XCTAssertTrue(sync.waitForExistence(timeout:10))
        sync.tap()
        XCTAssertTrue(app.textFields["github-repository"].waitForExistence(timeout:15))
        capture("github-sync")
        openChat()
        controls()
        XCTAssertFalse(access.exists)
        closeControls()
        let draft = app.descendants(matching:.any)["chat-input"].firstMatch
        guard draft.waitForExistence(timeout:10) else { return XCTFail("Missing composer: \(app.debugDescription)") }
        draft.tap()
        draft.typeText("saved draft")
        app.buttons["new-chat"].tap()
        XCTAssertNotEqual(draft.value as? String,"saved draft")
        let threads = app.descendants(matching:.any).matching(NSPredicate(format:"identifier BEGINSWITH 'thread-'"))
        XCTAssertEqual(threads.count,2)
        threads.element(boundBy:1).tap()
        XCTAssertEqual(draft.value as? String,"saved draft")
        app.terminate()
        app.launch()
        XCTAssertTrue(draft.waitForExistence(timeout:15))
        XCTAssertEqual(draft.value as? String,"saved draft")
        capture("restored")
        controls()
        let team = app.descendants(matching:.any)["composer-team"].firstMatch
        team.tap()
        app.descendants(matching:.any)["四人 · 加入测试设计"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["测试设计"].firstMatch.waitForExistence(timeout:6))
        capture("team")
        XCTAssertFalse(access.exists)
        XCTAssertTrue(app.staticTexts["automatic-approval-note"].waitForExistence(timeout:5))
        closeControls()
        app.descendants(matching:.any)["sidebar-1"].firstMatch.tap()
        terminal.tap()
        let input = app.textFields["terminal-input"]
        XCTAssertTrue(input.waitForExistence(timeout:15))
        input.tap()
        input.typeText("git status && cat README.md | wc -l")
        app.buttons["terminal-run"].tap()
        let transcript = app.staticTexts["transcript"]
        XCTAssertTrue(transcript.waitForExistence(timeout:10))
        XCTAssertTrue(transcript.label.contains("?? README.md"),transcript.label)
        XCTAssertTrue(transcript.label.trimmingCharacters(in:.whitespacesAndNewlines).hasSuffix("1"),transcript.label)
        capture("terminal")
        input.tap()
        input.typeText("echo 'console.log(21*2)' > main.js")
        app.buttons["terminal-run"].tap()
        XCTAssertTrue(app.buttons["terminal-run"].wait(for:\.isEnabled,toEqual:true,timeout:10))
        app.buttons["terminal-close"].tap()
        let runner = app.buttons["project-runner"]
        XCTAssertTrue(runner.waitForExistence(timeout:10))
        runner.tap()
        let run = app.buttons["run-source"]
        XCTAssertTrue(run.wait(for:\.isEnabled,toEqual:true,timeout:20))
        run.tap()
        let output = app.staticTexts["runner-output"]
        let deadlineForOutput = Date().addingTimeInterval(30)
        while Date() < deadlineForOutput && (!output.exists || output.label.trimmingCharacters(in:.whitespacesAndNewlines) != "42") {
            RunLoop.current.run(until:Date().addingTimeInterval(0.3))
        }
        XCTAssertEqual(output.label.trimmingCharacters(in:.whitespacesAndNewlines),"42")
        capture("runner")
    }

    @MainActor
    private func capture(_ name: String) {
        let image = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(data:image.pngRepresentation,uniformTypeIdentifier:"public.png")
        attachment.name = name + ".png"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

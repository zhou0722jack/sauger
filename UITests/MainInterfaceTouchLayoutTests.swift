import XCTest

final class MainInterfaceTouchLayoutTests: XCTestCase {
    @MainActor
    func testSingleTapTargetsNonOverlappingHeadersAndRotation() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let app = XCUIApplication()
        app.launchArguments += ["-model", "Demo"]
        device.orientation = .landscapeLeft
        defer { device.orientation = .portrait }
        app.launch()

        func find(_ id: String, timeout: TimeInterval = 20) -> XCUIElement {
            let element = app.descendants(matching: .any)[id].firstMatch
            XCTAssertTrue(element.waitForExistence(timeout: timeout), "Missing element: \(id)")
            return element
        }

        // Verify sidebar top chrome and section headers meet touch-target geometry without overlapping.
        let workspaceMenu = find("workspace-menu")
        let sidebarProjects = find("sidebar-1")
        let sidebarSettings = find("sidebar-3")
        let newChat = find("new-chat")
        let newProject = find("sidebar-new-project")
        let botsAdd = find("bots-add-menu")
        let botsToggle = find("section-toggle-bots")
        let projectsToggle = find("section-toggle-projects")

        for control in [workspaceMenu, sidebarProjects, sidebarSettings, newChat, newProject, botsAdd, botsToggle, projectsToggle] {
            XCTAssertTrue(control.isHittable, "Control should be hittable: \(control.identifier)")
            XCTAssertGreaterThanOrEqual(control.frame.height, 43.0, "Touch target height < 44pt: \(control.identifier)")
            XCTAssertGreaterThanOrEqual(control.frame.width, 39.0, "Touch target width too small: \(control.identifier)")
        }

        // Adjacent `+` and collapse chevron buttons must never overlap.
        XCTAssertFalse(botsAdd.frame.intersects(botsToggle.frame), "Bots + and chevron must not overlap")
        XCTAssertFalse(newProject.frame.intersects(projectsToggle.frame), "Projects + and chevron must not overlap")
        XCTAssertFalse(sidebarProjects.frame.intersects(workspaceMenu.frame), "Sidebar folder and menu must not overlap")

        // Single-tap Bots section fold & unfold.
        botsToggle.tap()
        botsToggle.tap()

        // Navigate to Chat via workspace menu and verify ChatHeader non-overlap & 44pt targets.
        workspaceMenu.tap()
        find("sidebar-0").tap()

        let openSessions = find("open-sessions")
        let chatActions = find("chat-actions")
        let workspaceTray = find("workspace-tray")

        for control in [openSessions, chatActions, workspaceTray] {
            XCTAssertTrue(control.isHittable, "Header button not hittable: \(control.identifier)")
            XCTAssertGreaterThanOrEqual(control.frame.width, 43.0)
            XCTAssertGreaterThanOrEqual(control.frame.height, 43.0)
        }
        XCTAssertFalse(openSessions.frame.intersects(chatActions.frame))
        XCTAssertFalse(chatActions.frame.intersects(workspaceTray.frame))

        // Composer controls meet 44pt height and remain hittable.
        let attachButton = find("attach-file")
        let modelButton = find("composer-model")
        XCTAssertGreaterThanOrEqual(attachButton.frame.height, 43.0)
        XCTAssertGreaterThanOrEqual(attachButton.frame.width, 43.0)
        XCTAssertGreaterThanOrEqual(modelButton.frame.height, 43.0)
        XCTAssertFalse(attachButton.frame.intersects(modelButton.frame))
        let usageButton = find("composer-context-usage")
        func verifyComposerRow() {
            let gap = usageButton.frame.minX - modelButton.frame.maxX
            XCTAssertTrue(usageButton.isHittable)
            XCTAssertGreaterThanOrEqual(gap, 0)
            XCTAssertLessThanOrEqual(gap, 10)
            XCTAssertEqual(modelButton.frame.midY, usageButton.frame.midY, accuracy: 1)
            XCTAssertLessThanOrEqual(find("chat-input").frame.maxY, modelButton.frame.minY)
            XCTAssertFalse(usageButton.frame.intersects(attachButton.frame))
        }
        verifyComposerRow()
        usageButton.tap()
        find("dismiss-context").tap()

        // Single-tap ChatActionPalette opens cleanly and verifies >= 44pt shortcuts and rows.
        chatActions.tap()
        let palette = find("chat-action-palette")
        let shortcutSim = find("palette-shortcut-simulator")
        let rowSim = find("palette-simulator")
        XCTAssertTrue(palette.exists)
        XCTAssertGreaterThanOrEqual(shortcutSim.frame.width, 43.0)
        XCTAssertGreaterThanOrEqual(shortcutSim.frame.height, 43.0)
        XCTAssertGreaterThanOrEqual(rowSim.frame.height, 44.0)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75)).tap()
        XCTAssertTrue(rowSim.waitForNonExistence(timeout: 10))

        // Single-tap sidebar collapse and expand on landscape iPad.
        openSessions.tap()
        XCTAssertTrue(openSessions.isHittable)
        openSessions.tap()
        XCTAssertTrue(workspaceMenu.waitForExistence(timeout: 10))

        // Keyboard show + dismiss keeps composer within window bounds and restores cleanly.
        let input = find("chat-input")
        let window = app.windows.firstMatch
        let beforeInputMaxY = input.frame.maxY
        XCTAssertLessThanOrEqual(beforeInputMaxY, window.frame.maxY)
        input.tap()
        input.typeText("touch layout check")
        XCTAssertLessThanOrEqual(input.frame.maxY, window.frame.maxY)

        // Rotate to Portrait and verify header buttons & sidebar toggle still respond on one tap.
        device.orientation = .portrait
        let deadline = Date().addingTimeInterval(15)
        while window.frame.height <= window.frame.width && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        XCTAssertTrue(openSessions.isHittable)
        XCTAssertTrue(chatActions.isHittable)
        XCTAssertTrue(workspaceTray.isHittable)
        XCTAssertFalse(openSessions.frame.intersects(chatActions.frame))
        XCTAssertFalse(chatActions.frame.intersects(workspaceTray.frame))
        XCTAssertLessThanOrEqual(input.frame.maxY, window.frame.maxY)
        verifyComposerRow()

        // Switch to Settings (Tab 3) in Portrait and verify sidebar toggle still opens/closes cleanly.
        if !sidebarSettings.isHittable {
            openSessions.tap()
        }
        find("sidebar-3").tap()
        XCTAssertTrue(find("settings-connection-overview").exists)
    }

    @MainActor
    func testBotPanelHeaderTouchTargetsAndNonOverlap() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let app = XCUIApplication()
        app.launchArguments += ["-model", "Demo"]
        device.orientation = .landscapeLeft
        defer { device.orientation = .portrait }
        app.launch()

        func find(_ id: String, timeout: TimeInterval = 20) -> XCUIElement {
            let element = app.descendants(matching: .any)[id].firstMatch
            XCTAssertTrue(element.waitForExistence(timeout: timeout), "Missing element: \(id)")
            return element
        }

        // Create a quick Bot to open the right-hand BotPanelView.
        find("bots-add-menu").tap()
        find("bots-new-bot").tap()
        let nameField = find("new-bot-name")
        nameField.tap()
        nameField.typeText("PanelTouch-" + String(UUID().uuidString.prefix(4)))
        let createButton = find("new-bot-create")
        XCTAssertTrue(createButton.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        createButton.tap()

        // Open Bot panel and verify 44x44 non-overlapping header buttons (close, filter, settings).
        find("bot-panel-toggle").tap()
        _ = find("bot-panel-root")

        let closeButton = find("bot-panel-close")
        let filterButton = find("bot-panel-filter")
        let settingsButton = find("bot-panel-settings")

        for control in [closeButton, filterButton, settingsButton] {
            XCTAssertTrue(control.isHittable, "BotPanel header button not hittable: \(control.identifier)")
            XCTAssertGreaterThanOrEqual(control.frame.width, 43.0)
            XCTAssertGreaterThanOrEqual(control.frame.height, 43.0)
        }
        XCTAssertFalse(closeButton.frame.intersects(filterButton.frame))
        XCTAssertFalse(closeButton.frame.intersects(settingsButton.frame))
        XCTAssertFalse(filterButton.frame.intersects(settingsButton.frame))

        // Single-tap filter toggle, tab switching, Files "+" target, settings round-trip, and close.
        filterButton.tap()
        filterButton.tap()
        find("bot-panel-tab-聊天").tap()
        _ = find("bot-panel-chats-search")
        find("bot-panel-tab-文件").tap()
        let filesAdd = find("bot-panel-files-add")
        XCTAssertTrue(filesAdd.isHittable)
        XCTAssertGreaterThanOrEqual(filesAdd.frame.width, 43.0)
        XCTAssertGreaterThanOrEqual(filesAdd.frame.height, 43.0)

        settingsButton.tap()
        find("bot-panel-settings-back").tap()
        XCTAssertTrue(find("bot-panel-files-search").waitForExistence(timeout: 10))
        closeButton.tap()
        XCTAssertTrue(closeButton.waitForNonExistence(timeout: 10))
    }

    @MainActor
    func testSingleTriggerRoutineLocalGitAndPreActionNotices() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let app = XCUIApplication()
        app.launchArguments += ["-model", "Demo"]
        device.orientation = .landscapeLeft
        defer { device.orientation = .portrait }
        app.launch()

        func find(_ id: String, timeout: TimeInterval = 20) -> XCUIElement {
            let element = app.descendants(matching: .any)[id].firstMatch
            XCTAssertTrue(element.waitForExistence(timeout: timeout), "Missing element: \(id)")
            return element
        }

        // Open Projects tab, create a project, and navigate into LocalGitView.
        find("sidebar-1").tap()
        find("new-project").tap()
        let projectName = "GitOnce-" + String(UUID().uuidString.prefix(5))
        let nameField = find("new-project-name")
        nameField.tap()
        nameField.typeText(projectName)
        let commitToggle = app.switches["new-project-initial-commit"].firstMatch
        if commitToggle.waitForExistence(timeout: 10), (commitToggle.value as? String) == "0" {
            commitToggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        }
        find("new-project-author-name").tap()
        find("new-project-author-name").typeText("Sauger Tester")
        find("new-project-author-email").tap()
        find("new-project-author-email").typeText("tester@example.invalid")
        find("new-project-submit").tap()

        let localGit = find("local-git")
        XCTAssertTrue(localGit.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        localGit.tap()

        // Creating a named branch executes once directly without a redundant confirmation alert.
        let branchField = app.textFields["新分支名称"].firstMatch
        XCTAssertTrue(branchField.waitForExistence(timeout: 15))
        branchField.tap()
        branchField.typeText("feature-single-tap")
        app.buttons["创建"].firstMatch.tap()
        XCTAssertFalse(app.alerts["创建分支"].exists)
        XCTAssertTrue(app.staticTexts["feature-single-tap"].waitForExistence(timeout: 10))
    }
}

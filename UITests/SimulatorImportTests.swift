import XCTest

final class SimulatorImportTests: XCTestCase {
    /// Run on iPad in landscape, with Files available and either Chinese or
    /// English localization. No sample is selected and no signing is requested.
    @MainActor
    func testSingleDeviceCounterStateRotationAndPickerCancelRetry() {
        continueAfterFailure = false
        let app = XCUIApplication()
        let device = XCUIDevice.shared
        device.orientation = .landscapeLeft
        defer { device.orientation = .portrait }
        app.launchEnvironment["SAUGER_TEST_PREVIEW_ENTRY"] = ".::CounterApp.swift::swiftui-app"
        app.launch()

        func item(_ id: String) -> XCUIElement {
            let element = app.descendants(matching: .any)[id].firstMatch
            XCTAssertTrue(element.waitForExistence(timeout: 15), id)
            return element
        }
        func sidebar(_ index: Int) {
            let tab = app.descendants(matching: .any)["sidebar-\(index)"].firstMatch
            if !tab.isHittable { item("workspace-menu").tap() }
            item("sidebar-\(index)").tap()
        }
        sidebar(1)
        item("new-project").tap()
        let field = item("new-project-name")
        field.tap()
        field.typeText("Picker" + String(UUID().uuidString.prefix(8)))
        item("new-project-submit").tap()
        XCTAssertTrue(item("project-editor").wait(for: \.isEnabled, toEqual: true, timeout: 15))
        item("project-editor").tap()
        item("tree-add").tap()
        app.buttons["新建文件"].tap()
        item("tree-new-name").typeText("CounterApp.swift")
        app.alerts.buttons["创建"].tap()
        let editor = item("code-editor")
        editor.tap()
        editor.typeText("""
        import SwiftUI
        @main struct CounterApp: App {
        var body: some Scene { WindowGroup { CounterView() } }
        }
        struct CounterView: View {
        @State var count = 0
        var body: some View {
        VStack {
        Text("Value: \\(count)")
        Button("Increment") { count += 1 }
        Button("Decrement") { count -= 1 }
        Button("Reset") { count = 0 }
        }
        }
        }
        """)
        item("editor-save").tap()
        XCTAssertTrue(app.staticTexts["已保存"].waitForExistence(timeout: 10))
        item("editor-done").tap()
        sidebar(0)
        func simulator() {
            item("chat-actions").tap()
            item("palette-simulator").tap()
        }
        func projectOperations() {
            item("simulator-control-preview").tap()
            item("simulator-project-operations").tap()
        }
        func assertValue(_ value: Int) {
            XCTAssertTrue(app.staticTexts["Value: \(value)"].waitForExistence(timeout: 10))
        }
        func tap(_ title: String) {
            let button = app.buttons[title].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 10))
            XCTAssertTrue(button.isHittable)
            button.tap()
        }
        func capture(_ name: String) {
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = name
            shot.lifetime = .keepAlways
            add(shot)
        }
        func controls() {
            var previous: CGRect?
            for id in ["device", "rotate", "preview", "test", "install"] {
                let button = item("simulator-control-" + id)
                XCTAssertTrue(button.isHittable)
                let frame = button.frame
                XCTAssertEqual(frame.width, frame.height, accuracy: 1)
                XCTAssertGreaterThanOrEqual(frame.width, 43)
                if let previous {
                    XCTAssertGreaterThan(frame.minX, previous.maxX)
                    XCTAssertEqual(frame.midY, previous.midY, accuracy: 1)
                }
                previous = frame
            }
        }
        simulator()
        controls()
        simulator()
        controls()
        XCTAssertFalse(app.navigationBars["项目运行"].exists)
        XCTAssertFalse(app.staticTexts["Value: 0"].exists)
        item("simulator-control-preview").tap()
        let counter = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Counter'")).firstMatch
        XCTAssertTrue(counter.waitForExistence(timeout: 10))
        counter.tap()
        assertValue(0)
        XCTAssertFalse(app.buttons["simulator-ipa-import"].exists)
        XCTAssertFalse(app.buttons["simulator-logs-clear"].exists)
        XCTAssertFalse(app.buttons["simulator-close"].exists)
        capture("Counter-iPhone")
        tap("Increment")
        assertValue(1)
        for _ in 0..<3 {
            simulator()
            controls()
            XCTAssertFalse(app.navigationBars["项目运行"].exists)
            XCTAssertFalse(app.buttons["runtime-library"].exists)
            assertValue(1)
        }
        app.staticTexts["Value: 1"].tap()
        XCTAssertFalse(app.navigationBars["项目运行"].exists)
        tap("Decrement")
        assertValue(0)
        tap("Increment")
        tap("Reset")
        assertValue(0)
        tap("Increment")
        item("simulator-control-rotate").tap()
        controls()
        assertValue(1)
        tap("Increment")
        assertValue(2)
        tap("Decrement")
        item("simulator-control-device").tap()
        controls()
        assertValue(1)
        item("simulator-control-rotate").tap()
        controls()
        assertValue(1)
        device.orientation = .portrait
        assertValue(1)
        controls()
        device.orientation = .landscapeLeft
        assertValue(1)
        capture("Counter-iPad")
        tap("Increment")
        assertValue(2)
        tap("Decrement")
        assertValue(1)
        tap("Reset")
        assertValue(0)
        item("simulator-control-test").tap()
        XCTAssertTrue(app.staticTexts["暂无 IPA 测试包"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["simulator-ipa-import"].exists)
        tap("完成")
        item("simulator-control-install").tap()
        XCTAssertTrue(app.staticTexts["安装清单为空"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["签名与导出"].exists)
        XCTAssertFalse(app.buttons["simulator-install-local"].exists)
        XCTAssertFalse(app.buttons["simulator-ipa-import"].exists)
        XCTAssertFalse(app.segmentedControls["安装方式"].exists)
        tap("完成")
        projectOperations()
        item("runtime-library").tap()

        let picker = item("simulator-ipa-import")
        let cancel = app.buttons.matching(NSPredicate(format: "label IN %@", ["取消", "Cancel"])).firstMatch
        for attempt in 1...2 {
            XCTAssertTrue(picker.wait(for: \.isEnabled, toEqual: true, timeout: 10))
            picker.tap()
            XCTAssertTrue(cancel.waitForExistence(timeout: 12), "Picker attempt \(attempt)")
            cancel.tap()
            XCTAssertTrue(cancel.waitForNonExistence(timeout: 12))
            XCTAssertTrue(picker.wait(for: \.isEnabled, toEqual: true, timeout: 10))
            if attempt == 1 { app.buttons["刷新列表"].firstMatch.tap() }
        }
        XCTAssertTrue(picker.isHittable)
        XCTAssertFalse(app.alerts["运行此 IPA？"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["simulator-ipa-result"].exists)
        tap("完成")
        assertValue(0)
        tap("Increment")
        assertValue(1)
        projectOperations()
        item("runtime-signing").tap()
        _ = item("simulator-project-autosign-toggle")
        _ = item("simulator-export-unsigned-ipa")
        _ = item("simulator-export-signed-ipa")
    }
}

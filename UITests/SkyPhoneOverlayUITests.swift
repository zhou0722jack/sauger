import XCTest

/// Clean simulator, empty vault and synthetic model name. Do not choose an
/// actual document or allow any system permission in these presentation tests.
@MainActor final class SkyPhoneOverlayUITests: XCTestCase {
    private func fixture() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-model","Fixture","-SaugerSkipStartupPermissions","YES"]
        app.launch()
        XCTAssertTrue(ball(in:app).waitForExistence(timeout:20))
        return app
    }

    private func ball(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching:.any)["skyphone-orb"].firstMatch
    }

    private func openSettings(in app: XCUIApplication) {
        let orb = ball(in:app)
        XCTAssertTrue(orb.waitForExistence(timeout:5))
        orb.press(forDuration:0.65)
        XCTAssertTrue(app.buttons["skyphone-close"].waitForExistence(timeout:5))
        XCTAssertTrue(!orb.exists || !orb.isHittable)
        let mode = app.segmentedControls["skyphone-mode"]
        XCTAssertTrue(mode.exists)
        XCTAssertEqual(mode.buttons.count,2)
        XCTAssertTrue(mode.buttons["混合操控"].exists)
        XCTAssertTrue(mode.buttons["仅共享"].exists)
        XCTAssertFalse(app.buttons["skyphone-menu-0"].exists)
        XCTAssertFalse(app.buttons["skyphone-start"].exists)
    }

    func testDragAndShortPressNeverOpenSettings() {
        let app = fixture()
        let orb = ball(in:app)
        let start = orb.frame
        let x = start.midX > app.frame.midX ? 0.22 : 0.78
        let target = app.coordinate(withNormalizedOffset:CGVector(dx:x,dy:0.46))
        orb.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:0.5)).press(forDuration:0.08,thenDragTo:target)
        XCTAssertGreaterThan(abs(orb.frame.midX-start.midX),40)
        XCTAssertFalse(app.buttons["skyphone-close"].exists)
        XCTAssertFalse(app.buttons["skyphone-error"].exists)
        orb.tap()
        // No saved profile. This tap must fail closed before requesting audio.
        let error = app.buttons["skyphone-error"]
        XCTAssertTrue(error.waitForExistence(timeout:5))
        XCTAssertTrue(error.isHittable)
        XCTAssertFalse(app.buttons["skyphone-close"].exists)
        XCTAssertFalse(app.buttons["skyphone-start"].exists)
        XCTAssertTrue(error.waitForNonExistence(timeout:12))
    }

    func testSettingsDismissalRestoresOrbAfterRotation() {
        let device = XCUIDevice.shared
        device.orientation = .portrait
        defer { device.orientation = .portrait }
        let app = fixture()
        openSettings(in:app)
        let modes = app.segmentedControls["skyphone-mode"]
        if modes.isEnabled { modes.buttons["仅共享"].tap() }
        XCTAssertFalse(app.buttons["skyphone-import"].exists)
        XCTAssertFalse(app.buttons["skyphone-generate"].exists)
        device.orientation = .landscapeLeft
        app.buttons["skyphone-close"].tap()
        let orb = ball(in:app)
        XCTAssertTrue(orb.waitForExistence(timeout:5))
        XCTAssertTrue(app.frame.contains(orb.frame))
        openSettings(in:app)
        XCTAssertTrue(app.segmentedControls["skyphone-mode"].buttons["仅共享"].isSelected)
    }

    /// Native build on iPad. Place the ball over the form before opening it.
    func testNativeImportRemainsTappableAfterCancellingTwice() throws {
        let app = fixture()
        let orb = ball(in:app)
        let center = app.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:0.46))
        orb.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:0.5)).press(forDuration:0.08,thenDragTo:center)
        openSettings(in:app)
        let modes = app.segmentedControls["skyphone-mode"]
        if modes.isEnabled { modes.buttons["混合操控"].tap() }
        let button = app.buttons["skyphone-import"]
        #if !SAUGER_CELLUSE
        if !app.switches["skyphone-loopback"].exists && !app.buttons["skyphone-generate"].exists && !button.exists {
            throw XCTSkip("Requires the native device build with pairing controls.")
        }
        #endif
        XCTAssertTrue(button.waitForExistence(timeout:5))
        XCTAssertTrue(app.buttons["skyphone-generate"].isHittable)
        XCTAssertTrue(app.switches["skyphone-loopback"].exists)
        for _ in 0..<2 {
            XCTAssertTrue(button.isEnabled)
            XCTAssertTrue(button.isHittable)
            button.tap()
            let cancel = app.buttons.matching(NSPredicate(format:"label IN %@",["取消","Cancel"])).firstMatch
            XCTAssertTrue(cancel.waitForExistence(timeout:5))
            XCTAssertTrue(!orb.exists || !orb.isHittable)
            cancel.tap()
            XCTAssertTrue(cancel.waitForNonExistence(timeout:5))
            XCTAssertTrue(button.wait(for:\.isHittable,toEqual:true,timeout:5))
        }
        app.buttons["skyphone-close"].tap()
        XCTAssertTrue(orb.waitForExistence(timeout:5))
        openSettings(in:app)
        XCTAssertTrue(button.isHittable)
    }
}

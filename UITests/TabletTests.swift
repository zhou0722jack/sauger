import XCTest

final class TabletTests: XCTestCase {
    @MainActor
    func testFullWidthAndRotation() {
        let device = XCUIDevice.shared
        let app = XCUIApplication()
        device.orientation = .portrait
        defer { device.orientation = .portrait }
        app.launch()
        let chat = app.descendants(matching:.any)["sidebar-0"].firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout:30))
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
        XCTAssertTrue(chat.isHittable)
        chat.tap()
        let welcome = app.staticTexts["chat-welcome"]
        XCTAssertTrue(welcome.waitForExistence(timeout:15))
        XCTAssertGreaterThan(welcome.frame.minX,chat.frame.maxX)
        capture("landscape")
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

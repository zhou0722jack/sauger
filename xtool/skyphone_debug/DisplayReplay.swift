// Appended to ControlTests by test.py. The production start, environment,
// refresh and acceptance gates run against these records without UIKit.
private final class DisplayReplay {
    enum State { case active, inactive, foregroundActive, windowApplication }
    enum ScreenOrientation { case portrait, landscapeLeft, landscapeRight }
    struct CGImage { let width, height: Int; let levels: [UInt8] }
    final class UIScreen {
        static let main = UIScreen()
        static var screens: [UIScreen] { [main] }
        var brightness = 1.0, isCaptured = false
        var mirrored: UIScreen?
    }
    final class UIApplication {
        static let shared = UIApplication()
        var applicationState = State.active, isProtectedDataAvailable = true
        var connectedScenes = [Scene()]
    }
    final class Scene {
        var screen = UIScreen.main, activationState = State.foregroundActive
        var session: Scene { self }
        var role = State.windowApplication, sceneCaptureState = State.inactive
        var traitCollection: Scene { self }
        var effectiveGeometry: Scene { self }
        var isInteractivelyResizing = false
        let windows = [View(), View()]
        var keyWindow: View { windows[1] }
        func displayLink(target: DisplayReplay, selector: ()) -> CADisplayLink? { CADisplayLink() }
    }
    final class View {
        var windowScene: Scene? { UIApplication.shared.connectedScenes.first }
        weak var window: View?, superview: View?
        var view: View?
        var frame = CGRect.zero, bounds = CGRect.zero, isHidden = false, alpha = 1.0
        var transform: View { self }
        let isIdentity = true, isKeyWindow = false
        var rootViewController: View? { self }
        let presentedViewController = NSObject(), transitionCoordinator = NSObject()
        var subviews = [View]()
        enum Color { case systemGray6 }
        var backgroundColor: Color?
        func addSubview(_ view: View) {
            view.window = self
            view.superview = self
            subviews = [view,View()] // Unrelated sibling above the canvas.
        }
    }
    final class CADisplayLink {
        var timestamp = 0.0
        func add(to: RunLoop, forMode: RunLoop.Mode) {}
    }
    final class SkyNativeDevice {
        let canForget = true
        var inspecting = false
        var refusal: SkyInspectionIssue?
        func inspect(_ check: DisplayReplay, refusal: SkyInspectionIssue?) {
            self.refusal = refusal
            inspecting = refusal == nil
        }
        func stopInspection(_ reason: SkyInspectionIssue) { refusal = reason; inspecting = false }
    }

    let host = View(), cover = View(), signal = DisplayPulse(), device = SkyNativeDevice()
    let scene = UIApplication.shared.connectedScenes.first, screen: UIScreen? = .main
    let anchor: View? = View(), window: View?
    var frozen: DisplayLayout?, layout: DisplayLayout
    var evidence = SkyInspectionEvidence(), owner: SkyNativeDevice?, link: CADisplayLink?
    var started = 0.0, now = 10.0, last = -Double.infinity, ticks = 0
    var firstPixels: CGSize?, round: UInt32 = 2
    var pattern = DisplayPattern(bits:0,since:0)

    init(_ grid: DisplayLayout) {
        layout = grid
        window = scene?.windows.first
        window?.bounds = grid.window
        host.view = anchor
        anchor?.window = window
    }
    func geometry(_ window: View, _ scene: Scene) -> DisplayLayout { layout }
    func CACurrentMediaTime() -> Double { now }
    func stop() { signal.revoke() }
    func drawPattern(_ layout: DisplayLayout) {
        ticks = 0
        pattern = DisplayPattern(bits:round == 2 ? 0x64985c3af16822a4 : 0xc97a4b8153ace750,since:now)
    }
    // INSERT DISPLAY METHODS

    func frame(_ orientation: ScreenOrientation, corrupt: Bool) throws -> Bool {
        let display = try XCTUnwrap(link)
        for _ in 1...3 {
            now += 0.02
            display.timestamp = now
            refresh(display)
        }
        XCTAssertNil(device.refusal)
        var levels = (0..<64).map { pattern.light($0) ? UInt8(224) : UInt8(31) }
        if corrupt { levels[31] = 127 }
        let image = CGImage(width:Int(layout.physical.width),height:Int(layout.physical.height),levels:levels)
        return try accept(image,orientation:orientation,time:now-0.01,now:now)
    }
}

extension ControlTests {
    func testUnrelatedPresentationAndWindowsDoNotOverrideRealPatternEvidence() async throws {
        let directions: [(DisplayLayout.Direction,DisplayReplay.ScreenOrientation)] = [
            (.left,.landscapeLeft),(.right,.landscapeRight),(.portrait,.portrait)]
        for (direction,orientation) in directions {
            let replay = DisplayReplay(layout(direction))
            await replay.start(replay.device) { true }
            XCTAssertTrue(replay.device.inspecting)
            XCTAssertFalse(try replay.frame(orientation,corrupt:false))
            XCTAssertTrue(try replay.frame(orientation,corrupt:false))
        }
        for badRound in 1...2 {
            let replay = DisplayReplay(layout(.left))
            await replay.start(replay.device) { true }
            if badRound == 2 { XCTAssertFalse(try replay.frame(.landscapeLeft,corrupt:false)) }
            XCTAssertThrowsError(try replay.frame(.landscapeLeft,corrupt:true)) {
                XCTAssertEqual($0 as? SkyInspectionIssue,.pattern)
            }
        }
    }

    func testHostAndDisplayChangesStillRefuseInspection() async throws {
        let replay = DisplayReplay(layout(.left))
        let app = DisplayReplay.UIApplication.shared
        let scene = try XCTUnwrap(replay.scene)
        let screen = scene.screen
        await replay.start(replay.device) { true }
        XCTAssertNil(replay.invalid())
        scene.activationState = .inactive
        XCTAssertEqual(replay.invalid(),.sceneInactive)
        scene.activationState = .foregroundActive
        scene.isInteractivelyResizing = true
        XCTAssertEqual(replay.invalid(),.resizing)
        scene.isInteractivelyResizing = false
        replay.cover.isHidden = true
        XCTAssertEqual(replay.invalid(),.coverHidden)
        replay.cover.isHidden = false
        replay.layout = layout(.right)
        XCTAssertEqual(replay.invalid(),.changed)
        replay.layout = layout(.left)
        screen.isCaptured = true
        XCTAssertEqual(replay.invalid(),.captured)
        screen.isCaptured = false
        screen.mirrored = .init()
        XCTAssertEqual(replay.invalid(),.mirrored)
        screen.mirrored = nil
        scene.screen = .init()
        XCTAssertEqual(replay.invalid(),.screenChanged)
        scene.screen = screen
        app.connectedScenes.append(.init())
        XCTAssertEqual(replay.invalid(),.multipleScenes)
        app.connectedScenes.removeLast()
        app.applicationState = .inactive
        XCTAssertEqual(replay.invalid(),.foreground)
        app.applicationState = .active
        app.isProtectedDataAvailable = false
        XCTAssertEqual(replay.invalid(),.locked)
        app.isProtectedDataAvailable = true
        replay.host.view = .init()
        XCTAssertEqual(replay.invalid(),.anchorChanged)
    }

    func testRevokedDuringLayoutNeverStartsCapture() async {
        var consent = DisplayConsent<DisplayReplay>()
        let replay = DisplayReplay(layout(.portrait))
        consent.request(replay)
        XCTAssertTrue(consent.allow())
        var checks = 0
        await replay.start(replay.device) {
            checks += 1
            if checks == 3 { consent.cancel() }
            return consent.token != nil
        }
        XCTAssertEqual(checks,3)
        XCTAssertNil(replay.frozen)
        XCTAssertNil(replay.link)
        XCTAssertFalse(replay.device.inspecting)
    }
}

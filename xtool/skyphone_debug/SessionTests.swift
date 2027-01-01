import Foundation
import XCTest
@testable import SaugerCore

// Only used on Linux. Production Debug uses UIKit, ScreenCaptureKit and DeviceHub.
enum UIBackgroundTaskIdentifier { case invalid }
final class UIApplication {
    static let shared = UIApplication()
    enum State { case active }
    let applicationState = State.active
    let isProtectedDataAvailable = true
    func beginBackgroundTask(withName: String, expiration: @escaping () -> Void) -> UIBackgroundTaskIdentifier { .invalid }
    func endBackgroundTask(_ id: UIBackgroundTaskIdentifier) {}
}

@MainActor final class SkyNativeDevice: SkyDevice {
    enum State { case idle }
    var state = State.idle
    var ready = false, closing = false
    var lost: (() -> Void)?
    var allowedNames = [String](), hasPaste = false
    var checks = 0
    func close() { ready = false }
    func checkLocal() async throws { checks += 1 }
    func frame(after: Double) async throws -> SkyFrame {
        SkyFrame(id:UUID(),session:UUID(),time:ProcessInfo.processInfo.systemUptime,
                 jpeg:Data([42]),width:100,height:200)
    }
    func deliver(_ step: SkyStep, on frame: SkyFrame, check: @escaping @MainActor () throws -> Void) async throws {
        XCTFail("No input without a command")
    }
}

@MainActor final class SkyCaptureFactory: SkyScreenCapture {
    static let available = true
    static var latest: SkyCaptureFactory?
    static func make() throws -> any SkyScreenCapture {
        let screen = SkyCaptureFactory()
        latest = screen
        return screen
    }
    var emit: ((Data,Double) -> Void)?
    var active = false
    func start(frame: @escaping (Data,Double) -> Void,ended: @escaping () -> Void) throws {
        emit = frame
        active = true
    }
    func requireControlEvidence() throws {}
    func checkSharing() throws { if !active { throw SkyIssue.displayExpired } }
    func close() { active = false }
}

final class SessionTests: XCTestCase {
    @MainActor func testLocalWithoutModelDoesNotStartSharingOrMic() async throws {
        let session = SkyPhoneSession()
        session.sceneActive = true
        session.device.ready = true
        let before = AVAudioEngine.starts
        session.checkLocal()
        try await Task.sleep(for:.seconds(1))
        XCTAssertEqual(session.device.checks,1)
        session.requestStart()
        XCTAssertTrue(session.idle)
        XCTAssertNil(session.ticket)
        XCTAssertFalse(SkyCaptureFactory.latest?.active == true)
        XCTAssertEqual(AVAudioEngine.starts,before)
    }

    @MainActor func testHybridRequiresTwoGrantsAndReadyDevice() async throws {
        let session = SkyPhoneSession()
        session.sceneActive = true
        session.configure(try Connection("https://fixture.invalid",model:"vision",key:"synthetic"))
        session.requestStart()
        XCTAssertNil(session.ticket)
        session.device.ready = true
        session.requestStart()
        let token = try XCTUnwrap(session.ticket)
        session.approve(token,.voice)
        XCTAssertEqual(session.phase,.consent)
        XCTAssertFalse(SkyCaptureFactory.latest?.active == true)
        session.revoke()
        session.approve(token,.touch)
        XCTAssertTrue(session.idle)
        session.device.ready = true
        session.requestStart()
        let second = try XCTUnwrap(session.ticket)
        session.approve(second,.voice)
        session.approve(second,.touch)
        try await Task.sleep(for:.milliseconds(100))
        XCTAssertEqual(session.phase,.picking)
        session.enteredBackground()
        XCTAssertTrue(session.idle)
        XCTAssertFalse(session.device.ready)
        XCTAssertFalse(SkyCaptureFactory.latest?.active == true)
    }

    @MainActor func testNoMicUntilSelectedInterruptionAndLockRevoke() async throws {
        let session = SkyPhoneSession()
        session.sceneActive = true
        session.mode = .display
        session.configure(try Connection("https://fixture.invalid",model:"vision",key:"synthetic"))
        let before = AVAudioEngine.starts
        for voice in [false,true] {
            session.voice = voice
            session.requestStart()
            session.approve(try XCTUnwrap(session.ticket),.voice)
            try await Task.sleep(for:.milliseconds(100))
            XCTAssertEqual(session.phase,.picking)
            XCTAssertEqual(AVAudioEngine.starts,before)
            let picker = try XCTUnwrap(SkyCaptureFactory.latest)
            picker.emit?(Data([33]),ProcessInfo.processInfo.systemUptime)
            XCTAssertTrue(session.sharing)
            XCTAssertEqual(AVAudioEngine.starts,before + (voice ? 1 : 0))
            XCTAssertEqual(session.counts.requests,0)
            if voice {
                session.interrupted()
                XCTAssertNil(SkyAudioTap.block)
            } else { session.revoke() }
            XCTAssertTrue(session.idle)
            XCTAssertFalse(picker.active)
            picker.emit?(Data([33]),ProcessInfo.processInfo.systemUptime)
            XCTAssertTrue(session.idle)
        }
        session.lock()
        XCTAssertNil(session.model)
    }
}

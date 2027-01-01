import Foundation
import XCTest
@testable import SaugerCore

final class SkyPhonePrivacyTests: XCTestCase {
    func testToolPrivacy() {
        var turn = SkyRealtimeTurn()
        let raw = "帮我看一下蓝莓订单"
        turn.begin(input:raw)
        turn.control("inspect")
        XCTAssertEqual(turn.input,raw)
        XCTAssertEqual(turn.tool,"inspect")
        let safe = turn.redacted("收到，\(raw)。INSPECT。demo-key",key:"demo-key",direct:nil)
        for value in [raw,"INSPECT","demo-key"] { XCTAssertFalse(safe.contains(value)) }
        XCTAssertFalse(turn.allowPreview)
        XCTAssertNil(SkyNote("收到，\(raw)").preview(enabled:turn.allowPreview,input:turn.input,key:nil))
        turn.clear()
        XCTAssertNil(turn.input)
        XCTAssertNil(turn.tool)
        XCTAssertFalse(turn.inProgress)
        turn.begin()
        XCTAssertFalse(turn.allowPreview, "No known transcript for an audio command")
    }

    @MainActor func testConcurrentPrivacyPreference() async throws {
        final class Window {
            var preview = false
            var banner = false
            var revision: UUID?
        }
        let suite = "SkyPhoneTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { defaults.removePersistentDomain(forName:suite) }
        let settings = SkyNoticeSettings(defaults:defaults)
        let first = Window(), second = Window()
        for window in [first,second] {
            settings.observe(window) { [weak settings] window in
                window.preview = settings?.previews == true
                window.banner = settings?.banners == true
                window.revision = settings?.revision
            }
        }
        settings.setPreviews(true)
        let request = try XCTUnwrap(settings.changeBanners(true))
        XCTAssertTrue(settings.resolve(request,granted:true))
        XCTAssertTrue(first.preview && second.preview && first.banner && second.banner)
        let prior = first.revision
        settings.setPreviews(false)
        XCTAssertFalse(first.preview || second.preview)
        XCTAssertNotEqual(prior,second.revision)
        XCTAssertEqual(first.revision,second.revision)
        let stale = try XCTUnwrap(settings.changeBanners(true))
        XCTAssertNil(settings.changeBanners(false))
        XCTAssertFalse(settings.resolve(stale,granted:true))
        XCTAssertFalse(first.banner || second.banner || settings.banners)
        settings.setPreviews(true)
        XCTAssertNotEqual(prior,settings.revision,"Re-enabling previews cannot authorize older queued bodies")
        defaults.set(false,forKey:"skyphone.previews")
        XCTAssertFalse(settings.previews)
    }

    func testPostToolStatus() {
        var turn = SkyRealtimeTurn()
        for error: SkyIssue? in [nil,.focus,.uncertain,.stale,.unsupported] {
            turn.begin(input:"user")
            turn.control("inspect")
            if let error { turn.failed(error) }
            XCTAssertEqual(turn.finalMessage,error?.localizedDescription ?? "已收到回复")
            XCTAssertFalse(turn.finalMessage.contains("正在检查"))
            XCTAssertFalse(turn.finalMessage.contains("正在处理"))
            turn.clear()
            XCTAssertNil(turn.input)
            XCTAssertNil(turn.tool)
            XCTAssertNil(turn.failure)
        }
    }

    func testCancellationAndReplacementDoNotCarryToolsOrFailures() {
        var turn = SkyRealtimeTurn()
        turn.begin(input:"first")
        turn.control("inspect")
        turn.failed(.focus)
        turn.begin(input:"second")
        XCTAssertNil(turn.failure)
        XCTAssertNil(turn.tool)
        XCTAssertTrue(turn.allowPreview)
        XCTAssertEqual(turn.input,"second")
        XCTAssertEqual(turn.redacted("first answer",key:nil,direct:nil),"first answer")
        turn.clear()
        XCTAssertNil(turn.input)
    }
}

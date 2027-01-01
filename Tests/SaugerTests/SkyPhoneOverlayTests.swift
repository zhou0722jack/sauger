import XCTest
@testable import SaugerCore

final class SkyPhoneOverlayTests: XCTestCase {
    func testBackgroundErrorsNeverReplayArbitraryContents() {
        XCTAssertEqual(SkyIssue.safeBackgroundMessage(SkyIssue.displayExpired.localizedDescription),
                       SkyIssue.displayExpired.localizedDescription)
        XCTAssertFalse(SkyIssue.safeBackgroundMessage("synthetic private data").contains("private"))
    }

    func testOnlyTwoModesAndSafeMigration() {
        XCTAssertEqual(SkyPhoneMode.allCases.map(\.rawValue),["混合操控","仅共享"])
        XCTAssertEqual(SkyPhoneMode.restored(nil,legacy:nil,supportsDevice:true),.hybrid)
        XCTAssertEqual(SkyPhoneMode.restored(nil,legacy:SkySource.paired.rawValue,supportsDevice:true),.hybrid)
        for legacy in [SkySource.manual.rawValue,SkySource.display.rawValue,"unknown"] {
            XCTAssertEqual(SkyPhoneMode.restored(nil,legacy:legacy,supportsDevice:true),.display)
            XCTAssertEqual(SkyPhoneMode.restored("hybrid",legacy:legacy,supportsDevice:true),.hybrid)
        }
        XCTAssertEqual(SkyPhoneMode.restored("view",legacy:SkySource.paired.rawValue,supportsDevice:true),.display)
        XCTAssertEqual(SkyPhoneMode.restored("hybrid",legacy:nil,supportsDevice:false),.display)
        XCTAssertEqual(SkyPhoneMode.restored("unknown",legacy:nil,supportsDevice:true),.display)
    }

    func testSettingsOwnPickerUntilActuallyDismissed() throws {
        var gate = SkyPhonePresentationGate()
        XCTAssertTrue(gate.showsOverlay)
        let id = try XCTUnwrap(gate.begin())
        XCTAssertNil(gate.begin())
        XCTAssertFalse(gate.showsOverlay)
        for _ in 0..<3 {
            gate.picker(true,ticket:id)
            XCTAssertTrue(gate.picking)
            XCTAssertFalse(gate.showsOverlay)
            gate.picker(false,ticket:id)
            XCTAssertFalse(gate.picking)
            XCTAssertFalse(gate.showsOverlay)
        }
        gate.dismiss(id)
        XCTAssertTrue(gate.showsOverlay)
    }

    func testStaleFilePickerAndSheetCallbacksCannotExposeOverlay() throws {
        var gate = SkyPhonePresentationGate()
        let old = try XCTUnwrap(gate.begin())
        gate.picker(true,ticket:old)
        gate.dismiss(old)
        XCTAssertFalse(gate.picking)
        let next = try XCTUnwrap(gate.begin())
        gate.picker(true,ticket:next)
        gate.picker(false,ticket:old)
        gate.dismiss(old)
        XCTAssertTrue(gate.picking)
        XCTAssertFalse(gate.showsOverlay)
        gate.dismiss(next)
        XCTAssertTrue(gate.showsOverlay)
    }

    func testTravelSurvivesResizeAndKeyboardWithoutSnapping() {
        let base = SkyPhoneOverlayLayout(visible:CGRect(x:0,y:60,width:390,height:750))
        let keyboard = CGRect(x:0,y:512,width:390,height:332)
        let small = SkyPhoneOverlayLayout(visible:CGRect(x:0,y:60,width:390,height:750),keyboard:keyboard)
        let landscape = SkyPhoneOverlayLayout(visible:CGRect(x:65,y:0,width:714,height:360))
        let anchor = CGPoint(x:0.414,y:0.913)
        let original = base.ball(anchor)
        XCTAssertFalse(small.ball(anchor).intersects(keyboard))
        for area in [base,small,landscape] {
            let rect = area.ball(anchor)
            XCTAssertTrue(area.safe.contains(rect))
            let saved = area.normalized(CGPoint(x:rect.midX,y:rect.midY))
            XCTAssertEqual(anchor.x,saved.x,accuracy:0.0001)
            XCTAssertEqual(anchor.y,saved.y,accuracy:0.0001)
        }
        XCTAssertEqual(base.ball(anchor),original)
        XCTAssertEqual(base.normalized(CGPoint(x:-900,y:2600)),CGPoint(x:0,y:1))
        XCTAssertTrue(base.safe.contains(base.ball(CGPoint(x:CGFloat.nan,y:CGFloat.infinity))))
    }

    func testErrorAndBallStayInsideNarrowPaneAndAvoidEachOther() {
        for size in [CGSize(width:320,height:635),CGSize(width:290,height:235),CGSize(width:870,height:320)] {
            let layout = SkyPhoneOverlayLayout(visible:CGRect(origin:.zero,size:size))
            for x in [0.0,0.5,1.0] {
                for y in [0.0,0.5,1.0] {
                    let ball = layout.ball(CGPoint(x:x,y:y))
                    let notice = layout.panel(near:ball,size:CGSize(width:212,height:144))
                    XCTAssertTrue(layout.safe.contains(notice))
                    XCTAssertGreaterThan(notice.height,44)
                    XCTAssertFalse(ball.intersects(notice))
                }
            }
        }
    }

    func testKeyboardFloatsAndOnlyCircularTouchRegionIsCaptured() {
        let keyboard = CGRect(x:370,y:205,width:300,height:276)
        let area = SkyPhoneOverlayLayout(visible:CGRect(x:0,y:0,width:860,height:860),keyboard:keyboard)
        let ball = area.ball(CGPoint(x:0.54,y:0.5))
        XCTAssertFalse(keyboard.intersects(ball))
        XCTAssertTrue(SkyPhoneOverlayLayout.hitsBall(CGPoint(x:ball.midX,y:ball.midY),in:ball))
        XCTAssertFalse(SkyPhoneOverlayLayout.hitsBall(ball.origin,in:ball))
        XCTAssertFalse(SkyPhoneOverlayLayout.hitsBall(CGPoint(x:ball.maxX+1,y:ball.midY),in:ball))
    }

    func testApprovalIsBoundToExactSavedTargetAndCredential() throws {
        func target(_ host: String = "sample.invalid", key: String = "synthetic",
                    model: String = "fixture", bot: String? = nil, right: Bool = false,
                    mode: SkyPhoneMode = .hybrid) throws -> SkyPhoneConsent {
            let config = try Connection("https://" + host,model:model,key:key)
            return SkyPhoneConsent(SkyBinding(connection:config,chat:"chat",bot:bot,project:"example",
                                              profileModel:"profile",secondary:right),mode:mode)
        }
        let initial = try target()
        XCTAssertEqual(initial,try target())
        XCTAssertNotEqual(initial,try target("other.invalid"))
        XCTAssertNotEqual(initial,try target(key:"replacement"))
        XCTAssertNotEqual(initial,try target(model:"alternative"))
        XCTAssertNotEqual(initial,try target(bot:"test-bot"))
        XCTAssertNotEqual(initial,try target(right:true))
        XCTAssertNotEqual(initial,try target(mode:.display))
    }

    private func consent(_ mode: SkyPhoneMode) throws -> SkyPhoneConsent {
        let config = try Connection("https://sample.invalid",model:"fixture",key:"synthetic")
        return SkyPhoneConsent(SkyBinding(connection:config,chat:"test",bot:nil,project:nil),mode:mode)
    }

    func testNoStartWhileUnreadyOrBackgroundAndNoReplay() throws {
        var gate = SkyPhoneStartGate()
        let target = try consent(.hybrid)
        let intent = gate.begin(target,now:2)
        func consume(ready: Bool = true, foreground: Bool = true) -> Bool {
            gate.consume(intent,for:target,now:4,foreground:foreground,ready:ready)
        }
        XCTAssertFalse(consume())
        XCTAssertFalse(gate.approve(.touch,ticket:intent,now:2,foreground:true))
        XCTAssertFalse(gate.approve(.voice,ticket:intent,now:2,foreground:false))
        XCTAssertTrue(gate.approve(.voice,ticket:intent,now:2.5,foreground:true))
        XCTAssertFalse(consume())
        XCTAssertTrue(gate.approve(.touch,ticket:intent,now:3,foreground:true))
        XCTAssertFalse(consume(ready:false))
        XCTAssertFalse(consume(foreground:false))
        XCTAssertFalse(gate.consume(intent,for:try consent(.display),now:4,foreground:true,ready:true))
        XCTAssertTrue(consume())
        XCTAssertFalse(consume())
    }

    func testStopReplacementAndExpiryRejectLateCallbacks() throws {
        var gate = SkyPhoneStartGate()
        let target = try consent(.display)
        let first = gate.begin(target,now:10)
        XCTAssertTrue(gate.approve(.voice,ticket:first,now:11,foreground:true))
        XCTAssertFalse(gate.approve(.touch,ticket:first,now:11,foreground:true))
        gate.cancel()
        XCTAssertFalse(gate.consume(first,for:target,now:13,foreground:true,ready:true))
        let second = gate.begin(target,now:15)
        let third = gate.begin(target,now:17)
        XCTAssertFalse(gate.approve(.voice,ticket:second,now:20,foreground:true))
        XCTAssertFalse(gate.consume(third,for:target,now:21,foreground:true,ready:true))
        XCTAssertTrue(gate.approve(.voice,ticket:third,now:21,foreground:true))
        XCTAssertFalse(gate.consume(second,for:target,now:22,foreground:true,ready:true))
        XCTAssertFalse(gate.valid(third,now:137))
        XCTAssertFalse(gate.consume(third,for:target,now:140,foreground:true,ready:true))
    }
}

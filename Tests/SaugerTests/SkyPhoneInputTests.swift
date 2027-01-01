import Foundation
import XCTest
@testable import SaugerCore

final class SkyPhoneInputTests: XCTestCase {
    func testSpeechLanguageFollowsSelectionAndPreservesChineseRegions() {
        XCTAssertEqual(SkySpeechLanguage.playback("请确认",selected:"",system:"en-US"),"zh-CN")
        XCTAssertEqual(SkySpeechLanguage.playback("请确认",selected:"",system:"zh-HK"),"zh-HK")
        XCTAssertEqual(SkySpeechLanguage.playback("回复",selected:"zh-TW",system:"en-US"),"zh-TW")
        XCTAssertEqual(SkySpeechLanguage.playback("こんにちは世界",selected:"",system:"ja-JP"),"ja-JP")
        XCTAssertEqual(SkySpeechLanguage.playback("OK",selected:"",system:"en-US"),"en-US")
    }

    func testChineseLongTextOneAttemptAndNeverEraseANewerClipboard() throws {
        var lease = SkyPasteLease()
        let text = String(repeating:"一",count:1364) + "🐳"
        XCTAssertEqual(text.utf8.count,4096)
        for invalid in ["a","",text+"x","确认\n发送","粘贴\u{202e}","   "] {
            XCTAssertThrowsError(try lease.stage(invalid,revision:10,now:0))
            XCTAssertFalse(lease.staged)
        }
        for value in [text,String(repeating:"a",count:33),"中文👩‍💻"] {
            try lease.stage(value,revision:11,now:2)
            try lease.consume(value,revision:11,now:91)
            XCTAssertFalse(lease.staged)
            XCTAssertThrowsError(try lease.consume(value,revision:11,now:91))
            XCTAssertFalse(lease.revoke(current:12))
            XCTAssertNil(lease.revision)
        }
        for (attempt,revision,now) in [("简体",13,2.0),("簡體",14,2),("簡體",13,91)] {
            try lease.stage("簡體",revision:13,now:1)
            XCTAssertThrowsError(try lease.consume(attempt,revision:revision,now:now))
            XCTAssertFalse(lease.staged)
            XCTAssertThrowsError(try lease.consume("簡體",revision:13,now:2))
            XCTAssertEqual(lease.revoke(current:revision),revision == 13)
        }
    }

    func testPasteRejectsCanonicalEquivalentsAndInvalidRestage() throws {
        var lease = SkyPasteLease()
        try lease.stage("é",revision:0,now:1)
        XCTAssertThrowsError(try lease.consume("e\u{301}",revision:0,now:2))
        try lease.stage("中文",revision:1,now:1)
        XCTAssertThrowsError(try lease.stage("含\t控制符",revision:2,now:2))
        XCTAssertFalse(lease.staged)
        XCTAssertNil(lease.revision)
    }

    private var drag: SkyStep {
        SkyStep(observation:UUID(),kind:.drag,x:0.3,y:0.2,endX:0.7,endY:0.65,seconds:0.6)
    }

    @MainActor func testTimedDragIncludesPickupAndTransportLatency() async throws {
        var now = 0.0
        var path = [(Double,Double,SkyPressGesture.Phase)]()
        try await SkyPressGesture.perform(drag,valid:{ true },now:{ now },sleep:{ now += $0 },touch:{ x,y,phase in
            path.append((x,y,phase))
            if phase == .moved { now += 0.02 }
        },release:{ XCTFail("Unexpected release") })
        XCTAssertEqual(path.count,14)
        XCTAssertEqual(path.first?.2,.began)
        XCTAssertEqual(path.last?.2,.ended)
        XCTAssertEqual(path.last?.0,0.7)
        XCTAssertEqual(path.last?.1,0.65)
        XCTAssertEqual(now,1.07,accuracy:0.0001)
    }

    @MainActor func testGestureRevocationReleasesOnceAndDoesNotFinish() async {
        for stopAfter in [0,1,2,10] {
            var count = 0, releases = 0
            do {
                try await SkyPressGesture.perform(drag,valid:{ count < stopAfter },sleep:{ _ in },touch:{ _,_,phase in
                    XCTAssertNotEqual(phase,.ended)
                    count += 1
                },release:{ releases += 1 })
                XCTFail("Revoked drag was accepted")
            } catch { XCTAssertEqual(error as? SkyIssue,.stale) }
            XCTAssertEqual(count,stopAfter)
            XCTAssertEqual(releases,stopAfter == 0 ? 0 : 1)
        }
    }

    @MainActor func testHoldAndInvalidDragDoNotTurnIntoEachOther() async throws {
        let hold = SkyStep(observation:UUID(),kind:.hold,x:0.4,y:0.3,seconds:0.8)
        var path = [SkyPressGesture.Phase]()
        try await SkyPressGesture.perform(hold,valid:{ true },sleep:{ XCTAssertEqual($0,0.8) },touch:{ _,_,phase in
            path.append(phase)
        },release:{ XCTFail() })
        XCTAssertEqual(path,[.began,.ended])
        var invalid = drag
        invalid.endY = nil
        do {
            try await SkyPressGesture.perform(invalid,valid:{ true },touch:{ _,_,_ in XCTFail() },release:{ XCTFail() })
            XCTFail()
        } catch { XCTAssertEqual(error as? SkyIssue,.invalid) }
    }
}

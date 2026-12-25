import XCTest
@testable import SaugerCore

final class BackgroundRunTests: XCTestCase {
    func testLateGrantAndExpiryCannotCancelNextRun() {
        var run = BackgroundRunState()
        let first = run.begin(shortLease:true)
        run.finish(success:true)
        let next = run.begin(shortLease:true)
        XCTAssertFalse(run.grant(first))
        XCTAssertFalse(run.expire(first,mode:.limited))
        XCTAssertEqual(run.id,next)
        XCTAssertTrue(run.grant(next))
        XCTAssertFalse(run.grant(next))
        XCTAssertFalse(run.expire(next,mode:.limited))
        XCTAssertEqual(run.mode,.continued)
        XCTAssertTrue(run.expire(next,mode:.continued))
        XCTAssertFalse(run.expire(next,mode:.continued))
        run.finish(success:false)
        XCTAssertEqual(run.outcome,.expired)
        XCTAssertTrue(run.message.contains("已停止"))
        XCTAssertNil(run.id)
    }

    func testLimitedTimeAndForegroundFallback() {
        var run = BackgroundRunState()
        let first = run.begin(shortLease:true)
        run.didEnterBackground()
        XCTAssertTrue(run.leftForeground)
        XCTAssertTrue(run.expire(first,mode:.limited))
        XCTAssertFalse(run.grant(first))
        let fallback = run.begin(shortLease:false)
        XCTAssertFalse(run.leftForeground)
        XCTAssertEqual(run.mode,.foreground)
        XCTAssertFalse(run.expire(fallback,mode:.limited))
        XCTAssertTrue(run.grant(fallback))
        run.didEnterBackground()
        run.finish(success:false)
        XCTAssertEqual(run.outcome,.stopped)
        XCTAssertFalse(run.message.isEmpty)
    }

    func testObservedProgressAndInputWait() {
        var run = BackgroundRunState()
        let key = run.begin(shortLease:true)
        XCTAssertTrue(run.grant(key))
        XCTAssertEqual(run.progress,1)
        XCTAssertFalse(run.update(waiting:false,outputBytes:0))
        XCTAssertTrue(run.update(waiting:true,outputBytes:0))
        XCTAssertTrue(run.message.contains("等待输入"))
        XCTAssertEqual(run.progress,1)
        XCTAssertTrue(run.update(waiting:false,outputBytes:14))
        XCTAssertEqual(run.progress,2)
        XCTAssertFalse(run.update(waiting:false,outputBytes:30))
        run.didEnterBackground()
        run.finish(success:true)
        XCTAssertEqual(run.outcome,.completed)
        XCTAssertTrue(run.message.contains("已完成"))
        XCTAssertEqual(run.progress,3)
        XCTAssertFalse(run.update(waiting:true,outputBytes:0))
    }
}

// Additional integration checks for the independent 011 Audit fixture.
// Append to cases.swift in an isolated test copy before running build_fixture.py.
// The fixture injects a local SSE service, a fake wire, and an in-memory notification center.
extension Audit {
    func testPrivacyBothToolInputsAndNextTurn() async throws {
        let s = try env(), p = paired(), c = UNUserNotificationCenter.current()
        c.settings = Settings()
        c.sent = []
        let wire = try await connect(s,p)
        p.setPreviews(true)
        p.setBanners(true)
        try await wait { p.banners }
        defer { p.setPreviews(false); p.setBanners(false); p.stop(); reset() }
        UIApplication.shared.applicationState = .background
        p.send("帮我看一下蓝莓订单")
        try await wait { wire.events.count == 3 }
        emit(wire,"request",[call("tool")])
        try await wait { wire.events.count == 5 }
        emit(wire,"result",[reply("帮我看一下蓝莓订单，inspect")])
        try await wait { !p.working && c.sent.count == 1 }
        XCTAssertNil(p.shown.preview)
        XCTAssertEqual(c.sent.first?.content.body,"打开 Sauger 查看")
        XCTAssertFalse(p.message.contains("正在"))
        XCTAssertFalse(p.replies.first?.text.contains("蓝莓订单") == true)
        XCTAssertFalse(p.replies.first?.text.contains("inspect") == true)
        p.send("next")
        try await wait { wire.events.count == 7 }
        emit(wire,"next",[reply("正常短回复")])
        try await wait { c.sent.count == 2 }
        XCTAssertEqual(p.shown.preview,"正常短回复")
        XCTAssertEqual(c.sent.last?.content.body,"正常短回复")
    }

    func testPrivacyActiveWindowOptOutAndLateSettings() async throws {
        reset()
        let s = try env(), a = SkyPhoneSession(), b = SkyPhoneSession()
        let c = UNUserNotificationCenter.current()
        c.settings = Settings()
        c.sent = []
        c.delivered = []
        defer { c.delay = 0; a.setBanners(false); a.setPreviews(false); b.stop(); reset() }
        a.setPreviews(true)
        a.setBanners(true)
        try await wait { a.banners && b.banners }
        b.start(s)
        UIApplication.shared.applicationState = .background
        b.insert("旧回复")
        try await wait { c.delivered.count == 1 }
        XCTAssertEqual(b.shown.preview,"旧回复")
        a.setPreviews(false)
        XCTAssertFalse(b.previews)
        XCTAssertNil(b.shown.preview)
        XCTAssertTrue(c.delivered.isEmpty)
        a.setPreviews(true)
        XCTAssertNil(b.shown.preview)
        c.delay = 100
        b.insert("排队回复")
        try await Task.sleep(for:.milliseconds(15))
        a.setBanners(false)
        a.setPreviews(false)
        try await Task.sleep(for:.milliseconds(160))
        XCTAssertFalse(b.banners)
        XCTAssertNil(b.shown.preview)
        XCTAssertEqual(c.sent.count,1)
        XCTAssertTrue(c.delivered.isEmpty)
    }

    func testPrivacyPostToolFailureAndInterruptStatus() async throws {
        let s = try env()
        for failure in [true,false] {
            let p = paired()
            Service.sequence = ["tap","finish"]
            let wire = try await connect(s,p)
            p.send("inspect")
            try await wait { wire.events.count == 3 }
            emit(wire,"request",[call("tool")])
            if failure {
                try await wait { wire.events.count == 5 }
                XCTAssertTrue((receipts(wire).first?["output"] as? String)?.contains("FAILED") == true)
                emit(wire,"result",[reply("收到")])
                try await wait { !p.working }
                XCTAssertEqual(p.message,SkyIssue.focus.localizedDescription)
            } else {
                try await wait { p.working && p.message.contains("正在处理") }
                p.interrupt()
                try await wait { !p.working && !self.receipts(wire).isEmpty }
                XCTAssertTrue(p.message.contains("打断"))
                XCTAssertEqual(receipts(wire).count,1)
                XCTAssertTrue((receipts(wire).first?["output"] as? String)?.contains("cancelled") == true)
            }
            XCTAssertFalse(p.message.contains("正在检查"))
            p.stop()
        }
        reset()
    }
}

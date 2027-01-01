import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import SaugerCore

final class SkyPhoneTests: XCTestCase {
    func testDeliveryBindsOriginalObservationToDistinctFreshSample() throws {
        let first = skySample(10)
        let newer = skySample(11)
        let step = SkyStep(observation:first.id,kind:.home)
        let delivery = try first.rechecked(with:newer,now:11.1)
        XCTAssertEqual(delivery.id,newer.id)
        XCTAssertEqual(delivery.origin?.id,first.id)
        try step.validate(for:delivery)
        try delivery.checkDelivery(11.1)
        XCTAssertThrowsError(try newer.checkDelivery(11.1))
        XCTAssertThrowsError(try delivery.checkDelivery(13.1))
        XCTAssertThrowsError(try first.rechecked(with:first,now:11))
        XCTAssertThrowsError(try first.rechecked(with:skySample(9),now:10))
        XCTAssertThrowsError(try first.rechecked(with:skySample(11,2),now:11))
        XCTAssertThrowsError(try first.rechecked(with:skySample(11,session:UUID()),now:11))
        XCTAssertThrowsError(try first.rechecked(with:skySample(31),now:31))
        XCTAssertThrowsError(try SkyStep(observation:newer.id,kind:.home).validate(for:delivery))
    }

    @MainActor func testStaticWaitAndDiscardCounts() async throws {
        let device = SkyFake([skySample(10),skySample(10.2),skySample(10.6),skySample(10.8)])
        let runner = SkyRunner(now:{device.now},validate:{})
        let answer = try await runner.run(device:device) { frame, actions in
            actions.isEmpty ? SkyStep(observation:frame.id,kind:.wait,seconds:0.2) :
                SkyStep(observation:frame.id,kind:.finish,text:"ok")
        }
        XCTAssertEqual(answer,"ok")
        XCTAssertEqual(runner.counts.waits,1)
        XCTAssertEqual(runner.counts.accepted,0)
        XCTAssertEqual(runner.counts.confirmedChanges,0)
        XCTAssertTrue(device.delivered.isEmpty)
        device.samples = [skySample(12)]
        do {
            _ = try await runner.run(device:device) { _,_ in SkyStep(observation:UUID(),kind:.home) }
            XCTFail()
        } catch { XCTAssertEqual(error as? SkyIssue,.stale) }
        XCTAssertEqual(runner.counts.dropped,1)
    }

    func testDisplaySourceEpochPacingAndStop() throws {
        var buffer = SkyScreenBuffer()
        let token = buffer.begin()
        XCTAssertTrue(buffer.offer(Data([1]),at:1,id:token))
        XCTAssertEqual(buffer.outbound(at:1,id:token),Data([1]))
        XCTAssertNil(buffer.outbound(at:4,id:token))
        XCTAssertTrue(buffer.offer(Data([2]),at:4,id:token))
        XCTAssertEqual(buffer.outbound(at:4,id:token),Data([2]))
        XCTAssertTrue(buffer.offer(Data([3]),at:4.1,id:token))
        XCTAssertNil(buffer.outbound(at:5,id:token))
        XCTAssertFalse(buffer.offer(Data([4]),at:4,id:token))
        XCTAssertEqual(buffer.outbound(at:6,id:token),Data([3]))
        buffer.clear()
        XCTAssertNil(buffer.latest)
        XCTAssertFalse(buffer.offer(Data([1]),at:10,id:token))
        let replacement = buffer.begin()
        XCTAssertFalse(buffer.offer(Data([1]),at:12,id:token))
        XCTAssertNil(buffer.outbound(at:12,id:replacement))
    }
    func testDifferentPaneProfilesThroughRealRelayAndLocalService() async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [SkyLocalService.self]
        let session = URLSession(configuration:cfg)
        defer { session.invalidateAndCancel() }
        let model = SkyPhoneRelay(transport:Relay(session:session))
        let profiles = try ["left","right"].map { try RelayProfile(endpoint:"https://station.invalid/\($0)/v1",
                                                                  model:"default",customPatch:false) }
        var owners = [SkyBinding]()
        for (index, profile) in profiles.enumerated() {
            let live = try profile.chatConnection(model:"override",options:ModelOptions(),fast:false,profiles:profiles) { url in
                if url.absoluteString == profiles[0].endpoint { return "test-left" }
                if url.absoluteString == profiles[1].endpoint { return "test-right" }
                throw SkyIssue.changed
            }
            let reply = try await model.answer("test", image:Data([1,2,3]),connection:live)
            XCTAssertEqual(reply,index == 0 ? "left" : "right")
            owners.append(SkyBinding(connection:live,chat:"same",bot:nil,project:"p",
                                     profileModel:profile.model,secondary:index == 1))
        }
        XCTAssertThrowsError(try owners[0].check(owners[1]))
        var changed = owners[0]
        changed.profileModel = "other"
        XCTAssertThrowsError(try owners[0].check(changed))
        changed = owners[0]
        changed.secondary = true
        XCTAssertThrowsError(try owners[0].check(changed))
    }

    @MainActor func testChangedRelayDuringDecisionStopsBeforeDeliveryAndNextRequest() async throws {
        let first = try SkyBinding(connection:connection(),chat:"a",bot:nil,project:"p")
        var current = first
        let second = try SkyBinding(connection:Connection("https://other.invalid",model:"vision",key:"test-right"),
                                    chat:"a",bot:nil,project:"p")
        let device = SkyFake([skySample(10),skySample(10.2)])
        let runner = SkyRunner(now:{device.now},validate:{ try first.check(current) })
        var calls = 0
        do {
            _ = try await runner.run(device:device) { frame, _ in
                calls += 1
                current = second
                return SkyStep(observation:frame.id,kind:.tap,x:0.5,y:0.4)
            }
            XCTFail()
        } catch { XCTAssertEqual(error as? SkyIssue,.changed) }
        XCTAssertTrue(device.delivered.isEmpty)
        XCTAssertEqual(calls,1)
    }

    private func connection(_ path: String = "responses", model: String = "vision", key: String = "test-only") throws -> Connection {
        try Connection("https://station.invalid/prefix/\(path)", model:model, key:key)
    }

    func testBinding() throws {
        func scope(_ c: Connection, chat: String? = "a", bot: String? = nil) -> SkyBinding {
            SkyBinding(connection:c, chat:chat, bot:bot, project:"p")
        }
        let base = try scope(connection())
        try base.check(scope(connection()))
        XCTAssertThrowsError(try base.check(scope(connection(key:"changed"))))
        XCTAssertThrowsError(try base.check(scope(connection(model:"changed"))))
        XCTAssertThrowsError(try base.check(scope(connection("messages"))))
        XCTAssertThrowsError(try base.check(scope(connection(), chat:"b")))
        XCTAssertThrowsError(try base.check(scope(connection(), bot:"bot")))
    }

    func testAllChatAdaptersAndCredentials() async throws {
        for path in ["responses","chat/completions","messages"] {
            let config = try connection(path, key:"key-\(path)")
            let mock = SkyMock { request in
                XCTAssertEqual(request.url, config.endpoint)
                XCTAssertEqual(request.value(forHTTPHeaderField:"Authorization"), path == "messages" ? nil : "Bearer key-\(path)")
                XCTAssertEqual(request.value(forHTTPHeaderField:"x-api-key"), path == "messages" ? "key-\(path)" : nil)
                let body = try XCTUnwrap(request.httpBody)
                XCTAssertEqual(try object(String(decoding:body,as:UTF8.self))["model"] as? String, "vision")
                XCTAssertTrue(String(decoding:body,as:UTF8.self).contains("AQID"))
                return [["type":"message", "content":[["type":"output_text","text":"ok"]]]]
            }
            let reply = try await SkyPhoneRelay(transport:mock).answer("inspect",image:Data([1,2,3]),connection:config)
            XCTAssertEqual(reply, "ok")
        }
    }

    func testHTTPFailuresDoNotRetryOrLeak() async throws {
        for (status, expected) in [(401,SkyIssue.denied),(403,.denied),(422,.unsupported),(429,.quota),(503,.offline)] {
            var calls = 0
            let mock = SkyMock { _ in
                calls += 1
                throw RelayHTTPFailure(status:status,retryAfter:nil,message:"sensitive")
            }
            do {
                _ = try await SkyPhoneRelay(transport:mock).answer("sensitive", connection:connection())
                XCTFail()
            } catch {
                XCTAssertEqual(error as? SkyIssue, expected)
                XCTAssertFalse(error.localizedDescription.contains("sensitive"))
                XCTAssertEqual(calls, 1)
            }
        }
    }

    func testOnlyOneValidObservedCall() async throws {
        let frame = skySample(10)
        func call(_ suffix: String) -> Object {
            ["type":"function_call","name":"phone_step","arguments":"{\"observation\":\"\(frame.id)\",\(suffix)}"]
        }
        let good = call(#""kind":"tap","x":0.2,"y":0.6"#)
        let step = try await SkyPhoneRelay(transport:SkyMock { _ in [good] }).decide("tap",frame:frame,steps:[],connection:connection())
        XCTAssertEqual(step.kind, .tap)
        for result in [[good,good], [call(#""kind":"type","text":"line\nbreak""#)],
                       [call(#""kind":"tap","x":0.2,"y":1"#)], [call(#""kind":"home","secret":"x""#)], []] {
            do {
                _ = try await SkyPhoneRelay(transport:SkyMock { _ in result }).decide("tap",frame:frame,steps:[],connection:connection())
                XCTFail()
            } catch { XCTAssertEqual(error as? SkyIssue,.invalid) }
        }
    }

    @MainActor func testScrollUsesTwoStableFramesAndReceipt() async throws {
        let device = SkyFake([skySample(10),skySample(10.2),skySample(10.7,2),skySample(11,3),skySample(11.2,3),skySample(11.4,3)])
        let runner = SkyRunner(now:{device.now}, validate:{})
        let result = try await runner.run(device:device) { frame, previous in
            if previous.isEmpty { return SkyStep(observation:frame.id,kind:.scroll,x:0.5,y:0.7,endX:0.5,endY:0.2,seconds:0.3) }
            XCTAssertEqual(previous,[.scroll])
            XCTAssertEqual(frame.jpeg,Data([3]))
            return SkyStep(observation:frame.id,kind:.finish,text:"done")
        }
        XCTAssertEqual(result,"done")
        XCTAssertEqual(device.delivered,[.scroll])
        XCTAssertEqual(runner.counts.images,2)
        XCTAssertEqual(runner.counts.confirmedChanges,1)
        XCTAssertEqual(runner.counts.duplicates,2)
    }

    @MainActor func testCancelStaleFrameReplacementAndTimeout() async throws {
        for mode in 0...4 {
            let device = SkyFake([skySample(10),skySample(10.3,mode == 0 ? 2 : 1,session:mode == 1 ? UUID() : skySession)])
            let runner = SkyRunner(now:{device.now}, validate:{})
            do {
                _ = try await runner.run(device:device) { frame, _ in
                    if mode == 2 { runner.cancel() }
                    if mode == 3 { device.now = 32 }
                    return SkyStep(observation:mode == 4 ? UUID() : frame.id,kind:.home)
                }
                XCTFail()
            } catch {
                if mode == 2 { XCTAssertTrue(error is CancellationError) }
                else { XCTAssertEqual(error as? SkyIssue,.stale) }
                XCTAssertTrue(device.delivered.isEmpty)
            }
        }
    }

    @MainActor func testUncertainDeliveryNeverReplays() async throws {
        let device = SkyFake([skySample(10),skySample(10.3)])
        device.fail = true
        let runner = SkyRunner(now:{device.now},validate:{})
        do {
            _ = try await runner.run(device:device) { frame, _ in SkyStep(observation:frame.id,kind:.type,text:"private") }
            XCTFail()
        } catch { XCTAssertEqual(error as? SkyIssue,.uncertain) }
        XCTAssertEqual(device.delivered,[.type])
        XCTAssertFalse(runner.counts.report.contains("private"))
    }
}

private struct SkyMock: Transport {
    let receive: (URLRequest) throws -> [Object]
    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] { try receive(request) }
}

/// Fully local URL loading fixture. Reject a credential even on the right host
/// if the selected relay's path, model or payload is wrong.
private final class SkyLocalService: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    private func payload() -> Data? {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating:0,count:4096)
        while data.count < 32_768 {
            let count = stream.read(&buffer,maxLength:buffer.count)
            guard count >= 0 else { return nil }
            if count == 0 { return data }
            data.append(contentsOf:buffer.prefix(count))
        }
        return nil
    }
    override func startLoading() {
        guard let url = request.url, url.host == "station.invalid",
              let side = ["left","right"].first(where:{ url.path == "/\($0)/v1/responses" }),
              request.value(forHTTPHeaderField:"Authorization") == "Bearer test-\(side)",
              let data = payload(), let body = try? object(String(decoding:data,as:UTF8.self)),
              body["model"] as? String == "override", body["store"] as? Bool == false,
              String(decoding:data,as:UTF8.self).contains("AQID") else {
            client?.urlProtocol(self,didFailWithError:URLError(.userAuthenticationRequired))
            return
        }
        let stream = """
        data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"\(side)"}]}]}}


        """
        let response = HTTPURLResponse(url:url,statusCode:200,httpVersion:nil,headerFields:["Content-Type":"text/event-stream"])!
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:Data(stream.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private let skySession = UUID()
private func skySample(_ time: Double, _ byte: UInt8 = 1, session: UUID = skySession) -> SkyFrame {
    SkyFrame(id: UUID(),session:session,time:time,jpeg:Data([byte]),width:300,height:600)
}

@MainActor private final class SkyFake: SkyDevice {
    var now = 9.5
    var samples: [SkyFrame]
    var delivered: [SkyStep.Kind] = []
    var fail = false
    init(_ samples: [SkyFrame]) { self.samples = samples }
    func frame(after: Double) async throws -> SkyFrame {
        guard !samples.isEmpty else { throw SkyIssue.screen }
        let frame = samples.removeFirst()
        now = frame.time
        return frame
    }
    func deliver(_ step: SkyStep, on frame: SkyFrame, check: @escaping @MainActor () throws -> Void) async throws {
        try step.validate(for:frame)
        try frame.checkDelivery(now)
        try check()
        delivered.append(step.kind)
        if fail { throw URLError(.timedOut) }
    }
}

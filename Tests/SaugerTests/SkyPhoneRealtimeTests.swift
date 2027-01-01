import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import SaugerCore

final class SkyPhoneRealtimeTests: XCTestCase {
    private func running(control: Bool = true) throws -> SkyRealtimeState {
        var machine = SkyRealtimeState(model:"same+model",control:control)
        let (created,updated) = setup(control:control)
        _ = try machine.receive(created)
        _ = try machine.receive(updated)
        return machine
    }

    func testManualInterruptWithdrawsBothCommittedAndUnfinishedBargeIn() throws {
        for committed in [false,true] {
            var machine = try running()
            _ = try machine.text("first",image:nil)
            _ = try machine.receive(["type":"response.created","response":["id":"old"]])
            let start: Object = ["type":"input_audio_buffer.speech_started","item_id":"second"]
            let commit: Object = ["type":"input_audio_buffer.committed","item_id":"second"]
            _ = try machine.receive(start)
            if committed { _ = try machine.receive(commit) }
            let cancelled = machine.interrupt(played:0)
            XCTAssertEqual(cancelled.contains {
                if case .write(let event) = $0 { return event["type"] as? String == "input_audio_buffer.clear" }
                return false
            },!committed)
            let done: Object = ["type":"response.done","response":["id":"old","status":"cancelled"]]
            let effects = try machine.receive(done)
            XCTAssertEqual(effects.count,1)
            guard case .usage = effects.first else { return XCTFail() }
            XCTAssertTrue(try machine.receive(start).isEmpty)
            XCTAssertTrue(try machine.receive(commit).isEmpty)
            XCTAssertTrue(machine.canText)
            _ = try machine.receive(["type":"input_audio_buffer.speech_started","item_id":"third"])
            XCTAssertEqual(try machine.receive(["type":"input_audio_buffer.committed","item_id":"third"]).count,2)
        }
    }

    func testInterruptedBeforeResponseCreatedResumesExactlyOnce() throws {
        var machine = try running()
        _ = try machine.text("first",image:nil)
        _ = try machine.receive(["type":"input_audio_buffer.speech_started","item_id":"second"])
        _ = try machine.receive(["type":"input_audio_buffer.committed","item_id":"second"])
        let effects = try machine.receive(["type":"response.created","response":["id":"old"]])
        guard case .write(let event) = effects.first else { return XCTFail() }
        XCTAssertEqual(event["type"] as? String,"response.cancel")
        let done: Object = ["type":"response.done","response":["id":"old","status":"cancelled"]]
        XCTAssertEqual(try machine.receive(done).count,3)
        XCTAssertTrue(try machine.receive(done).isEmpty)
        XCTAssertTrue(try machine.receive(["type":"error","error":["code":"response_cancel_not_active"]]).isEmpty)
        XCTAssertTrue(machine.busy)
    }

    func testReplayAudioAndTruncateExactPartAfterResponseEnded() throws {
        var machine = try running()
        _ = try machine.text("reply",image:nil)
        _ = try machine.receive(["type":"response.created","response":["id":"a"]])
        let data = Data(repeating:1,count:4800)
        let packet: Object = ["type":"response.output_audio.delta","response_id":"a","item_id":"item",
                              "content_index":2,"event_id":"packet","delta":data.base64EncodedString()]
        XCTAssertEqual(try machine.receive(packet).count,1)
        XCTAssertTrue(try machine.receive(packet).isEmpty)
        _ = try machine.receive(["type":"response.done","response":["id":"a","status":"completed","output":[Object]()] as Object])
        let effects = machine.interrupt(played:51)
        guard case .write(let truncate) = effects.last else { return XCTFail() }
        XCTAssertEqual(truncate["content_index"] as? Int,2)
        XCTAssertEqual(truncate["audio_end_ms"] as? Int,51)
        XCTAssertEqual(machine.interrupt(played:0).count,1)
    }

    func testNoToolsMayBeInjectedIntoViewOnlySession() throws {
        var machine = SkyRealtimeState(model:"same+model",control:false)
        let (created,updated) = setup(control:true)
        _ = try machine.receive(created)
        XCTAssertThrowsError(try machine.receive(updated))
        XCTAssertFalse(machine.canCapture)
    }

    @MainActor func testProbeSuspendsCapturedAudioAndRejectsUnrelatedReply() async throws {
        let binding = try owner()
        let wire = LocalSkyWire()
        let channel = SkyRealtimeChannel(owner:binding,control:false,wire:wire,live:{binding})
        channel.authorized = { true }
        var result: Bool?
        channel.output = { if case .probeResult(let value) = $0 { result = value } }
        try channel.start()
        let (created,accepted) = setup()
        wire.incoming.yield(created)
        await waitUntil { wire.events.count == 1 }
        wire.incoming.yield(accepted)
        await waitUntil { channel.state.ready }
        channel.append(Data([0,0]))
        channel.text("test",image:nil,probe:true)
        channel.append(Data([1,1]))
        XCTAssertFalse(channel.share(Data([1])))
        await waitUntil { wire.events.count == 3 }
        XCTAssertEqual(wire.events.compactMap { $0["type"] as? String },["session.update","input_audio_buffer.clear","response.create"])
        wire.incoming.yield(["type":"input_audio_buffer.speech_started","item_id":"unexpected"])
        wire.incoming.yield(["type":"response.created","response":["id":"r"]])
        let reply: Object = ["role":"assistant","type":"message","content":[["type":"output_text","text":"wrong"]]]
        wire.incoming.yield(["type":"response.done","response":["id":"r","status":"completed","output":[reply]] as Object])
        await waitUntil { result != nil }
        XCTAssertEqual(result,false)
        channel.append(Data([2,2]))
        await waitUntil { wire.events.count == 4 }
        XCTAssertEqual(wire.events.last?["audio"] as? String,Data([2,2]).base64EncodedString())
        channel.close()
    }

    @MainActor func testRevokeBeforeQueueDrainsDiscardsAudioImagesAndText() async throws {
        let binding = try owner()
        let wire = LocalSkyWire()
        let channel = SkyRealtimeChannel(owner:binding,control:false,wire:wire,live:{binding})
        var granted = true
        var issue: SkyIssue?
        channel.authorized = { granted }
        channel.failed = { issue = $0 }
        try channel.start()
        let (created,accepted) = setup()
        wire.incoming.yield(created)
        await waitUntil { wire.events.count == 1 }
        wire.incoming.yield(accepted)
        await waitUntil { channel.state.ready }
        channel.append(Data([0,1]))
        XCTAssertTrue(channel.share(Data([2,3])))
        channel.text("private",image:nil)
        granted = false
        await waitUntil { wire.closed }
        XCTAssertEqual(issue,.microphone)
        XCTAssertEqual(wire.events.count,1)
        XCTAssertFalse(channel.state.canCapture)
    }

    @MainActor func testMissingGrantNeverSendsCredentialsOrConnects() async throws {
        let binding = try owner()
        let wire = LocalSkyWire()
        let channel = SkyRealtimeChannel(owner:binding,control:false,wire:wire,live:{binding})
        XCTAssertThrowsError(try channel.start()) { XCTAssertEqual($0 as? SkyIssue,.microphone) }
        XCTAssertNil(wire.request)
        XCTAssertTrue(wire.events.isEmpty)
        channel.close()
    }

    func testProbeHasNoHistoryToolsAudioOrImage() throws {
        var machine = try running()
        let output = try machine.text("never forward this",image:Data([1,2,3]),probe:true)
        XCTAssertFalse(machine.canShare)
        guard case .write(let event) = output.last, let response = event["response"] as? Object else { return XCTFail() }
        let body = try json(event)
        XCTAssertFalse(body.contains("never forward this"))
        XCTAssertFalse(body.contains("input_image"))
        XCTAssertEqual(response["conversation"] as? String,"none")
        XCTAssertEqual(response["tool_choice"] as? String,"none")
        XCTAssertEqual(response["output_modalities"] as? [String],["text"])
        _ = try machine.receive(["type":"response.created","response":["id":"probe"]])
        let done = try machine.receive(["type":"response.done","response":["id":"probe","status":"completed","output":[tool]] as Object])
        XCTAssertEqual(done.count,2)
        guard case .probeResult(false) = done.last else { return XCTFail() }
        XCTAssertTrue(machine.canText)
        XCTAssertThrowsError(try machine.receipt("c",result:"x"))
    }

    func testCommitBeforeOldDoneAndLateCancelledTool() throws {
        var machine = try running()
        _ = try machine.text("a",image:nil)
        _ = try machine.receive(["type":"response.created","response":["id":"old"]])
        _ = try machine.receive(["type":"input_audio_buffer.speech_started","item_id":"new"])
        let committed: Object = ["type":"input_audio_buffer.committed","item_id":"new"]
        XCTAssertTrue(try machine.receive(committed).isEmpty)
        let old: Object = ["type":"response.done","response":["id":"old","status":"completed","output":[tool]] as Object]
        let next = try machine.receive(old)
        XCTAssertEqual(next.count,3)
        XCTAssertTrue(try machine.receive(committed).isEmpty)
        _ = try machine.receive(["type":"response.created","response":["id":"fresh"]])
        XCTAssertTrue(try machine.receive(old).isEmpty)
        _ = try machine.receive(["type":"response.done","response":["id":"fresh","status":"completed","output":[tool]] as Object])
        let cancelled = try machine.receive(["type":"input_audio_buffer.speech_started","item_id":"newer"])
        XCTAssertTrue(cancelled.contains { if case .cancelTool = $0 { return true }; return false })
        XCTAssertThrowsError(try machine.receipt("c",result:"late"))
        XCTAssertEqual(try machine.receive(["type":"input_audio_buffer.committed","item_id":"newer"]).count,2)
    }

    func testCompletedReplyFragmentsPrivacyAndRouting() throws {
        var machine = try running(control:false)
        _ = try machine.text("text",image:nil)
        _ = try machine.receive(["type":"response.created","response":["id":"r"]])
        for (id,part) in [("a","[help] "),("b","请选择"),("b","请选择"),("c","应用")] {
            let event: Object = ["type":"response.output_audio_transcript.delta","event_id":id,"response_id":"r","delta":part]
            XCTAssertTrue(try machine.receive(event).isEmpty)
        }
        let completed: Object = ["type":"response.done","response":["id":"r","status":"completed","output":[["type":"message","role":"assistant"]]] as Object]
        guard case .reply(let merged) = try machine.receive(completed).last else { return XCTFail() }
        XCTAssertTrue(try machine.receive(completed).isEmpty)
        let note = SkyNote(merged)
        XCTAssertEqual(note.kind,.help)
        XCTAssertEqual(note.text,"请选择应用")
        for background in [false,true] {
            for enabled in [false,true] {
                for authorized in [false,true] {
                    XCTAssertEqual(note.banner(background:background,enabled:enabled,authorized:authorized),
                                   background && enabled && authorized)
                }
            }
        }
        for raw in ["[progress] step","[done] finished"] {
            XCTAssertFalse(SkyNote(raw).banner(background:true,enabled:true,authorized:true))
        }
        XCTAssertNil(note.preview(enabled:false,input:nil,key:nil))
        XCTAssertNil(note.preview(enabled:true,input:"选择",key:nil))
        XCTAssertNil(SkyNote("abc1234").preview(enabled:true,input:nil,key:"abc1234"))
        XCTAssertNil(SkyNote("token: secret").preview(enabled:true,input:nil,key:nil))
        XCTAssertLessThanOrEqual(try XCTUnwrap(SkyNote(String(repeating:"中",count:90)).preview(enabled:true,input:nil,key:nil)).utf8.count,160)
        let reply = SkyReply(text:"hello")
        let lease = UUID()
        let url = try XCTUnwrap(SkyReplyRoute(lease:lease,reply:reply.id).url)
        let route = try XCTUnwrap(SkyReplyRoute(url))
        XCTAssertTrue(route.accepts(lease,replies:[reply]))
        XCTAssertFalse(route.accepts(UUID(),replies:[reply]))
        XCTAssertFalse(route.accepts(lease,replies:[]))
        XCTAssertNil(SkyReplyRoute(URL(string:url.absoluteString+"?action=run")!))
    }
    private func owner(_ path: String = "left/v1/responses", key: String = "fake-A") throws -> SkyBinding {
        SkyBinding(connection:try Connection("https://local.invalid:8443/\(path)",model:"same+model",key:key),
                   chat:"one",bot:nil,project:"project")
    }

    func testPinnedWebSocketPathAndAuthorization() throws {
        for path in ["left/v1/responses","left/v1/chat/completions"] {
            let request = try SkyRealtimeAPI.request(owner(path).connection)
            XCTAssertEqual(request.url?.absoluteString,"wss://local.invalid:8443/left/v1/realtime?model=same%2Bmodel")
            XCTAssertEqual(request.value(forHTTPHeaderField:"Authorization"),"Bearer fake-A")
            XCTAssertFalse(request.url!.absoluteString.contains("fake-A"))
            XCTAssertNil(request.httpBody)
        }
        XCTAssertThrowsError(try SkyRealtimeAPI.request(owner("left/v1/messages").connection))
        for (code,issue) in [(301,SkyIssue.unsupported),(401,.denied),(403,.denied),(404,.unsupported),
                             (429,.quota),(503,.offline)] {
            XCTAssertEqual(SkyRealtimeAPI.failure(status:code),issue)
        }
    }

    private func setup(control: Bool = false) -> (Object,Object) {
        let created: Object = ["type":"session.created","session":["type":"realtime","model":"same+model"]]
        var session = SkyRealtimeAPI.setup(control:control)["session"] as! Object
        session["model"] = "same+model"
        return (created,["type":"session.updated","session":session])
    }

    func testNoCaptureUntilMatchingModelAudioAndNoSecondaryTranscription() throws {
        for problem in ["model","format","transcription","turn_detection","tools"] {
            var machine = SkyRealtimeState(model:"same+model",control:true)
            let (created,updated) = setup(control:true)
            XCTAssertThrowsError(try machine.append(Data([1,2])))
            _ = try machine.receive(created)
            XCTAssertThrowsError(try machine.append(Data([1,2])))
            var session = updated["session"] as! Object
            var audio = session["audio"] as! Object
            var input = audio["input"] as! Object
            if problem == "model" { session["model"] = "other" }
            if problem == "tools" { session["tools"] = [] }
            if problem == "format" { input["format"] = ["type":"audio/pcmu"] }
            if problem == "transcription" { input["transcription"] = ["model":"unselected"] }
            if problem == "turn_detection" { input["turn_detection"] = ["type":"semantic_vad"] }
            audio["input"] = input
            session["audio"] = audio
            XCTAssertThrowsError(try machine.receive(["type":"session.updated","session":session]))
            XCTAssertFalse(machine.ready)
        }
    }

    func testSyntheticSpeechInterruptionDropsLateAudioAndToolCalls() throws {
        var machine = SkyRealtimeState(model:"same+model",control:true)
        let (created,updated) = setup(control:true)
        _ = try machine.receive(created)
        _ = try machine.receive(updated)
        XCTAssertThrowsError(try machine.append(Data([1])))
        let pcm = Data(repeating:7,count:4800)
        let packet = try machine.append(pcm)
        XCTAssertEqual(packet["audio"] as? String,pcm.base64EncodedString())
        _ = try machine.receive(["type":"input_audio_buffer.speech_started","item_id":"speech"])
        _ = try machine.receive(["type":"input_audio_buffer.committed","item_id":"speech"])
        _ = try machine.receive(["type":"response.created","response":["id":"r"]])
        let event: Object = ["type":"response.output_audio.delta","response_id":"r","item_id":"output","delta":pcm.base64EncodedString()]
        guard case .audio(let audio) = try machine.receive(event).first else { return XCTFail() }
        XCTAssertEqual(audio,pcm)
        let effects = machine.interrupt(played:75)
        guard case .write(let cancel) = effects[1], case .write(let truncate) = effects[2] else { return XCTFail() }
        XCTAssertEqual(cancel["type"] as? String,"response.cancel")
        XCTAssertEqual(truncate["audio_end_ms"] as? Int,75)
        XCTAssertTrue(try machine.receive(event).isEmpty)
        let done = try machine.receive(["type":"response.done","response":["id":"r","status":"completed","output":[tool]] as Object])
        XCTAssertEqual(done.count,1)
        guard case .usage = done.first else { return XCTFail() }
        XCTAssertFalse(machine.busy)
        machine.close()
        XCTAssertThrowsError(try machine.append(pcm))
        XCTAssertThrowsError(try machine.receive(created))
    }

    private var tool: Object {
        ["name":"control_phone","type":"function_call","call_id":"c","arguments":#"{"request":"tap"}"#]
    }

    func testToolRequiresConsentFinalEventAndSingleReceipt() throws {
        for allowed in [false,true] {
            var state = SkyRealtimeState(model:"same+model",control:allowed)
            let (created,updated) = setup(control:allowed)
            _ = try state.receive(created)
            _ = try state.receive(updated)
            let typed = try state.text("test",image:Data([1,2,3]))
            guard case .write(let message) = typed.first else { return XCTFail() }
            XCTAssertTrue(try json(message).contains("AQID"))
            _ = try state.receive(["type":"response.created","response":["id":"r"]])
            XCTAssertTrue(try state.receive(["type":"response.function_call_arguments.done","arguments":"partial"]).isEmpty)
            let done: Object = ["type":"response.done","response":["id":"r","status":"completed","output":[tool]] as Object]
            if !allowed { XCTAssertThrowsError(try state.receive(done)); continue }
            guard case .control("c","tap") = try state.receive(done).last else { return XCTFail() }
            XCTAssertTrue(try state.receive(done).isEmpty)
            XCTAssertThrowsError(try state.receipt("stale",result:"x"))
            XCTAssertEqual(try state.receipt("c",result:"verified").count,3)
            XCTAssertThrowsError(try state.receipt("c",result:"replay"))
        }
    }

    @MainActor func testOfflineDuplexChannelStationChangeStopAndReconnect() async throws {
        let first = try owner()
        let other = try owner("right/v1/responses",key:"fake-B")
        var live = first
        let (start,accepted) = setup()
        let wire = LocalSkyWire()
        let link = SkyRealtimeChannel(owner:first,control:false,wire:wire,live:{live})
        link.authorized = { true }
        var failed: SkyIssue?
        var text = ""
        link.failed = { failed = $0 }
        link.output = { if case .reply(let value) = $0 { text = value } }
        try link.start()
        wire.incoming.yield(start)
        await waitUntil { wire.events.count == 1 }
        wire.incoming.yield(accepted)
        await waitUntil { link.state.ready }
        link.append(Data([0,0,1,0]))
        link.text("text",image:nil)
        await waitUntil { wire.events.count == 4 }
        XCTAssertEqual(wire.events.compactMap{$0["type"] as? String},["session.update","input_audio_buffer.append","conversation.item.create","response.create"])
        wire.incoming.yield(["type":"response.created","response":["id":"r"]])
        let reply: Object = ["role":"assistant","type":"message","content":[["type":"output_audio","transcript":"hello"]]]
        wire.incoming.yield(["type":"response.done","response":["id":"r","status":"completed","output":[reply]] as Object])
        await waitUntil { text == "hello" }
        live = other
        link.append(Data([1,2]))
        XCTAssertEqual(failed,.changed)
        XCTAssertTrue(wire.closed)
        XCTAssertEqual(wire.events.count,4)
        let reconnect = LocalSkyWire()
        let fresh = SkyRealtimeChannel(owner:other,control:false,wire:reconnect,live:{live})
        fresh.authorized = { true }
        try fresh.start()
        XCTAssertEqual(reconnect.request?.value(forHTTPHeaderField:"Authorization"),"Bearer fake-B")
        XCTAssertTrue(reconnect.events.isEmpty)
        fresh.close()
        reconnect.incoming.yield(accepted)
        fresh.append(Data([0,1]))
        XCTAssertTrue(reconnect.events.isEmpty)
        XCTAssertTrue(reconnect.closed)
    }

    @MainActor func testAuthAndDisconnectNeverRetryOrLogPayload() async throws {
        for failure in [SkyIssue.denied,.offline] {
            let binding = try owner()
            let wire = LocalSkyWire()
            let channel = SkyRealtimeChannel(owner:binding,control:false,wire:wire,live:{binding})
            channel.authorized = { true }
            var issue: SkyIssue?
            channel.failed = { issue = $0 }
            try channel.start()
            if failure == .denied {
                wire.incoming.yield(["type":"error","error":["code":"invalid_api_key","message":"private payload"]])
            } else { wire.incoming.finish(throwing:URLError(.networkConnectionLost)) }
            await waitUntil { issue != nil }
            XCTAssertEqual(issue,failure)
            XCTAssertTrue(wire.closed)
            XCTAssertTrue(wire.events.isEmpty)
            XCTAssertFalse(issue!.localizedDescription.contains("private payload"))
        }
    }

    @MainActor private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<100 {
            if condition() { return }
            try? await Task.sleep(for:.milliseconds(5))
        }
        XCTFail("Missing local wire event")
    }

    func testScopedOptInHistoryAndDeletion() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        func store(_ bot: String?, secondary: Bool = false) throws -> SkyReplyStore {
            try SkyReplyStore(root:root,endpoint:"https://private.invalid/path",profile:"default",model:"voice",
                              project:"project",chat:"chat",bot:bot,secondary:secondary)
        }
        let history = try store(nil)
        XCTAssertNil(try history.load())
        XCTAssertFalse(FileManager.default.fileExists(atPath:root.path))
        try history.save((0..<40).map { SkyReply(text:"answer \($0)") })
        XCTAssertEqual(try history.load()?.count,30)
        XCTAssertNil(try store("bot").load())
        XCTAssertNil(try store(nil,secondary:true).load())
        XCTAssertFalse(String(decoding:try Data(contentsOf:history.file),as:UTF8.self).contains("private.invalid"))
        try history.save([])
        XCTAssertEqual(try history.load(),[])
        try history.disable()
        XCTAssertNil(try history.load())
    }

    func testUnicodeAndLongTextApprovalAndRedactedTimings() throws {
        let value = String(repeating:"你好",count:128)
        let permit = try SkyPastePermit(value,revision:2,now:100)
        XCTAssertTrue(permit.allows(value,revision:2,now:120))
        XCTAssertFalse(permit.allows(value,revision:3,now:120))
        XCTAssertFalse(permit.allows(value+"!",revision:2,now:120))
        XCTAssertFalse(permit.allows(value,revision:2,now:190))
        XCTAssertFalse(SkyPastePermit.viaKeys(value))
        XCTAssertTrue(SkyPastePermit.viaKeys("short"))
        XCTAssertFalse(SkyPastePermit.valid("secret\nsubmit"))
        XCTAssertFalse(SkyPastePermit.valid(String(repeating:"a",count:4097)))
        var timing = SkyTimings()
        timing.connected(0.5)
        timing.begin(1)
        timing.sent(4800)
        timing.end(1.75)
        timing.begin(2)
        timing.cancel()
        timing.end(99)
        XCTAssertEqual(timing.completed,1)
        XCTAssertTrue(timing.report.contains("750 ms"))
        XCTAssertFalse(timing.report.contains(value))
    }
}

@MainActor private final class LocalSkyWire: SkyWire {
    let incoming: AsyncThrowingStream<Object,Error>.Continuation
    private var iterator: AsyncThrowingStream<Object,Error>.Iterator
    var request: URLRequest?
    var events: [Object] = []
    var closed = false
    init() {
        let (events,sink) = AsyncThrowingStream<Object,Error>.makeStream()
        iterator = events.makeAsyncIterator()
        incoming = sink
    }
    func connect(_ request: URLRequest) throws { self.request = request }
    func read() async throws -> Object {
        var copy = iterator
        guard let event = try await copy.next() else { throw SkyIssue.offline }
        iterator = copy
        return event
    }
    func send(_ event: Object) async throws { events.append(event) }
    func close() { closed = true; incoming.finish() }
}

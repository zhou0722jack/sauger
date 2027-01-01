import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import SaugerCore

@MainActor private final class TestDisplay: SkyScreenCapture {
    var generation = UUID()
    var active = true
    var portrait = true
    var permission = true
    var width = 160
    var height = 320
    var direction = SkyOrientation.portrait
    var time = 10.0
    var offset = 0.0
    var changed = false
    var wrong = false
    var masked = false
    var samples = 0
    var emit: ((Data,Double) -> Void)?
    var ended: (() -> Void)?
    var controls = false
    func start(frame: @escaping (Data,Double)->Void,ended:@escaping ()->Void) throws {
        emit = frame
        self.ended = ended
    }
    func checkSharing() throws { guard active else { throw SkyIssue.displayExpired } }
    func close() { active = false }
    func requireControlEvidence() throws {
        guard permission else { throw SkyIssue.denied }
        controls = true
    }
    static func grid(_ alternate: Bool, masked: Bool = false, mirrored: Bool = false) throws -> SkyDisplaySignature {
        var pixels = [UInt8](repeating:255,count:SkyDisplaySignature.columns * SkyDisplaySignature.rows * 4)
        for i in stride(from:0,to:pixels.count,by:4) {
            let x = (i/4) % SkyDisplaySignature.columns, y = (i/4) / SkyDisplaySignature.columns
            let column = mirrored ? SkyDisplaySignature.columns - 1 - x : x
            let corner = column < 31 && y < 55
            let value: UInt8 = corner ? 110 : ((column/3 + y/7) % 2 == 0) == alternate ? 220 : 50
            for c in 0..<3 { pixels[i+c] = masked && i < 4096 ? 0 : value }
        }
        return try SkyDisplaySignature(rgba:pixels)
    }
    func signature(of jpeg: Data) throws -> SkyDisplaySignature {
        guard jpeg.first == 11 || jpeg.first == 12 else { throw SkyIssue.invalid }
        return try Self.grid(jpeg.first == 12,mirrored:wrong)
    }
    func controlSample() throws -> SkyDisplaySample {
        samples += 1
        guard active else { throw SkyIssue.displayExpired }
        guard portrait else { throw SkyIssue.displayGeometry }
        return SkyDisplaySample(stream:generation,time:time+offset,width:width,height:height,
                                jpeg:Data([changed ? 22 : 21]),signature:try Self.grid(changed,masked:masked),
                                orientation:direction)
    }
}

@MainActor private final class PairedWitness: SkyDevice {
    let display: TestDisplay
    var session = UUID()
    var count = 0
    var effects = 0
    var discards = 0
    func discardSamples() { discards += 1 }
    var afterDelivery: (() -> Void)?
    var beforeCheck: (() -> Void)?
    var switched = false
    var connected = true
    var direction = SkyOrientation.portrait
    var received = Set<UUID>()
    init(_ display: TestDisplay) { self.display = display }
    func frame(after: Double) async throws -> SkyFrame {
        guard connected else { throw SkyIssue.screen }
        count += 1
        display.time = after + 0.05
        display.changed = switched
        display.emit?(Data([switched ? 22 : 21]),display.time + display.offset)
        let wide = direction != .portrait
        return SkyFrame(id:UUID(),session:session,time:display.time,jpeg:Data([switched ? 12 : 11]),
                        width:wide ? 320 : 160,height:wide ? 160 : 320,orientation:direction)
    }
    func deliver(_ step: SkyStep,on frame: SkyFrame,check: @escaping @MainActor () throws -> Void) async throws {
        try frame.checkDelivery(display.time)
        try step.validate(for:frame)
        beforeCheck?()
        try check()
        guard connected, frame.session == session, received.insert(step.observation).inserted else { throw SkyIssue.stale }
        effects += 1
        switched = true
        afterDelivery?()
    }
}

private struct SyntheticStation: Transport {
    let respond: @MainActor (URLRequest) throws -> [Object]
    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        try await respond(request)
    }
}

@MainActor private final class SharingFixture {
    let display = TestDisplay()
    lazy var local = PairedWitness(display)
    var current: SkyBinding
    var opened = 0
    var ready = 0
    var failures: [SkyIssue] = []
    var uploads: [Data] = []
    var counts = SkyCounts()
    var beforeReply: (() -> Void)?
    var foreground = true
    var gate = SkyPhoneStartGate()

    init() throws {
        let connection = try Connection("https://station.invalid/synthetic/responses",model:"fixture",key:"fixture-key")
        current = SkyBinding(connection:connection,chat:"chat",bot:nil,project:"project",secondary:true)
    }

    func open(_ mode: SkyPhoneMode, touch: Bool = true, deviceReady: Bool = true,
              age: Double = 0, includePair: Bool? = nil) async throws -> SkyPhoneSharing {
        let ticket = gate.begin(SkyPhoneConsent(current,mode:mode),now:display.time - age)
        XCTAssertTrue(gate.approve(.voice,ticket:ticket,now:display.time - age,foreground:true))
        if mode.controls && touch {
            XCTAssertTrue(gate.approve(.touch,ticket:ticket,now:display.time - age,foreground:true))
        }
        var pair: SkyPhoneSharing.Pair?
        if includePair ?? (mode.controls && deviceReady && touch) {
            let sample = try await local.frame(after:display.time)
            pair = (local,try SkyDisplayTarget(sample,now:display.time))
        }
        let run = try SkyPhoneSharing(mode:mode,binding:current,gate:&gate,ticket:ticket,
            foreground:foreground,ready:deviceReady,pair:pair,make:{
                opened += 1
                return display
            },now:{ self.display.time },live:{ self.current })
        try run.start(foreground:{ self.foreground },ready:{ self.ready += 1 },failed:{ self.failures.append($0) })
        return run
    }

    func select() {
        display.time += 0.1
        display.emit?(Data([21]),display.time)
    }

    func answer(_ run: SkyPhoneSharing) async throws -> String {
        let model = SkyPhoneRelay(transport:SyntheticStation { [self] request in
            XCTAssertEqual(request.url?.absoluteString,"https://station.invalid/synthetic/responses")
            XCTAssertEqual(request.value(forHTTPHeaderField:"Authorization"),"Bearer fixture-key")
            let body = try object(String(decoding:XCTUnwrap(request.httpBody),as:UTF8.self))
            XCTAssertEqual(body["model"] as? String,"fixture")
            let messages = try XCTUnwrap(body["input"] as? [Object])
            let parts = try XCTUnwrap(messages.last?["content"] as? [Object])
            XCTAssertEqual(parts.count,2)
            XCTAssertEqual(parts.first?["text"] as? String,"synthetic voice")
            let url = try XCTUnwrap(parts.last?["image_url"] as? String)
            let encoded = try XCTUnwrap(url.split(separator:",").last)
            uploads.append(try XCTUnwrap(Data(base64Encoded:String(encoded))))
            beforeReply?()
            if !display.controls {
                XCTAssertTrue((body["tools"] as? [Object] ?? []).isEmpty)
                return [["type":"message","content":[["type":"output_text","text":"viewed"]]]]
            }
            let instructions = try XCTUnwrap(body["instructions"] as? String)
            let observation = try XCTUnwrap(instructions.components(separatedBy:"observation must be ").last?.prefix(36))
            XCTAssertNotNil(UUID(uuidString:String(observation)))
            let step = uploads.count == 1 ? #""kind":"tap","x":0.4,"y":0.5"# : #""kind":"finish","text":"verified""#
            return [["type":"function_call","name":"phone_step","arguments":"{\"observation\":\"\(observation)\",\(step)}"]]
        })
        return try await run.answer("synthetic voice",model:model,update:{ self.counts.add($0) },authorize:{})
    }
}

final class SkyPhoneDisplayTests: XCTestCase {
    func testNativeAndAlreadyOrientedBuffersRequireFullUnmirroredScene() throws {
        let fixed = CGRect(x:0,y:0,width:768,height:1024)
        let wide = CGRect(x:0,y:0,width:1024,height:768)
        for left in [false,true] {
            let direction = left ? SkyOrientation.landscapeLeft : .landscapeRight
            func panel(_ scene: CGRect, pad: Bool = true) -> SkyPanel? {
                SkyPanel(orientation:direction,native:CGSize(width:1536,height:2048),
                         screen:wide,scene:scene,pad:pad)
            }
            let target = try XCTUnwrap(panel(wide))
            XCTAssertNil(panel(wide,pad:false))
            XCTAssertNil(panel(wide.insetBy(dx:200,dy:0)))
            XCTAssertNil(panel(wide.offsetBy(dx:1,dy:1)))
            XCTAssertTrue(target.matchesScene(wide,fixed:fixed) {
                left ? CGPoint(x:768-$0.y,y:$0.x) : CGPoint(x:$0.y,y:1024-$0.x)
            })
            XCTAssertFalse(target.matchesScene(wide,fixed:fixed) {
                left ? CGPoint(x:$0.y,y:1024-$0.x) : CGPoint(x:768-$0.y,y:$0.x)
            })
            XCTAssertFalse(target.matchesScene(wide,fixed:fixed) { CGPoint(x:$0.y,y:$0.x) })
            for exif in 0...9 {
                XCTAssertEqual(target.acceptsBuffer(width:2048,height:1536,exif:exif),exif == 1)
                XCTAssertEqual(target.acceptsBuffer(width:1536,height:2048,exif:exif),exif == (left ? 8 : 6))
                XCTAssertFalse(target.acceptsBuffer(width:1024,height:768,exif:exif))
            }
        }
    }

    @MainActor func testLandscapeSharingAndHybridThroughProductionRelay() async throws {
        for side in [SkyOrientation.landscapeLeft,.landscapeRight] {
            for mode in [SkyPhoneMode.display,.hybrid] {
                let f = try SharingFixture()
                f.display.width = 320
                f.display.height = 160
                f.display.direction = side
                f.local.direction = side
                let run = try await f.open(mode)
                defer { run.close() }
                f.select()
                let result = try await f.answer(run)
                XCTAssertEqual(result,mode.controls ? "verified" : "viewed")
                XCTAssertEqual(f.uploads,mode.controls ? [Data([21]),Data([22])] : [Data([21])])
                XCTAssertEqual(f.local.effects,mode.controls ? 1 : 0)
                XCTAssertEqual(f.local.count,mode.controls ? 5 : 0)
            }
        }
    }

    @MainActor func testSameSizeLandscapeChangesCannotAuthorizeOrReplay() async throws {
        for scenario in ["picker","mirror","pair","both","boundary","background","revoke","old"] {
            let f = try SharingFixture()
            f.display.width = 320
            f.display.height = 160
            f.display.direction = .landscapeLeft
            f.local.direction = .landscapeLeft
            let run = try await f.open(.hybrid)
            defer { run.close() }
            if scenario == "picker" { f.display.direction = .landscapeRight }
            f.select()
            if scenario == "mirror" { f.display.wrong = true }
            if scenario == "old" { f.display.offset = -2 }
            f.beforeReply = { [weak f] in
                guard let f else { return }
                switch scenario {
                case "pair": f.local.direction = .landscapeRight
                case "both": f.display.direction = .landscapeRight; f.local.direction = .landscapeRight
                case "boundary": f.local.beforeCheck = { [weak f] in f?.display.direction = .landscapeRight }
                case "revoke": f.display.ended?()
                case "background": run.enteredBackground()
                default: break
                }
            }
            do { _ = try await f.answer(run); XCTFail(scenario) } catch {}
            XCTAssertEqual(f.uploads.count,["picker","mirror","old"].contains(scenario) ? 0 : 1,scenario)
            XCTAssertEqual(f.local.effects,0,scenario)
            XCTAssertEqual(f.local.discards,scenario == "background" ? 1 : 0,scenario)
        }
    }

    @MainActor func testBackgroundRequiresNewDisplayFrameEvenForViewer() async throws {
        let f = try SharingFixture()
        let run = try await f.open(.display)
        defer { run.close() }
        f.select()
        run.enteredBackground()
        f.display.emit?(Data([22]),f.display.time - 0.01)
        do { _ = try await f.answer(run); XCTFail() } catch { XCTAssertEqual(error as? SkyIssue,.displayExpired) }
        XCTAssertTrue(f.uploads.isEmpty)
        f.select()
        _ = try await f.answer(run)
        XCTAssertEqual(f.uploads,[Data([21])])
    }

    @MainActor func testNativeDefaultThroughPickerRealRelayRunnerAndLocalReview() async throws {
        let fixture = try SharingFixture()
        let mode = SkyPhoneMode.restored(nil,legacy:nil,supportsDevice:true)
        let run = try await fixture.open(mode)
        defer { run.close() }
        XCTAssertTrue(fixture.display.controls)
        XCTAssertEqual(fixture.opened,1)
        XCTAssertEqual(fixture.local.count,1)
        XCTAssertEqual(fixture.ready,0)
        fixture.select()
        XCTAssertEqual(fixture.ready,1)
        let reply = try await fixture.answer(run)
        XCTAssertEqual(reply,"verified")
        XCTAssertEqual(fixture.uploads,[Data([21]),Data([22])])
        XCTAssertEqual(fixture.local.count,5)
        XCTAssertEqual(fixture.local.effects,1)
        XCTAssertEqual(fixture.counts.accepted,1)
        XCTAssertEqual(fixture.counts.confirmedChanges,1)
        XCTAssertTrue(fixture.failures.isEmpty)
    }

    @MainActor func testLegacyViewerNeverPairsOrReceivesToolsAndRejectsStaleImage() async throws {
        let fixture = try SharingFixture()
        let mode = SkyPhoneMode.restored(nil,legacy:SkySource.display.rawValue,supportsDevice:true)
        let run = try await fixture.open(mode)
        defer { run.close() }
        fixture.select()
        let reply = try await fixture.answer(run)
        XCTAssertEqual(reply,"viewed")
        fixture.display.time += 2
        do { _ = try await fixture.answer(run); XCTFail() } catch { XCTAssertEqual(error as? SkyIssue,.displayExpired) }
        XCTAssertEqual(fixture.uploads,[Data([21])])
        XCTAssertFalse(fixture.display.controls)
        XCTAssertEqual(fixture.display.samples,0)
        XCTAssertEqual(fixture.local.count,0)
        XCTAssertEqual(fixture.local.effects,0)
    }

    @MainActor func testStartRequiresFreshConsentAndExactInputReadiness() async throws {
        for scenario in ["noTouch","timeout","notReady","missingPair","unexpectedPair"] {
            let fixture = try SharingFixture()
            do {
                _ = try await fixture.open(scenario == "unexpectedPair" ? .display : .hybrid,
                    touch:scenario != "noTouch",deviceReady:scenario != "notReady",
                    age:scenario == "timeout" ? 121 : 0,includePair:scenario != "missingPair")
                XCTFail(scenario)
            } catch { XCTAssertTrue(error is SkyIssue) }
            XCTAssertEqual(fixture.opened,0,scenario)
            XCTAssertEqual(fixture.ready,0,scenario)
        }
    }

    @MainActor func testCancelledPickerSwitchedTargetOrRevokedInputCannotReplay() async throws {
        for scenario in ["cancel","pair","old","pane","relay","revoke","switch","staleReceipt"] {
            let fixture = try SharingFixture()
            let run = try await fixture.open(.hybrid)
            defer { run.close() }
            if scenario == "cancel" { fixture.display.ended?() }
            fixture.select()
            if scenario == "cancel" { XCTAssertEqual(fixture.ready,0) }
            if scenario == "pair" { fixture.local.session = UUID() }
            if scenario == "old" { fixture.display.offset = -0.41 }
            let replacement = try Connection("https://other.invalid/responses",model:"fixture",key:"new")
            fixture.beforeReply = { [weak fixture] in
                guard let fixture else { return }
                switch scenario {
                case "pane": fixture.current.secondary.toggle()
                case "relay": fixture.current = SkyBinding(connection:replacement,chat:"chat",bot:nil,project:"project",secondary:true)
                case "revoke": fixture.display.ended?()
                case "switch": fixture.local.beforeCheck = { [weak fixture] in fixture?.display.changed = true }
                case "staleReceipt": fixture.local.afterDelivery = { [weak fixture] in fixture?.display.offset = -0.21 }
                default: break
                }
            }
            do { _ = try await fixture.answer(run); XCTFail(scenario) }
            catch { XCTAssertTrue(error is SkyIssue || error is CancellationError,scenario) }
            XCTAssertEqual(fixture.uploads.count,["cancel","pair","old"].contains(scenario) ? 0 : 1,scenario)
            XCTAssertEqual(fixture.local.effects,scenario == "staleReceipt" ? 1 : 0,scenario)
            XCTAssertEqual(fixture.counts.confirmedChanges,0,scenario)
        }
    }

    @MainActor func testSystemOnlyObservationsAndIndependentInputExactlyOnce() async throws {
        let display = TestDisplay(), clock = { @MainActor in display.time }
        let local = PairedWitness(display)
        let source = SkyDisplayDevice(pair:local,capture:display,now:clock) { try display.requireControlEvidence() }
        let runner = SkyRunner(now:clock,validate:{})
        var observations = [Data]()
        let answer = try await runner.run(device:source) { frame, previous in
            observations.append(frame.jpeg)
            if previous.isEmpty { return SkyStep(observation:frame.id,kind:.tap,x:0.5,y:0.5) }
            return SkyStep(observation:frame.id,kind:.finish,text:"confirmed")
        }
        XCTAssertEqual(answer,"confirmed")
        XCTAssertEqual(observations,[Data([21]),Data([22])])
        XCTAssertEqual(local.effects,1)
        XCTAssertEqual(runner.counts.accepted,1)
        XCTAssertEqual(runner.counts.confirmedChanges,1)
    }

    @MainActor func testNoAuthorizationOrInvalidSourceNeverFallsBack() async throws {
        for scenario in ["permission","geometry","rotation","mismatch","protected","stale","disconnect","revoked"] {
            let display = TestDisplay(), local = PairedWitness(display)
            switch scenario {
            case "permission": display.permission = false
            case "geometry": display.width = 320
            case "rotation": display.portrait = false
            case "mismatch": display.wrong = true
            case "protected": display.masked = true
            case "stale": display.offset = -2
            case "disconnect": local.connected = false
            default: display.close()
            }
            let source = SkyDisplayDevice(pair:local,capture:display,now:{display.time}) { try display.requireControlEvidence() }
            let runner = SkyRunner(now:{display.time},validate:{})
            do {
                _ = try await runner.run(device:source) { frame,_ in
                    XCTFail("Unexpected upload \(scenario)")
                    return SkyStep(observation:frame.id,kind:.home)
                }
                XCTFail(scenario)
            } catch { XCTAssertTrue(error is SkyIssue) }
            XCTAssertEqual(local.effects,0)
            XCTAssertEqual(runner.counts.requests,0)
            if scenario == "permission" { XCTAssertEqual(local.count,0) }
        }
        XCTAssertThrowsError(try SkyDisplaySignature(rgba:Array(repeating:0,count:128*224*4)))
    }

    @MainActor func testRevocationOrMismatchDuringDecisionAndAtInputBoundary() async throws {
        for scenario in ["rotation","stream","mismatch","pair","permission","beforeDelivery","stop"] {
            let display = TestDisplay(), local = PairedWitness(display)
            let source = SkyDisplayDevice(pair:local,capture:display,now:{display.time}) { try display.requireControlEvidence() }
            let runner = SkyRunner(now:{display.time},validate:{})
            do {
                _ = try await runner.run(device:source) { frame,_ in
                    switch scenario {
                    case "rotation": display.portrait = false
                    case "stream": display.generation = UUID()
                    case "mismatch": display.wrong = true
                    case "pair": local.session = UUID()
                    case "permission": display.permission = false
                    case "beforeDelivery": local.beforeCheck = { display.close() }
                    default: runner.cancel()
                    }
                    return SkyStep(observation:frame.id,kind:.home)
                }
                XCTFail(scenario)
            } catch { XCTAssertTrue(error is SkyIssue || error is CancellationError) }
            XCTAssertEqual(local.effects,0,scenario)
            XCTAssertEqual(runner.counts.requests,1)
        }
    }
}

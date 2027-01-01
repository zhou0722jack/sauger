// Synthetic process-only fixtures used by connection.py. No Security, UIKit,
// DeviceHub native calls, networking, model credentials or screen capture.
import Foundation

struct ControllerIdentity: Codable {
    var tag: String
    func fingerprint() throws -> String { tag }
}
struct PeerAlternateIRK: Codable, Equatable {
    let data: Data
    init(data:Data) throws {
        guard data.count == 16, data.contains(where:{ $0 != 0 }) else { throw SkyPairingFileIssue.format }
        self.data = data
    }
}
struct TargetPairingRecord: Codable {
    enum Completion: String, Codable { case committedAfterM6, provisionalAfterVerifiedM5 }
    var completion = Completion.committedAfterM6
    var hostIdentityFingerprint = "sample"
    var productType = "iPadTest"
    var deviceID = DeviceID(rawValue:"local")
    var peerAlternateIRK = try! PeerAlternateIRK(data:Data(repeating:5,count:16))
}
struct KeychainItemDescriptor: Equatable {
    let service: String
    static func pairingVault(service:String) -> Self { .init(service:service) }
}
protocol KeychainDriving {
    func read(_ key:KeychainItemDescriptor) throws -> Data?
    func update(_ value:Data,for key:KeychainItemDescriptor) throws
    func add(_ value:Data,for key:KeychainItemDescriptor) throws
    func delete(_ key:KeychainItemDescriptor) throws
}
struct SecurityKeychainDriver: KeychainDriving {
    static var items: [String:Data] = [:]
    func read(_ key:KeychainItemDescriptor) throws -> Data? { Self.items[key.service] }
    static var failUpdate: String?
    func update(_ value:Data,for key:KeychainItemDescriptor) throws {
        guard Self.failUpdate != key.service else { throw SkyPairingFileIssue.locked }
        precondition(Self.items[key.service] != nil)
        Self.items[key.service] = value
    }
    func add(_ value:Data,for key:KeychainItemDescriptor) throws { precondition(Self.items[key.service] == nil); Self.items[key.service] = value }
    func delete(_ key:KeychainItemDescriptor) throws { Self.items.removeValue(forKey:key.service) }
}
enum Lease { case invalid, test }
@MainActor final class UIApplication {
    enum State { case active, background }
    static let shared = UIApplication()
    var applicationState = State.active
    var isProtectedDataAvailable = true
    func beginBackgroundTask(withName:String, _ expire: @escaping () -> Void) -> Lease { .test }
    func endBackgroundTask(_ lease:Lease) {}
}
struct SkyNativeAccess {
    let allowed = [String]()
    let staged = false
    func clear() {}
}
enum SkyCaptureFactory {
    static var closing = 0
    static var direction: SkyOrientation = .portrait
    static var split = false
    static var panel: SkyPanel? {
        let native = CGSize(width:768,height:1024)
        let screen = CGRect(origin:.zero,size:direction == .portrait ? native : CGSize(width:1024,height:768))
        return SkyPanel(orientation:direction,native:native,screen:screen,
                        scene:split ? screen.insetBy(dx:100,dy:0) : screen,pad:true)
    }
}
func sauger_local_pairing_version() -> Int { 1 }
func sauger_readiness_version() -> Int { 1 }
@MainActor func sauger_diagnostics_version() -> Int { Lab.diagnosticsVersion }
#if !GUARDED
public struct NativeSessionFailure {
    let code:String, stage:String, retryable:Bool
    let timeout = false, firstTimeout = false
    let firstCode:String? = nil, firstStage:String? = nil
    let retryCount:UInt8 = 0
}
#endif
public struct NativeSessionClient {
    @MainActor static func deviceHubLive(probeScreenshots:Bool, displayCheck:(@Sendable () -> UInt32)? = nil) throws -> Self {
        Lab.readOnly = displayCheck != nil
        return .init()
    }
}
@MainActor final class InspectionFixture: SkyDisplayInspection {
    var expected = ScreenOrientation.portrait
    var pulse: @Sendable () -> UInt32 {
        let tag: UInt32 = expected == .portrait ? 2 : expected == .landscapeLeft ? 6 : 10
        return { tag }
    }
    var stopped = false, count = 0
    var rejectPattern = false
    var evidence = SkyInspectionEvidence()
    func accept(_ image: CGImage, orientation: ScreenOrientation, time: Double, now: Double) throws -> Bool {
        guard !stopped, (0...1.5).contains(now - time) else { throw SkyInspectionIssue.expired }
        guard orientation == expected else { throw SkyInspectionIssue.direction }
        guard image.width == (orientation == .portrait ? 768 : 1024) else { throw SkyInspectionIssue.target }
        if rejectPattern { throw SkyInspectionIssue.pattern }
        count += 1
        return count == 2
    }
    func stop() { stopped = true }
}
public struct DiagnosticRecorder {}
public struct PairingPersistenceClient { let candidate: SkyPairingCandidate }
public enum DeviceHubError: Error {
    case localNetworkDenied, needsPairing, pairingTimedOut, pairingRejected, incorrectPairingCode
    case corruptPairingRecord, peerAuthenticationFailed, developerModeDisabled, deviceLocked
    case deviceBusy, developerImageUnavailable, developerImageIncompatible, unsupportedProtocolVersion
    case deviceOffline, decoderFailed, mediaStalled, connectionLost, secureConnectionFailed, malformedDeviceAnnouncement
}
struct PairSetupFailure: Error { let needsSaveRecovery: Bool }
struct DeviceID: Codable, Equatable { let rawValue: String }
struct DeviceSummary {
    enum Reachability { case reachable }
    let id = DeviceID(rawValue:"local")
    let name = "private-name"
    let reachability = Reachability.reachable
}
struct PairingRequest {}
enum PairEvent {
    struct Code { let displayValue = "PRIVATE-CODE" }
    case waitingForCodeEntry(Code), paired(DeviceSummary), other
}
struct CGImage { var width = 768, height = 1024 }
enum ScreenOrientation {
    case portrait, portraitUpsideDown, landscapeLeft, landscapeRight
    func orientedSize(for size: CGImage) -> CGImage {
        self == .landscapeLeft || self == .landscapeRight
            ? CGImage(width:size.height,height:size.width) : size
    }
}
public struct RemoteDisplayFrame {
    struct Meta {
        var generation = DeviceID(rawValue:"current")
        var pixelSize = CGImage()
        var orientation = ScreenOrientation.portrait
        var receivedAt = Date()
    }
    var metadata = Meta()
    var image = CGImage()
}
struct Update {
    enum Phase { case locating, verifyingPairing, openingTunnel, discoveringServices, preparingDeveloperServices, startingDisplay, capturingScreenshot, ready }
    enum Readiness { case unavailable, ready }
    enum Event { case phaseChanged(Phase), hidReadinessChanged(Readiness), ended(DeviceHubError?), other }
    let event:Event
}
public struct DeviceCommand {}
@MainActor final class DeviceSession {
    let id = DeviceID(rawValue:"current")
    let lifecycle = AsyncThrowingStream<Update, Error>.makeStream()
    let pixels = AsyncStream<RemoteDisplayFrame>.makeStream()
    var events:AsyncThrowingStream<Update, Error> { lifecycle.stream }
    var frames:AsyncStream<RemoteDisplayFrame> { pixels.stream }
    func emit(_ event:Update.Event) { lifecycle.continuation.yield(Update(event:event)) }
    func command(_ command:DeviceCommand) async throws { Lab.commands += 1 }
    func disconnect() async { lifecycle.continuation.finish(); pixels.continuation.finish() }
}
class CellUseRuntime {
    let active = false
    func cancel(_ reason:String) {}
    func receive(_ frame:RemoteDisplayFrame,inputReady:Bool) {}
    func updateInputReadiness(_ ready:Bool) {}
}
@MainActor enum Lab {
    static var diagnosticsVersion = 5
    static var stall = false, readOnly = false
    static let service = "test.app.skyphone.pairing.local.v2"
    static var peer = TargetPairingRecord()
    static var failure: ((NativeSessionFailure) -> Void)?
    static var route: Int? = 1
    static var rejected = false, saved = false, dropSave = false, failWrite = false
    static var opens = 0, browsers = 0, attempts = 0, commands = 0, failures = 0
    static var session = DeviceSession()
}
@MainActor enum ExistingLocalRoute {
    static func current() -> Int? { Lab.route }
    static func verify() async -> Int? { current() }
}
@MainActor final class SaugerRouteGate {
    var value:Int?
    func pin(_ route:Int?) { value = route }
    var valid:Bool { value != nil && value == Lab.route }
}
@MainActor struct RouteDiagnostics { func wasRejected(_ id:String) async -> Bool { Lab.rejected } }
@MainActor struct DeviceHubClient {
    let persistence: PairingPersistenceClient?
    func pairedDevices() async throws -> [DeviceSummary] { Lab.saved ? [.init()] : [] }
    func availability() -> AsyncStream<[DeviceSummary]> {
        Lab.browsers += 1
        if Lab.stall { Lab.stall = false; return AsyncStream { $0.finish() } }
        return AsyncStream { $0.yield([.init()]); $0.finish() }
    }
    func pair(_ request:PairingRequest) -> AsyncThrowingStream<PairEvent, Error> {
        Lab.attempts += 1
        return AsyncThrowingStream { stream in
            stream.yield(.waitingForCodeEntry(.init()))
            if Lab.failWrite { stream.finish(throwing:PairSetupFailure(needsSaveRecovery:true)); return }
            if let candidate = persistence?.candidate {
                do {
                    let key = KeychainItemDescriptor.pairingVault(service:Lab.service)
                    var peer = Lab.peer
                    try candidate.add(ConnectionTest.record([]),for:key)
                    peer.completion = .provisionalAfterVerifiedM5
                    try candidate.update(ConnectionTest.record([peer]),for:key)
                    peer.completion = .committedAfterM6
                    try candidate.update(ConnectionTest.record([peer]),for:key)
                } catch {
                    stream.finish(throwing:PairSetupFailure(needsSaveRecovery:true))
                    return
                }
            }
            Lab.saved = !Lab.dropSave
            stream.yield(.paired(.init()))
            stream.finish()
        }
    }
    func connect(_ id:DeviceID) async throws -> DeviceSession {
        Lab.opens += 1
        if Lab.failures > 0 { Lab.failures -= 1; throw DeviceHubError.deviceOffline }
        Lab.session = DeviceSession()
        return Lab.session
    }
}

@MainActor final class TimedDriver: PhoneConnectionDriver {
    var onEvent: ((PhoneConnectionEvent) -> Void)?
    func startTunnel() async throws {}
    func savedDevices() async throws -> [PhonePairedDevice] { [.init(id:"test",name:"test")] }
    func pair(onCode: @escaping @MainActor (String) -> Void) async throws -> PhonePairedDevice { fatalError() }
    func open(deviceID:String) async throws { onEvent?(.inputReady(true)) }
    func close() async {}
}

@main @MainActor struct ConnectionTest {
    static func until(_ condition:() -> Bool, line:Int = #line) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for:.milliseconds(10))
        }
        fatalError("Timed out at assertion \(line)")
    }
    static func rejects(_ op:() throws -> Void) {
        do { try op(); fatalError("Expected refusal") } catch {}
    }
    static func record(_ targets:[TargetPairingRecord], version:Int = 1) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(SkyPairingDocument(schemaVersion:version,controller:.init(tag:"sample"),targets:targets))
    }

    // Shape-only, deliberately unrelated bytes. No imported controller key
    // is ever used by the fixture or by the production PIN path.
    static func plistTests(_ url:URL, valid:Data) async throws {
        let remote: [String:Any] = [
            "identifier": UUID().uuidString, "public_key": Data(repeating:1,count:32),
            "private_key": Data(repeating:2,count:32), "alt_irk":Data(repeating:5,count:16)
        ]
        let usb: [String:Any] = ["UDID":"local","HostID":"private-host","HostCertificate":Data([1]),
                                 "DeviceCertificate":Data([2]),"SystemBUID":"private-buid"]
        let mixed = remote.merging(usb) { _, value in value }
        func read(_ fields:[String:Any], _ format:PropertyListSerialization.PropertyListFormat = .xml) throws -> SkyPairingHints {
            try PropertyListSerialization.data(fromPropertyList:fields,format:format,options:0).write(to:url)
            guard case .needsPairing(let hints) = try SkyPairingDocument.readLocal(url) else {
                fatalError("a plist must never be offered as a vault")
            }
            return hints
        }
        for format in [PropertyListSerialization.PropertyListFormat.xml, .binary] {
            for (fields,isMixed) in [(remote,false),(mixed,true)] {
                let hints = try read(fields,format)
                precondition(hints.mixed == isMixed && hints.binary == (format == .binary))
                precondition(hints.explanation.contains("无法直接导入") && !hints.explanation.contains("private"))
                rejects { _ = try SkyPairingDocument.checked(Data(contentsOf:url)) }
            }
            do { _ = try read(usb,format); fatalError("USB accepted") } catch SkyPairingFileIssue.usb {}
            do { _ = try read(["unknown":1],format); fatalError("unrelated plist accepted") }
            catch SkyPairingFileIssue.format {}
            let malformed: [String:Any] = ["identifier":"wrong", "public_key":Data([0]), "private_key":"wrong",
                                          "alt_irk":Data(repeating:0,count:16),"UDID":1]
            for (key,value) in malformed {
                var bad = mixed
                bad[key] = value
                do { _ = try read(bad,format); fatalError("wrong field accepted") }
                catch SkyPairingFileIssue.malformedRemote {}
            }
            for field in ["private_key","public_key","identifier"] {
                var bad = mixed
                bad[field] = nil
                rejects { _ = try read(bad,format) }
            }
            var conflict = mixed
            conflict["UniqueDeviceID"] = "other"
            rejects { _ = try read(conflict,format) }
            conflict = mixed
            conflict["ProductType"] = "other"
            do { _ = try read(conflict,format); fatalError("foreign model accepted") }
            catch SkyPairingFileIssue.product {}
        }
        for invalid in [Data("bplist00".utf8),Data("<plist><dict>".utf8),
                        Data(repeating:1,count:131073),Data("{ HostID = test; }".utf8)] {
            rejects { _ = try SkyPairingImport.inspect(invalid) }
        }
        var noIRK = remote
        noIRK["alt_irk"] = nil
        let unbound = try read(noIRK)
        precondition(unbound.explanation.contains("无法核对"))
        try valid.write(to:url)
        guard case .deviceHub = try SkyPairingDocument.readLocal(url) else { fatalError("JSON misclassified") }
        print("PASS XML and binary remote/mixed, optional IRK, USB, malformed fields, format and JSON reopen")

        let service = Lab.service, pending = SkyPairingCandidate.pendingKey(service).service
        let device = SkyNativeDevice()
        // A committed prior vault with distinct bytes for the atomicity check.
        let prior = valid + Data([10])
        SecurityKeychainDriver.items[service] = prior
        let original = SecurityKeychainDriver.items
        let attempts = Lab.attempts
        for change in [["UDID":"other"] as [String:Any],["alt_irk":Data(repeating:6,count:16)]] {
            let hints = try read(mixed.merging(change) { _, value in value })
            device.generate(matching:hints) { fatalError("foreign hint revoked session") }
            precondition(device.temporaryError == SkyPairingFileIssue.peer.localizedDescription)
            precondition(SecurityKeychainDriver.items == original && Lab.attempts == attempts)
        }
        let hints = try read(mixed,.binary)
        let activeKey = KeychainItemDescriptor.pairingVault(service:service)
        let candidate = try SkyPairingCandidate(pairing:hints,service:service)
        try candidate.add(record([]),for:activeKey)
        try candidate.update(record([.init(completion:.provisionalAfterVerifiedM5)]),for:activeKey)
        rejects { try candidate.promote(authenticated:true,verifiedRoute:true,ready:true) }
        candidate.discard()
        rejects { try candidate.update(valid,for:activeKey) }
        precondition(SecurityKeychainDriver.items == original)
        var revoked = 0
        SecurityKeychainDriver.items[service] = nil
        Lab.peer.peerAlternateIRK = try PeerAlternateIRK(data:Data(repeating:7,count:16))
        device.generate(matching:try read(remote)) { revoked += 1 }
        try await until { device.state == .needsAction(.failed) && device.canForget }
        precondition(device.temporaryError?.contains("设备信息") == true && SecurityKeychainDriver.items[service] == nil)
        precondition(SecurityKeychainDriver.items[pending] == nil)
        SecurityKeychainDriver.items = original
        Lab.peer = TargetPairingRecord()
        Lab.peer.deviceID = .init(rawValue:"another")
        device.generate(matching:hints) { revoked += 1 }
        try await until { device.state == .needsAction(.failed) && device.canForget }
        precondition(device.temporaryError?.contains("设备信息") == true && !device.status.pairedThisTime)
        precondition(SecurityKeychainDriver.items == original)
        Lab.peer = TargetPairingRecord()
        for step in 0..<4 {
            if step == 3 { Lab.failures = 1 }
            device.generate(matching:step == 1 ? try read(remote) : hints) { revoked += 1 }
            try await until { device.state == .checkingReadiness }
            precondition(SecurityKeychainDriver.items[service] == prior && SecurityKeychainDriver.items[pending] != nil)
            precondition(!device.status.pairedThisTime)
            if step == 0 {
                device.close()
            } else if step == 1 {
                Lab.session.emit(.ended(.peerAuthenticationFailed))
                try await until { device.state == .needsAction(.pairing) }
            } else {
                if step == 2 { SecurityKeychainDriver.failUpdate = service }
                Lab.session.emit(.phaseChanged(.preparingDeveloperServices))
                try await until { device.status.stage == .developer }
                Lab.session.emit(.phaseChanged(.startingDisplay))
                try await until { device.status.stage == .display }
                Lab.session.pixels.continuation.yield(.init())
                try await until { device.status.receivedFrame }
                precondition(SecurityKeychainDriver.items[service] == prior)
                Lab.session.emit(.hidReadinessChanged(.ready))
                if step == 2 {
                    try await until { device.state == .needsAction(.failed) }
                    SecurityKeychainDriver.failUpdate = nil
                } else {
                    try await until { device.ready }
                    precondition(device.status.pairedThisTime && device.status.retry == 1)
                    precondition(SecurityKeychainDriver.items[service] == valid)
                    device.close()
                }
            }
            try await until { device.canForget }
            precondition(SecurityKeychainDriver.items[pending] == nil)
            if step != 3 { precondition(SecurityKeychainDriver.items == original) }
        }
        precondition(revoked == 6 && Lab.attempts == attempts + 6 && Lab.commands == 0)
        device.forget()
        precondition(SecurityKeychainDriver.items[service] == nil)
        print("PASS PIN fallback rejects foreign IDs and IRKs, cancelled M5, peer failure, write failure, ready-only promotion, forget")
    }
    static func main() async throws {
        var clock = 1.0
        let timed = TimedDriver()
        let flow = PhoneConnectionSetup(driver:timed, now:{ clock })
        flow.connect()
        try await until { flow.state == .checkingReadiness }
        for _ in 1...360 {
            clock += 1
            timed.onEvent?(.frame(capturedAt:clock,portrait:true))
            flow.tick()
            precondition(flow.state == .ready)
        }
        clock += 3
        flow.tick()
        precondition(flow.state == .checkingReadiness)
        await flow.disconnect()
        print("PASS 360 simulated seconds with fresh frames stay ready, stale frame revokes readiness")
        let route = try ConnectionRoute(mode:.skyPhone,peer:"10.7.0.1")
        precondition(route.port(advertised:50234) == 50234)
        let service = Lab.service
        let key = KeychainItemDescriptor.pairingVault(service:service)
        let valid = try record([.init()])
        let invalid = try [Data(),Data(repeating:0,count:131073),Data("<plist/>".utf8),
            record([],version:2),record([]),record([.init(),.init()]),
            record([.init(hostIdentityFingerprint:"wrong")]),record([.init(productType:"other")]),
            record([.init(completion:.provisionalAfterVerifiedM5)])]
        for sample in invalid { rejects { _ = try SkyPairingDocument.checked(sample) } }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:folder) }
        let url = folder.appendingPathComponent("sample.data")
        var selection = SkyPairingSelection()
        for _ in 0..<2 {
            selection.open()
            precondition(selection.choosing)
            selection.finish()
            precondition(!selection.choosing && selection.request == nil)
        }
        selection.open()
        selection.finish(url)
        let oldRequest = selection.request!.id
        selection.open()
        selection.finish(url)
        let newRequest = selection.request!.id
        precondition(!selection.consume(oldRequest))
        precondition(selection.consume(newRequest) && !selection.consume(newRequest))
        print("PASS picker cancel twice, reopen same URL, reject superseded provider result")
        try valid.write(to:url)
        _ = try SkyPairingDocument.readLocal(url)
        rejects { _ = try SkyPairingDocument.readLocal(folder) }
        let link = folder.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at:link,withDestinationURL:url)
        rejects { _ = try SkyPairingDocument.readLocal(link) }
        for sample in invalid {
            try sample.write(to:url)
            rejects { _ = try SkyPairingDocument.readLocal(url) }
        }
        try valid.write(to:url)
        _ = try SkyPairingDocument.readLocal(url)
        print("PASS bounded file reads, directory and symlink refusal, invalid then valid reopen")
        let candidate = try SkyPairingCandidate(data:valid,service:service)
        rejects { _ = try candidate.read(.pairingVault(service:"another")) }
        for (a,v,r) in [(false,true,true),(true,false,true),(true,true,false)] {
            rejects { try candidate.promote(authenticated:a,verifiedRoute:v,ready:r) }
        }
        precondition(SecurityKeychainDriver.items.isEmpty)
        SecurityKeychainDriver.items[service] = try record([.init(deviceID:.init(rawValue:"different"))])
        rejects { try candidate.promote(authenticated:true,verifiedRoute:true,ready:true) }
        rejects { _ = try SkyPairingCandidate(data:valid,service:service) }
        SecurityKeychainDriver.items = [:]
        print("PASS file guards, incompatible model, peer change, unverified and cross-vault refusal")
        let device = SkyNativeDevice()
        Lab.diagnosticsVersion = 4
        device.connect()
        try await until { device.state == .needsAction(.incompatibleRuntime) && !device.closing }
        precondition(device.status.libraryMismatch && Lab.browsers == 0 && Lab.opens == 0 && Lab.commands == 0)
        Lab.diagnosticsVersion = 5
        print("PASS old display diagnostics library rejected before discovery")
        Lab.route = nil
        device.connect()
        try await until { device.state == .needsAction(.tunnel) && !device.closing }
        precondition(Lab.browsers == 0 && Lab.opens == 0)
        Lab.route = 1
        Lab.failWrite = true
        device.connect()
        try await until { device.state == .pairingRequired }
        device.pair()
        try await until { device.state == .needsAction(.failed) && !device.closing }
        precondition(device.status.stage == .storage && !device.status.pairedThisTime)
        Lab.failWrite = false
        Lab.dropSave = true
        device.connect()
        try await until { device.state == .pairingRequired }
        device.pair()
        try await until { device.state == .needsAction(.invalidSelection) && !device.closing }
        precondition(Lab.browsers == 0)
        Lab.dropSave = false
        Lab.failures = 1
        device.connect()
        try await until { device.state == .pairingRequired }
        device.pair()
        try await until { Lab.opens == 2 && device.state == .checkingReadiness }
        precondition(device.status.pairedThisTime && device.status.retry == 1 && Lab.attempts == 3 && Lab.browsers == 2)
        precondition(!device.status.diagnostic.contains("PRIVATE") && !device.status.diagnostic.contains("private-name"))
        print("PASS external route gate, persistence before discovery, fresh browser, retry without PIN replay")
        let live = Lab.session
        live.pixels.continuation.yield(.init())
        try await Task.sleep(for:.milliseconds(30))
        precondition(!device.status.receivedFrame && !device.ready)
        live.emit(.phaseChanged(.preparingDeveloperServices))
        try await until { device.status.stage == .developer }
        live.emit(.hidReadinessChanged(.ready))
        live.pixels.continuation.yield(.init())
        try await Task.sleep(for:.milliseconds(40))
        precondition(!device.status.receivedFrame && !device.ready)
        live.emit(.phaseChanged(.startingDisplay))
        try await until { device.status.stage == .display }
        var old = RemoteDisplayFrame()
        old.metadata.generation = DeviceID(rawValue:"previous")
        live.pixels.continuation.yield(old)
        try await Task.sleep(for:.milliseconds(30))
        precondition(!device.status.receivedFrame)
        live.pixels.continuation.yield(.init())
        try await until { device.status.receivedFrame }
        precondition(!device.ready)
        live.emit(.hidReadinessChanged(.ready))
        try await until { device.ready }
        var lost = 0
        device.lost = { lost += 1; device.close() }
        Lab.route = 2
        precondition(!device.ready)
        try await until { device.state == .needsAction(.tunnel) && !device.closing }
        precondition(lost == 1 && Lab.opens == 2 && device.status.reachedReady)
        Lab.rejected = true
        device.connect()
        try await until { device.state == .needsAction(.pairing) && !device.closing }
        precondition(device.status.retry == 0 && Lab.opens == 2)
        Lab.rejected = false
        print("PASS stale frames, auth and input gates, route loss, preserved cause, refusal without retry")
        device.connect()
        try await until { device.state == .checkingReadiness }
        Lab.session.emit(.phaseChanged(.preparingDeveloperServices))
        try await until { device.status.stage == .developer }
        Lab.session.pixels.continuation.finish()
        try await Task.sleep(for:.milliseconds(20))
        Lab.session.emit(.ended(.developerImageUnavailable))
        try await until { device.state == .needsAction(.prepareServices) && !device.closing }
        precondition(device.statusText.contains("Xcode") && device.status.retry == 0
                     && device.status.stage == .notPrepared && device.statusText.contains("尚未准备"))
        for (failure,issue,stage,message) in [
            (DeviceHubError.developerImageIncompatible, PhoneSetupIssue.prepareServices,
             SaugerConnectionStage.incompleteServices, "服务不完整"),
            (.secureConnectionFailed,.failed,.preparationUnknown,"准备状态不明"),
            (.unsupportedProtocolVersion,.incompatibleRuntime,.preparationUnknown,"准备状态不明"),
            (.developerModeDisabled,.developerMode,.developer,"开发者模式")
        ] {
            device.connect()
            try await until { device.state == .checkingReadiness }
            Lab.session.emit(.phaseChanged(.preparingDeveloperServices))
            try await until { device.status.stage == .developer }
            if failure == .unsupportedProtocolVersion {
                Lab.session.lifecycle.continuation.finish(throwing:failure)
            } else {
                Lab.session.emit(.ended(failure))
            }
            try await until { device.state == .needsAction(issue) && !device.closing }
            precondition(device.status.stage == stage && device.statusText.contains(message))
            precondition(!device.ready && device.status.retry == 0 && Lab.commands == 0)
        }
        print("PASS unprepared, incomplete, unknown, malformed, Developer Mode disabled and premature HID refusal")
        device.connect()
        try await until { device.state == .checkingReadiness }
        var horizontal = RemoteDisplayFrame()
        horizontal.metadata.orientation = .landscapeLeft
        Lab.session.pixels.continuation.yield(horizontal)
        try await until { device.state == .needsAction(.portraitRequired) && !device.closing }
        precondition(device.statusText.contains("竖屏"))
        print("PASS pixel EOF preserves DDI failure, actionable iPad orientation refusal")
        for left in [true,false] {
            SkyCaptureFactory.direction = left ? .landscapeLeft : .landscapeRight
            device.connect()
            try await until { device.state == .checkingReadiness }
            Lab.session.emit(.phaseChanged(.preparingDeveloperServices))
            Lab.session.emit(.phaseChanged(.startingDisplay))
            try await until { device.status.stage == .display }
            var frame = RemoteDisplayFrame()
            frame.metadata.orientation = left ? .landscapeLeft : .landscapeRight
            frame.image = CGImage(width:1024,height:768)
            Lab.session.pixels.continuation.yield(frame)
            try await until { device.status.receivedFrame }
            precondition(!device.ready)
            Lab.session.emit(.hidReadinessChanged(.ready))
            try await until { device.ready }
            if left {
                SkyCaptureFactory.direction = .landscapeRight
                frame.metadata.orientation = .landscapeRight
            } else { SkyCaptureFactory.split = true }
            precondition(!device.ready)
            frame.metadata.receivedAt = Date()
            Lab.session.pixels.continuation.yield(frame)
            try await until { device.state == .needsAction(.portraitRequired) && !device.closing }
            precondition(!device.ready && Lab.commands == 0)
            SkyCaptureFactory.split = false
        }
        SkyCaptureFactory.direction = .portrait
        print("PASS authenticated landscape left/right readiness, rotation and split-screen invalidation")
        Lab.saved = false
        device.connect()
        try await until { device.state == .pairingRequired }
        precondition(device.canImport)
        Lab.saved = true
        var revoked = 0
        device.importRecord(valid,onReplace:{ revoked += 1 })
        try await until { device.state == .checkingReadiness }
        Lab.session.emit(.phaseChanged(.preparingDeveloperServices))
        try await until { device.status.stage == .developer }
        Lab.session.emit(.phaseChanged(.startingDisplay))
        try await until { device.status.stage == .display }
        Lab.session.pixels.continuation.yield(.init())
        try await until { device.status.receivedFrame }
        precondition(SecurityKeychainDriver.items[service] == nil && revoked == 0)
        Lab.session.emit(.hidReadinessChanged(.ready))
        try await until { device.ready }
        let saved = SecurityKeychainDriver.items[service]
        precondition(saved != nil)
        device.close()
        try await until { device.canForget }
        device.importRecord(valid,onReplace:{ revoked += 1 })
        try await until { device.state == .checkingReadiness }
        Lab.session.emit(.ended(.peerAuthenticationFailed))
        try await until { device.state == .needsAction(.pairing) && !device.closing }
        precondition(SecurityKeychainDriver.items[key.service] == saved && revoked == 1)
        let legacy = "test.app.skyphone.pairing"
        SecurityKeychainDriver.items[legacy] = valid
        device.verifyLegacyRecord(onReplace:{ revoked += 1 })
        try await until { device.state == .checkingReadiness }
        Lab.session.emit(.phaseChanged(.preparingDeveloperServices))
        try await until { device.status.stage == .developer }
        Lab.session.emit(.phaseChanged(.startingDisplay))
        try await until { device.status.stage == .display }
        Lab.session.emit(.hidReadinessChanged(.ready))
        Lab.session.pixels.continuation.yield(.init())
        try await until { device.ready }
        precondition(revoked == 2 && SecurityKeychainDriver.items[legacy] == valid)
        device.close()
        try await until { device.canForget }
        SecurityKeychainDriver.items["chat"] = Data([42])
        device.forget()
        precondition(SecurityKeychainDriver.items == ["chat":Data([42])])
        Lab.failures = 2
        device.connect()
        try await until { device.status.retry == 1 }
        device.close()
        let count = Lab.opens
        try await Task.sleep(for:.milliseconds(950))
        precondition(Lab.opens == count && Lab.commands == 0 && device.state == .idle)
        print("PASS first import, delayed promotion, revoked replacement, legacy revalidation, deletion isolation, cancelled retry, zero commands")

        Lab.failures = 0
        let attempts = Lab.attempts
        device.generate { device.close() }
        try await until { device.state == .checkingReadiness }
        precondition(Lab.attempts == attempts + 1 && device.status.pairedThisTime)
        precondition(!device.ready && device.canImport)
        let other = SkyNativeDevice()
        precondition(other.canImport)
        other.importRecord(valid) { fatalError("another owner was interrupted") }
        precondition(other.temporaryError != nil && device.state == .checkingReadiness)
        SecurityKeychainDriver.items[service] = valid
        device.importRecord(Data("<plist/>".utf8)) { fatalError("bad record revoked the live session") }
        precondition(SecurityKeychainDriver.items[service] == valid && device.state == .checkingReadiness)
        let previous = Lab.session
        device.importRecord(valid) { device.close() }
        precondition(device.canImport)
        try await until { Lab.session !== previous && device.state == .checkingReadiness }
        precondition(device.temporaryError == nil)
        Lab.session.emit(.ended(.peerAuthenticationFailed))
        try await until { device.state == .needsAction(.pairing) && !device.closing }
        precondition(SecurityKeychainDriver.items[service] == valid)
        Lab.failures = 1
        device.connect()
        try await until { device.status.retry == 1 }
        precondition(device.canImport)
        device.importRecord(valid) { device.close() }
        try await until { device.state == .checkingReadiness }
        precondition(device.status.retry == 0 && device.canImport)
        device.close()
        precondition(device.closing && device.canImport)
        device.importRecord(valid) { device.close() }
        try await until { device.state == .checkingReadiness && !device.closing }
        device.close()
        try await until { device.canForget }
        print("PASS independent PIN generation, pre-frame replacement, busy owner, failed import retains vault")
        try await plistTests(url,valid:valid)

        #if GUARDED
        Lab.saved = false
        Lab.stall = true
        let attemptsBefore = Lab.attempts, browsersBefore = Lab.browsers
        device.connect()
        try await until { device.state == .pairingRequired }
        device.pair()
        UIApplication.shared.applicationState = .background
        try await until { device.status.pairedThisTime }
        try await Task.sleep(for:.milliseconds(150))
        precondition(Lab.browsers == browsersBefore)
        UIApplication.shared.applicationState = .active
        try await Task.sleep(for:.seconds(11))
        try await until { device.status.retry == 1 && device.state == .checkingReadiness }
        let missingWire = #"{"code":"display_integrated_backlight","stage":"display_field_missing","retryable":false}"#
        let missing = DeviceHubNativeFailureDecoder.decode(Data(missingWire.utf8))
        Lab.failure?(missing)
        Lab.session.emit(.ended(mapNativeFailure(missing)))
        try await until { device.canForget }
        let history = device.temporaryError ?? ""
        precondition(device.status.timedOut && device.status.pairedThisTime && device.status.nativeRetries == 0)
        precondition(history.contains("首次 discovery/unreachable（超时）") && history.contains("最后 display_field_missing/display_integrated_backlight"))
        precondition(history.contains("仅自检本人设备画面") && !history.contains("解锁") && !history.contains("PRIVATE"))
        precondition(Lab.attempts == attemptsBefore + 1 && Lab.browsers == browsersBefore + 2)
        print("PASS post-PIN foreground return, first discovery timeout, one reconnect, terminal missing fields without repair")

        let beforeCheck = Lab.browsers
        for reason in [SkyInspectionIssue.foreground,.brightness,.mirrored,.locked,.orientation,
                       .inverted,.phoneLandscape,.window,.scale,.coordinates,.unstable,
                       .external,.captured,.changed,.direction,.dimensions,.pattern,.refresh] {
            let fixture = InspectionFixture()
            device.inspect(fixture,refusal:reason)
            precondition(device.canForget && !device.inspecting && fixture.stopped && !device.ready)
            precondition(device.temporaryError?.contains("local_check/" + reason.rawValue) == true)
            precondition(device.temporaryError?.contains("自检阶段 setup") == true)
            precondition(device.temporaryError?.contains("PRIVATE") == false)
        }
        for step in [SkyInspectionEvidence.Step.layout,.first,.second] {
            let common: [SkyInspectionIssue] = [.hostDetached,.anchorChanged,.hostHidden,.sceneInactive,
                .multipleScenes,.screenChanged,.resizing]
            let specific: [SkyInspectionIssue] = step == .layout ? [] :
                [.coverDetached,.coverMoved,.coverHidden,.pattern]
            for reason in common + specific {
                let fixture = InspectionFixture()
                fixture.evidence = .init(step:step,direction:.left,grid:.scaled)
                device.inspect(fixture,refusal:reason)
                let failure = "local_check/" + reason.rawValue
                let expected = reason.message + "\n本次配对未新增 · 首帧未收到 · 就绪否 · 重连 0 · 服务重试 0" +
                    "\n首次 " + failure + "\n最后 " + failure + "\n自检阶段 " + step.rawValue + " · 方向 left · 像素 scaled"
                precondition(device.temporaryError == expected)
                precondition(device.canForget && !device.inspecting && fixture.stopped && !device.ready)
            }
        }
        print("PASS closed local refusal codes and stage-specific diagnostics without device or window details")
        precondition(Lab.browsers == beforeCheck && Lab.commands == 0)
        Lab.saved = false
        let unpaired = InspectionFixture()
        device.inspect(unpaired)
        try await until { unpaired.stopped && device.canForget }
        precondition(device.temporaryError?.contains("local_check/pairing") == true)
        precondition(Lab.attempts == attemptsBefore + 1 && Lab.browsers == beforeCheck)
        Lab.saved = true
        print("PASS no discovery on rejected local evidence, no automatic pairing for a read-only check")

        // The ordinary input panel must not be required for a verified,
        // read-only scaled screenshot. Both directions have identical sizes.
        for direction in [ScreenOrientation.landscapeLeft,.landscapeRight] {
            let fixture = InspectionFixture()
            fixture.expected = direction
            device.inspect(fixture)
            try await until { device.state == .checkingReadiness }
            let source = Lab.session
            source.emit(.phaseChanged(.preparingDeveloperServices))
            source.emit(.phaseChanged(.startingDisplay))
            try await until { device.status.stage == .display }
            for expected in 1...2 {
                var frame = RemoteDisplayFrame()
                frame.metadata.orientation = direction
                frame.image = CGImage(width:1024,height:768)
                source.pixels.continuation.yield(frame)
                try await until { fixture.count == expected }
            }
            try await until { fixture.stopped && device.canForget }
            precondition(device.note?.contains("未启用输入") == true)
            precondition(!device.ready && !device.status.reachedReady && Lab.commands == 0)
        }
        print("PASS read-only left/right metadata, no ordinary panel or HID readiness")

        let mismatch = InspectionFixture()
        mismatch.expected = .landscapeLeft
        device.inspect(mismatch)
        try await until { device.state == .checkingReadiness }
        Lab.session.emit(.phaseChanged(.preparingDeveloperServices))
        Lab.session.emit(.phaseChanged(.startingDisplay))
        try await until { device.status.stage == .display }
        var opposite = RemoteDisplayFrame()
        opposite.metadata.orientation = .landscapeRight
        opposite.image = CGImage(width:1024,height:768)
        Lab.session.pixels.continuation.yield(opposite)
        try await until { mismatch.stopped && device.canForget }
        precondition(device.status.receivedFrame && !device.status.reachedReady && mismatch.count == 0)
        precondition(device.temporaryError?.contains("local_check/direction") == true && Lab.commands == 0)
        print("PASS an opposite first frame is received but never accepted or input-ready")

        for test in ["success","pattern","expired","target","locked","foreground","cancelled","route","input"] {
            let fixture = InspectionFixture()
            device.inspect(fixture)
            try await until { device.state == .checkingReadiness }
            precondition(Lab.readOnly && !device.ready)
            let source = Lab.session
            source.pixels.continuation.yield(.init())
            try await Task.sleep(for:.milliseconds(30))
            precondition(fixture.count == 0)
            source.emit(.phaseChanged(.preparingDeveloperServices))
            source.emit(.phaseChanged(.startingDisplay))
            try await until { device.status.stage == .display }
            source.pixels.continuation.yield(.init())
            try await until { fixture.count == 1 }
            precondition(!device.ready && !device.status.reachedReady)
            do {
                try await device.attemptFixtureCommand()
                fatalError("Read-only session accepted an input")
            } catch PhoneSetupIssue.inputUnavailable {}
            var sample = RemoteDisplayFrame()
            switch test {
            case "pattern":
                fixture.evidence.step = .second
                fixture.rejectPattern = true
            case "expired": sample.metadata.receivedAt = Date().addingTimeInterval(-3)
            case "target": sample.image.width = 640; sample.metadata.pixelSize.width = 640
            case "locked": UIApplication.shared.isProtectedDataAvailable = false
            case "foreground": UIApplication.shared.applicationState = .background
            case "cancelled": device.close()
            case "route": Lab.route = 2
            case "input":
                source.emit(.hidReadinessChanged(.ready))
                try await until { fixture.stopped }
            default: break
            }
            source.pixels.continuation.yield(sample)
            try await until { device.canForget && fixture.stopped }
            UIApplication.shared.isProtectedDataAvailable = true
            UIApplication.shared.applicationState = .active
            Lab.route = 1
            precondition(!device.ready && !device.status.reachedReady && device.status.retry == 0 && Lab.commands == 0)
            precondition(fixture.count == (test == "success" ? 2 : 1))
            if test == "pattern" {
                precondition(device.status.receivedFrame && device.temporaryError?.contains("自检阶段 second") == true)
            }
            if test == "success" { precondition(device.note?.contains("未启用输入") == true) }
            else if !["cancelled","route"].contains(test) {
                precondition(device.temporaryError?.contains("local_check/" + test) == true)
            }
        }
        print("PASS read-only inspection, authentication, input denial, pattern mismatch, route loss, target, stale, lock, foreground and cancellation")
        for (code,phase,expected) in [
            ("display_check_changed","display_selection",SaugerConnectionStage.displayInfo),
            ("display_check_orientation","display_selection",.displayInfo),
            ("display_check_direction","display_selection",.displayInfo),
            ("display_check_dimensions","display_selection",.displayInfo),
            ("display_check_expired","display_selection",.displayInfo),
            ("display_mirrored","display_selection",.displayInfo),
            ("input_service_connect_failed","universal_hid",SaugerConnectionStage.input),
            ("input_service_connect_failed","indigo_hid",.input),
            ("orientation_query_failed","rotation",.orientation),
            ("input_service_connect_failed","keyboard_create",.keyboard),
            ("display_info_failed","display_info",.displayInfo),
            ("display_io","display_connect",.displayInfo),
            ("display_service_missing","display_reconnect",.displayInfo),
            ("display_rejected","display_request",.displayInfo),
            ("display_xpc","display_request",.displayInfo),
            ("display_call_failed","display_request",.displayInfo),
            ("display_output_missing","display_response",.displayInfo),
            ("display_envelope_invalid","display_response",.displayInfo),
            ("display_output_invalid","display_response",.displayInfo),
            ("display_current","display_field_missing",.displayInfo),
            ("display_list","display_field_invalid",.displayInfo),
            ("display_entry","display_field_invalid",.displayInfo),
            ("display_type","display_field_invalid",.displayInfo),
            ("display_primary","display_field_missing",.displayInfo),
            ("display_active","display_field_invalid",.displayInfo),
            ("display_backlight","display_field_missing",.displayInfo),
            ("display_id","display_field_invalid",.displayInfo),
            ("display_orientation","display_field_missing",.displayInfo),
            ("display_native_orientation","display_field_missing",.displayInfo),
            ("display_stale","display_selection",.displayInfo),
            ("display_unexpected","display_selection",.displayInfo),
            ("display_duplicate_id","display_selection",.displayInfo),
            ("display_no_integrated","display_selection",.displayInfo),
            ("display_ambiguous","display_selection",.displayInfo),
            ("display_no_active","display_selection",.displayInfo),
            ("display_touchscreen_unavailable","touch_input",.input),
            ("screenshot_capture_failed","screenshot",.screenshot)
        ] {
            let wire = #"{"code":"\#(code)","stage":"\#(phase)","retryable":true,"message":"PRIVATE-CODE"}"#
            let native = DeviceHubNativeFailureDecoder.decode(Data(wire.utf8))
            let hub = mapNativeFailure(native)
            precondition(hub == (expected == .screenshot ? .decoderFailed : .secureConnectionFailed))
            var status = SkyConnectionStatus()
            status.advance(.display)
            status.record(.failed,native:native,hub:hub,timeout:false,eof:false)
            precondition(status.stage == expected && status.diagnostic.contains(code))
            precondition(!status.diagnostic.contains("PRIVATE"))
        }
        let invalidWire = #"{"code":"PRIVATE","stage":"PRIVATE","retryable":true,"retries":{"count":1,"first":["PRIVATE","PRIVATE",false]}}"#
        let unknown = DeviceHubNativeFailureDecoder.decode(Data(invalidWire.utf8))
        precondition(unknown.code == "native_failure" && unknown.firstCode == nil)
        let displayWire = #"{"code":"display_native_orientation","stage":"display_field_missing","retryable":true,"timeout":false,"message":"PRIVATE","retries":{"count":1,"first":["display_timeout","display_request",true]}}"#
        let displayFailure = DeviceHubNativeFailureDecoder.decode(Data(displayWire.utf8))
        device.connect()
        try await until { device.state == .checkingReadiness }
        Lab.failure?(displayFailure)
        Lab.session.emit(.ended(mapNativeFailure(displayFailure)))
        try await until { device.state == .needsAction(.failed) && !device.closing }
        let copy = device.temporaryError ?? ""
        precondition(copy.contains("格式不兼容") && copy.contains("首次 display_request/display_timeout（超时）"))
        precondition(copy.contains("最后 display_field_missing/display_native_orientation"))
        precondition(!copy.contains("PRIVATE") && copy.contains("服务重试 1") && copy.contains("重连 0"))
        precondition(!device.status.receivedFrame && !device.status.reachedReady && Lab.commands == 0)
        for (code,stage,hint) in [
            ("display_integrated_backlight","display_field_missing","内置屏幕未报告背光和活动状态"),
            ("display_wireless_backlight","display_field_missing","无线副屏未报告背光和活动状态"),
            ("display_state_conflict","display_selection","活动状态与背光状态冲突"),
            ("display_no_active","display_selection","没有可确认处于活动状态的内置屏幕")
        ] {
            let payload = #"{"code":"\#(code)","stage":"\#(stage)","retryable":true,"message":"PRIVATE","retries":{"count":1,"first":["\#(code)","\#(stage)",false]}}"#
            let reason = DeviceHubNativeFailureDecoder.decode(Data(payload.utf8))
            device.connect()
            try await until { device.state == .checkingReadiness }
            Lab.failure?(reason)
            Lab.session.emit(.ended(mapNativeFailure(reason)))
            try await until { device.state == .needsAction(.failed) && !device.closing }
            let detail = device.temporaryError ?? ""
            precondition(detail.contains(hint) && detail.contains("首次 \(stage)/\(code)"))
            precondition(detail.contains("最后 \(stage)/\(code)") && detail.contains("服务重试 1"))
            precondition(!detail.contains("PRIVATE") && !device.status.receivedFrame)
            precondition(!device.status.reachedReady && Lab.commands == 0)
        }
        print("PASS display activity, conflict and record-specific missing evidence survive native retries")
        print("PASS sanitized display call, plist and selection details survive native mapping and host copy")
        let wire = #"{"code":"screenshot_capture_failed","stage":"screenshot","retryable":true,"timeout":false,"retries":{"count":2,"first":["display_info_failed","display_info",true]}}"#
        let failure = DeviceHubNativeFailureDecoder.decode(Data(wire.utf8))
        device.connect()
        try await until { device.state == .checkingReadiness }
        let beforeRetry = Lab.session
        Lab.failure?(failure)
        beforeRetry.pixels.continuation.finish()
        beforeRetry.emit(.ended(mapNativeFailure(failure)))
        try await until { device.status.retry == 1 }
        let first = device.temporaryError
        precondition(first?.contains("display_info_failed") == true && first?.contains("screenshot_capture_failed") == true)
        precondition(device.status.timedOut && device.status.nativeRetries == 2)
        try await until { Lab.session !== beforeRetry && device.state == .checkingReadiness }
        Lab.session.lifecycle.continuation.finish()
        try await until { device.state == .needsAction(.connectionLost) && !device.closing }
        precondition(device.temporaryError == first && device.status.lastFailure?.contains("screenshot_capture_failed") == true)
        device.connect()
        try await until { device.state == .checkingReadiness }
        let beforeFailure = Lab.session
        beforeFailure.emit(.ended(.decoderFailed))
        try await until { device.status.retry == 1 && Lab.session !== beforeFailure && device.state == .checkingReadiness }
        let keyboard = NativeSessionFailure(code:"input_service_connect_failed",stage:"keyboard_create",retryable:true,timeout:true)
        Lab.failure?(keyboard)
        Lab.session.emit(.phaseChanged(.startingDisplay))
        Lab.session.emit(.ended(mapNativeFailure(keyboard)))
        try await until { device.state == .needsAction(.failed) && !device.closing }
        precondition(device.status.stage == .keyboard && device.statusText.contains("键盘服务"))
        precondition(device.statusText.contains("decoderFailed") && device.statusText.contains("keyboard_create"))
        precondition(device.status.timedOut && device.status.retry == 1 && Lab.commands == 0)
        var deadline = SkyConnectionStatus()
        deadline.advance(.screenshot)
        deadline.record(.screenUnavailable,native:nil,hub:nil,timeout:true,eof:false)
        precondition(deadline.stage == .firstFrame && deadline.timedOut)
        print("PASS real decoder, allowlists and mapping, native timeouts, first/last failures across retry and EOF")
        #endif
    }
}

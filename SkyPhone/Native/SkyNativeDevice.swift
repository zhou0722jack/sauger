import SwiftUI
import CellUse
import CellUseRuntime
import DeviceHubCore
import DeviceHubClient
import DeviceHubLive
import DeviceHubTransport
import DeviceHubMedia
import DeviceHubFFI
import DeviceHubPersistence

@MainActor protocol SkyDisplayInspection: AnyObject {
    var pulse: @Sendable () -> UInt32 { get }
    var evidence: SkyInspectionEvidence { get }
    func accept(_ image: CGImage, orientation: ScreenOrientation, time: Double, now: Double) throws -> Bool
    func stop()
}

/// Included only in the opt-in iOS 27 target. No server address or remote
/// device selector. The connection owns exactly one authenticated stream.
@MainActor final class SkyNativeDevice: ObservableObject, SkyDevice {
    @Published private(set) var state = PhoneConnectionState.idle
    @Published private(set) var closing = false
    var ready: Bool {
        guard inspection == nil, state.isReady, !closing, let connection,
              connection.verifiedRoute, connection.authenticated, connection.nativeFailure == nil,
              UIApplication.shared.isProtectedDataAvailable, let latest, (0...2).contains(now - latest.time),
              latest.panel == SkyCaptureFactory.panel else { return false }
        return true
    }
    private var inspection: SkyDisplayInspection?
    var inspecting: Bool { inspection != nil }
    var canForget: Bool { !closing && connection == nil && reconnect == nil && Self.owner == nil }
    // Opening Files does not claim a connection. Check exclusivity only after
    // the user has selected and confirmed a valid candidate.
    var canImport: Bool { UIApplication.shared.isProtectedDataAvailable }
    let access = SkyNativeAccess()
    var allowedNames: [String] { Array(access.allowed) }
    var hasPaste: Bool { access.staged }
    var lost: (() -> Void)?
    private var connection: CellUseConnection?
    private var latest: (image: CGImage?, time: Double, panel: SkyPanel)?
    private var discardThrough = -Double.infinity
    private var generation = UUID()
    private var delivered = Set<UUID>()
    @Published private(set) var status = SkyConnectionStatus()
    @Published private(set) var note: String?
    @Published private(set) var temporaryError: String? {
        didSet {
            expiry?.cancel()
            guard temporaryError != nil else { expiry = nil; return }
            // Settings can disappear during a system picker or PIN exchange.
            // Expiry must also run while no settings view is mounted.
            expiry = Task { [weak self] in
                do { try await Task.sleep(for:.seconds(45)) } catch { return }
                guard !Task.isCancelled else { return }
                self?.clearError()
            }
        }
    }
    private var expiry: Task<Void,Never>?
    private var reconnect: Task<Void,Never>?
    private var candidate: SkyPairingCandidate?
    private static weak var owner: SkyNativeDevice?
    private var now: Double { ProcessInfo.processInfo.systemUptime }
    private var service: String? { Bundle.main.bundleIdentifier.map { $0 + ".skyphone.pairing.local.v2" } }

    var needsUserAction: Bool {
        switch state {
        case .needsAction, .chooseDevice, .pairingRequired, .pairing: return true
        default: return false
        }
    }

    var statusText: String {
        if case .needsAction = state, let temporaryError { return temporaryError }
        if let note { return note }
        if closing { return "正在断开本机服务…" }
        switch state {
        case .idle: return "尚未连接本机"
        case .pairingRequired: return "未找到本机配对，请用系统带码配对或导入完整记录。"
        case .pairing(let code): return code == nil ? "请在本机系统设置中选择 Sauger" : "请回到系统设置输入临时配对码"
        case .ready: return ready ? "本机画面与触控已就绪" : "正在核对本机屏幕和方向…"
        case .needsAction(let issue): return status.explanation(issue)
        case .chooseDevice: return status.explanation(.invalidSelection)
        default: return status.title + (status.retry > 0 ? "（重新发现）" : "") + "…"
        }
    }

    func connect() {
        guard !closing, connection == nil, reconnect == nil else { return }
        temporaryError = nil
        status = SkyConnectionStatus()
        candidate = nil
        begin()
    }

    // Only the explicitly confirmed Debug action supplies a display inspection.
    // Reuse the normal single-target vault, verified route and authenticated RSD.
    func inspect(_ check: SkyDisplayInspection, refusal: SkyInspectionIssue? = nil) {
        guard canForget, inspection == nil else { check.stop(); return }
        note = nil
        temporaryError = nil
        status = SkyConnectionStatus()
        candidate = nil
        inspection = check
        if let refusal { stopInspection(refusal); return }
        begin()
    }

    func stopInspection(_ reason: SkyInspectionIssue) {
        guard let inspection else { return }
        status.inspectionFailure(reason, evidence:inspection.evidence)
        temporaryError = reason.message + "\n" + status.diagnostic
        close(keeping:.needsAction(.failed))
    }

    func clearError() { temporaryError = nil }

    func fileError(_ error: SkyPairingFileIssue) {
        temporaryError = error.localizedDescription
    }

    private func canStartSetup() -> Bool {
        guard canImport, UIApplication.shared.applicationState == .active else {
            temporaryError = "请解锁并回到前台重试。"
            return false
        }
        guard Self.owner == nil || Self.owner === self else {
            temporaryError = status.explanation(.anotherSession)
            return false
        }
        return true
    }

    // Always start a new explicit system-approved PIN exchange, even when
    // an existing vault is readable. A reconnect must never repeat it.
    func generate(matching hints: SkyPairingHints? = nil, onReplace: () -> Void) {
        guard canStartSetup() else { return }
        guard let service else { fileError(.locked); return }
        let pending: SkyPairingCandidate?
        do {
            pending = try hints.map { try SkyPairingCandidate(pairing:$0,service:service) }
        } catch {
            fileError(error as? SkyPairingFileIssue ?? .locked)
            return
        }
        onReplace()
        close(keeping:.connecting)
        candidate = pending
        temporaryError = nil
        status = SkyConnectionStatus()
        scheduleStart(delay:.zero, pairing:true)
    }

    func importRecord(_ bytes: Data, onReplace: () -> Void) {
        guard canStartSetup() else { return }
        guard let service else {
            fileError(.locked)
            return
        }
        do {
            let pending = try SkyPairingCandidate(data:bytes,service:service)
            if pending.replacesRecord || ready { onReplace() }
            close(keeping:.connecting)
            candidate = pending
            temporaryError = nil
            status = SkyConnectionStatus()
            scheduleStart(delay:.zero)
        } catch { fileError(error as? SkyPairingFileIssue ?? .locked) }
    }

    // Older releases used a different service with no same-device guarantee.
    // Never select it automatically or hand it directly to a live client.
    func verifyLegacyRecord(onReplace: () -> Void) {
        guard canImport, let id = Bundle.main.bundleIdentifier,
              UIApplication.shared.isProtectedDataAvailable, UIApplication.shared.applicationState == .active else {
            note = "请解锁并回到本机配对页面重试。"
            return
        }
        do {
            guard let bytes = try SecurityKeychainDriver().read(.pairingVault(service:id + ".skyphone.pairing")) else {
                note = "此安装未找到可读取的旧版配对，请使用系统带码配对。"
                return
            }
            importRecord(bytes,onReplace:onReplace)
        } catch { note = "无法读取旧版钥匙串。请先解锁并确认应用安装身份。" }
    }

    private func begin(pairing: Bool = false) {
        guard !closing, connection == nil else { return }
        note = nil
        guard let service else {
            fail(.incompatibleRuntime)
            return
        }
        guard Self.owner == nil || Self.owner === self else {
            fail(.anotherSession)
            return
        }
        guard sauger_local_pairing_version() == 1, sauger_readiness_version() == 1,
              sauger_diagnostics_version() == 5 else {
            status.libraryMismatch = true
            fail(.incompatibleRuntime)
            return
        }
        guard SkyCaptureFactory.closing == 0, UIApplication.shared.isProtectedDataAvailable,
              UIApplication.shared.applicationState == .active else {
            status.foregroundRequired = true
            fail(.unlockPhone)
            return
        }
        reconnect?.cancel()
        reconnect = nil
        do {
            // A previous process may have exited during a PIN exchange. Never
            // resume that item. An in-flight retry keeps its own staged M6.
            if status.retry == 0 {
                // A cleanup error must not block an existing live vault.
                // New staging always uses add, so it cannot adopt stale data.
                try? SecurityKeychainDriver().delete(SkyPairingCandidate.pendingKey(service))
            }
            let client = try CellUseConnection(configuration:.init(appName:"Sauger",pairingService:service),
                nativeSessions:try .deviceHubLive(probeScreenshots:true, displayCheck:inspection?.pulse),
                persistence:candidate?.persistence())
            Self.owner = self
            generation = UUID()
            delivered.removeAll()
            let token = generation
            connection = client
            client.onStage = { [weak self] stage in
                guard let self, self.generation == token else { return }
                if stage == .saved, self.candidate != nil { return }
                self.status.advance(stage)
            }
            client.onStateChange = { [weak self, weak client] value in
                guard let self, let client, self.generation == token else { return }
                if case .needsAction(let issue) = value {
                    let deadline = !self.status.reachedReady && client.hubFailure == nil &&
                        client.nativeFailure == nil && [.screenUnavailable,.inputUnavailable].contains(issue)
                    self.fail(issue, timeout:deadline)
                    return
                }
                if case .idle = value { self.fail(.connectionLost); return }
                if case .chooseDevice = value { self.fail(.invalidSelection); return }
                if self.inspecting {
                    if case .pairingRequired = value { self.stopInspection(.pairing); return }
                    if value.isReady { self.stopInspection(.input); return }
                }
                if case .pairingRequired = value, self.candidate != nil { self.fail(.pairing); return }
                if self.status.reachedReady && !value.isReady {
                    if !client.verifiedRoute { self.fail(.connectionLost) }
                    else if self.now - (self.latest?.time ?? 0) > 2 { self.fail(.screenUnavailable) }
                    else { self.fail(.inputUnavailable) }
                    return
                }
                if value.isReady {
                    guard client.authenticated, client.verifiedRoute, let frame = self.latest,
                          frame.panel == SkyCaptureFactory.panel, client.nativeFailure == nil,
                          (0...1.5).contains(self.now - frame.time), UIApplication.shared.isProtectedDataAvailable
                    else { self.fail(.screenUnavailable); return }
                    if let candidate = self.candidate {
                        guard UIApplication.shared.applicationState == .active else {
                            self.status.foregroundRequired = true
                            self.fail(.unlockPhone)
                            return
                        }
                        do {
                            try candidate.promote(authenticated:client.authenticated,
                                                  verifiedRoute:client.verifiedRoute,ready:client.state.isReady)
                            self.candidate = nil
                            self.status.pairedThisTime = true
                        } catch {
                            self.note = (error as? SkyPairingFileIssue ?? .locked).localizedDescription
                            self.fail(.failed)
                            return
                        }
                    }
                    self.status.reachedReady = true
                    self.status.advance(.ready)
                }
                self.state = value
            }
            client.onFrame = { [weak self, weak client] frame in
                guard let self, let client, self.generation == token else { return }
                let direction: SkyOrientation
                switch frame.metadata.orientation {
                case .portrait: direction = .portrait
                case .landscapeLeft: direction = .landscapeLeft
                case .landscapeRight: direction = .landscapeRight
                default: self.fail(.portraitRequired); return
                }
                let native = frame.metadata.pixelSize
                let oriented = frame.metadata.orientation.orientedSize(for:native)
                guard native.width > 0, native.height > native.width,
                      frame.image.width == oriented.width, frame.image.height == oriented.height
                else { self.fail(.portraitRequired); return }
                let time = self.now - Date().timeIntervalSince(frame.metadata.receivedAt)
                if let check = self.inspection {
                    guard !client.state.isReady, client.stage != .ready else {
                        self.stopInspection(.input); return
                    }
                    guard client.verifiedRoute, client.authenticated,
                          client.nativeFailure == nil, !Task.isCancelled else {
                        self.stopInspection(.target); return
                    }
                    guard UIApplication.shared.isProtectedDataAvailable else { self.stopInspection(.locked); return }
                    guard UIApplication.shared.applicationState == .active else { self.stopInspection(.foreground); return }
                    // Receipt and challenge acceptance are distinct. A rejected
                    // first image must not be reported as missing.
                    self.status.receivedFrame = true
                    do {
                        let complete = try check.accept(frame.image,orientation:frame.metadata.orientation,time:time,now:self.now)
                        if complete {
                            self.close()
                            self.note = "画面自检通过，已核对两个新图案并断开。未启用输入。"
                        }
                    } catch { self.stopInspection(error as? SkyInspectionIssue ?? .target) }
                    return
                }
                guard let panel = SkyCaptureFactory.panel, direction == panel.orientation,
                      oriented.width == panel.width, oriented.height == panel.height,
                      self.latest == nil || self.latest?.panel == panel
                else { self.fail(.portraitRequired); return }
                guard time > self.discardThrough else { return }
                guard time > (self.latest?.time ?? 0), (0...2).contains(self.now - time),
                      UIApplication.shared.isProtectedDataAvailable, client.authenticated, client.verifiedRoute,
                      client.nativeFailure == nil else { self.fail(.screenUnavailable); return }
                self.latest = (frame.image,time,panel)
                if !self.status.receivedFrame { self.status.receivedFrame = true }
            }
            if pairing { client.pair() } else { client.connect() }
        } catch { fail(.failed) }
    }

    private func fail(_ issue: PhoneSetupIssue, timeout: Bool = false) {
        let native = connection?.nativeFailure
        let eof = connection?.stage == .streamEnded ||
            (issue == .connectionLost && !status.reachedReady && native == nil)
        status.record(issue,native:native,hub:connection?.hubFailure,
                      timeout:timeout || connection?.timedOut == true,eof:eof)
        let rejected = candidate?.fileIssue
        let retry = inspection == nil && rejected == nil && status.mayRetry(issue) && native?.retryable != false
        let reason = rejected?.localizedDescription ?? note ?? status.explanation(issue)
        if retry { status.retry += 1 }
        if !eof || temporaryError == nil || native != nil {
            temporaryError = reason + "\n" + status.diagnostic
        }
        let notify = lost
        lost = nil
        let terminal = PhoneConnectionState.needsAction(issue)
        // Invalidate callbacks *before* the lost hook pauses the phone. The
        // pause hook calls close() itself and must not erase the actual cause.
        let saved = retry ? candidate : nil
        if retry { candidate = nil }
        close(keeping:retry ? .connecting : terminal)
        if !retry { notify?(); state = terminal; return }
        candidate = saved
        scheduleStart(delay:.milliseconds(800))
    }

    private func scheduleStart(delay: Duration, pairing: Bool = false) {
        let token = generation
        reconnect = Task { [weak self] in
            do { try await Task.sleep(for:delay) } catch { return }
            guard let self, self.generation == token else { return }
            while self.closing {
                do { try await Task.sleep(for:.milliseconds(100)) } catch { return }
                guard self.generation == token else { return }
            }
            self.reconnect = nil
            if self.status.retry > 0 { self.status.beginRetry() }
            self.begin(pairing:pairing)
        }
    }

    func pair() {
        guard state == .pairingRequired, candidate == nil, UIApplication.shared.isProtectedDataAvailable,
              UIApplication.shared.applicationState == .active else { return }
        note = nil
        connection?.pair()
    }

    func forget() {
        guard canForget, let id = Bundle.main.bundleIdentifier,
              UIApplication.shared.applicationState == .active else { return }
        do {
            let driver = SecurityKeychainDriver()
            for suffix in [".skyphone.pairing.local.v2.pending", ".skyphone.pairing.local.v2", ".skyphone.pairing"] {
                try driver.delete(.pairingVault(service:id + suffix))
            }
            note = "已清除 Sauger 在本机保存的设备配对。可重新连接并按系统提示配对。"
            status = SkyConnectionStatus()
            state = .idle
        } catch { note = SkyPairingFileIssue.locked.localizedDescription }
    }


    func checkLocal() async throws {
        guard ready else { throw SkyIssue.screen }
        let initial = try await frame(after:now)
        let second = try await frame(after:initial.time)
        guard ready, generation == second.session, UIApplication.shared.isProtectedDataAvailable else { throw SkyIssue.screen }
        let verified = try initial.rechecked(with:second,now:now)
        try verified.checkDelivery(now)
        try SkyStep(observation:initial.id,kind:.tap,x:0.5,y:0.5).validate(for:verified)
        // Never invoke deliver or send. Validate a synthetic action locally.
    }

    func close(keeping value: PhoneConnectionState = .idle) {
        inspection?.stop()
        inspection = nil
        access.clear()
        if value == .idle || value == .connecting { note = nil }
        reconnect?.cancel()
        reconnect = nil
        candidate?.discard()
        candidate = nil
        generation = UUID()
        latest = nil
        state = value
        if closing { return }
        guard let old = connection else { return }
        old.onStage = nil
        old.onFrame = nil
        old.onStateChange = nil
        connection = nil
        closing = true
        Task { [weak self] in
            await old.disconnect()
            if let self, Self.owner === self { Self.owner = nil }
            self?.closing = false
        }
    }

    func discardSamples() {
        // Retain the pinned panel and the original readiness deadline only.
        discardThrough = now
        latest?.image = nil
    }

    func frame(after: Double) async throws -> SkyFrame {
        let token = generation
        let deadline = now + 3
        while ready && token == generation && now < deadline {
            try Task.checkCancellation()
            if let latest, let image = latest.image, latest.time > after, (0...2).contains(now - latest.time) {
                let scale = min(1, 1440 / Double(max(image.width,image.height)))
                let size = CGSize(width:Double(image.width)*scale, height:Double(image.height)*scale)
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                format.opaque = true
                let jpeg = UIGraphicsImageRenderer(size:size, format:format).jpegData(withCompressionQuality:0.82) { _ in
                    UIImage(cgImage:image).draw(in:CGRect(origin:.zero,size:size))
                }
                return SkyFrame(id:UUID(),session:token,time:latest.time,jpeg:jpeg,width:image.width,height:image.height,
                                orientation:latest.panel.orientation)
            }
            try await Task.sleep(for:.milliseconds(80))
        }
        throw SkyIssue.screen
    }

    func deliver(_ step: SkyStep, on frame: SkyFrame, check: @escaping @MainActor () throws -> Void) async throws {
        try step.validate(for:frame)
        try frame.checkDelivery(now)
        guard let connection else { throw SkyIssue.screen }
        func valid() -> Bool {
            guard (try? check()) != nil, self.connection === connection, ready, generation == frame.session,
                  frame.time > discardThrough, let latest, let image = latest.image,
                  image.width == frame.width, image.height == frame.height,
                  latest.panel.orientation == frame.orientation,
                  (0...2).contains(now - latest.time), UIApplication.shared.isProtectedDataAvailable else { return false }
            return step.kind == .launch || step.kind == .home || UIApplication.shared.applicationState == .background
        }
        try check()
        guard valid() else { throw SkyIssue.focus }
        guard latest?.time == frame.time, delivered.insert(step.observation).inserted else { throw SkyIssue.stale }
        func send(_ event: PhoneInputEvent) async throws {
            if event != .releaseAll { guard valid() else { throw SkyIssue.stale } }
            try await connection.saugerCommand(SkyNativeGestures.command(event,on:frame))
        }
        switch step.kind {
        case .launch:
            guard let name = step.text else { throw SkyIssue.invalid }
            try await access.launch(name)
        case .home: try await connection.saugerCommand(.buttonTap(.home))
        case .tap, .type, .scroll, .swipe, .hold, .drag:
            if step.kind == .type, let text = step.text, !SkyPastePermit.viaKeys(text) {
                try access.consume(text)
                defer { access.didPaste() }
                guard valid() else { throw SkyIssue.stale }
                try await connection.saugerCommand(.keyTap(.character("v"), modifiers:[.command]))
                guard valid() else { throw SkyIssue.uncertain }
                return
            }
            try await SkyNativeGestures.perform(step,valid:valid,send:send)
        case .wait, .finish: throw SkyIssue.invalid
        }
    }
}

struct SkyNativeControls: View {
    @ObservedObject var device: SkyNativeDevice
    @ObservedObject var phone: SkyPhoneSession
    var onPicking: (Bool) -> Void = { _ in }
    @State private var confirmGeneration = false

    var body: some View {
        SkyPairingFilePicker(device:device,phone:phone,onPicking:onPicking)
        Button("本地生成配对文件") { confirmGeneration = true }
            .accessibilityIdentifier("skyphone-generate")
            .confirmationDialog("通过系统配对并保存到本机钥匙串？将停止当前连接并在本机检查画面和输入。",
                                isPresented:$confirmGeneration,titleVisibility:.visible) {
                Button("继续配对") { device.generate { phone.revoke() } }
                Button("取消",role:.cancel) {}
            }
        if case .pairing(let code) = device.state {
            Text(code.map { "请在本机系统设置中输入配对码 \($0)" } ??
                 "请在「设置 → 隐私与安全性 → 开发者模式」选择 Sauger，然后返回查看配对码。")
                .privacySensitive()
        }
        if let error = device.temporaryError {
            Button {
                UIPasteboard.general.setItems([["public.utf8-plain-text":error]],
                    options:[.localOnly:true,.expirationDate:Date().addingTimeInterval(120)])
                device.clearError()
            } label: {
                Label(error,systemImage:"doc.on.doc").font(.caption).foregroundStyle(.red)
            }
            .accessibilityLabel("复制错误，" + error)
        }
    }
}

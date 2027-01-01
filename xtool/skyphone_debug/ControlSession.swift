import SwiftUI
import AVFAudio

/// One window and one user-approved run. Local setup never constructs a relay or screen picker.
@MainActor final class SkyPhoneSession: ObservableObject {
    enum Phase { case idle, checking, consent, starting, picking, sharing }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var note = ""
    @Published private(set) var issue: String?
    @Published private(set) var result = ""
    @Published private(set) var working = false
    @Published private(set) var counts = SkyCounts()
    @Published private(set) var model: Connection?
    @Published private(set) var ticket: UUID?
    @Published private(set) var permission = SkyPhonePermission.voice
    @Published var mode = SkyPhoneMode.hybrid { didSet { if !idle && oldValue != mode { revoke() } } }
    @Published var voice = false { didSet { if !idle && oldValue != voice { revoke() } } }
    let device = SkyNativeDevice()
    var sceneActive = false
    var idle: Bool { phase == .idle }
    var sharing: Bool { phase == .sharing }
    private var foreground: Bool {
        sceneActive && UIApplication.shared.applicationState == .active && UIApplication.shared.isProtectedDataAvailable
    }
    private var now: Double { ProcessInfo.processInfo.systemUptime }
    private var lease = UUID()
    private var gate = SkyPhoneStartGate()
    private var run: SkyPhoneSharing?
    private var task: Task<Void,Never>?
    private var monitor: Task<Void,Never>?
    private var silence: Task<Void,Never>?
    private let mic = SkyPhoneDictation()
    private var recognitionStart = ContinuousClock.now
    private var lastTick: ContinuousClock.Instant?
    private var background = UIBackgroundTaskIdentifier.invalid

    func resetMessages() { note = ""; issue = nil }

    func configure(_ value: Connection?) {
        guard idle else { return }
        model = value
        issue = nil
        result = ""
    }

    func checkLocal() {
        guard idle, foreground, device.ready else { return }
        issue = nil
        phase = .checking
        note = "请保持画面静止，正在核对两帧与输入就绪状态…"
        let id = lease
        task = Task {
            do {
                try await Task.sleep(for:.milliseconds(750))
                try await device.checkLocal()
                guard lease == id, foreground else { throw SkyIssue.changed }
                note = "本机自检通过，两帧一致，输入已就绪。未发送触控。"
                phase = .idle
                task = nil
            } catch {
                guard lease == id else { return }
                phase = .idle
                task = nil
                note = ""
                issue = "本机复核 · 未能确认两张方向和内容一致的新画面及输入就绪，请保持全屏静止后重试。"
            }
        }
    }

    private func binding() throws -> SkyBinding {
        guard let model else { throw SkyIssue.configuration }
        return SkyBinding(connection:model,chat:nil,bot:nil,project:nil)
    }

    func requestStart() {
        guard idle, foreground else { return }
        guard let owner = try? binding() else { issue = SkyIssue.configuration.localizedDescription; return }
        guard SkyCaptureFactory.available else { issue = SkyIssue.screen.localizedDescription; return }
        guard !mode.controls || device.ready else { issue = "混合操控 · 请先连接本机并确认画面和输入就绪。"; return }
        issue = nil
        result = ""
        counts = SkyCounts()
        phase = .consent
        note = "等待本次授权"
        permission = .voice
        ticket = gate.begin(SkyPhoneConsent(owner,mode:mode),now:now)
    }

    // The first grant covers sending typed commands + display, and dictation only if selected.
    func approve(_ token: UUID, _ step: SkyPhonePermission) {
        guard token == ticket, phase == .consent, permission == step else { return }
        guard gate.approve(step,ticket:token,now:now,foreground:foreground) else { fail(.stale); return }
        if step == .voice, mode.controls { permission = .touch; return }
        phase = .starting
        note = "核对权限和设备状态…"
        let id = lease
        task = Task { [self] in
            do {
                if voice { try await SkyPhoneDictation.authorize(local:true) }
                if !mode.controls && lease == id { device.close() }
                while !foreground || device.closing {
                    try Task.checkCancellation()
                    guard lease == id, gate.valid(token,now:now) else { throw SkyIssue.stale }
                    try await Task.sleep(for:.milliseconds(100))
                }
                let owner = try live(id)
                var pair: SkyPhoneSharing.Pair?
                if mode.controls {
                    let frame = try await device.frame(after:now)
                    try owner.check(live(id))
                    pair = (device,try SkyDisplayTarget(frame,now:now))
                    device.lost = { [weak self] in self?.fail(.screen,id:id) }
                }
                let stream = try SkyPhoneSharing(mode:mode,binding:owner,gate:&gate,ticket:token,
                    foreground:foreground,ready:deviceReady,pair:pair,make:SkyCaptureFactory.make) { [weak self] in
                        guard let self else { throw CancellationError() }
                        return try self.live(id)
                    }
                ticket = nil
                run = stream
                phase = .picking
                note = "请在系统选择器中共享本机完整屏幕"
                try stream.start(foreground:{ [weak self] in self?.foreground == true },ready:{ [weak self] in
                    guard let self, self.lease == id, self.foreground, self.phase == .picking else { throw SkyIssue.changed }
                    self.phase = .sharing
                    self.note = "系统共享中"
                    if self.voice { try self.listen(id,continuing:false) }
                },failed:{ [weak self] reason in self?.fail(reason,id:id) })
                guard lease == id else { return }
                watch(id)
            } catch { fail(error as? SkyIssue ?? .screen,id:id) }
        }
    }

    private var deviceReady: Bool {
        mode.controls ? device.ready : (!device.closing && device.state == .idle)
    }

    private func live(_ id: UUID) throws -> SkyBinding {
        try Task.checkCancellation()
        guard lease == id, !idle, UIApplication.shared.isProtectedDataAvailable else { throw SkyIssue.changed }
        guard deviceReady else { throw SkyIssue.screen }
        if voice {
            guard mic.authorized else { throw SkyIssue.microphone }
            if let lastTick {
                guard mic.running, mic.problem == nil, lastTick.duration(to:.now) < .seconds(3)
                else { throw SkyIssue.recording }
            }
        }
        return try binding()
    }

    private func watch(_ id: UUID) {
        let deadline = now + 90
        monitor = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for:.milliseconds(200)) } catch { return }
                guard lease == id else { return }
                do {
                    _ = try live(id)
                    if phase == .picking {
                        if now >= deadline { throw SkyIssue.displayExpired }
                        continue
                    }
                    guard let run, run.sharing else { throw SkyIssue.displayExpired }
                    try run.validate()
                    guard voice else { continue }
                    lastTick = .now
                    guard !working else { continue }
                    let age = recognitionStart.duration(to:.now)
                    if silence != nil {
                        if age >= .seconds(59) { throw SkyIssue.recording }
                    } else if !mic.listening || age >= .seconds(55) {
                        mic.endRecognition()
                        try listen(id,continuing:true)
                    }
                } catch { fail(error as? SkyIssue ?? .recording,id:id); return }
            }
        }
    }

    private func listen(_ id: UUID, continuing: Bool) throws {
        guard sharing, !working, voice else { throw SkyIssue.recording }
        mic.start(locale:"",test:false,continuing:continuing,check:{ [weak self] in
            guard let self, self.foreground || continuing else { throw SkyIssue.microphone }
            _ = try self.live(id)
        }) { [weak self] text in
            guard let self, self.lease == id, self.sharing, !self.working else { return }
            self.silence?.cancel()
            self.silence = nil
            guard !text.isEmpty else { return }
            self.silence = Task { [weak self] in
                do { try await Task.sleep(for:.milliseconds(1100)) } catch { return }
                guard let self, self.lease == id, !Task.isCancelled else { return }
                self.silence = nil
                guard self.mic.canSubmit else { self.fail(.recording,id:id); return }
                self.send(text)
            }
        }
        guard mic.listening, mic.running else { throw SkyIssue.recording }
        recognitionStart = .now
        lastTick = .now
    }

    func send(_ command: String) {
        let text = command.trimmingCharacters(in:.whitespacesAndNewlines)
        guard sharing, !working, let run, !text.isEmpty else { return }
        let id = lease
        silence?.cancel()
        silence = nil
        if voice { mic.endRecognition() }
        working = true
        result = ""
        if mode.controls {
            background = UIApplication.shared.beginBackgroundTask(withName:"SkyPhone command") { [weak self] in
                Task { @MainActor in self?.fail(.limit,id:id) }
            }
        }
        task = Task { [self] in
            do {
                _ = try live(id)
                let answer = try await run.answer(text,model:SkyPhoneRelay(),allowedApps:device.allowedNames,
                    paste:device.hasPaste,update:{ [weak self] delta in
                        guard let self, self.lease == id else { return }
                        self.counts.add(delta)
                    },authorize:{ [weak self] in
                        guard let self else { throw CancellationError() }
                        _ = try self.live(id)
                    })
                let owner = try live(id)
                result = answer.replacingOccurrences(of:owner.connection.key,with:"•••")
                working = false
                endBackground()
                if voice { try listen(id,continuing:true) }
            } catch { fail(error as? SkyIssue ?? .offline,id:id) }
        }
    }

    private func endBackground() {
        if background != .invalid { UIApplication.shared.endBackgroundTask(background); background = .invalid }
    }

    func enteredBackground() {
        if idle {
            // The PIN exchange requires a trip to Settings.
            if device.ready { device.close(); note = "" }
            return
        }
        guard sharing, !voice || lastTick != nil else { fail(.changed); return }
        guard !working else { fail(.stale); return }
        silence?.cancel()
        silence = nil
        run?.enteredBackground()
        do { try run?.validate() } catch { fail(error as? SkyIssue ?? .displayExpired) }
    }

    func interrupted() {
        if voice && !idle { fail(.recording) }
    }

    func lock() {
        revoke()
        model = nil
    }

    private func fail(_ reason: SkyIssue, id: UUID? = nil) {
        guard id == nil || lease == id else { return }
        let stage = phase == .picking ? "系统选屏" : sharing ? (working ? "指令执行" : "屏幕共享") : "启动授权"
        let detail = reason == .recording ? mic.problem ?? reason.localizedDescription : reason.localizedDescription
        revoke()
        issue = stage + " · " + detail
    }

    func revoke() {
        lease = UUID()
        gate.cancel()
        ticket = nil
        monitor?.cancel()
        monitor = nil
        silence?.cancel()
        silence = nil
        task?.cancel()
        task = nil
        lastTick = nil
        mic.stop()
        run?.close()
        run = nil
        device.lost = nil
        device.close()
        endBackground()
        phase = .idle
        working = false
        result = ""
        note = ""
        issue = nil
    }
}

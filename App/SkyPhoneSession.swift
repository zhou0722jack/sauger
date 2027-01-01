import SwiftUI
import AVFAudio
import ActivityKit
#if SAUGER_CELLUSE
import SkyVoice
#endif

extension Session {
    func skyBinding() throws -> SkyBinding {
        // Interactive Bot chats can override a Bot's default model. Validate the
        // Bot using the same store as Bot runs, then use this chat's selection.
        do {
            let current = try connection()
            guard try RelayProfiles.list().contains(where: { $0.endpoint == chatEndpoint && $0.model == chatProfileModel }),
                  current.endpoint.absoluteString == chatEndpoint, current.model == activeModel,
                  current.model == composerModel else { throw SkyIssue.changed }
            if let bot = currentBot {
                let owner = try botConnection(bot)
                guard current.endpoint == owner.endpoint, current.key == owner.key else { throw SkyIssue.changed }
            }
            return SkyBinding(connection:current,chat:currentID,bot:currentBot?.id,project:activeProjectID,
                              profileModel:chatProfileModel,secondary:isSecondary)
        } catch { throw SkyIssue.configuration }
    }
}

@MainActor
final class SkyPhoneSession: ObservableObject {
    enum State: String { case stopped = "已停止", running = "运行中", paused = "已暂停", disconnected = "已断开" }
    @Published private(set) var state: State = .stopped { didSet { refreshActivity() } }
    @Published private(set) var message = ""
    var reportError: ((String) -> Void)?
    var askConsent: ((SkyPhonePermission,String) async -> Bool)?
    var cancelConsent: (() -> Void)?
    var showReply: ((SkyReply) -> Void)?
    @Published private(set) var working = false { didSet { refreshActivity() } }
    @Published private(set) var speaking = false { didSet { refreshActivity() } }
    @Published private(set) var listening = false { didSet { refreshActivity() } }
    @Published private(set) var counts = SkyCounts()
    private var replies = [SkyReply]()
    @Published private(set) var unread: UUID?
    @Published private(set) var banners = SkyNoticeSettings.shared.banners
    private var noteTitle: String?
    private var needsHelp = false
    private var route: SkyReplyRoute?
    private var realtimeTurn = SkyRealtimeTurn()

    init() {
        let saved = UserDefaults.standard.string(forKey:SkyPhoneMode.preference)
        let legacy = UserDefaults.standard.string(forKey:"skyphone.source")
        #if SAUGER_CELLUSE
        mode = .restored(saved,legacy:legacy,supportsDevice:true)
        #else
        mode = .restored(saved,legacy:legacy,supportsDevice:false)
        #endif
        SkyNoticeSettings.shared.observe(self) { phone in phone.syncPrivacy() }
    }

    private func syncPrivacy() {
        banners = SkyNoticeSettings.shared.banners
        refreshActivity()
    }
    @Published private(set) var timings = SkyTimings()
    @Published var realtime = false { didSet { if oldValue != realtime { revoke() } } }
    @Published var speechLocale = "" { didSet { if oldValue != speechLocale { revoke() } } }
    @Published private(set) var mode: SkyPhoneMode
    var native: Bool { mode.controls }
    @Published private(set) var sharing = false { didSet { refreshActivity() } }
    @Published private(set) var picking = false
    private var sharingRun: SkyPhoneSharing?
    private var operation = UUID()

    func choose(_ value: SkyPhoneMode) {
        #if !SAUGER_CELLUSE
        guard !value.controls else { return }
        #endif
        guard value != mode else { return }
        revoke()
        mode = value
        UserDefaults.standard.set(value.identifier,forKey:SkyPhoneMode.preference)
    }
    private var channel: SkyRealtimeChannel?
    private var duplex: SkyPhoneAudio?
    private var capture: Task<Void,Never>?
    private var health: Task<Void,Never>?
    private var lastPacket: Double?
    private var sentSinceUpdate = 0
    private var uptime: Double { ProcessInfo.processInfo.systemUptime }
    var diagnostics: String { counts.report + "\n" + timings.report }
    @Published var voice = true { didSet { if oldValue != voice { revoke() } } }
    @Published var readAloud = true
    @Published var testingMic = false
    private var owner: SkyBinding?
    private weak var session: Session?
    private let mic = SkyPhoneDictation()
    private var startGate = SkyPhoneStartGate()
    private var startup: Task<Void,Never>?
    private var watchdog: Task<Void,Never>?
    @Published private(set) var starting = false
    @Published private(set) var generation = UUID()
    weak var scene: UIWindowScene?
    var busy: Bool { starting || testingMic || state == .running }
    var foreground: Bool {
        scene?.activationState == .foregroundActive && UIApplication.shared.applicationState == .active &&
        UIApplication.shared.isProtectedDataAvailable
    }
    var requiresDevice: Bool { native }
    private var deviceReady: Bool {
        #if SAUGER_CELLUSE
        return requiresDevice ? device.ready : (!device.closing && device.state == .idle)
        #else
        return !requiresDevice
        #endif
    }
    private var allowedBackground = false { didSet { refreshActivity() } }
    private var focused: (() -> Session?)?
    func setFocus(_ current: @escaping () -> Session?) { focused = current }
    private let speaker = AVSpeechSynthesizer()
    #if SAUGER_CELLUSE
    private var policy = SkyVoice.ReplyPolicy()
    #endif
    private var job: Task<Void,Never>?
    private var speech: Task<Void,Never>?
    private var silence: Task<Void,Never>?
    private var monitor: Task<Void,Never>?
    private var lastVoiceCheck: ContinuousClock.Instant?
    private var recognitionBegan = ContinuousClock.now
    private var lease = UUID()
    private let model = SkyPhoneRelay()
    private var activity: ActivityKit.Activity<SkyPhoneAttributes>?
    private var activityUpdate: Task<Void,Never>?
    #if SAUGER_CELLUSE
    let device = SkyNativeDevice()
    @Published var useSkyVoice = false
    let skyVoice = SkyLocalVoice()
    private var background: UIBackgroundTaskIdentifier = .invalid

    private func endBackground() {
        if background != .invalid { UIApplication.shared.endBackgroundTask(background); background = .invalid }
    }

    private func beginBackground(_ id: UUID) {
        endBackground()
        background = UIApplication.shared.beginBackgroundTask(withName:"Sauger phone command") { [weak self] in
            Task { @MainActor in
                guard let self, self.lease == id else { return }
                self.pause()
                self.reportError?("系统后台执行时间已结束，请返回应用重新授权。")
            }
        }
    }
    #endif

    // Startup permissions do not express intent to record, upload or control.
    // Only a fresh user tap can create a ticket. Neither a picker callback nor
    // a connection becoming ready may create or approve one.
    func toggle(_ app: Session) {
        if busy { stop(); return }
        guard foreground, focused?() === app else { return }
        guard !SkyPresentation.shared.isConfiguring else {
            reportError?("另一窗口正在设置手机助手，已阻止录音和屏幕采集。")
            return
        }
        syncPrivacy()
        do {
            let binding = try app.skyBinding()
            #if !SAUGER_CELLUSE
            guard !requiresDevice else { throw SkyIssue.unsupported }
            #endif
            // The two-mode control uses local speech recognition only.
            guard voice, !realtime else { throw SkyIssue.unsupported }
            guard SkyCaptureFactory.available else { throw SkyIssue.screen }
            SkyPresentation.shared.activate(self)
            stopMic()
            session = app
            owner = binding
            starting = true
            let attempt = generation
            startup = Task { [weak self] in
                guard let self else { return }
                do {
                    await SaugerStartupPermissions.shared.prepare()
                    try Task.checkCancellation()
                    guard generation == attempt, starting, focused?() === app, foreground,
                          SkyPresentation.shared.active === self else { throw SkyIssue.changed }
                    try binding.check(app.skyBinding())
                    try await SkyPhoneDictation.authorize(local:true)
                    try Task.checkCancellation()
                    guard generation == attempt, starting, mic.authorized else { throw SkyIssue.microphone }
                    let ticket = startGate.begin(SkyPhoneConsent(binding,mode:mode),now:uptime)
                    try await waitForForeground(ticket)
                    let pane = (binding.secondary ? "右栏" : "主栏") + (binding.bot == nil ? "" : " · Bot")
                    let target = "\(pane) · \(binding.connection.model)\n\(binding.connection.endpoint.absoluteString)"
                    let mayNotify = UserDefaults.standard.object(forKey:"skyphone.banners") as? Bool != false
                    let notifications = mayNotify ? "后台通知只提示有新回复。" : ""
                    #if SAUGER_CELLUSE
                    let use = native ? "触控另行确认。" : "仅查看，不触控。需要操控请取消后长按悬浮球，选择「混合操控」。"
                    #else
                    let use = "仅查看，不触控。"
                    #endif
                    let prompt = "\(target)\n\n本机听写，停顿后发送文字与系统共享的整屏画面（可能含其他应用和通知）。切换应用后仍使用麦克风，处理与播报时保持开启、暂停转写。\(notifications)再点悬浮球或结束共享即可停止。\n\n\(use)"
                    guard try await confirm(.voice,prompt,ticket:ticket) else { return }
                    if native {
                        let touch = "\(target)\n\n允许模型按语音指令在本人设备上点击、滑动、输入文字、返回主屏或打开应用。切换应用后仍可执行。配对截图仅在本机复核，不上传。请先关闭敏感内容。取消会停止本次启动。"
                        guard try await confirm(.touch,touch,ticket:ticket) else { return }
                    }
                    if mayNotify, !banners, await SkyPhoneAlerts.shared.permissionStillActive() {
                        try verifyStart(ticket)
                        if UserDefaults.standard.object(forKey:"skyphone.banners") == nil,
                           let request = SkyNoticeSettings.shared.changeBanners(true) {
                            _ = SkyNoticeSettings.shared.resolve(request,granted:true)
                        }
                    }
                    try await waitForForeground(ticket)
                    var pair: SkyPhoneSharing.Pair?
                    #if SAUGER_CELLUSE
                    if !requiresDevice { device.close() }
                    while device.closing {
                        try await Task.sleep(for:.milliseconds(150))
                        try await waitForForeground(ticket)
                    }
                    if requiresDevice {
                        if !device.ready { device.connect() }
                        while !device.ready {
                            try verifyStart(ticket)
                            if device.needsUserAction {
                                let reason = device.temporaryError ?? device.statusText
                                stop()
                                reportError?(reason + "\n长按悬浮球可切换到「仅共享」。")
                                return
                            }
                            try await Task.sleep(for:.milliseconds(250))
                        }
                        try await waitForForeground(ticket)
                        guard device.ready else { throw SkyIssue.screen }
                        device.lost = { [weak self] in
                            guard let self, self.generation == attempt else { return }
                            self.pause(disconnected:true)
                        }
                        let local = try await device.frame(after:uptime)
                        pair = (device,try SkyDisplayTarget(local,now:uptime))
                    }
                    #endif
                    try verifyStart(ticket)
                    starting = false
                    startup = nil
                    launch(binding,ticket:ticket,pair:pair)
                } catch {
                    guard generation == attempt, starting else { return }
                    stop()
                    reportError?(startupError(error))
                }
            }
        } catch {
            stop()
            reportError?(issue(error).localizedDescription)
        }
    }

    func revoke() { stop() }

    private func confirm(_ permission: SkyPhonePermission, _ text: String, ticket: UUID) async throws -> Bool {
        try await waitForForeground(ticket)
        guard let askConsent, await askConsent(permission,text) else {
            if startGate.pending == ticket { stop() }
            return false
        }
        try await waitForForeground(ticket)
        guard startGate.approve(permission,ticket:ticket,now:uptime,foreground:foreground) else { throw SkyIssue.stale }
        return true
    }

    private func startupError(_ error: Error) -> String {
        if issue(error) == .microphone {
            return "未能开启麦克风。请检查系统静音、麦克风权限和本机语音识别权限。"
        }
        if issue(error) == .stale { return "启动请求已过期，请核对连接与权限后重新轻点。" }
        return issue(error).localizedDescription
    }

    private func verifyStart(_ ticket: UUID) throws {
        try Task.checkCancellation()
        guard startGate.valid(ticket,now:uptime) else { throw SkyIssue.stale }
        guard let session, focused?() === session, SkyPresentation.shared.active === self, let owner,
              !SkyPresentation.shared.isConfiguring, UIApplication.shared.isProtectedDataAvailable else { throw SkyIssue.changed }
        try owner.check(session.skyBinding())
        if !mic.authorized { throw SkyIssue.microphone }
    }

    private func waitForForeground(_ ticket: UUID) async throws {
        try verifyStart(ticket)
        while !foreground {
            try await Task.sleep(for:.milliseconds(150))
            try verifyStart(ticket)
        }
    }

    private func launch(_ binding: SkyBinding, ticket: UUID, pair: SkyPhoneSharing.Pair?) {
        do {
            state = .running
            lease = UUID()
            let id = lease
            let run = try SkyPhoneSharing(mode:mode,binding:binding,gate:&startGate,ticket:ticket,
                foreground:foreground,ready:deviceReady,pair:pair,make:SkyCaptureFactory.make) { [weak self] in
                    guard let self else { throw CancellationError() }
                    return try self.checkedBinding(id)
                }
            sharingRun = run
            picking = true
            message = "等待系统共享授权"
            try run.start(foreground:{ [weak self] in self?.foreground == true },ready:{ [weak self] in
                guard let self, self.lease == id, self.picking, self.foreground else { throw SkyIssue.changed }
                self.picking = false
                self.sharing = true
                self.message = self.mode.rawValue + " · 系统正在共享屏幕"
                self.activityStart()
                if self.realtime { try self.openRealtime(binding,id:id) }
                else { self.listen() }
            },failed:{ [weak self] error in self?.realtimeFailure(error,id:id) })
            guard lease == id else { return }
            let deadline = uptime + 90
            watchdog = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for:.milliseconds(500)) } catch { return }
                    guard let self, self.lease == id else { return }
                    do {
                        _ = try self.checked(id)
                        if self.picking && self.uptime >= deadline { throw SkyIssue.displayExpired }
                    } catch { self.realtimeFailure(self.issue(error),id:id); return }
                }
            }
        } catch { revoke(); reportError?(issue(error).localizedDescription) }
    }

    private func checked(_ id: UUID) throws -> Connection {
        if sharing {
            guard let sharingRun, sharingRun.sharing else { throw SkyIssue.displayExpired }
            try sharingRun.validate()
            guard lease == id, let owner else { throw SkyIssue.changed }
            return owner.connection
        }
        return try checkedBinding(id).connection
    }

    private func checkedBinding(_ id: UUID) throws -> SkyBinding {
        try Task.checkCancellation()
        guard id == lease, state == .running, let session, let owner else { throw CancellationError() }
        try checkVoiceContinuity()
        guard focused?() === session, SkyPresentation.shared.active === self, UIApplication.shared.isProtectedDataAvailable,
              !SkyPresentation.shared.isConfiguring, let live = try? session.skyBinding() else { throw SkyIssue.changed }
        if realtime && !SkyPhoneAudio.authorized || (!realtime && voice && !mic.authorized) { throw SkyIssue.microphone }
        guard deviceReady else { throw SkyIssue.screen }
        try owner.check(live)
        return live
    }

    private func issue(_ error: Error) -> SkyIssue { (error as? SkyIssue) ?? .offline }

    func submit(_ command: String, probe: Bool = false) -> Bool {
        guard !working, state == .running, !picking else { return false }
        if realtime && (!listening || channel?.state.canText != true) {
            message = "正在处理实时语音，请稍后再发送文字。"
            return false
        }
        send(command,probe:probe)
        return true
    }

    func send(_ command: String, probe: Bool = false, call: String? = nil) {
        let prompt = probe ? "Reply OK" : command.trimmingCharacters(in:.whitespacesAndNewlines)
        guard state == .running, !picking, !working, !prompt.isEmpty else { return }
        do { _ = try checked(lease) }
        catch { realtimeFailure(issue(error),id:lease); return }
        guard sharing, let run = sharingRun else { return }
        if realtime && call == nil {
            guard let channel, channel.state.canText, listening else { return }
            channel.text(prompt,image:nil,probe:probe)
            if self.channel === channel && working && !probe { realtimeTurn.begin(input:prompt) }
            return
        }
        if !realtime {
            holdMicForReply()
            interrupt(resume:false)
            timings.begin(uptime)
        }
        let id = lease
        operation = UUID()
        let turn = operation
        working = true
        message = probe ? "正在验证当前模型…" : "正在处理指令…"
        job = Task { [weak self] in
            guard let self else { return }
            do {
                _ = try checked(id)
                var apps: [String] = []
                var paste = false
                #if SAUGER_CELLUSE
                if native && !probe {
                    beginBackground(id)
                    apps = device.allowedNames
                    paste = device.hasPaste
                }
                defer { if self.lease == id && self.operation == turn && native && !probe { self.endBackground() } }
                #endif
                let answer = try await run.answer(prompt,model:model,probe:probe,allowedApps:apps,paste:paste,
                    update:{ [weak self] values in
                        guard let self, self.lease == id, self.operation == turn else { return }
                        self.counts.add(values)
                        if values.accepted > 0 { self.message = "设备已受理，正在检查新画面" }
                    },authorize:{ [weak self] in
                        guard let self, self.sharingRun === run, self.lease == id,
                              self.sharing, self.operation == turn else { throw SkyIssue.changed }
                    })
                _ = try checked(id)
                guard operation == turn else { return }
                working = false
                job = nil
                if let call {
                    message = "设备步骤已结束，等待模型回复"
                    channel?.receipt(call,result:answer)
                    return
                }
                timings.end(uptime)
                message = probe ? "当前中转站和模型已返回完整文本" : "已收到回复"
                if !probe {
                    addReply(answer,input:prompt)
                    let note = SkyNote(realtimeTurn.redacted(answer,key:owner?.connection.key,direct:prompt))
                    if readAloud && note.kind != .progress { speak(note.text); return }
                }
                listen()
            } catch {
                guard lease == id, operation == turn, !Task.isCancelled else { return }
                let reason = issue(error)
                if [.displayExpired,.displayGeometry,.displayMismatch,.obscured,.stale].contains(reason) {
                    stop()
                    reportError?(reason.localizedDescription)
                    return
                }
                if let call, let channel, channel.state.ownsTool(call), (try? checked(id)) != nil,
                   ![SkyIssue.changed,.configuration,.denied,.quota,.offline,.screen].contains(reason) {
                    job = nil
                    working = false
                    message = reason.localizedDescription
                    realtimeTurn.failed(reason)
                    channel.receipt(call,result:"FAILED. Do not retry. " + reason.localizedDescription)
                    return
                }
                if reason == .changed || reason == .denied || reason == .configuration { stop() }
                else { pause(disconnected:reason == .offline || reason == .screen) }
                reportError?(reason.localizedDescription)
            }
        }
    }

    func pause(disconnected: Bool = false) {
        generation = UUID()
        startGate.cancel()
        cancelConsent?()
        startup?.cancel()
        startup = nil
        watchdog?.cancel()
        watchdog = nil
        starting = false
        allowedBackground = false
        lease = UUID()
        realtimeTurn.clear()
        clearNotes()
        operation = UUID()
        sharingRun?.close()
        sharingRun = nil
        sharing = false
        picking = false
        channel?.close()
        channel = nil
        capture?.cancel()
        capture = nil
        health?.cancel()
        health = nil
        duplex?.stop()
        duplex = nil
        lastPacket = nil
        if sentSinceUpdate > 0 { timings.sent(sentSinceUpdate); sentSinceUpdate = 0 }
        timings.cancel()
        job?.cancel()
        job = nil
        working = false
        stopMic()
        interrupt(resume:false)
        if state != .stopped { state = disconnected ? .disconnected : .paused }
        message = disconnected ? "连接已断开，已关闭麦克风。请重新连接并授权。" : "已取消待处理指令，恢复后请重新发送"
        #if SAUGER_CELLUSE
        endBackground()
        device.lost = nil
        if disconnected, requiresDevice, let detail = device.temporaryError { message = detail }
        device.close()
        #endif
        session = nil
        owner = nil
        if disconnected { reportError?(message) }
    }

    func stop() {
        pause()
        session = nil
        owner = nil
        state = .stopped
        activityEnd()
        message = "已停止"
        #if SAUGER_CELLUSE
        policy = SkyVoice.ReplyPolicy()
        #endif
    }

    func invalidateScope() {
        revoke()
        replies = []
        counts = SkyCounts()
        timings = SkyTimings()
        message = SkyIssue.changed.localizedDescription
    }

    func enteredBackground() {
        if testingMic { stop(); return }
        if starting || picking {
            voiceStopped(SkyVoiceStop.pending.rawValue)
            return
        }
        guard state == .running else {
            #if SAUGER_CELLUSE
            if device.ready { device.close() }
            #endif
            return
        }
        guard allowedBackground, sharing else {
            voiceStopped(SkyVoiceStop.unready.rawValue)
            return
        }
        // A queued job may not have entered SkyPhoneSharing.answer yet.
        if working, sharingRun != nil {
            voiceStopped("切到后台时已取消待处理指令。请重新授权后再发送。")
            return
        }
        silence?.cancel()
        silence = nil
        sharingRun?.enteredBackground()
        do { _ = try checked(lease) }
        catch { realtimeFailure(issue(error),id:lease) }
    }

    func audioInterrupted() {
        guard busy else { return }
        if testingMic { pause(); return }
        voiceStopped(SkyVoiceStop.interrupted.rawValue)
    }

    func protectedDataLost() {
        guard busy, !testingMic else { revoke(); return }
        voiceStopped(SkyVoiceStop.locked.rawValue)
    }

    private func voiceStopped(_ reason: String) {
        stop()
        message = reason
        reportError?(reason)
    }

    // Also checked at every outbound boundary. A delayed timer must not
    // submit an old partial when the process next runs after suspension.
    private func checkVoiceContinuity() throws {
        guard allowedBackground, !realtime else { return }
        guard mic.running, let lastVoiceCheck, lastVoiceCheck.duration(to:.now) < .seconds(3)
        else { throw SkyIssue.recording }
    }

    func micTest() {
        guard foreground, !busy else { return }
        SkyPresentation.shared.activate(self)
        stopMic()
        testingMic = true
        message = "正在检查麦克风授权…"
        let id = lease
        startup = Task { [weak self] in
            do {
                await SaugerStartupPermissions.shared.prepare()
                try Task.checkCancellation()
                guard let self, self.lease == id, self.testingMic, self.foreground else { return }
                try await SkyPhoneDictation.authorize(local:true)
                guard self.lease == id, !Task.isCancelled else { return }
                while !foreground {
                    try await Task.sleep(for:.milliseconds(150))
                    guard self.lease == id, testingMic else { return }
                }
                self.message = "请说一句话，测试内容不发送"
                self.listen(test:true)
            } catch {
                guard let self, self.lease == id, !Task.isCancelled else { return }
                self.stopMic()
                self.message = self.startupError(error)
            }
        }
    }

    func cancelMicTest() {
        guard testingMic else { return }
        stop()
    }

    private func holdMicForReply() {
        silence?.cancel()
        silence = nil
        mic.endRecognition()
        listening = false
    }

    private func stopMic() {
        monitor?.cancel()
        monitor = nil
        lastVoiceCheck = nil
        allowedBackground = false
        silence?.cancel()
        silence = nil
        mic.stop()
        testingMic = false
        listening = false
    }

    private func listen(test: Bool = false) {
        guard test || !realtime else { return }
        guard test ? testingMic : (state == .running && voice && sharing && !picking && !working && !speaking) else { return }
        guard !listening else { return }
        listening = true
        let id = lease
        let continuing = !test && allowedBackground
        mic.start(locale:speechLocale,test:test,continuing:continuing,check:{ [weak self] in
            guard let self, self.lease == id, self.listening,
                  self.foreground || (continuing && self.allowedBackground) else { throw SkyIssue.microphone }
            if !test {
                _ = try self.checked(id)
            }
        }) { [weak self] text in
            guard let self, self.lease == id, self.listening else { return }
            self.silence?.cancel()
            self.silence = nil
            // An empty final supersedes partials too. Never send the last
            // hypothesis after the recognizer declined to confirm it.
            guard !text.isEmpty else { return }
            if test {
                self.stopMic()
                self.message = "麦克风和本机识别可用"
                return
            }
            self.silence = Task { [weak self] in
                do { try await Task.sleep(for:.milliseconds(1100)) } catch { return }
                guard let self, self.lease == id, self.listening, !Task.isCancelled else { return }
                self.silence = nil
                guard self.mic.canSubmit else {
                    self.voiceStopped(self.mic.problem ?? SkyVoiceStop.recognition.rawValue)
                    return
                }
                self.send(text)
            }
        }
        guard mic.listening else {
            let failure = mic.problem ?? SkyIssue.recording.localizedDescription
            voiceStopped(failure)
            return
        }
        recognitionBegan = .now
        if !test { allowedBackground = true }
        guard monitor == nil else { return }
        lastVoiceCheck = .now
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for:.milliseconds(200)) } catch { return }
                guard let self, self.lease == id, !Task.isCancelled else { return }
                if !self.mic.authorized || self.mic.problem != nil {
                    self.voiceStopped(self.mic.problem ?? SkyVoiceStop.permission.rawValue)
                    return
                }
                let age = self.recognitionBegan.duration(to:.now)
                if test {
                    if age >= .seconds(20) || !self.mic.listening {
                        self.stopMic()
                        self.message = "未检测到语音，请检查权限和麦克风"
                        return
                    }
                    continue
                }
                do { try self.checkVoiceContinuity() }
                catch { self.realtimeFailure(.recording,id:id); return }
                self.lastVoiceCheck = .now
                guard self.listening else { continue }
                // A final with words is still waiting for the normal pause
                // timer. Don't truncate or replay it at a cycle boundary.
                if self.silence != nil {
                    if age >= .seconds(59) {
                        self.voiceStopped(SkyVoiceStop.tooLong.rawValue)
                        return
                    }
                    continue
                }
                if !self.mic.listening || age >= .seconds(55) {
                    self.holdMicForReply()
                    self.listen()
                }
            }
        }
    }

    func speak(_ text: String) {
        guard state == .running else { return }
        holdMicForReply()
        interrupt(resume:false)
        #if SAUGER_CELLUSE
        guard let next = policy.next(text,now:ProcessInfo.processInfo.systemUptime) else { listen(); return }
        #else
        let next = String(text.prefix(500))
        #endif
        speaking = true
        let id = lease
        speech = Task { [weak self] in
            guard let self, self.lease == id, !Task.isCancelled else { return }
            do { _ = try checked(id) }
            catch { realtimeFailure(issue(error),id:id); return }
            #if SAUGER_CELLUSE
            // The standalone SkyVoice player switches to playback-only and
            // deactivates the shared session. Keep duplex speech on this session.
            if !allowedBackground && useSkyVoice && SkyPhoneSpeech.supportsSkyVoice(next,locale:speechLocale) {
                do { try await skyVoice.play(next) }
                catch {
                    guard !Task.isCancelled else { return }
                    message = "SkyVoice 暂不可用，改用系统播报。"
                    await systemSpeech(next)
                }
            } else {
                await systemSpeech(next)
            }
            #else
            await systemSpeech(next)
            #endif
            guard !Task.isCancelled, self.lease == id else { return }
            speaking = false
            listen()
        }
    }

    private func systemSpeech(_ text: String) async {
        await SkyPhoneSpeech.speak(text,locale:speechLocale,speaker:speaker,shared:allowedBackground)
    }

    func interrupt(resume: Bool = true) {
        if realtime, let channel { channel.interrupt(); return }
        speech?.cancel()
        speech = nil
        speaker.stopSpeaking(at:.immediate)
        #if SAUGER_CELLUSE
        skyVoice.stop()
        #endif
        speaking = false
        if resume { listen() }
    }

    private func activityStart() {
        if activity != nil { refreshActivity(); return }
        guard ActivityAuthorizationInfo().areActivitiesEnabled,
              Bundle.main.builtInPlugInsURL.map({ FileManager.default.fileExists(atPath:$0.appendingPathComponent("SkyPhoneActivity.appex").path) }) == true
        else { return }
        do {
            activity = try ActivityKit.Activity.request(attributes:SkyPhoneAttributes(),
                                            content:activityContent)
        } catch { message = "实时活动不可用，请在应用内查看状态。" }
    }

    private var activityContent: ActivityContent<SkyPhoneAttributes.ContentState> {
        let micOn = state == .running && allowedBackground
        let status: String
        if state != .running { status = state.rawValue }
        else if micOn {
            let action = realtime ? "实时语音" : speaking ? "播报中，暂停转写" : listening ? "正在听取" : "暂停转写"
            status = "麦克风开启 · 共享屏幕 · " + action
        } else { status = sharing ? "共享屏幕中" : "等待共享授权" }
        let value = SkyPhoneAttributes.ContentState(voice:micOn,control:native && state == .running,status:status,
            note:noteTitle,preview:nil,unread:unread != nil,help:needsHelp,link:route?.url)
        return ActivityContent(state:value,staleDate:Date().addingTimeInterval(native ? 120 : 3600))
    }

    private func refreshActivity() {
        guard let activity else { return }
        let prior = activityUpdate
        activityUpdate = Task { [weak self] in
            await prior?.value
            guard let self, !Task.isCancelled, self.activity?.id == activity.id else { return }
            // Serialize writes and always use the current session state.
            let content = self.activityContent
            guard activity.content.state != content.state else { return }
            await activity.update(content)
        }
    }

    private func activityEnd() {
        let prior = activityUpdate
        activityUpdate = nil
        if let active = activity {
            Task { await prior?.value; await active.end(nil,dismissalPolicy:.immediate) }
        }
        activity = nil
    }
}

extension SkyPhoneSession {
    func disableBanners() {
        SkyPhoneAlerts.shared.clear()
        _ = SkyNoticeSettings.shared.changeBanners(false)
    }

    private func clearNotes() {
        noteTitle = nil
        needsHelp = false
        unread = nil
        route = nil
        replies = []
        if SkyPresentation.shared.active === self { SkyPhoneAlerts.shared.clear() }
        refreshActivity()
    }

    func openReply(_ url: URL) {
        guard let target = SkyReplyRoute(url), permitsNotice(target),
              let reply = replies.first(where:{ $0.id == target.reply }) else { return }
        showReply?(reply)
        if unread == target.reply { unread = nil; SkyPhoneAlerts.shared.clear(); refreshActivity() }
    }

    func permitsNotice(_ target: SkyReplyRoute) -> Bool {
        state == .running && SkyPresentation.shared.active === self && target == route &&
            target.accepts(lease,replies:replies) && (try? checked(lease)) != nil
    }

    private func addReply(_ text: String, input: String? = nil) {
        let safe = realtimeTurn.redacted(text,key:owner?.connection.key,direct:input)
        let note = SkyNote(safe)
        guard !note.text.isEmpty else { return }
        if note.kind == .progress { message = String(note.text.prefix(180)); return }
        let reply = SkyReply(text:note.text)
        replies = [reply]
        let target = SkyReplyRoute(lease:lease,reply:reply.id)
        route = target
        noteTitle = note.title
        needsHelp = note.kind == .help
        unread = UIApplication.shared.applicationState == .active ? nil : reply.id
        // No legacy persisted history or lock-screen preview on new turns.
        refreshActivity()
        SkyPhoneAlerts.shared.show(note,route:target,preview:nil,enabled:banners)
    }

    private func openRealtime(_ binding: SkyBinding, id: UUID) throws {
        let began = uptime
        let link = SkyRealtimeChannel(owner:binding,control:native,wire:SkyWebSocket()) { [weak self] in
            guard let self, self.lease == id, let app = self.session, self.focused?() === app,
                  SkyPresentation.shared.active === self, self.deviceReady,
                  UIApplication.shared.isProtectedDataAvailable else { throw SkyIssue.changed }
            return try app.skyBinding()
        }
        link.authorized = { SkyPhoneAudio.authorized }
        channel = link
        message = "正在核对实时模型与音频格式，麦克风尚未启动"
        link.played = { [weak self] in self?.duplex?.playedMS ?? 0 }
        link.failed = { [weak self] error in self?.realtimeFailure(error,id:id) }
        link.output = { [weak self] effect in
            guard let self, self.lease == id else { throw CancellationError() }
            switch effect {
            case .probeResult(let ok):
                self.realtimeTurn.clear()
                self.message = ok ? "当前中转站和模型已返回完整文本" : "自测未返回预期文本，已拒绝其他操作。"
            case .discardPending:
                self.realtimeTurn.clear()
                self.working = false
                self.timings.cancel()
                self.counts.cancelled += 1
            case .cancelTool:
                self.realtimeTurn.clear()
                self.message = "操作已打断，未重试"
                self.operation = UUID()
                self.job?.cancel()
                self.job = nil
                self.sharingRun?.cancelTurn()
                self.working = false
                self.timings.cancel()
                #if SAUGER_CELLUSE
                self.endBackground()
                #endif
            case .sent(let bytes):
                self.sentSinceUpdate += bytes
                if self.sentSinceUpdate >= 48_000 {
                    self.timings.sent(self.sentSinceUpdate)
                    self.sentSinceUpdate = 0
                }
            case .ready:
                self.timings.connected(self.uptime - began)
                self.captureAudio(id)
            case .began:
                if !self.realtimeTurn.inProgress {
                    self.realtimeTurn.begin()
                    self.message = "等待模型回复"
                }
                self.counts.requests += 1
                self.working = true
                self.timings.begin(self.uptime)
            case .stopAudio:
                if self.realtimeTurn.inProgress {
                    self.message = self.realtimeTurn.failure?.localizedDescription ?? "已打断，等待新指令"
                    self.realtimeTurn.clear()
                }
                self.duplex?.interrupt()
                self.speaking = false
            case .audio(let packet):
                guard let audio = self.duplex else { throw SkyIssue.recording }
                try audio.play(packet)
                if !self.speaking { self.speaking = true }
            case .usage(let usage):
                self.working = false
                self.timings.end(self.uptime)
                UsageLedger.shared.record(usage,cached:nil,for:UsageKey(endpoint:binding.connection.endpoint.absoluteString,
                                                                         model:binding.connection.model))
            case .reply(let text):
                let final = self.realtimeTurn.finalMessage
                self.message = final
                self.addReply(text)
                if self.realtimeTurn.failure != nil { self.message = final }
                self.realtimeTurn.clear()
            case .audioOnly:
                self.message = self.realtimeTurn.failure?.localizedDescription ?? "已收到语音回复"
                self.realtimeTurn.clear()
            case .control(let call,let text):
                guard self.native, self.listening, !self.working else { throw SkyIssue.invalid }
                self.realtimeTurn.control(text)
                self.send(text,call:call)
            case .write: break
            }
        }
        try link.start()
    }

    private func captureAudio(_ id: UUID) {
        let audio = SkyPhoneAudio()
        duplex = audio
        audio.didFinish = { [weak self] in
            guard let self, self.lease == id else { return }
            self.speaking = false
        }
        capture = Task { [weak self] in
            do {
                let stream = try await audio.begin {
                    guard let self, self.lease == id, self.channel?.state.ready == true,
                          self.foreground else { throw SkyIssue.microphone }
                    _ = try self.checked(id)
                }
                guard let self, self.lease == id else { audio.stop(); return }
                self.allowedBackground = self.sharing
                self.listening = true
                self.message = "实时麦克风已开启，正在向当前中转站发送音频"
                self.lastPacket = self.uptime
                self.health = Task { [weak self] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for:.seconds(1)) } catch { return }
                        guard let self, self.lease == id, let last = self.lastPacket else { return }
                        if self.uptime - last > 3 { self.realtimeFailure(.recording,id:id); return }
                    }
                }
                for try await packet in stream {
                    guard !Task.isCancelled, self.lease == id, let channel = self.channel else { return }
                    self.lastPacket = self.uptime
                    channel.append(packet)
                }
            } catch { self?.realtimeFailure(error as? SkyIssue ?? .recording,id:id) }
        }
    }

    private func realtimeFailure(_ error: SkyIssue, id: UUID) {
        guard lease == id else { return }
        if !realtime && error == .recording {
            let delayed = lastVoiceCheck.map { $0.duration(to:.now) >= .seconds(3) } ?? false
            voiceStopped(mic.problem ?? (delayed ? SkyVoiceStop.suspended : .input).rawValue)
            return
        }
        if !realtime && error == .microphone {
            voiceStopped(SkyVoiceStop.permission.rawValue)
            return
        }
        let previous = realtimeTurn.failure
        if error == .offline || error == .recording { pause(disconnected:true) }
        else { stop() }
        reportError?([previous?.localizedDescription,error.localizedDescription].compactMap { $0 }.joined(separator:" "))
    }
}

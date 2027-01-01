// Compiled by voice_lifecycle.py. No Apple frameworks, microphone, files,
// network, real display, credentials or model are involved.
import Foundation

enum SkyIssue: Error { case microphone, recording, changed, displayExpired }
enum SkyPhoneAudio { static var authorized = true }
enum AVAudioApplication { static func requestRecordPermission() async -> Bool { true } }
enum Grant { case authorized, denied }
struct AVAudioPCMBuffer {}
struct AVAudioTime { var hostTime: UInt64; var isHostTimeValid = true }
typealias AVAudioNodeTapBlock = (AVAudioPCMBuffer, AVAudioTime) -> Void
var ticks: UInt64 = 0
func mach_absolute_time() -> UInt64 { ticks += 1; return ticks }
final class AVAudioSession {
    enum Category { case record, playAndRecord }
    enum Mode { case measurement, `default` }
    enum Option { case allowBluetoothHFP, defaultToSpeaker, notifyOthersOnDeactivation }
    static let shared = AVAudioSession()
    static func sharedInstance() -> AVAudioSession { shared }
    var category = Category.record
    var activations = 0, deactivations = 0
    func setCategory(_ category: Category, mode: Mode, options: [Option]) throws { self.category = category }
    func setActive(_ value: Bool, options: Option? = nil) throws {
        if value { activations += 1 } else { deactivations += 1 }
    }
}
final class AVAudioEngine {
    final class Node {
        func outputFormat(forBus: Int) -> (channelCount: Int, sampleRate: Int) { (1, 48000) }
        func removeTap(onBus: Int) { SkyAudioTap.block = nil }
    }
    static var starts = 0, stops = 0
    static var current: AVAudioEngine?
    let inputNode = Node()
    var isRunning = false
    func prepare() {}
    func start() throws { isRunning = true; Self.current = self; Self.starts += 1 }
    func stop() { isRunning = false; Self.stops += 1 }
}
enum SkyAudioTap {
    static var block: AVAudioNodeTapBlock?
    static func install(_ node: AVAudioEngine.Node, size: Int, format: (Int, Int),
                        block: @escaping AVAudioNodeTapBlock) throws {
        precondition(Self.block == nil)
        Self.block = block
    }
    static func emit(_ stamp: UInt64 = mach_absolute_time()) { block?(AVAudioPCMBuffer(), AVAudioTime(hostTime:stamp)) }
}
final class SFSpeechAudioBufferRecognitionRequest {
    enum Hint { case dictation }
    var requiresOnDeviceRecognition = false, shouldReportPartialResults = false, taskHint = Hint.dictation
    var count = 0, ended = false
    func append(_ buffer: AVAudioPCMBuffer) { precondition(!ended); count += 1 }
    func endAudio() { ended = true }
}
final class SFSpeechRecognitionTask {
    enum State { case running,completed }
    var state = State.running
    var error: Error?
    struct Result {
        struct Words { let formattedString: String }
        let bestTranscription: Words
        let isFinal: Bool
    }
    let request: SFSpeechAudioBufferRecognitionRequest
    let callback: (Result?, Error?) -> Void
    init(_ request: SFSpeechAudioBufferRecognitionRequest, _ callback: @escaping (Result?, Error?) -> Void) {
        self.request = request; self.callback = callback
    }
    func emit(_ words: String, final: Bool = false) {
        callback(Result(bestTranscription:.init(formattedString:words),isFinal:final),nil)
    }
    func fail(_ code: Int) { callback(nil,NSError(domain:"kAFAssistantErrorDomain", code:code)) }
    func cancel() {}
}
final class SFSpeechRecognizer {
    static var current: SFSpeechRecognitionTask!
    static var grant = Grant.authorized
    static func authorizationStatus() -> Grant { grant }
    static func requestAuthorization(_ reply: (Grant) -> Void) { reply(grant) }
    init?(locale: Locale) {}
    var isAvailable = true, supportsOnDeviceRecognition = true
    func recognitionTask(with request: SFSpeechAudioBufferRecognitionRequest,
                         _ callback: @escaping (SFSpeechRecognitionTask.Result?, Error?) -> Void) -> SFSpeechRecognitionTask {
        precondition(request.requiresOnDeviceRecognition)
        Self.current = SFSpeechRecognitionTask(request,callback)
        return Self.current
    }
}
struct AVSpeechSynthesisVoice {
    let language: String
    static func currentLanguageCode() -> String { "zh" }
}
final class AVSpeechUtterance {
    init(string: String) {}
    var voice: AVSpeechSynthesisVoice?
}
enum SkySpeechLanguage { static func playback(_ text: String, selected: String, system: String) -> String { system } }
final class AVSpeechSynthesizer {
    enum Boundary { case immediate }
    var isSpeaking = false, usesApplicationAudioSession = false
    func speak(_ text: AVSpeechUtterance) { precondition(usesApplicationAudioSession); isSpeaking = true }
    func stopSpeaking(at: Boundary) { isSpeaking = false }
}

// APP_AUDIO

@main @MainActor final class VoiceFixture {
    enum State { case running, stopped }
    var state = State.running
    var testingMic = false, starting = false, picking = false, allowedBackground = false
    var foreground = true, sharing = true, voice = true, realtime = false, targetMatches = true
    var working = false, speaking = false, listening = false
    var busy: Bool { state == .running || testingMic || starting }
    var message = "", speechLocale = "", lease = UUID()
    var lastVoiceCheck: ContinuousClock.Instant?, recognitionBegan = ContinuousClock.now
    var silence: Task<Void,Never>?, monitor: Task<Void,Never>?, speech: Task<Void,Never>?
    var reportError: ((String) -> Void)?
    struct Channel { func interrupt() {} }
    struct Sharing { func enteredBackground() {} }
    var sharingRun: Sharing?
    var channel: Channel?
    let mic = SkyPhoneDictation()
    let speaker = AVSpeechSynthesizer()
    var sent: [String] = []
    func revoke() { stop() }
    func pause() { stop() }
    func stop() {
        state = .stopped; lease = UUID(); sharing = false; starting = false; picking = false
        stopMic(); interrupt(resume:false)
    }
    func checked(_ id: UUID) throws {
        try Task.checkCancellation()
        try checkVoiceContinuity()
        guard id == lease, targetMatches, sharing, mic.authorized else { throw SkyIssue.changed }
    }
    func issue(_ error: Error) -> SkyIssue { error as? SkyIssue ?? .changed }
    func send(_ text: String) {
        do { try checked(lease) } catch { stop(); return }
        holdMicForReply(); interrupt(resume:false); working = true
        sent.append(text)
    }

    // APP_METHODS

    static func wait(_ ms: Int = 250) async throws { try await Task.sleep(for:.milliseconds(ms)) }
    static func main() async throws {
        let audio = AVAudioSession.shared
        for phase in ["consent","picker","unready","unauthorized","background"] {
            let p = VoiceFixture()
            p.starting = phase == "consent"; p.picking = phase == "picker"
            if phase == "unauthorized" { SFSpeechRecognizer.grant = .denied; p.listen(); SFSpeechRecognizer.grant = .authorized }
            p.foreground = false
            if phase == "background" { p.listen() }
            p.enteredBackground()
            precondition(!p.busy && audio.activations == 0)
        }
        print("PASS no start while pending, denied, unready or already in background")

        let queued = VoiceFixture()
        queued.sharingRun = Sharing()
        queued.working = true
        queued.allowedBackground = true
        queued.enteredBackground()
        precondition(!queued.busy && queued.sent.isEmpty && queued.message.contains("待处理指令"))

        let p = VoiceFixture()
        p.listen()
        let first = SFSpeechRecognizer.current!
        p.foreground = false; p.enteredBackground()
        SkyAudioTap.emit()
        precondition(p.listening && p.mic.running && first.request.count == 1)
        first.emit("discard")
        first.emit("",final:true)
        try await wait()
        precondition(first.request.ended && !p.sent.contains("discard") && p.mic.listening)
        SFSpeechRecognizer.current.fail(1110)
        try await wait()
        let empty = SFSpeechRecognizer.current!
        p.recognitionBegan = .now - .seconds(56)
        try await wait()
        precondition(empty.request.ended && p.mic.listening && p.sent.isEmpty)
        print("PASS background, empty final, no speech and 55-second recognition rollover")

        for turn in 1...3 {
            let task = SFSpeechRecognizer.current!
            SkyAudioTap.emit()
            task.emit("turn-\(turn)",final:turn != 2)
            if turn == 1 { p.recognitionBegan = .now - .seconds(55) }
            try await wait(1250)
            precondition(p.working && !p.listening && p.mic.running && p.sent.count == turn)
            precondition(p.sent.last == "turn-\(turn)" && task.request.ended)
            SkyAudioTap.emit()
            precondition(task.request.count == 1)
            p.enteredBackground()
            p.working = false
            let late = mach_absolute_time()
            if turn == 2 { p.listen() }
            else {
                p.speak("reply"); try await wait(40)
                precondition(p.speaker.isSpeaking && !p.listening && p.mic.running)
                SkyAudioTap.emit()
                p.enteredBackground()
                if turn == 3 { p.interrupt() } else { p.speaker.isSpeaking = false }
                try await wait(150)
            }
            task.emit("stale",final:true)
            SkyAudioTap.emit(late)
            precondition(SFSpeechRecognizer.current.request.count == 0)
            precondition(p.listening && p.mic.running && audio.activations == 1 && audio.deactivations == 0)
        }
        p.foreground = true
        p.listen()
        precondition(AVAudioEngine.starts == 1 && AVAudioEngine.stops == 0)
        p.stop()
        precondition(audio.deactivations == 1 && SkyAudioTap.block == nil)
        print("PASS three turns, final and partial, speech, barge-in, return, one engine and one activation")

        let reasons: [String:SkyVoiceStop] = ["lock":.locked, "interruption":.interrupted, "permission":.permission,
            "engine":.input, "recognizer":.recognition, "delayed error":.recognition, "suspension":.suspended]
        for cause in ["stop","lock","interruption","target","share","permission","engine","recognizer","delayed error","suspension"] {
            let s = VoiceFixture()
            s.listen(); s.foreground = false; s.enteredBackground()
            let old = SFSpeechRecognizer.current!
            old.emit("must never send")
            try await wait(20)
            switch cause {
            case "lock": s.protectedDataLost()
            case "interruption": s.audioInterrupted()
            case "target": s.targetMatches = false
            case "share": s.sharing = false
            case "permission": SkyPhoneAudio.authorized = false
            case "engine": AVAudioEngine.current!.isRunning = false
            case "recognizer": old.fail(1107)
            case "delayed error": old.state = .completed
            case "suspension": s.lastVoiceCheck = .now - .seconds(4)
            default: s.stop()
            }
            if cause != "delayed error" { old.emit("late",final:true) }
            try await wait(1250)
            SkyPhoneAudio.authorized = true
            s.foreground = true; s.listen()
            precondition(s.sent.isEmpty && !s.busy && !s.mic.running && !s.allowedBackground)
            if let reason = reasons[cause] { precondition(s.message == reason.rawValue) }
            precondition(audio.activations == audio.deactivations)
        }
        print("PASS stop, lock, interruption, target, sharing, grant, engine, speech service and suspension")
        let stopped = VoiceFixture()
        stopped.listen(); stopped.speak("reply")
        try await wait(40)
        precondition(stopped.speaker.isSpeaking)
        stopped.audioInterrupted()
        try await wait()
        precondition(!stopped.speaker.isSpeaking && !stopped.listening && !stopped.mic.running)
        print("PASS interruption during playback cannot start another turn")
        let silent = VoiceFixture()
        silent.listen()
        SkyAudioTap.emit()
        silent.foreground = false
        silent.enteredBackground()
        try await wait(3400)
        precondition(silent.message == SkyVoiceStop.input.rawValue && !silent.busy && !silent.mic.running)
        print("PASS stalled hardware input stops even if the engine still reports running")
        let test = VoiceFixture()
        test.state = .stopped; test.testingMic = true; test.listen(test:true)
        precondition(test.listening && !test.allowedBackground && audio.category == .record)
        test.foreground = false; test.enteredBackground()
        precondition(!test.busy && test.sent.isEmpty && audio.activations == audio.deactivations)
        print("PASS foreground-only microphone test")
    }
}

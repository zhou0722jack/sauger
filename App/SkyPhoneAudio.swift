@preconcurrency import AVFAudio
@preconcurrency import Speech
import Foundation
import SwiftUI

private enum SkyAudioTap {
    static func install(_ input: AVAudioInputNode, size: AVAudioFrameCount, format: AVAudioFormat,
                        block: @escaping AVAudioNodeTapBlock) throws {
        #if canImport(AVFAudio, _version: 794)
        if #available(iOS 27, *) {
            try input.installAudioTap(onBus:0,bufferSize:size,format:format) { buffer, time in
                block(AVAudioPCMBuffer(copying:buffer),time)
            }
        } else {
            input.installTap(onBus:0,bufferSize:size,format:format,block:block)
        }
        #else
        input.installTap(onBus:0,bufferSize:size,format:format,block:block)
        #endif
    }
}

/// Each generation owns one audio engine. The realtime thread produces bounded
/// PCM packets only. Network operations and permission checks run on MainActor.
@MainActor final class SkyPhoneAudio {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var stream: AsyncThrowingStream<Data,Error>.Continuation?
    private var generation = UUID()
    private var playback = UUID()
    private var queued = 0
    private var played = 0
    private var beforeBatch = 0
    private var ownsSession = false
    private var tapped = false
    var didFinish: (() -> Void)?
    static var authorized: Bool {
        AVAudioApplication.shared.recordPermission == .granted && !AVAudioApplication.shared.isInputMuted
    }

    var playedMS: Int {
        // Include the audible part of the current packet, without counting
        // hardware latency or more than was actually scheduled.
        guard queued > 0, player.isPlaying, let render = player.lastRenderTime,
              let time = player.playerTime(forNodeTime:render), time.sampleRate > 0 else { return played / 48 }
        let seconds = Double(time.sampleTime) / time.sampleRate - player.outputPresentationLatency
        guard seconds.isFinite else { return played / 48 }
        return max(played / 48, min((played + queued) / 48, beforeBatch / 48 + Int(seconds * 1000)))
    }

    func begin(check: () throws -> Void) async throws -> AsyncThrowingStream<Data,Error> {
        let id = generation
        guard Self.authorized else { throw SkyIssue.microphone }
        try Task.checkCancellation()
        guard generation == id else { throw CancellationError() }
        try check()
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord,mode:.voiceChat,options:[.defaultToSpeaker,.allowBluetoothHFP])
            try session.setActive(true)
            ownsSession = true
            let input = engine.inputNode
            try input.setVoiceProcessingEnabled(true)
            let source = input.outputFormat(forBus:0)
            guard source.sampleRate > 0, source.channelCount > 0,
                  let pcm = AVAudioFormat(commonFormat:.pcmFormatInt16,sampleRate:24000,channels:1,interleaved:true),
                  let converter = AVAudioConverter(from:source,to:pcm),
                  let output = AVAudioFormat(standardFormatWithSampleRate:24000,channels:1)
            else { throw SkyIssue.recording }
            engine.attach(player)
            #if canImport(AVFAudio, _version: 794)
            if #available(iOS 27, *) {
                try engine.connectNode(player,to:engine.mainMixerNode,format:output)
            } else {
                engine.connect(player,to:engine.mainMixerNode,format:output)
            }
            #else
            engine.connect(player,to:engine.mainMixerNode,format:output)
            #endif
            let (packets,continuation) = AsyncThrowingStream<Data,Error>.makeStream(bufferingPolicy:.bufferingOldest(8))
            stream = continuation
            try SkyAudioTap.install(input,size:2048,format:source,block:Self.capture(converter,pcm,continuation))
            tapped = true
            engine.prepare()
            try check()
            guard Self.authorized else { throw SkyIssue.microphone }
            try engine.start()
            return packets
        } catch {
            stop()
            throw error as? SkyIssue ?? .recording
        }
    }

    private nonisolated static func capture(_ converter: AVAudioConverter, _ format: AVAudioFormat,
                                            _ sink: AsyncThrowingStream<Data,Error>.Continuation) -> AVAudioNodeTapBlock {
        { buffer, _ in
            let frames = ceil(Double(buffer.frameLength) * 24000 / buffer.format.sampleRate) + 64
            guard frames > 0, frames < 48_000,
                  let out = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:AVAudioFrameCount(frames)) else {
                sink.finish(throwing:SkyIssue.recording)
                return
            }
            var consumed = false
            var error: NSError?
            let status = converter.convert(to:out,error:&error) { _, result in
                if consumed { result.pointee = .noDataNow; return nil }
                consumed = true
                result.pointee = .haveData
                return buffer
            }
            guard status != .error, let samples = out.int16ChannelData?[0] else {
                sink.finish(throwing:SkyIssue.recording)
                return
            }
            guard out.frameLength > 0 else { return }
            if case .dropped = sink.yield(Data(bytes:samples,count:Int(out.frameLength)*2)) {
                sink.finish(throwing:SkyIssue.recording)
            }
        }
    }

    func play(_ data: Data) throws {
        guard Self.authorized else { throw SkyIssue.microphone }
        guard engine.isRunning, !data.isEmpty, data.count.isMultiple(of:2), queued + data.count <= 48_000 * 60,
              let format = AVAudioFormat(standardFormatWithSampleRate:24000,channels:1),
              let buffer = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:AVAudioFrameCount(data.count/2)),
              let channel = buffer.floatChannelData?[0] else { throw SkyIssue.recording }
        buffer.frameLength = buffer.frameCapacity
        data.withUnsafeBytes { (bytes:UnsafeRawBufferPointer) in
            for i in 0..<Int(buffer.frameLength) {
                channel[i] = Float(Int16(littleEndian:bytes.loadUnaligned(fromByteOffset:2*i,as:Int16.self))) / 32768
            }
        }
        let token = playback, count = data.count
        queued += count
        player.scheduleBuffer(buffer,completionCallbackType:.dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.playback == token else { return }
                self.played += count
                self.queued -= count
                if self.queued == 0 {
                    // A starved player keeps advancing through silence.
                    // Reset its clock before the next arriving batch.
                    self.player.stop()
                    self.beforeBatch = self.played
                    self.didFinish?()
                }
            }
        }
        if !player.isPlaying {
            #if canImport(AVFAudio, _version: 794)
            if #available(iOS 27, *) { try player.playAudio() }
            else { player.play() }
            #else
            player.play()
            #endif
        }
    }

    func interrupt() {
        playback = UUID()
        if player.engine != nil { player.stop() }
        played = 0
        beforeBatch = 0
        queued = 0
    }

    func stop() {
        generation = UUID()
        stream?.finish()
        stream = nil
        interrupt()
        if tapped { engine.inputNode.removeTap(onBus:0); tapped = false }
        engine.stop()
        if ownsSession {
            try? AVAudioSession.sharedInstance().setActive(false,options:.notifyOthersOnDeactivation)
            ownsSession = false
        }
    }
}

/// Only these fixed voice diagnostics can be shown after a background stop.
enum SkyVoiceStop: String {
    case pending = "切到后台时尚未完成授权或选屏，已取消启动。请回到前台重新开启。"
    case unready = "切到后台前麦克风尚未就绪，已停止。请在前台重新开启。"
    case interrupted = "系统中断了音频会话，麦克风已关闭。请在前台重新开启。"
    case locked = "设备锁定或受保护数据不可用，已停止共享和语音。请解锁后重新开启。"
    case permission = "麦克风已静音或语音权限不可用，已停止。请检查权限后重新开启。"
    case recognition = "本机识别中断，已丢弃未完成的指令。请重新开启。"
    case input = "麦克风输入已中断，已停止。请检查音频设备后重新开启。"
    case suspended = "语音会话长时间未执行，可能已被系统挂起。已停止，请重新开启。"
    case tooLong = "单次语音过长，已丢弃未完成的指令。请重新开启。"
    case language = "当前语言不支持本机识别或资源未就绪。请切换语言或使用文字。"
}

/// A tap belongs to one engine, never to a recognition task. No PCM is queued
/// across turns. Detach before endAudio so a late callback cannot append to a
/// finished request or feed a reply back as a command.
private final class SkySpeechInput: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var since: UInt64 = 0
    private var last: ContinuousClock.Instant?
    private var gap = false

    var continuous: Bool {
        lock.withLock {
            guard let last else { return false }
            return !gap && last.duration(to:.now) < .seconds(3)
        }
    }

    func route(to next: SFSpeechAudioBufferRecognitionRequest?) {
        lock.withLock {
            since = mach_absolute_time()
            if last == nil, next != nil { last = .now }
            request = next
        }
    }

    func append(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime) {
        guard lock.try() else { return }
        defer { lock.unlock() }
        guard time.isHostTimeValid, time.hostTime >= since else { return }
        let now = ContinuousClock.now
        if let last, last.duration(to:now) >= .seconds(3) { gap = true }
        last = now
        guard !gap, let request else { return }
        request.append(buffer)
    }
}

/// Only the approved foreground start opens the input device. A new speech
/// request within that conversation must reuse the very same live engine.
@MainActor final class SkyPhoneDictation {
    private var token: UUID?
    private var engine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognition: SFSpeechRecognitionTask?
    private var recognizer: SFSpeechRecognizer?
    private var input: SkySpeechInput?
    private var ownedCategory: AVAudioSession.Category?
    private(set) var problem: String?
    var listening: Bool { token != nil }
    var canSubmit: Bool {
        // A terminal error can arrive before the callback reaches MainActor.
        // A valid final has already detached its task.
        guard let recognition else { return problem == nil }
        return recognition.state == .running && recognition.error == nil
    }
    var running: Bool {
        ownedCategory == .playAndRecord && engine?.isRunning == true && input?.continuous == true &&
            AVAudioSession.sharedInstance().category == .playAndRecord
    }
    var authorized: Bool {
        SkyPhoneAudio.authorized && SFSpeechRecognizer.authorizationStatus() == .authorized
    }

    static func authorize(local: Bool) async throws {
        try Task.checkCancellation()
        if local {
            let permission = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning:$0) }
            }
            try Task.checkCancellation()
            guard permission == .authorized else { throw SkyIssue.microphone }
        }
        guard await AVAudioApplication.requestRecordPermission() else { throw SkyIssue.microphone }
        try Task.checkCancellation()
        guard SkyPhoneAudio.authorized else { throw SkyIssue.microphone }
    }

    func start(locale: String, test: Bool, continuing: Bool, check: @MainActor () throws -> Void,
               onText: @escaping (String) -> Void) {
        guard token == nil else { return }
        problem = nil
        let id = UUID()
        token = id
        guard authorized else {
            fail(test ? "请检查麦克风、系统静音和语音识别权限。" : SkyVoiceStop.permission.rawValue)
            return
        }
        let language = locale.isEmpty ? Locale.current : Locale(identifier:locale)
        guard let recognizer = SFSpeechRecognizer(locale:language), recognizer.isAvailable,
              recognizer.supportsOnDeviceRecognition else {
            fail(SkyVoiceStop.language.rawValue)
            return
        }
        do {
            try check()
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.requiresOnDeviceRecognition = true
            request.shouldReportPartialResults = true
            request.taskHint = .dictation
            self.request = request
            self.recognizer = recognizer
            if continuing {
                guard !test, running else { throw SkyIssue.recording }
            } else {
                guard ownedCategory == nil else { throw SkyIssue.recording }
                let audio = AVAudioSession.sharedInstance()
                if test {
                    try audio.setCategory(.record,mode:.measurement,options:[.allowBluetoothHFP])
                } else {
                    try audio.setCategory(.playAndRecord,mode:.default,options:[.defaultToSpeaker,.allowBluetoothHFP])
                }
                try audio.setActive(true)
                ownedCategory = test ? .record : .playAndRecord
                let engine = AVAudioEngine()
                let node = engine.inputNode
                let format = node.outputFormat(forBus:0)
                guard format.channelCount > 0, format.sampleRate > 0 else { throw SkyIssue.recording }
                if test {
                    try SkyAudioTap.install(node,size:1024,format:format,block:Self.testRecorder(request))
                } else {
                    let feed = SkySpeechInput()
                    try SkyAudioTap.install(node,size:1024,format:format,block:Self.record(feed))
                    input = feed
                }
                self.engine = engine
            }
            recognition = recognizer.recognitionTask(with:request) { [weak self] result,error in
                let words = result?.bestTranscription.formattedString.trimmingCharacters(in:.whitespacesAndNewlines)
                let final = result?.isFinal == true
                let failure = error as NSError?
                // SFSpeechRecognitionTask.h documents 1110 as no speech.
                // Cancellation, lost services and authorization errors are terminal.
                let empty = !test && failure?.domain == "kAFAssistantErrorDomain" && failure?.code == 1110
                Task { @MainActor in
                    guard let self, self.token == id else { return }
                    guard self.authorized, failure == nil || empty else {
                        self.fail(test ? "本机识别中断，未发送未完成的指令。请检查权限后重试。" :
                            (self.authorized ? SkyVoiceStop.recognition : .permission).rawValue)
                        return
                    }
                    if final || empty {
                        if test { self.stop() } else { self.endRecognition() }
                        onText(empty ? "" : words ?? "")
                    } else if let words, !words.isEmpty { onText(words) }
                }
            }
            guard let engine else { throw SkyIssue.recording }
            if !continuing { engine.prepare() }
            try check()
            guard authorized else { throw SkyIssue.microphone }
            input?.route(to:request)
            if !continuing { try engine.start() }
        } catch { fail((error as? SkyIssue ?? .recording).localizedDescription) }
    }

    private nonisolated static func record(_ input: SkySpeechInput) -> AVAudioNodeTapBlock {
        { buffer,time in input.append(buffer,at:time) }
    }

    private nonisolated static func testRecorder(_ request: SFSpeechAudioBufferRecognitionRequest) -> AVAudioNodeTapBlock {
        { buffer,_ in request.append(buffer) }
    }

    private func fail(_ message: String) {
        problem = message
        stop()
    }

    func endRecognition() {
        token = nil
        input?.route(to:nil)
        request?.endAudio()
        request = nil
        recognition?.cancel()
        recognition = nil
        recognizer = nil
    }

    func stop() {
        token = nil
        input?.route(to:nil)
        engine?.inputNode.removeTap(onBus:0)
        engine?.stop()
        engine = nil
        input = nil
        endRecognition()
        if let expected = ownedCategory {
            let session = AVAudioSession.sharedInstance()
            // Ordinary dictation can take over the shared audio session.
            if session.category == expected {
                try? session.setActive(false,options:.notifyOthersOnDeactivation)
            }
            ownedCategory = nil
        }
    }
}

@MainActor enum SkyPhoneSpeech {
    static func supportsSkyVoice(_ text: String, locale: String) -> Bool {
        let system = AVSpeechSynthesisVoice.currentLanguageCode()
        let code = String(SkySpeechLanguage.playback(text,selected:locale,system:system).prefix(2))
        return ["en","fr","es","hi"].contains(code) && code == Locale.current.language.languageCode?.identifier
    }

    static func speak(_ text: String, locale: String, speaker: AVSpeechSynthesizer, shared: Bool) async {
        guard !Task.isCancelled, !text.isEmpty else { return }
        let value = AVSpeechUtterance(string:text)
        let language = SkySpeechLanguage.playback(text, selected:locale, system:AVSpeechSynthesisVoice.currentLanguageCode())
        value.voice = AVSpeechSynthesisVoice(language:language)
        speaker.usesApplicationAudioSession = shared
        speaker.speak(value)
        repeat {
            do { try await Task.sleep(for:.milliseconds(80)) } catch { return }
        } while speaker.isSpeaking
    }
}

struct SkyPhoneVoiceOptions: View {
    @ObservedObject var phone: SkyPhoneSession

    private enum Mode: String, CaseIterable {
        case local = "本机识别", realtime = "实时语音", text = "仅文字"
    }
    private var mode: Binding<Mode> {
        Binding(get:{ phone.realtime ? .realtime : phone.voice ? .local : .text },set:{ value in
            phone.realtime = value == .realtime
            phone.voice = value == .local
            if value == .text { phone.readAloud = false }
        })
    }

    var body: some View {
        Section("输入方式") {
            Picker("输入方式",selection:mode) {
                ForEach(Mode.allCases,id:\.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).accessibilityIdentifier("skyphone-voice-mode")
            if phone.realtime {
                Text("通过当前中转站的 WSS 连接持续发送麦克风音频，播放当前模型的语音。说话或点按打断可停止回复。中转站不支持实时语音时，可停止后选择本机识别。")
            } else if phone.voice {
                Text("在本机识别，停顿后向当前模型发送文字。处理和播报时暂停听写，结束或打断后继续。原始音频不上传。")
            } else {
                Text("不会开启麦克风。可手动输入指令并选择是否播报回复。")
            }
            if !phone.realtime {
                Picker("本机语音语言",selection:$phone.speechLocale) {
                    Text("跟随系统").tag("")
                    Text("普通话（简体）").tag("zh-CN")
                    Text("粤语（香港）").tag("zh-HK")
                    Text("国语（繁体）").tag("zh-TW")
                    Text("英语（美国）").tag("en-US")
                }
                Toggle("本机播报回复",isOn:$phone.readAloud)
                #if SAUGER_CELLUSE
                if phone.readAloud { SkyVoiceOptions(phone:phone,voice:phone.skyVoice) }
                #endif
            }
        }.disabled(phone.state != .stopped || phone.busy)
        Section("本机语音测试") {
            if phone.testingMic {
                Button("取消测试") { phone.cancelMicTest() }
            } else {
                Button("测试麦克风和本机识别") { phone.micTest() }
                    .disabled(phone.state != .stopped || phone.busy)
            }
            Text("测试内容不会发送。需要系统麦克风与语音识别权限，实时语音本身仅需麦克风权限。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}

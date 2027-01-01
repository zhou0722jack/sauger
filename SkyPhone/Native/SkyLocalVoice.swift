import AVFAudio
import SwiftUI
import SkyVoice

@MainActor final class SkyLocalVoice: ObservableObject {
    private let folder = URL.applicationSupportDirectory.appendingPathComponent("SkyPhoneVoice")
    private lazy var voice = ReplyVoice(folder)
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var download: Task<Void,Never>?
    @Published private(set) var ready = false
    @Published private(set) var progress: Double?
    @Published private(set) var failed = false

    init() { ready = VoiceFiles.complete(in:folder) }

    func prepare() {
        guard download == nil else { return }
        progress = 0
        failed = false
        download = Task { [self] in
            defer { progress = nil; download = nil }
            do {
                try await VoiceFiles.download(to:folder) { [weak self] value in
                    Task { @MainActor in
                        if self?.download != nil { self?.progress = value }
                    }
                }
                ready = VoiceFiles.complete(in:folder)
            } catch { failed = true }
        }
    }

    func play(_ text: String) async throws {
        guard ready, let language = Locale.current.language.languageCode?.identifier, ReplyVoice.speaks(language) else {
            throw SkyIssue.unsupported
        }
        let samples = try await voice.sound(for:text,language:language)
        try Task.checkCancellation()
        guard !samples.isEmpty, samples.count < 24_000 * 120,
              let format = AVAudioFormat(standardFormatWithSampleRate:ReplyVoice.sampleRate,channels:1),
              let buffer = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { throw SkyIssue.unsupported }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { values in
            if let base = values.baseAddress { channel.update(from:base,count:samples.count) }
        }
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playback,mode:.spokenAudio)
        try audio.setActive(true)
        defer { stop() }
        if player.engine == nil {
            engine.attach(player)
            engine.connect(player,to:engine.mainMixerNode,format:format)
        }
        try engine.start()
        player.scheduleBuffer(buffer,completionHandler:nil)
        player.play()
        try await Task.sleep(for:.seconds(Double(samples.count)/ReplyVoice.sampleRate + 0.2))
    }

    func stop() {
        if engine.isRunning {
            player.stop()
            engine.stop()
            try? AVAudioSession.sharedInstance().setActive(false,options:.notifyOthersOnDeactivation)
        }
    }
}

struct SkyVoiceOptions: View {
    @ObservedObject var phone: SkyPhoneSession
    @ObservedObject var voice: SkyLocalVoice

    var body: some View {
        if voice.ready {
            Toggle("使用 SkyVoice 本机语音（英、法、西、印地语）",isOn:$phone.useSkyVoice)
        } else if let value = voice.progress {
            ProgressView(value:value)
        } else {
            Button("从 Hugging Face 下载 SkyVoice 本机语音包（\(VoiceFiles.bytes / 1_000_000) MB）") { voice.prepare() }
            if voice.failed { Text("语音包下载或校验失败。") }
        }
    }
}

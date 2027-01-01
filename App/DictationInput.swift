import SwiftUI
import UIKit
import AVFAudio
import Speech

/// Short, user-initiated dictation. Only the editable text enters the composer.
@MainActor
final class DictationInput: ObservableObject {
    @Published private(set) var listening = false
    @Published private(set) var problem: String?
    private var run: UUID?
    private var engine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognition: SFSpeechRecognitionTask?
    private var recognizer: SFSpeechRecognizer?
    private var permission: Task<Void,Never>?
    private var ownsSession = false

    func start(onText: @escaping (String) -> Void) {
        guard run == nil else { return }
        problem = nil
        let id = UUID()
        run = id
        listening = true
        permission = Task { [weak self] in
            await SaugerStartupPermissions.shared.prepare()
            guard let self, self.run == id, !Task.isCancelled else { return }
            guard UIApplication.shared.applicationState == .active,
                  UIApplication.shared.isProtectedDataAvailable else {
                self.fail("请在解锁并回到前台后重新开始听写。")
                return
            }
            guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
                self.fail("请在系统设置中允许 Sauger 使用语音识别。")
                return
            }
            guard AVAudioApplication.shared.recordPermission == .granted else {
                self.fail("请在系统设置中允许 Sauger 使用麦克风。")
                return
            }
            self.begin(id,onText:onText)
        }
    }

    private func begin(_ id:UUID,onText:@escaping (String)->Void) {
        guard let recognizer = SFSpeechRecognizer(locale:Locale.current), recognizer.isAvailable,
              recognizer.supportsOnDeviceRecognition else {
            fail("当前设备或语言不支持本机语音识别，可使用系统键盘听写。")
            return
        }
        do {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.record,mode:.measurement)
            try audio.setActive(true)
            ownsSession = true
            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus:0)
            guard format.channelCount > 0, format.sampleRate > 0 else {
                fail("没有可用的音频输入。")
                return
            }
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.requiresOnDeviceRecognition = true
            request.shouldReportPartialResults = true
            self.request = request
            self.recognizer = recognizer
            self.engine = engine
            input.installTap(onBus:0,bufferSize:1024,format:format,block:Self.recorder(request))
            recognition = recognizer.recognitionTask(with:request) { [weak self] result,error in
                let transcript = result?.bestTranscription.formattedString
                let done = result?.isFinal == true
                let failed = error != nil
                Task { @MainActor in
                    guard let self, self.run == id else { return }
                    if let transcript { onText(transcript) }
                    if done { self.stop() }
                    else if failed { self.fail("语音识别已停止，请检查麦克风或稍后再试。") }
                }
            }
            engine.prepare()
            try engine.start()
        } catch { fail("麦克风启动失败，请稍后重试。") }
    }

    private nonisolated static func recorder(_ request:SFSpeechAudioBufferRecognitionRequest) -> AVAudioNodeTapBlock {
        { buffer,_ in request.append(buffer) }
    }

    private func fail(_ message:String) {
        problem = message
        stop()
    }

    func stop() {
        guard run != nil else { return }
        run = nil
        permission?.cancel()
        permission = nil
        engine?.stop()
        engine?.inputNode.removeTap(onBus:0)
        engine = nil
        request?.endAudio()
        recognition?.cancel()
        request = nil
        recognition = nil
        recognizer = nil
        if ownsSession {
            try? AVAudioSession.sharedInstance().setActive(false,options:.notifyOthersOnDeactivation)
            ownsSession = false
        }
        listening = false
    }
}

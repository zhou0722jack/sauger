#if !DEBUG
#error("SkyPhone Debug must be compiled in Debug configuration.")
#endif
import SwiftUI
import AVFAudio

@main
struct ControlDebugApp: App {
    @StateObject private var phone = SkyPhoneSession()
    var body: some Scene {
        WindowGroup { ControlPage(phone:phone,device:phone.device) }
    }
}

private struct ControlPage: View {
    @ObservedObject var phone: SkyPhoneSession
    @ObservedObject var device: SkyNativeDevice
    @Environment(\.scenePhase) private var scene
    @State private var editing = false
    @State private var forgetting = false
    @State private var host = DisplayHost()
    @State private var checkConsent = DisplayConsent<DisplayCheck>()
    @State private var command = ""
    @State private var position = CGPoint(x:1,y:0.76)
    @FocusState private var typing: Bool

    private var connected: Bool { device.ready || device.closing || !device.canForget }
    private var mayStart: Bool { phone.model != nil && (phone.mode.controls ? device.ready : !connected) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label(phone.idle ? device.statusText : phone.note,
                          systemImage:phone.sharing ? "rectangle.inset.filled.and.person.filled" :
                            device.ready ? "checkmark.circle.fill" : "iphone.and.arrow.forward")
                        .foregroundStyle(phone.sharing ? Color.red : device.ready ? .green : .primary)
                    if device.ready || !device.canForget || device.temporaryError != nil {
                        Text(device.status.diagnostic).font(.footnote.monospacedDigit())
                    }
                    if phone.idle && !phone.note.isEmpty && device.ready { Text(phone.note).font(.callout) }
                    if let error = phone.issue { copyError(error) }
                    if !phone.idle || connected {
                        Button("停止并撤销本次授权",role:.destructive) { stop() }
                    }
                }
                if phone.idle {
                    setup
                    settings
                } else if phone.phase == .consent, let token = phone.ticket, let model = phone.model {
                    confirmation(token,phone.permission,model)
                } else if phone.sharing {
                    controls
                }
                Color.clear.frame(height:62).listRowBackground(Color.clear).accessibilityHidden(true)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("SkyPhone Debug")
            .navigationBarTitleDisplayMode(.inline)
            .overlay { ball }
        }
        .background { DisplayAnchor(host:host) }
        .disabled(checkConsent.pending != nil)
        .accessibilityHidden(checkConsent.pending != nil)
        .overlay {
            if checkConsent.pending != nil { checkPrompt }
        }
        .task(id:checkConsent.token) {
            guard let token = checkConsent.token, let check = checkConsent.pending else { return }
            await check.start(device) {
                checkConsent.valid(token,active:scene == .active && phone.sceneActive && phone.idle)
            }
            if checkConsent.token == token { checkConsent.cancel() }
        }
        .onDisappear { cancelCheck() }
        .sheet(isPresented:$editing) { ModelEditor(phone:phone) }
        .onChange(of:scene,initial:true) { _, phase in
            phone.sceneActive = phase == .active
            if phase != .active { cancelCheck() }
            if phase == .background {
                typing = false
                command = ""
                editing = false
                forgetting = false
                phone.enteredBackground()
            }
        }
        .onChange(of:phone.phase) { _, phase in if phase != .sharing { command = "" } }
        .onReceive(NotificationCenter.default.publisher(for:UIApplication.willResignActiveNotification)) { _ in
            cancelCheck()
        }
        .onReceive(NotificationCenter.default.publisher(for:UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            cancelCheck(.locked)
            editing = false
            command = ""
            phone.lock()
        }
        .onReceive(NotificationCenter.default.publisher(for:AVAudioSession.interruptionNotification)) { _ in phone.interrupted() }
        .onReceive(NotificationCenter.default.publisher(for:AVAudioSession.mediaServicesWereLostNotification)) { _ in phone.interrupted() }
        .onReceive(NotificationCenter.default.publisher(for:UIScene.didDisconnectNotification)) { _ in
            cancelCheck()
            phone.lock()
        }
    }

    private func cancelCheck(_ reason: SkyInspectionIssue = .foreground) {
        checkConsent.cancel()
        if device.inspecting { device.stopInspection(reason) }
    }

    // Keep permission and Cancel in the initiating window. No sheet, action
    // sheet or iPad popover has to surrender focus before the first sample.
    private var checkPrompt: some View {
        ZStack {
            Color.black.opacity(0.35).ignoresSafeArea()
            VStack(spacing:16) {
                if checkConsent.token == nil {
                    Text("允许读取本人设备的两张测试画面？").font(.headline)
                    Text("仅在前台本地核对随机图案，完成即断开。不会启用触控、共享或发送给模型。请先隐藏敏感内容。")
                    Button("允许本次画面自检") {
                        guard scene == .active, phone.sceneActive, phone.idle, device.canForget,
                              checkConsent.allow() else { cancelCheck(); return }
                        phone.resetMessages()
                    }.buttonStyle(.borderedProminent)
                } else {
                    Text("等待全屏布局稳定")
                }
                Button("取消",role:.cancel) { cancelCheck(.cancelled) }.buttonStyle(.bordered)
            }
            .padding(24).frame(maxWidth:380)
            .background(.regularMaterial,in:RoundedRectangle(cornerRadius:20))
            .padding()
        }
    }

    @ViewBuilder private var setup: some View {
        Section("1 · 本机连接与自检") {
            SkyLoopbackToggle().disabled(connected)
            Text("已有外部回环可直接使用。请保持解锁、全屏和正向竖屏，iPad 也支持左右横屏。测试版使用独立钥匙串，首次使用需重新配对或导入。")
                .font(.footnote).foregroundStyle(.secondary)
            SkyNativeControls(device:device,phone:phone)
                .id(resetID)
            if device.ready {
                Button("复核两帧与输入就绪") { phone.checkLocal() }
                Text("仅在本机核对新画面与输入状态，不触控、不录音、不请求模型。").font(.footnote)
            } else if device.canForget {
                Button("仅自检本人设备画面") {
                    checkConsent.request(DisplayCheck(host:host))
                }
                Text("已有配对但缺少背光和活动字段时，请选择画面自检。通过仅表示两张画面匹配，不代表触控就绪。")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("连接本机并检查首帧与输入") {
                    phone.resetMessages()
                    device.connect()
                }
                Button("清除此测试版的本机配对",role:.destructive) { forgetting = true }
                    .confirmationDialog("仅删除测试版钥匙串中的本机配对？",isPresented:$forgetting,titleVisibility:.visible) {
                        Button("删除配对",role:.destructive) { device.clearError(); device.forget() }
                    }
            }
        }
    }

    @State private var resetID = UUID()
    @ViewBuilder private var settings: some View {
        Section("2 · 指令与授权") {
            Button { editing = true } label: {
                LabeledContent("模型配置",value:phone.model?.model ?? "未配置")
            }
            Picker("模式",selection:$phone.mode) {
                ForEach(SkyPhoneMode.allCases,id:\.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            Toggle("连续语音指令",isOn:$phone.voice)
            Text("文字始终可用。语音采用系统当前语言在本机识别。仅共享时请先断开本机，混合操控需先连接。")
                .font(.footnote).foregroundStyle(.secondary)
            Button("开始\(phone.mode.rawValue)") { phone.requestStart() }
                .disabled(!mayStart)
        }
        if device.ready && phone.mode.controls { SkyNativeAccessView(access:device.access) }
    }

    private func confirmation(_ token: UUID, _ step: SkyPhonePermission, _ model: Connection) -> some View {
        Section(step == .touch ? "确认触控权限" : "确认屏幕共享与指令") {
            Text(verbatim:model.model + "\n" + model.endpoint.absoluteString).font(.callout)
            if step == .touch {
                Text("允许模型按指令在本人设备上点击、滑动、输入、回到主屏或打开已授权应用。切换应用后仍可执行。配对截图仅用于本机复核。请先关闭敏感内容。")
            } else {
                Text("发出指令时将文字和系统共享的整屏画面发给上述模型，可能包含通知和其他应用。切到后台仍会共享。点悬浮球或结束系统共享即可停止。")
                Text(phone.voice ? "选屏完成后开启麦克风，停顿后自动发送听写文字。切换应用后继续监听，处理时保持输入开启并暂停转写。原始音频不上传。" : "仅发送手动提交的文字指令，不打开麦克风。")
                Text(phone.mode.controls ? "触控另行确认。" : "仅查看，不允许触控。")
            }
            Button(step == .touch ? "允许本次操控" : phone.voice ? "允许听写与共享" : "允许文字与共享") {
                phone.approve(token,step)
            }.id(step == .touch)
            Button("取消",role:.cancel) { stop() }
        }
    }

    @ViewBuilder private var controls: some View {
        Section(phone.mode.rawValue) {
            if phone.voice {
                Label(phone.working ? "麦克风开启 · 暂停转写" : "麦克风开启 · 正在听取",systemImage:"mic.fill")
                    .foregroundStyle(.red)
            }
            if phone.working { Text("指令处理中，请保持目标画面稳定。") }
            if !phone.result.isEmpty { Text(verbatim:phone.result).privacySensitive() }
            TextField("输入本次指令",text:$command,axis:.vertical).focused($typing)
                .privacySensitive().lineLimit(1...5).disabled(phone.working)
            Button("发送指令") {
                let text = command
                command = ""
                typing = false
                phone.send(text)
            }.disabled(phone.working || command.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            Text(phone.counts.report).font(.caption.monospacedDigit())
        }
    }

    private func copyError(_ text: String) -> some View {
        Button {
            UIPasteboard.general.setItems([["public.utf8-plain-text":text]],
                options:[.localOnly:true,.expirationDate:Date().addingTimeInterval(120)])
        } label: { Label(text + "\n复制错误",systemImage:"doc.on.doc").font(.footnote).foregroundStyle(.red) }
    }

    private func stop() {
        cancelCheck(.cancelled)
        command = ""
        resetID = UUID()
        phone.revoke()
    }

    @ViewBuilder private var ball: some View {
        if !phone.idle || connected || mayStart {
            GeometryReader { geometry in
                let layout = SkyPhoneOverlayLayout(visible:CGRect(origin:.zero,size:geometry.size))
                let rect = layout.ball(position)
                let stops = !phone.idle || !mayStart
                Button {
                    if stops { stop() } else { phone.requestStart() }
                } label: {
                    Image(systemName:stops ? "stop.fill" : phone.voice ? "mic.fill" : "play.fill")
                        .font(.title2).foregroundStyle(.white)
                        .frame(width:rect.width,height:rect.height)
                        .background(stops ? Color.red : .blue,in:Circle()).shadow(radius:4,y:2)
                }
                .buttonStyle(.plain).accessibilityLabel(stops ? "停止并撤权" : "开始授权")
                .position(x:rect.midX,y:rect.midY)
                .highPriorityGesture(DragGesture(minimumDistance:8,coordinateSpace:.named("controls"))
                    .onChanged { position = layout.normalized($0.location) })
            }.coordinateSpace(name:"controls")
        }
    }
}

private struct ModelEditor: View {
    @ObservedObject var phone: SkyPhoneSession
    @Environment(\.dismiss) private var dismiss
    @State private var url = ""
    @State private var model = ""
    @State private var key = ""
    @State private var invalid = false
    var body: some View {
        NavigationStack {
            Form {
                Section("仅保留于内存，锁定或退出后重新填写") {
                    TextField("HTTPS 中转站或完整接口地址",text:$url).keyboardType(.URL)
                    TextField("模型 ID",text:$model)
                    SecureField("API Key",text:$key)
                    Text("支持 Responses、/chat/completions 和 /messages。混合操控需要图像与工具调用能力。保存时不联网。")
                        .font(.footnote)
                    if invalid { Text("请核对 HTTPS 地址、模型和密钥。地址不能含账号、参数或片段。").foregroundStyle(.red) }
                }.autocorrectionDisabled().textInputAutocapitalization(.never).privacySensitive()
                Button("保存本次配置") {
                    do { phone.configure(try Connection(url,model:model,key:key)); key = ""; dismiss() }
                    catch { invalid = true }
                }
                Button("清除配置",role:.destructive) { phone.configure(nil); key = ""; dismiss() }
            }
            .navigationTitle("模型配置")
            .toolbar { Button("取消") { key = ""; dismiss() } }
            .onAppear {
                url = phone.model?.endpoint.absoluteString ?? ""
                model = phone.model?.model ?? ""
            }
        }
    }
}

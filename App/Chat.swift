import SwiftUI
import UIKit

struct ChatHeader: View {
    @EnvironmentObject var app: Session
    let sidebar: () -> Void
    let sidebarVisible: Bool
    @State private var clear = false
    @State private var panel = false
    @State private var terminal = false
    @State private var runner = false
    @State private var editor = false
    @State private var undo = false
    @State private var agentSettings = false
    @State private var usage = false

    var body: some View {
        ZStack {
            HStack(spacing:0) {
                Button(action:sidebar) {
                    Image(systemName:sidebarVisible ? "chevron.left" : "sidebar.left").font(.system(size:16,weight:.semibold))
                        .frame(width:39,height:44)
                }.accessibilityLabel("切换会话列表").accessibilityIdentifier("open-sessions")
                Spacer()
                actions
                Menu {
                    Button("新建会话",systemImage:"plus") { app.newChat() }
                        .disabled(app.busy || app.folder == nil)
                    Divider()
                    ForEach(app.conversations) { item in
                        Button { app.switchChat(item.id) } label: {
                            if item.id == app.currentID { Label(item.title,systemImage:"checkmark") }
                            else { Text(item.title) }
                        }.disabled(app.busy)
                    }
                } label: {
                    Text("\(app.conversations.count)").font(.system(size:11,weight:.bold)).monospacedDigit()
                        .padding(.horizontal,4).frame(minWidth:20,minHeight:20)
                        .overlay(RoundedRectangle(cornerRadius:4).stroke(Color.primary,lineWidth:1.8))
                        .frame(minWidth:38,minHeight:44)
                }.accessibilityLabel("切换会话，共 \(app.conversations.count) 个")
            }
            Button { panel = true } label: {
                VStack(spacing:2) {
                    HStack(spacing:5) {
                        if let bot = app.currentBot { Text(bot.avatar + " " + bot.name) }
                        else { ModelEmblem().frame(width:15,height:15) }
                        if app.branch != nil { Text("分支 ·").foregroundStyle(muted).fixedSize() }
                        Text(app.currentTitle).fontWeight(.semibold)
                    }.font(.system(size:15)).lineLimit(1)
                    Text(app.branch ?? app.folder?.lastPathComponent ?? "Sauger")
                        .font(.system(size:12.5)).foregroundStyle(muted).lineLimit(1)
                }
            }.padding(.horizontal,82).accessibilityLabel("协作与变更 · " + app.currentTitle)
        }.frame(height:48).padding(.horizontal,3).buttonStyle(.plain)
        .sheet(isPresented:$panel) { Inspector().presentationDragIndicator(.visible) }
        .sheet(isPresented:$terminal) { if let f = app.folder { Console(folder:f,author:app.author) } }
        .sheet(isPresented:$runner) { if let f = app.folder { ProjectRunner(folder:f) } }
        .fullScreenCover(isPresented:$editor,onDismiss:{ app.changes = "" }) {
            if let f = app.folder { ProjectEditor(root:f) }
        }
        .sheet(isPresented:$agentSettings) { AgentSettings(session:app) }
        .sheet(isPresented:$undo) { TurnUndoView(session:app) }
        .sheet(isPresented:$usage) { UsageView(session:app) }
        .alert("清空当前会话？",isPresented:$clear) {
            Button("取消",role:.cancel) {}
            Button("清空",role:.destructive) { app.clear() }
        }
    }

    private var actions: some View {
        Menu {
                Button("Bot 中心",systemImage:"person.2") {
                    app.focusedBotID = app.currentBot?.id
                    app.showBots = true
                }.disabled(app.busy)
                Button("会话设置与权限",systemImage:"slider.horizontal.3") { app.showControls = true }
                    .accessibilityIdentifier("chat-controls")
                Toggle("任务完成后自动复核（额外调用模型）",isOn:Binding(
                    get:{ app.autoReview },set:{ app.setAutoReview($0) }))
                    .disabled(app.busy || app.currentID == nil)
                Toggle("允许主代理审批本项目的子代理合并",isOn:$app.coordinatorApproval)
                    .disabled(app.busy || app.currentID == nil || !app.allowsFullAccess)
                Button("协作与变更",systemImage:"sidebar.right") { panel = true }
                Button("项目",systemImage:"folder") { app.tab = 1 }
                Button("设置",systemImage:"gearshape") { app.tab = 3 }
                Button("项目文件与编辑器",systemImage:"doc.text") { editor = true }.disabled(app.busy || app.folder == nil)
                Button("撤销 AI 修改",systemImage:"arrow.uturn.backward") { undo = true }.disabled(app.busy || app.currentID == nil)
                Button("Agent 工具与记忆",systemImage:"slider.horizontal.3") { agentSettings = true }.disabled(app.busy)
                Button("用量与费用",systemImage:"chart.bar") { usage = true }
                Button("项目终端",systemImage:"terminal") { terminal = true }.disabled(app.busy || app.folder == nil)
                Button("运行与测试",systemImage:"play") { runner = true }.disabled(app.busy || app.folder == nil)
                Button("准备修复云构建",systemImage:"hammer") {
                    app.draft = "检查当前项目 origin 和当前分支的 GitHub Actions 构建。核实失败运行的提交与本地 HEAD 一致，读取失败日志，修复并测试。只暂存与本任务有关的文件，确认后提交和推送，按新提交追踪构建。最多修复两次，结果不明时不要重复触发。成功后给出产物链接。"
                }.disabled(app.busy || app.folder == nil || !app.draft.isEmpty || !app.attachments.isEmpty)
                Button("查看变更",systemImage:"arrow.triangle.branch") { app.tab = 2 }
                Divider()
                Button("清空当前会话",systemImage:"trash",role:.destructive) { clear = true }.disabled(app.busy || app.entries.isEmpty)
            } label: { Image(systemName:"ellipsis").frame(width:34,height:42) }
                .accessibilityLabel("会话操作").accessibilityIdentifier("chat-actions")
    }
}

struct Chat: View {
    @EnvironmentObject var app: Session
    @State private var showingReports = false
    @StateObject private var voice = DictationInput()
    @Environment(\.scenePhase) private var phase
    @FocusState private var typing: Bool

    var body: some View {
        VStack(spacing:0) {
            if let recovery = app.recovery, !app.busy {
                VStack(alignment:.leading,spacing:6) {
                    Text(recovery.reason.title + " · 已保存 \(recovery.checkpoints) 组工具结果").font(.subheadline.bold())
                    Text(recovery.prompt).font(.caption).lineLimit(2)
                    HStack {
                        Button("准备继续") { app.prepareResume(); typing = true }
                            .accessibilityIdentifier("prepare-resume")
                        Spacer()
                        Text("核对后发送，附件需重选").font(.caption2).foregroundStyle(muted)
                        Button("忽略") { app.dismissResume() }
                    }
                }.padding(12).background(surface,in:RoundedRectangle(cornerRadius:12)).padding(.horizontal)
            }
            if app.entries.isEmpty {
                GeometryReader { area in
                    ScrollView {
                        welcome.frame(maxWidth:510)
                            .frame(maxWidth:.infinity,minHeight:area.size.height)
                    }.scrollBounceBehavior(.basedOnSize).scrollDismissesKeyboard(.interactively)
                }
            } else {
                ConversationFeed()
            }
            if !app.workers.isEmpty {
                Button {
                    app.showTeam = true
                    showingReports = true
                } label: {
                    HStack {
                        ForEach(app.workers) { worker in WorkerBadge(role:worker.role) }
                        Text("协作进度 \(app.workers.filter { $0.phase != .running }.count)/\(app.workers.count)")
                        Spacer()
                        Image(systemName:"chevron.right")
                    }.font(.caption).padding(.horizontal,20)
                }.buttonStyle(.plain)
            }
            if !app.agentStates.isEmpty {
                ScrollView(.horizontal,showsIndicators:false) {
                    HStack {
                        ForEach(app.agentStates.keys.sorted(),id:\.self) { name in
                            Label(name + " · " + (app.agentStates[name] ?? ""),systemImage:"person.crop.circle")
                                .font(.caption).padding(8).background(surface,in:Capsule())
                        }
                    }.padding(.horizontal)
                }.frame(height:40)
            }
            composer
        }
        .sheet(isPresented:$showingReports) { Inspector().presentationDragIndicator(.visible) }
        .sheet(isPresented:$app.showControls) { ConversationControls() }
        .onDisappear { voice.stop() }
        .onChange(of:phase) { _,value in if value == .background { voice.stop() } }
        .onChange(of:app.busy) { _,busy in
            if busy { voice.stop() }
        }
        .onChange(of:app.review?.id) { _,item in
            if item != nil { app.showControls = false; showingReports = false; voice.stop() }
        }
        .onChange(of:voice.problem) { _,issue in if let issue { app.error = issue } }
    }

    private var welcome: some View {
        VStack(alignment:.leading,spacing:14) {
            HStack(spacing:10) {
                ModelEmblem().frame(width:19,height:19)
                Text(app.folder?.lastPathComponent ?? "Sauger").lineLimit(1)
            }.font(.callout.weight(.medium)).foregroundStyle(muted)
            Text(app.folder == nil ? "选择工作项目" : "今天想做什么？")
                .font(.system(size:29,weight:.semibold)).accessibilityIdentifier("chat-welcome")
            if app.folder == nil {
                Button("打开项目",systemImage:"folder") { app.tab = 1 }.buttonStyle(.bordered)
            } else {
                ForEach(["梳理这个项目的目录结构","审查尚未提交的改动","运行测试并修复失败用例"],id:\.self) { prompt in
                    Button {
                        app.draft = prompt
                        typing = true
                    } label: {
                        HStack {
                            Text(prompt)
                            Spacer()
                            Image(systemName:"arrow.up.left").foregroundStyle(muted)
                        }.font(.subheadline).padding(.vertical,9).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    Divider()
                }
            }
        }.padding(26)
    }

    private var composer: some View {
        let empty = app.attachments.isEmpty && app.draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
        return VStack(alignment:.leading,spacing:2) {
            if app.fullAccess {
                Button { app.showControls = true } label: {
                    Label("完全访问权限已开启",systemImage:"lock.open.fill")
                        .font(.caption).foregroundStyle(.orange)
                }.padding(.leading,11).padding(.top,5)
            }
            if !app.attachments.isEmpty {
                AttachedFiles(attachments:$app.attachments).disabled(app.busy)
                    .padding(.horizontal,7).padding(.top,5)
            }
            TextField("随心输入",text:$app.draft,axis:.vertical)
                .focused($typing).lineLimit(1...6).font(.system(size:14.5))
                .autocorrectionDisabled().textInputAutocapitalization(.never)
                .padding(.horizontal,10).padding(.top,10).padding(.bottom,6)
                .accessibilityIdentifier("chat-input")
                .disabled(voice.listening)
            HStack(spacing:3) {
                AttachmentPicker(attachments:$app.attachments,settings:{ app.showControls = true })
                    .id(app.currentID)
                ComposerModels().frame(maxWidth:300,alignment:.leading)
                Spacer(minLength:1)
                Button {
                    if voice.listening { voice.stop() }
                    else {
                        typing = false
                        let initial = app.draft
                        let thread = app.currentID
                        voice.start { result in
                            guard app.currentID == thread else { return }
                            app.draft = initial + result
                        }
                    }
                } label: {
                    Image(systemName:voice.listening ? "waveform" : "mic")
                        .font(.system(size:16,weight:.medium))
                        .foregroundStyle(voice.listening ? Color.red : Color(white:0.18))
                        .frame(width:34,height:34).background(surface,in:Circle()).frame(width:37,height:42)
                }.accessibilityLabel(voice.listening ? "结束听写" : "语音输入")
                Button {
                    voice.stop()
                    if app.busy { app.stop() }
                    else if app.folder == nil { app.tab = 1 }
                    else { typing = false; app.send() }
                } label: {
                    Image(systemName:app.busy ? "stop.fill" : "arrow.up")
                        .font(.system(size:app.busy ? 12 : 17,weight:.semibold))
                        .foregroundStyle(app.busy ? Color.black : empty ? muted : Color.white)
                        .frame(width:34,height:34)
                        .background(app.busy || empty ? surface : Color(white:0.09),in:Circle())
                        .frame(width:39,height:42)
                }.accessibilityLabel(app.busy ? "停止" : "发送")
                    .disabled(!app.busy && empty)
                    .keyboardShortcut(.return,modifiers:.command)
            }.buttonStyle(.plain)
        }.padding(.horizontal,4).padding(.top,3).padding(.bottom,4)
            .background(Color.white,in:RoundedRectangle(cornerRadius:24,style:.continuous))
            .overlay(RoundedRectangle(cornerRadius:24,style:.continuous)
                .stroke(Color.black.opacity(typing ? 0.19 : 0.105),lineWidth:1))
            .padding(.horizontal,15).padding(.bottom,9).padding(.top,9)
    }
}

private struct ConversationControls: View {
    @EnvironmentObject var app: Session
    @Environment(\.dismiss) private var dismiss
    @State private var profiles = false
    @AppStorage("showSummary") private var showSummary = true
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button { profiles = true } label: {
                        LabeledContent("中转站与模型",value:app.activeModel.isEmpty ? "连接模型" : app.activeModel)
                    }.disabled(app.busy).accessibilityIdentifier("switch-relay")
                    if !app.model.isEmpty { ContextBar().buttonStyle(.borderless) }
                    Toggle("显示模型思考摘要",isOn:$showSummary).disabled(app.busy)
                        .accessibilityIdentifier("reasoning-summaries")
                    Text("仅显示服务返回的公开摘要。未提供摘要时，只显示已知的推理用量或计时。两者都没有时不显示思考记录。")
                        .font(.caption).foregroundStyle(muted)
                    TeamMenu().accessibilityIdentifier("composer-team")
                    if app.workerCount > 0 && app.workerCount < 4 {
                        ForEach(WorkerRole.allCases.prefix(app.workerCount)) { role in
                            Label(role.title,systemImage:role.icon).font(.subheadline).foregroundStyle(muted)
                        }
                    }
                }
                Section {
                    Toggle(isOn:$app.fullAccess) {
                        Label("完全访问权限",systemImage:app.fullAccess ? "lock.open.fill" : "lock.fill")
                    }.tint(.orange).disabled(app.folder == nil || !app.allowsFullAccess).accessibilityIdentifier("full-access")
                } footer: {
                    if app.fullAccess {
                        Text("自动改删文件、执行命令、提交全部暂存内容，并将图片和工具结果发送给模型。")
                            .accessibilityIdentifier("automatic-approval-note").foregroundStyle(.orange)
                    }
                }
            }.navigationTitle("会话设置").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("完成") { dismiss() }.accessibilityIdentifier("controls-done") }
                .sheet(isPresented:$profiles) { RelayProfileView(session:app) }
                .onChange(of:app.tab) { _,_ in dismiss() }
                .onChange(of:app.busy) { _,busy in if busy { dismiss() } }
        }
    }
}

struct TeamMenu: View {
    @EnvironmentObject private var app: Session
    var body: some View {
        Menu {
            Picker("协作方式",selection:$app.workerCount) {
                Text("单 Agent").tag(0)
                Text("双人 · 主 Agent + 代码分析").tag(1)
                Text("三人 · 加入风险审查").tag(2)
                Text("四人 · 加入测试设计").tag(3)
                Text("自主协作 · 并行改码").tag(4)
            }
            Text("固定团队并行只读。自主协作最多同时运行 3 个子代理，在独立副本中改码。协作会额外计费。")
        } label: {
            HStack(spacing:6) {
                Image(systemName:app.workerCount == 0 ? "person" : "person.2.fill")
                Text(app.workerCount == 4 ? "自主协作" : app.workerCount == 0 ? "单 Agent" : "\(app.workerCount+1) 人协作")
                Image(systemName:"chevron.down").font(.caption2)
            }.foregroundStyle(app.workerCount == 0 ? muted : mint)
        }.disabled(app.busy)
    }
}

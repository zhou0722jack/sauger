import SwiftUI
import UIKit

struct ChatHeader: View {
    @EnvironmentObject var app: Session
    let wide: Bool
    let split: Bool
    let sidebar: () -> Void
    @State private var clear = false
    @State private var panel = false
    @State private var terminal = false
    @State private var runner = false
    @State private var editor = false
    @State private var undo = false
    @State private var agentSettings = false
    @State private var usage = false

    var body: some View {
        HStack(spacing:3) {
            Button(action:sidebar) { Image(systemName:"sidebar.left").frame(width:36,height:42) }
                .accessibilityLabel("会话列表").accessibilityIdentifier("open-sessions")
            if wide {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal,showsIndicators:false) {
                        HStack(spacing:4) {
                            ForEach(app.conversations) { thread in
                                let selected = thread.id == app.currentID
                                Button { app.switchChat(thread.id) } label: {
                                    HStack(spacing:6) {
                                        Image(systemName:selected && app.busy ? "ellipsis.circle" : "bubble.left")
                                        Text(thread.title).lineLimit(1).frame(maxWidth:138)
                                    }.padding(.horizontal,11).frame(height:32)
                                        .background(selected ? Color.white.opacity(0.12) : .clear,in:RoundedRectangle(cornerRadius:8))
                                        .foregroundStyle(selected ? Color.white : muted)
                                }.id(thread.id).disabled(app.busy)
                            }
                        }
                    }.onChange(of:app.currentID,initial:true) { _,id in
                        if let id { proxy.scrollTo(id,anchor:.center) }
                    }
                }
            } else {
                Button(action:sidebar) {
                    VStack(alignment:.leading,spacing:2) {
                        Text(app.currentTitle).font(.subheadline.bold()).lineLimit(1)
                        if let folder = app.folder { Text(folder.lastPathComponent).font(.caption2).foregroundStyle(muted).lineLimit(1) }
                    }.frame(maxWidth:.infinity,alignment:.leading)
                }
            }
            Button { app.newChat() } label: { Image(systemName:"plus").frame(width:34,height:42) }
                .accessibilityLabel("新建会话").accessibilityIdentifier("new-chat")
                .disabled(app.folder == nil || app.busy)
            Button {
                if split { app.inspector.toggle() } else { panel = true }
            } label: {
                Image(systemName:"sidebar.right").frame(width:34,height:42)
                    .foregroundStyle(app.inspector && split ? mint : .white)
            }.accessibilityLabel("协作与变更")
            Menu {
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
        .buttonStyle(.plain).font(.subheadline)
        .padding(.horizontal,8).frame(height:51).background(Color(white:0.105))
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
}

struct Chat: View {
    @EnvironmentObject var app: Session
    let split: Bool
    @State private var showingReports = false
    @State private var profiles = false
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
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(alignment:.leading,spacing:18) {
                            if app.legacy {
                                Text("旧版会话已导入，仅恢复可用的对话文字。").font(.caption).foregroundStyle(muted)
                            }
                            ForEach(app.entries) { entry in EntryRow(item:entry) }
                            if !app.live.isEmpty { Text(app.live).lineSpacing(4).textSelection(.enabled) }
                            if app.busy {
                                HStack {
                                    ProgressView().controlSize(.small)
                                    Text(app.workers.contains(where:{ $0.phase == .running }) ? "协作分析中" : "正在处理…")
                                        .font(.caption).foregroundStyle(muted)
                                }
                            }
                            Color.clear.frame(height:1).id("bottom")
                        }.frame(maxWidth:790,alignment:.leading).padding(22).frame(maxWidth:.infinity)
                    }.scrollDismissesKeyboard(.interactively)
                        .onChange(of:app.entries.count,initial:true) { _,_ in reader.scrollTo("bottom",anchor:.bottom) }
                        .onChange(of:app.live) { _,_ in reader.scrollTo("bottom",anchor:.bottom) }
                }
            }
            if !app.workers.isEmpty && !(app.inspector && split) {
                Button {
                    app.showTeam = true
                    if split { app.inspector = true } else { showingReports = true }
                } label: {
                    HStack {
                        ForEach(app.workers) { worker in WorkerBadge(role:worker.role) }
                        Text("协作进度 \(app.workers.filter { $0.phase != .running }.count)/\(app.workers.count)")
                        Spacer()
                        Image(systemName:"chevron.right")
                    }.font(.caption).padding(.horizontal,20)
                }.frame(maxWidth:820).buttonStyle(.plain)
            }
            if !app.agentStates.isEmpty {
                ScrollView(.horizontal,showsIndicators:false) {
                    HStack {
                        ForEach(app.agentStates.keys.sorted(),id:\.self) { name in
                            Label(name + " · " + (app.agentStates[name] ?? ""),systemImage:"person.crop.circle")
                                .font(.caption).padding(8).background(surface,in:Capsule())
                        }
                    }.padding(.horizontal)
                }.frame(maxWidth:840)
            }
            composer.frame(maxWidth:840)
        }
        .sheet(isPresented:$showingReports) { Inspector().presentationDragIndicator(.visible) }
        .sheet(isPresented:$profiles) { RelayProfileView(session:app) }
    }

    private var welcome: some View {
        VStack(alignment:.leading,spacing:14) {
            HStack(spacing:10) {
                Image(systemName:"square.stack.3d.up.fill").foregroundStyle(mint)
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
        VStack(alignment:.leading,spacing:8) {
            if !app.model.isEmpty { ContextBar() }
            VStack(alignment:.leading,spacing:7) {
                if !app.attachments.isEmpty {
                    AttachedFiles(attachments:$app.attachments).disabled(app.busy)
                }
                TextField("描述任务或提出问题…",text:$app.draft,axis:.vertical)
                    .focused($typing).lineLimit(2...6).padding(.horizontal,5).padding(.top,4)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                    .accessibilityIdentifier("chat-input")
                HStack(spacing:10) {
                    AttachmentPicker(attachments:$app.attachments).id(app.currentID)
                        .disabled(app.busy || app.currentID == nil || app.endpoint.isEmpty || app.model.isEmpty)
                    TeamMenu().accessibilityIdentifier("composer-team")
                    Spacer(minLength:0)
                    Button { if app.model.isEmpty { app.tab = 3 } else { profiles = true } } label: {
                        HStack(spacing:5) {
                            Text(app.model.isEmpty ? "连接模型" : app.model).truncationMode(.middle)
                            Image(systemName:"chevron.down").font(.caption2)
                        }.lineLimit(1).foregroundStyle(muted)
                    }.disabled(app.busy).accessibilityIdentifier("switch-relay")
                    Button { if app.busy { app.stop() } else { typing = false; app.send() } } label: {
                        Image(systemName:app.busy ? "stop.fill" : "arrow.up").font(.body.bold())
                            .frame(width:36,height:36).foregroundStyle(ink)
                            .background(app.busy ? Color.orange : Color.white,in:Circle())
                    }.accessibilityLabel(app.busy ? "停止" : "发送")
                        .disabled(!app.busy && app.attachments.isEmpty && app.draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                        .keyboardShortcut(.return,modifiers:.command)
                }.font(.subheadline).buttonStyle(.plain)
            }
            .padding(12).background(surface,in:RoundedRectangle(cornerRadius:18))
            .overlay(RoundedRectangle(cornerRadius:18).stroke(typing ? mint.opacity(0.55) : Color.white.opacity(0.15)))
            HStack {
                Toggle(isOn:$app.fullAccess) {
                    Label("完全访问权限",systemImage:app.fullAccess ? "lock.open.fill" : "lock.fill")
                        .foregroundStyle(app.fullAccess ? Color.orange : muted)
                }
                .toggleStyle(.switch).tint(.orange).controlSize(.small)
                .fixedSize().disabled(app.folder == nil).accessibilityIdentifier("full-access")
                Spacer()
                if let folder = app.folder {
                    Button { app.tab = 1 } label: {
                        Label(folder.lastPathComponent,systemImage:"folder").lineLimit(1).truncationMode(.middle)
                    }.foregroundStyle(muted)
                }
            }.font(.caption).padding(.horizontal,5)
            if app.fullAccess {
                Text("自动改删文件、执行命令、提交全部暂存内容，并将图片和工具结果发送给模型。")
                    .accessibilityIdentifier("automatic-approval-note").font(.caption2).foregroundStyle(.orange)
            }
        }.padding(.horizontal,15).padding(.bottom,10)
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

private struct EntryRow: View {
    let item: Entry
    var body: some View {
        if item.title == "你" {
            Text(item.text).padding(.vertical,11).padding(.horizontal,15)
                .background(Color(white:0.165),in:RoundedRectangle(cornerRadius:16))
                .frame(maxWidth:.infinity,alignment:.trailing).textSelection(.enabled)
        } else if ["Sauger","计划","已停止","本地历史"].contains(item.title) {
            VStack(alignment:.leading,spacing:9) {
                HStack(spacing:7) {
                    Image(systemName:item.title == "已停止" ? "stop.circle" : "square.stack.3d.up.fill")
                        .foregroundStyle(item.title == "已停止" ? .orange : mint)
                    Text(item.title).font(.subheadline.weight(.medium))
                }
                Text(item.text).lineSpacing(5).textSelection(.enabled)
                Button { UIPasteboard.general.string = item.text } label: {
                    Label("复制",systemImage:"doc.on.doc").font(.caption).foregroundStyle(muted)
                }
            }
        } else {
            DisclosureGroup {
                Text(item.text).font(.caption.monospaced()).textSelection(.enabled)
                    .frame(maxWidth:.infinity,alignment:.leading).padding(.top,8)
            } label: {
                Label(item.title,systemImage:item.title.hasPrefix("协作") ? "person.2" : "terminal")
                    .font(.subheadline.monospaced()).foregroundStyle(muted)
            }.padding(11).background(surface,in:RoundedRectangle(cornerRadius:10))
        }
    }
}

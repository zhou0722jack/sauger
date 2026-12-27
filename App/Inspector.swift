import SwiftUI

struct WorkerBadge: View {
    let role: WorkerRole
    var body: some View {
        let color: Color = role == .explorer ? .cyan : role == .reviewer ? .orange : .purple
        Image(systemName:role.icon).font(.system(size:13,weight:.semibold))
            .frame(width:28,height:28).foregroundStyle(color)
            .background(color.opacity(0.16),in:RoundedRectangle(cornerRadius:8))
    }
}

struct Inspector: View {
    @EnvironmentObject var app: Session
    @Environment(\.dismiss) private var dismiss
    @State private var selectedSubagent: ConversationSubagent?
    var body: some View {
        VStack(spacing:0) {
            HStack(spacing:16) {
                Button { app.showTeam = true } label: {
                    Label("协作",systemImage:"person.2").foregroundStyle(app.showTeam ? .black : muted)
                }
                Button { app.showTeam = false } label: {
                    Label("变更",systemImage:"arrow.triangle.branch").foregroundStyle(!app.showTeam ? .black : muted)
                }
                Spacer()
                if !app.showTeam {
                    Button("刷新",systemImage:"arrow.clockwise") { app.local("git") }
                        .labelStyle(.iconOnly).disabled(app.busy || app.activeBoundProjectURL == nil)
                }
                Button {
                    dismiss()
                } label: { Image(systemName:"xmark").frame(width:28,height:32) }.accessibilityLabel("关闭面板")
            }.font(.subheadline).buttonStyle(.plain).padding(.horizontal,15).frame(height:51)
            Divider()
            if app.showTeam {
                ScrollView {
                    VStack(alignment:.leading,spacing:18) {
                        TeamMenu().font(.subheadline)
                        HStack {
                            Image(systemName:"square.stack.3d.up.fill").foregroundStyle(mint).frame(width:28)
                            Text("主 Agent").font(.subheadline.bold())
                            Spacer()
                            Text(app.workers.contains(where:{ $0.phase == .running }) ? "等待分析" : app.busy ? "处理中" : "就绪")
                                .font(.caption).foregroundStyle(muted)
                        }
                        Text(app.workerCount == 4 ? "主代理按需创建子代理，最多 3 个同时运行。可写任务在副本中测试，合并前核对冲突。" : "主 Agent 汇总结果、修改文件并运行测试。固定团队的辅助 Agent 只能读取和搜索项目。")
                            .font(.caption).foregroundStyle(muted)
                        Divider()
                        if app.workerCount == 4 || !app.currentConversationSubagents.isEmpty {
                            if !app.currentConversationSubagents.isEmpty {
                                Text("本会话已绑定子代理（\(app.currentConversationSubagents.count)）")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(muted)
                                ForEach(app.currentConversationSubagents) { item in
                                    Button {
                                        selectedSubagent = item
                                    } label: {
                                        HStack(spacing: 8) {
                                            ModelFamilyIcon(modelID: item.model, accented: true)
                                                .frame(width: 16, height: 16)
                                            VStack(alignment: .leading, spacing: 1) {
                                                Text(verbatim: item.taskName)
                                                    .font(.subheadline.weight(.medium))
                                                    .foregroundStyle(Color.primary)
                                                    .lineLimit(1)
                                                Text(verbatim: item.compactStatusLabel)
                                                    .font(.caption2)
                                                    .foregroundStyle(item.isRetainedWithNotice ? Color.orange : muted)
                                            }
                                            Spacer()
                                            Image(systemName: "chevron.right")
                                                .font(.caption2)
                                                .foregroundStyle(muted)
                                        }
                                        .padding(.vertical, 4)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            } else {
                                ForEach(app.agentStates.keys.sorted(),id:\.self) { name in
                                    LabeledContent(name,value:app.agentStates[name] ?? "")
                                }
                            }
                            Text("自动合并无冲突修改。模型可在设置中指定。").font(.caption).foregroundStyle(muted)
                        } else if app.workers.isEmpty {
                            ForEach(WorkerRole.allCases.prefix(app.workerCount)) { role in
                                HStack { WorkerBadge(role:role); Text(role.title); Spacer(); Text("待开始").foregroundStyle(muted) }
                                    .font(.subheadline)
                            }
                            Text(app.workerCount == 0 ? "在输入框选择协作方式，下一条任务即可开始。" : "将额外调用当前中转站的已选模型，每个辅助 Agent 最多请求 4 次。")
                                .font(.caption).foregroundStyle(muted)
                        } else {
                            ForEach(app.workers) { worker in
                                VStack(alignment:.leading,spacing:10) {
                                    HStack {
                                        WorkerBadge(role:worker.role)
                                        Text(worker.role.title).font(.subheadline.weight(.medium))
                                        Spacer()
                                        switch worker.phase {
                                        case .running: ProgressView().controlSize(.small)
                                        case .done: Image(systemName:"checkmark.circle.fill").foregroundStyle(mint)
                                        case .failed: Image(systemName:"exclamationmark.circle").foregroundStyle(.orange)
                                        }
                                    }
                                    Text(worker.text).font(.callout).lineSpacing(3).textSelection(.enabled)
                                }
                                Divider()
                            }
                        }
                    }.frame(maxWidth:.infinity,alignment:.leading).padding(16)
                }
            } else { ChangeList() }
        }.background(ink)
        .sheet(item: $selectedSubagent) { item in
            SubagentDetailSheet(item: item, session: app)
        }
    }
}

struct ChangeList: View {
    @EnvironmentObject var app: Session
    @State private var compare = false
    var body: some View {
        if app.changes.isEmpty {
            VStack(spacing:15) {
                Image(systemName:"arrow.triangle.branch").font(.largeTitle).foregroundStyle(muted)
                Text(app.activeBoundProjectURL == nil
                     ? (app.currentBot != nil ? "该 Bot 未绑定 Git 项目" : "请先打开项目")
                     : "查看本地 Git 差异").font(.headline)
                Button("读取工作树") { app.local("git") }.buttonStyle(.bordered)
                    .disabled(app.activeBoundProjectURL == nil || app.busy)
            }.frame(maxWidth:.infinity,maxHeight:.infinity)
        } else {
            ScrollView {
                Button("左右对照",systemImage:"rectangle.split.2x1") { compare = true }
                    .buttonStyle(.bordered).disabled(app.busy)
                    .accessibilityIdentifier("compare-git")
                    .fullScreenCover(isPresented:$compare) { GitDiffView(report:app.changes) }
                LazyVStack(alignment:.leading,spacing:0) {
                    ForEach(Array(app.changes.components(separatedBy:"\n").enumerated()),id:\.offset) { _,line in
                        let file = line.hasPrefix("diff --git") || line.hasPrefix("##")
                        let added = line.hasPrefix("+")
                        let deleted = line.hasPrefix("-")
                        let color: Color = added ? mint : deleted ? .red : line.hasPrefix("@@") ? .cyan : .primary
                        Text(line).font(.caption.monospaced()).textSelection(.enabled)
                            .foregroundStyle(color).padding(.vertical,file ? 10 : 3)
                            .padding(.horizontal,12).frame(maxWidth:.infinity,alignment:.leading)
                            .background(file ? surface : (added || deleted ? color.opacity(0.115) : .clear))
                    }
                }
            }
        }
    }
}

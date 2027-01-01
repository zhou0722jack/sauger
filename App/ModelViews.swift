import SwiftUI

struct ModelList: View {
    let models: [ModelInfo]
    let selected: String
    let choose: (ModelInfo) -> Void
    @State private var search = ""
    @Environment(\.dismiss) private var dismiss

    private var results: [ModelInfo] {
        search.isEmpty ? models : models.filter { $0.id.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        NavigationStack {
            List(results) { model in
                Button {
                    choose(model)
                    dismiss()
                } label: {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: model.id)
                                .font(.body.monospaced())
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                                .truncationMode(.middle)
                            if let size = model.context {
                                Text("上下文 \(size.formatted()) tokens")
                                    .font(.caption)
                                    .foregroundStyle(muted)
                            }
                        }
                        Spacer(minLength: 8)
                        if selected == model.id {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(mint)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            .scrollContentBackground(.hidden)
            .background(surface)
            .searchable(text: $search, prompt: "搜索模型 ID")
            .overlay {
                if results.isEmpty { ContentUnavailableView.search(text: search) }
            }
            .navigationTitle("选择模型 · \(models.count)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("取消") { dismiss() } }
        }
        .settingsTheme()
    }
}

struct EffortPicker: View {
    @Binding var effort: ReasoningEffort
    let choices: [ReasoningEffort]
    var body: some View {
        Picker("思考强度",selection:$effort) {
            if !choices.contains(effort) {
                // A live catalog refresh can invalidate a still-unsaved choice.
                Text("\(effort.title) · 当前模型不支持").tag(effort).disabled(true)
            }
            ForEach(choices) { level in
                Text(level == .automatic ? level.title : "\(level.title) · \(level.rawValue)").tag(level)
            }
        }
    }
}

struct ContextSettings: View {
    @Binding var options: ModelOptions
    @Binding var limitText: String
    var supportsEffort = true

    private var limitInvalid: Bool {
        SettingsPresentation.parseContextLimit(limitText) == nil
    }

    private var limitHint: String {
        if limitInvalid {
            return "请输入 1,024 至 10,000,000 之间的整数"
        }
        if let reported = options.reportedLimit {
            return "服务端返回上限 \(reported.formatted()) tokens"
        }
        return "默认预算 128,000 tokens，可按中转站实际限制调整"
    }

    var body: some View {
        Section {
            if supportsEffort { EffortPicker(effort: $options.effort, choices: options.choices) }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("上下文上限").lineLimit(1)
                    Spacer(minLength: 8)
                    TextField("tokens", text: $limitText)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                        .frame(minWidth: 88, maxWidth: 135)
                        .accessibilityIdentifier("context-limit")
                    Menu {
                        if let size = options.reportedLimit {
                            Button("使用服务端值 \(size.formatted())") { limitText = String(size) }
                        }
                        ForEach([8192,16384,32768,65536,128000,200000,256000,400000,1000000], id: \.self) { value in
                            if value <= (options.reportedLimit ?? Int.max) {
                                Button(value.formatted()) { limitText = String(value) }
                            }
                        }
                    } label: {
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(muted)
                            .frame(width: 28, height: 28)
                    }
                    .accessibilityLabel("选择常用上下文长度")
                }
                Text(limitHint)
                    .font(.caption)
                    .foregroundStyle(limitInvalid ? Color.orange : muted)
            }
            Toggle("自动压缩", isOn: $options.autoCompact)
            if options.autoCompact {
                VStack(alignment: .leading, spacing: 4) {
                    Stepper("用到 \(options.threshold)% 时压缩", value: $options.threshold, in: 50...95, step: 5)
                    if let trigger = SettingsPresentation.compactTriggerTokens(limitText: limitText, threshold: options.threshold) {
                        Text("预计达到 \(trigger.formatted()) tokens 时触发摘要")
                            .font(.caption)
                            .foregroundStyle(muted)
                    }
                }
            }
        } header: { Text("推理与上下文") }
        footer: {
            Text("按当前中转站与模型分别保存；“模型默认”不发送思考强度。自动摘要会额外调用模型。")
        }
    }
}

struct ContextBar: View {
    @EnvironmentObject private var app: Session
    @State private var details = false
    var body: some View {
        let snapshot = app.currentContextUsageSnapshot()
        let ringColor: Color = snapshot.level == .critical ? .red : snapshot.level == .approachingLimit ? .orange : .mint
        HStack(spacing:12) {
            Button { details = true } label: {
                HStack(spacing:8) {
                    if let fraction = snapshot.usedFraction {
                        ZStack {
                            Circle().stroke(.secondary.opacity(0.3),lineWidth:3)
                            Circle().trim(from:0,to:fraction)
                                .stroke(ringColor,style:StrokeStyle(lineWidth:3,lineCap:.round))
                                .rotationEffect(.degrees(-90))
                        }.frame(width:16,height:16)
                    } else {
                        Circle()
                            .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [2.5, 2.5]))
                            .foregroundStyle(.secondary.opacity(0.5))
                            .frame(width:16,height:16)
                    }
                    if snapshot.isCompacting {
                        Text("正在压缩…").monospacedDigit()
                    } else if let usedPct = snapshot.usedPercent, let remPct = snapshot.remainingPercent {
                        Text(snapshot.isEstimated ? "上下文估算 · 已用 \(usedPct)% · 剩余 \(remPct)%" : "上下文 · 已用 \(usedPct)% · 剩余 \(remPct)%")
                            .monospacedDigit()
                    } else {
                        Text("上下文用量未知")
                    }
                    Image(systemName:"chevron.up").font(.caption2)
                }
            }.accessibilityIdentifier("context-details")
            Spacer()
            Menu {
                if Connection.detect(app.chatEndpoint) != .anthropic {
                    EffortPicker(effort:Binding(get:{app.options.effort},set:{app.setEffort($0)}),choices:app.options.choices)
                        .pickerStyle(.inline)
                }
                Button("模型与上下文设置") { app.tab = 3 }
            } label: {
                Label(Connection.detect(app.chatEndpoint) == .anthropic ? "模型设置" : "思考 · \(app.options.effort.title)",systemImage:"brain")
            }.disabled(app.busy)
        }
        .font(.caption.weight(.medium)).lineLimit(1)
        .padding(.horizontal,3).padding(.top,5)
        .sheet(isPresented:$details) { ContextDetails() }
    }
}

struct ContextDetails: View {
    @EnvironmentObject private var app: Session
    @Environment(\.dismiss) private var dismiss
    @State private var triggeringCompact = false
    var body: some View {
        let snapshot = app.currentContextUsageSnapshot()
        NavigationStack {
            List {
                Section {
                    if let used = snapshot.usedTokens, let limit = snapshot.limitTokens,
                       let usedPct = snapshot.usedPercent, let remPct = snapshot.remainingPercent,
                       let remaining = snapshot.remainingTokens, let fraction = snapshot.usedFraction {
                        LabeledContent(snapshot.isEstimated ? "当前已用（估算）" : "当前已用",
                                       value: (snapshot.isEstimated ? "约 " : "") + used.formatted() + " (\(usedPct)%)")
                        LabeledContent(snapshot.isEstimated ? "预计剩余（估算）" : "剩余空间",
                                       value: (snapshot.isEstimated ? "约 " : "") + remaining.formatted() + " (\(remPct)%)")
                        LabeledContent(snapshot.limitSourceDescription, value: limit.formatted())
                        ProgressView(value: fraction)
                            .tint(snapshot.level == .critical ? .red : snapshot.level == .approachingLimit ? .orange : mint)
                        if let hint = snapshot.approachingLimitHint {
                            Text(hint).font(.caption).foregroundStyle(snapshot.level == .critical ? Color.red : Color.orange)
                        }
                    } else {
                        LabeledContent("当前用量", value: "未知")
                        if let limit = snapshot.limitTokens {
                            LabeledContent(snapshot.limitSourceDescription, value: limit.formatted())
                        } else {
                            LabeledContent("上下文上限", value: "未知")
                        }
                    }
                    LabeledContent("自动压缩",value:app.options.autoCompact ? "\(app.options.threshold)%" : "已关闭")
                } header: { Text("上下文 · tokens") }
                footer: { Text("估算值按当前会话和工具定义计算，不含未发送草稿，仅作参考；未知状态不虚报用量。图片和模型分词方式可能影响精度。") }
                Section("上次请求 · 服务端返回") {
                    if let usage = app.lastUsage {
                        LabeledContent("输入",value:usage.input.formatted())
                        LabeledContent("输出",value:usage.output.formatted())
                        if let reasoning = usage.reasoning {
                            LabeledContent("其中的推理用量",value:reasoning.formatted())
                        }
                    } else {
                        Text("服务端未返回本次会话用量，不以本地估算值替代。")
                            .font(.footnote)
                            .foregroundStyle(muted)
                    }
                }
                Section {
                    if snapshot.isCompacting {
                        ProgressView(snapshot.compaction.timelineText)
                    } else if snapshot.compaction.phase != .idle {
                        Text(snapshot.compaction.timelineText).font(.footnote)
                    } else if !app.contextNote.isEmpty {
                        Text(app.contextNote).font(.footnote)
                    }
                    if app.compacting {
                        Button("取消压缩",role:.destructive) { app.stop() }
                    } else {
                        Button("立即压缩",systemImage:"arrow.down.right.and.arrow.up.left") { triggerCompact() }
                            .disabled(!snapshot.canCompact || app.busy || app.compacting || triggeringCompact)
                            .accessibilityIdentifier("manual-compact")
                    }
                    Button("调整上下文设置") { dismiss(); app.tab = 3 }.disabled(app.busy)
                } footer: {
                    Text("立即压缩会调用\(app.composerModel.isEmpty ? "当前模型" : "当前模型（\(app.composerModel)）")生成摘要，用摘要替换发送给模型的旧上下文，本地消息保留，可能产生额外费用。")
                }
            }
            .settingsFormSurface()
            .navigationTitle("上下文管理").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { dismiss() }.accessibilityIdentifier("dismiss-context") }
            .onAppear { triggeringCompact = false }
            .onChange(of: app.busy) { _, busy in
                if !busy { triggeringCompact = false }
            }
            .onChange(of: app.compacting) { _, compacting in
                if !compacting { triggeringCompact = false }
            }
        }
        .settingsTheme()
        .presentationDetents([.medium,.large])
    }

    private func triggerCompact() {
        guard !triggeringCompact, app.canCompact, !app.busy, !app.compacting else { return }
        triggeringCompact = true
        app.triggerSlashCompact()
    }
}

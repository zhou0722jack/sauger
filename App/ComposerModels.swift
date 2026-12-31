import SwiftUI

struct ComposerModels: View {
    @EnvironmentObject private var app: Session
    @State private var presented = false

    private var name:String { app.activeModel.isEmpty ? "选择模型" : app.activeModel }
    private var showEffort:Bool {
        !app.activeModel.isEmpty && Connection.detect(app.endpoint) != .anthropic && app.options.choices.count > 1
    }

    var body: some View {
        Button {
            if app.endpoint.isEmpty || app.model.isEmpty || app.currentID == nil { app.tab = 3 }
            else { presented = true }
        } label: {
            ViewThatFits(in:.horizontal) {
                label(full:true)
                label(full:false).frame(minWidth:108)
                EffortBars(level:app.options.effort).frame(width:34,height:34)
            }
            .frame(minHeight:36)
            .background(presented ? surface : Color.clear,in:Capsule())
            .frame(minWidth:44,minHeight:44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("选择模型和思考强度")
        .accessibilityValue(name + (showEffort ? "，" + app.options.effort.title : ""))
        .accessibilityIdentifier("composer-model")
        .disabled(app.busy)
        .popover(isPresented:$presented,attachmentAnchor:.rect(.bounds),arrowEdge:.bottom) {
            ComposerModelList()
                .environmentObject(app)
                .presentationDetents([.height(470),.large])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(22)
        }
        .onChange(of:app.busy) { _,busy in if busy { presented = false } }
    }

    private func label(full:Bool) -> some View {
        HStack(spacing:7) {
            Text(verbatim:name).font(.system(size:14,weight:.medium))
                .lineLimit(1).truncationMode(.middle)
            if showEffort {
                HStack(spacing:5) {
                    EffortBars(level:app.options.effort)
                    if full { Text(app.options.effort.shortTitle).font(.system(size:13,weight:.medium)) }
                }.foregroundStyle(.secondary).fixedSize()
            }
            Image(systemName:"chevron.down")
                .font(.system(size:10,weight:.semibold)).foregroundStyle(.secondary)
                .rotationEffect(.degrees(presented ? 180 : 0))
        }
        .padding(.horizontal,7).fixedSize(horizontal:full,vertical:true)
    }
}

private extension ReasoningEffort {
    var shortTitle:String { self == .automatic ? "默认" : title }

    var intensity:Int {
        switch self {
        case .automatic,.none: return 0
        case .minimal,.low: return 1
        case .medium: return 2
        case .high: return 3
        case .xhigh: return 4
        case .max: return 5
        }
    }
}

private struct EffortBars: View {
    let level: ReasoningEffort
    var body: some View {
        Group {
            if level == .automatic || level == .none {
                Image(systemName:level == .automatic ? "sparkles" : "minus.circle")
                    .font(.system(size:13,weight:.medium))
            } else {
                HStack(alignment:.bottom,spacing:1.6) {
                    ForEach(0..<5,id:\.self) { index in
                        Capsule().frame(width:2.2,height:4 + 2.4 * CGFloat(index))
                            .opacity(index < level.intensity ? 1 : 0.22)
                    }
                }.frame(width:18,height:15)
            }
        }.accessibilityHidden(true)
    }
}

private struct ComposerModelList: View {
    @EnvironmentObject private var app: Session
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var issue = ""
    @State private var loading = false
    @State private var fetch: Task<Void,Never>?
    @State private var saved = [String]()
    @FocusState private var searching: Bool
    @State private var preview: ReasoningEffort?

    private var choices: [ModelInfo] {
        let input = query.trimmingCharacters(in:.whitespacesAndNewlines)
        var items = ModelCatalog.choices(app.availableModels,current:app.activeModel,saved:saved + [app.model])
        if let index = items.firstIndex(where:{ $0.id == app.activeModel }), index != 0 {
            let selected = items.remove(at:index)
            items.insert(selected,at:0)
        }
        return input.isEmpty ? items : items.filter { $0.id.localizedCaseInsensitiveContains(input) }
    }

    var body: some View {
        let models = choices
        return VStack(spacing:0) {
            HStack(spacing:10) {
                Text("选择模型").font(.system(size:16,weight:.semibold))
                Text("\(models.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                if loading { ProgressView().controlSize(.small).frame(width:44,height:44) }
                else {
                    Button(action:refresh) {
                        Image(systemName:"arrow.clockwise")
                            .frame(width:44,height:44)
                            .contentShape(Rectangle())
                    }.accessibilityLabel("拉取模型").accessibilityIdentifier("composer-refresh-models")
                }
                Button {
                    dismiss()
                } label: {
                    Text("完成")
                        .font(.subheadline.weight(.semibold))
                        .frame(minWidth:44,minHeight:44)
                        .contentShape(Rectangle())
                }
            }.padding(.horizontal,18).padding(.top,10)
            HStack(spacing:8) {
                Image(systemName:"magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索模型",text:$query).focused($searching)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .submitLabel(.done).onSubmit { searching = false }
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName:"xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(width:36,height:38)
                            .contentShape(Rectangle())
                    }
                        .accessibilityLabel("清除搜索")
                }
            }.font(.subheadline).padding(.leading,12).padding(.trailing, query.isEmpty ? 12 : 4).frame(height:38)
                .background(surface,in:RoundedRectangle(cornerRadius:12)).padding(.horizontal,14).padding(.vertical,6)
            if !issue.isEmpty {
                Text(verbatim:issue).font(.caption).foregroundStyle(.red).lineLimit(3).padding(.horizontal,16)
            }
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing:2) {
                        ForEach(models) { item in
                            modelRow(item).id(item.id)
                        }
                    }.padding(.horizontal,9).padding(.vertical,4)
                }
                .scrollDismissesKeyboard(.interactively)
                .overlay {
                    if models.isEmpty && !loading { Text("没有匹配的模型").font(.subheadline).foregroundStyle(.secondary) }
                }
                .onChange(of:app.activeModel) { _,id in reader.scrollTo(id,anchor:.top) }
            }
            Divider()
            if !searching {
                effortPanel
            }
        }
        .frame(minWidth:268,idealWidth:370,idealHeight:456)
        .background(Color.white)
        .buttonStyle(.plain)
        .disabled(app.busy)
        .onAppear {
            let profiles = (try? RelayProfiles.list()) ?? []
            saved = profiles.filter { $0.endpoint == app.endpoint }.map(\.model)
            if app.availableModels.isEmpty { refresh() }
        }
        .onChange(of:app.activeModel) { _,_ in preview = nil }
        .onChange(of:app.options.choices) { _,_ in preview = nil }
        .onDisappear { fetch?.cancel() }
    }

    private func modelRow(_ item:ModelInfo) -> some View {
        let active = app.activeModel == item.id
        return Button {
            do {
                if !active { try app.chooseModel(item) }
                searching = false
                query = ""
                issue = ""
            } catch { issue = error.localizedDescription }
        } label: {
            HStack(spacing:9) {
                Text(verbatim:item.id).font(.system(size:14,weight:active ? .semibold : .regular))
                    .lineLimit(2).truncationMode(.middle)
                Spacer(minLength:3)
                if let size = item.context {
                    Text(size.formatted(.number.notation(.compactName)))
                        .monospacedDigit().font(.caption).foregroundStyle(.secondary)
                        .accessibilityLabel("上下文 \(size) tokens")
                }
                Image(systemName:"checkmark").font(.system(size:13,weight:.semibold))
                    .opacity(active ? 1 : 0).frame(width:16)
            }
            .padding(.horizontal,12).frame(minHeight:44).contentShape(Rectangle())
            .background(active ? surface : .clear,in:RoundedRectangle(cornerRadius:11))
        }
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("pick-model-" + item.id)
    }

    @ViewBuilder private var effortPanel: some View {
        let levels = app.options.choices
        let anthropic = Connection.detect(app.endpoint) == .anthropic
        VStack(alignment:.leading,spacing:9) {
            HStack {
                Text("思考强度").font(.system(size:14,weight:.semibold))
                Spacer()
                EffortBars(level:preview ?? app.options.effort)
                Text((preview ?? app.options.effort).title).font(.subheadline.weight(.medium))
                    .contentTransition(.numericText())
            }
            if anthropic || levels.count < 2 {
                Text(anthropic ? "当前 Anthropic 接口使用模型默认设置" : "该模型仅支持默认强度")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ReasoningSlider(levels:levels,selection:Binding(
                    get:{ app.options.effort },set:{ app.setEffort($0) }),preview:$preview)
                    .id(app.activeModel)
                Text(app.options.supported == nil ? "中转站未声明可用档位，兼容性取决于模型。" : "仅显示当前模型支持的档位。")
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(2)
            }
        }.padding(.horizontal,18).padding(.top,15).padding(.bottom,18)
    }

    private func refresh() {
        guard !loading else { return }
        issue = ""
        loading = true
        fetch = Task { @MainActor in
            defer { loading = false }
            do { try await app.refreshModels() }
            catch { if !Task.isCancelled { issue = error.localizedDescription } }
        }
    }
}

/// Dots and labels share the same hit regions. Save one setting on release
/// while providing a live preview during the drag.
private struct ReasoningSlider: View {
    let levels: [ReasoningEffort]
    @Binding var selection: ReasoningEffort
    @Binding var preview: ReasoningEffort?
    @Environment(\.layoutDirection) private var direction

    private var position: Int { levels.firstIndex(of:preview ?? selection) ?? 0 }

    var body: some View {
        GeometryReader { proxy in
            let count = max(1,levels.count)
            let interval = proxy.size.width / CGFloat(count)
            let offset = (CGFloat(position) + 0.5) * interval
            let rtl = direction == .rightToLeft
            ZStack(alignment:.topLeading) {
                Capsule().fill(Color.primary.opacity(0.12))
                    .frame(width:interval * CGFloat(count - 1),height:4)
                    .offset(x:interval / 2,y:12)
                Capsule().fill(Color.primary)
                    .frame(width:interval * CGFloat(position),height:4)
                    .offset(x:interval / 2,y:12)
                HStack(spacing:0) {
                    ForEach(Array(levels.enumerated()),id:\.element) { index,level in
                        VStack(spacing:6) {
                            Circle().fill(index <= position ? Color.primary : Color(white:0.71))
                                .frame(width:7,height:7).frame(height:28)
                            Text(level.shortTitle).font(.system(size:12,weight:index == position ? .semibold : .regular))
                                .lineLimit(1).minimumScaleFactor(0.74)
                                .foregroundStyle(index == position ? Color.primary : .secondary)
                        }.frame(width:interval)
                    }
                }
                Circle().fill(Color.white)
                    .overlay(Circle().strokeBorder(Color.primary,lineWidth:2.5))
                    .shadow(color:.black.opacity(0.13),radius:2,y:1)
                    .frame(width:21,height:21).offset(x:offset - 10.5,y:3.5)
            }
            .frame(width:proxy.size.width,height:52,alignment:.topLeading)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance:0)
                .onChanged { value in
                    let x = rtl ? proxy.size.width - value.location.x : value.location.x
                    preview = level(x,interval)
                }
                .onEnded { value in
                    let x = rtl ? proxy.size.width - value.location.x : value.location.x
                    if let value = level(x,interval) { selection = value }
                    preview = nil
                })
            .animation(.easeOut(duration:0.12),value:position)
            .sensoryFeedback(.selection,trigger:position)
            .onDisappear { preview = nil }
        }
        .frame(height:52)
        .accessibilityElement(children:.ignore)
        .accessibilityLabel("思考强度")
        .accessibilityValue(selection.title)
        .accessibilityIdentifier("composer-effort-slider")
        .accessibilityAdjustableAction { change in
            switch change {
            case .increment: if position + 1 < levels.count { selection = levels[position + 1] }
            case .decrement: if position > 0 { selection = levels[position - 1] }
            @unknown default: break
            }
        }
    }

    private func level(_ x:CGFloat,_ width:CGFloat) -> ReasoningEffort? {
        guard !levels.isEmpty, width > 0, x.isFinite else { return nil }
        return levels[min(levels.count - 1,max(0,Int(x / width)))]
    }
}

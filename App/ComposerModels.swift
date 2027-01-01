import SwiftUI

struct ComposerModelControls: View {
    @EnvironmentObject private var app: Session

    var body: some View {
        let snapshot = app.currentContextUsageSnapshot()
        HStack(spacing: 6) {
            ComposerModels()
            if app.currentID != nil || !app.composerModel.isEmpty || snapshot.isCompacting {
                ChatContextUsageIndicator(snapshot: snapshot).fixedSize()
            }
        }
    }
}

private struct RelayMark: View {
    let station: ComposerRelay?
    let catalog: [ModelInfo]

    var body: some View {
        let first = station?.firstModel(in: catalog) ?? catalog.first?.id ?? ""
        let index = station?.colorIndex ?? 0
        // The same mask identifies the provider, with stable tints by endpoint.
        let hue = (Double(index) * 0.61803398875 + 0.44).truncatingRemainder(dividingBy: 1)
        let tint = Color(hue: hue, saturation: 0.76, brightness: 0.72)
        Group {
            if index == 0 {
                ModelFamilyIcon(modelID: first)
            } else {
                tint.mask { ModelFamilyIcon(modelID: first, accented: false) }
            }
        }.accessibilityHidden(true)
    }
}

struct ComposerModels: View {
    @EnvironmentObject private var app: Session
    @State private var presented = false
    @State private var station: ComposerRelay?

    var body: some View {
        let name = app.composerModel.isEmpty ? "选择模型" : app.composerModel
        Button {
            if app.chatEndpoint.isEmpty || app.composerModel.isEmpty || app.currentID == nil { app.tab = 3 }
            else { presented = true }
        } label: {
            HStack(spacing: 5) {
                RelayMark(station: station, catalog: app.chatModels).frame(width: 16, height: 16)
                Text(verbatim: name).font(.system(size: 14, weight: .medium))
                    .lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                    .rotationEffect(.degrees(presented ? 180 : 0))
            }
            .padding(.horizontal, 10).frame(height: 34)
            .background(surface, in: Capsule())
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("选择模型和思考强度")
        .accessibilityValue(name + "，" + app.options.effort.title + (app.composerFast ? "，Fast" : ""))
        .accessibilityIdentifier("composer-model")
        .disabled(app.busy)
        .popover(isPresented: $presented, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
            ComposerModelList()
                .environmentObject(app)
                .presentationDetents([.height(414), .large])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(22)
        }
        .onChange(of: app.busy) { _, busy in if busy { presented = false } }
        .onChange(of: app.chatEndpoint, initial: true) { _, endpoint in
            let stations = app.composerStations()
            station = stations.first { $0.id == endpoint }
        }
    }
}

private struct ComposerModelList: View {
    @EnvironmentObject private var app: Session
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var issue = ""
    @State private var loading = false
    @State private var fetch: Task<Void, Never>?
    @State private var stations = [ComposerRelay]()
    @State private var catalogs = [String: [ModelInfo]]()
    @State private var browsing = ""
    @FocusState private var searching: Bool
    @State private var preview: ReasoningEffort?
    @State private var confirmFast = false

    private var activeStation: Bool { browsing == app.chatEndpoint }

    var body: some View {
        VStack(spacing: 0) {
            searchBar
            Divider()
            if !issue.isEmpty {
                Text(verbatim: issue).font(.caption).foregroundStyle(.red)
                    .lineLimit(3).padding(.horizontal, 16).padding(.vertical, 4)
            }
            HStack(spacing: 0) {
                relayRail
                Divider()
                if let station = stations.first(where: { $0.id == browsing }) {
                    modelList(station)
                }
            }
            Divider()
            effortPanel
        }
        .frame(minWidth: 260, idealWidth: 370, idealHeight: 364)
        .background(Color.white)
        .buttonStyle(.plain)
        .disabled(app.busy)
        .onAppear {
            stations = app.composerStations()
            for station in stations {
                if let address = try? Connection.resolve(station.id) {
                    catalogs[station.id] = station.id == app.chatEndpoint ? app.chatModels : ModelCatalog.read(address)
                }
            }
            if let station = stations.first(where: { $0.id == app.chatEndpoint }) { browse(station) }
        }
        .onChange(of: app.composerModel) { _, _ in preview = nil }
        .onChange(of: app.options.choices) { _, _ in preview = nil }
        .onDisappear { fetch?.cancel() }
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("搜索本站模型", text: $query).focused($searching)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .submitLabel(.done).onSubmit { searching = false }
                .accessibilityIdentifier("composer-model-search")
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        .frame(width: 32, height: 44).contentShape(Rectangle())
                }.accessibilityLabel("清除搜索")
            }
            if loading {
                ProgressView().controlSize(.small).frame(width: 44, height: 44)
            } else {
                Button {
                    if let station = stations.first(where: { $0.id == browsing }) { refresh(station) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }.accessibilityLabel("拉取模型").accessibilityIdentifier("composer-refresh-models")
            }
            Button("完成") { dismiss() }
                .font(.subheadline.weight(.semibold)).frame(minWidth: 44, minHeight: 44)
        }
        .font(.subheadline).padding(.leading, 14).padding(.trailing, 6).padding(.top, 8)
    }

    private var relayRail: some View {
        ScrollView {
            VStack(spacing: 2) {
                ForEach(stations) { station in
                    let selected = station.id == browsing
                    Button { browse(station) } label: {
                        RelayMark(station: station, catalog: catalogs[station.id] ?? [])
                            .frame(width: 23, height: 23)
                            .frame(width: 40, height: 40)
                            .background(selected ? Color.black.opacity(0.09) : .clear,
                                        in: RoundedRectangle(cornerRadius: 11))
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel(station.id)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("composer-relay-" + station.id)
                    .contextMenu { Text(verbatim: station.id) }
                }
            }.padding(.vertical, 4)
        }.frame(width: 52)
    }

    private func modelList(_ station: ComposerRelay) -> some View {
        let current = activeStation ? app.composerModel : ""
        let models = station.choices(catalog: catalogs[station.id] ?? [], current: current,
                                     defaultModel: activeStation ? app.chatProfileModel : "", query: query)
        return ScrollViewReader { reader in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(models) { item in
                        modelRow(item, station: station, active: item.id == current)
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .overlay {
                if models.isEmpty && !loading { Text("没有匹配的模型").font(.subheadline).foregroundStyle(.secondary) }
            }
            .onAppear { if !current.isEmpty { reader.scrollTo(current, anchor: .center) } }
            .onChange(of: query) { _, new in
                if new.isEmpty && !current.isEmpty { reader.scrollTo(current, anchor: .center) }
                else if let first = models.first { reader.scrollTo(first.id, anchor: .top) }
            }
        }
        .id(station.id)
    }

    private func modelRow(_ item: ModelInfo, station: ComposerRelay, active: Bool) -> some View {
        Button {
            if active {
                searching = false
                query = ""
                issue = ""
            } else {
                select(item, at: station)
            }
        } label: {
            HStack(spacing: 6) {
                Text(verbatim: item.id).font(.system(size: 14, weight: active ? .semibold : .regular))
                    .lineLimit(2).truncationMode(.middle).multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                if let size = item.context {
                    Text(size.formatted(.number.notation(.compactName)))
                        .monospacedDigit().font(.caption).foregroundStyle(.secondary)
                        .accessibilityLabel("上下文 \(size) tokens")
                }
                if active { Image(systemName: "checkmark").font(.system(size: 13, weight: .semibold)) }
            }
            .padding(.horizontal, 12).frame(minHeight: 44).contentShape(Rectangle())
            .background(active ? Color.black.opacity(0.09) : .clear)
        }
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("pick-model-" + item.id)
    }

    private func select(_ item: ModelInfo, at station: ComposerRelay) {
        do {
            try app.chooseComposerModel(item, at: station)
            searching = false
            query = ""
            issue = ""
        } catch { issue = error.localizedDescription }
    }

    private var effortPanel: some View {
        let levels = app.options.choices
        let available = activeStation && Connection.detect(browsing) != .anthropic
        let adjustable = available && levels.count > 1
        let level = preview ?? app.options.effort
        return HStack(spacing: 10) {
            Text(!activeStation ? "先选模型" : level == .automatic ? "默认" : level.title)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1).fixedSize().frame(minWidth: 30).contentTransition(.numericText())
            ReasoningSlider(levels: adjustable ? levels : [.automatic], selection: Binding(
                get: { adjustable ? app.options.effort : .automatic }, set: { app.setEffort($0) }), preview: $preview)
                .id(browsing + "\n" + app.composerModel)
                .disabled(!adjustable).opacity(adjustable ? 1 : 0.4)
            Button {
                if app.composerFast { app.setComposerFast(false) }
                else { confirmFast = true }
            } label: {
                Label("Fast", systemImage: "bolt.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(available && app.composerFast ? Color.white : .primary)
                    .frame(width: 76, height: 32)
                    .background(available && app.composerFast ? Color.black : surface,
                                in: RoundedRectangle(cornerRadius: 10))
                    .frame(height: 44).contentShape(Rectangle())
            }
            .disabled(!available).opacity(available ? 1 : 0.4)
            .accessibilityIdentifier("composer-fast")
            .accessibilityValue(available && app.composerFast ? "已开启" : "已关闭")
            .confirmationDialog("Fast 会请求优先处理，中转站可能额外收费或不支持此选项。", isPresented: $confirmFast, titleVisibility: .visible) {
                Button("开启 Fast") { app.setComposerFast(true) }
            }
        }.padding(.horizontal, 14).padding(.vertical, 5)
    }

    private func browse(_ station: ComposerRelay) {
        fetch?.cancel()
        loading = false
        issue = ""
        preview = nil
        browsing = station.id
        if catalogs[station.id]?.first?.catalogIndex == nil { refresh(station) }
    }

    private func refresh(_ station: ComposerRelay) {
        guard !loading else { return }
        issue = ""
        loading = true
        fetch = Task { @MainActor in
            defer { if !Task.isCancelled { loading = false } }
            do {
                let catalog = try await app.refreshComposerRelay(station)
                guard !Task.isCancelled, browsing == station.id else { return }
                catalogs[station.id] = catalog
            } catch { if !Task.isCancelled { issue = error.localizedDescription } }
        }
    }
}

/// A drag previews each stop and saves the selected level on release.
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
            ZStack(alignment:.leading) {
                Capsule().fill(Color.black.opacity(0.10)).frame(height:16)
                Capsule().fill(Color.black.opacity(0.68)).frame(width:offset,height:16)
                HStack(spacing:0) {
                    ForEach(Array(levels.enumerated()),id:\.element) { index,_ in
                        Circle().fill(index <= position ? Color.white : Color(white:0.62))
                            .frame(width:4,height:4).frame(width:interval)
                    }
                }
                Circle().fill(Color.white)
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.22),lineWidth:1))
                    .shadow(color:.black.opacity(0.15),radius:2,y:1)
                    .frame(width:23,height:23).offset(x:offset - 11.5)
            }
            .frame(width:proxy.size.width,height:44,alignment:.leading)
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
        .frame(height:44)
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

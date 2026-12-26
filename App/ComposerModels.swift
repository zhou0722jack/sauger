import SwiftUI

struct ComposerModels: View {
    @EnvironmentObject private var app: Session
    @State private var presented = false

    var body: some View {
        Button {
            if app.endpoint.isEmpty || app.model.isEmpty || app.currentID == nil { app.tab = 3 }
            else { presented = true }
        } label: {
            HStack(spacing:5) {
                Image(systemName:app.fullAccess ? "lock.open" : "checkmark.shield")
                    .font(.system(size:12,weight:.medium)).foregroundStyle(.orange)
                Text(verbatim:app.activeModel.isEmpty ? "选择模型" : app.activeModel)
                    .font(.system(size:13,weight:.medium)).lineLimit(1).truncationMode(.middle)
                Image(systemName:"chevron.down").font(.system(size:10,weight:.medium)).foregroundStyle(muted)
            }.padding(.horizontal,11).frame(height:34).background(surface,in:Capsule())
        }
        .accessibilityIdentifier("composer-model")
        .disabled(app.busy)
        .popover(isPresented:$presented,arrowEdge:.bottom) {
            ComposerModelList()
                .presentationDetents([.medium,.large])
                .presentationDragIndicator(.visible)
        }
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

    private var choices: [ModelInfo] {
        ModelCatalog.choices(app.availableModels,current:app.activeModel,saved:saved + [app.model])
            .filter { query.isEmpty || $0.id.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        VStack(spacing:0) {
            HStack {
                Text("模型").font(.headline)
                Text("\(choices.count)").foregroundStyle(muted).font(.subheadline)
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                Button(loading ? "正在拉取" : "拉取模型",systemImage:"arrow.clockwise") { refresh() }
                    .font(.subheadline).disabled(loading || app.busy)
                    .accessibilityIdentifier("composer-refresh-models")
                Button { dismiss() } label: { Image(systemName:"xmark.circle.fill").foregroundStyle(muted) }
                    .accessibilityLabel("关闭")
            }.padding(.horizontal,16).padding(.vertical,12)
            HStack {
                Image(systemName:"magnifyingglass").foregroundStyle(muted)
                TextField("搜索模型",text:$query).textInputAutocapitalization(.never).autocorrectionDisabled()
                if !query.isEmpty { Button { query = "" } label: { Image(systemName:"xmark.circle.fill") } }
            }.padding(10).background(surface,in:RoundedRectangle(cornerRadius:12)).padding(.horizontal,14)
            if !issue.isEmpty {
                Text(issue).font(.caption).foregroundStyle(.red).padding(.horizontal,14).padding(.top,8)
            }
            List(choices) { item in
                Button {
                    do { try app.chooseModel(item); dismiss() }
                    catch { issue = error.localizedDescription }
                } label: {
                    HStack {
                        VStack(alignment:.leading,spacing:3) {
                            Text(verbatim:item.id).font(.subheadline).lineLimit(2)
                            if let context = item.context { Text("上下文 \(context.formatted())").font(.caption).foregroundStyle(muted) }
                        }
                        Spacer()
                        if app.activeModel == item.id { Image(systemName:"checkmark").font(.body.weight(.semibold)) }
                    }.contentShape(Rectangle())
                }.disabled(app.busy).accessibilityIdentifier("pick-model-" + item.id)
            }.listStyle(.plain)
                .overlay { if choices.isEmpty && !loading { Text("没有匹配的模型").foregroundStyle(muted) } }
            Divider()
            HStack {
                Text("仅切换本会话模型，保留上下文和草稿。").font(.caption).foregroundStyle(muted)
                Spacer()
                Button("设置") { dismiss(); app.tab = 3 }.font(.subheadline)
            }.padding(14)
        }.buttonStyle(.plain)
            .frame(minWidth:288,idealWidth:376,idealHeight:440)
            .onAppear {
                let profiles = (try? RelayProfiles.list()) ?? []
                saved = profiles.filter { $0.endpoint == app.endpoint }.map(\.model)
                if app.availableModels.isEmpty { refresh() }
            }
            .onDisappear { fetch?.cancel() }
    }

    private func refresh() {
        guard !loading else { return }
        issue = ""
        loading = true
        fetch = Task {
            defer { loading = false }
            do { try await app.refreshModels() }
            catch { if !Task.isCancelled { issue = error.localizedDescription } }
        }
    }
}

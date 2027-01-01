import SwiftUI

@MainActor
struct BotPatrolSuggestions: View {
    let bot: BotIdentity
    @ObservedObject var session: Session
    let onScan: () -> Void
    @State private var rows = [BotPatrol.Suggestion]()
    @State private var note = ""
    @State private var running = false

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Button(running ? "正在巡视…" : "立即只读巡视") { Task { await inspect() } }
                .buttonStyle(.borderedProminent)
                .disabled(running || session.busy || !bot.enabled)
                .accessibilityIdentifier("bot-settings-patrol-now")
            if !note.isEmpty { Text(note).font(.caption).foregroundStyle(.secondary) }
            ForEach(rows) { row in
                VStack(alignment:.leading,spacing:6) {
                    Text("P\(row.priority) · \(row.title)").font(.subheadline.bold())
                    Text(row.detail).font(.caption).textSelection(.enabled)
                    if let date = row.later, date > Date() {
                        Text("稍后再看 · " + date.formatted()).font(.caption)
                    }
                    HStack {
                        Button(row.existingItem == nil ? "采纳为待办" : "沿用原待办") { decide(row,"adopt") }
                        Button("明天再看") { decide(row,"later") }
                        Button("忽略") { decide(row,"ignore") }
                    }
                    .font(.caption).buttonStyle(.bordered).disabled(running || !bot.enabled)
                }.padding(12).frame(maxWidth:.infinity,alignment:.leading)
                    .background(.background,in:RoundedRectangle(cornerRadius:12))
            }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .onAppear { refresh() }
    }

    private func refresh() {
        do {
            let patrol = BotPatrol(origin:try session.patrolOrigin(bot))
            rows = try patrol.suggestions(includeDeferred:true)
        } catch { rows = []; note = error.localizedDescription }
    }

    private func inspect() async {
        guard !running else { return }
        running = true
        defer { running = false }
        do {
            let origin = try session.patrolOrigin(bot)
            guard let root = session.resolveBotWorkspace(for:bot.id).boundProjectRoot else { throw Failure("请先绑定项目") }
            let report = try await Task.detached(priority:.utility) {
                try BotPatrol(origin:origin).scan(Workspace(root)) {
                    guard let binding = try BotWorkspace.loadBinding(botID:origin.botID),
                          binding.directoryFingerprint == origin.fingerprint else { throw Failure("绑定已变化") }
                }
            }.value
            guard try session.patrolOrigin(bot) == origin else { throw Failure("巡视期间会话或工作空间已变化") }
            note = report.components(separatedBy:"\n").first ?? ""
            onScan()
            refresh()
        } catch { note = error.localizedDescription }
    }

    private func decide(_ row:BotPatrol.Suggestion,_ decision:String) {
        do {
            note = try BotPatrol(origin:session.patrolOrigin(bot)).decide(row.id,decision:decision)
            refresh()
        } catch { note = error.localizedDescription }
    }
}

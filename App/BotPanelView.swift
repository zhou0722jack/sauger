import SwiftUI

enum BotPanelTab: String, CaseIterable, Identifiable {
    case items = "事项"
    case chats = "聊天"
    case files = "文件"
    var id: String { rawValue }
}

/// Right-hand Bot panel matching reference screenshots 3–7 (and stablyai/orca MobileBotPanel).
/// On wide screens it docks beside Left Sidebar + Center Chat; on compact screens it presents
/// as a collapsible sheet. Entering Settings via the gear stays inside this panel and Back
/// restores the previous tab, filter, directory, and search state.
@MainActor
struct BotPanelView: View {
    let bot: BotIdentity
    @ObservedObject var session: Session
    @Binding var tab: BotPanelTab
    @Binding var showingSettings: Bool
    @Binding var settingsInitialSubpage: BotPanelSettingsView.Subpage?
    let compact: Bool
    let onClose: () -> Void

    // Items tab state
    @State private var items = [BotItem]()
    @State private var gates = [BotGate]()
    @State private var schedules = [BotSchedule]()
    @State private var upkeepOverview: BotUpkeep.Overview?
    @State private var prefs = BotPreferences()
    @State private var needsYouOnly = false
    @State private var showClosed = false
    @State private var showingNewItem = false
    @State private var newItemTitle = ""
    @State private var newItemDetail = ""
    @State private var selectedItem: BotItem?
    @State private var showingNewSchedule = false
    @State private var scheduleDraft: BotSchedule?
    @State private var showingItemsHub = false
    @State private var showingGatesHub = false
    @State private var showingUpkeepHub = false

    // Chats tab state
    @State private var homeChat: Conversation?
    @State private var taskChats = [Conversation]()
    @State private var chatPreviews = [String: String]()
    @State private var legacyBuckets = [BotChats.LegacyBucket]()
    @State private var showLegacySection = false
    @State private var inspectingLegacy: LegacySelection?
    @State private var workers = [BotWorker]()
    @State private var inspectingWorker: BotWorker?
    @State private var chatsSearch = ""
    @State private var showingNewTaskChat = false
    @State private var newTaskChatTitle = ""
    @State private var showingWorkersHub = false

    private struct LegacySelection: Identifiable {
        let bucket: BotChats.LegacyBucket
        let conversation: Conversation
        let isHome: Bool
        var id: String { bucket.id + ":" + conversation.id }
    }

    // Files tab state (strictly confined to this Bot's BotFiles workspace)
    @State private var filesSubpath = "."
    @State private var filesSearch = ""
    @State private var fileItems = [BotFiles.Item]()
    @State private var selectedFile: BotFiles.Item?
    @State private var showingNewFilePrompt = false
    @State private var creatingFolder = false
    @State private var newEntryName = ""

    @State private var issue = ""
    @State private var relativeClock = Date()
    @State private var containerBottomInset: CGFloat = 0
    @State private var effectiveBottomInset: CGFloat = 0

    private let panelSurface = Color(red: 0.955, green: 0.955, blue: 0.965)

    private var bottomBarPadding: CGFloat {
        CGFloat(
            MainInterfaceLayout.bottomChromeMetrics(
                containerBottomInset: Double(containerBottomInset),
                effectiveBottomInset: Double(effectiveBottomInset)
            ).extraBottomPadding
        )
    }

    private func updateContainerBottomInset(_ next: CGFloat) {
        guard next.isFinite, next >= 0, abs(containerBottomInset - next) > 0.5 else { return }
        containerBottomInset = next
    }

    private func updateEffectiveBottomInset(_ next: CGFloat) {
        guard next.isFinite, next >= 0, abs(effectiveBottomInset - next) > 0.5 else { return }
        effectiveBottomInset = next
    }

    private var bottomInsetProbe: some View {
        ZStack {
            GeometryReader { proxy in
                Color.clear
                    .onChange(of: proxy.safeAreaInsets.bottom, initial: true) { _, next in
                        updateEffectiveBottomInset(next)
                    }
            }
            GeometryReader { proxy in
                Color.clear
                    .onChange(of: proxy.safeAreaInsets.bottom, initial: true) { _, next in
                        updateContainerBottomInset(next)
                    }
            }
            .ignoresSafeArea(.keyboard)
        }
        .allowsHitTesting(false)
    }

    private var effectiveModelShort: String {
        if !bot.model.isEmpty { return bot.model }
        return session.model.isEmpty ? "默认模型" : session.model
    }

    private var pendingGates: [BotGate] {
        gates.filter(\.pending)
    }

    private var needsYouCount: Int {
        items.filter { $0.status == .needsYou }.count + pendingGates.count
    }

    private var openItems: [BotItem] {
        items.filter { !$0.status.closed && (!needsYouOnly || $0.status == .needsYou) }
    }

    private var closedItems: [BotItem] {
        items.filter { $0.status.closed }
    }

    private var hasPatrolSchedule: Bool {
        if let id = prefs.patrolScheduleID,
           schedules.contains(where: { $0.id == id && $0.enabled }) {
            return true
        }
        return schedules.contains(where: { $0.automation?.action == .patrol && $0.enabled })
    }

    var body: some View {
        Group {
            if showingSettings {
                BotPanelSettingsView(
                    bot: bot,
                    session: session,
                    onBack: {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            showingSettings = false
                            settingsInitialSubpage = nil
                        }
                        reloadAll()
                    },
                    onDeleted: {
                        showingSettings = false
                        settingsInitialSubpage = nil
                        onClose()
                    },
                    initialSubpage: settingsInitialSubpage
                )
            } else {
                mainPanel
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(panelSurface, ignoresSafeAreaEdges: .all)
        .background { bottomInsetProbe }
        .accessibilityIdentifier("bot-panel-root")
        .onAppear { reloadAll() }
        .task {
            while !Task.isCancelled {
                relativeClock = Date()
                do { try await Task.sleep(for: .seconds(30)) } catch { break }
            }
        }
        .onChange(of: bot.id) { _, _ in
            filesSubpath = "."
            filesSearch = ""
            chatsSearch = ""
            needsYouOnly = false
            showClosed = false
            reloadAll()
        }
        .onChange(of: session.busy) { _, busy in
            if !busy {
                relativeClock = Date()
                reloadAll()
            }
        }
        .onChange(of: session.currentID) { _, _ in reloadChats() }
        .onChange(of: filesSubpath) { _, _ in reloadFiles() }
        .onChange(of: filesSearch) { _, _ in reloadFiles() }
        .alert("新建事项", isPresented: $showingNewItem) {
            TextField("事项标题", text: $newItemTitle)
            TextField("说明（可选）", text: $newItemDetail)
            Button("取消", role: .cancel) {}
            Button("创建") { createItem() }
                .disabled(newItemTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("新建任务聊天", isPresented: $showingNewTaskChat) {
            TextField("任务名称", text: $newTaskChatTitle)
            Button("取消", role: .cancel) {}
            Button("创建并进入") { createTaskChat() }
                .disabled((try? BotChats.checkedTitle(newTaskChatTitle)) == nil)
        }
        .alert(creatingFolder ? "新建文件夹" : "新建文件", isPresented: $showingNewFilePrompt) {
            TextField(creatingFolder ? "文件夹名称" : "文件名，如 note.md", text: $newEntryName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("取消", role: .cancel) {}
            Button("创建") { createBotFileEntry() }
                .disabled(newEntryName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: {
            Text(filesSubpath == "." ? "\(bot.name) 专属目录" : "\(bot.name)/\(filesSubpath)")
        }
        .sheet(item: $selectedFile, onDismiss: reloadFiles) { entry in
            BotFileEditorSheet(bot: bot, entry: entry)
        }
        .sheet(item: $scheduleDraft, onDismiss: reloadItems) { draft in
            BotPanelScheduleSheet(item: draft)
        }
        .sheet(isPresented: $showingItemsHub, onDismiss: reloadItems) {
            NavigationStack {
                BotItemsView(bot: bot, session: session)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { showingItemsHub = false } } }
            }
            .tint(Color(white: 0.09))
            .preferredColorScheme(.light)
        }
        .sheet(isPresented: $showingGatesHub, onDismiss: reloadItems) {
            NavigationStack {
                BotGatesView(bot: bot, session: session)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { showingGatesHub = false } } }
            }
            .tint(Color(white: 0.09))
            .preferredColorScheme(.light)
        }
        .sheet(isPresented: $showingUpkeepHub, onDismiss: reloadItems) {
            NavigationStack {
                BotUpkeepView(bot: bot, session: session)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { showingUpkeepHub = false } } }
            }
            .tint(Color(white: 0.09))
            .preferredColorScheme(.light)
        }
        .sheet(isPresented: $showingWorkersHub, onDismiss: reloadChats) {
            NavigationStack {
                BotWorkersView(bot: bot, session: session) {
                    showingWorkersHub = false
                    if compact { onClose() }
                }
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { showingWorkersHub = false } } }
            }
            .tint(Color(white: 0.09))
            .preferredColorScheme(.light)
        }
        .sheet(item: $inspectingWorker, onDismiss: reloadChats) { worker in
            NavigationStack {
                WorkerConversation(worker: worker, session: session) {
                    inspectingWorker = nil
                    if compact { onClose() }
                }
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { inspectingWorker = nil } } }
            }
            .tint(Color(white: 0.09))
            .preferredColorScheme(.light)
        }
        .sheet(item: $selectedItem, onDismiss: reloadItems) { item in
            BotPanelItemQuickSheet(bot: bot, item: item, session: session) {
                selectedItem = nil
                if compact { onClose() }
            }
        }
        .sheet(item: $inspectingLegacy, onDismiss: reloadChats) { selection in
            BotLegacyChatRecoverySheet(
                bot: bot,
                bucket: selection.bucket,
                conversation: selection.conversation,
                isHome: selection.isHome,
                session: session
            ) { migratedID in
                reloadChats()
                switchToChat(migratedID)
            }
        }
    }

    // MARK: - Main Panel Header & Switcher

    private var mainPanel: some View {
        VStack(spacing: 0) {
            panelHeader
            segmentedControl
                .padding(.horizontal, 14)
                .padding(.top, 4)
                .padding(.bottom, 10)

            if !issue.isEmpty {
                SettingsNotice(tone: .warning, text: issue)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
            }

            switch tab {
            case .items:
                itemsTabBody
            case .chats:
                chatsTabBody
            case .files:
                filesTabBody
            }
        }
    }

    private var panelHeader: some View {
        HStack(spacing: 2) {
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color.primary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭右侧栏")
            .accessibilityIdentifier("bot-panel-close")

            VStack(spacing: 1) {
                let res = session.resolveBotWorkspace(for: bot.id)
                Text(verbatim: bot.name)
                    .font(.system(size: 15.5, weight: .semibold))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                Text(verbatim: "\(effectiveModelShort) · \(res.shortLocationBadge)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(res.isBrokenBinding ? Color.orange : muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .layoutPriority(-1)
            .allowsHitTesting(false)

            HStack(spacing: 0) {
                if tab == .items {
                    Button {
                        withAnimation(.easeInOut(duration: 0.14)) { needsYouOnly.toggle() }
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(needsYouOnly ? Color.white : Color.primary)
                            .frame(width: 32, height: 32)
                            .background(
                                needsYouOnly ? Color(white: 0.12) : Color.clear,
                                in: Circle()
                            )
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(needsYouOnly ? "显示全部事项" : "仅看需要你的事项")
                    .accessibilityIdentifier("bot-panel-filter")
                }

                Button {
                    settingsInitialSubpage = nil
                    withAnimation(.easeInOut(duration: 0.16)) { showingSettings = true }
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(Color.primary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Bot 设置")
                .accessibilityIdentifier("bot-panel-settings")
            }
        }
        .padding(.horizontal, 4)
        .frame(height: 50)
    }

    private var segmentedControl: some View {
        HStack(spacing: 4) {
            ForEach(BotPanelTab.allCases) { segment in
                let selected = tab == segment
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { tab = segment }
                } label: {
                    HStack(spacing: 5) {
                        Text(segment.rawValue)
                            .font(.system(size: 13.5, weight: selected ? .semibold : .medium))
                            .foregroundStyle(selected ? Color.primary : muted)
                        if segment == .items && needsYouCount > 0 {
                            Text("\(needsYouCount)")
                                .font(.system(size: 10.5, weight: .bold))
                                .monospacedDigit()
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.orange, in: Capsule())
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(
                        selected ? Color(white: 0.90) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("bot-panel-tab-" + segment.rawValue)
            }
        }
        .padding(4)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
    }

    // MARK: - Tab 1: 事项 (Screenshot 3)

    private var itemsTabBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if !pendingGates.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(Array(pendingGates.enumerated()), id: \.element.id) { idx, gate in
                            Button { showingGatesHub = true } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "hand.raised.fill")
                                        .font(.system(size: 14))
                                        .foregroundStyle(.orange)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("待确认决策")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.orange)
                                        Text(verbatim: gate.question)
                                            .font(.subheadline)
                                            .foregroundStyle(Color.primary)
                                            .lineLimit(2)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(muted)
                                }
                                .padding(12)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            if idx < pendingGates.count - 1 { Divider().padding(.leading, 12).opacity(0.5) }
                        }
                    }
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }

                // Open items or empty status row
                if openItems.isEmpty && pendingGates.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle")
                            .font(.system(size: 14))
                            .foregroundStyle(muted)
                        Text(needsYouOnly ? "暂无需要你处理的事项" : "暂无事项需要你")
                            .font(.subheadline)
                            .foregroundStyle(muted)
                        Spacer()
                        Button {
                            newItemTitle = ""
                            newItemDetail = ""
                            showingNewItem = true
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Color.primary)
                                .frame(width: 28, height: 28)
                                .background(Color.white, in: Circle())
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("新建事项")
                        .accessibilityIdentifier("bot-panel-new-item")
                    }
                    .padding(.leading, 6)
                    .padding(.top, 4)
                } else {
                    HStack {
                        Text(needsYouOnly ? "需要你  \(openItems.count)" : "待办事项  \(openItems.count)")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(muted)
                        Spacer()
                        Button {
                            newItemTitle = ""
                            newItemDetail = ""
                            showingNewItem = true
                        } label: {
                            Label("新建", systemImage: "plus")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Color.primary)
                                .padding(.horizontal, 6)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("bot-panel-new-item")
                    }
                    .padding(.leading, 4)

                    VStack(spacing: 0) {
                        ForEach(Array(openItems.enumerated()), id: \.element.id) { idx, item in
                            let stale = prefs.staleDays.isStale(item, now: relativeClock)
                            Button { selectedItem = item } label: {
                                HStack(alignment: .top, spacing: 10) {
                                    Circle()
                                        .fill(item.status == .needsYou ? Color.orange : (item.status == .working ? mint : Color(white: 0.7)))
                                        .frame(width: 8, height: 8)
                                        .padding(.top, 6)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(verbatim: item.title)
                                            .font(.system(size: 14.5, weight: .medium))
                                            .foregroundStyle(Color.primary)
                                            .lineLimit(2)
                                        HStack(spacing: 6) {
                                            Text(item.status.title)
                                                .foregroundStyle(item.status == .needsYou ? .orange : muted)
                                            if stale {
                                                Text("· 长期无活动")
                                                    .foregroundStyle(.orange)
                                            }
                                            Text("· " + SidebarRelativeTime.format(item.modified, relativeTo: relativeClock))
                                                .foregroundStyle(muted)
                                        }
                                        .font(.caption)
                                    }
                                    Spacer(minLength: 4)
                                    Image(systemName: "chevron.right")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(muted.opacity(0.65))
                                        .padding(.top, 4)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 11)
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            if idx < openItems.count - 1 { Divider().padding(.leading, 32).opacity(0.5) }
                        }
                    }
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }

                // Closed items row (matches Screenshot 3: "已关闭  9  >")
                VStack(spacing: 0) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) { showClosed.toggle() }
                    } label: {
                        HStack(spacing: 8) {
                            Text("已关闭")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Color.primary)
                            Text("\(closedItems.count)")
                                .font(.system(size: 13.5))
                                .monospacedDigit()
                                .foregroundStyle(muted)
                            Spacer()
                            Image(systemName: showClosed ? "chevron.down" : "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(muted)
                        }
                        .padding(.horizontal, 6)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("bot-panel-closed-toggle")

                    if showClosed {
                        if closedItems.isEmpty {
                            Text("还没有已关闭的事项")
                                .font(.caption)
                                .foregroundStyle(muted)
                                .padding(.horizontal, 6)
                                .padding(.bottom, 6)
                        } else {
                            VStack(spacing: 0) {
                                ForEach(Array(closedItems.prefix(20).enumerated()), id: \.element.id) { idx, item in
                                    Button { selectedItem = item } label: {
                                        HStack {
                                            Image(systemName: item.status == .done ? "checkmark.circle.fill" : "xmark.circle")
                                                .font(.caption)
                                                .foregroundStyle(muted)
                                            Text(verbatim: item.title)
                                                .font(.subheadline)
                                                .foregroundStyle(muted)
                                                .lineLimit(1)
                                            Spacer()
                                            Text(SidebarRelativeTime.format(item.modified, relativeTo: relativeClock))
                                                .font(.caption2)
                                                .foregroundStyle(muted)
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 9)
                                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    if idx < min(closedItems.count, 20) - 1 {
                                        Divider().padding(.leading, 30).opacity(0.5)
                                    }
                                }
                            }
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                    }
                }

                // 自动化 section (matches Screenshot 3)
                VStack(alignment: .leading, spacing: 8) {
                    Text("自动化")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(muted)
                        .padding(.horizontal, 6)

                    Button {
                        startNewAutomation()
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "plus")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(Color.primary)
                            Text("新建自动化")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(Color.primary)
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .frame(height: 46)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(session.busy)
                    .opacity(session.busy ? 0.38 : 1)
                    .accessibilityIdentifier("bot-panel-new-automation")

                    if !schedules.isEmpty {
                        VStack(spacing: 0) {
                            ForEach(Array(schedules.enumerated()), id: \.element.id) { idx, entry in
                                HStack(spacing: 10) {
                                    Button {
                                        if entry.automation?.single == true { issue = "请在 Bot 聊天中修改一次性提醒或事件条件" }
                                        else { scheduleDraft = entry }
                                    } label: {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(verbatim: entry.title)
                                                .font(.subheadline.weight(.medium))
                                                .foregroundStyle(Color.primary)
                                                .lineLimit(1)
                                            Text(verbatim: entry.detail)
                                                .font(.caption)
                                                .foregroundStyle(muted)
                                                .lineLimit(1)
                                        }
                                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    Toggle("", isOn: Binding(
                                        get: { entry.enabled },
                                        set: { val in
                                            var updated = entry
                                            updated.enabled = val
                                            do {
                                                _ = try BotSchedules().save(updated)
                                                reloadItems()
                                            } catch { issue = error.localizedDescription }
                                        }
                                    ))
                                    .labelsHidden()
                                    .disabled(entry.automation?.fired == true)
                                    .tint(Color(white: 0.1))
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                if idx < schedules.count - 1 { Divider().padding(.leading, 14).opacity(0.5) }
                            }
                        }
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                }

                // 建议 section (matches Screenshot 3)
                VStack(alignment: .leading, spacing: 8) {
                    Text("建议")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(muted)
                        .padding(.horizontal, 6)

                    if let proposal = upkeepOverview?.proposal {
                        Button { showingUpkeepHub = true } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("记忆维护有新建议")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(Color.primary)
                                Text("建议新增 \(proposal.additions) 条记忆，移除 \(proposal.duplicates) 条重复记录。点此审阅。")
                                    .font(.caption)
                                    .foregroundStyle(muted)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }

                    if !hasPatrolSchedule {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(verbatim: "\(bot.name) 还没有巡视过。可以在设置中立即巡视，或配置定期巡视计划。")
                                .font(.footnote)
                                .foregroundStyle(muted)
                                .fixedSize(horizontal: false, vertical: true)
                            Button {
                                settingsInitialSubpage = .patrol
                                withAnimation(.easeInOut(duration: 0.16)) { showingSettings = true }
                            } label: {
                                Text("前往巡视设置")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Color.primary)
                                    .frame(minHeight: 44, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 6)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 4)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
    }

    // MARK: - Tab 2: 聊天 (Screenshot 4)

    private var filteredTaskChats: [Conversation] {
        let q = chatsSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return taskChats }
        return taskChats.filter { chat in
            chat.title.localizedCaseInsensitiveContains(q) ||
                (chatPreviews[chat.id]?.localizedCaseInsensitiveContains(q) == true)
        }
    }

    private var filteredWorkers: [BotWorker] {
        let q = chatsSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return workers }
        return workers.filter { w in
            w.taskName.localizedCaseInsensitiveContains(q) ||
                w.message.localizedCaseInsensitiveContains(q) ||
                w.status.title.localizedCaseInsensitiveContains(q)
        }
    }

    private var homeMatchesSearch: Bool {
        let q = chatsSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return true }
        if "主聊天 主会话".localizedCaseInsensitiveContains(q) { return true }
        if let id = homeChat?.id, chatPreviews[id]?.localizedCaseInsensitiveContains(q) == true { return true }
        return false
    }

    private var chatsTabBody: some View {
        let resolution = session.resolveBotWorkspace(for: bot.id)
        let migratedIDs = BotWorkspace.migratedLegacyChatIDs(botID: bot.id)
        return VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if resolution.isBrokenBinding {
                        Button {
                            settingsInitialSubpage = .workspace
                            withAnimation(.easeInOut(duration: 0.16)) { showingSettings = true }
                        } label: {
                            SettingsNotice(tone: .warning, text: (resolution.issueMessage ?? "绑定目录不可用") + " 点此处理。")
                        }
                        .buttonStyle(.plain)
                    }

                    HStack {
                        Text("聊天  \(1 + taskChats.count)")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(muted)
                        Spacer()
                        Button {
                            newTaskChatTitle = ""
                            showingNewTaskChat = true
                        } label: {
                            Label("新聊天", systemImage: "plus")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Color.primary)
                                .padding(.horizontal, 6)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(session.busy)
                        .opacity(session.busy ? 0.38 : 1)
                        .accessibilityIdentifier("bot-panel-new-chat")
                    }
                    .padding(.leading, 4)

                    let showHome = homeMatchesSearch
                    if showHome || !filteredTaskChats.isEmpty {
                        VStack(spacing: 0) {
                            if showHome {
                                let isHomeSelected = session.currentBot?.id == bot.id &&
                                    (homeChat == nil || session.currentID == homeChat?.id)
                                let homeBusy = isHomeSelected && session.busy && session.sendingToWorker == nil
                                let homeSubtitle: String = {
                                    if homeBusy { return "正在回复..." }
                                    if let id = homeChat?.id, let preview = chatPreviews[id], !preview.isEmpty {
                                        return preview
                                    }
                                    return resolution.shortLocationBadge
                                }()
                                Button {
                                    switchToChat(nil)
                                } label: {
                                    chatRowContent(
                                        icon: "house",
                                        title: "主聊天",
                                        subtitle: homeSubtitle,
                                        date: homeChat?.turnEndedAt,
                                        isActive: isHomeSelected && session.workerChat == nil,
                                        isBusy: homeBusy
                                    )
                                }
                                .buttonStyle(.plain)
                                .disabled(session.busy && !isHomeSelected)
                                .accessibilityIdentifier("bot-panel-chat-home")
                            }

                            ForEach(Array(filteredTaskChats.enumerated()), id: \.element.id) { idx, chat in
                                if showHome || idx > 0 { Divider().padding(.leading, 44).opacity(0.5) }
                                let isSelected = session.currentBot?.id == bot.id && session.currentID == chat.id
                                let isBusy = isSelected && session.busy && session.sendingToWorker == nil
                                let subtitle = isBusy ? "正在回复..." : (chatPreviews[chat.id] ?? "\(chat.count) 条记录")
                                Button {
                                    switchToChat(chat.id)
                                } label: {
                                    chatRowContent(
                                        icon: chat.pinned ? "pin.fill" : "bubble.left",
                                        title: chat.title,
                                        subtitle: subtitle,
                                        date: chat.turnEndedAt,
                                        isActive: isSelected && session.workerChat == nil,
                                        isBusy: isBusy
                                    )
                                }
                                .buttonStyle(.plain)
                                .disabled(session.busy && !isSelected)
                                .accessibilityIdentifier("bot-panel-chat-" + chat.id)
                            }
                        }
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }

                    if !legacyBuckets.isEmpty {
                        let totalLegacy = legacyBuckets.reduce(0) { $0 + $1.totalChats }
                        VStack(alignment: .leading, spacing: 8) {
                            Button {
                                withAnimation(.easeInOut(duration: 0.15)) { showLegacySection.toggle() }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "clock.arrow.circlepath")
                                        .font(.caption)
                                        .foregroundStyle(muted)
                                    Text("历史项目会话（已保护）  \(totalLegacy)")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(muted)
                                    Spacer()
                                    Image(systemName: showLegacySection ? "chevron.down" : "chevron.right")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(muted)
                                }
                                .padding(.horizontal, 4)
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("bot-panel-legacy-toggle")

                            if showLegacySection {
                                Text("旧版按项目保存的记录已隔离保留，不会自动混入跨项目上下文。点按可只读查看或显式无损迁移。")
                                    .font(.caption2)
                                    .foregroundStyle(muted)
                                    .padding(.horizontal, 4)
                                ForEach(legacyBuckets) { bucket in
                                    VStack(alignment: .leading, spacing: 0) {
                                        Text(verbatim: "\(bucket.project.isEmpty ? "旧项目" : bucket.project) · \(bucket.endpointHost)")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(muted)
                                            .padding(.horizontal, 12)
                                            .padding(.top, 9)
                                            .padding(.bottom, 5)
                                        let rows: [(conv: Conversation, isHome: Bool)] =
                                            (bucket.home.map { [($0, true)] } ?? []) + bucket.tasks.map { ($0, false) }
                                        ForEach(Array(rows.enumerated()), id: \.element.conv.id) { idx, entry in
                                            if idx > 0 { Divider().padding(.leading, 40).opacity(0.45) }
                                            Button {
                                                inspectingLegacy = LegacySelection(
                                                    bucket: bucket,
                                                    conversation: entry.conv,
                                                    isHome: entry.isHome
                                                )
                                            } label: {
                                                HStack(spacing: 10) {
                                                    Image(systemName: entry.isHome ? "house" : "bubble.left")
                                                        .font(.caption)
                                                        .foregroundStyle(muted)
                                                        .frame(width: 20)
                                                    VStack(alignment: .leading, spacing: 1) {
                                                        Text(verbatim: entry.isHome ? "原主会话" : entry.conv.title)
                                                            .font(.subheadline)
                                                            .foregroundStyle(Color.primary)
                                                            .lineLimit(1)
                                                        Text("\(entry.conv.count) 条记录" + (migratedIDs.contains(entry.conv.id) ? " · 已迁移副本" : ""))
                                                            .font(.caption2)
                                                            .foregroundStyle(muted)
                                                    }
                                                    Spacer()
                                                    Image(systemName: "chevron.right")
                                                        .font(.caption2)
                                                        .foregroundStyle(muted)
                                                }
                                                .padding(.horizontal, 12)
                                                .padding(.vertical, 9)
                                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                                .contentShape(Rectangle())
                                            }
                                            .buttonStyle(.plain)
                                            .accessibilityIdentifier("bot-panel-legacy-" + entry.conv.id)
                                        }
                                    }
                                    .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                }
                            }
                        }
                    }

                    if !filteredWorkers.isEmpty {
                        HStack {
                            Text("工作者  \(filteredWorkers.count)")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(muted)
                            Spacer()
                            Button {
                                showingWorkersHub = true
                            } label: {
                                Text("全部")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(Color.primary)
                                    .padding(.horizontal, 6)
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.leading, 4)

                        VStack(spacing: 0) {
                            ForEach(Array(filteredWorkers.prefix(15).enumerated()), id: \.element.id) { idx, worker in
                                Button {
                                    if worker.originConversationID == nil {
                                        inspectingWorker = worker
                                    } else {
                                        session.openWorkerChat(.init(source: .bot(worker, botName: bot.name)))
                                        if compact { onClose() }
                                    }
                                } label: {
                                    HStack(spacing: 10) {
                                        ModelFamilyIcon(modelID: worker.model)
                                            .frame(width: 20, height: 20)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(verbatim: worker.taskName)
                                                .font(.system(size: 14.5, weight: .medium))
                                                .foregroundStyle(Color.primary)
                                                .lineLimit(1)
                                            let acTag = worker.autoCommit?.state == .committed
                                                ? " · 已提交 \(worker.autoCommit?.shortCommitSHA ?? "")"
                                                : (worker.autoCommit?.isCountdownActive == true
                                                    ? " · \(worker.autoCommit?.remainingSeconds(at: relativeClock) ?? 0)s 自动提交"
                                                    : (worker.autoCommit?.state == .retained ? " · 已保留现场" : ""))
                                            Text(verbatim: "\(worker.status.title) · \(worker.model)\(acTag)")
                                                .font(.caption)
                                                .foregroundStyle(worker.status == .failed ? Color.red : (worker.autoCommit?.state == .retained ? Color.orange : muted))
                                                .lineLimit(1)
                                        }
                                        Spacer(minLength: 4)
                                        if worker.status != .running, let age = SidebarRelativeTime.sinceEnd(worker.completedAt, now: relativeClock) {
                                            Text(verbatim: age).font(.caption).foregroundStyle(muted)
                                        }
                                        Image(systemName: "chevron.right")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(muted.opacity(0.65))
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 10)
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button("查看详情与管理上下文") { inspectingWorker = worker }
                                }
                                if idx < min(filteredWorkers.count, 15) - 1 {
                                    Divider().padding(.leading, 48).opacity(0.5)
                                }
                            }
                        }
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }

                    if !showHome && filteredTaskChats.isEmpty && filteredWorkers.isEmpty {
                        Text("没有匹配的聊天或工作者")
                            .font(.subheadline)
                            .foregroundStyle(muted)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 28)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 4)
                .padding(.bottom, 16)
            }
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)

            // Bottom search bar matching Screenshot 4
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14))
                    .foregroundStyle(muted)
                TextField("搜索聊天和工作者", text: $chatsSearch)
                    .font(.system(size: 14))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("bot-panel-chats-search")
                if !chatsSearch.isEmpty {
                    Button { chatsSearch = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(muted)
                            .frame(width: 36, height: 40)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜索")
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, chatsSearch.isEmpty ? 14 : 4)
            .frame(height: 40)
            .background(Color.white, in: Capsule())
            .overlay(Capsule().stroke(Color.black.opacity(0.06), lineWidth: 0.8))
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, bottomBarPadding)
        }
    }

    private func chatRowContent(
        icon: String,
        title: String,
        subtitle: String,
        date: Date?,
        isActive: Bool,
        isBusy: Bool
    ) -> some View {
        HStack(spacing: 12) {
            ZStack {
                if isBusy {
                    ProgressView().controlSize(.mini).tint(.orange)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(isActive ? Color.primary : muted)
                }
            }
            .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                    .font(.system(size: 15, weight: isActive ? .semibold : .medium))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                Text(verbatim: subtitle)
                    .font(.caption)
                    .foregroundStyle(isBusy ? Color.orange : muted)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            if !isBusy, let age = SidebarRelativeTime.sinceEnd(date, now: relativeClock) {
                Text(verbatim: age)
                    .font(.caption)
                    .foregroundStyle(muted)
                    .fixedSize()
            }
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(muted.opacity(0.65))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(isActive ? Color.black.opacity(0.035) : Color.clear)
        .contentShape(Rectangle())
    }

    // MARK: - Tab 3: 文件 (Screenshot 5)

    private var filesTabBody: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if filesSubpath != "." && filesSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button {
                            let parent = filesSubpath.split(separator: "/").dropLast().joined(separator: "/")
                            filesSubpath = parent.isEmpty ? "." : parent
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "chevron.left")
                                    .font(.caption.weight(.semibold))
                                Text("上级目录 · \(filesSubpath)")
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(Color.primary)
                            .padding(.horizontal, 8)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }

                    if fileItems.isEmpty {
                        Text(filesSearch.isEmpty ? "该目录为空" : "没有匹配的文件")
                            .font(.subheadline)
                            .foregroundStyle(muted)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 28)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(fileItems.enumerated()), id: \.element.id) { idx, item in
                                Button {
                                    if item.isDirectory {
                                        filesSearch = ""
                                        filesSubpath = item.path
                                    } else {
                                        selectedFile = item
                                    }
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: item.isDirectory ? "folder" : "doc.text")
                                            .font(.system(size: 16, weight: .regular))
                                            .foregroundStyle(Color(white: 0.25))
                                            .frame(width: 22)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(verbatim: item.name)
                                                .font(.system(size: 15))
                                                .foregroundStyle(Color.primary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                            if !filesSearch.isEmpty && item.path != item.name {
                                                Text(verbatim: item.path)
                                                    .font(.caption2)
                                                    .foregroundStyle(muted)
                                                    .lineLimit(1)
                                            }
                                        }
                                        Spacer(minLength: 6)
                                        if item.readOnly {
                                            Text("只读")
                                                .font(.caption2)
                                                .foregroundStyle(muted)
                                        }
                                        if item.isDirectory {
                                            Image(systemName: "chevron.right")
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(muted.opacity(0.65))
                                        }
                                    }
                                    .padding(.horizontal, 14)
                                    .frame(minHeight: 46)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("bot-file-" + item.path)
                                if idx < fileItems.count - 1 {
                                    Divider().padding(.leading, 48).opacity(0.45)
                                }
                            }
                        }
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 4)
                .padding(.bottom, 16)
            }
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)

            // Bottom search + dark circular "+" button matching Screenshot 5
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14))
                        .foregroundStyle(muted)
                    TextField("搜索文件", text: $filesSearch)
                        .font(.system(size: 14))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("bot-panel-files-search")
                    if !filesSearch.isEmpty {
                        Button { filesSearch = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(muted)
                                .frame(width: 36, height: 40)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清除搜索")
                    }
                }
                .padding(.leading, 14)
                .padding(.trailing, filesSearch.isEmpty ? 14 : 4)
                .frame(height: 40)
                .background(Color.white, in: Capsule())
                .overlay(Capsule().stroke(Color.black.opacity(0.06), lineWidth: 0.8))

                Menu {
                    Button("新建文件", systemImage: "doc.badge.plus") {
                        creatingFolder = false
                        newEntryName = ""
                        showingNewFilePrompt = true
                    }
                    Button("新建文件夹", systemImage: "folder.badge.plus") {
                        creatingFolder = true
                        newEntryName = ""
                        showingNewFilePrompt = true
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .background(Color(white: 0.09), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("新增 Bot 文件")
                .accessibilityIdentifier("bot-panel-files-add")
            }
            .padding(.leading, 14)
            .padding(.trailing, 12)
            .padding(.top, 8)
            .padding(.bottom, bottomBarPadding)
        }
    }

    // MARK: - Data Loading & Actions

    private func reloadAll() {
        relativeClock = Date()
        reloadItems()
        reloadChats()
        reloadFiles()
    }

    private func reloadItems() {
        do {
            items = try BotItems.list(botID: bot.id)
            gates = try BotGates.list(botID: bot.id)
            schedules = try BotSchedules().list(botID: bot.id)
            upkeepOverview = try BotUpkeep().overview(botID: bot.id)
            prefs = try BotPreferences.load(botID: bot.id)
            issue = ""
        } catch {
            issue = error.localizedDescription
        }
    }

    private func reloadChats() {
        homeChat = nil
        taskChats = []
        chatPreviews = [:]
        legacyBuckets = []
        workers = []
        do {
            let scopeID = session.botWorkspaceScopeID(for: bot.id) ?? ""
            let owner = BotWorkers(botID: bot.id, project: scopeID, endpoint: session.endpoint)
            workers = (try? owner.list(allScopes: true)) ?? []
            guard let db = session.botJournal else { return }
            homeChat = try BotChats.home(db, botID: bot.id)
            taskChats = try db.list(scope: BotChats.workspaceTaskScope(botID: bot.id))
            legacyBuckets = (try? BotChats.legacyBuckets(db, botID: bot.id)) ?? []
            var previews = [String: String]()
            for chat in ([homeChat].compactMap { $0 } + taskChats) {
                if let entry = try? db.latestEntryPreview(conversationID: chat.id) {
                    let clean = entry.text
                        .replacingOccurrences(of: "\r\n", with: " ")
                        .replacingOccurrences(of: "\n", with: " ")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty { previews[chat.id] = String(clean.prefix(60)) }
                }
            }
            chatPreviews = previews
        } catch {
            issue = error.localizedDescription
        }
    }

    private func reloadFiles() {
        do {
            let store = try BotFiles(botID: bot.id)
            fileItems = try store.list(in: filesSubpath, search: filesSearch, bot: bot)
            issue = ""
        } catch {
            issue = error.localizedDescription
        }
    }

    private func createItem() {
        do {
            _ = try BotItems.create(BotItem(botID: bot.id, title: newItemTitle, detail: newItemDetail, status: .needsYou))
            reloadItems()
            session.refreshBots()
        } catch {
            issue = error.localizedDescription
        }
    }

    private func startNewAutomation() {
        let resolution = session.resolveBotWorkspace(for: bot.id)
        guard let scopeID = resolution.scopeProjectID, let endpoint = try? session.connection().endpoint else {
            issue = resolution.issueMessage ?? "请先在设置中保存 HTTPS 模型接口并确保该 Bot 工作空间可用"
            return
        }
        do {
            var item = BotSchedule(botID:bot.id,project:scopeID,endpoint:endpoint.absoluteString)
            item.automation = BotAutomation(origin:try session.automationOrigin(bot),key:item.id,action:.task)
            scheduleDraft = item
        } catch { issue = error.localizedDescription }
    }

    private func switchToChat(_ chatID: String?) {
        do {
            try session.openBot(bot, chatID: chatID)
            if compact { onClose() }
        } catch {
            issue = error.localizedDescription
        }
    }

    private func createTaskChat() {
        guard !session.busy, let db = session.botJournal else { return }
        do {
            let id = try BotChats.create(db, botID: bot.id, title: newTaskChatTitle)
            try session.openBot(bot, chatID: id)
            reloadChats()
            if compact { onClose() }
        } catch {
            issue = error.localizedDescription
        }
    }

    private func createBotFileEntry() {
        do {
            let store = try BotFiles(botID: bot.id)
            let name = newEntryName.trimmingCharacters(in: .whitespacesAndNewlines)
            if creatingFolder {
                _ = try store.createFolder(name, in: filesSubpath)
                reloadFiles()
            } else {
                let path = try store.createFile(name, in: filesSubpath)
                reloadFiles()
                if let created = fileItems.first(where: { $0.path == path }) {
                    selectedFile = created
                }
            }
        } catch {
            issue = error.localizedDescription
        }
    }
}

/// Editor sheet for files strictly inside the selected Bot's BotFiles workspace.
@MainActor
private struct BotFileEditorSheet: View {
    let bot: BotIdentity
    let entry: BotFiles.Item
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var original = ""
    @State private var readOnly = false
    @State private var issue = ""
    @State private var confirmDelete = false

    private var canDelete: Bool {
        !entry.readOnly && !BotFiles.reservedRootFiles.contains(entry.path)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if !issue.isEmpty {
                    SettingsNotice(tone: .warning, text: issue)
                        .padding(.horizontal, 14)
                        .padding(.top, 10)
                }
                if readOnly {
                    ScrollView {
                        Text(verbatim: text)
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                    }
                } else {
                    TextEditor(text: $text)
                        .font(.callout.monospaced())
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .padding(10)
                        .accessibilityIdentifier("bot-file-editor-body")
                }
                Divider()
                HStack {
                    Text("\(text.utf8.count) 字节 · 仅限 \(bot.name) 专属目录")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(muted)
                    Spacer()
                    if canDelete {
                        Button("删除", role: .destructive) { confirmDelete = true }
                            .font(.caption.weight(.medium))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .navigationTitle(entry.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                if !readOnly {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存") { save() }
                            .disabled(text == original)
                            .accessibilityIdentifier("bot-file-editor-save")
                    }
                }
            }
            .onAppear { load() }
            .alert("删除文件“\(entry.name)”？", isPresented: $confirmDelete) {
                Button("取消", role: .cancel) {}
                Button("删除", role: .destructive) { deleteFile() }
            }
        }
        .tint(Color(white: 0.09))
        .preferredColorScheme(.light)
    }

    private func load() {
        do {
            let content = try BotFiles(botID: bot.id).readFile(entry.path, bot: bot)
            text = content.text
            original = content.text
            readOnly = content.readOnly
        } catch {
            issue = error.localizedDescription
        }
    }

    private func save() {
        do {
            try BotFiles(botID: bot.id).writeFile(entry.path, text: text)
            original = text
            dismiss()
        } catch {
            issue = error.localizedDescription
        }
    }

    private func deleteFile() {
        do {
            try BotFiles(botID: bot.id).delete(entry.path)
            dismiss()
        } catch {
            issue = error.localizedDescription
        }
    }
}

/// Compact schedule creation/edit sheet triggered from the Bot panel "新建自动化".
@MainActor
private struct BotPanelScheduleSheet: View {
    @State var item: BotSchedule
    @Environment(\.dismiss) private var dismiss
    @State private var issue = ""
    private let weekdays = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("自动化标题", text: $item.title)
                        .accessibilityIdentifier("panel-schedule-title")
                    TextField("到点后希望 Bot 做什么？", text: $item.prompt, axis: .vertical)
                        .lineLimit(3...8)
                        .accessibilityIdentifier("panel-schedule-prompt")
                    Toggle("启用", isOn: $item.enabled)
                } footer: {
                    Text("仅在 \(item.project) 使用 \(item.endpoint) 且应用前台活跃时检查触发。")
                }
                Section("触发周期") {
                    Picker("周期", selection: $item.frequency) {
                        ForEach(BotSchedule.Frequency.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    if item.frequency == .weekly {
                        Picker("星期", selection: $item.weekday) {
                            ForEach(1...7, id: \.self) { n in Text(weekdays[n - 1]).tag(n) }
                        }
                    }
                    if item.frequency != .cron {
                        if item.frequency != .hourly {
                            Picker("小时", selection: $item.hour) {
                                ForEach(0..<24, id: \.self) { n in Text("\(n) 时").tag(n) }
                            }
                        }
                        Picker("分钟", selection: $item.minute) {
                            ForEach(0..<60, id: \.self) { n in Text("\(n) 分").tag(n) }
                        }
                    }
                    if item.frequency == .cron || item.frequency == .rrule {
                        TextField(item.frequency == .cron ? "0 9 * * 1-5" : "FREQ=WEEKLY;BYDAY=MO,FR", text: $item.expression)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }
                if !issue.isEmpty {
                    SettingsNotice(tone: .warning, text: issue)
                }
            }
            .settingsFormSurface()
            .navigationTitle(item.revision == 0 ? "新建自动化" : "编辑自动化")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        do {
                            _ = try BotSchedules().save(item)
                            dismiss()
                        } catch {
                            issue = error.localizedDescription
                        }
                    }
                    .accessibilityIdentifier("panel-schedule-save")
                }
            }
        }
        .settingsTheme()
    }
}

/// Quick item detail/status sheet opened directly from the right panel's 事项 list.
@MainActor
private struct BotPanelItemQuickSheet: View {
    let bot: BotIdentity
    @State var item: BotItem
    @ObservedObject var session: Session
    let onOpenChat: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var issue = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(verbatim: item.title).font(.headline)
                    if !item.detail.isEmpty {
                        Text(verbatim: item.detail).font(.subheadline).foregroundStyle(.secondary)
                    }
                    Picker("状态", selection: Binding(
                        get: { item.status },
                        set: { next in
                            do {
                                item = try BotItems.setStatus(item.id, status: next, revision: item.revision, workspace: session.deliveryWorkspace(item))
                                session.refreshBots()
                            } catch { issue = error.localizedDescription }
                        }
                    )) {
                        ForEach(BotItem.Status.allCases, id: \.self) { status in
                            Text(status.title).tag(status)
                        }
                    }
                    if bot.enabled {
                        Button("在聊天中处理") {
                            do {
                                if let linked = item.linkedChatID {
                                    try session.openBot(bot, chatID: linked)
                                } else {
                                    try session.openBot(bot, chatID: nil)
                                    session.draft = [item.title, item.detail].filter { !$0.isEmpty }.joined(separator: "\n\n")
                                }
                                onOpenChat()
                                dismiss()
                            } catch { issue = error.localizedDescription }
                        }
                        .disabled(session.busy)
                    }
                }
                NavigationLink("验收、决策与完整时间线") { BotItemDetail(session:session,item:item) }
                BotItemComment(item:$item,issue:$issue)
                if !issue.isEmpty {
                    SettingsNotice(tone: .warning, text: issue)
                }
            }
            .settingsFormSurface()
            .navigationTitle("事项详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .settingsTheme()
    }
}

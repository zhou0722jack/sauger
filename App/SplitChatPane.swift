import SwiftUI

struct SplitChatPane: View {
    @ObservedObject var session: Session
    let bottomPadding: CGFloat
    let tabBar: WorkspaceChatTabBar?
    let close: () -> Void

    @State private var clearConfirm = false
    @State private var inspector = false
    @State private var undo = false
    @State private var usage = false

    init(session: Session, bottomPadding: CGFloat = 8, tabBar: WorkspaceChatTabBar? = nil,
         close: @escaping () -> Void) {
        self.session = session
        self.bottomPadding = bottomPadding
        self.tabBar = tabBar
        self.close = close
    }

    var body: some View {
        VStack(spacing: 0) {
            if let tabBar {
                HStack(spacing: 0) {
                    tabBar
                    menuButton
                }
                .frame(height: 48)
                .buttonStyle(.plain)
                .overlay(alignment: .bottom) { Divider() }
            } else {
                header
                Divider()
            }
            Chat(bottomPadding: bottomPadding)
                .id(session.currentID)
                .environmentObject(session)
        }
        .background(Color.white, ignoresSafeAreaEdges: .bottom)
        .environmentObject(session)
        .sheet(isPresented: $inspector) {
            Inspector()
                .environmentObject(session)
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $undo) {
            TurnUndoView(session: session)
        }
        .sheet(isPresented: $usage) {
            UsageView(session: session)
        }
        #if canImport(WebKit) && os(iOS)
        .sheet(isPresented: Binding(
            get: { session.browserPresented },
            set: { if !$0 { session.browserPresented = false } }
        )) {
            if let browser = session.browser {
                BrowserWorkspace(browser: browser, close: { session.browserPresented = false })
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
        }
        #endif
        .sheet(isPresented: Binding(
            get: { session.review != nil },
            set: { if !$0 { session.answer(nil) } }
        )) {
            if let review = session.review {
                QuestionSheet(item: review)
                    .id(review.id)
                    .interactiveDismissDisabled()
                    .environmentObject(session)
            }
        }
        .alert("分屏会话", isPresented: Binding(
            get: { session.error != nil },
            set: { if !$0 { session.error = nil } }
        )) {
            Button("知道了") { session.error = nil }
        } message: {
            Text(session.error ?? "")
        }
        .alert("清空分屏会话？", isPresented: $clearConfirm) {
            Button("取消", role: .cancel) {}
            Button("清空", role: .destructive) { session.clear() }
        } message: {
            Text("仅清空当前分屏会话的消息与上下文，不会影响主会话或项目文件。")
        }
        .onChange(of: session.review?.id) { _, item in
            if item != nil {
                inspector = false
                undo = false
                usage = false
                clearConfirm = false
                session.showControls = false
                #if canImport(WebKit) && os(iOS)
                session.browserPresented = false
                #endif
            }
        }
        .accessibilityIdentifier("split-chat-pane")
    }

    private var header: some View {
        HStack(spacing: 2) {
            menuButton
            Button { inspector = true } label: {
                VStack(spacing: 2) {
                    HStack(spacing: 5) {
                        if session.busy {
                            ProgressView().controlSize(.mini).tint(.orange)
                        } else {
                            ModelEmblem().frame(width: 14, height: 14)
                        }
                        Text(session.currentTitle)
                            .fontWeight(.semibold)
                            .lineLimit(1)
                    }
                    .font(.system(size: 14.5))
                    HStack(spacing: 4) {
                        Text(session.outbox?.sideQuestion == true ? "只读旁支" : "分屏")
                            .fontWeight(.medium)
                            .foregroundStyle(mint)
                        Text("·")
                        Text(session.branch ?? session.activeProjectID ?? "Sauger")
                    }
                    .font(.system(size: 11.5))
                    .foregroundStyle(muted)
                    .lineLimit(1)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .center)
                .contentShape(Rectangle())
            }
            .layoutPriority(-1)
            .accessibilityLabel("分屏协作与变更 · " + session.currentTitle)
            HStack(spacing: 0) {
                if session.busy {
                    Button { session.stop() } label: {
                        Image(systemName: "stop.circle.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.orange)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("停止分屏任务")
                    .accessibilityIdentifier("stop-split-chat")
                } else {
                    SplitChatSearchButton(history: session.chatHistory, disabled: session.currentID == nil) {
                        session.toggleChatSearch()
                    }
                }
                Button(action: close) {
                    Image(systemName: session.outbox?.sideQuestion == true ? "arrow.uturn.left" : "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(session.outbox?.sideQuestion == true ? "返回主聊天" : "关闭分屏会话")
                .accessibilityIdentifier("close-split-chat")
            }
        }
        .frame(height: 48)
        .padding(.horizontal, 2)
        .buttonStyle(.plain)
        .background(Color.white, ignoresSafeAreaEdges: .top)
    }

    private var menuButton: some View {
        Menu {
            Button("搜索聊天历史", systemImage: "magnifyingglass") { session.openChatSearch() }
                .disabled(session.currentID == nil)
                .accessibilityIdentifier("split-chat-menu-search")
            Button("会话设置", systemImage: "slider.horizontal.3") { session.showControls = true }
                .accessibilityIdentifier("split-chat-controls")
            Button("协作与变更", systemImage: "sidebar.right") { inspector = true }
            Button("撤销 AI 修改", systemImage: "arrow.uturn.backward") { undo = true }
                .disabled(session.busy || session.currentID == nil)
            Button("用量与费用", systemImage: "chart.bar") { usage = true }
            #if canImport(WebKit) && os(iOS)
            Button("打开内置浏览器", systemImage: "globe") { session.openBrowser() }
            #endif
            Divider()
            if session.busy {
                Button("停止当前任务", systemImage: "stop.fill") { session.stop() }
            }
            Button("清空分屏会话", systemImage: "trash", role: .destructive) { clearConfirm = true }
                .disabled(session.busy || session.entries.isEmpty)
            if tabBar != nil {
                Button("关闭分屏", systemImage: "rectangle.split.2x1", action: close)
                    .disabled(session.busy)
                    .accessibilityIdentifier("close-split-chat")
            }
        } label: {
            Image(systemName: tabBar == nil ? "slider.horizontal.3" : "ellipsis")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("分屏会话操作")
        .accessibilityIdentifier("split-chat-actions")
    }
}

private struct SplitChatSearchButton: View {
    @ObservedObject var history: ChatHistoryController
    let disabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14.5, weight: .semibold))
                .foregroundStyle(history.isSearchPresented ? mint : Color.primary)
                .frame(minWidth: 34, minHeight: 34)
                .background(history.isSearchPresented ? Color(white: 0.915) : .clear, in: RoundedRectangle(cornerRadius: 10))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .disabled(disabled)
        .opacity(disabled ? 0.35 : 1)
        .accessibilityLabel(history.isSearchPresented ? "关闭分屏历史搜索" : "搜索分屏聊天历史")
        .accessibilityIdentifier("split-chat-search")
    }
}

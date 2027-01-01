import SwiftUI

struct WorkspaceChatTabBar: View {
    @ObservedObject var session: Session
    let rows: [Conversation]
    let focused: Bool
    let close: (String) -> Void
    @ObservedObject private var status = ProjectChatStatus.shared
    @State private var contentWidth = CGFloat.infinity
    @State private var project = ""

    private var pane: String { session.isSecondary ? "secondary" : "primary" }
    private var locked: Bool { session.busy || session.editingQueuedMessage != nil }

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        HStack(spacing: 2) {
                            ForEach(rows) { row in
                                tab(row).id(row.id)
                            }
                        }
                        .background {
                            GeometryReader { strip in
                                Color.clear.onChange(of: strip.size.width, initial: true) { _, width in
                                    contentWidth = width
                                }
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                    .frame(width: min(contentWidth, max(0, geometry.size.width - 44)))
                    .onChange(of: session.currentID, initial: true) { _, id in
                        if let id { proxy.scrollTo(id, anchor: .center) }
                    }
                    .onChange(of: contentWidth) { _, _ in
                        if let id = session.currentID { proxy.scrollTo(id) }
                    }
                    .onChange(of: geometry.size.width) { _, _ in
                        if let id = session.currentID { proxy.scrollTo(id) }
                    }
                }
                Menu {
                    Button("左右分屏", systemImage: "rectangle.split.2x1") { session.openSplitChat() }
                        .disabled(session.isSecondary || session.splitSession != nil || locked)
                        .accessibilityIdentifier("chat-tab-split")
                    Button("新开一个聊天", systemImage: "plus.message") {
                        if session.isSecondary { session.openSplitTab() } else { session.newChat() }
                    }
                    .disabled(locked)
                    .accessibilityIdentifier("chat-tab-new-" + pane)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 15, weight: .medium))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("添加聊天")
                .accessibilityIdentifier("chat-tab-add-" + pane)
            }
            .frame(height: geometry.size.height)
        }
        .frame(height: 48)
        .buttonStyle(.plain)
        .onChange(of: session.folder, initial: true) { _, _ in project = session.activeProjectID ?? "" }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-tabs-" + pane)
        .accessibilityValue(focused ? "焦点栏" : "非焦点栏")
    }

    private func tab(_ row: Conversation) -> some View {
        let selected = row.id == session.currentID
        let running = (selected && session.busy) ||
            status.isRunning(chatID: row.id, project: project)
        return WorkspaceChatTab(
            session: session, row: row, pane: pane, project: project, activeModel: session.composerModel,
            selected: selected, focused: focused,
            running: running, locked: locked, close: { close(row.id) }
        )
    }
}

private struct WorkspaceChatTab: View {
    let session: Session
    let row: Conversation
    let pane: String
    let project: String
    let activeModel: String
    let selected: Bool
    let focused: Bool
    let running: Bool
    let locked: Bool
    let close: () -> Void
    @State private var first: ChatTabTitle?
    @State private var savedModel = ""

    var body: some View {
        let model = selected ? activeModel : savedModel
        let title = first?.text ?? ChatTabTitle.placeholder(model: model)
        HStack(spacing: 0) {
            Button {
                guard !selected else { return }
                if session.isSecondary { session.openSplitTab(row.id) }
                else { session.switchChat(row.id) }
            } label: {
                HStack(spacing: 6) {
                    if running {
                        ProgressView().controlSize(.mini).tint(.orange).frame(width: 15, height: 15)
                    } else {
                        ModelFamilyIcon(modelID: model, accented: selected).frame(width: 15, height: 15)
                    }
                    Text(verbatim: title)
                        .font(.system(size: 13, weight: selected ? .semibold : .regular))
                        .lineLimit(1)
                        .mask {
                            if first?.fades == true {
                                LinearGradient(stops: [.init(color: .black, location: 0.84),
                                                       .init(color: .clear, location: 1)],
                                               startPoint: .leading, endPoint: .trailing)
                            } else { Color.black }
                        }
                }
                .padding(.leading, 10)
                .padding(.trailing, selected ? 0 : 12)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .disabled(!selected && (running || locked))
            .accessibilityLabel(title)
            .accessibilityIdentifier("chat-tab-" + pane + "-" + row.id)
            .accessibilityAddTraits(selected ? .isSelected : [])
            if selected {
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .disabled(running || locked)
                .accessibilityLabel("关闭标签页 " + title)
                .accessibilityIdentifier("chat-tab-close-" + pane)
            }
        }
        .foregroundStyle(selected && focused ? mint : selected ? Color.primary : muted)
        .background {
            if selected {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(focused ? mint.opacity(0.14) : Color(white: 0.93))
                    .padding(.vertical, 4)
            } else {
                Divider().frame(height: 14).frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .contextMenu {
            Button("关闭标签页", systemImage: "xmark", action: close)
                .disabled(running || locked)
        }
        // A turn publishes many streaming updates. Cache the first message
        // and inactive model across those updates and across divider drags.
        .onChange(of: row.count, initial: true) { old, count in
            if count == 0 { first = nil }
            else if first == nil || count < old {
                first = try? session.botJournal?.chatTabTitle(scope: session.outbox?.scope ?? session.scope, id: row.id)
            }
        }
        .onChange(of: selected ? "" : project, initial: true) { _, folder in
            if !folder.isEmpty {
                savedModel = session.effectiveModel(forChatID: row.id, folderID: folder,
                                                    projectID: session.parentProjectID(for: folder))
            }
        }
    }
}

struct ChatPanePair<Left: View, Right: View>: View {
    let split: Bool
    @ViewBuilder let left: () -> Left
    @ViewBuilder let right: () -> Right
    @State private var ratio = 0.5
    @GestureState private var translation: CGFloat = 0

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let start = ChatSplitLayout.ratio(width: width, initial: ratio, translation: 0)
            let live = ChatSplitLayout.ratio(width: width, initial: start, translation: translation)
            HStack(spacing: 0) {
                left().frame(width: split ? max(0, width - ChatSplitLayout.divider) * live : width)
                if split {
                    Color.black.opacity(0.16)
                        .frame(width: ChatSplitLayout.divider)
                        .ignoresSafeArea(.container, edges: .vertical)
                        .overlay {
                            // The wide grip stays in the middle. Along the
                            // composer, the hit area fits inside its 8pt inset.
                            ZStack {
                                Color.clear.frame(width: 14).contentShape(Rectangle())
                                Capsule()
                                    .fill(translation == 0 ? Color(white: 0.68) : mint)
                                    .frame(width: 4, height: 32)
                                    .frame(width: 44, height: 52)
                                    .contentShape(Rectangle())
                            }
                                .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                                    .updating($translation) { drag, value, _ in value = drag.translation.width }
                                    .onEnded { drag in
                                        ratio = ChatSplitLayout.ratio(width: width, initial: start,
                                                                      translation: drag.translation.width)
                                    })
                                .accessibilityElement()
                                .accessibilityIdentifier("chat-split-divider")
                                .accessibilityLabel("调整聊天分屏宽度")
                                .accessibilityValue("左栏 \(Int(live * 100))%")
                                .accessibilityAdjustableAction { direction in
                                    ratio = ChatSplitLayout.ratio(width: width, initial: start,
                                        translation: width * (direction == .increment ? 0.05 : -0.05))
                                }
                        }
                        .zIndex(1)
                    right().frame(maxWidth: .infinity)
                }
            }
        }
    }
}

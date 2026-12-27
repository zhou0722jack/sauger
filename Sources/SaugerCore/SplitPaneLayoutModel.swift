import Foundation

/// Active right-hand split pane inside `WorkspaceLayout`'s chat area.
/// Dual-chat (`SplitChatPane`), embedded terminal (`SplitTerminalPane`),
/// and embedded simulator (`SplitSimulatorPane`) share unified coordination and layout rules.
enum SplitRightPaneState: Equatable, Sendable {
    case none
    case chat(id: String, rootPath: String, busy: Bool)
    case terminal(rootPath: String, fingerprint: String, mode: Workspace.Mode, scopeTitle: String, running: Bool)
    case simulator(rootPath: String, fingerprint: String, mode: Workspace.Mode, scopeTitle: String, building: Bool)

    var isSplit: Bool {
        if case .none = self { return false }
        return true
    }

    var isChat: Bool {
        if case .chat = self { return true }
        return false
    }

    var isTerminal: Bool {
        if case .terminal = self { return true }
        return false
    }

    var isSimulator: Bool {
        if case .simulator = self { return true }
        return false
    }
}

/// Pure responsive layout calculator shared by `WorkspaceLayout` and regression tests.
/// Guarantees that the ChatHeader terminal always renders embedded side-by-side
/// (left chat, right terminal) with identical sizing and responsive thresholds to dual chat,
/// and never falls back to a `.sheet`. Simulator embeds side-by-side on wide screens
/// and expands cleanly to full width with a back button on narrow screens (preserving Chat state).
struct WorkspaceLayoutMetrics: Equatable, Sendable {
    let wide: Bool
    let railWidth: Double
    let inspectorWidth: Double
    let botPanelWidth: Double
    let split: Bool
    let chatSplitEmbedded: Bool
    let terminalEmbedded: Bool
    let terminalSheet: Bool
    let simulatorEmbedded: Bool
    let simulatorFullScreenCompact: Bool
    let browserInline: Bool
    let trayInline: Bool
    let botPanelInline: Bool
    let minimumChat: Double
    let showRail: Bool
    let reservedTrailingWidth: Double
    let sidebarWidth: Double
    let showSidebar: Bool
    let chatAreaWidth: Double
    let eachSplitPaneWidth: Double
    let splitPaneCompact: Bool

    static func compute(
        width: Double,
        collapsed: Bool,
        trayWanted: Bool,
        hasTool: Bool,
        botPanelWanted: Bool,
        browserWanted: Bool,
        rightPane: SplitRightPaneState
    ) -> Self {
        let wide = width >= 740
        let railWidth = max(238, min(344, width * 0.227))
        let inspectorWidth = max(284, min(415, width * 0.241))
        let botPanelWidth = max(292, min(352, width * 0.275))
        let split = rightPane.isSplit
        let chatSplitEmbedded = rightPane.isChat
        let terminalEmbedded = rightPane.isTerminal
        let simulatorEmbedded = rightPane.isSimulator
        let simulatorFullScreenCompact = simulatorEmbedded && !wide
        let browserInline = browserWanted && !split && wide && !trayWanted && !botPanelWanted
        let trayInline = trayWanted && wide && (!split || width >= 1024)
        let botPanelInline = botPanelWanted && wide && !split && !browserInline && !trayWanted
        let minimumChat: Double = (split || browserInline) ? 640 : (botPanelInline ? 290 : 330)
        let showRail = trayInline && (!hasTool || width >= railWidth + inspectorWidth + minimumChat)
        let reservedTrailingWidth = (showRail ? railWidth : 0)
            + (trayInline && hasTool ? inspectorWidth : 0)
            + (botPanelInline ? botPanelWidth : 0)
        let sidebarWidth = max(210, min(300, width * 0.205))
        let showSidebar = wide && !collapsed && (width - reservedTrailingWidth - sidebarWidth) >= minimumChat
        let chatAreaWidth = max(0, width - (showSidebar ? sidebarWidth : 0) - reservedTrailingWidth)
        let eachSplitPaneWidth = (split && !simulatorFullScreenCompact) ? chatAreaWidth / 2.0 : chatAreaWidth
        let splitPaneCompact = eachSplitPaneWidth > 0 && eachSplitPaneWidth < 310

        return Self(
            wide: wide,
            railWidth: railWidth,
            inspectorWidth: inspectorWidth,
            botPanelWidth: botPanelWidth,
            split: split,
            chatSplitEmbedded: chatSplitEmbedded,
            terminalEmbedded: terminalEmbedded,
            terminalSheet: false,
            simulatorEmbedded: simulatorEmbedded,
            simulatorFullScreenCompact: simulatorFullScreenCompact,
            browserInline: browserInline,
            trayInline: trayInline,
            botPanelInline: botPanelInline,
            minimumChat: minimumChat,
            showRail: showRail,
            reservedTrailingWidth: reservedTrailingWidth,
            sidebarWidth: sidebarWidth,
            showSidebar: showSidebar,
            chatAreaWidth: chatAreaWidth,
            eachSplitPaneWidth: eachSplitPaneWidth,
            splitPaneCompact: splitPaneCompact
        )
    }
}

/// Deterministic conflict resolver for opening split terminal, split simulator, split chat,
/// and switching directories/projects/Bots without dropping drafts, terminating
/// running tasks, or reusing a pane from a different directory.
enum SplitPaneTransition {
    struct TerminalOpenTarget: Equatable, Sendable {
        let rootPath: String
        let fingerprint: String
        let mode: Workspace.Mode
        let scopeTitle: String
    }

    enum OpenTerminalDecision: Equatable, Sendable {
        case openNew(replaceIdleChat: Bool, dismissRightPanels: Bool, hideBrowser: Bool)
        case replaceIdleSimulator(dismissRightPanels: Bool, hideBrowser: Bool)
        case focusExisting(dismissRightPanels: Bool, hideBrowser: Bool)
        case replaceStaleIdle(dismissRightPanels: Bool, hideBrowser: Bool)
        case blocked(reason: String)
    }

    enum OpenSimulatorDecision: Equatable, Sendable {
        case openNew(replaceIdleChat: Bool, replaceIdleTerminal: Bool, dismissRightPanels: Bool, hideBrowser: Bool)
        case focusExisting(dismissRightPanels: Bool, hideBrowser: Bool)
        case replaceStaleIdle(dismissRightPanels: Bool, hideBrowser: Bool)
        case blocked(reason: String)
    }

    enum OpenSplitChatDecision: Equatable, Sendable {
        case openNew(closeIdleTerminal: Bool)
        case replaceIdleSimulator
        case alreadyOpen
        case blocked(reason: String)
    }

    enum DirectorySwitchDecision: Equatable, Sendable {
        case keepTerminal
        case closeIdleTerminal
        case closeIdleSimulator
        case blocked(reason: String)
    }

    static func decideOpenTerminal(
        target: TerminalOpenTarget?,
        brokenBindingReason: String?,
        currentRightPane: SplitRightPaneState
    ) -> OpenTerminalDecision {
        guard let target else {
            return .blocked(reason: brokenBindingReason ?? "请先选择项目或打开可用工作空间后再打开终端。")
        }
        switch currentRightPane {
        case .none:
            return .openNew(replaceIdleChat: false, dismissRightPanels: true, hideBrowser: true)
        case .chat(_, _, let busy):
            if busy {
                return .blocked(reason: "分屏会话正在运行任务，请先停止或等待完成后再打开分屏终端。")
            }
            return .openNew(replaceIdleChat: true, dismissRightPanels: true, hideBrowser: true)
        case .terminal(let rootPath, let fingerprint, let mode, let scopeTitle, let running):
            if rootPath == target.rootPath && fingerprint == target.fingerprint && mode == target.mode {
                return .focusExisting(dismissRightPanels: true, hideBrowser: true)
            }
            if running {
                return .blocked(reason: "分屏终端正在「\(scopeTitle)」运行命令，请先停止或关闭终端后再打开当前目录的终端。")
            }
            return .replaceStaleIdle(dismissRightPanels: true, hideBrowser: true)
        case .simulator(_, _, _, let scopeTitle, let building):
            if building {
                return .blocked(reason: "模拟器正在「\(scopeTitle)」执行原生构建，请先停止或等待完成后再打开分屏终端。")
            }
            return .replaceIdleSimulator(dismissRightPanels: true, hideBrowser: true)
        }
    }

    static func decideOpenSimulator(
        target: TerminalOpenTarget?,
        brokenBindingReason: String?,
        currentRightPane: SplitRightPaneState
    ) -> OpenSimulatorDecision {
        guard let target else {
            return .blocked(reason: brokenBindingReason ?? "请先选择项目或打开可用工作空间后再打开模拟器。")
        }
        switch currentRightPane {
        case .none:
            return .openNew(replaceIdleChat: false, replaceIdleTerminal: false, dismissRightPanels: true, hideBrowser: true)
        case .chat(_, _, let busy):
            if busy {
                return .blocked(reason: "分屏会话正在运行任务，请先停止或等待完成后再打开模拟器。")
            }
            return .openNew(replaceIdleChat: true, replaceIdleTerminal: false, dismissRightPanels: true, hideBrowser: true)
        case .terminal(_, _, _, let scopeTitle, let running):
            if running {
                return .blocked(reason: "分屏终端正在「\(scopeTitle)」运行命令，请先停止或关闭终端后再打开模拟器。")
            }
            return .openNew(replaceIdleChat: false, replaceIdleTerminal: true, dismissRightPanels: true, hideBrowser: true)
        case .simulator(let rootPath, let fingerprint, let mode, let scopeTitle, let building):
            if rootPath == target.rootPath && fingerprint == target.fingerprint && mode == target.mode {
                return .focusExisting(dismissRightPanels: true, hideBrowser: true)
            }
            if building {
                return .blocked(reason: "模拟器正在「\(scopeTitle)」执行原生构建，请先停止或等待完成后再切换目录。")
            }
            return .replaceStaleIdle(dismissRightPanels: true, hideBrowser: true)
        }
    }

    static func decideOpenSplitChat(currentRightPane: SplitRightPaneState) -> OpenSplitChatDecision {
        switch currentRightPane {
        case .none:
            return .openNew(closeIdleTerminal: false)
        case .chat:
            return .alreadyOpen
        case .terminal(_, _, _, let scopeTitle, let running):
            if running {
                return .blocked(reason: "分屏终端正在「\(scopeTitle)」运行命令，请先停止或关闭终端后再打开分屏会话。")
            }
            return .openNew(closeIdleTerminal: true)
        case .simulator(_, _, _, let scopeTitle, let building):
            if building {
                return .blocked(reason: "模拟器正在「\(scopeTitle)」执行原生构建，请先停止或关闭模拟器后再打开分屏会话。")
            }
            return .replaceIdleSimulator
        }
    }

    static func decideDirectorySwitch(
        currentRightPane: SplitRightPaneState,
        nextTarget: TerminalOpenTarget?
    ) -> DirectorySwitchDecision {
        switch currentRightPane {
        case .none, .chat:
            return .keepTerminal
        case .terminal(let rootPath, let fingerprint, let mode, let scopeTitle, let running):
            if let nextTarget,
               nextTarget.rootPath == rootPath,
               nextTarget.fingerprint == fingerprint,
               nextTarget.mode == mode {
                return .keepTerminal
            }
            if running {
                return .blocked(reason: "分屏终端正在「\(scopeTitle)」运行命令，请先停止或关闭终端后再切换目录。")
            }
            return .closeIdleTerminal
        case .simulator(let rootPath, let fingerprint, let mode, let scopeTitle, let building):
            if let nextTarget,
               nextTarget.rootPath == rootPath,
               nextTarget.fingerprint == fingerprint,
               nextTarget.mode == mode {
                return .keepTerminal
            }
            if building {
                return .blocked(reason: "模拟器正在「\(scopeTitle)」执行原生构建，请先停止或关闭模拟器后再切换目录。")
            }
            return .closeIdleSimulator
        }
    }
}

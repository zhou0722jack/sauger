import Foundation

/// Pure layout, touch-target, header non-overlap, sidebar toggle, sheet sequencing,
/// and bottom safe-area helpers for the main Sauger interface (`WorkspaceLayout`,
/// `Chat`, `ChatHeader`, `SplitChatPane`, `ChatActionPalette`, `ConversationFeed`).
enum MainInterfaceLayout {
    /// Minimum comfortable touch target size in points (Apple HIG).
    static let minimumTouchTarget: Double = 44
    /// Horizontal touch width for sidebar header icon buttons at the narrowest
    /// inline sidebar width (210pt), preserving label readability while keeping
    /// full 44pt height and rectangular hit testing.
    static let compactSidebarIconWidth: Double = 40
    /// Inline/sheet sidebar width at which chrome icon buttons expand to full 44pt width.
    static let spaciousSidebarWidthThreshold: Double = 236
    /// Minimum spacing between adjacent sidebar header controls (`+` and chevron)
    /// so center-to-center pitch stays >= 44pt and prevents accidental mis-taps.
    static let sidebarHeaderActionSpacing: Double = 4

    static func sidebarChromeButtonWidth(sidebarWidth: Double) -> Double {
        sidebarWidth >= spaciousSidebarWidthThreshold ? minimumTouchTarget : compactSidebarIconWidth
    }

    struct HeaderGeometry: Equatable, Sendable {
        let leadingWidth: Double
        let trailingButtonWidth: Double
        let trailingCount: Int
        let trailingTotalWidth: Double
        let titleAvailableWidth: Double
        let hasOverlap: Bool
    }

    /// Computes non-overlapping horizontal geometry for linear (`HStack`) headers
    /// such as `ChatHeader` and `SplitChatPane.header`, guaranteeing center title
    /// buttons never cover leading or trailing icon controls at any width.
    static func headerGeometry(
        totalWidth: Double,
        leadingCount: Int,
        trailingCount: Int,
        horizontalPadding: Double = 2,
        slotSpacing: Double = 2,
        buttonWidth: Double = minimumTouchTarget
    ) -> HeaderGeometry {
        let safeTotal = max(0, totalWidth.isFinite ? totalWidth : 0)
        let safeButtonWidth = max(0, buttonWidth.isFinite ? buttonWidth : minimumTouchTarget)
        let leading = Double(max(0, leadingCount)) * safeButtonWidth
        let trailing = Double(max(0, trailingCount)) * safeButtonWidth
        let interior = max(0, safeTotal - max(0, horizontalPadding) * 2)
        let gaps = (leading > 0 ? max(0, slotSpacing) : 0) + (trailing > 0 ? max(0, slotSpacing) : 0)
        let titleWidth = max(0, interior - leading - trailing - gaps)
        let overlaps = leading + trailing > interior
        return HeaderGeometry(
            leadingWidth: leading,
            trailingButtonWidth: safeButtonWidth,
            trailingCount: max(0, trailingCount),
            trailingTotalWidth: trailing,
            titleAvailableWidth: titleWidth,
            hasOverlap: overlaps
        )
    }

    /// Computes `WorkspaceLayoutMetrics` while ignoring tab-0-only right panes when
    /// another tab (`Project`, `Changes`, `Settings`) is active, so an idle split pane
    /// in Chat never blocks opening the iPad sidebar on non-chat tabs.
    static func effectiveMetrics(
        width: Double,
        tab: Int,
        collapsed: Bool,
        trayWanted: Bool,
        hasTool: Bool,
        botPanelWanted: Bool,
        browserWanted: Bool,
        rightPane: SplitRightPaneState
    ) -> WorkspaceLayoutMetrics {
        let inChatTab = (tab == 0)
        return WorkspaceLayoutMetrics.compute(
            width: width,
            collapsed: collapsed,
            trayWanted: inChatTab && trayWanted,
            hasTool: inChatTab && hasTool,
            botPanelWanted: inChatTab && botPanelWanted,
            browserWanted: inChatTab && browserWanted,
            rightPane: inChatTab ? rightPane : .none
        )
    }

    enum SidebarToggleDecision: Equatable, Sendable {
        case collapseInline
        case expandInline
        case presentSheet
    }

    /// Single-tap decision for the sidebar toggle button across all tabs and widths.
    /// Never flips `collapsed` silently while `showSidebar` remains `false`.
    static func sidebarToggleAction(
        width: Double,
        tab: Int,
        collapsed: Bool,
        trayWanted: Bool,
        hasTool: Bool,
        botPanelWanted: Bool,
        browserWanted: Bool,
        rightPane: SplitRightPaneState
    ) -> SidebarToggleDecision {
        let current = effectiveMetrics(
            width: width,
            tab: tab,
            collapsed: collapsed,
            trayWanted: trayWanted,
            hasTool: hasTool,
            botPanelWanted: botPanelWanted,
            browserWanted: browserWanted,
            rightPane: rightPane
        )
        if current.showSidebar {
            return .collapseInline
        }
        let expanded = effectiveMetrics(
            width: width,
            tab: tab,
            collapsed: false,
            trayWanted: trayWanted,
            hasTool: hasTool,
            botPanelWanted: botPanelWanted,
            browserWanted: browserWanted,
            rightPane: rightPane
        )
        return expanded.showSidebar ? .expandInline : .presentSheet
    }

    /// Dismisses the modal sidebar sheet whenever the inline sidebar becomes visible
    /// (for example after rotating iPad Portrait -> Landscape or closing a split pane).
    static func shouldDismissSidebarSheet(inlineSidebarShown: Bool, sheetPresented: Bool) -> Bool {
        inlineSidebarShown && sheetPresented
    }

    enum RootSheetPresentation: Equatable, Sendable {
        case presentImmediately
        case dismissShelfThenPresentOnDismiss
    }

    /// Avoids UIKit dropping a second modal sheet when a root sheet (New Bot, New Group,
    /// Bot Hub, Bot Group Room) is triggered while the compact sidebar `.sheet` is open.
    static func rootSheetPresentation(shelfSheetPresented: Bool) -> RootSheetPresentation {
        shelfSheetPresented ? .dismissShelfThenPresentOnDismiss : .presentImmediately
    }

    struct PaletteDispatchPlan: Equatable, Sendable {
        let delayMillisecondsAfterDisappear: Int
        let fallbackTimeoutMilliseconds: Int
    }

    /// Dispatch timing after dismissing `ChatActionPalette`.
    /// Inline right-pane transitions execute immediately after the popover disappears;
    /// compact sheet presentation waits briefly for UIKit popover dismissal to finish.
    static func paletteDispatchPlan(presentsSheetOnCompact: Bool) -> PaletteDispatchPlan {
        if presentsSheetOnCompact {
            return PaletteDispatchPlan(delayMillisecondsAfterDisappear: 80, fallbackTimeoutMilliseconds: 220)
        }
        return PaletteDispatchPlan(delayMillisecondsAfterDisappear: 0, fallbackTimeoutMilliseconds: 180)
    }

    struct BottomChromeMetrics: Equatable, Sendable {
        let extraBottomPadding: Double
        let effectiveClearanceFromWindowEdge: Double
        let keyboardVisible: Bool
        let doubleCountedSafeArea: Bool
    }

    /// Computes non-doubled bottom breathing padding for bottom bars (composer,
    /// sidebar bottom search/action bar). SwiftUI natively applies the window safe
    /// area once to content; callers apply ONLY `extraBottomPadding` on top.
    static func bottomChromeMetrics(
        containerBottomInset: Double,
        effectiveBottomInset: Double
    ) -> BottomChromeMetrics {
        let safeContainer = max(0, containerBottomInset.isFinite ? containerBottomInset : 0)
        let safeEffective = max(safeContainer, effectiveBottomInset.isFinite ? effectiveBottomInset : safeContainer)
        let keyboardVisible = safeEffective > safeContainer + 1.0
        let extraPadding: Double
        if keyboardVisible {
            extraPadding = 8.0
        } else if safeContainer > 0.5 {
            extraPadding = 4.0
        } else {
            extraPadding = 8.0
        }
        return BottomChromeMetrics(
            extraBottomPadding: extraPadding,
            effectiveClearanceFromWindowEdge: safeEffective + extraPadding,
            keyboardVisible: keyboardVisible,
            doubleCountedSafeArea: false
        )
    }
}

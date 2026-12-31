import Foundation
import XCTest
@testable import SaugerCore

final class MainInterfaceLayoutTests: XCTestCase {
    private let splitChat = SplitRightPaneState.chat(
        id: "split-chat-1",
        rootPath: "/projects/Demo",
        busy: false
    )
    private let splitTerminal = SplitRightPaneState.terminal(
        rootPath: "/projects/Demo",
        fingerprint: "fp-demo",
        mode: .project,
        scopeTitle: "Demo",
        running: false
    )
    private let splitSimulator = SplitRightPaneState.simulator(
        rootPath: "/projects/Demo",
        fingerprint: "fp-demo",
        mode: .project,
        scopeTitle: "Demo",
        building: false
    )

    // MARK: - 1. Sidebar Chrome Button Sizing

    func testSidebarChromeButtonWidthsRespectNarrowAndSpaciousThresholds() {
        // Minimum inline sidebar (210pt at 740-1024pt) keeps 40pt width so identity label does not clip.
        XCTAssertEqual(MainInterfaceLayout.sidebarChromeButtonWidth(sidebarWidth: 210), 40)
        XCTAssertEqual(MainInterfaceLayout.sidebarChromeButtonWidth(sidebarWidth: 235.9), 40)
        // Spacious iPad landscape / modal sheet sidebars expand icon targets to full 44pt.
        XCTAssertEqual(MainInterfaceLayout.sidebarChromeButtonWidth(sidebarWidth: 236), 44)
        XCTAssertEqual(MainInterfaceLayout.sidebarChromeButtonWidth(sidebarWidth: 280), 44)
        XCTAssertEqual(MainInterfaceLayout.sidebarChromeButtonWidth(sidebarWidth: 360), 44)

        // Adjacent `+` (40pt) and chevron (40pt) with 4pt spacing yield >= 44pt center-to-center pitch.
        let centerPitch = MainInterfaceLayout.compactSidebarIconWidth + MainInterfaceLayout.sidebarHeaderActionSpacing
        XCTAssertGreaterThanOrEqual(centerPitch, MainInterfaceLayout.minimumTouchTarget)
    }

    // MARK: - 2. Linear Header Geometry (Zero Overlap Across All Screen & Split Widths)

    func testChatHeaderNeverOverlapsAcrossPhoneSplitViewAndTabletWidths() {
        let widths: [Double] = [320, 375, 390, 430, 507, 640, 740, 768, 820, 834, 1024, 1180, 1366]

        for width in widths {
            // Regular project chat: [open-sessions] + title + [chat-actions, workspace-tray]
            let regular = MainInterfaceLayout.headerGeometry(
                totalWidth: width,
                leadingCount: 1,
                trailingCount: 2
            )
            XCTAssertFalse(regular.hasOverlap, "Regular ChatHeader must not overlap at width \(width)")
            XCTAssertEqual(regular.leadingWidth, 44)
            XCTAssertEqual(regular.trailingTotalWidth, 88)
            XCTAssertGreaterThan(regular.titleAvailableWidth, 100, "Title must retain usable width at \(width)")

            // Bot chat: [open-sessions] + title + [chat-actions, bot-panel-toggle, workspace-tray]
            let bot = MainInterfaceLayout.headerGeometry(
                totalWidth: width,
                leadingCount: 1,
                trailingCount: 3
            )
            XCTAssertFalse(bot.hasOverlap, "Bot ChatHeader must not overlap at width \(width)")
            XCTAssertEqual(bot.trailingTotalWidth, 132)
            XCTAssertGreaterThan(bot.titleAvailableWidth, 100, "Bot title must retain usable width even at 320pt split view")
        }
    }

    func testSplitChatPaneHeaderNeverOverlapsEvenInCompactDualSplit() {
        // Dual split on iPhone 390pt -> each pane is 195pt wide.
        let idleCompact = MainInterfaceLayout.headerGeometry(
            totalWidth: 195,
            leadingCount: 1,
            trailingCount: 1
        )
        XCTAssertFalse(idleCompact.hasOverlap)
        XCTAssertGreaterThan(idleCompact.titleAvailableWidth, 95)

        let busyCompact = MainInterfaceLayout.headerGeometry(
            totalWidth: 195,
            leadingCount: 1,
            trailingCount: 2
        )
        XCTAssertFalse(busyCompact.hasOverlap)
        XCTAssertGreaterThan(busyCompact.titleAvailableWidth, 50)
    }

    func testBotPanelHeaderNeverOverlapsAcrossInlineAndCompactSheetWidths() {
        // Inline iPad BotPanel widths span 292..352pt; compact sheets span 320..430pt.
        let panelWidths: [Double] = [292, 320, 352, 375, 390, 430]

        for width in panelWidths {
            // Items tab: [close (44)] + title + [filter (44), settings (44)]
            let itemsHeader = MainInterfaceLayout.headerGeometry(
                totalWidth: width,
                leadingCount: 1,
                trailingCount: 2,
                horizontalPadding: 4,
                slotSpacing: 2
            )
            XCTAssertFalse(itemsHeader.hasOverlap, "BotPanel Items header must not overlap at width \(width)")
            XCTAssertEqual(itemsHeader.leadingWidth, 44)
            XCTAssertEqual(itemsHeader.trailingTotalWidth, 88)
            XCTAssertGreaterThanOrEqual(itemsHeader.titleAvailableWidth, 148, "BotPanel title width should exceed legacy fixed-78 padding at \(width)")

            // Chats / Files tabs: [close (44)] + title + [settings (44)]
            let otherTabHeader = MainInterfaceLayout.headerGeometry(
                totalWidth: width,
                leadingCount: 1,
                trailingCount: 1,
                horizontalPadding: 4,
                slotSpacing: 2
            )
            XCTAssertFalse(otherTabHeader.hasOverlap, "BotPanel Chats/Files header must not overlap at width \(width)")
            XCTAssertEqual(otherTabHeader.trailingTotalWidth, 44)
            XCTAssertGreaterThanOrEqual(otherTabHeader.titleAvailableWidth, 192)
        }
    }

    // MARK: - 3. Single-Tap Sidebar Toggle Never Deadlocks Across Tabs, Rotation & Split Panes

    func testSidebarToggleAlwaysProducesVisibleChangeAcrossTabsAndRightPanes() {
        let rightPanes: [SplitRightPaneState] = [.none, splitChat, splitTerminal, splitSimulator]
        let widths: [Double] = [320, 390, 640, 740, 768, 820, 1024, 1180, 1366]

        for width in widths {
            for tab in [0, 1, 2, 3] {
                for collapsed in [false, true] {
                    for trayWanted in [false, true] {
                        for botPanelWanted in [false, true] {
                            for browserWanted in [false, true] {
                                for pane in rightPanes {
                                    let before = MainInterfaceLayout.effectiveMetrics(
                                        width: width,
                                        tab: tab,
                                        collapsed: collapsed,
                                        trayWanted: trayWanted,
                                        hasTool: false,
                                        botPanelWanted: botPanelWanted,
                                        browserWanted: browserWanted,
                                        rightPane: pane
                                    )
                                    let action = MainInterfaceLayout.sidebarToggleAction(
                                        width: width,
                                        tab: tab,
                                        collapsed: collapsed,
                                        trayWanted: trayWanted,
                                        hasTool: false,
                                        botPanelWanted: botPanelWanted,
                                        browserWanted: browserWanted,
                                        rightPane: pane
                                    )
                                    switch action {
                                    case .collapseInline:
                                        XCTAssertTrue(before.showSidebar)
                                        let after = MainInterfaceLayout.effectiveMetrics(
                                            width: width, tab: tab, collapsed: true,
                                            trayWanted: trayWanted, hasTool: false,
                                            botPanelWanted: botPanelWanted,
                                            browserWanted: browserWanted, rightPane: pane
                                        )
                                        XCTAssertFalse(after.showSidebar)
                                    case .expandInline:
                                        XCTAssertFalse(before.showSidebar)
                                        let after = MainInterfaceLayout.effectiveMetrics(
                                            width: width, tab: tab, collapsed: false,
                                            trayWanted: trayWanted, hasTool: false,
                                            botPanelWanted: botPanelWanted,
                                            browserWanted: browserWanted, rightPane: pane
                                        )
                                        XCTAssertTrue(after.showSidebar, "expandInline must actually show inline sidebar at width \(width) tab \(tab)")
                                    case .presentSheet:
                                        XCTAssertFalse(before.showSidebar)
                                        let expanded = MainInterfaceLayout.effectiveMetrics(
                                            width: width, tab: tab, collapsed: false,
                                            trayWanted: trayWanted, hasTool: false,
                                            botPanelWanted: botPanelWanted,
                                            browserWanted: browserWanted, rightPane: pane
                                        )
                                        XCTAssertFalse(expanded.showSidebar)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    func testNonChatTabIgnoresChatRightPaneSoTabletPortraitSidebarWorks() {
        // Regression test: on iPad Portrait (768pt) with split terminal/chat active in Tab 0,
        // switching to Projects (tab 1) or Settings (tab 3) must NOT hide or deadlock the sidebar.
        let tab0Portrait = MainInterfaceLayout.effectiveMetrics(
            width: 768, tab: 0, collapsed: false,
            trayWanted: false, hasTool: false,
            botPanelWanted: false, browserWanted: false,
            rightPane: splitTerminal
        )
        XCTAssertFalse(tab0Portrait.showSidebar)
        XCTAssertEqual(
            MainInterfaceLayout.sidebarToggleAction(
                width: 768, tab: 0, collapsed: false,
                trayWanted: false, hasTool: false,
                botPanelWanted: false, browserWanted: false,
                rightPane: splitTerminal
            ),
            .presentSheet
        )

        let tab1Portrait = MainInterfaceLayout.effectiveMetrics(
            width: 768, tab: 1, collapsed: false,
            trayWanted: false, hasTool: false,
            botPanelWanted: false, browserWanted: false,
            rightPane: splitTerminal
        )
        XCTAssertTrue(tab1Portrait.showSidebar)

        // When collapsed on Tab 3, tapping sidebar expands inline instead of deadlocking.
        XCTAssertEqual(
            MainInterfaceLayout.sidebarToggleAction(
                width: 768, tab: 3, collapsed: true,
                trayWanted: false, hasTool: false,
                botPanelWanted: false, browserWanted: false,
                rightPane: splitChat
            ),
            .expandInline
        )
    }

    // MARK: - 4. Sheet Dismissal & Popover Dispatch Sequencing

    func testSidebarSheetDismissesAutomaticallyWhenInlineSidebarAppears() {
        XCTAssertTrue(MainInterfaceLayout.shouldDismissSidebarSheet(inlineSidebarShown: true, sheetPresented: true))
        XCTAssertFalse(MainInterfaceLayout.shouldDismissSidebarSheet(inlineSidebarShown: false, sheetPresented: true))
        XCTAssertFalse(MainInterfaceLayout.shouldDismissSidebarSheet(inlineSidebarShown: true, sheetPresented: false))
    }

    func testRootSheetPresentationSequencesAfterCompactShelfSheetDismissal() {
        // Inline iPad sidebar: present target sheet immediately in one tap.
        XCTAssertEqual(
            MainInterfaceLayout.rootSheetPresentation(shelfSheetPresented: false),
            .presentImmediately
        )
        // Compact / iPhone / Portrait split sheet sidebar: dismiss shelf first so UIKit never drops target sheet.
        XCTAssertEqual(
            MainInterfaceLayout.rootSheetPresentation(shelfSheetPresented: true),
            .dismissShelfThenPresentOnDismiss
        )
    }

    func testPaletteDispatchPlanIsImmediateForInlineAndSafeForCompactSheet() {
        let inlinePlan = MainInterfaceLayout.paletteDispatchPlan(presentsSheetOnCompact: false)
        XCTAssertEqual(inlinePlan.delayMillisecondsAfterDisappear, 0)
        XCTAssertLessThanOrEqual(inlinePlan.fallbackTimeoutMilliseconds, 200)

        let sheetPlan = MainInterfaceLayout.paletteDispatchPlan(presentsSheetOnCompact: true)
        XCTAssertGreaterThan(sheetPlan.delayMillisecondsAfterDisappear, 0)
        XCTAssertGreaterThan(sheetPlan.fallbackTimeoutMilliseconds, sheetPlan.delayMillisecondsAfterDisappear)
    }

    // MARK: - 5. Bottom Safe-Area Insets (No Double Counting, Home Indicator & Keyboard Protection)

    func testBottomChromeMetricsProtectHomeIndicatorWithoutDoubleCountingSafeArea() {
        // iPad full screen (20pt Home Indicator), keyboard closed:
        let ipadClosed = MainInterfaceLayout.bottomChromeMetrics(
            containerBottomInset: 20,
            effectiveBottomInset: 20
        )
        XCTAssertFalse(ipadClosed.keyboardVisible)
        XCTAssertFalse(ipadClosed.doubleCountedSafeArea)
        XCTAssertEqual(ipadClosed.extraBottomPadding, 4, accuracy: 0.001)
        XCTAssertEqual(ipadClosed.effectiveClearanceFromWindowEdge, 24, accuracy: 0.001)

        // iPhone Face ID full screen (34pt Home Indicator), keyboard closed:
        let iphoneClosed = MainInterfaceLayout.bottomChromeMetrics(
            containerBottomInset: 34,
            effectiveBottomInset: 34
        )
        XCTAssertFalse(iphoneClosed.keyboardVisible)
        XCTAssertFalse(iphoneClosed.doubleCountedSafeArea)
        XCTAssertEqual(iphoneClosed.extraBottomPadding, 4, accuracy: 0.001)
        XCTAssertEqual(iphoneClosed.effectiveClearanceFromWindowEdge, 38, accuracy: 0.001)

        // Home-button device or top split window with zero bottom safe area:
        let zeroInset = MainInterfaceLayout.bottomChromeMetrics(
            containerBottomInset: 0,
            effectiveBottomInset: 0
        )
        XCTAssertFalse(zeroInset.keyboardVisible)
        XCTAssertEqual(zeroInset.extraBottomPadding, 8, accuracy: 0.001)
        XCTAssertEqual(zeroInset.effectiveClearanceFromWindowEdge, 8, accuracy: 0.001)
    }

    func testBottomChromeMetricsHandleKeyboardShowShortcutBarAndDismissal() {
        // iPad software keyboard open (320pt):
        let ipadKeyboard = MainInterfaceLayout.bottomChromeMetrics(
            containerBottomInset: 20,
            effectiveBottomInset: 320
        )
        XCTAssertTrue(ipadKeyboard.keyboardVisible)
        XCTAssertEqual(ipadKeyboard.extraBottomPadding, 8, accuracy: 0.001)
        XCTAssertEqual(ipadKeyboard.effectiveClearanceFromWindowEdge, 328, accuracy: 0.001)

        // iPad hardware keyboard shortcut bar (55pt > 20pt container inset):
        let ipadShortcutBar = MainInterfaceLayout.bottomChromeMetrics(
            containerBottomInset: 20,
            effectiveBottomInset: 55
        )
        XCTAssertTrue(ipadShortcutBar.keyboardVisible)
        XCTAssertEqual(ipadShortcutBar.extraBottomPadding, 8, accuracy: 0.001)

        // After keyboard dismisses back to 20pt container safe area:
        let afterDismiss = MainInterfaceLayout.bottomChromeMetrics(
            containerBottomInset: 20,
            effectiveBottomInset: 20
        )
        XCTAssertFalse(afterDismiss.keyboardVisible)
        XCTAssertEqual(afterDismiss.extraBottomPadding, 4, accuracy: 0.001)
        XCTAssertEqual(afterDismiss.effectiveClearanceFromWindowEdge, 24, accuracy: 0.001)

        // Non-finite or negative inputs sanitize safely.
        let sanitized = MainInterfaceLayout.bottomChromeMetrics(
            containerBottomInset: .nan,
            effectiveBottomInset: -10
        )
        XCTAssertFalse(sanitized.keyboardVisible)
        XCTAssertEqual(sanitized.extraBottomPadding, 8, accuracy: 0.001)
    }
}

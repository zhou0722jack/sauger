import Foundation
import XCTest
@testable import SaugerCore

final class SplitTerminalLayoutTests: XCTestCase {
    private let projectA = SplitPaneTransition.TerminalOpenTarget(
        rootPath: "/projects/ProjectA",
        fingerprint: "fp-a",
        mode: .project,
        scopeTitle: "ProjectA"
    )
    private let projectB = SplitPaneTransition.TerminalOpenTarget(
        rootPath: "/projects/ProjectB",
        fingerprint: "fp-b",
        mode: .project,
        scopeTitle: "ProjectB"
    )
    private let botStandalone = SplitPaneTransition.TerminalOpenTarget(
        rootPath: "/support/BotWorkspaces/11111111-1111-1111-1111-111111111111",
        fingerprint: "fp-bot",
        mode: .botIsolated,
        scopeTitle: "独立空间"
    )

    // MARK: - 1. Embedded Layout Parity With Dual Chat (Never Pops a Sheet)

    func testEmbeddedTerminalMatchesDualChatMetricsAcrossAllWidths() {
        let widths: [Double] = [375, 430, 640, 740, 834, 1024, 1180, 1366]
        let chatPane = SplitRightPaneState.chat(id: "chat-2", rootPath: "/projects/ProjectA", busy: false)
        let termPane = SplitRightPaneState.terminal(
            rootPath: "/projects/ProjectA",
            fingerprint: "fp-a",
            mode: .project,
            scopeTitle: "ProjectA",
            running: false
        )

        for width in widths {
            for collapsed in [false, true] {
                for trayWanted in [false, true] {
                    for botPanelWanted in [false, true] {
                        for browserWanted in [false, true] {
                            let chatMetrics = WorkspaceLayoutMetrics.compute(
                                width: width,
                                collapsed: collapsed,
                                trayWanted: trayWanted,
                                hasTool: false,
                                botPanelWanted: botPanelWanted,
                                browserWanted: browserWanted,
                                rightPane: chatPane
                            )
                            let termMetrics = WorkspaceLayoutMetrics.compute(
                                width: width,
                                collapsed: collapsed,
                                trayWanted: trayWanted,
                                hasTool: false,
                                botPanelWanted: botPanelWanted,
                                browserWanted: browserWanted,
                                rightPane: termPane
                            )

                            XCTAssertTrue(termMetrics.split)
                            XCTAssertTrue(termMetrics.terminalEmbedded)
                            XCTAssertFalse(termMetrics.terminalSheet, "ChatHeader terminal must never present a sheet at width \(width)")
                            XCTAssertFalse(termMetrics.chatSplitEmbedded)

                            // Exact layout parity with dual chat across every width & panel combination.
                            XCTAssertEqual(termMetrics.wide, chatMetrics.wide)
                            XCTAssertEqual(termMetrics.minimumChat, chatMetrics.minimumChat)
                            XCTAssertEqual(termMetrics.showSidebar, chatMetrics.showSidebar)
                            XCTAssertEqual(termMetrics.trayInline, chatMetrics.trayInline)
                            XCTAssertEqual(termMetrics.botPanelInline, chatMetrics.botPanelInline)
                            XCTAssertEqual(termMetrics.browserInline, chatMetrics.browserInline)
                            XCTAssertEqual(termMetrics.chatAreaWidth, chatMetrics.chatAreaWidth, accuracy: 0.001)
                            XCTAssertEqual(termMetrics.eachSplitPaneWidth, chatMetrics.eachSplitPaneWidth, accuracy: 0.001)
                            XCTAssertEqual(termMetrics.splitPaneCompact, chatMetrics.splitPaneCompact)
                        }
                    }
                }
            }
        }
    }

    func testNarrowScreenAndCloseRestoresFullChatWidth() {
        let termPane = SplitRightPaneState.terminal(
            rootPath: "/projects/ProjectA",
            fingerprint: "fp-a",
            mode: .project,
            scopeTitle: "ProjectA",
            running: false
        )

        // iPhone portrait (390pt): embedded side-by-side compact panes, no sheet, no sidebar.
        let narrowOpen = WorkspaceLayoutMetrics.compute(
            width: 390,
            collapsed: false,
            trayWanted: false,
            hasTool: false,
            botPanelWanted: false,
            browserWanted: false,
            rightPane: termPane
        )
        XCTAssertFalse(narrowOpen.wide)
        XCTAssertTrue(narrowOpen.terminalEmbedded)
        XCTAssertFalse(narrowOpen.terminalSheet)
        XCTAssertFalse(narrowOpen.showSidebar)
        XCTAssertEqual(narrowOpen.eachSplitPaneWidth, 195, accuracy: 0.001)
        XCTAssertTrue(narrowOpen.splitPaneCompact)

        // Closing terminal restores full width to Chat.
        let narrowClosed = WorkspaceLayoutMetrics.compute(
            width: 390,
            collapsed: false,
            trayWanted: false,
            hasTool: false,
            botPanelWanted: false,
            browserWanted: false,
            rightPane: .none
        )
        XCTAssertFalse(narrowClosed.split)
        XCTAssertFalse(narrowClosed.terminalEmbedded)
        XCTAssertEqual(narrowClosed.eachSplitPaneWidth, 390, accuracy: 0.001)
        XCTAssertFalse(narrowClosed.splitPaneCompact)

        // iPad rotation (768pt -> 1024pt): sidebar stays hidden at 768pt with split (768-210 < 640),
        // then appears cleanly at 1024pt (1024-210 >= 640).
        let ipadPortrait = WorkspaceLayoutMetrics.compute(
            width: 768,
            collapsed: false,
            trayWanted: false,
            hasTool: false,
            botPanelWanted: false,
            browserWanted: false,
            rightPane: termPane
        )
        XCTAssertFalse(ipadPortrait.showSidebar)
        XCTAssertEqual(ipadPortrait.eachSplitPaneWidth, 384, accuracy: 0.001)

        let ipadLandscape = WorkspaceLayoutMetrics.compute(
            width: 1024,
            collapsed: false,
            trayWanted: false,
            hasTool: false,
            botPanelWanted: false,
            browserWanted: false,
            rightPane: termPane
        )
        XCTAssertTrue(ipadLandscape.showSidebar)
        XCTAssertGreaterThan(ipadLandscape.eachSplitPaneWidth, 400)
    }

    // MARK: - 2. Conflict Handling (Second Chat, Repeated Click, Panels, Browser, Directory Switch)

    func testRepeatedTerminalClickFocusesWithoutResetOrDuplicate() {
        let existing = SplitRightPaneState.terminal(
            rootPath: projectA.rootPath,
            fingerprint: projectA.fingerprint,
            mode: .project,
            scopeTitle: "ProjectA",
            running: true
        )
        let decision = SplitPaneTransition.decideOpenTerminal(
            target: projectA,
            brokenBindingReason: nil,
            currentRightPane: existing
        )
        XCTAssertEqual(decision, .focusExisting(dismissRightPanels: true, hideBrowser: true))
    }

    func testOpeningTerminalRespectsIdleVsBusySecondChat() {
        // Idle second chat -> cleanly replaced (after flushing draft).
        let idleChat = SplitRightPaneState.chat(id: "c2", rootPath: projectA.rootPath, busy: false)
        XCTAssertEqual(
            SplitPaneTransition.decideOpenTerminal(target: projectA, brokenBindingReason: nil, currentRightPane: idleChat),
            .openNew(replaceIdleChat: true, dismissRightPanels: true, hideBrowser: true)
        )

        // Running second chat -> BLOCKED, never terminates in-flight chat task!
        let busyChat = SplitRightPaneState.chat(id: "c2", rootPath: projectA.rootPath, busy: true)
        guard case .blocked(let reason) = SplitPaneTransition.decideOpenTerminal(
            target: projectA,
            brokenBindingReason: nil,
            currentRightPane: busyChat
        ) else {
            XCTFail("Expected busy split chat to block replacing with terminal")
            return
        }
        XCTAssertTrue(reason.contains("分屏会话正在运行"))
    }

    func testOpeningSecondChatRespectsIdleVsRunningTerminal() {
        let idleTerm = SplitRightPaneState.terminal(
            rootPath: projectA.rootPath,
            fingerprint: projectA.fingerprint,
            mode: .project,
            scopeTitle: "ProjectA",
            running: false
        )
        XCTAssertEqual(
            SplitPaneTransition.decideOpenSplitChat(currentRightPane: idleTerm),
            .openNew(closeIdleTerminal: true)
        )

        let runningTerm = SplitRightPaneState.terminal(
            rootPath: projectA.rootPath,
            fingerprint: projectA.fingerprint,
            mode: .project,
            scopeTitle: "ProjectA",
            running: true
        )
        guard case .blocked(let reason) = SplitPaneTransition.decideOpenSplitChat(currentRightPane: runningTerm) else {
            XCTFail("Expected running terminal to block replacing with split chat")
            return
        }
        XCTAssertTrue(reason.contains("分屏终端正在"))
    }

    func testDirectorySwitchNeverReusesWrongDirectoryOrKillsRunningTerminal() {
        let idleTermA = SplitRightPaneState.terminal(
            rootPath: projectA.rootPath,
            fingerprint: projectA.fingerprint,
            mode: .project,
            scopeTitle: "ProjectA",
            running: false
        )
        // Switching tabs inside the same directory keeps terminal open.
        XCTAssertEqual(
            SplitPaneTransition.decideDirectorySwitch(currentRightPane: idleTermA, nextTarget: projectA),
            .keepTerminal
        )
        // Switching to Project B while terminal is idle closes terminal so Project A terminal is never reused in Project B.
        XCTAssertEqual(
            SplitPaneTransition.decideDirectorySwitch(currentRightPane: idleTermA, nextTarget: projectB),
            .closeIdleTerminal
        )
        // Same-name replacement (different fingerprint, same path) also closes idle terminal!
        let replacedA = SplitPaneTransition.TerminalOpenTarget(
            rootPath: projectA.rootPath,
            fingerprint: "fp-a-new",
            mode: .project,
            scopeTitle: "ProjectA"
        )
        XCTAssertEqual(
            SplitPaneTransition.decideDirectorySwitch(currentRightPane: idleTermA, nextTarget: replacedA),
            .closeIdleTerminal
        )

        // Switching directory while terminal is running is BLOCKED (never terminates running command!).
        let runningTermA = SplitRightPaneState.terminal(
            rootPath: projectA.rootPath,
            fingerprint: projectA.fingerprint,
            mode: .project,
            scopeTitle: "ProjectA",
            running: true
        )
        XCTAssertEqual(
            SplitPaneTransition.decideDirectorySwitch(currentRightPane: runningTermA, nextTarget: projectA),
            .keepTerminal
        )
        guard case .blocked(let reason) = SplitPaneTransition.decideDirectorySwitch(
            currentRightPane: runningTermA,
            nextTarget: projectB
        ) else {
            XCTFail("Expected running terminal to block directory switch")
            return
        }
        XCTAssertTrue(reason.contains("ProjectA"))
    }

    func testUnboundBotOpensIsolatedTerminalAndBrokenBindingBlocksTerminal() {
        XCTAssertEqual(
            SplitPaneTransition.decideOpenTerminal(target: botStandalone, brokenBindingReason: nil, currentRightPane: .none),
            .openNew(replaceIdleChat: false, dismissRightPanels: true, hideBrowser: true)
        )

        guard case .blocked(let reason) = SplitPaneTransition.decideOpenTerminal(
            target: nil,
            brokenBindingReason: "已绑定的项目目录丢失，未静默回落。",
            currentRightPane: .none
        ) else {
            XCTFail("Expected broken binding to block opening terminal")
            return
        }
        XCTAssertTrue(reason.contains("静默回落"))
    }
}

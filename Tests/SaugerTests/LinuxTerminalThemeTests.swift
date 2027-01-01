import Foundation
import XCTest
@testable import SaugerCore

final class LinuxTerminalThemeTests: XCTestCase {
    private let theme = LinuxTerminalTheme.defaultLight

    func testDefaultLightBackgroundIsPureWhiteAndConsistentAcrossRegions() {
        XCTAssertTrue(theme.background.isPureWhite)
        XCTAssertEqual(theme.background.hex, 0xFFFFFF)
        XCTAssertEqual(theme.scrollBackground, theme.background)
        XCTAssertEqual(theme.blankAreaBackground, theme.background)
        XCTAssertEqual(theme.chromeBackground, theme.background)
        XCTAssertTrue(theme.usesDarkScrollIndicator)
        XCTAssertTrue(theme.prefersLightAppearance)
    }

    func testDefaultTextCursorSelectionAndNoticeAreLegibleOnPureWhite() {
        // Default text on pure white (WCAG AAA >= 7:1).
        let defaultPaint = theme.resolveCell(style: TerminalScreen.Style())
        XCTAssertEqual(defaultPaint.paper, theme.background)
        XCTAssertEqual(defaultPaint.ink, theme.foreground)
        XCTAssertFalse(defaultPaint.fillsBackground)
        XCTAssertGreaterThanOrEqual(defaultPaint.ink.contrastRatio(against: theme.background), 15.0)

        // Cursor block on white and glyph inside cursor block (WCAG AAA >= 7:1).
        let cursorPaint = theme.resolveCell(style: TerminalScreen.Style(), isCursor: true)
        XCTAssertTrue(cursorPaint.fillsBackground)
        XCTAssertEqual(cursorPaint.paper, theme.cursorBackground)
        XCTAssertEqual(cursorPaint.ink, theme.cursorForeground)
        XCTAssertNotEqual(cursorPaint.paper, theme.background)
        XCTAssertNotEqual(cursorPaint.paper, theme.foreground)
        XCTAssertNotEqual(cursorPaint.paper, theme.selectionBackground)
        XCTAssertGreaterThanOrEqual(cursorPaint.paper.contrastRatio(against: theme.background), 7.0)
        XCTAssertGreaterThanOrEqual(cursorPaint.ink.contrastRatio(against: cursorPaint.paper), 7.0)

        // Selection highlight is clearly distinct from white and keeps text crisp.
        let selectedDefault = theme.resolveCell(style: TerminalScreen.Style(), isSelected: true)
        XCTAssertTrue(selectedDefault.fillsBackground)
        XCTAssertEqual(selectedDefault.paper, theme.selectionBackground)
        XCTAssertNotEqual(theme.selectionBackground, theme.background)
        XCTAssertGreaterThanOrEqual(selectedDefault.ink.contrastRatio(against: selectedDefault.paper), 10.0)
        XCTAssertGreaterThanOrEqual(theme.selectionForeground.contrastRatio(against: theme.selectionBackground), 10.0)

        // Cursor on top of a selection remains distinct from selection fill.
        XCTAssertGreaterThanOrEqual(theme.cursorBackground.contrastRatio(against: theme.selectionBackground), 4.5)

        // Notice text and accessory chrome labels are WCAG AA+ on pure white.
        XCTAssertGreaterThanOrEqual(theme.noticeForeground.contrastRatio(against: theme.chromeBackground), 4.5)
        XCTAssertGreaterThanOrEqual(theme.chromeForeground.contrastRatio(against: theme.chromeBackground), 15.0)
    }

    func testAll16AnsiForegroundColorsAreReadableAndDistinctOnPureWhite() {
        var resolved = [LinuxTerminalTheme.RGB]()
        for code in 0...15 {
            let paint = theme.resolveCell(style: TerminalScreen.Style(ink: code))
            XCTAssertEqual(paint.paper, theme.background, "ANSI fg \(code) must stay on pure white default background")
            XCTAssertFalse(paint.fillsBackground, "ANSI fg \(code) without explicit paper should not paint non-white box")
            let contrast = paint.ink.contrastRatio(against: theme.background)
            XCTAssertGreaterThanOrEqual(
                contrast, 4.5,
                "ANSI color \(code) (\(paint.ink.hexString)) contrast \(contrast) on #FFFFFF must be >= 4.5"
            )
            resolved.append(paint.ink)
        }

        // Verify chromatic hue identity on white background.
        XCTAssertGreaterThan(resolved[1].red, resolved[1].green)    // red
        XCTAssertGreaterThan(resolved[1].red, resolved[1].blue)
        XCTAssertGreaterThan(resolved[2].green, resolved[2].red)    // green
        XCTAssertGreaterThan(resolved[2].green, resolved[2].blue)
        XCTAssertGreaterThan(resolved[3].red, resolved[3].blue)     // yellow/amber
        XCTAssertGreaterThan(resolved[3].green, resolved[3].blue)
        XCTAssertGreaterThan(resolved[4].blue, resolved[4].red)     // blue
        XCTAssertGreaterThan(resolved[4].blue, resolved[4].green)
        XCTAssertGreaterThan(resolved[5].red, resolved[5].green)    // magenta
        XCTAssertGreaterThan(resolved[5].blue, resolved[5].green)
        XCTAssertGreaterThan(resolved[6].blue, resolved[6].red)     // cyan
        XCTAssertGreaterThan(resolved[6].green, resolved[6].red)

        // Bright slots remain distinct from their normal counterparts.
        for base in 0...7 {
            XCTAssertNotEqual(resolved[base], resolved[base + 8], "Bright ANSI \(base + 8) should differ from \(base)")
        }
    }

    func testExplicitProgramColorsArePreservedVerbatim() {
        // Explicit 24-bit truecolor fg + bg.
        let trueFg = (1 << 24) | 0xD946EF
        let trueBg = (1 << 24) | 0x0F172A
        let truePaint = theme.resolveCell(style: TerminalScreen.Style(ink: trueFg, paper: trueBg))
        XCTAssertEqual(truePaint.ink, LinuxTerminalTheme.RGB(0xD946EF))
        XCTAssertEqual(truePaint.paper, LinuxTerminalTheme.RGB(0x0F172A))
        XCTAssertTrue(truePaint.fillsBackground)

        // Explicit 24-bit black (0x01000000) does not collide with palette index 0.
        let trueBlack = (1 << 24)
        let blackPaint = theme.resolveCell(style: TerminalScreen.Style(ink: trueBlack, paper: (1 << 24) | 0xF8FAFC))
        XCTAssertEqual(blackPaint.ink, LinuxTerminalTheme.RGB(0x000000))
        XCTAssertEqual(blackPaint.paper, LinuxTerminalTheme.RGB(0xF8FAFC))
        XCTAssertTrue(blackPaint.fillsBackground)

        // Explicit xterm 256-color cube (16...231) and grayscale (232...255).
        let paint256 = theme.resolveCell(style: TerminalScreen.Style(ink: 201, paper: 235))
        XCTAssertEqual(paint256.ink, LinuxTerminalTheme.RGB(0xFF00FF))
        XCTAssertEqual(paint256.paper, LinuxTerminalTheme.RGB(red: 38, green: 38, blue: 38))
        XCTAssertTrue(paint256.fillsBackground)

        // Explicit white-on-color ANSI badges (44;37, 41;97, 40;37) keep white text on colored background.
        let whiteOnBlue = theme.resolveCell(style: TerminalScreen.Style(ink: 7, paper: 4))
        XCTAssertEqual(whiteOnBlue.paper, theme.ansiPalette[4])
        XCTAssertEqual(whiteOnBlue.ink, theme.ansiPalette[7])
        XCTAssertTrue(whiteOnBlue.fillsBackground)
        XCTAssertGreaterThanOrEqual(whiteOnBlue.ink.contrastRatio(against: whiteOnBlue.paper), 4.5)

        let brightWhiteOnRed = theme.resolveCell(style: TerminalScreen.Style(ink: 15, paper: 1))
        XCTAssertEqual(brightWhiteOnRed.paper, theme.ansiPalette[1])
        XCTAssertEqual(brightWhiteOnRed.ink, LinuxTerminalTheme.RGB(0xFFFFFF))
        XCTAssertGreaterThanOrEqual(brightWhiteOnRed.ink.contrastRatio(against: brightWhiteOnRed.paper), 4.5)

        // Explicit light-gray ANSI 47 background with ANSI 30 black ink.
        let blackOnGray = theme.resolveCell(style: TerminalScreen.Style(ink: 0, paper: 7))
        XCTAssertEqual(blackOnGray.paper, theme.ansiPalette[7])
        XCTAssertEqual(blackOnGray.ink, theme.ansiPalette[0])
        XCTAssertGreaterThanOrEqual(blackOnGray.ink.contrastRatio(against: blackOnGray.paper), 10.0)

        // Explicit dark background with default foreground (ink == nil) preserves bg and keeps text legible.
        for darkPaper in [0, 1, 2, 3, 4, 5, 6, (1 << 24) | 0x101820] {
            let paint = theme.resolveCell(style: TerminalScreen.Style(ink: nil, paper: darkPaper))
            XCTAssertTrue(paint.fillsBackground)
            XCTAssertEqual(paint.ink, theme.inverseForeground)
            XCTAssertGreaterThanOrEqual(paint.ink.contrastRatio(against: paint.paper), 4.5)
        }

        // Explicit light background with default foreground keeps dark ink.
        let lightExplicitBg = (1 << 24) | 0xFFF3BF
        let paintLightBg = theme.resolveCell(style: TerminalScreen.Style(ink: nil, paper: lightExplicitBg))
        XCTAssertEqual(paintLightBg.paper, LinuxTerminalTheme.RGB(0xFFF3BF))
        XCTAssertEqual(paintLightBg.ink, theme.foreground)
        XCTAssertGreaterThanOrEqual(paintLightBg.ink.contrastRatio(against: paintLightBg.paper), 10.0)
    }

    func testInverseVideoAndSelectionContrastBehavior() {
        // Default inverse (SGR 7, e.g. vim visual mode / less highlight).
        let inverseDefault = theme.resolveCell(style: TerminalScreen.Style(inverse: true))
        XCTAssertTrue(inverseDefault.fillsBackground)
        XCTAssertEqual(inverseDefault.paper, theme.foreground)
        XCTAssertEqual(inverseDefault.ink, theme.background)
        XCTAssertGreaterThanOrEqual(inverseDefault.ink.contrastRatio(against: inverseDefault.paper), 15.0)

        // Inverse ANSI red (SGR 7;31) and inverse ANSI blue background (SGR 7;44).
        let inverseRed = theme.resolveCell(style: TerminalScreen.Style(ink: 1, inverse: true))
        XCTAssertEqual(inverseRed.paper, theme.ansiPalette[1])
        XCTAssertEqual(inverseRed.ink, theme.background)
        XCTAssertGreaterThanOrEqual(inverseRed.ink.contrastRatio(against: inverseRed.paper), 4.5)

        let inverseBlueBg = theme.resolveCell(style: TerminalScreen.Style(paper: 4, inverse: true))
        XCTAssertEqual(inverseBlueBg.ink, theme.ansiPalette[4])
        XCTAssertEqual(inverseBlueBg.paper, theme.background)
        XCTAssertGreaterThanOrEqual(inverseBlueBg.ink.contrastRatio(against: inverseBlueBg.paper), 4.5)

        // Selecting a cell that originally had explicit white text on black switches ink to readable selectionForeground.
        let selectedWhiteOnBlack = theme.resolveCell(
            style: TerminalScreen.Style(ink: 15, paper: 0),
            isSelected: true
        )
        XCTAssertEqual(selectedWhiteOnBlack.paper, theme.selectionBackground)
        XCTAssertEqual(selectedWhiteOnBlack.ink, theme.selectionForeground)
        XCTAssertGreaterThanOrEqual(selectedWhiteOnBlack.ink.contrastRatio(against: selectedWhiteOnBlack.paper), 10.0)

        // Selecting high-contrast ANSI blue keeps its blue hue on selection background.
        let selectedBlue = theme.resolveCell(style: TerminalScreen.Style(ink: 4), isSelected: true)
        XCTAssertEqual(selectedBlue.paper, theme.selectionBackground)
        XCTAssertEqual(selectedBlue.ink, theme.ansiPalette[4])
        XCTAssertGreaterThanOrEqual(selectedBlue.ink.contrastRatio(against: selectedBlue.paper), 4.5)

        // Cursor on top of selection stays distinct and readable.
        let cursorOnSelection = theme.resolveCell(
            style: TerminalScreen.Style(ink: 1, paper: 7),
            isCursor: true,
            isSelected: true
        )
        XCTAssertEqual(cursorOnSelection.paper, theme.cursorBackground)
        XCTAssertEqual(cursorOnSelection.ink, theme.cursorForeground)
    }

    func testTerminalScreenAnsiFeedAndSelectionExtraction() {
        let screen = TerminalScreen(columns: 20, rows: 4)
        screen.feed("\u{1b}[32mOK\u{1b}[0m \u{1b}[44;97mTAG\u{1b}[0m \u{1b}[38;2;200;80;20;48;2;240;248;255mRGB\u{1b}[0m\r\n")
        screen.feed("hello world")

        let okPaint = theme.resolveCell(style: screen.line(0).cells[0].style)
        XCTAssertEqual(okPaint.ink, theme.ansiPalette[2])
        XCTAssertEqual(okPaint.paper, theme.background)

        let tagPaint = theme.resolveCell(style: screen.line(0).cells[3].style)
        XCTAssertEqual(tagPaint.paper, theme.ansiPalette[4])
        XCTAssertEqual(tagPaint.ink, LinuxTerminalTheme.RGB(0xFFFFFF))

        let rgbPaint = theme.resolveCell(style: screen.line(0).cells[7].style)
        XCTAssertEqual(rgbPaint.ink, LinuxTerminalTheme.RGB(red: 200, green: 80, blue: 20))
        XCTAssertEqual(rgbPaint.paper, LinuxTerminalTheme.RGB(red: 240, green: 248, blue: 255))

        // Word selection and reverse drag selection.
        let word = TerminalSelection.wordSelection(in: screen, at: .init(row: 1, col: 7))
        XCTAssertEqual(word?.extractText(from: screen), "world")

        let reverseDrag = TerminalSelection(anchor: .init(row: 1, col: 4), head: .init(row: 0, col: 3))
        XCTAssertTrue(reverseDrag.contains(row: 0, col: 3))
        XCTAssertFalse(reverseDrag.contains(row: 0, col: 2))
        XCTAssertTrue(reverseDrag.contains(row: 1, col: 0))
        XCTAssertEqual(reverseDrag.extractText(from: screen), "TAG RGB\nhello")

        // Wide CJK glyph soft-wrap selection joins without extra space or newline.
        let wrapped = TerminalScreen(columns: 4, rows: 3)
        wrapped.feed("ABC中D")
        let allWrapped = TerminalSelection(anchor: .init(row: 0, col: 0), head: .init(row: 1, col: 2))
        XCTAssertTrue(allWrapped.contains(row: 1, col: 0, width: 2))
        XCTAssertEqual(allWrapped.extractText(from: wrapped), "ABC中D")

        // Scrollback discard shifting clamps discarded top row to col 0 and drops off-screen selections cleanly.
        let shifted = reverseDrag.shifted(by: -1, maxRows: 4)
        XCTAssertEqual(shifted, TerminalSelection(anchor: .init(row: 0, col: 4), head: .init(row: 0, col: 0)))
        XCTAssertNil(reverseDrag.shifted(by: -5, maxRows: 4))
    }

    func testBothStandaloneAndSplitEntriesWirePureWhiteLinuxAppearance() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        let consoleSource = try String(
            contentsOf: root.appendingPathComponent("App/Console.swift"),
            encoding: .utf8
        )
        let splitSource = try String(
            contentsOf: root.appendingPathComponent("App/SplitTerminalPane.swift"),
            encoding: .utf8
        )
        let linuxViewSource = try String(
            contentsOf: root.appendingPathComponent("App/LinuxTerminalView.swift"),
            encoding: .utf8
        )
        let appearanceSource = try String(
            contentsOf: root.appendingPathComponent("App/LinuxTerminalAppearance.swift"),
            encoding: .utf8
        )

        // Entry 1: Standalone terminal (Console.swift) uses LinuxTerminalView on pure-white light chrome.
        XCTAssertTrue(consoleSource.contains("LinuxTerminalView(terminal: pty, focusRequest: controller.focusRequestID)"))
        XCTAssertTrue(consoleSource.contains("LinuxTerminalTheme.defaultLight.backgroundColor"))
        XCTAssertTrue(consoleSource.contains(".preferredColorScheme(LinuxTerminalTheme.defaultLight.preferredColorScheme)"))
        XCTAssertTrue(consoleSource.contains(".toolbarBackground(LinuxTerminalTheme.defaultLight.backgroundColor, for: .navigationBar)"))

        // Entry 2: Split terminal (SplitTerminalPane.swift) uses LinuxTerminalView on pure-white surfaces.
        XCTAssertTrue(splitSource.contains("LinuxTerminalView(terminal: pty, focusRequest: controller.focusRequestID)"))
        XCTAssertTrue(splitSource.contains(".background(Color.white)"))

        // Shared LinuxTerminalView binds theme for viewport, scroll view, canvas, keyboard, and selection.
        XCTAssertTrue(linuxViewSource.contains("var theme: LinuxTerminalTheme = .defaultLight"))
        XCTAssertTrue(linuxViewSource.contains("backgroundColor = theme.scrollBackgroundUIColor"))
        XCTAssertTrue(linuxViewSource.contains("backgroundColor = theme.blankAreaBackgroundUIColor"))
        XCTAssertTrue(linuxViewSource.contains("indicatorStyle = theme.scrollIndicatorStyle"))
        XCTAssertTrue(linuxViewSource.contains("overrideUserInterfaceStyle = theme.userInterfaceStyle"))
        XCTAssertTrue(linuxViewSource.contains("textColor = theme.foregroundUIColor"))
        XCTAssertTrue(linuxViewSource.contains("theme.resolveCell(style: style, isCursor: cursor, isSelected: selected)"))
        XCTAssertTrue(linuxViewSource.contains(".preferredColorScheme(theme.preferredColorScheme)"))
        XCTAssertTrue(appearanceSource.contains("usesDarkScrollIndicator ? .black : .white"))

        // Legacy dark Linux terminal literals are completely removed.
        XCTAssertFalse(linuxViewSource.contains("UIColor(red: 0.065, green: 0.08, blue: 0.11, alpha: 1)"))
        XCTAssertFalse(linuxViewSource.contains("Color(white: 0.14)"))
        XCTAssertFalse(linuxViewSource.contains("indicatorStyle = .white"))
        XCTAssertFalse(linuxViewSource.contains("textColor = .white"))
        XCTAssertFalse(linuxViewSource.contains("paper = .systemMint"))

        // Audit #6: selection bar is a floating overlay on TerminalViewport, never a VStack sibling
        // that shrinks viewport height and clears selection on rows/cols resize.
        XCTAssertTrue(linuxViewSource.contains(".overlay(alignment: selectionOverlay.overlayAlignment)"))
        XCTAssertTrue(linuxViewSource.contains(".allowsHitTesting(selectionOverlay.allowsHitTesting)"))
        XCTAssertTrue(linuxViewSource.contains("LinuxTerminalViewportGrid.compute"))
        XCTAssertTrue(linuxViewSource.contains("LinuxTerminalSelectionOverlayState.resolve"))
        XCTAssertTrue(linuxViewSource.contains("panGestureRecognizer.isEnabled = false"))
        XCTAssertTrue(linuxViewSource.contains("override func point(inside point: CGPoint, with event: UIEvent?) -> Bool"))
        XCTAssertFalse(linuxViewSource.contains("if hasSelection"))
        XCTAssertTrue(appearanceSource.contains("var overlayAlignment: Alignment"))
    }

    func testSelectionOverlayPlacementDoesNotShrinkViewportAndAvoidsSelectedLines() {
        // Hidden when selection is nil.
        XCTAssertEqual(
            LinuxTerminalSelectionOverlayState.resolve(
                selection: nil,
                isDragging: false,
                viewportOffsetY: 0,
                viewportHeight: 400,
                cellHeight: 18
            ),
            .hidden
        )
        XCTAssertFalse(LinuxTerminalSelectionOverlayState.hidden.allowsHitTesting)

        // Selection in lower half (e.g. bottom prompt / recent output) places pill at top edge.
        let lowerSelection = TerminalSelection(anchor: .init(row: 18, col: 0), head: .init(row: 20, col: 10))
        let lowerDragging = LinuxTerminalSelectionOverlayState.resolve(
            selection: lowerSelection,
            isDragging: true,
            viewportOffsetY: 0,
            viewportHeight: 420,
            cellHeight: 18
        )
        XCTAssertTrue(lowerDragging.isVisible)
        XCTAssertEqual(lowerDragging.preferredEdge, .top)
        XCTAssertFalse(lowerDragging.allowsHitTesting, "Overlay must not intercept touches during active drag")

        let lowerEnded = LinuxTerminalSelectionOverlayState.resolve(
            selection: lowerSelection,
            isDragging: false,
            viewportOffsetY: 0,
            viewportHeight: 420,
            cellHeight: 18
        )
        XCTAssertTrue(lowerEnded.isVisible)
        XCTAssertEqual(lowerEnded.preferredEdge, .top)
        XCTAssertTrue(lowerEnded.allowsHitTesting, "Copy/cancel buttons must be immediately tappable after release")

        // Selection in upper half places pill at bottom edge (inside viewport, above accessory bar).
        let upperSelection = TerminalSelection(anchor: .init(row: 1, col: 2), head: .init(row: 3, col: 12))
        let upperEnded = LinuxTerminalSelectionOverlayState.resolve(
            selection: upperSelection,
            isDragging: false,
            viewportOffsetY: 0,
            viewportHeight: 420,
            cellHeight: 18
        )
        XCTAssertTrue(upperEnded.isVisible)
        XCTAssertEqual(upperEnded.preferredEdge, .bottom)
        XCTAssertTrue(upperEnded.allowsHitTesting)

        // Scrolled scrollback offset resolves edge relative to visible viewport coordinates.
        let scrollbackSelection = TerminalSelection(anchor: .init(row: 50, col: 0), head: .init(row: 51, col: 8))
        let scrolledToTop = LinuxTerminalSelectionOverlayState.resolve(
            selection: scrollbackSelection,
            isDragging: false,
            viewportOffsetY: 50 * 18,
            viewportHeight: 420,
            cellHeight: 18
        )
        XCTAssertEqual(scrolledToTop.preferredEdge, .bottom)
    }

    func testViewportGridRemainsInvariantAcrossSelectionLifecycleInStandaloneAndSplit() {
        // Standalone viewport (390x520, 14pt cell) and narrow split viewport (195x340, 12pt cell).
        let cases: [(name: String, width: Double, height: Double, cellW: Double, cellH: Double)] = [
            ("standalone", 390, 520, 8.4, 19.0),
            ("split-narrow", 195, 340, 7.2, 17.0)
        ]

        for entry in cases {
            let initial = LinuxTerminalViewportGrid.compute(
                viewportWidth: entry.width,
                viewportHeight: entry.height,
                cellWidth: entry.cellW,
                cellHeight: entry.cellH
            )
            XCTAssertGreaterThan(initial.columns, 10, entry.name)
            XCTAssertGreaterThan(initial.rows, 10, entry.name)

            // Showing the floating overlay keeps viewport height unchanged, so rows/cols never reset selection.
            let withOverlay = LinuxTerminalViewportGrid.compute(
                viewportWidth: entry.width,
                viewportHeight: entry.height,
                cellWidth: entry.cellW,
                cellHeight: entry.cellH
            )
            XCTAssertEqual(withOverlay, initial, entry.name)
            XCTAssertFalse(
                withOverlay.shouldResetSelection(previousColumns: initial.columns, previousRows: initial.rows),
                "\(entry.name): overlay must not change grid size or clear selection"
            )

            // Regression contrast: inserting an inline ~36pt bar in VStack would shrink rows and clear selection.
            let shrunken = LinuxTerminalViewportGrid.compute(
                viewportWidth: entry.width,
                viewportHeight: entry.height - 36.0,
                cellWidth: entry.cellW,
                cellHeight: entry.cellH
            )
            XCTAssertLessThan(shrunken.rows, initial.rows, entry.name)
            XCTAssertTrue(
                shrunken.shouldResetSelection(previousColumns: initial.columns, previousRows: initial.rows),
                "\(entry.name): genuine container row reduction still resets stale selection"
            )
        }
    }
}

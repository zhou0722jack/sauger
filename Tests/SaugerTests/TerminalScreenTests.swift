import XCTest
@testable import SaugerCore

final class TerminalScreenTests: XCTestCase {
    func testRedrawSplitEscapeColorsAndCursor() {
        let s = TerminalScreen(columns: 16, rows: 4)
        s.feed("download 1%\r\u{1b}[3")
        s.feed("1;44;1m完成\u{1b}[0m\u{1b}[K")
        XCTAssertEqual(s.plainText, "完成")
        XCTAssertEqual(s.x, 4)
        XCTAssertEqual(s.line(0).cells[0].style, .init(ink: 1, paper: 4, bold: true))
        XCTAssertEqual(s.line(0).cells[1].width, 0)
        s.feed("\r\nabX\u{8}c\u{1b}[1A\u{1b}[5G!")
        XCTAssertEqual(s.plainText, "完成!\nabc")
        XCTAssertEqual(s.feed("\u{1b}[6n"), "\u{1b}[1;6R")
        s.feed("\u{1b}[?25l\u{1b}[2J\u{1b}[H\u{1b}[38;5;201;48;2;1;2;3mA")
        XCTAssertFalse(s.cursorVisible)
        XCTAssertEqual(s.plainText, "A")
        XCTAssertEqual(s.line(0).cells.first?.style, .init(ink: 201, paper: 0x1010203))
    }

    func testWideOverwriteCombiningAndErase() {
        let s = TerminalScreen(columns: 10, rows: 3)
        s.feed("你e")
        s.feed("\u{301}好🙂")
        XCTAssertEqual(s.x, 7)
        XCTAssertEqual(s.line(0).text, "你é好🙂")
        s.feed("\r\u{1b}[Cx")
        XCTAssertEqual(s.line(0).text, " xé好🙂")
        s.feed("\u{1b}[4G\u{1b}[P")
        XCTAssertEqual(s.line(0).text, " xé 🙂")
        s.feed("\u{1b}[@y")
        XCTAssertEqual(s.line(0).text, " xéy 🙂")
    }

    func testIsolationAlternateScreenAndSplitStrings() {
        let a = TerminalScreen(columns: 12, rows: 3)
        let b = TerminalScreen(columns: 12, rows: 3)
        a.feed("private\u{1b}[?1049h\u{1b}[?1h\u{1b}[?2004hvim")
        b.feed("B\u{1b}]52;c;SECRET")
        b.feed("\u{1b}")
        b.feed("\\OK\u{1b}Pmore\u{1b}\\")
        XCTAssertEqual(a.plainText, "vim")
        XCTAssertEqual(b.plainText, "BOK")
        XCTAssertTrue(a.applicationCursor)
        XCTAssertTrue(a.bracketedPaste)
        XCTAssertFalse(b.applicationCursor)
        XCTAssertFalse(b.bracketedPaste)
        a.resize(columns: 6, rows: 2)
        a.feed("\u{1b}[?1049l!")
        XCTAssertEqual(a.plainText, "privat\ne!")
        XCTAssertEqual(b.plainText, "BOK")
    }

    func testWideGlyphWrappingDoesNotAddPaddingWhenRotated() {
        let s = TerminalScreen(columns: 4, rows: 3)
        s.feed("ABC中D")
        XCTAssertEqual(s.plainText, "ABC\n中D")
        s.resize(columns: 10, rows: 2)
        XCTAssertEqual(s.plainText, "ABC中D")
        XCTAssertEqual(s.x, 6)
        s.resize(columns: 4, rows: 3)
        s.resize(columns: 10, rows: 2)
        XCTAssertEqual(s.plainText, "ABC中D")
    }

    func testHistoryAndResizeAtRightEdge() {
        let s = TerminalScreen(columns: 6, rows: 2)
        s.feed("123456")
        XCTAssertEqual(s.y, 0)
        s.feed("7\r\nsecond\r\nthird")
        XCTAssertEqual(s.plainText, "123456\n7\nsecond\nthird")
        s.resize(columns: 12, rows: 4)
        XCTAssertEqual(s.plainText, "1234567\nsecond\nthird")
        XCTAssertEqual(s.cursorLine, 2)
        s.resize(columns: 4, rows: 2)
        s.feed("!")
        XCTAssertEqual(s.plainText, "1234\n567\nseco\nnd\nthir\nd!")
        s.feed(String(repeating: "\r\nmore", count: 1700))
        XCTAssertLessThan(s.lineCount, 1550)
        XCTAssertGreaterThan(s.discardedLines, 0)
        s.feed("\u{1b}[3J")
        XCTAssertEqual(s.lineCount, 2)
    }

    func testMarginsAndBoundedMalformedSequences() {
        let s = TerminalScreen(columns: 5, rows: 4)
        s.feed("a\r\nb\r\nc\r\nd\u{1b}[2;3r\u{1b}[3;1H\nX")
        XCTAssertEqual(s.plainText, "a\nc\nX\nd")
        s.feed("\u{1b}[" + String(repeating: "9", count: 4096) + "CY")
        XCTAssertEqual(s.line(2).text, "XY")
        s.feed("\u{1b}]unterminated", truncated: true)
        s.feed("\rZ")
        XCTAssertEqual(s.line(2).text, "ZY")
    }

    func testRawInputIsOrderedBoundedAndUnicodeSafe() {
        var input = TerminalInput()
        let value = String(repeating: "字🙂", count: 1200) + "e" + String(repeating: "\u{301}", count: 3000)
        XCTAssertTrue(input.enqueue("a"))
        XCTAssertTrue(input.enqueue(value))
        XCTAssertFalse(input.enqueue(String(repeating: "x", count: 65_536)))
        XCTAssertFalse(input.enqueue("\0"))
        XCTAssertTrue(input.enqueue("\t\u{3}\u{4}"))
        var wire = ""
        while let chunk = input.next() {
            XCTAssertLessThanOrEqual(chunk.utf8.count, 4095)
            wire += chunk
        }
        XCTAssertEqual(wire, "a" + value + "\t\u{3}\u{4}")
        XCTAssertEqual(TerminalKey.up.sequence(application: false), "\u{1b}[A")
        XCTAssertEqual(TerminalKey.left.sequence(application: true), "\u{1b}OD")
        XCTAssertEqual(TerminalInput.paste("a\r\nb", bracketed: false), "a\rb")
        XCTAssertEqual(TerminalInput.paste("a\u{1b}[201~b", bracketed: true), "\u{1b}[200~a[201~b\u{1b}[201~")
    }

    #if SAUGER_ARM64
    func testGuestPerKeyEchoResizeCompletionHistoryAndInterrupt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try "content".write(to: root.appendingPathComponent("unique-file"), atomically: true, encoding: .utf8)
        let shell = Shell(root: root, userTerminal: true)
        let first = try await shell.start("linux", cwd: root, wait: 250)
        let id = try XCTUnwrap(first.sessionID)
        let screen = TerminalScreen()
        screen.feed(first.output)
        try await shell.resizeLinux(id, columns: 59, rows: 15)
        screen.resize(columns: 59, rows: 15)

        func send(_ input: String) async throws {
            try await shell.writeLinux(id, chars: input)
        }
        func waitFor(_ label: String, _ matches: () -> Bool) async throws {
            let end = ContinuousClock.now.advanced(by: .seconds(5))
            while !matches() && ContinuousClock.now < end {
                let result = try await shell.poll(id, chars: "", wait: 0)
                let reply = screen.feed(result.output)
                if !reply.isEmpty { try await send(reply) }
                if result.exitCode != nil { break }
                try await Task.sleep(for: .milliseconds(15))
            }
            XCTAssertTrue(matches(), "\(label) failed with screen \(screen.plainText.debugDescription)")
        }
        try await send("e")
        try await waitFor("self echo before Enter") { screen.plainText.hasSuffix("e") }
        try await send("cho uni\t")
        try await waitFor("completion") { screen.plainText.hasSuffix("echo unique-file") }
        try await send("\r")
        try await waitFor("execution") { screen.plainText.contains("\nunique-file\n") }
        try await send(TerminalKey.up.sequence(application: screen.applicationCursor))
        try await waitFor("history") { screen.plainText.hasSuffix("echo unique-file") }
        try await send("\u{3}")
        try await send("stty size\r")
        try await waitFor("window size") { screen.plainText.contains("\n15 59\n") }
        try await send("printf '\\033[32m中文\\033[0m\\n'\r")
        try await waitFor("ANSI and Unicode") { screen.plainText.contains("\n中文\n") }
        XCTAssertTrue((0..<screen.lineCount).contains { screen.line($0).cells.first?.style.ink == 2 })
        try await send("\u{4}")
        var code: Int32?
        for _ in 0..<100 {
            let result = try await shell.poll(id, chars: "", wait: 0)
            if let status = result.exitCode { code = status; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        await shell.stopAll()
        XCTAssertNotNil(code)
    }
    #endif
}

import XCTest
@testable import SaugerCore

final class BrowserCommandsTests: XCTestCase {
    func testSpecsAndNamesMatchContract() throws {
        let specs = BrowserCommands.specs()
        let expected: Set<String> = [
            "browser_open", "browser_snapshot", "browser_click",
            "browser_type", "browser_select", "browser_press",
            "browser_scroll", "browser_back", "browser_forward", "browser_reload"
        ]
        XCTAssertEqual(BrowserCommands.names, expected)
        XCTAssertEqual(specs.count, expected.count)
        for spec in specs {
            let name = try XCTUnwrap(spec["name"] as? String)
            XCTAssertEqual(spec["type"] as? String, "function", name)
            let params = try XCTUnwrap(spec["parameters"] as? Object, name)
            XCTAssertEqual(params["additionalProperties"] as? Bool, false, name)
            XCTAssertNotNil(params["properties"] as? [String: Object], name)
            XCTAssertNotNil(params["required"] as? [String], name)
        }
        XCTAssertTrue(BrowserCommands.guidance.contains("untrusted"))
        XCTAssertTrue(BrowserCommands.guidance.contains("sensitive"))
        XCTAssertTrue(BrowserCommands.guidance.contains("cookies/storage"))
        XCTAssertFalse(BrowserCommands.names.contains("browser_eval"))
        XCTAssertFalse(BrowserCommands.names.contains("browser_js"))
    }

    func testDecodeAndToolsValidate() throws {
        let open = try BrowserCommands.decode("browser_open", ["url": "https://example.org/docs?secret=1#top"])
        XCTAssertEqual(open, .open(try XCTUnwrap(URL(string: "https://example.org/docs?secret=1#top"))))
        XCTAssertEqual(try BrowserCommands.decode("browser_snapshot", [:]), .snapshot(offset: 0))
        XCTAssertEqual(try BrowserCommands.decode("browser_snapshot", ["offset": 4000]), .snapshot(offset: 4000))
        XCTAssertEqual(try BrowserCommands.decode("browser_click", ["ref": 3]), .click(ref: 3))
        XCTAssertEqual(try BrowserCommands.decode("browser_type", ["ref": 2, "text": "hello 世界"]), .type(ref: 2, text: "hello 世界"))
        XCTAssertEqual(try BrowserCommands.decode("browser_select", ["ref": 4, "value": "swift"]), .select(ref: 4, value: "swift"))
        XCTAssertEqual(try BrowserCommands.decode("browser_press", ["ref": 2, "key": "Enter"]), .press(ref: 2, key: "Enter"))
        XCTAssertEqual(try BrowserCommands.decode("browser_scroll", ["delta": -600]), .scroll(delta: -600))
        XCTAssertEqual(try BrowserCommands.decode("browser_back", [:]), .back)
        XCTAssertEqual(try BrowserCommands.decode("browser_forward", [:]), .forward)
        XCTAssertEqual(try BrowserCommands.decode("browser_reload", [:]), .reload)

        // Strict rejections
        XCTAssertThrowsError(try BrowserCommands.decode("browser_eval", ["code": "1+1"]))
        XCTAssertThrowsError(try BrowserCommands.decode("browser_open", [:]))
        XCTAssertThrowsError(try BrowserCommands.decode("browser_open", ["url": "https://example.org", "extra": "x"]))
        XCTAssertThrowsError(try BrowserCommands.decode("browser_click", ["ref": "1"]))
        XCTAssertThrowsError(try BrowserCommands.decode("browser_click", ["ref": true]))
        XCTAssertThrowsError(try BrowserCommands.decode("browser_click", ["ref": 0]))
        XCTAssertThrowsError(try BrowserCommands.decode("browser_click", ["ref": BrowserCommands.maxElements + 1]))
        XCTAssertThrowsError(try BrowserCommands.decode("browser_snapshot", ["offset": -1]))
        XCTAssertThrowsError(try BrowserCommands.decode("browser_snapshot", ["offset": BrowserCommands.maxTextOffset + 1]))
        XCTAssertThrowsError(try BrowserCommands.decode("browser_scroll", ["delta": 0]))
        XCTAssertThrowsError(try BrowserCommands.decode("browser_scroll", ["delta": BrowserCommands.maxScrollDelta + 1]))
        XCTAssertThrowsError(try BrowserCommands.decode("browser_scroll", ["delta": -BrowserCommands.maxScrollDelta - 1]))
        XCTAssertThrowsError(try BrowserCommands.decode("browser_press", ["ref": 1, "key": "Escape"]))
        XCTAssertThrowsError(try BrowserCommands.decode("browser_press", ["ref": 1, "key": "Tab"]))
        XCTAssertThrowsError(try BrowserCommands.decode("browser_select", ["ref": 1, "value": ""]))
        XCTAssertThrowsError(try BrowserCommands.decode("browser_select", ["ref": 1, "value": "a\nb"]))
        XCTAssertThrowsError(try BrowserCommands.decode("browser_type", ["ref": 1, "text": "bad\u{0000}text"]))
        XCTAssertThrowsError(try BrowserCommands.decode("browser_type", ["ref": 1, "text": "bad\u{202E}bidi"]))
        XCTAssertThrowsError(try BrowserCommands.decode("browser_type", ["ref": 1, "text": String(repeating: "a", count: BrowserCommands.maxTypeTextChars + 1)]))
    }

    func testURLValidationAndSanitization() throws {
        for bad in [
            "http://example.org",
            "https://127.0.0.1/",
            "https://[::1]/",
            "https://localhost/",
            "https://internal.lan/",
            "https://example.org:443/",
            "https://user:pass@example.org/",
            "javascript:alert(1)",
            "file:///etc/passwd",
            "data:text/html,<script>1</script>",
            "about:blank",
            "https://example.org/\r\nX:1"
        ] {
            XCTAssertThrowsError(try BrowserCommands.validatePageURL(bad), bad)
        }

        let page = try BrowserCommands.validatePageURL("https://example.org/wiki/%e8%8b%b9%e6%9e%9c?token=secret#frag")
        XCTAssertEqual(page.origin, "https://example.org")
        XCTAssertEqual(page.path, "/wiki/%E8%8B%B9%E6%9E%9C")
        XCTAssertEqual(page.sanitizedURL, "https://example.org/wiki/%e8%8b%b9%e6%9e%9c")
        XCTAssertTrue(page.hadQueryOrFragment)
        XCTAssertFalse(page.sanitizedURL.contains("token"))
        XCTAssertFalse(page.sanitizedURL.contains("secret"))
        XCTAssertFalse(page.sanitizedURL.contains("frag"))
        XCTAssertFalse(page.sanitizedURL.contains("?"))
        XCTAssertFalse(page.sanitizedURL.contains("#"))

        let bare = try BrowserCommands.validatePageURL("https://example.org")
        XCTAssertEqual(bare.origin, "https://example.org")
        XCTAssertEqual(bare.path, "/")
        XCTAssertFalse(bare.hadQueryOrFragment)

        XCTAssertEqual(
            BrowserCommands.sanitizeLinkURL("https://example.org/item?sid=abc#section"),
            "https://example.org/item"
        )
        XCTAssertNil(BrowserCommands.sanitizeLinkURL("http://example.org/item"))
        XCTAssertNil(BrowserCommands.sanitizeLinkURL("javascript:void(0)"))
        XCTAssertNil(BrowserCommands.sanitizeLinkURL("https://localhost/admin"))
    }

    func testSnapshotAndActionFormattingSanitizeAndBoundOutput() throws {
        let page = try BrowserCommands.validatePageURL("https://example.org/search?q=private#top")
        let raw = BrowserCommands.RawSnapshot(
            title: "Hello\n\u{202E}World",
            pageVisible: true,
            textTotal: 40,
            text: "Line 1  \t\r\n\r\n\r\nLine\u{200F} 2",
            nextOffset: 25,
            textTruncatedByNodes: true,
            elements: [
                BrowserCommands.RawSnapshotElement(
                    ref: 1,
                    tag: "A",
                    role: "LINK",
                    type: nil,
                    label: "Docs\nItem",
                    href: "https://example.org/docs?api_key=123#intro",
                    inViewport: true,
                    disabled: false,
                    optionCount: nil
                ),
                BrowserCommands.RawSnapshotElement(
                    ref: 2,
                    tag: "SELECT",
                    role: "combobox",
                    type: nil,
                    label: "Language",
                    href: nil,
                    inViewport: true,
                    disabled: false,
                    optionCount: 3
                ),
                BrowserCommands.RawSnapshotElement(
                    ref: 999,
                    tag: "button",
                    role: "button",
                    type: nil,
                    label: "Out of range",
                    href: nil,
                    inViewport: false,
                    disabled: false,
                    optionCount: nil
                )
            ],
            elementsTruncated: false,
            redactedSensitiveFields: 2,
            redactedSensitiveActions: 1,
            scrollY: 100,
            maxScrollY: 800,
            viewportHeight: 600
        )

        let text = try BrowserCommands.formatSnapshot(raw, page: page, offset: 0)
        XCTAssertFalse(text.contains("private"))
        XCTAssertFalse(text.contains("api_key"))
        XCTAssertFalse(text.contains("123"))
        XCTAssertFalse(text.contains("intro"))
        XCTAssertFalse(text.contains("Out of range"))

        let report = try object(text)
        XCTAssertEqual(report["notice"] as? String, BrowserCommands.untrustedNotice)
        XCTAssertEqual(report["url"] as? String, "https://example.org/search")
        XCTAssertEqual(report["url_sanitized"] as? Bool, true)
        XCTAssertEqual(report["title"] as? String, "Hello World")
        XCTAssertEqual(report["text"] as? String, "Line 1\n\nLine 2")
        XCTAssertEqual(report["text_truncated"] as? Bool, true)
        XCTAssertEqual(report["next_offset"] as? Int, 25)
        XCTAssertEqual(report["redacted_sensitive_fields"] as? Int, 2)
        XCTAssertEqual(report["redacted_sensitive_actions"] as? Int, 1)
        let elements = try XCTUnwrap(report["elements"] as? [Object])
        XCTAssertEqual(elements.count, 2)
        XCTAssertEqual(elements[0]["href"] as? String, "https://example.org/docs")
        XCTAssertEqual(elements[0]["label"] as? String, "Docs Item")
        XCTAssertEqual(elements[1]["option_count"] as? Int, 3)

        XCTAssertThrowsError(try BrowserCommands.formatSnapshot(raw, page: page, offset: 40))
        let nav = try object(try BrowserCommands.formatNavigation(action: "browser_open", page: page, title: "Title\nLine"))
        XCTAssertEqual(nav["url"] as? String, "https://example.org/search")
        XCTAssertEqual(nav["url_sanitized"] as? Bool, true)
        XCTAssertEqual(nav["title"] as? String, "Title Line")
        XCTAssertEqual(nav["notice"] as? String, BrowserCommands.untrustedNotice)
    }

    func testSanitizeSingleLineAndMultilineTruncation() {
        XCTAssertEqual(BrowserCommands.sanitizeSingleLine("  a\tb\nc  ", maxChars: 10), "a b c")
        XCTAssertEqual(BrowserCommands.sanitizeSingleLine("abcdef", maxChars: 4), "abc…")
        XCTAssertEqual(BrowserCommands.sanitizeMultiline("a\r\n\r\n\r\nb", maxChars: 10), "a\n\nb")
        XCTAssertEqual(BrowserCommands.sanitizeMultiline("abcdef", maxChars: 4), "abc…")
        XCTAssertEqual(BrowserCommands.truncateURL("https://example.org/abcdef", limit: 20), "https://example.org…")
    }
}

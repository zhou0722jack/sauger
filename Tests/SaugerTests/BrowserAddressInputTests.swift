import XCTest
@testable import SaugerCore

final class BrowserAddressInputTests: XCTestCase {
    func testKeywordsAlwaysUseGoogle() throws {
        for query in ["Swift", "中文 搜索", "Bing", "DuckDuckGo", "维基百科", "C++ & C# 100%?x=1/2+3#片段", "a%20b  c&hl=en"] {
            let url = try XCTUnwrap(BrowserAddressInput.resolve("  \(query)\n"))
            let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(components.scheme, "https")
            XCTAssertEqual(components.host, "www.google.com")
            XCTAssertEqual(components.path, "/search")
            XCTAssertEqual(components.queryItems, [URLQueryItem(name: "q", value: query)])
            XCTAssertNil(components.fragment)
            // Google interprets a raw plus as a space.
            XCTAssertFalse(url.absoluteString.contains("+"))
        }
        XCTAssertEqual(try BrowserAddressInput.resolve("中文 C++")?.absoluteString,
                       "https://www.google.com/search?q=%E4%B8%AD%E6%96%87%20C%2B%2B")
    }

    func testDirectNavigationPreservesPathQueryAndFragment() throws {
        let address = "example.org/docs/a%20b?q=C%2B%2B&lang=zh#top"
        for prefix in ["", "https://", "HTTPS://"] {
            XCTAssertEqual(try BrowserAddressInput.resolve(" \(prefix)\(address) ")?.absoluteString, "https://" + address)
        }
        XCTAssertEqual(try BrowserAddressInput.resolve("swift.org")?.host, "swift.org")
    }

    func testPublicLinksInQuestionsStayInTheGoogleQuery() throws {
        for query in [
            "How to parse https://example.org",
            "HTTPS://example.org/docs 怎么解析？",
            "请比较 https://example.org/a?q=C%2B%2B&lang=zh#top 和 https://swift.org",
            "How to parse (https://example.org)?",
            "请解释 https://example.org。", "site:swift.org SwiftUI", "Swift 6.1",
            "Swift @MainActor [String] https://swift.org"
        ] {
            let url = try XCTUnwrap(BrowserAddressInput.resolve(query), query)
            let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(components.host, "www.google.com", query)
            XCTAssertEqual(components.path, "/search", query)
            XCTAssertEqual(components.queryItems, [URLQueryItem(name: "q", value: query)], query)
            XCTAssertNil(components.fragment)
        }
    }

    func testRejectedLinksAreNotSentToSearchInsideQuestions() {
        for link in [
            "https://user:pass@example.org", "https://localhost/path", "https://10.0.0.1/",
            "https://example.org:443", "https://[::1]", "https://example.org//path",
            "https://inside.lan", "HTTP://example.org", "file:///tmp/page", "custom://example.org",
            "javascript:alert(1)", "data:text/plain,hello", "user:pass@example.org", "internal.lan",
            "127.0.0.1", "[::1]", "https://", "https://example.org/?next=https://localhost"
        ] {
            for question in ["How to parse \(link)", "\(link) 怎么用", "Compare https://swift.org with \(link)"] {
                XCTAssertThrowsError(try BrowserAddressInput.resolve(question), question)
            }
        }
    }

    func testRestrictedAddressesAreRejectedInsteadOfSearched() {
        for address in ["http://example.org", "file:///tmp/page", "javascript:alert(1)", "data:text/plain,hello",
                        "https://user:pass@example.org", "example.org:443", "localhost", "127.0.0.1",
                        "https://[::1]", "internal.lan", "https://example.org//path"] {
            XCTAssertThrowsError(try BrowserAddressInput.resolve(address), address)
        }
    }

    func testEmptyQueryAndSearchLimits() throws {
        XCTAssertNil(try BrowserAddressInput.resolve(" \t\n "))
        XCTAssertThrowsError(try BrowserAddressInput.resolve("hello\nworld"))
        let limit = String(repeating: "中", count: 170) + "ab"
        XCTAssertNotNil(try BrowserAddressInput.resolve(limit))
        XCTAssertThrowsError(try BrowserAddressInput.resolve(limit + "c"))
    }
}

import XCTest
@testable import SaugerCore

final class WebToolsTests: XCTestCase {
    func testDomainAndAddressPolicy() throws {
        for bad in ["http://example.org", "https://127.0.0.1/", "https://127.1/",
                    "https://[::1]/", "https://internal.lan/", "https://example.org:443/",
                    "https://test.local", "https://example.com@private.home", "https://124/",
                    "https://localhost", "https://example.org\\@local/", "https://%6cocalhost/",
                    "https://test.org/\r\nX:1", "https://user:token@test.com"] {
            XCTAssertThrowsError(try PublicWebRequest(bad),bad)
        }
        for bad: [UInt8] in [[127,0,0,1],[10,1,2,3],[172,18,2,5],[192,168,1,1],[169,254,169,254],
                            [100,64,0,1],[224,1,2,3],Array(repeating:0,count:16),[0xfe,0x80]+Array(repeating:0,count:14),
                            [0x20,0x01,0x0d,0xb8]+Array(repeating:0,count:12)] {
            XCTAssertFalse(PublicWebRequest.isPublic(bad))
        }
        XCTAssertTrue(PublicWebRequest.isPublic([8,8,8,8]))
        XCTAssertTrue(PublicWebRequest.isPublic([0x26,0x06]+Array(repeating:0,count:14)))
        let page = try PublicWebRequest("https://example.org/index.html?a=1#ignored")
        XCTAssertEqual(page.target,"/index.html?a=1")
        XCTAssertThrowsError(try page.wire(braveKey:"test"))
        let request = String(decoding:try page.wire(braveKey:nil),as:UTF8.self)
        XCTAssertFalse(request.contains("Authorization"))
        XCTAssertFalse(request.contains("Cookie"))
        XCTAssertFalse(request.contains("Subscription"))
    }

    func testResponseParser() throws {
        let ok = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=UTF-8\r\n"
        let body = ok + "Transfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n"
        XCTAssertEqual(try PublicWebPage.parse(Data(body.utf8)).text,"abcde")
        for invalid in ["HTTP/1.1 302 Found\r\nLocation: https://example.org\r\n\r\n",
                        ok + "Content-Encoding: gzip\r\n\r\ninvalid",
                        ok + "Content-Length: 9\r\n\r\none",
                        ok + "Transfer-Encoding: chunked\r\n\r\n3\r\nabc",
                        ok + "Transfer-Encoding: chunked\r\n\r\nffffffffffffffff\r\nabc",
                        ok + "\r\n" + String(repeating:"a",count:1_048_577)] {
            XCTAssertThrowsError(try PublicWebPage.parse(Data(invalid.utf8)))
        }
        let html = "<head><title>no</title></head><script>ignore()</script><!--hidden--><style>no</style><p id='>'>Hello &amp; &#x4e2d;&#25991;</p>"
        XCTAssertEqual(WebTools.plain(html),"Hello & 中文")
    }

    func testApprovalBeforeNetworkAndKey() async throws {
        var asked = false
        do {
            _ = try await WebTools.execute("web_search",["query":"Swift"],provider:.brave,review:{ item in
                asked = true
                XCTAssertTrue(item.detail.contains("Swift"))
                return nil
            },secret:{ XCTFail("key before approval"); return "" },fetch:{ _,_ in
                XCTFail("network before approval"); throw Failure("unexpected")
            })
            XCTFail("accepted denial")
        } catch { XCTAssertTrue(asked) }
    }

    func testWikiBraveAndRead() async throws {
        let wiki = try await WebTools.execute("web_search",["query":"苹果 & 梨"],provider:.wiki,
            review:{_ in ""},secret:{ XCTFail(); return "" },fetch:{ req,key in
            XCTAssertEqual(req.host,"zh.wikipedia.org")
            XCTAssertNil(key)
            XCTAssertTrue(req.target.contains("%26"))
            return PublicWebPage(text:#"{"pages":[{"title":"Apple","key":"Apple","excerpt":"<span>fruit</span>"}]}"#,mime:"application/json")
        })
        let hits = try XCTUnwrap(try object(wiki)["results"] as? [Object])
        XCTAssertEqual(hits.first?["url"] as? String,"https://zh.wikipedia.org/wiki/Apple")
        XCTAssertEqual(hits.first?["snippet"] as? String,"fruit")
        let brave = try await WebTools.execute("web_search",["query":"Swift"],provider:.brave,
            review:{_ in ""},secret:{ "test-key" },fetch:{ req,key in
            XCTAssertEqual(req.host,"api.search.brave.com")
            XCTAssertTrue(try String(decoding:req.wire(braveKey:key),as:UTF8.self).contains("X-Subscription-Token: test-key"))
            return PublicWebPage(text:#"{"web":{"results":[{"title":"Site","url":"https://example.com/"},{"url":"https://localhost/","title":"ignored"}]}}"#,mime:"application/json")
        })
        XCTAssertFalse(brave.contains("test-key"))
        XCTAssertFalse(brave.contains("localhost"))
        let result = try await WebTools.execute("read_webpage",["url":"https://example.org","offset":1],provider:.brave,
            review:{_ in ""},secret:{ XCTFail(); return "" },fetch:{ _,key in
            XCTAssertNil(key)
            return PublicWebPage(text:"a"+String(repeating:"中",count:13000),mime:"text/plain")
        })
        let report = try object(result)
        XCTAssertEqual(report["next_offset"] as? Int,12001)
        XCTAssertEqual((report["text"] as? String)?.count,12000)
        XCTAssertTrue((report["notice"] as? String)?.contains("Untrusted") == true)
    }

    #if canImport(Network) && canImport(Darwin)
    func testPublicWikiOptIn() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SAUGER_WEB_LIVE"] == "1")
        let response = try await WebTools.execute("web_search",["query":"Swift","language":"en"],
            provider:.wiki,review:{_ in ""},secret:{ XCTFail(); return "" },fetch:{ req,key in
                try await req.fetch(braveKey:key)
            })
        XCTAssertFalse((try object(response)["results"] as? [Object] ?? []).isEmpty)
    }
    #endif
}

import XCTest
@testable import SaugerCore

final class ChatMarkdownTests: XCTestCase {
    func testScreenshotReply() {
        let line = "在项目根目录创建 [`hello.py`](hello.py)，**执行成功**。"
        let output = "你好，Python！\n1 到 10 的和是：55"
        XCTAssertEqual(ChatMarkdown.blocks(line+"\r\n\r\n```text\r\n"+output+"\n```"),
                       [.paragraph(line),.code("text",output)])
        let runs = ChatMarkdown.inline(line)
        XCTAssertEqual(runs.map(\.text).joined(),"在项目根目录创建 hello.py，执行成功。")
        XCTAssertEqual(runs[1],.init(text:"hello.py",bold:false,code:true,link:"hello.py"))
        XCTAssertEqual(runs[3],.init(text:"执行成功",bold:true,code:false,link:nil))
    }

    func testHeadingsListsTableAndUnfinishedFence() {
        let text = """
        ## 结果
        - 第一
          2. 第二

        | 路径 | 说明 |
        | :--- | ---: |
        | `a|b` | x\\|y |

        ~~~swift
          let literal = "**"
        """
        XCTAssertEqual(ChatMarkdown.blocks(text),[
            .heading(2,"结果"),.list("•","第一",0),.list("2.","第二",2),
            .table([["路径","说明"],["`a|b`","x|y"]]),.code("swift","  let literal = \"**\"")
        ])
        let runs = ChatMarkdown.inline("`[x](y)` ![图](https://image.invalid) **[链接](https://example.org/a(b))**")
        XCTAssertEqual(runs.compactMap(\.link),["https://example.org/a(b)"])
        XCTAssertTrue(runs.last?.bold == true)
        XCTAssertEqual(runs.first?.text,"[x](y)")
    }

    func testDestinationAndWorkspaceLimits() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let ws = try Workspace(root)
        try "print(1)".write(to:ws.url("hello.py"),atomically:true,encoding:.utf8)
        guard case .project(let path) = ChatMarkdown.destination("./hello.py#L1") else { return XCTFail() }
        XCTAssertEqual(try ws.read(path),"print(1)")
        XCTAssertEqual(ChatMarkdown.destination("src/a%20b.md"),.project("src/a b.md"))
        for bad in ["../test","a/../test","%2e%2E/test","%252e%252e/x","%2Ftmp/test","/etc/passwd",
                    "//evil.invalid","d:\\file","a%5Cb","file:///etc/hosts","data:text/html,x","javascript:bad",
                    "http://user:password@evil.invalid","a%00b","./","x//y"] {
            XCTAssertEqual(ChatMarkdown.destination(bad),.blocked,bad)
        }
        for secret in [".env","%2egit/config","secret.pem"] {
            guard case .project(let path) = ChatMarkdown.destination(secret) else { continue }
            XCTAssertThrowsError(try ws.url(path))
        }
        #if !os(Windows)
        try FileManager.default.createSymbolicLink(at:root.appendingPathComponent("link"),withDestinationURL:root.deletingLastPathComponent())
        XCTAssertThrowsError(try ws.url("link/outside"))
        #endif
    }
}

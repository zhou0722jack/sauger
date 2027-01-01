import XCTest
@testable import SaugerCore

final class ChatVisualTests: XCTestCase {
    func testChartsValidateLabelsNumbersAndMermaidPie() throws {
        for type in ["line", "bar", "pie"] {
            let source = #"{"title":"销售","type":"\#(type)","labels":["一","二"],"values":[1,3.5]}"#
            guard case .chart(let chart) = try ChatVisual.Format.chart.parse(source) else { return XCTFail() }
            XCTAssertEqual(chart.type.rawValue, type)
            XCTAssertEqual(chart.values, [1, 3.5])
            XCTAssertEqual(chart.labels, ["一","二"])
        }
        let pie = """
        pie showData title Hours
        "A" : 42
        "B" : 10
        """
        guard case .chart(let chart) = try ChatVisual.Format.mermaid.parse(pie) else { return XCTFail() }
        XCTAssertEqual(chart.type, .pie)
        XCTAssertEqual(chart.title, "Hours")
        XCTAssertEqual(chart.values, [42, 10])
        for bad in [
            #"{"type":"line","labels":["a"],"values":[]}"#,
            #"{"type":"line","labels":["a","a"],"values":[3,5]}"#,
            #"{"type":"bar","labels":["x"],"values":[1e110]}"#,
            #"{"type":"pie","labels":["x"],"values":[0]}"#,
            #"{"type":"pie","labels":["x"],"values":[-1]}"#,
            #"{"type":"js","labels":["x"],"values":[1]}"#
        ] { XCTAssertThrowsError(try ChatVisual.Format.chart.parse(bad)) }
        XCTAssertThrowsError(try ChatVisual.Format.mermaid.parse("pie\n\"A\": nan"))
    }

    func testFlowBranchesDirectionsCycleAndArchitecture() throws {
        let graph = """
        %% comment
        flowchart TD
        A[开始] --> B{通过?}
        B -->|是| C[通过]
        B -->|否| D[退回]
        C --> E
        D --> E
        E[结束]
        """
        guard case .graph(let flow) = try ChatVisual.Format.mermaid.parse(graph) else { return XCTFail() }
        XCTAssertEqual(flow.levels, [[0],[1],[2,3],[4]])
        XCTAssertTrue(flow.nodes[1].decision)
        XCTAssertEqual(flow.edges[1].label, "是")
        XCTAssertEqual(flow.nodes[4].text, "结束")
        XCTAssertFalse(flow.architecture)
        XCTAssertFalse(flow.horizontal)
        guard case .graph(let system) = try ChatVisual.Format.architecture.parse(
            "graph LR; Phone[手机]-->API[服务]-->DB[(存储)]; DB-->API"
        ) else { return XCTFail() }
        XCTAssertTrue(system.architecture)
        XCTAssertTrue(system.horizontal)
        XCTAssertEqual(system.levels.flatMap { $0 }, [0,1,2])
        XCTAssertEqual(system.edges.count, 3)
        XCTAssertThrowsError(try ChatVisual.Format.flowchart.parse("A --> A"))
        XCTAssertThrowsError(try ChatVisual.Format.mermaid.parse("A -->|未结束 B"))
        XCTAssertThrowsError(try ChatVisual.Format.mermaid.parse("flowchart LR\nA --> B\nclick A \"https://invalid\""))
        XCTAssertThrowsError(try ChatVisual.Format.flowchart.parse((0...55).map { "a\($0)" }.joined(separator: "-->")))
        XCTAssertThrowsError(try ChatVisual.Format.mermaid.parse(String(repeating: "a", count: 33000)))
    }

    func testPrototypeKeepsUserTextInertAndRejectsScripts() throws {
        let input = """
        {"title":"首页","items":[
          {"type":"heading","text":"欢迎"},
          {"type":"input","text":"查找"},
          {"type":"image","text":"https://invalid/image.jpg"},
          {"type":"text","text":"<script>alert(1)</script>"},
          {"type":"toggle","text":"仅离线","on":true},
          {"type":"card","text":"内容"},
          {"type":"button","text":"继续"}
        ]}
        """
        guard case .prototype(let screen) = try ChatVisual.Format.prototype.parse(input) else { return XCTFail() }
        XCTAssertEqual(screen.items.count, 7)
        XCTAssertEqual(screen.items[2].text, "https://invalid/image.jpg")
        XCTAssertEqual(screen.items[3].text, "<script>alert(1)</script>")
        XCTAssertEqual(screen.items[4].on, true)
        XCTAssertThrowsError(try ChatVisual.Format.prototype.parse(
            #"{"title":"页面","items":[{"type":"script","text":"fetch()"}]}"#
        ))
        XCTAssertNil(ChatVisual.format("html"))
        XCTAssertNil(ChatVisual.format("svg"))
        XCTAssertNil(ChatVisual.format("swift"))
    }

    func testOnlyClosedVisualFencesPreviewEvenWithCompleteData() throws {
        let inputs = [
            ("mermaid", "A --> B"),
            ("FLOWCHART", "A --> B"),
            ("architecture", "Client --> API"),
            ("chart", #"{"type":"bar","labels":["A"],"values":[1]}"#),
            ("prototype", #"{"title":"Page","items":[{"type":"text","text":"hello"}]}"#)
        ]
        for (tag, body) in inputs {
            let partial = "~~~\(tag)\n\(body)"
            XCTAssertEqual(ChatMarkdown.blocks(partial), [.code("", body)])
            XCTAssertEqual(ChatMarkdown.blocks(partial + "\n~~~~"), [.code(tag, body)])
            XCTAssertNoThrow(try XCTUnwrap(ChatVisual.format(tag)).parse(body))
        }
        let open = "~~~~mermaid\nA --> B"
        for tail in ["~~~", "````", "~~~~ extra"] {
            XCTAssertEqual(ChatMarkdown.blocks(open + "\n" + tail), [.code("", "A --> B\n" + tail)])
        }
        XCTAssertEqual(ChatMarkdown.blocks("```mermaid\r\nA --> B\r\n"), [.code("", "A --> B\n")])
        XCTAssertEqual(ChatMarkdown.blocks("```mermaid\nA --> B\n```\n~~~swift\nlet x = 1"),
                       [.code("mermaid", "A --> B"), .code("swift", "let x = 1")])
    }

    func testMarkdownKeepsSourceAndLinksAlongsidePreviews() throws {
        let blocks = ChatMarkdown.blocks("""
        [源文件](a.swift)

        ~~~MERMAID
        flowchart LR
        A --> B
        ~~~

        ~~~prototype
        {unfinished
        ~~~

        [网页](https://example.org)
        """)
        XCTAssertEqual(blocks.count, 4)
        XCTAssertEqual(blocks[0], .paragraph("[源文件](a.swift)"))
        XCTAssertEqual(blocks[3], .paragraph("[网页](https://example.org)"))
        guard case let .code(format, input) = blocks[1] else { return XCTFail() }
        XCTAssertNoThrow(try XCTUnwrap(ChatVisual.format(format)).parse(input))
        guard case let .code(rawFormat, raw) = blocks[2] else { return XCTFail() }
        XCTAssertThrowsError(try XCTUnwrap(ChatVisual.format(rawFormat)).parse(raw))
        XCTAssertEqual(raw, "{unfinished")
        XCTAssertEqual(ChatMarkdown.destination("a.swift"), .project("a.swift"))
    }
}

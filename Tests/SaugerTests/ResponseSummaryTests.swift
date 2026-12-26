import Foundation
import XCTest
@testable import SaugerCore

final class ResponseSummaryTests: XCTestCase {
    func testStreamingSummarySeparateFromAnswer() throws {
        var stream = EventStream()
        var changes = [Bool]()
        let trace = ResponseSummary { changes.append($0) }
        var answer = ""
        var output = [Object]()
        try ResponseSummary.$current.withValue(trace) {
            for item in [
                #"{"type":"response.output_item.added","item":{"type":"reasoning"}}"#,
                #"{"type":"response.reasoning_summary_text.delta","delta":"检查"}"#,
                #"{"type":"response.reasoning_summary_text.delta","delta":"结果"}"#,
                #"{"type":"response.reasoning_summary_text.done","text":"检查结果"}"#,
                #"{"type":"response.output_item.done","item":{"type":"reasoning","encrypted_content":"sealed"}}"#,
                #"{"type":"response.output_text.delta","delta":"完成"}"#,
                #"{"type":"response.completed","response":{"status":"completed","output":[{"type":"reasoning","encrypted_content":"sealed","summary":[{"type":"summary_text","text":"检查结果"}]},{"type":"message","role":"assistant","content":[{"type":"output_text","text":"完成"}]}]}}"#
            ] {
                _ = try stream.line("data: " + item) { answer += $0 }
                if let result = try stream.line("",delta:{answer += $0}) { output = result }
            }
        }
        XCTAssertEqual(answer,"完成")
        XCTAssertEqual(output.reply,"完成")
        XCTAssertEqual(changes,[true,false])
        XCTAssertEqual(trace.finish(output)?.text,"检查结果")
        XCTAssertEqual(trace.finish([])?.text,"检查结果")
        XCTAssertNil(ResponseSummary.current)
    }

    func testTimingAndPrivateFields() {
        let trace = ResponseSummary()
        trace.consume(["type":"response.output_item.added","item":["type":"reasoning"]],uptime:11)
        trace.consume(["type":"response.output_item.done","item":["type":"reasoning"]],uptime:14)
        XCTAssertNil(trace.finish([["type":"reasoning","encrypted_content":"opaque","content":[["type":"reasoning_text","text":"ignored"]]]]))
        trace.consume(["type":"response.reasoning_summary_text.done","text":"核对项目"])
        XCTAssertEqual(trace.finish([])?.seconds,3)
        let entries = [Entry("exec_command","ok"),Entry("思考摘要","核对项目",thinkingSeconds:3),
                       Entry("exec_command","exit_code=2"),Entry("Sauger","完成")]
        let blocks = TimelineBlock.group(entries)
        XCTAssertEqual(blocks.count,2)
        XCTAssertEqual(blocks.first?.commandCount,2)
        XCTAssertEqual(blocks.first?.failures,1)
        XCTAssertEqual(blocks.last?.first.text,"完成")
    }

    func testOnlyUnsupportedSummaryIsRetried() {
        XCTAssertTrue(UnsupportedSummary.matches(Data(#"{"error":{"param":"reasoning.summary"}}"#.utf8)))
        XCTAssertFalse(UnsupportedSummary.matches(Data(#"{"error":{"param":"model","message":"model not supported"}}"#.utf8)))
        XCTAssertFalse(UnsupportedSummary.matches(Data(#"{"error":{"param":"reasoning.effort"}}"#.utf8)))
        let items: [Object] = [["type":"reasoning","content":[["type":"reasoning_text","text":"private"]]],
                               ["type":"message","content":[["type":"output_text","text":"visible"]]]]
        XCTAssertEqual(items.reply,"visible")
    }

    func testSummaryRequestDoesNotAlterSelectedEffort() throws {
        let model = try Connection("https://demo.invalid",model:"demo",key:"test",options:ModelOptions(effort:.high))
        let req = try model.request(input:[],tools:[],reasoningSummary:true)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with:XCTUnwrap(req.httpBody)) as? Object)
        XCTAssertEqual(fields["reasoning"] as? [String:String],["effort":"high","summary":"auto"])
    }
}

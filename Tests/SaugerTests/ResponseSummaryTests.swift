import Foundation
import XCTest
@testable import SaugerCore

final class ResponseSummaryTests: XCTestCase {
    func testTimingDoesNotIncludeGapsAndUnpairedEventsDoNotInventDuration() {
        let trace = ResponseSummary()
        let added: Object = ["type":"response.output_item.added","item":["type":"reasoning"]]
        let done: Object = ["type":"response.output_item.done","item":["type":"reasoning"]]
        trace.consume(added,uptime:0)
        trace.consume(done,uptime:2)
        trace.consume(added,uptime:32)
        trace.consume(done,uptime:35)
        XCTAssertEqual(trace.finish([])?.seconds,5)
        let orphan = ResponseSummary()
        orphan.consume(added,uptime:3)
        XCTAssertNil(orphan.finish([]))
    }

    func testUsageOnlyAndPrivatePartsAreNeverDisplayed() throws {
        let trace = ResponseSummary()
        let secret: Object = ["type":"reasoning_text","text":"hidden"]
        trace.consume(["type":"response.reasoning_text.delta","delta":"hidden"])
        trace.consume(["type":"response.reasoning_summary_part.done","part":secret])
        let output: [Object] = [
            ["type":"reasoning","encrypted_content":"sealed","summary":[secret],"content":[secret]],
            ["type":"message","content":[secret,["type":"output_text","text":"正文"]]]
        ]
        XCTAssertEqual(output.reply,"正文")
        XCTAssertNil(trace.finish(output))
        for invalid in [0,-1,8,true] as [Any] {
            trace.acceptUsage(["output_tokens":7,"output_tokens_details":["reasoning_tokens":invalid]])
            XCTAssertNil(trace.finish([]))
        }
        trace.consume(["type":"response.completed","response":[
            "usage":["output_tokens":7,"output_tokens_details":["reasoning_tokens":4]] as Object]])
        let result = try XCTUnwrap(trace.finish(output))
        XCTAssertEqual(result.tokens,4)
        XCTAssertEqual(result.text,"")
        XCTAssertNil(result.seconds)
    }

    func testMultipleSummaryPartsAndPartialFinalOutput() {
        let trace = ResponseSummary()
        var previews = [String]()
        trace.preview = { previews.append($0) }
        trace.consume(["type":"response.reasoning_summary_text.delta","delta":"旧"])
        trace.consume(["type":"response.reasoning_summary_part.done","output_index":1,"summary_index":1,
                       "part":["type":"summary_text","text":"末尾"]])
        trace.consume(["type":"response.reasoning_summary_text.done","output_index":1,"text":"中间"])
        let result = trace.finish([["type":"reasoning","summary":[["type":"summary_text","text":"定稿"]]]])
        XCTAssertEqual(previews.first,"旧")
        XCTAssertEqual(result?.text,"定稿\n\n中间\n\n末尾")
        XCTAssertNil(result?.seconds)
    }

    func testCompatibilityProtocolsKeepOnlyPublicSummary() async throws {
        for mode in [ModelProtocol.chat,.anthropic] {
            let trace = ResponseSummary()
            let data = mode == .chat
                ? #"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","reasoning_content":"private","reasoning_summary":"摘要","content":"答案"}}],"usage":{"prompt_tokens":2,"completion_tokens":4,"completion_tokens_details":{"reasoning_tokens":3}}}"#
                : #"{"type":"message","role":"assistant","stop_reason":"end_turn","reasoning_summary":[{"type":"summary_text","text":"摘要"},{"type":"reasoning_text","text":"hidden"}],"content":[{"type":"thinking","thinking":"hidden"},{"type":"redacted_thinking","data":"sealed"},{"type":"text","text":"答案"}]}"#
            var body = ""
            let output = try await ResponseSummary.$current.withValue(trace) {
                try await ProtocolAdapter.decode(Data(data.utf8),protocol:mode,delta:{ body += $0 },usage:{ _,_ in })
            }
            let summary = try XCTUnwrap(trace.finish(output))
            XCTAssertEqual(body,"答案")
            XCTAssertEqual(output.reply,"答案")
            XCTAssertEqual(summary.text,"摘要")
            XCTAssertEqual(summary.tokens,mode == .chat ? 3 : nil)
            XCTAssertNil(summary.seconds)
            let history = try json(output)
            for field in ["private","hidden","sealed","摘要"] { XCTAssertFalse(history.contains(field)) }
        }
    }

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
        let timed = trace.finish([["type":"reasoning","encrypted_content":"opaque","content":[["type":"reasoning_text","text":"ignored"]]]])
        XCTAssertEqual(timed?.seconds,3)
        XCTAssertEqual(timed?.text,"")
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

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import SaugerCore

private actor AttachmentRelay: Transport {
    private var requests = [[Object]]()
    func recorded() -> [[Object]] { requests }

    func send(_ request: URLRequest, delta: @escaping (String) -> Void) async throws -> [Object] {
        let data = try XCTUnwrap(request.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? Object)
        let items = try XCTUnwrap(body["input"] as? [Object])
        requests.append(items)
        if requests.count == 2 {
            return [["type":"function_call","call_id":"now","name":"curr_time","arguments":"{}"]]
        }
        return [["type":"message","role":"assistant","content":[["type":"output_text","text":"result"]]]]
    }
}

final class AttachmentTests: XCTestCase {
    func testRequestAndCheckpoints() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let relay = AttachmentRelay()
        let agent = Agent(connection:try Connection("https://example.org",model:"test",key:"demo"),relay:relay)
        var checkpoints = [[Object]]()
        let tools = LocalTools(workspace:try Workspace(root),shell:Shell(root:root),review:{ _ in nil },emit:{
            if case .checkpoint(let input) = $0 { checkpoints.append(input) }
        })
        let files = [
            try ChatAttachment(name:"测试.swift",data:Data("print(12345)".utf8),kind:.text),
            try ChatAttachment(name:"photo.jpg",data:Data([0xff,0xd8,0xff,0x90]),kind:.image),
            try ChatAttachment(name:"book.pdf",data:Data("%PDF-test".utf8),kind:.pdf,pages:1)
        ]
        let history = try await agent.turn("describe",tools:tools,workers:1,attachments:files)
        XCTAssertEqual(history.reply,"result")
        let inputs = await relay.recorded()
        XCTAssertEqual(inputs.count,3)
        let worker = try json(XCTUnwrap(inputs.first))
        XCTAssertFalse(worker.contains("12345"))
        XCTAssertFalse(worker.contains(".pdf"))
        for request in inputs.dropFirst() {
            let parts = try XCTUnwrap(request.first?["content"] as? [Object])
            XCTAssertTrue(parts.contains { ($0["text"] as? String)?.contains("print(12345)") == true })
            let image = try XCTUnwrap(parts.first { $0["type"] as? String == "input_image" })
            XCTAssertEqual(image["image_url"] as? String,"data:image/jpeg;base64,/9j/kA==")
            let pdf = try XCTUnwrap(parts.first { $0["type"] as? String == "input_file" })
            XCTAssertEqual(pdf["filename"] as? String,"book.pdf")
            XCTAssertEqual(pdf["file_data"] as? String,"data:application/pdf;base64,JVBERi10ZXN0")
        }
        XCTAssertEqual(checkpoints.count,1)
        for saved in checkpoints + [history] {
            let transcript = try json(saved)
            XCTAssertTrue(transcript.contains("photo.jpg"))
            XCTAssertFalse(transcript.contains("12345"))
            XCTAssertFalse(transcript.contains("base64"))
        }
        _ = try await agent.turn("follow up",history:history,tools:tools)
        let followups = await relay.recorded()
        let last = try json(XCTUnwrap(followups.last))
        XCTAssertFalse(last.contains("12345"))
        XCTAssertFalse(last.contains("base64"))
    }

    func testBlockedFilesAndLimits() throws {
        for name in [".env.local","p.key","../x","auth.json","id_rsa","my.PEM","a\nb","root\\file"] {
            XCTAssertThrowsError(try ChatAttachment(name:name,data:Data("abc".utf8),kind:.text))
        }
        for data in [Data(), Data([0]), Data([0xff]), Data(repeating:65,count:256*1024+1),
                     Data("-----BEGIN PRIVATE KEY-----".utf8)] {
            XCTAssertThrowsError(try ChatAttachment(name:"note",data:data,kind:.text))
        }
        XCTAssertThrowsError(try ChatAttachment(name:"p.pdf",data:Data("%PDF-test".utf8),kind:.pdf,pages:21))
        XCTAssertThrowsError(try ChatAttachment(name:"a.jpg",data:Data("fake".utf8),kind:.image))
        let file = try ChatAttachment(name:"a.txt",data:Data([65]),kind:.text)
        XCTAssertThrowsError(try ChatAttachment.validate(Array(repeating:file,count:5)))
        var image = Data([0xff,0xd8,0xff])
        image.append(Data(repeating:0,count:3*1024*1024))
        let large = try ChatAttachment(name:"a.jpg",data:image,kind:.image)
        XCTAssertThrowsError(try ChatAttachment.validate([large,large,large]))
    }
}

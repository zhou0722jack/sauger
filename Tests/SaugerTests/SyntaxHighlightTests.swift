import XCTest
@testable import SaugerCore

final class SyntaxHighlightTests: XCTestCase {
    private func tokens(_ source: String, _ syntax: SourceSyntax, _ kind: SourceSyntax.Kind) throws -> [String] {
        try XCTUnwrap(syntax.highlights(source)).filter { $0.kind == kind }.map {
            (source as NSString).substring(with:$0.range)
        }
    }

    func testDetectionAndRanges() throws {
        XCTAssertEqual(SourceSyntax(path:"工具/HELLO.Swift"),.swift)
        XCTAssertEqual(SourceSyntax(path:"lib/main.mm"),.objc)
        XCTAssertEqual(SourceSyntax(path:"lib/main.cjs"),.js)
        XCTAssertEqual(SourceSyntax(path:"README"),.plain)
        let code = #"let 标题 = "👩🏽‍💻 // \"ok\"" /* 42 */; print(0x2a) // hello"#
        XCTAssertEqual(try tokens(code,.swift,.keyword),["let"])
        XCTAssertEqual(try tokens(code,.swift,.comment),["/* 42 */","// hello"])
        XCTAssertEqual(try tokens(code,.swift,.string),[#""👩🏽‍💻 // \"ok\"""#])
        XCTAssertEqual(try tokens(code,.swift,.symbol),["print"])
        XCTAssertEqual(try tokens(code,.swift,.number),["0x2a"])
    }

    func testMultilineStringsAndComments() throws {
        let python = "def hello():\n    '''one\n# two'''\n    return '# hi' # 注释"
        XCTAssertEqual(try tokens(python,.python,.string),["'''one\n# two'''","'# hi'"])
        XCTAssertEqual(try tokens(python,.python,.comment),["# 注释"])
        XCTAssertEqual(try tokens("<!-- title -->\n<p>👋</p>",.html,.symbol),["p","p"])
        XCTAssertEqual(try tokens("const a = 1; /* unfinished",.js,.comment),["/* unfinished"])
        XCTAssertEqual(try tokens("echo 6 # 42",.shell,.comment),["# 42"])
        XCTAssertNil(SourceSyntax.swift.highlights(String(repeating:"a",count:262_145)))
        XCTAssertNil(SourceSyntax.json.highlights(String(repeating:"1,",count:13_000)))
    }

    func testUnicodePosition() {
        let text = "a\r\nb\n👩🏽‍💻你e\u{301}"
        let end = SourceCursor.position(in:text,offset:text.utf16.count)
        XCTAssertEqual(end.line,3)
        XCTAssertEqual(end.column,4)
        XCTAssertEqual(SourceCursor.position(in:text,offset:3).column,1)
        XCTAssertEqual(SourceCursor.position(in:"",offset:0).column,1)
    }

    func testNewlinesAndIndentation() throws {
        XCTAssertEqual(SourceCursor.newline(in:"  if x:\r\n",offset:7,syntax:.python),"\r\n      ")
        XCTAssertEqual(SourceCursor.newline(in:"  hello\r\n  foo",offset:14,syntax:.swift),"\r\n  ")
        XCTAssertEqual(SourceCursor.newline(in:"",offset:0,syntax:.swift),"\n")
        let code = "👋\r\n  x\r\n第三行" as NSString
        let selected = NSRange(location:0,length:code.range(of:"第三行").location)
        let indent = try XCTUnwrap(SourceCursor.indent(code,selection:selected,removing:false))
        XCTAssertEqual(indent.range,selected)
        XCTAssertEqual(indent.replacement,"    👋\r\n      x\r\n")
        let undo = try XCTUnwrap(SourceCursor.indent(indent.replacement as NSString,
                                                     selection:indent.selection,removing:true))
        XCTAssertEqual(undo.replacement,code.substring(with:selected))
        let point = NSRange(location:1,length:0)
        XCTAssertNil(SourceCursor.indent("abc",selection:point,removing:true))
        XCTAssertEqual(SourceCursor.indent("  abc",selection:point,removing:true)?.selection.location,0)
        XCTAssertEqual(SourceCursor.indent("a\n",selection:NSRange(location:2,length:0),removing:false)?.replacement,"    ")
    }
}

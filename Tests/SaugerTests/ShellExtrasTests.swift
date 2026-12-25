import XCTest
@testable import SaugerCore

final class ShellExtrasTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root.appendingPathComponent("src"),withIntermediateDirectories:true)
        for (key,text) in ["a.txt":"one 1\ntwo 2\nthree 3\n","src/b.txt":"four 4\n","src/c.py":"print(42)\n",".env":"secret\n"] {
            try text.write(to:root.appendingPathComponent(key),atomically:true,encoding:.utf8)
        }
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at:root) }

    private func check(_ cmd:String, _ output:String, _ code:Int32 = 0,file:StaticString = #filePath,line:UInt = #line) async throws {
        let result = try await Shell().start(cmd,cwd:root,wait:5000)
        XCTAssertEqual(result.exitCode,code,result.text,file:file,line:line)
        XCTAssertEqual(result.output,output,file:file,line:line)
    }

    func testGlobsRegexFind() async throws {
        try await check("echo **/*.txt","a.txt src/b.txt\n")
        try await check("echo src/[ab].???","src/b.txt\n")
        try await check("echo src/* 'src/*'","src/b.txt src/c.py src/*\n")
        try await check("find . -type f -name '*.txt' | sort","./a.txt\n./src/b.txt\n")
        try await check("find src -maxdepth 0 -type d","src\n")
        try await check("grep -Ein '^(two|THREE) [23]$' a.txt","2:two 2\n3:three 3\n")
        try await check("grep -F '^one' a.txt","",1)
        try await check("find . -name '.env'","")
    }

    func testSedAwk() async throws {
        try await check("sed -n '2,3p' a.txt","two 2\nthree 3\n")
        try await check("sed '/two/d' a.txt","one 1\nthree 3\n")
        try await check(#"sed -E 's/^([a-z]+) ([0-9])$/\2:\1/' a.txt"#,"1:one\n2:two\n3:three\n")
        try await check("echo xyzxyz | sed 's/xy/A/g'","AzAz\n")
        try await check("awk 'NR > 1 {print NR, $NF}' a.txt","2 2\n3 3\n")
        try await check("awk 'END {print NR}' a.txt","3\n")
        try await check("awk '{sum += $2} END {print sum}' a.txt","6\n")
        try await check("echo apple:12 | awk -F: '$2 > 2 {print $1}'","apple\n")
    }

    func testScripts() async throws {
        try await check(#"for f in **/*.txt; do if [ -f "$f" ]; then echo "$f"; fi; done"#,"a.txt\nsrc/b.txt\n")
        try await check(#"greeting='你好'; echo "$greeting world""#,"你好 world\n")
        try await check("if false; then echo no; else echo yes; fi","yes\n")
        try await check(#"i=0; while [ "$i" -lt 3 ]; do echo $i; i=$((i+1)); done"#,"0\n1\n2\n")
        try await check(#"bash -c 'for f in "$@"; do echo "$f"; done' test 'a b' c"#,"a b\nc\n")
        try await check(#"if [[ file.txt == *.txt ]]; then echo yes; fi"#,"yes\n")
        try await check("bash -c 'set -e; echo before; false; echo no'","before\n",1)
        let program = "#!/bin/sh\nprintf '%s\\n' \"$1\"\nwhile read -r line; do echo \"$line\"; done\n"
        try program.write(to:root.appendingPathComponent("test.sh"),atomically:true,encoding:.utf8)
        try await check("printf 'A\\nB\\n' | sh test.sh start","start\nA\nB\n")
    }

    func testSafety() async throws {
        for cmd in ["find ../", "echo ../*", "sed -i 's/a/b/' a.txt","while true; do true; done",
                    "sh -c 'curl https://pypi.org/'","h=pypi.org; curl \"https://$h/\""] {
            let result = try await Shell().start(cmd,cwd:root,wait:3000)
            XCTAssertEqual(result.exitCode,2,result.text)
        }
        for url in ["http://pypi.org/","https://127.0.0.1/","https://pypi.org:8080/","https://user@pypi.org/","https://pypi.org/?token=example","https://pypi.org.invalid/"] {
            XCTAssertThrowsError(try ShellFetch.request([url]))
        }
        let req = try ShellFetch.request(["-fsS","https://pypi.org/pypi/pip/json"])
        XCTAssertEqual(req.httpMethod,"GET")
        XCTAssertNil(req.value(forHTTPHeaderField:"Authorization"))
    }
}

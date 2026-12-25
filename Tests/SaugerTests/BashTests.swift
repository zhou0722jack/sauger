import XCTest
@testable import SaugerCore

final class BashTests: XCTestCase {
    func testArraysCaseAndHereDocs() async throws {
        let script = #"""
        files=("two words" a.swift)
        files+=(b.m)
        files[3]=other
        i=1
        echo "${#files[@]} ${files[i]} ${files[0]}"
        for f in "${files[@]}"; do
          case "$f" in
            *.m|*.swift) echo "source $f" ;;
            "two words") echo space ;;
            *) echo fallback ;;
          esac
        done
        cat <<EOF > notes
        $i "$(echo text)"
        echo hi > BAD
        EOF
        cat notes
        cat <<'LITERAL'
        $(touch BAD)
        LITERAL
        """#
        try await check(script,"4 a.swift two words\nspace\nsource a.swift\nsource b.m\nfallback\n1 \"text\"\necho hi > BAD\n$(touch BAD)\n")
        try await check("case test in x) touch BAD ;; *) echo ok ;; esac","ok\n")
        try await check("cat <<-TXT\n\tone\n\tTXT\n","one\n")
        for script in ["cat <<EOF\n$(cat .env)\nEOF", "cat <<EOF > ../bad\nabc\nEOF",
                       "case a in a) cat ../secret ;; esac", "a=($(cat .git/config))",
                       "a=(one; touch BAD)", "cat <<EOF\ntouch BAD"] {
            let result = try await Shell().start(script,cwd:root,wait:5000)
            XCTAssertNotEqual(result.exitCode,0,script)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath:root.appendingPathComponent("BAD").path))
    }
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at:root) }

    private func check(_ cmd:String, _ output:String, _ code:Int32 = 0,
                       file:StaticString = #filePath,line:UInt = #line) async throws {
        let result = try await Shell().start(cmd,cwd:root,wait:5000)
        XCTAssertEqual(result.exitCode,code,result.text,file:file,line:line)
        XCTAssertEqual(result.output,output,file:file,line:line)
    }

    func testFunctionScopeAndSource() async throws {
        let script = #"""
        #!/usr/bin/env bash
        set -euo pipefail
        name=outer
        greet() {
          local name="$1"
          shift
          for word; do
            if [[ "$word" == skip ]]; then continue
            elif [[ "$word" == stop ]]; then break
            else echo "$name $word"; fi
          done
          result=done
          return 7
        }
        greet "hi" skip "a b" stop extra || echo "$?"
        echo "$name $result $# $1"
        """#
        try script.write(to:root.appendingPathComponent("build.sh"),atomically:true,encoding:.utf8)
        try await check("bash build.sh hello","hi a b\n7\nouter done 1 hello\n")
        try "function helper { echo \"ok $1\"; }\n".write(to:root.appendingPathComponent("util.sh"),atomically:true,encoding:.utf8)
        try await check("source util.sh; helper test","ok test\n")
        try await check(#"bash -ec 'false; echo bad'"#,"",1)
    }

    func testNestedSubstitutions() async throws {
        try await check(#"n=$(printf 'a\nb\n' | wc -l); echo "answer $(echo "$n")""#,"answer 2\n")
        try await check(#"x=before; y=$(x=after; echo "$x"); echo "$x $y""#,"before after\n")
        try await check(#"f() { printf '%s\n\n' "$1"; }; echo "[$(f ')')]""#,"[)]\n")
        try await check(#"echo '$(echo hi)' "$(echo 'a; touch BAD')""#,"$(echo hi) a; touch BAD\n")
        try await check("echo \u{60}echo hello\u{60}","hello\n")
        try await check(#"set -o pipefail; false | true; echo $?"#,"1\n")
        try await check(#"val=$(false); echo $?"#,"1\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath:root.appendingPathComponent("BAD").path))
    }

    func testExpansionAndErrors() async throws {
        try await check(#"sum=0; for ((i=1; i<=4; i++)); do ((sum+=i)); done; echo $sum"#,"10\n")
        try await check("echo {01..05..2} {b..a} {yes,no}","01 03 05 b a yes no\n")
        try await check(#"for i in $(seq 3 -1 1); do echo "$i"; done"#,"3\n2\n1\n")
        try await check(#"x=3; echo $(( (x+4) * 6 - 5 % 2 + 1 ))"#,"42\n")
        try await check(#"set -u; y=abc; echo "${x:-default} ${#y} ${y:+set}""#,"default 3 set\n")
        try await check(#"if ! false; then echo yes; fi"#,"yes\n")
        try await check(#"set -- abc def; shift; echo "$# $1""#,"1 def\n")
        for code in [#"echo $(cat ../x)"#,"set -u; echo $missing", "echo $((3/0))",
                     "echo $((9223372036854775807+1))", "echo $(echo hi",
                     "f() { f; }; f", "source ../test.sh",
                     "x=$(npm install test)", "echo $(git commit -m no)",
                     "echo $(curl https://pypi.org/)", "echo $(cat .env)", "echo $(touch ../bad)"] {
            let result = try await Shell().start(code,cwd:root,wait:5000)
            XCTAssertNotEqual(result.exitCode,0,code)
        }
    }
}

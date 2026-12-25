package main

import (
	"context"
	"os"
	"strings"
	"testing"
	"time"
)

func TestExecutionBoundaries(t *testing.T) {
	for _, test := range []struct {
		name, lang, source, want string
		code, seconds            int
	}{
		{"exception", "js", "throw Error('broken')", "broken", 1, 10},
		{"invalid", "js", "foo(", "SyntaxError", 1, 10},
		{"module", "js", "import {inc} from './lib.js'; console.log(inc(7))", "8", 0, 10},
		{"assert", "js", "console.assert(false, 'bad value')", "bad value", 1, 10},
		{"stdin", "js", "console.log(stdin.trim(),scriptArgs[1])", "input hello", 0, 10},
		{"timeout", "js", "while(true){}", "time limit", 124, 1},
		{"output", "js", "console.log('A'.repeat(280000))", "output limit", 125, 10},
		{"compiler-error", "c", "int main() { bad syntax; }", "error:", 1, 90},
		{"isolation", "python", "import os\nassert not os.path.exists('/etc/passwd')\nassert 'HOME' not in os.environ\ntry: open('/file','w')\nexcept OSError: print('isolated')\nelse: raise Exception('writable')", "isolated", 0, 60},
		{"failed-test", "unittest", "import unittest\nclass Arithmetic(unittest.TestCase):\n def test_add(self): self.assertEqual(4,5)\n", "FAIL", 1, 90},
		{"repaired", "unittest", "import unittest\nclass Arithmetic(unittest.TestCase):\n def test_add(self): self.assertEqual(4,4)\n", "OK", 0, 90},
	} {
		t.Run(test.name, func(t *testing.T) {
			entry := "test_math.py"
			if test.lang == "js" {
				entry = "test.js"
			}
			if test.lang == "c" {
				entry = "test.c"
			}
			req := Request{Language: test.lang, Entry: entry, Files: map[string]string{entry: test.source, "lib.js": "export function inc(x){return x+1}"}}
			req.Args = []string{"hello"}
			if test.lang == "unittest" {
				req.Args = nil
			}
			req.Stdin = "input\n"
			got := evaluate(context.Background(), os.DirFS(os.Getenv("SAUGER_LANGS")), req, time.Duration(test.seconds)*time.Second)
			if got.Code != test.code || !strings.Contains(got.Output, test.want) {
				t.Fatalf("exit %d: %.500s", got.Code, got.Output)
			}
		})
	}
}

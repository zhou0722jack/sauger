package main

import (
	"context"
	"os"
	"strings"
	"testing"
	"time"
)

func TestCompilerOptions(t *testing.T) {
	for _, option := range []string{"-I/abc", "-I../x", "-I.foo/../x", "@args", "-load", "-DOK\n-o", "-Xclang", "-std=c++17"} {
		if _, err := compilerInvocation(nil, "src/main.c", "c", []string{option}); err == nil {
			t.Fatal(option)
		}
	}
	if os.Getenv("SAUGER_LANGS") == "" {
		t.Skip("No compiler assets")
	}
	req := Request{Language: "c", Entry: "src/main.c", Sources: []string{"lib/math.c"},
		Files: map[string]string{
			"src/main.c":    "#include <stdio.h>\n#include <sum.h>\nint main(void){printf(\"%d\\n\",sum(40));return 0;}",
			"include/sum.h": "int sum(int);",
			"lib/math.c":    "#include <sum.h>\nint sum(int x){return x+OFFSET;}",
		}, CompileFlags: map[string][]string{
			"src/main.c": {"-Iinclude", "-std=c11", "-Wall"},
			"lib/math.c": {"-Iinclude", "-DOFFSET=2", "-O1"},
		},
	}
	got := evaluate(context.Background(), os.DirFS(os.Getenv("SAUGER_LANGS")), req, 150*time.Second)
	if got.Code != 0 || !strings.Contains(got.Output, "42") {
		t.Fatalf("compiler flags failed: %+v", got)
	}
	req.Entry = "lib/math.c"
	req.Sources = nil
	req.ObjectsOnly = true
	req.BuildOnly = true
	got = evaluate(context.Background(), os.DirFS(os.Getenv("SAUGER_LANGS")), req, 150*time.Second)
	if got.Code != 0 {
		t.Fatalf("standalone object build failed: %+v", got)
	}
}

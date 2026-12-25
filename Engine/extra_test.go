package main

import (
	"context"
	"os"
	"strings"
	"testing"
	"time"
)

func TestExtras(t *testing.T) {
	for _, s := range []struct{ lang, entry, code string }{
		{"swift", "main.swift", "print(21 * 2)"},
		{"objc", "main.m", "#include <stdio.h>\n__attribute__((objc_root_class)) @interface Math\n+(int)answer;\n@end\n@implementation Math\n+(int)answer {return 42;}\n@end\nint main(){printf(\"%d\\n\",[Math answer]);return 0;}"},
		{"go", "main.go", "package main\nimport \"fmt\"\nfunc main(){fmt.Println(21*2)}"},
		{"rust", "main.rs", "fn main(){println!(\"{}\",21*2);}"},
	} {
		t.Run(s.lang, func(t *testing.T) {
			got := evaluate(context.Background(), os.DirFS(os.Getenv("SAUGER_LANGS")), Request{Language: s.lang, Entry: s.entry, Files: map[string]string{s.entry: s.code}}, 150*time.Second)
			t.Logf("exit=%d %.900s", got.Code, got.Output)
			if got.Code != 0 || !strings.Contains(got.Output, "42") {
				t.Fail()
			}
		})
	}
}

package main

import (
	"context"
	"os"
	"strings"
	"testing"
	"time"
)

func TestLanguages(t *testing.T) {
	for _, s := range []struct{ lang, src, want string }{
		{"js", "console.log('Hello JS',6*7)", "42"},
		{"python", "from helper import double\nprint('Hello Python',double(int(input())))", "42"},
		{"c", "#include <stdio.h>\nint main(){printf(\"Hello C %d\\n\",6*7);return 0;}", "42"},
		{"cpp", "#include <iostream>\nint main(){std::cout<<\"Hello C++ \"<<6*7<<std::endl;return 0;}", "42"},
	} {
		t.Run(s.lang, func(t *testing.T) {
			req := Request{Language: s.lang, Entry: "main." + s.lang, Stdin: "21\n", Files: map[string]string{"main." + s.lang: s.src, "helper.py": "def double(x): return x*2\n"}}
			got := evaluate(context.Background(), os.DirFS(os.Getenv("SAUGER_LANGS")), req, 180*time.Second)
			t.Log(got)
			if got.Code != 0 || !strings.Contains(got.Output, s.want) {
				t.Fail()
			}
		})
	}
}

func TestMultiFile(t *testing.T) {
	req := Request{Language: "c", Entry: "main.c", Sources: []string{"add.c"}, Files: map[string]string{
		"main.c": "#include <stdio.h>\n#include \"add.h\"\nint main(){int x=0;scanf(\"%d\",&x);printf(\"%d\\n\",add(x,1));}",
		"add.h":  "int add(int,int);",
		"add.c":  "#include \"add.h\"\nint add(int x,int y){return x+y;}",
	}, Stdin: "41\n"}
	got := evaluate(context.Background(), os.DirFS(os.Getenv("SAUGER_LANGS")), req, 90*time.Second)
	if got.Code != 0 || got.Output != "42\n" {
		t.Fatalf("%+v", got)
	}
}

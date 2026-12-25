package main

import (
	"context"
	"os"
	"strings"
	"testing"
	"testing/fstest"
	"time"

	sys "github.com/tetratelabs/wazero/experimental/sys"
)

func TestInteractiveWrites(t *testing.T) {
	for _, test := range []struct{ lang, entry, src string }{
		{"js", "main.js", "import * as std from 'std';let name=readline('Name? ');console.log('Hello '+name);const file=std.open('out.txt','w');file.puts(name);file.close();"},
		{"python", "main.py", "name=input('Name? ')\nprint('Hello '+name)\nwith open('out.txt','w') as f:f.write(name)\nwith open('out.txt','a') as f:f.write('!')\nassert open('out.txt').read()==name+'!'\nwith open('out.txt','r+') as f:f.truncate(len(name))\n"},
		{"c", "main.c", "#include <stdio.h>\nint main(){char name[32];printf(\"Name? \");fflush(stdout);scanf(\"%31s\",name);printf(\"Hello %s\\n\",name);FILE *f=fopen(\"out.txt\",\"w\");if(!f){perror(\"open\");return 2;}fprintf(f,\"%s\",name);fclose(f);return 0;}"},
	} {
		t.Run(test.lang, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(context.Background(), 70*time.Second)
			defer cancel()
			req := Request{Language: test.lang, Entry: test.entry, Interactive: true, Writable: true, console: newConsole(), Files: map[string]string{test.entry: test.src, "out.txt": "before"}}
			done := make(chan Result, 1)
			go func() { done <- evaluate(ctx, os.DirFS(os.Getenv("SAUGER_LANGS")), req, 60*time.Second) }()
			sent := false
			for {
				select {
				case <-ctx.Done():
					t.Fatal("input did not complete")
				case got := <-done:
					if !sent || got.Code != 0 || !strings.Contains(got.Output, "Hello Sauger") || got.Changes["out.txt"] != "Sauger" || len(got.Changes) != 1 || req.Files["out.txt"] != "before" {
						t.Fatalf("got %#v", got)
					}
					t.Log(got)
					return
				case <-time.After(25 * time.Millisecond):
					state := req.console.poll()
					if state.Waiting {
						if sent || !strings.Contains(state.Output, "Name? ") {
							t.Fatalf("unexpected state: %+v", state)
						}
						if !req.console.send("Sauger\n") {
							t.Fatal("input rejected")
						}
						sent = true
					}
				}
			}
		})
	}
}

func TestMultipleInputsAndDirectoryWrite(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 40*time.Second)
	defer cancel()
	program := "from pathlib import Path\nassert input()=='initial'\na=input('one? ')\nb=input('two? ')\nPath('reports').mkdir()\nPath('reports/out.txt').write_text(a+b)\n"
	req := Request{Language: "python", Entry: "demo.py", Files: map[string]string{"demo.py": program}, Stdin: "initial\n", Interactive: true, Writable: true, console: newConsole()}
	c := req.console
	done := make(chan Result, 1)
	go func() { done <- evaluate(ctx, os.DirFS(os.Getenv("SAUGER_LANGS")), req, 30*time.Second) }()
	index := 0
	for {
		select {
		case <-ctx.Done():
			t.Fatal("stdin timed out")
		case result := <-done:
			if result.Code != 0 || result.Changes["reports/out.txt"] != "你好" {
				t.Fatalf("%+v", result)
			}
			return
		case <-time.After(25 * time.Millisecond):
			if s := c.poll(); s.Waiting {
				if index > 1 || !strings.Contains(s.Output, []string{"one? ", "two? "}[index]) {
					t.Fatalf("bad prompt %+v", s)
				}
				if !c.send([]string{"你\n", "好\n"}[index]) {
					t.Fatal("send failed")
				}
				index++
			}
		}
	}
}

func TestFailedExecutionDiscardsChanges(t *testing.T) {
	req := Request{Language: "js", Entry: "example.js", Writable: true, Files: map[string]string{"example.js": "import * as std from 'std';const f=std.open('new.txt','w');f.puts('changed');f.close();throw Error('rollback');"}}
	got := evaluate(context.Background(), os.DirFS(os.Getenv("SAUGER_LANGS")), req, 10*time.Second)
	if got.Code != 1 || !strings.Contains(got.Output, "rollback") || len(got.Changes) != 0 {
		t.Fatalf("%+v", got)
	}
}

func TestInputCancellation(t *testing.T) {
	for _, stop := range []string{"cancel", "timeout", "eof"} {
		t.Run(stop, func(t *testing.T) {
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			req := Request{Language: "js", Entry: "x.js", Files: map[string]string{"x.js": "console.log(readline('ask'))"}, Interactive: true, console: newConsole()}
			done := make(chan Result, 1)
			go func() { done <- evaluate(ctx, os.DirFS(os.Getenv("SAUGER_LANGS")), req, 3*time.Second) }()
			sent := false
			for {
				select {
				case got := <-done:
					want := map[string]int{"cancel": 130, "timeout": 124, "eof": 0}[stop]
					if !sent || got.Code != want {
						t.Fatalf("want=%d got=%+v", want, got)
					}
					return
				case <-time.After(25 * time.Millisecond):
					if !sent && req.console.poll().Waiting {
						sent = true
						if stop == "cancel" {
							cancel()
						} else if stop == "eof" {
							req.console.send("")
						}
					}
				}
			}
		})
	}
}

func TestWriteLimits(t *testing.T) {
	for _, key := range []string{"../file", "project/../../file", "/.git/config", "/sys/include/x.h", "/usr/local/x", "a/.env", "config.key", "auth.json", "a\\b", "a:/c"} {
		if _, ok := writableKey(key); ok {
			t.Error("accepted", key)
		}
	}
	o := newOverlay()
	data := fstest.MapFS{}
	_, err := o.open(data, "missing.txt", sys.O_WRONLY)
	if err != sys.ENOENT {
		t.Fatal(err)
	}
	file, err := o.open(data, "new.txt", sys.O_WRONLY|sys.O_CREAT)
	if err != 0 {
		t.Fatal(err)
	}
	if _, err := file.Pwrite([]byte("!"), 1<<20); err == 0 {
		t.Fatal("oversize write")
	}
	if _, err := file.Write([]byte{0}); err != 0 {
		t.Fatal(err)
	}
	if _, err := o.changes(nil); err == nil {
		t.Fatal("NUL writeback")
	}
}

package main

import (
	"bytes"
	"context"
	sys "github.com/tetratelabs/wazero/experimental/sys"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestLiveSafety(t *testing.T) {
	root := t.TempDir()
	original := filepath.Join(root, "original.txt")
	if err := os.WriteFile(original, []byte("keep"), 0600); err != nil {
		t.Fatal(err)
	}
	alias := filepath.Join(root, "hardlink")
	if err := os.Link(original, alias); err != nil {
		t.Fatal(err)
	}
	v, err := openVolume(root)
	if err != nil {
		t.Fatal(err)
	}
	defer v.close()
	bad := []string{"../outside", "/.git/config", ".env", "folder/../out", "credentials", "auth.json", "id_rsa", "secrets.json", "certificate.pem", "dir\\file", "x:y", "sysroot/file", "sauger-package/file", "original.txt", "hardlink"}
	if os.Symlink(root, filepath.Join(root, "alias")) == nil {
		bad = append(bad, "alias/not-present")
	}
	for _, key := range bad {
		if f, e := v.open(key, sys.O_WRONLY|sys.O_CREAT|sys.O_TRUNC); e == 0 {
			f.Close()
			t.Errorf("allowed write %q", key)
		}
		if f, e := v.open(key, sys.O_RDONLY); e == 0 {
			f.Close()
			t.Errorf("allowed read %q", key)
		}
	}
	if text, _ := os.ReadFile(original); string(text) != "keep" {
		t.Fatal("truncated hardlink")
	}
	if err := v.mkdir("out"); err != 0 {
		t.Fatal(err)
	}
	f, e := v.open("out/data.bin", sys.O_RDWR|sys.O_CREAT)
	if e != 0 {
		t.Fatal(e)
	}
	defer f.Close()
	if _, e = f.Pwrite([]byte("a"), liveMaxFile); e == 0 {
		t.Fatal("file limit")
	}
	if e = f.Truncate(liveMaxFile + 1); e == 0 {
		t.Fatal("truncate limit")
	}
	if _, e = f.Write([]byte{0, 1, 2}); e != 0 {
		t.Fatal(e)
	}
	if data, _ := os.ReadFile(filepath.Join(root, "out/data.bin")); !bytes.Equal(data, []byte{0, 1, 2}) {
		t.Fatalf("got %v", data)
	}
	v.written = liveMaxBytes
	if _, e = f.Write([]byte("a")); e == 0 {
		t.Fatal("aggregate limit")
	}
	if _, e = v.open("out/data.bin", sys.O_RDWR|sys.O_TRUNC); e == 0 {
		t.Fatal("truncate after quota")
	}
	if data, _ := os.ReadFile(filepath.Join(root, "out/data.bin")); len(data) != 3 {
		t.Fatal("data lost")
	}
	if virtualAsset("usr/../secret") {
		t.Fatal("virtual path traversal")
	}
}

func TestLiveProjectDuringExecution(t *testing.T) {
	root := t.TempDir()
	src := `import os, helper
assert '.env' not in os.listdir('.')
os.mkdir('sub')
with open('sub/out.bin','wb') as f: f.write(bytes([0,255,helper.value]))
input('ready')
assert open('value.txt').read()=='updated'
with open('sub/out.bin','ab') as f: f.write(bytes([10]))
assert open('sub/out.bin','rb').read()==bytes([0,255,42,10])
print('live ok')
`
	for key, value := range map[string]string{"main.py": src, "value.txt": "before", ".env": "blocked", "helper.py": "value = 42"} {
		if err := os.WriteFile(filepath.Join(root, key), []byte(value), 0600); err != nil {
			t.Fatal(err)
		}
	}
	req := Request{Language: "python", Entry: "main.py", LiveRoot: root, Files: map[string]string{"main.py": src}, Interactive: true, console: newConsole()}
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	done := make(chan Result, 1)
	go func() { done <- evaluate(ctx, os.DirFS(os.Getenv("SAUGER_LANGS")), req, 55*time.Second) }()
	sent := false
	for {
		select {
		case <-ctx.Done():
			t.Fatal("timeout")
		case result := <-done:
			if !sent || result.Code != 0 || !strings.Contains(result.Output, "live ok") || len(result.Changes) != 0 {
				t.Fatalf("failed: %+v", result)
			}
			return
		case <-time.After(25 * time.Millisecond):
			if !sent && req.console.poll().Waiting {
				if b, e := os.ReadFile(filepath.Join(root, "sub/out.bin")); e != nil || !bytes.Equal(b, []byte{0, 255, 42}) {
					t.Fatalf("output missing before completion: %v %v", e, b)
				}
				if err := os.WriteFile(filepath.Join(root, "value.txt"), []byte("updated"), 0600); err != nil {
					t.Fatal(err)
				}
				sent = req.console.send("continue\n")
			}
		}
	}
}

func TestLiveWriteSurvivesFailure(t *testing.T) {
	root := t.TempDir()
	src := "import * as std from 'std';const f=std.open('result.txt','w');f.puts('real');f.close();throw Error('intentional');"
	if err := os.WriteFile(filepath.Join(root, "main.js"), []byte(src), 0600); err != nil {
		t.Fatal(err)
	}
	req := Request{Language: "js", Entry: "main.js", LiveRoot: root, Files: map[string]string{"main.js": src}}
	result := evaluate(context.Background(), os.DirFS(os.Getenv("SAUGER_LANGS")), req, 20*time.Second)
	text, err := os.ReadFile(filepath.Join(root, "result.txt"))
	if result.Code == 0 || len(result.Changes) != 0 || err != nil || string(text) != "real" {
		t.Fatalf("failed %+v %v", result, err)
	}
}

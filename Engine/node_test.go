package main

import (
	"archive/tar"
	"archive/zip"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"crypto/sha512"
	"encoding/base64"
	"encoding/hex"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestNodeModules(t *testing.T) {
	req := Request{Language: "node", Entry: "src/test.js", Args: []string{"value"}, Files: map[string]string{
		"src/test.js":                   "const add=require('add'); const assert=require('node:assert'); assert.strictEqual(require('./local'),7); assert.strictEqual(add(1,2),3); console.log(process.argv[2], add(20,22), require('fs').readFileSync('text.txt','utf8'))",
		"node_modules/add/lib/main.js":  "module.exports=function(a,b){return a+b}",
		"node_modules/add/package.json": `{"main":"lib/main.js"}`,
		"src/local.js":                  "module.exports=7", "text.txt": "words"}}
	got := evaluate(context.Background(), os.DirFS(os.Getenv("SAUGER_LANGS")), req, 10*time.Second)
	if got.Code != 0 || !strings.Contains(got.Output, "value 42 words") {
		t.Fatalf("%+v", got)
	}
	req.Files["src/test.js"] = "throw Error('package test error')"
	got = evaluate(context.Background(), os.DirFS(os.Getenv("SAUGER_LANGS")), req, 10*time.Second)
	if got.Code == 0 || !strings.Contains(got.Output, "package test error") {
		t.Fatalf("%+v", got)
	}
}

func TestPackageIsolation(t *testing.T) {
	var z bytes.Buffer
	w := zip.NewWriter(&z)
	entry, _ := w.Create("hello.py")
	entry.Write([]byte("hi"))
	hidden, _ := w.Create("skip.pth")
	hidden.Write([]byte("disabled"))
	w.Close()
	hash := sha256.Sum256(z.Bytes())
	got, err := unpackPackage("pip", hex.EncodeToString(hash[:]), z.Bytes())
	if err != nil || got.Files["hello.py"] != "hi" || len(got.Files) != 1 {
		t.Fatalf("%+v %v", got, err)
	}
	if _, err := unpackPackage("pip", "wrong", z.Bytes()); err == nil {
		t.Fatal("bad integrity")
	}
	var b bytes.Buffer
	gz := gzip.NewWriter(&b)
	ar := tar.NewWriter(gz)
	ar.WriteHeader(&tar.Header{Name: "package/../file.js", Mode: 0600, Size: 0})
	ar.Close()
	gz.Close()
	digest := sha512.Sum512(b.Bytes())
	if _, err := unpackPackage("npm", "sha512-"+base64.StdEncoding.EncodeToString(digest[:]), b.Bytes()); err == nil {
		t.Fatal("accepted traversal")
	}
}

// Optional local test with pre-fetched public packages, no network in CI.
func TestPublishedArchives(t *testing.T) {
	root := os.Getenv("SAUGER_TEST_PACKAGES")
	if root == "" {
		t.Skip("requires local package fixtures")
	}
	for _, sample := range []struct {
		kind, language, entry, code, want string
		names                             []string
	}{
		{"npm", "node", "main.js", "const odd=require('is-odd');console.log(require('left-pad')(odd(3)?'odd':'even',5,'0'))", "00odd", []string{"is-number", "left-pad", "is-odd"}},
		{"pip", "python", "main.py", "import six;print(six.__version__)", "1.17.0", []string{"six"}},
	} {
		req := Request{Language: sample.language, Entry: sample.entry, Files: map[string]string{sample.entry: sample.code}}
		for _, name := range sample.names {
			digest, err := os.ReadFile(filepath.Join(root, name+".digest"))
			if err != nil {
				t.Fatal(err)
			}
			archive, err := os.ReadFile(filepath.Join(root, name+".pkg"))
			if err != nil {
				t.Fatal(err)
			}
			contents, err := unpackPackage(sample.kind, string(digest), archive)
			if err != nil {
				t.Fatal(err)
			}
			prefix := ".sauger-lib/"
			if sample.kind == "npm" {
				prefix = "node_modules/" + name + "/"
			}
			for path, data := range contents.Files {
				req.Files[prefix+path] = data
			}
		}
		got := evaluate(context.Background(), os.DirFS(os.Getenv("SAUGER_LANGS")), req, 30*time.Second)
		t.Log(got)
		if got.Code != 0 || !strings.Contains(got.Output, sample.want) {
			t.Fatalf("%+v", got)
		}
	}
}

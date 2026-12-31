package main

import (
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"testing/fstest"
	"time"
)

func copyFileForTest(t *testing.T, src, dst string) {
	t.Helper()
	data, err := os.ReadFile(src)
	if err != nil {
		t.Fatalf("read %s: %v", src, err)
	}
	if err := os.MkdirAll(filepath.Dir(dst), 0755); err != nil {
		t.Fatalf("mkdir %s: %v", filepath.Dir(dst), err)
	}
	if err := os.WriteFile(dst, data, 0644); err != nil {
		t.Fatalf("write %s: %v", dst, err)
	}
}

func compileMinimalGoWasiBinary(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	src := `package main
import "fmt"
func main() { fmt.Println("EXT-FALLBACK-WASI 42") }
`
	if err := os.WriteFile(filepath.Join(dir, "go.mod"), []byte("module testwasi\n\ngo 1.25.0\n"), 0644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "main.go"), []byte(src), 0644); err != nil {
		t.Fatal(err)
	}
	out := filepath.Join(dir, "bin", "go.wasm")
	if err := os.MkdirAll(filepath.Dir(out), 0755); err != nil {
		t.Fatal(err)
	}
	goBin := filepath.Join(runtime.GOROOT(), "bin", "go")
	if _, err := os.Stat(goBin); err != nil {
		goBin = "go"
	}
	cmd := exec.Command(goBin, "build", "-o", out, ".")
	cmd.Dir = dir
	cmd.Env = append(os.Environ(), "GOOS=wasip1", "GOARCH=wasm", "CGO_ENABLED=0")
	if output, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("compile minimal WASI module: %v\n%s", err, string(output))
	}
	return out
}

func TestComponentRuntimeStoreExternalMountAndRealWASIExecution(t *testing.T) {
	var store componentRuntimeStore
	compRoot := t.TempDir()

	quickjsSrc := filepath.Join("assets", "wasmedge_quickjs.wasm")
	if _, err := os.Stat(quickjsSrc); err == nil {
		qjsDir := filepath.Join(compRoot, "official.quickjs-wasi")
		copyFileForTest(t, quickjsSrc, filepath.Join(qjsDir, "bin", "wasmedge_quickjs.wasm"))

		manifest := componentRuntimeManifest{
			Runtimes: []componentRuntimeSpec{
				{
					Language:  "js",
					Directory: qjsDir,
					Wasm:      "bin/wasmedge_quickjs.wasm",
				},
			},
		}
		raw, _ := json.Marshal(manifest)
		if err := store.syncJSON(string(raw)); err != nil {
			t.Fatalf("syncJSON failed: %v", err)
		}

		// Lite mode with empty embedded FS MUST still execute via external QuickJS component.
		root, cleanup, issue := store.resolveRuntimeFS("js", true, true, fstest.MapFS{}, nil)
		if issue != "" || root == nil {
			t.Fatalf("resolveRuntimeFS(js) failed: issue=%q", issue)
		}
		if cleanup != nil {
			defer cleanup()
		}
		got := evaluate(context.Background(), root, Request{
			Language: "js",
			Entry:    "main.js",
			Files:    map[string]string{"main.js": "console.log('EXT-QJS', 6 * 7);"},
		}, 30*time.Second)
		if got.Code != 0 || !strings.Contains(got.Output, "EXT-QJS 42") {
			t.Fatalf("external QuickJS execution failed: %+v", got)
		}

		// `node` command shares the external QuickJS runtime.
		nodeRoot, nodeCleanup, nodeIssue := store.resolveRuntimeFS("node", true, true, fstest.MapFS{}, nil)
		if nodeIssue != "" || nodeRoot == nil {
			t.Fatalf("resolveRuntimeFS(node) failed: issue=%q", nodeIssue)
		}
		if nodeCleanup != nil {
			defer nodeCleanup()
		}
		gotNode := evaluate(context.Background(), nodeRoot, Request{
			Language: "node",
			Entry:    "app.js",
			Files:    map[string]string{"app.js": "const path = require('path'); console.log('EXT-NODE', path.join('a','b'), 21+21);"},
		}, 30*time.Second)
		if gotNode.Code != 0 || !strings.Contains(gotNode.Output, "EXT-NODE a/b 42") {
			t.Fatalf("external Node (QuickJS) execution failed: %+v", gotNode)
		}
	} else {
		// Fallback when assets/wasmedge_quickjs.wasm is absent: compile a tiny WASI module
		// and execute it as an externally mounted `go` runtime.
		wasmPath := compileMinimalGoWasiBinary(t)
		goDir := filepath.Dir(filepath.Dir(wasmPath))
		manifest := componentRuntimeManifest{
			Runtimes: []componentRuntimeSpec{
				{
					Language:  "go",
					Directory: goDir,
					Wasm:      "bin/go.wasm",
				},
			},
		}
		raw, _ := json.Marshal(manifest)
		if err := store.syncJSON(string(raw)); err != nil {
			t.Fatalf("syncJSON fallback failed: %v", err)
		}
		root, _, issue := store.resolveRuntimeFS("go", true, true, fstest.MapFS{}, nil)
		if issue != "" || root == nil {
			t.Fatalf("resolveRuntimeFS(go) fallback failed: issue=%q", issue)
		}
		got := evaluate(context.Background(), root, Request{
			Language: "go",
			Entry:    "main.go",
			Files:    map[string]string{"main.go": "package main\nfunc main(){}\n"},
		}, 30*time.Second)
		if got.Code != 0 || !strings.Contains(got.Output, "EXT-FALLBACK-WASI 42") {
			t.Fatalf("fallback WASI execution failed: %+v", got)
		}
	}

	// If Engine/assets/go.wasm is present, verify real external Go/Yaegi mounting too.
	goWasmSrc := filepath.Join("assets", "go.wasm")
	if _, err := os.Stat(goWasmSrc); err == nil {
		goDir := filepath.Join(compRoot, "official.go-yaegi-wasi")
		copyFileForTest(t, goWasmSrc, filepath.Join(goDir, "bin", "go.wasm"))
		manifest := componentRuntimeManifest{
			Runtimes: []componentRuntimeSpec{
				{
					Language:  "go",
					Directory: goDir,
					Wasm:      "bin/go.wasm",
				},
			},
		}
		raw, _ := json.Marshal(manifest)
		if err := store.syncJSON(string(raw)); err != nil {
			t.Fatalf("syncJSON(go) failed: %v", err)
		}
		root, _, issue := store.resolveRuntimeFS("go", true, true, fstest.MapFS{}, nil)
		if issue != "" || root == nil {
			t.Fatalf("resolveRuntimeFS(go) failed: issue=%q", issue)
		}
		got := evaluate(context.Background(), root, Request{
			Language: "go",
			Entry:    "main.go",
			Files:    map[string]string{"main.go": "package main\nimport \"fmt\"\nfunc main(){ fmt.Println(\"EXT-GO\", 6*7) }\n"},
		}, 60*time.Second)
		if got.Code != 0 || !strings.Contains(got.Output, "EXT-GO 42") {
			t.Fatalf("external Go/Yaegi execution failed: %+v", got)
		}
	}
}

func TestComponentRuntimeStoreRejectsTraversalAndSymlinks(t *testing.T) {
	var store componentRuntimeStore
	root := t.TempDir()

	validDir := filepath.Join(root, "valid-comp")
	if err := os.MkdirAll(filepath.Join(validDir, "bin"), 0755); err != nil {
		t.Fatal(err)
	}
	wasmStub := []byte{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00}
	validWasm := filepath.Join(validDir, "bin", "ok.wasm")
	if err := os.WriteFile(validWasm, wasmStub, 0644); err != nil {
		t.Fatal(err)
	}

	// Establish a good baseline to verify rejected syncs never corrupt prior state.
	goodManifest, _ := json.Marshal(componentRuntimeManifest{
		Runtimes: []componentRuntimeSpec{
			{Language: "js", Directory: validDir, Wasm: "bin/ok.wasm"},
		},
	})
	if err := store.syncJSON(string(goodManifest)); err != nil {
		t.Fatalf("baseline syncJSON failed: %v", err)
	}

	// 1. Relative directory rejected
	relManifest, _ := json.Marshal(componentRuntimeManifest{
		Runtimes: []componentRuntimeSpec{
			{Language: "js", Directory: "relative/dir", Wasm: "bin/ok.wasm"},
		},
	})
	if err := store.syncJSON(string(relManifest)); err == nil {
		t.Fatal("expected relative directory to be rejected")
	}

	// 2. Path traversal in wasm rejected
	outside := filepath.Join(root, "escape.wasm")
	if err := os.WriteFile(outside, wasmStub, 0644); err != nil {
		t.Fatal(err)
	}
	travManifest, _ := json.Marshal(componentRuntimeManifest{
		Runtimes: []componentRuntimeSpec{
			{Language: "js", Directory: validDir, Wasm: "../escape.wasm"},
		},
	})
	if err := store.syncJSON(string(travManifest)); err == nil {
		t.Fatal("expected ../ traversal to be rejected")
	}

	// 3. Symlinked directory rejected
	linkDir := filepath.Join(root, "link-dir")
	if err := os.Symlink(validDir, linkDir); err == nil {
		linkDirManifest, _ := json.Marshal(componentRuntimeManifest{
			Runtimes: []componentRuntimeSpec{
				{Language: "js", Directory: linkDir, Wasm: "bin/ok.wasm"},
			},
		})
		if err := store.syncJSON(string(linkDirManifest)); err == nil {
			t.Fatal("expected symlinked directory to be rejected")
		}
	}

	// 4. Symlinked wasm file inside directory rejected
	linkFile := filepath.Join(validDir, "bin", "sym.wasm")
	if err := os.Symlink(outside, linkFile); err == nil {
		linkFileManifest, _ := json.Marshal(componentRuntimeManifest{
			Runtimes: []componentRuntimeSpec{
				{Language: "js", Directory: validDir, Wasm: "bin/sym.wasm"},
			},
		})
		if err := store.syncJSON(string(linkFileManifest)); err == nil {
			t.Fatal("expected symlinked wasm file to be rejected")
		}
	}

	// 5. Symlinked subdirectory inside directory rejected
	subLink := filepath.Join(validDir, "sublink")
	if err := os.Symlink(filepath.Join(validDir, "bin"), subLink); err == nil {
		subLinkManifest, _ := json.Marshal(componentRuntimeManifest{
			Runtimes: []componentRuntimeSpec{
				{Language: "js", Directory: validDir, Wasm: "sublink/ok.wasm"},
			},
		})
		if err := store.syncJSON(string(subLinkManifest)); err == nil {
			t.Fatal("expected symlinked subdirectory to be rejected")
		}
	}

	// 6. Unsupported language rejected
	badLangManifest, _ := json.Marshal(componentRuntimeManifest{
		Runtimes: []componentRuntimeSpec{
			{Language: "fortran90", Directory: validDir, Wasm: "bin/ok.wasm"},
		},
	})
	if err := store.syncJSON(string(badLangManifest)); err == nil {
		t.Fatal("expected unsupported language to be rejected")
	}

	// Baseline must remain intact after all rejected sync attempts.
	if store.lookupRuntime("js") == nil {
		t.Fatal("rejected sync corrupted previously valid runtime state")
	}

	// 7. TOCTOU protection: swapping a synced file with a symlink after sync must fail on Open/ReadFile.
	mapped := store.lookupRuntime("js")
	if err := os.Remove(validWasm); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, validWasm); err == nil {
		if _, err := mapped.ReadFile("wasmedge_quickjs.wasm"); err == nil {
			t.Fatal("expected TOCTOU symlink swap to fail on ReadFile")
		}
	}
}

func TestComponentRuntimeStorePriorityAndLiteMissingError(t *testing.T) {
	var store componentRuntimeStore

	// Lite mode with no external components must return honest Chinese message for every language.
	for _, tc := range []struct {
		lang string
		want string
	}{
		{"python", "Python"},
		{"unittest", "Python"},
		{"js", "JavaScript"},
		{"node", "Node.js / QuickJS"},
		{"go", "Go"},
		{"c", "C"},
		{"cpp", "C++"},
		{"swift", "Swift"},
		{"rust", "Rust"},
		{"objc", "Objective-C"},
		{"objcpp", "Objective-C++"},
	} {
		root, _, issue := store.resolveRuntimeFS(tc.lang, true, true, fstest.MapFS{}, &packStore{})
		if root != nil {
			t.Fatalf("expected nil root in Lite mode for %s", tc.lang)
		}
		if !strings.Contains(issue, "当前轻量化版本未内置") ||
			!strings.Contains(issue, "设置 → 组件中心") ||
			!strings.Contains(issue, "「"+tc.want+"」") {
			t.Fatalf("unexpected Lite missing message for %s: %q", tc.lang, issue)
		}
	}

	// Non-lite mode falls back to embedded FS seamlessly.
	embeddedFake := fstest.MapFS{
		"assets/go.wasm": {Data: []byte("embedded-go")},
	}
	root, _, issue := store.resolveRuntimeFS("go", true, false, embeddedFake, &packStore{})
	if issue != "" || root == nil {
		t.Fatalf("expected non-lite fallback to embedded FS, got issue=%q", issue)
	}
	data, err := root.Open("go.wasm")
	if err != nil {
		t.Fatalf("embedded go.wasm not readable: %v", err)
	}
	data.Close()

	// External component takes priority over embedded FS even in non-lite mode!
	extDir := t.TempDir()
	if err := os.MkdirAll(filepath.Join(extDir, "bin"), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(extDir, "bin", "go.wasm"), []byte("external-go-override"), 0644); err != nil {
		t.Fatal(err)
	}
	raw, _ := json.Marshal(componentRuntimeManifest{
		Runtimes: []componentRuntimeSpec{{Language: "go", Directory: extDir, Wasm: "bin/go.wasm"}},
	})
	if err := store.syncJSON(string(raw)); err != nil {
		t.Fatal(err)
	}
	extRoot, _, extIssue := store.resolveRuntimeFS("go", true, false, embeddedFake, &packStore{})
	if extIssue != "" || extRoot == nil {
		t.Fatalf("external override failed: %q", extIssue)
	}
	extBytes, err := extRoot.(*mappedAssetFS).ReadFile("go.wasm")
	if err != nil || string(extBytes) != "external-go-override" {
		t.Fatalf("expected external override bytes, got %q err=%v", string(extBytes), err)
	}

	// Clearing via empty manifest restores Lite missing-component error.
	if err := store.syncJSON(`{"runtimes":[],"frontend_dir":""}`); err != nil {
		t.Fatal(err)
	}
	if clearedRoot, _, clearedIssue := store.resolveRuntimeFS("go", true, true, fstest.MapFS{}, nil); clearedRoot != nil || !strings.Contains(clearedIssue, "设置 → 组件中心") {
		t.Fatalf("expected Lite missing error after clear, got root=%v issue=%q", clearedRoot, clearedIssue)
	}
}

func TestFrontendExternalAssetsAndLiteFallback(t *testing.T) {
	var store componentRuntimeStore

	// 1. Lite mode with empty embedded libs and no external component -> clear Chinese prompt
	if _, err := store.resolveFrontendCompiler(true, fstest.MapFS{}); err == nil ||
		!strings.Contains(err.Error(), "设置 → 组件中心") ||
		!strings.Contains(err.Error(), "Vue/React") {
		t.Fatalf("expected Lite missing compiler error, got: %v", err)
	}
	liteOut := store.resolveFrontendBuild(true, fstest.MapFS{}, frontendInput{
		Entries: []string{"/src/main.tsx"},
		Files: map[string]string{
			"src/main.tsx": "import {createRoot} from 'react-dom/client'; createRoot(document.getElementById('root')).render(<div />);",
		},
	})
	if liteOut.Code != "" || !strings.Contains(liteOut.Problem, "设置 → 组件中心") || !strings.Contains(liteOut.Problem, "Vue/React") {
		t.Fatalf("expected Lite missing frontend build problem, got: %+v", liteOut)
	}

	// 2. Reject symlink or oversized (> 8 MiB) frontend asset
	badDir := filepath.Join(t.TempDir(), "bad-frontend")
	if err := os.MkdirAll(badDir, 0755); err != nil {
		t.Fatal(err)
	}
	for _, leaf := range requiredFrontendAssetNames {
		if err := os.WriteFile(filepath.Join(badDir, leaf), []byte("export default {};"), 0644); err != nil {
			t.Fatal(err)
		}
	}
	// Oversized compiler.js (> 8 MiB)
	if err := os.WriteFile(filepath.Join(badDir, "compiler.js"), make([]byte, (8<<20)+1), 0644); err != nil {
		t.Fatal(err)
	}
	rawBad, _ := json.Marshal(componentRuntimeManifest{FrontendDir: badDir})
	if err := store.syncJSON(string(rawBad)); err == nil {
		t.Fatal("expected oversized (> 8 MiB) frontend asset to be rejected")
	}

	// Symlinked vue.js
	if err := os.WriteFile(filepath.Join(badDir, "compiler.js"), []byte("export default {};"), 0644); err != nil {
		t.Fatal(err)
	}
	realVue := filepath.Join(t.TempDir(), "real-vue.js")
	if err := os.WriteFile(realVue, []byte("export const createApp = () => {};"), 0644); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(filepath.Join(badDir, "vue.js")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(realVue, filepath.Join(badDir, "vue.js")); err == nil {
		if err := store.syncJSON(string(rawBad)); err == nil {
			t.Fatal("expected symlinked frontend asset to be rejected")
		}
	}

	// 3. Valid external frontend_dir restores full Vue/React preview in Lite mode
	extFrontDir := filepath.Join(t.TempDir(), "frontend")
	if err := os.MkdirAll(extFrontDir, 0755); err != nil {
		t.Fatal(err)
	}
	realAssetsPresent := true
	for _, leaf := range requiredFrontendAssetNames {
		src := filepath.Join("assets", "frontend", leaf)
		if _, err := os.Stat(src); err != nil {
			realAssetsPresent = false
			break
		}
		copyFileForTest(t, src, filepath.Join(extFrontDir, leaf))
	}
	if !realAssetsPresent {
		// Minimal valid ES module stubs when Engine/assets/frontend has not been fetched.
		for _, leaf := range requiredFrontendAssetNames {
			content := "export const createRoot = () => ({ render() {} }); export const createApp = () => ({ mount() {} }); export const jsx = () => ({}); export const jsxs = () => ({}); export const Fragment = Symbol(); export default {};"
			if err := os.WriteFile(filepath.Join(extFrontDir, leaf), []byte(content), 0644); err != nil {
				t.Fatal(err)
			}
		}
	}
	rawGood, _ := json.Marshal(componentRuntimeManifest{FrontendDir: extFrontDir})
	if err := store.syncJSON(string(rawGood)); err != nil {
		t.Fatalf("syncJSON valid frontend_dir failed: %v", err)
	}

	compilerBody, err := store.resolveFrontendCompiler(true, fstest.MapFS{})
	if err != nil || len(compilerBody) == 0 {
		t.Fatalf("resolveFrontendCompiler from external dir failed: err=%v len=%d", err, len(compilerBody))
	}
	okOut := store.resolveFrontendBuild(true, fstest.MapFS{}, frontendInput{
		Entries: []string{"/src/main.tsx"},
		Files: map[string]string{
			"src/main.tsx": "import {createRoot} from 'react-dom/client'; import App from '@/App'; createRoot(document.getElementById('root')).render(<App />);",
			"src/App.tsx":  "export default function App(){ return <button>ExternalPreviewOK</button>; }",
		},
	})
	if okOut.Problem != "" || !strings.Contains(okOut.Code, "ExternalPreviewOK") {
		t.Fatalf("external frontend build failed in Lite mode: %+v", okOut)
	}
}

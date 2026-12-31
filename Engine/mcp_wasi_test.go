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
)

const testMCPServerSource = `package main

import (
	"bufio"
	"encoding/json"
	"os"
	"strings"
	"time"
)

type rpcReq struct {
	JSONRPC string          ` + "`json:\"jsonrpc\"`" + `
	ID      json.RawMessage ` + "`json:\"id\"`" + `
	Method  string          ` + "`json:\"method\"`" + `
	Params  json.RawMessage ` + "`json:\"params\"`" + `
}

func main() {
	reader := bufio.NewReader(os.Stdin)
	line, err := reader.ReadBytes('\n')
	if err != nil && len(line) == 0 {
		os.Exit(2)
	}
	var req rpcReq
	if err := json.Unmarshal(line, &req); err != nil {
		os.Exit(3)
	}
	writeResult := func(result any) {
		resp := map[string]any{
			"jsonrpc": "2.0",
			"id":      1,
			"result":  result,
		}
		b, _ := json.Marshal(resp)
		os.Stdout.Write(append(b, '\n'))
	}
	switch req.Method {
	case "tools/list":
		writeResult(map[string]any{
			"tools": []map[string]any{
				{
					"name":        "read_snapshot",
					"description": "Read a file from the mounted snapshot",
					"inputSchema": map[string]any{"type": "object"},
				},
				{
					"name":        "try_write",
					"description": "Attempt to write a file to test read-only enforcement",
					"inputSchema": map[string]any{"type": "object"},
				},
				{
					"name":        "hang",
					"description": "Sleep to test timeout cancellation",
					"inputSchema": map[string]any{"type": "object"},
				},
			},
		})
	case "tools/call":
		var params struct {
			Name      string         ` + "`json:\"name\"`" + `
			Arguments map[string]any ` + "`json:\"arguments\"`" + `
		}
		_ = json.Unmarshal(req.Params, &params)
		switch params.Name {
		case "read_snapshot":
			target, _ := params.Arguments["path"].(string)
			data, rerr := os.ReadFile("/" + strings.TrimPrefix(target, "/"))
			if rerr != nil {
				writeResult(map[string]any{"isError": true, "error": rerr.Error()})
				return
			}
			cwd, _ := os.Getwd()
			writeResult(map[string]any{
				"content": []map[string]any{
					{"type": "text", "text": string(data)},
				},
				"cwd":  cwd,
				"args": os.Args,
			})
		case "try_write":
			werr := os.WriteFile("/escape.txt", []byte("blocked"), 0644)
			writeResult(map[string]any{
				"write_blocked": werr != nil,
				"write_error":   func() string { if werr != nil { return werr.Error() }; return "" }(),
			})
		case "hang":
			time.Sleep(15 * time.Second)
			writeResult(map[string]any{"done": true})
		default:
			writeResult(map[string]any{"isError": true, "error": "unknown tool"})
		}
	case "resources/list":
		writeResult(map[string]any{
			"resources": []map[string]any{
				{"uri": "mem://greeting", "name": "Greeting"},
			},
		})
	case "resources/read":
		writeResult(map[string]any{
			"contents": []map[string]any{
				{"uri": "mem://greeting", "text": "hello from wasi mcp"},
			},
		})
	default:
		resp := map[string]any{
			"jsonrpc": "2.0",
			"id":      1,
			"error":   map[string]any{"code": -32601, "message": "method not found"},
		}
		b, _ := json.Marshal(resp)
		os.Stdout.Write(append(b, '\n'))
	}
}
`

func compileTestWasiMCP(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	src := filepath.Join(dir, "main.go")
	if err := os.WriteFile(src, []byte(testMCPServerSource), 0644); err != nil {
		t.Fatal(err)
	}
	goMod := "module testmcp\n\ngo 1.25.0\n"
	if err := os.WriteFile(filepath.Join(dir, "go.mod"), []byte(goMod), 0644); err != nil {
		t.Fatal(err)
	}
	outWasm := filepath.Join(dir, "test-mcp.wasm")
	goBin := filepath.Join(runtime.GOROOT(), "bin", "go")
	if _, err := os.Stat(goBin); err != nil {
		goBin = "go"
	}
	cmd := exec.Command(goBin, "build", "-o", outWasm, ".")
	cmd.Dir = dir
	cmd.Env = append(os.Environ(), "GOOS=wasip1", "GOARCH=wasm")
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("failed to compile test WASI MCP module: %v\n%s", err, string(out))
	}
	return outWasm
}

func TestMCPWASIListCallReadOnlyAndTimeout(t *testing.T) {
	wasmPath := compileTestWasiMCP(t)

	// 1. tools/list
	listResp := executeMCPWASI(context.Background(), MCPWASIRequest{
		WasmPath:   wasmPath,
		Method:     "tools/list",
		ParamsJSON: "{}",
		TimeoutMS:  10_000,
		MemoryMB:   128,
		Writable:   false,
	})
	if !listResp.OK {
		t.Fatalf("tools/list failed: %s", listResp.Error)
	}
	var listObj map[string]any
	if err := json.Unmarshal([]byte(listResp.ResultJSON), &listObj); err != nil {
		t.Fatalf("invalid tools/list result JSON: %v", err)
	}
	tools, ok := listObj["tools"].([]any)
	if !ok || len(tools) != 3 {
		t.Fatalf("expected 3 tools, got: %s", listResp.ResultJSON)
	}

	// 2. tools/call reading mounted in-memory snapshot; verify host path is NEVER exposed
	callResp := executeMCPWASI(context.Background(), MCPWASIRequest{
		WasmPath:   wasmPath,
		Method:     "tools/call",
		ParamsJSON: `{"name":"read_snapshot","arguments":{"path":"notes/hello.txt"}}`,
		Files: map[string]string{
			"notes/hello.txt": "safe-wasi-snapshot-data",
		},
		TimeoutMS: 10_000,
		MemoryMB:  128,
		Writable:  false,
	})
	if !callResp.OK {
		t.Fatalf("tools/call read_snapshot failed: %s", callResp.Error)
	}
	if !strings.Contains(callResp.ResultJSON, "safe-wasi-snapshot-data") {
		t.Fatalf("expected snapshot content, got: %s", callResp.ResultJSON)
	}
	if strings.Contains(callResp.ResultJSON, filepath.Dir(wasmPath)) || strings.Contains(callResp.ResultJSON, "test-mcp.wasm") {
		t.Fatalf("host path leaked into WASI guest: %s", callResp.ResultJSON)
	}

	// 3. Read-only protection: writable=false MUST reject writes with EROFS
	writeResp := executeMCPWASI(context.Background(), MCPWASIRequest{
		WasmPath:   wasmPath,
		Method:     "tools/call",
		ParamsJSON: `{"name":"try_write","arguments":{}}`,
		Files:      map[string]string{"readme.txt": "hi"},
		TimeoutMS:  10_000,
		MemoryMB:   128,
		Writable:   false,
	})
	if !writeResp.OK {
		t.Fatalf("tools/call try_write failed unexpectedly: %s", writeResp.Error)
	}
	var writeObj map[string]any
	if err := json.Unmarshal([]byte(writeResp.ResultJSON), &writeObj); err != nil {
		t.Fatalf("invalid try_write result JSON: %v", err)
	}
	if blocked, _ := writeObj["write_blocked"].(bool); !blocked {
		t.Fatalf("expected read-only mount to block file write, got: %s", writeResp.ResultJSON)
	}
	if len(writeResp.Changes) != 0 {
		t.Fatalf("expected zero overlay changes when writable=false")
	}

	// 4. Timeout cancellation
	timeoutResp := executeMCPWASI(context.Background(), MCPWASIRequest{
		WasmPath:   wasmPath,
		Method:     "tools/call",
		ParamsJSON: `{"name":"hang","arguments":{}}`,
		TimeoutMS:  250,
		MemoryMB:   128,
		Writable:   false,
	})
	if timeoutResp.OK {
		t.Fatalf("expected timeout failure, got OK: %s", timeoutResp.ResultJSON)
	}
	if !strings.Contains(strings.ToLower(timeoutResp.Error), "timed out") {
		t.Fatalf("expected timeout error message, got: %s", timeoutResp.Error)
	}
}

func TestMCPWASIValidationRejectsInvalidInputs(t *testing.T) {
	dir := t.TempDir()

	// Invalid magic bytes
	badWasm := filepath.Join(dir, "bad.wasm")
	if err := os.WriteFile(badWasm, []byte("not-a-wasm-binary"), 0644); err != nil {
		t.Fatal(err)
	}
	resp := executeMCPWASI(context.Background(), MCPWASIRequest{
		WasmPath: badWasm,
		Method:   "tools/list",
	})
	if resp.OK || !strings.Contains(resp.Error, "magic") {
		t.Fatalf("expected magic header error, got: %+v", resp)
	}

	// Missing file
	missingResp := executeMCPWASI(context.Background(), MCPWASIRequest{
		WasmPath: filepath.Join(dir, "missing.wasm"),
		Method:   "tools/list",
	})
	if missingResp.OK {
		t.Fatalf("expected missing file error")
	}

	// Symlink rejected
	validStub := filepath.Join(dir, "stub.wasm")
	if err := os.WriteFile(validStub, []byte{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00}, 0644); err != nil {
		t.Fatal(err)
	}
	linkPath := filepath.Join(dir, "link.wasm")
	if err := os.Symlink(validStub, linkPath); err == nil {
		linkResp := executeMCPWASI(context.Background(), MCPWASIRequest{
			WasmPath: linkPath,
			Method:   "tools/list",
		})
		if linkResp.OK || !strings.Contains(strings.ToLower(linkResp.Error), "symlink") {
			t.Fatalf("expected symlink rejection, got: %+v", linkResp)
		}
	}

	// Unsupported method
	badMethod := executeMCPWASI(context.Background(), MCPWASIRequest{
		WasmPath: validStub,
		Method:   "system/exec",
	})
	if badMethod.OK || !strings.Contains(badMethod.Error, "unsupported MCP method") {
		t.Fatalf("expected unsupported method rejection, got: %+v", badMethod)
	}

	// Traversal path in Files
	badFiles := executeMCPWASI(context.Background(), MCPWASIRequest{
		WasmPath: validStub,
		Method:   "tools/list",
		Files:    map[string]string{"../secret.txt": "nope"},
	})
	if badFiles.OK || !strings.Contains(badFiles.Error, "invalid snapshot path") {
		t.Fatalf("expected invalid snapshot path rejection, got: %+v", badFiles)
	}
}

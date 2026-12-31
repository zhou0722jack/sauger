package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"runtime"
	"runtime/debug"
	"strings"
	"testing/fstest"
	"time"

	"github.com/tetratelabs/wazero"
	sys "github.com/tetratelabs/wazero/experimental/sys"
	"github.com/tetratelabs/wazero/experimental/sysfs"
	wsys "github.com/tetratelabs/wazero/sys"
)

const (
	mcpMaxWasmBytes      = 64 << 20 // 64 MiB
	mcpMaxParamsBytes    = 32 << 10 // 32 KiB
	mcpMaxStdoutBytes    = 256 << 10
	mcpMaxStderrBytes    = 16 << 10
	mcpMaxFilesCount     = 1000
	mcpMaxFilesBytes     = 8 << 20
	mcpMinTimeoutMS      = 100
	mcpDefaultTimeoutMS  = 30_000
	mcpMaxTimeoutMS      = 120_000
	mcpMinMemoryMB       = 16
	mcpDefaultMemoryMB   = 128
	mcpMaxMemoryMB       = 512
)

var mcpWasmMagic = []byte{0x00, 0x61, 0x73, 0x6D}

var mcpAllowedMethods = map[string]bool{
	"initialize":                true,
	"tools/list":                true,
	"tools/call":                true,
	"resources/list":            true,
	"resources/templates/list":  true,
	"resources/read":            true,
}

// MCPWASIRequest matches the JSON payload accepted by sg_mcp_wasi_call.
type MCPWASIRequest struct {
	WasmPath   string            `json:"wasm_path"`
	Method     string            `json:"method"`
	ParamsJSON string            `json:"params_json"`
	Files      map[string]string `json:"files,omitempty"`
	TimeoutMS  int               `json:"timeout_ms"`
	MemoryMB   int               `json:"memory_mb"`
	Writable   bool              `json:"writable"`
}

// MCPWASIResponse is the structured JSON returned by sg_mcp_wasi_call.
type MCPWASIResponse struct {
	OK         bool              `json:"ok"`
	ResultJSON string            `json:"result_json,omitempty"`
	Error      string            `json:"error,omitempty"`
	ErrorCode  int               `json:"error_code,omitempty"`
	Changes    map[string]string `json:"changes,omitempty"`
}

type boundedBuffer struct {
	buf       bytes.Buffer
	limit     int
	truncated bool
	onLimit   context.CancelFunc
}

func (b *boundedBuffer) Write(p []byte) (int, error) {
	n := len(p)
	remaining := b.limit - b.buf.Len()
	if remaining <= 0 {
		b.truncated = true
		if b.onLimit != nil {
			b.onLimit()
		}
		return n, nil
	}
	if len(p) > remaining {
		p = p[:remaining]
		b.truncated = true
		if b.onLimit != nil {
			b.onLimit()
		}
	}
	_, err := b.buf.Write(p)
	return n, err
}

func loadValidatedWasmBinary(wasmPath string) ([]byte, error) {
	if strings.TrimSpace(wasmPath) == "" || strings.ContainsRune(wasmPath, 0) {
		return nil, errors.New("invalid wasm_path")
	}
	info, err := os.Lstat(wasmPath)
	if err != nil {
		return nil, fmt.Errorf("wasm file unavailable: %w", err)
	}
	if info.Mode()&os.ModeSymlink != 0 || !info.Mode().IsRegular() {
		return nil, errors.New("wasm_path must be a regular file (symlinks are rejected)")
	}
	if info.Size() <= 4 || info.Size() > mcpMaxWasmBytes {
		return nil, fmt.Errorf("wasm file size out of range (1..%d bytes)", mcpMaxWasmBytes)
	}
	f, err := os.Open(wasmPath)
	if err != nil {
		return nil, fmt.Errorf("failed to open wasm file: %w", err)
	}
	defer f.Close()
	stat, err := f.Stat()
	if err != nil || !stat.Mode().IsRegular() || stat.Size() > mcpMaxWasmBytes {
		return nil, errors.New("wasm file changed or exceeds size limit")
	}
	data, err := io.ReadAll(io.LimitReader(f, mcpMaxWasmBytes+1))
	if err != nil {
		return nil, fmt.Errorf("failed to read wasm file: %w", err)
	}
	if len(data) > mcpMaxWasmBytes || len(data) < 4 || !bytes.Equal(data[:4], mcpWasmMagic) {
		return nil, errors.New("invalid WebAssembly magic header (expected \\0asm)")
	}
	return data, nil
}

func buildMCPMemoryFS(snapshot map[string]string) (fstest.MapFS, error) {
	data := fstest.MapFS{}
	if len(snapshot) > mcpMaxFilesCount {
		return nil, fmt.Errorf("snapshot exceeds %d file limit", mcpMaxFilesCount)
	}
	totalBytes := 0
	for name, content := range snapshot {
		if !fs.ValidPath(name) || name == "." || strings.ContainsAny(name, "\\\x00") {
			return nil, fmt.Errorf("invalid snapshot path: %s", name)
		}
		totalBytes += len(content)
		if totalBytes > mcpMaxFilesBytes {
			return nil, fmt.Errorf("snapshot exceeds %d byte limit", mcpMaxFilesBytes)
		}
		data[name] = &fstest.MapFile{
			Data: []byte(content),
			Mode: 0444,
		}
	}
	return data, nil
}

func buildJSONRPCRequestLine(method string, paramsJSON string) ([]byte, error) {
	if !mcpAllowedMethods[method] {
		return nil, fmt.Errorf("unsupported MCP method: %s", method)
	}
	trimmed := strings.TrimSpace(paramsJSON)
	if trimmed == "" {
		trimmed = "{}"
	}
	if len(trimmed) > mcpMaxParamsBytes {
		return nil, errors.New("params_json exceeds 32 KiB limit")
	}
	var parsed map[string]any
	if err := json.Unmarshal([]byte(trimmed), &parsed); err != nil || parsed == nil {
		return nil, errors.New("params_json must be a valid JSON object")
	}
	envelope := map[string]any{
		"jsonrpc": "2.0",
		"id":      1,
		"method":  method,
		"params":  parsed,
	}
	line, err := json.Marshal(envelope)
	if err != nil {
		return nil, err
	}
	return append(line, '\n'), nil
}

func parseJSONRPCStdout(raw []byte) (resultJSON string, errCode int, errMsg string, ok bool) {
	scanner := bufio.NewScanner(bytes.NewReader(raw))
	scanner.Buffer(make([]byte, 0, 4096), mcpMaxStdoutBytes+64)
	for scanner.Scan() {
		line := bytes.TrimSpace(scanner.Bytes())
		if len(line) == 0 || line[0] != '{' {
			continue
		}
		var msg struct {
			JSONRPC string          `json:"jsonrpc"`
			ID      json.RawMessage `json:"id"`
			Method  string          `json:"method"`
			Result  json.RawMessage `json:"result"`
			Error   *struct {
				Code    int    `json:"code"`
				Message string `json:"message"`
			} `json:"error"`
		}
		if err := json.Unmarshal(line, &msg); err != nil {
			continue
		}
		if msg.JSONRPC != "2.0" || msg.Method != "" {
			continue
		}
		idStr := strings.TrimSpace(string(msg.ID))
		if idStr != "1" && idStr != `"1"` {
			continue
		}
		if msg.Error != nil {
			m := strings.TrimSpace(msg.Error.Message)
			if m == "" {
				m = fmt.Sprintf("MCP JSON-RPC error %d", msg.Error.Code)
			}
			return "", msg.Error.Code, m, false
		}
		resTrimmed := bytes.TrimSpace(msg.Result)
		if len(resTrimmed) == 0 || string(resTrimmed) == "null" {
			return "", -32603, "MCP response missing result object", false
		}
		var obj map[string]any
		if err := json.Unmarshal(resTrimmed, &obj); err != nil || obj == nil {
			return "", -32603, "MCP response result must be a JSON object", false
		}
		return string(resTrimmed), 0, "", true
	}
	return "", -32603, "MCP WASI module did not return a valid JSON-RPC 2.0 response", false
}

func evaluateMCPWASI(parent context.Context, requestJSON string) (resp MCPWASIResponse) {
	var req MCPWASIRequest
	if err := json.Unmarshal([]byte(requestJSON), &req); err != nil {
		return MCPWASIResponse{OK: false, Error: "invalid MCP WASI request JSON"}
	}
	return executeMCPWASI(parent, req)
}

func executeMCPWASI(parent context.Context, req MCPWASIRequest) (resp MCPWASIResponse) {
	rpcLine, err := buildJSONRPCRequestLine(req.Method, req.ParamsJSON)
	if err != nil {
		return MCPWASIResponse{OK: false, Error: err.Error()}
	}
	binary, err := loadValidatedWasmBinary(req.WasmPath)
	if err != nil {
		return MCPWASIResponse{OK: false, Error: err.Error()}
	}
	memFS, err := buildMCPMemoryFS(req.Files)
	if err != nil {
		return MCPWASIResponse{OK: false, Error: err.Error()}
	}

	timeoutMS := req.TimeoutMS
	if timeoutMS <= 0 {
		timeoutMS = mcpDefaultTimeoutMS
	}
	if timeoutMS < mcpMinTimeoutMS {
		timeoutMS = mcpMinTimeoutMS
	}
	if timeoutMS > mcpMaxTimeoutMS {
		timeoutMS = mcpMaxTimeoutMS
	}

	memoryMB := req.MemoryMB
	if memoryMB <= 0 {
		memoryMB = mcpDefaultMemoryMB
	}
	if memoryMB < mcpMinMemoryMB {
		memoryMB = mcpMinMemoryMB
	}
	if memoryMB > mcpMaxMemoryMB {
		memoryMB = mcpMaxMemoryMB
	}
	memoryPages := uint32(memoryMB) * 16 // 64 KiB per WebAssembly page

	select {
	case slot <- struct{}{}:
		defer func() { debug.FreeOSMemory(); <-slot }()
	case <-parent.Done():
		return MCPWASIResponse{OK: false, Error: "cancelled"}
	}

	debug.SetMemoryLimit(950 << 20)
	runtime.GOMAXPROCS(2)
	defer func() {
		if r := recover(); r != nil {
			resp = MCPWASIResponse{OK: false, Error: fmt.Sprintf("MCP WASI runtime panic: %v", r)}
		}
	}()

	ctx, cancel := context.WithTimeout(parent, time.Duration(timeoutMS)*time.Millisecond)
	defer cancel()

	stdout := &boundedBuffer{limit: mcpMaxStdoutBytes, onLimit: cancel}
	stderr := &boundedBuffer{limit: mcpMaxStderrBytes}

	var writes *overlay
	if req.Writable {
		writes = newOverlay()
	}

	rtCfg := wazero.NewRuntimeConfigInterpreter().
		WithMemoryLimitPages(memoryPages).
		WithCloseOnContextDone(true)
	rt := wazero.NewRuntimeWithConfig(ctx, rtCfg)
	defer rt.Close(context.Background())

	compiled, err := rt.CompileModule(ctx, binary)
	if err != nil {
		return MCPWASIResponse{OK: false, Error: fmt.Sprintf("failed to compile WASI module: %v", err)}
	}
	if err := imports(ctx, rt, compiled); err != nil {
		return MCPWASIResponse{OK: false, Error: fmt.Sprintf("unsupported WASI imports: %v", err)}
	}

	// Strictly mount ONLY the in-memory snapshot; never expose any host path.
	fsys := &files{
		AdaptFS: &sysfs.AdaptFS{FS: memFS},
		data:    memFS,
		scratch: false,
		writes:  writes,
	}
	var mount sys.FS = fsys
	fc := wazero.NewFSConfig().(sysfs.FSConfig).WithSysFSMount(mount, "/")
	modCfg := wazero.NewModuleConfig().
		WithFSConfig(fc).
		WithArgs("mcp-wasi").
		WithEnv("PWD", "/").
		WithStdin(bytes.NewReader(rpcLine)).
		WithStdout(stdout).
		WithStderr(stderr).
		WithSysWalltime().
		WithSysNanotime()

	_, err = rt.InstantiateModule(ctx, compiled, modCfg)

	if stdout.truncated {
		return MCPWASIResponse{OK: false, Error: "MCP WASI stdout exceeded 256 KiB limit"}
	}
	if ctx.Err() == context.DeadlineExceeded {
		return MCPWASIResponse{OK: false, Error: fmt.Sprintf("MCP WASI execution timed out after %d ms", timeoutMS)}
	}
	if ctx.Err() != nil {
		return MCPWASIResponse{OK: false, Error: "MCP WASI execution cancelled"}
	}

	var exitErr *wsys.ExitError
	if err != nil && !(errors.As(err, &exitErr) && exitErr.ExitCode() == 0) {
		detail := strings.TrimSpace(stderr.buf.String())
		if detail != "" {
			if len(detail) > 256 {
				detail = detail[:256]
			}
			return MCPWASIResponse{OK: false, Error: fmt.Sprintf("MCP WASI exited with error: %v (%s)", err, detail)}
		}
		return MCPWASIResponse{OK: false, Error: fmt.Sprintf("MCP WASI exited with error: %v", err)}
	}

	resultJSON, errCode, errMsg, ok := parseJSONRPCStdout(stdout.buf.Bytes())
	if !ok {
		return MCPWASIResponse{OK: false, Error: errMsg, ErrorCode: errCode}
	}

	var changes map[string]string
	if writes != nil {
		changed, chErr := writes.changes(req.Files)
		if chErr != nil {
			return MCPWASIResponse{OK: false, Error: fmt.Sprintf("overlay validation failed: %v", chErr)}
		}
		changes = changed
	}

	return MCPWASIResponse{
		OK:         true,
		ResultJSON: resultJSON,
		Changes:    changes,
	}
}

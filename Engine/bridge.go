//go:build cgo && sauger

package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"context"
	"encoding/json"
	"sync"
	"sync/atomic"
	"time"
	"unsafe"
)

var installedPacks packStore

//export sg_component_runtimes_sync
func sg_component_runtimes_sync(manifestJSON *C.char) C.int {
	if manifestJSON == nil {
		return -1
	}
	if err := componentRuntimes.syncJSON(C.GoString(manifestJSON)); err != nil {
		return -1
	}
	return 0
}

//export sg_toolchain_root
func sg_toolchain_root(path *C.char) C.int {
	if path == nil || !installedPacks.configure(C.GoString(path)) {
		return -1
	}
	return 0
}

//export sg_toolchain_manage
func sg_toolchain_manage(language, operation, archive *C.char) C.int {
	if language == nil || operation == nil || archive == nil {
		return -1
	}
	return C.int(installedPacks.manage(C.GoString(language), C.GoString(operation), C.GoString(archive)))
}

type pendingJob struct {
	ctx     context.Context
	cancel  context.CancelFunc
	console *console
}

var jobs sync.Map
var sequence atomic.Uint64

//export sg_runtime_begin
func sg_runtime_begin() C.ulonglong {
	id := sequence.Add(1)
	ctx, cancel := context.WithCancel(context.Background())
	jobs.Store(id, pendingJob{ctx, cancel, newConsole()})
	return C.ulonglong(id)
}

//export sg_runtime_poll
func sg_runtime_poll(id C.ulonglong) *C.char {
	job, ok := jobs.Load(uint64(id))
	if !ok {
		return nil
	}
	state := job.(pendingJob).console.poll()
	b, _ := json.Marshal(state)
	return C.CString(string(b))
}

//export sg_runtime_input
func sg_runtime_input(id C.ulonglong, text *C.char) C.int {
	job, ok := jobs.Load(uint64(id))
	if !ok || text == nil || job.(pendingJob).ctx.Err() != nil {
		return -1
	}
	if !job.(pendingJob).console.send(C.GoString(text)) {
		return -1
	}
	return 0
}

//export sg_runtime_cancel
func sg_runtime_cancel(id C.ulonglong) {
	if j, ok := jobs.Load(uint64(id)); ok {
		j.(pendingJob).cancel()
	}
}

//export sg_runtime_execute
func sg_runtime_execute(id C.ulonglong, request *C.char, seconds C.int) *C.char {
	defer jobs.Delete(uint64(id))
	defer sg_runtime_cancel(id)
	result := Result{Code: 125, Output: "Invalid request"}
	var req Request
	j, ok := jobs.Load(uint64(id))
	if ok && seconds > 0 && seconds <= 180 && request != nil && json.Unmarshal([]byte(C.GoString(request)), &req) == nil {
		req.console = j.(pendingJob).console
		root, cleanup, issue := componentRuntimes.resolveRuntimeFS(req.Language, onDemand, liteEmbedded, embedded, &installedPacks)
		if cleanup != nil {
			defer cleanup()
		}
		if issue != "" {
			b, _ := json.Marshal(Result{Code: 125, Output: issue + "\n"})
			return C.CString(string(b))
		}
		result = evaluate(j.(pendingJob).ctx, root, req, time.Duration(seconds)*time.Second)
	}
	b, _ := json.Marshal(result)
	return C.CString(string(b))
}

//export sg_mcp_wasi_call
func sg_mcp_wasi_call(requestJSON *C.char) *C.char {
	if requestJSON == nil {
		b, _ := json.Marshal(MCPWASIResponse{OK: false, Error: "invalid MCP WASI request"})
		return C.CString(string(b))
	}
	resp := evaluateMCPWASI(context.Background(), C.GoString(requestJSON))
	b, _ := json.Marshal(resp)
	return C.CString(string(b))
}

//export sg_runtime_free
func sg_runtime_free(p *C.char) { C.free(unsafe.Pointer(p)) }

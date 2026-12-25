//go:build cgo && sauger

package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"context"
	"embed"
	"encoding/json"
	"io/fs"
	"sync"
	"sync/atomic"
	"time"
	"unsafe"
)

//go:embed assets/*
var embedded embed.FS

type pendingJob struct {
	ctx    context.Context
	cancel context.CancelFunc
}

var jobs sync.Map
var sequence atomic.Uint64

//export sg_runtime_begin
func sg_runtime_begin() C.ulonglong {
	id := sequence.Add(1)
	ctx, cancel := context.WithCancel(context.Background())
	jobs.Store(id, pendingJob{ctx, cancel})
	return C.ulonglong(id)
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
	result := Result{125, "Invalid request"}
	var req Request
	j, ok := jobs.Load(uint64(id))
	if ok && seconds > 0 && seconds <= 180 && request != nil && json.Unmarshal([]byte(C.GoString(request)), &req) == nil {
		root, _ := fs.Sub(embedded, "assets")
		result = evaluate(j.(pendingJob).ctx, root, req, time.Duration(seconds)*time.Second)
	}
	b, _ := json.Marshal(result)
	return C.CString(string(b))
}

//export sg_runtime_free
func sg_runtime_free(p *C.char) { C.free(unsafe.Pointer(p)) }

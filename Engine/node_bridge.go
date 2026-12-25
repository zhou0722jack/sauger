//go:build cgo && sauger

package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"encoding/json"
	"unsafe"
)

//export sg_package_unpack
func sg_package_unpack(kind, digest *C.char, data unsafe.Pointer, length C.int) *C.char {
	if data == nil || kind == nil || digest == nil || length < 1 || length > 4<<20 {
		return nil
	}
	contents, err := unpackPackage(C.GoString(kind), C.GoString(digest), C.GoBytes(data, length))
	if err != nil {
		contents = packageContents{Error: err.Error()}
	}
	b, _ := json.Marshal(contents)
	return C.CString(string(b))
}

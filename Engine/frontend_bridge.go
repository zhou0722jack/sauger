//go:build cgo && sauger

package main

import "C"
import (
	"encoding/json"
)

//export sg_frontend_compiler
func sg_frontend_compiler() *C.char {
	body, err := componentRuntimes.resolveFrontendCompiler(liteEmbedded, embeddedFrontendLibs)
	if err != nil {
		return C.CString("")
	}
	return C.CString(body)
}

//export sg_frontend_build
func sg_frontend_build(input *C.char) *C.char {
	var req frontendInput
	out := frontendOutput{Problem: "无法解析预览请求"}
	if input != nil && json.Unmarshal([]byte(C.GoString(input)), &req) == nil {
		out = componentRuntimes.resolveFrontendBuild(liteEmbedded, embeddedFrontendLibs, req)
	}
	data, _ := json.Marshal(out)
	return C.CString(string(data))
}

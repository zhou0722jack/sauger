//go:build cgo && sauger

package main

import "C"
import (
	"embed"
	"encoding/json"
)

//go:embed assets/frontend/*.js
var frontendLibs embed.FS

//export sg_frontend_compiler
func sg_frontend_compiler() *C.char {
	body, _ := frontendLibs.ReadFile("assets/frontend/compiler.js")
	return C.CString(string(body))
}

//export sg_frontend_build
func sg_frontend_build(input *C.char) *C.char {
	var req frontendInput
	out := frontendOutput{Problem: "无法解析预览请求"}
	if input != nil && json.Unmarshal([]byte(C.GoString(input)), &req) == nil {
		out = frontendBuild(frontendLibs, req)
	}
	data, _ := json.Marshal(out)
	return C.CString(string(data))
}

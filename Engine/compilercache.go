package main

import (
	sys "github.com/tetratelabs/wazero/experimental/sys"
	"io/fs"
	"strings"
)

func scratchPath(p string) bool {
	k := strings.TrimPrefix(p, "/")
	return fs.ValidPath(k) && (strings.HasPrefix(k, "build/module-cache/") || strings.HasPrefix(k, "tmp/") || (strings.HasPrefix(k, "program") && strings.HasSuffix(k, ".tmp")) || strings.HasPrefix(k, "program.wasm.tmp") || k == "program.wasm" || k == "program.o")
}

func (f *files) Rename(from, to string) sys.Errno {
	if !f.scratch || !scratchPath(from) || !scratchPath(to) {
		return sys.EROFS
	}
	a, b := strings.TrimPrefix(from, "/"), strings.TrimPrefix(to, "/")
	if f.data[a] == nil {
		return sys.ENOENT
	}
	f.data[b] = f.data[a]
	delete(f.data, a)
	return 0
}
func (f *files) Unlink(p string) sys.Errno {
	if !f.scratch || !scratchPath(p) {
		return sys.EROFS
	}
	delete(f.data, strings.TrimPrefix(p, "/"))
	return 0
}

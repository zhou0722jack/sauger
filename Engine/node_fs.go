package main

import (
	"context"
	"encoding/json"
	"io/fs"
	"strconv"
	"strings"
	"testing/fstest"
	"time"

	sys "github.com/tetratelabs/wazero/experimental/sys"
	"github.com/tetratelabs/wazero/experimental/sysfs"
)

// The bundled QuickJS lacks a WASI event loop and the os module. Expose a
// bounded control namespace over the existing virtual filesystem. Delegate
// all project operations to that FS, including its write and path controls.
type nodeFS struct {
	sys.FS
	ctx context.Context
}

func (n *nodeFS) OpenFile(p string, flags sys.Oflag, mode fs.FileMode) (sys.File, sys.Errno) {
	key, control := strings.CutPrefix(strings.TrimPrefix(p, "/"), ".sauger-node-control/")
	if !control {
		return n.FS.OpenFile(p, flags, mode)
	}
	op, name, ok := strings.Cut(key, "/")
	if !ok || !fs.ValidPath(name) || strings.ContainsAny(name, "\\:\x00") {
		return nil, sys.EINVAL
	}
	if name == "_root" {
		name = "."
	} else if strings.HasPrefix(name, "files/") {
		name = strings.TrimPrefix(name, "files/")
	}
	if op == "mkdir" && flags&sys.O_WRONLY != 0 {
		if err := n.FS.Mkdir(name, 0700); err != 0 {
			return nil, err
		}
		return &writer{data: &fstest.MapFile{}, key: p}, 0
	}
	if flags&(sys.O_WRONLY|sys.O_RDWR|sys.O_CREAT|sys.O_TRUNC) != 0 {
		return nil, sys.EACCES
	}
	var result any
	switch op {
	case "delay":
		ms, err := strconv.ParseInt(name, 10, 32)
		if err != nil || ms < 0 {
			return nil, sys.EINVAL
		}
		timer := time.NewTimer(time.Duration(ms) * time.Millisecond)
		defer timer.Stop()
		select {
		case <-timer.C:
			result = true
		case <-n.ctx.Done():
			return nil, sys.EIO
		}
	case "stat":
		st, err := n.FS.Stat(name)
		if err != 0 {
			return nil, err
		}
		result = map[string]any{"size": st.Size, "mode": st.Mode.Perm(), "directory": st.Mode.IsDir(), "mtimeMs": st.Mtim / 1e6}
	case "list":
		dir, err := n.FS.OpenFile(name, sys.O_RDONLY|sys.O_DIRECTORY, 0)
		if err != 0 {
			return nil, err
		}
		defer dir.Close()
		entries, err := dir.Readdir(0)
		if err != 0 {
			return nil, err
		}
		names := []string{}
		for _, entry := range entries {
			if entry.Name == "." || entry.Name == ".." || strings.HasPrefix(entry.Name, ".sauger-") {
				continue
			}
			names = append(names, entry.Name)
		}
		result = names
	default:
		return nil, sys.EINVAL
	}
	b, err := json.Marshal(result)
	if err != nil {
		return nil, sys.EIO
	}
	answer := &sysfs.AdaptFS{FS: fstest.MapFS{"answer": &fstest.MapFile{Data: b, Mode: 0444}}}
	return answer.OpenFile("answer", sys.O_RDONLY, 0)
}

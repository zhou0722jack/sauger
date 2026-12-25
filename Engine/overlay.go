package main

import (
	"bytes"
	"fmt"
	"io/fs"
	"path"
	"strings"
	"testing/fstest"
	"unicode"
	"unicode/utf8"

	sys "github.com/tetratelabs/wazero/experimental/sys"
	wsys "github.com/tetratelabs/wazero/sys"
)

const maxChangedFiles = 32
const maxChangedBytes = 4 << 20

// The Swift caller must revalidate and approve the result before applying it
// to the project. No WASI code receives a host filesystem handle.
type overlay struct {
	files map[string]*fstest.MapFile
	bytes int
	dirs  int
}

func newOverlay() *overlay { return &overlay{files: make(map[string]*fstest.MapFile)} }

func writableKey(raw string) (string, bool) {
	key := strings.TrimPrefix(raw, "/")
	if !fs.ValidPath(key) || len(key) > 1024 || strings.ContainsAny(key, "\\:") ||
		strings.IndexFunc(key, unicode.IsControl) >= 0 {
		return "", false
	}
	for _, part := range strings.Split(strings.ToLower(key), "/") {
		if strings.HasPrefix(part, ".") || strings.HasSuffix(part, ".") || strings.HasSuffix(part, " ") || len(part) > 255 {
			return "", false
		}
		switch part {
		case "sys", "usr", "etc", "dev", "proc", "program.wasm", "program.o", "node_modules", "venv", "__pycache__", "credentials", "auth.json", "id_rsa", "id_ed25519":
			return "", false
		}
		if strings.HasPrefix(part, "sauger-") && strings.HasSuffix(part, ".o") {
			return "", false
		}
		switch path.Ext(part) {
		case ".key", ".pem", ".pfx", ".p12", ".mobileprovision":
			return "", false
		}
	}
	return key, true
}

func (o *overlay) open(data fstest.MapFS, p string, flags sys.Oflag) (sys.File, sys.Errno) {
	key, allowed := writableKey(p)
	if !allowed {
		return nil, sys.EACCES
	}
	if flags&sys.O_DIRECTORY != 0 {
		return nil, sys.ENOTDIR
	}
	if flags&(sys.O_WRONLY|sys.O_RDWR) == 0 {
		return nil, sys.EACCES
	}
	entry := data[key]
	if entry == nil {
		if flags&sys.O_CREAT == 0 {
			return nil, sys.ENOENT
		}
		if info, err := fs.Stat(data, key); err == nil && info.IsDir() {
			return nil, sys.EISDIR
		}
		parent, err := fs.Stat(data, path.Dir(key))
		if err != nil || !parent.IsDir() {
			return nil, sys.ENOENT
		}
		entry = &fstest.MapFile{Mode: 0600}
	} else {
		if entry.Mode.IsDir() {
			return nil, sys.EISDIR
		}
		if flags&sys.O_CREAT != 0 && flags&sys.O_EXCL != 0 {
			return nil, sys.EEXIST
		}
	}
	if o.files[key] == nil {
		if len(o.files) >= maxChangedFiles {
			return nil, sys.ERANGE
		}
		for k := range o.files {
			if strings.EqualFold(k, key) {
				return nil, sys.EEXIST
			}
		}
		if flags&sys.O_TRUNC != 0 {
			entry.Data = nil
		}
		if len(entry.Data) > 1<<20 || o.bytes+len(entry.Data) > maxChangedBytes {
			return nil, sys.ERANGE
		}
		o.bytes += len(entry.Data)
		o.files[key] = entry
		data[key] = entry
	}
	w := &writer{data: entry, key: key, writes: o, writable: true, readable: flags&sys.O_RDWR != 0, appendMode: flags&sys.O_APPEND != 0}
	if flags&sys.O_TRUNC != 0 {
		if err := w.Truncate(0); err != 0 {
			return nil, err
		}
	}
	if w.appendMode {
		w.pos = int64(len(entry.Data))
	}
	return w, 0
}

func (f *files) Mkdir(p string, _ fs.FileMode) sys.Errno {
	if f.live != nil {
		return f.live.mkdir(p)
	}
	if f.scratch && scratchPath(p) {
		key := strings.TrimPrefix(p, "/")
		if f.data[key] != nil {
			return sys.EEXIST
		}
		f.data[key] = &fstest.MapFile{Mode: fs.ModeDir | 0700}
		return 0
	}
	if f.scratch || f.writes == nil {
		return sys.EROFS
	}
	key, ok := writableKey(p)
	if !ok || f.writes.dirs >= 64 {
		return sys.EACCES
	}
	if _, err := fs.Stat(f.data, key); err == nil {
		return sys.EEXIST
	}
	parent, err := fs.Stat(f.data, path.Dir(key))
	if err != nil || !parent.IsDir() {
		return sys.ENOENT
	}
	f.data[key] = &fstest.MapFile{Mode: fs.ModeDir | 0700}
	f.writes.dirs++
	return 0
}

func (o *overlay) changes(before map[string]string) (map[string]string, error) {
	result := make(map[string]string)
	for key, file := range o.files {
		if !utf8.Valid(file.Data) || bytes.IndexByte(file.Data, 0) >= 0 {
			return nil, fmt.Errorf("writeback requires UTF-8 text: %s", key)
		}
		if old, ok := before[key]; !ok || old != string(file.Data) {
			result[key] = string(file.Data)
		}
	}
	return result, nil
}

func (w *writer) limit() int64 {
	if w.writes != nil {
		return 1 << 20
	}
	return 48 << 20
}

func (w *writer) Ino() (wsys.Inode, sys.Errno)   { return inode(w.key), 0 }
func (w *writer) IsAppend() bool                 { return w.appendMode }
func (w *writer) SetAppend(value bool) sys.Errno { w.appendMode = value; return 0 }
func (w *writer) Truncate(n int64) sys.Errno {
	if !w.writable {
		return sys.EBADF
	}
	if n < 0 || n > w.limit() {
		return sys.ERANGE
	}
	current := len(w.data.Data)
	delta := int(n) - current
	if w.writes != nil {
		if w.writes.bytes+delta > maxChangedBytes {
			return sys.ERANGE
		}
		w.writes.bytes += delta
	}
	if delta > 0 {
		w.data.Data = append(w.data.Data, make([]byte, delta)...)
	} else {
		w.data.Data = w.data.Data[:n]
	}
	return 0
}
func (w *writer) Pread(b []byte, off int64) (int, sys.Errno) {
	if !w.readable {
		return 0, sys.EBADF
	}
	if off < 0 {
		return 0, sys.EINVAL
	}
	if off >= int64(len(w.data.Data)) {
		return 0, 0
	}
	return copy(b, w.data.Data[off:]), 0
}
func (w *writer) Read(b []byte) (int, sys.Errno) {
	n, e := w.Pread(b, w.pos)
	w.pos += int64(n)
	return n, e
}

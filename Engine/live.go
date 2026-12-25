package main

import (
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"strings"

	sys "github.com/tetratelabs/wazero/experimental/sys"
	wsys "github.com/tetratelabs/wazero/sys"
)

const liveMaxFile int64 = 16 << 20
const liveMaxBytes int64 = 64 << 20
const liveMaxItems = 128

// The restricted host filesystem implements only open, mkdir, stat and
// descriptor-based I/O. Deletes, links, renames and metadata edits stay
// unsupported by the existing WASI filesystem. Each run owns its counters.
type liveVolume struct {
	*liveDirectory
	touched map[string]bool
	written int64
}

func openVolume(root string) (*liveVolume, error) {
	info, err := os.Lstat(root)
	if err != nil || !info.IsDir() || !filepath.IsAbs(root) {
		return nil, fs.ErrPermission
	}
	d, err := openLiveDirectory(root)
	if err != nil {
		return nil, err
	}
	return &liveVolume{liveDirectory: d, touched: map[string]bool{}}, nil
}

// These resources are present only inside the existing in-memory runtime.
// Never consult project files under these prefixes or write to the resources.
func virtualAsset(p string) bool {
	key := strings.TrimPrefix(strings.TrimPrefix(p, "/"), "./")
	if !fs.ValidPath(key) {
		return false
	}
	prefix, _, _ := strings.Cut(key, "/")
	return prefix == "sysroot" || prefix == "usr" || prefix == "sys" || prefix == "node_modules" ||
		prefix == "sauger-package" || strings.HasPrefix(prefix, ".sauger-") ||
		strings.HasPrefix(path.Base(key), ".sauger-")
}

func liveKey(raw string) (string, bool) {
	switch raw {
	case "", ".", "/", "/.":
		return ".", true
	}
	if strings.HasPrefix(raw, "./") {
		raw = raw[2:]
	}
	raw = strings.TrimSuffix(raw, "/")
	key, valid := writableKey(raw)
	if !valid || virtualAsset(raw) {
		return "", false
	}
	for _, part := range strings.Split(strings.ToLower(key), "/") {
		switch part {
		case "sauger-package", "credentials.json", "secrets.json", "secrets.yml", "secrets.yaml", "id_dsa", "id_ecdsa",
			"google-services.json", "googleservice-info.plist", "deriveddata", "pods", "sysroot":
			return "", false
		}
		switch path.Ext(part) {
		case ".p8", ".jks", ".keystore", ".env":
			return "", false
		}
	}
	return key, true
}

func (v *liveVolume) mkdir(raw string) sys.Errno {
	key, ok := liveKey(raw)
	if !ok || key == "." || len(v.touched) >= liveMaxItems {
		return sys.EACCES
	}
	if err := v.mkdirRelative(key); err != nil {
		return sys.UnwrapOSError(err)
	}
	v.touched[key] = true
	return 0
}

func (v *liveVolume) stat(raw string) (wsys.Stat_t, sys.Errno) {
	f, errno := v.open(raw, sys.O_RDONLY)
	if errno != 0 {
		return wsys.Stat_t{}, errno
	}
	defer f.Close()
	return f.Stat()
}

func (v *liveVolume) open(raw string, flags sys.Oflag) (sys.File, sys.Errno) {
	key, ok := liveKey(raw)
	if !ok {
		return nil, sys.EACCES
	}
	write := flags&(sys.O_RDWR|sys.O_WRONLY) != 0
	if !write && flags&(sys.O_TRUNC|sys.O_CREAT) != 0 {
		return nil, sys.EACCES
	}
	hostFlags := os.O_RDONLY
	if write {
		if key == "." || flags&sys.O_DIRECTORY != 0 {
			return nil, sys.EISDIR
		}
		if !v.touched[key] && len(v.touched) >= liveMaxItems || v.written >= liveMaxBytes {
			return nil, sys.ERANGE
		}
		hostFlags = os.O_WRONLY
		if flags&sys.O_RDWR != 0 {
			hostFlags = os.O_RDWR
		}
		if flags&sys.O_CREAT != 0 {
			hostFlags |= os.O_CREATE
			if flags&sys.O_EXCL != 0 {
				hostFlags |= os.O_EXCL
			}
		}
	}
	// O_TRUNC must not reach openat. The inode type and link count can
	// only be checked safely after opening the file.
	file, err := v.openRelative(key, hostFlags)
	if err != nil {
		return nil, sys.UnwrapOSError(err)
	}
	handle := &liveHandle{file: file, volume: v, key: key, write: write, appendMode: flags&sys.O_APPEND != 0}
	st, errno := handle.Stat()
	if errno == 0 && flags&sys.O_DIRECTORY != 0 && !st.Mode.IsDir() {
		errno = sys.ENOTDIR
	}
	if errno == 0 && write {
		if st.Mode.IsDir() {
			errno = sys.EISDIR
		} else if flags&sys.O_TRUNC != 0 {
			errno = handle.Truncate(0)
		}
	}
	if errno != 0 {
		file.Close()
		return nil, errno
	}
	if write {
		v.touched[key] = true
	}
	return handle, 0
}

type liveHandle struct {
	sys.UnimplementedFile
	file              *os.File
	volume            *liveVolume
	key               string
	write, appendMode bool
}

func (h *liveHandle) Stat() (wsys.Stat_t, sys.Errno) {
	info, err := h.file.Stat()
	if err != nil {
		return wsys.Stat_t{}, sys.UnwrapOSError(err)
	}
	if !info.IsDir() && (!info.Mode().IsRegular() || !singleLink(h.file) || info.Size() > liveMaxFile) {
		return wsys.Stat_t{}, sys.EACCES
	}
	st := wsys.NewStat_t(info)
	st.Ino = inode(h.key)
	return st, 0
}

func (h *liveHandle) Ino() (wsys.Inode, sys.Errno) { return inode(h.key), 0 }
func (h *liveHandle) IsDir() (bool, sys.Errno)     { st, e := h.Stat(); return st.Mode.IsDir(), e }
func (h *liveHandle) Close() sys.Errno             { return sys.UnwrapOSError(h.file.Close()) }
func (h *liveHandle) Sync() sys.Errno              { return sys.UnwrapOSError(h.file.Sync()) }
func (h *liveHandle) Datasync() sys.Errno          { return h.Sync() }
func (h *liveHandle) IsAppend() bool               { return h.appendMode }
func (h *liveHandle) SetAppend(b bool) sys.Errno   { h.appendMode = b; return 0 }
func (h *liveHandle) Seek(offset int64, whence int) (int64, sys.Errno) {
	if whence < 0 || whence > 2 || offset > liveMaxFile || offset < -liveMaxFile {
		return 0, sys.EINVAL
	}
	n, err := h.file.Seek(offset, whence)
	return n, sys.UnwrapOSError(err)
}
func (h *liveHandle) Pread(b []byte, off int64) (int, sys.Errno) {
	if _, e := h.Stat(); e != 0 {
		return 0, e
	}
	n, err := h.file.ReadAt(b, off)
	return n, sys.UnwrapOSError(err)
}
func (h *liveHandle) Read(b []byte) (int, sys.Errno) {
	if _, e := h.Stat(); e != 0 {
		return 0, e
	}
	n, err := h.file.Read(b)
	return n, sys.UnwrapOSError(err)
}
func (h *liveHandle) Truncate(size int64) sys.Errno {
	if !h.write {
		return sys.EBADF
	}
	st, e := h.Stat()
	if e != 0 {
		return e
	}
	growth := max(int64(0), size-st.Size)
	if size < 0 || size > liveMaxFile || growth > liveMaxBytes-h.volume.written {
		return sys.ERANGE
	}
	if err := h.file.Truncate(size); err != nil {
		return sys.UnwrapOSError(err)
	}
	h.volume.written += growth
	return 0
}
func (h *liveHandle) allowed(off int64, n int) (int64, sys.Errno) {
	if !h.write {
		return 0, sys.EBADF
	}
	st, e := h.Stat()
	if e != 0 {
		return 0, e
	}
	hole := max(int64(0), off-st.Size)
	if off < 0 || off > liveMaxFile || int64(n) > liveMaxFile-off || int64(n)+hole > liveMaxBytes-h.volume.written {
		return 0, sys.ERANGE
	}
	return hole, 0
}
func (h *liveHandle) Pwrite(b []byte, off int64) (int, sys.Errno) {
	hole, e := h.allowed(off, len(b))
	if e != 0 {
		return 0, e
	}
	n, err := h.file.WriteAt(b, off)
	h.volume.written += int64(n) + hole
	return n, sys.UnwrapOSError(err)
}
func (h *liveHandle) Write(b []byte) (int, sys.Errno) {
	whence := io.SeekCurrent
	if h.appendMode {
		whence = io.SeekEnd
	}
	off, err := h.file.Seek(0, whence)
	if err != nil {
		return 0, sys.UnwrapOSError(err)
	}
	hole, e := h.allowed(off, len(b))
	if e != 0 {
		return 0, e
	}
	n, err := h.file.Write(b)
	h.volume.written += int64(n) + hole
	return n, sys.UnwrapOSError(err)
}

func (h *liveHandle) Readdir(n int) ([]sys.Dirent, sys.Errno) {
	var result []sys.Dirent
	if n <= 0 || n > 8192 {
		n = 8192
	}
	for len(result) < n {
		entries, err := h.file.ReadDir(min(128, n-len(result)))
		if err != nil && err != io.EOF {
			return nil, sys.UnwrapOSError(err)
		}
		for _, entry := range entries {
			key := path.Join(h.key, entry.Name())
			if _, ok := liveKey(key); !ok || entry.Type()&fs.ModeSymlink != 0 {
				continue
			}
			if st, errno := h.volume.stat(key); errno == 0 {
				result = append(result, sys.Dirent{Ino: st.Ino, Name: entry.Name(), Type: st.Mode.Type()})
			}
		}
		if err == io.EOF || len(entries) == 0 {
			break
		}
	}
	return result, 0
}

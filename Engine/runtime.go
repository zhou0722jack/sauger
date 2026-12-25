package main

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"hash/fnv"
	"io"
	"io/fs"
	"path"
	"runtime"
	"runtime/debug"
	"strings"
	"testing/fstest"
	"time"

	"github.com/tetratelabs/wazero"
	"github.com/tetratelabs/wazero/api"
	sys "github.com/tetratelabs/wazero/experimental/sys"
	"github.com/tetratelabs/wazero/experimental/sysfs"
	wasi "github.com/tetratelabs/wazero/imports/wasi_snapshot_preview1"
	wsys "github.com/tetratelabs/wazero/sys"
)

// Only a manually approved invocation may get a filtered project volume.
// The host path is never sent into WASI, the environment, or stdout.
type Request struct {
	Language     string
	Entry        string
	Sources      []string
	Files        map[string]string
	Args         []string
	Stdin        string
	Interactive  bool
	Writable     bool
	LiveRoot     string
	BuildOnly    bool
	CompileFlags map[string][]string
	ObjectsOnly  bool
	console      *console
}

type Result struct {
	Code    int
	Output  string
	Changes map[string]string `json:",omitempty"`
}

type capture struct {
	bytes.Buffer
	stop        context.CancelFunc
	truncated   bool
	console     *console
	writes      *overlay
	live        *liveVolume
	interactive bool
}

func (s *capture) Write(b []byte) (int, error) {
	n := len(b)
	if n > 256*1024-s.Len() {
		b = b[:256*1024-s.Len()]
		s.truncated = true
		s.stop()
	}
	_, err := s.Buffer.Write(b)
	if s.console != nil {
		s.console.append(b)
	}
	return n, err
}

// Only the trusted compiler has direct access to intermediate object files.
type files struct {
	*sysfs.AdaptFS
	data    fstest.MapFS
	scratch bool
	writes  *overlay
	live    *liveVolume
}

func (f *files) OpenFile(p string, flags sys.Oflag, mode fs.FileMode) (sys.File, sys.Errno) {
	if f.live != nil && !virtualAsset(p) {
		return f.live.open(p, flags)
	}
	key := strings.TrimPrefix(path.Clean("/"+p), "/")

	if flags&(sys.O_CREAT|sys.O_TRUNC|sys.O_RDWR|sys.O_WRONLY) == 0 {
		file, err := f.AdaptFS.OpenFile(p, flags, mode)
		if err != 0 {
			return nil, err
		}
		return &identified{file, inode(p)}, 0
	}
	if !f.scratch {
		if f.writes == nil {
			return nil, sys.EROFS
		}
		return f.writes.open(f.data, p, flags)
	}
	if !scratchPath(key) {

		return nil, sys.EROFS
	}
	if f.data[key] == nil || flags&sys.O_TRUNC != 0 {
		f.data[key] = &fstest.MapFile{Mode: 0600}
	}
	return &writer{data: f.data[key], key: key, writable: true, readable: true}, 0
}

// Clang uses (device, inode) to deduplicate include directories.
func inode(p string) wsys.Inode {
	h := fnv.New64a()
	h.Write([]byte(path.Clean("/" + p)))
	return wsys.Inode(h.Sum64() & 0x7fffffffffffffff)
}

type identified struct {
	sys.File
	ino wsys.Inode
}

func (i *identified) Ino() (wsys.Inode, sys.Errno) { return i.ino, 0 }
func (i *identified) Stat() (wsys.Stat_t, sys.Errno) {
	st, e := i.File.Stat()
	st.Ino = i.ino
	return st, e
}
func (f *files) Stat(p string) (wsys.Stat_t, sys.Errno) {
	if f.live != nil && !virtualAsset(p) {
		return f.live.stat(p)
	}
	st, e := f.AdaptFS.Stat(p)
	st.Ino = inode(p)
	return st, e
}
func (f *files) Lstat(p string) (wsys.Stat_t, sys.Errno) { return f.Stat(p) }

type writer struct {
	sys.UnimplementedFile
	data                           *fstest.MapFile
	pos                            int64
	key                            string
	writes                         *overlay
	writable, readable, appendMode bool
}

func (w *writer) Stat() (wsys.Stat_t, sys.Errno) {
	return wsys.Stat_t{Mode: 0600, Size: int64(len(w.data.Data)), Nlink: 1, Ino: inode(w.key)}, 0
}
func (w *writer) Seek(off int64, whence int) (int64, sys.Errno) {
	if whence < 0 || whence > 2 {
		return 0, sys.EINVAL
	}
	if whence == 1 {
		off += w.pos
	} else if whence == 2 {
		off += int64(len(w.data.Data))
	}
	if off < 0 || off > w.limit() {
		return 0, sys.EINVAL
	}
	w.pos = off
	return off, 0
}
func (w *writer) Pwrite(b []byte, off int64) (int, sys.Errno) {
	if !w.writable {
		return 0, sys.EBADF
	}
	if off < 0 || off > w.limit() || len(b) > int(w.limit()-off) {
		return 0, sys.EINVAL
	}
	if len(b) == 0 {
		return 0, 0
	}
	if end := off + int64(len(b)); end > int64(len(w.data.Data)) {
		if err := w.Truncate(end); err != 0 {
			return 0, err
		}
	}
	return copy(w.data.Data[off:], b), 0
}
func (w *writer) Write(b []byte) (int, sys.Errno) {
	if w.appendMode {
		w.pos = int64(len(w.data.Data))
	}
	n, err := w.Pwrite(b, w.pos)
	w.pos += int64(n)
	return n, err
}

func unpack(base fs.FS, file string, data fstest.MapFS) error {
	f, err := base.Open(file)
	if err != nil {
		return err
	}
	defer f.Close()
	z, err := gzip.NewReader(f)
	if err != nil {
		return err
	}
	defer z.Close()
	t := tar.NewReader(z)
	for {
		h, err := t.Next()
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}
		key := strings.TrimSuffix(strings.TrimPrefix(h.Name, "./"), "/")
		if key == "" || key == "." {
			continue
		}
		if !fs.ValidPath(key) {
			return fmt.Errorf("invalid runtime asset %s", key)
		}
		if h.Typeflag == tar.TypeDir {
			data[key] = &fstest.MapFile{Mode: fs.ModeDir | 0555}
			continue
		}
		if h.Typeflag != tar.TypeReg {
			continue
		}
		b, err := io.ReadAll(t)
		if err != nil {
			return err
		}
		data[key] = &fstest.MapFile{Mode: 0444, Data: b}
	}
}

// Older Clang/LLD use the original WASI file-stat layout and whence values.
func imports(ctx context.Context, r wazero.Runtime, m wazero.CompiledModule) error {
	base, err := wasi.Instantiate(ctx, r)
	if err != nil {
		return err
	}
	defs := base.(api.Module).ExportedFunctionDefinitions()
	builders := map[string]wazero.HostModuleBuilder{}
	for _, d := range m.ImportedFunctions() {
		module, name, _ := d.Import()
		if module != "wasi_unstable" && module != "wasi_snapshot_preview1" {
			return fmt.Errorf("unsupported import: %s.%s", module, name)
		}
		if builders[module] == nil {
			b := r.NewHostModuleBuilder(module)
			wasi.NewFunctionExporter().ExportFunctions(b)
			builders[module] = b
		}
		b := builders[module]
		if strings.HasPrefix(name, "sock_") {
			b.NewFunctionBuilder().WithGoModuleFunction(api.GoModuleFunc(func(_ context.Context, _ api.Module, stack []uint64) {
				stack[0] = 52 // WASI ENOSYS
			}), d.ParamTypes(), d.ResultTypes()).Export(name)
		} else if module == "wasi_unstable" && name == "fd_prestat_dir_name" {
			// The v0 libc supplied with Clang requires distinct '/' and '.'
			// preopens. wazero normalizes both to the same key, so the second
			// one-byte alias below is presented as '.' to the legacy client.
			fn := defs[name].GoFunction().(api.GoModuleFunction)
			b.NewFunctionBuilder().WithGoModuleFunction(api.GoModuleFunc(func(c context.Context, mod api.Module, stack []uint64) {
				fd, addr := stack[0], uint32(stack[1])
				fn.Call(c, mod, stack)
				if fd == 4 && stack[0] == 0 && stack[2] == 1 {
					mod.Memory().WriteByte(addr, '.')
				}
			}), d.ParamTypes(), d.ResultTypes()).Export(name)
		} else if module == "wasi_unstable" && (name == "fd_seek" || name == "fd_filestat_get" || name == "path_filestat_get") {
			fn := defs[name].GoFunction().(api.GoModuleFunction)
			b.NewFunctionBuilder().WithGoModuleFunction(api.GoModuleFunc(func(c context.Context, mod api.Module, stack []uint64) {
				if name == "fd_seek" {
					stack[2] = (stack[2] + 1) % 3
					fn.Call(c, mod, stack)
					return
				}
				addr := uint32(stack[len(d.ParamTypes())-1])
				mem, ok := mod.Memory().Read(addr, 64)
				if !ok {
					stack[0] = 21
					return
				}
				var tail [8]byte
				copy(tail[:], mem[56:])
				fn.Call(c, mod, stack)

				if stack[0] == 0 {
					copy(mem[20:24], mem[24:28])
					copy(mem[24:56], mem[32:64])
					copy(mem[56:], tail[:])
				}
			}), d.ParamTypes(), d.ResultTypes()).Export(name)
		}
	}
	if err := base.Close(ctx); err != nil {
		return err
	}
	for _, b := range builders {
		if _, err := b.Instantiate(ctx); err != nil {
			return err
		}
	}
	return nil
}

func execute(ctx context.Context, binary []byte, data fstest.MapFS, args []string, stdin string, out *capture, compiler bool) error {
	if ctx.Err() != nil {
		return ctx.Err()
	}
	pages := uint32(3072)
	if args[0] == "swift-frontend" || args[0] == "wasm-ld" || args[0] == "miri" {
		pages = 8192
	}
	config := wazero.NewRuntimeConfigInterpreter().WithMemoryLimitPages(pages).WithCloseOnContextDone(true)
	r := wazero.NewRuntimeWithConfig(ctx, config)
	defer r.Close(context.Background())
	m, err := r.CompileModule(ctx, binary)
	if err != nil {
		return err
	}
	if err := imports(ctx, r, m); err != nil {
		return err
	}
	fsys := &files{AdaptFS: &sysfs.AdaptFS{FS: data}, data: data, scratch: compiler}
	var in io.Reader = strings.NewReader("")
	if !compiler {
		fsys.writes = out.writes
		fsys.live = out.live
		in = out.reader(ctx, stdin)
	}
	var mount sys.FS = fsys
	if len(args) > 1 && args[0] == "qjs" && args[1] == "/.sauger-node.js" {
		mount = &nodeFS{FS: fsys, ctx: ctx}
	}
	fc := wazero.NewFSConfig().(sysfs.FSConfig).WithSysFSMount(mount, "/")
	if args[0] == "program" {
		fc = fc.(sysfs.FSConfig).WithSysFSMount(fsys, "x")
	}
	cfg := wazero.NewModuleConfig().WithFSConfig(fc).WithArgs(args...).WithStdin(in).
		WithStdout(out).WithStderr(out).WithEnv("PYTHONHOME", "/usr/local").WithEnv("PYTHONPATH", "/:/.sauger-lib").
		WithEnv("PYTHONDONTWRITEBYTECODE", "1").WithEnv("PYTHONUTF8", "1").WithEnv("PYTHONUNBUFFERED", "1").WithEnv("PWD", "/").
		WithSysWalltime().WithSysNanotime()
	_, err = r.InstantiateModule(ctx, m, cfg)
	return err
}

func run(ctx context.Context, base fs.FS, req Request, out *capture) error {
	data := fstest.MapFS{}
	for name, text := range req.Files {
		if !fs.ValidPath(name) || name == "." || strings.Contains(name, "\\") {
			return fmt.Errorf("invalid project path")
		}
		data[name] = &fstest.MapFile{Data: []byte(text), Mode: 0444}
	}
	if req.Language == "unittest" {
		req.Language = "python"
		req.Entry = ".sauger-tests.py"
		data[req.Entry] = &fstest.MapFile{Data: []byte("import sys, unittest\nsys.argv[0]='unittest'\nsuite=unittest.defaultTestLoader.discover('.') if len(sys.argv)==1 else unittest.defaultTestLoader.loadTestsFromNames(sys.argv[1:])\nif not suite.countTestCases(): sys.exit('No tests discovered')\nresult=unittest.TextTestRunner(verbosity=2).run(suite)\nsys.exit(0 if result.wasSuccessful() else 1)\n")}
	}
	if data[req.Entry] == nil {
		return fmt.Errorf("source file missing: %s", req.Entry)
	}
	entry := "/" + req.Entry
	call := func(asset string, args []string, compiler bool) error {
		b, err := fs.ReadFile(base, asset+".wasm")
		if err != nil {
			return fmt.Errorf("runtime unavailable: %s", asset)
		}
		return execute(ctx, b, data, args, req.Stdin, out, compiler)
	}
	switch req.Language {
	case "python":
		if err := unpack(base, "python-3.11.3.tar.gz", data); err != nil {
			return err
		}
		return call("python-3.11.3", append([]string{"python", entry}, req.Args...), false)
	case "js":
		// This QuickJS build prints uncaught exceptions but may return 0.
		// Require normal completion of module evaluation before reporting success.
		marker := fmt.Sprintf("__SAUGER_COMPLETED_%d__", time.Now().UnixNano())
		if strings.HasSuffix(entry, ".mjs") {
			alias := path.Join(path.Dir(entry), ".sauger-module.js")
			data[strings.TrimPrefix(alias, "/")] = data[req.Entry]
			entry = alias
		}
		module, _ := json.Marshal(entry)
		args, _ := json.Marshal(append([]string{entry}, req.Args...))
		stdin, _ := json.Marshal(req.Stdin)
		prelude := "import * as std from 'std';globalThis.readline=globalThis.prompt=(p='')=>{std.out.puts(String(p));std.out.flush();return std.in.getline()};globalThis.scriptArgs=" + string(args) + ";globalThis.stdin=" + string(stdin) + ";" +
			"console.assert=(condition,...msg)=>{if(!condition)throw Error(msg.join(' ')||'Assertion failed')};"
		data[".sauger-prelude.js"] = &fstest.MapFile{Data: []byte(prelude)}
		data[".sauger-entry.js"] = &fstest.MapFile{Data: []byte("import '/.sauger-prelude.js'; import " + string(module) + "; console.log('" + marker + "');")}
		err := call("wasmedge_quickjs", append([]string{"qjs", "/.sauger-entry.js"}, req.Args...), false)
		if err != nil {
			return err
		}
		output := out.String()
		idx := strings.LastIndex(output, marker+"\n")
		if idx < 0 {
			if output == "" {
				out.Buffer.WriteString("JavaScript did not complete\n")
			}
			return wsys.NewExitError(1)
		}
		out.Reset()
		out.Buffer.WriteString(output[:idx] + output[idx+len(marker)+1:])
		return nil
	case "c", "cpp":
		if err := unpack(base, "clang-fs.tar.gz", data); err != nil {
			return err
		}
		args := []string{"clang", "-cc1", "-triple", "wasm32-unknown-wasi", "-emit-obj", "-disable-free", "-isysroot", "/sys"}
		lang := "c"
		if req.Language == "cpp" {
			lang = "c++"
			args = append(args, "-internal-isystem", "/sys/include/c++/v1", "-std=c++17")
		}
		args = append(args, "-internal-isystem", "/sys/include", "-internal-isystem", "/sys/lib/clang/8.0.1/include", "-I/", "-ferror-limit", "5", "-O0", "-x", lang, "-o", "/program.o")
		delete(data, "program.wasm")
		link := []string{"wasm-ld", "--no-threads", "-z", "stack-size=1048576", "-L/sys/lib/wasm32-wasi", "/sys/lib/wasm32-wasi/crt1.o"}
		if len(req.Sources) > 7 {
			return fmt.Errorf("at most eight translation units")
		}
		for index, source := range append([]string{req.Entry}, req.Sources...) {
			if data[source] == nil {
				return fmt.Errorf("missing source: %s", source)
			}
			delete(data, "program.o")
			invocation, err := compilerInvocation(args, source, lang, req.CompileFlags[source])
			if err != nil {
				return err
			}
			if err := call("clang", invocation, true); err != nil {
				return err
			}
			object := data["program.o"]
			if object == nil || len(object.Data) == 0 {
				return fmt.Errorf("compiler did not produce an object")
			}
			key := fmt.Sprintf("sauger-%d.o", index)
			data[key] = object
			link = append(link, "/"+key)
			debug.FreeOSMemory()
		}
		if req.ObjectsOnly {
			if !req.BuildOnly {
				return fmt.Errorf("objects cannot be executed")
			}
			return nil
		}
		link = append(link, "-lc")
		if lang == "c++" {
			link = append(link, "-lc++", "-lc++abi")
		}
		if err := call("wasm-ld", append(link, "-o", "/program.wasm"), true); err != nil {
			return err
		}
		debug.FreeOSMemory()
		program := data["program.wasm"]
		if program == nil {
			return fmt.Errorf("linker did not write output")
		}
		if req.BuildOnly {
			return nil
		}
		return execute(ctx, program.Data, data, append([]string{"program"}, req.Args...), req.Stdin, out, false)
	default:
		return runExtra(ctx, base, req, out, data)
	}
}

var slot = make(chan struct{}, 1)

func evaluate(ctx context.Context, base fs.FS, req Request, timeout time.Duration) (result Result) {
	select {
	case slot <- struct{}{}:
		defer func() { debug.FreeOSMemory(); <-slot }()
	case <-ctx.Done():
		return Result{Code: 130, Output: "cancelled\n"}
	}
	debug.SetMemoryLimit(950 << 20)
	runtime.GOMAXPROCS(2)
	defer func() {
		if e := recover(); e != nil {
			result = Result{Code: 125, Output: fmt.Sprintf("runtime error: %v\n", e)}
		}
	}()
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	out := &capture{stop: cancel, console: req.console, interactive: req.Interactive}
	if req.LiveRoot != "" {
		volume, e := openVolume(req.LiveRoot)
		if e != nil || req.Writable {
			if volume != nil {
				volume.close()
			}
			return Result{Code: 125, Output: "invalid live project authorization\n"}
		}
		defer volume.close()
		out.live = volume
	} else if req.Writable {
		out.writes = newOverlay()
	}
	err := run(ctx, base, req, out)
	result.Output = out.String()
	var exit *wsys.ExitError
	switch {
	case out.truncated:
		result.Code = 125
		result.Output += "\n[output limit exceeded]\n"
	case ctx.Err() == context.DeadlineExceeded:
		result.Code = 124
		result.Output += "\n[time limit exceeded]\n"
	case ctx.Err() != nil:
		result.Code = 130
		result.Output += "\n[cancelled]\n"
	case errors.As(err, &exit):
		result.Code = int(exit.ExitCode())
	case err != nil:
		result.Code = 125
		result.Output += "\n" + err.Error() + "\n"
	}
	if result.Code == 0 && out.writes != nil {
		changed, err := out.writes.changes(req.Files)
		if err != nil {
			result.Code = 125
			result.Output += "\n" + err.Error() + "\n"
		} else {
			result.Changes = changed
		}
	}
	return
}

func main() {}

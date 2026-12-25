package main

import (
	"compress/gzip"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"io/fs"
	"path"
	"runtime/debug"
	"strings"
	"testing/fstest"
)

func runExtra(ctx context.Context, base fs.FS, req Request, out *capture, data fstest.MapFS) error {
	switch req.Language {
	case "swift", "objc", "objcpp":
		return runFrontend(ctx, base, req, out, data)
	case "node":
		return runNode(ctx, base, req, out, data)
	case "rust":
		edition := "2021"
		if path.Base(req.Entry) == "Cargo.toml" {
			var e error
			if edition, e = cargoProject(&req, data); e != nil {
				return e
			}
		}
		if err := unpack(base, "rustlibs.tar.gz", data); err != nil {
			return err
		}
		binary, err := fs.ReadFile(base, "miri.wasm")
		if err != nil {
			return err
		}
		args := []string{"miri", "--sysroot", "/sysroot", req.Entry, "--target", "x86_64-unknown-linux-gnu", "--edition", edition, "-Zmiri-ignore-leaks", "--color=never", "--"}
		return execute(ctx, binary, data, append(args, req.Args...), req.Stdin, out, false)
	case "go":
		target := "/" + req.Entry
		if path.Base(req.Entry) == "go.mod" {
			var e error
			if target, e = goProject(&req, data); e != nil {
				return e
			}
		}
		binary, err := fs.ReadFile(base, "go.wasm")
		if err != nil {
			return err
		}
		return execute(ctx, binary, data, append([]string{"go", target}, req.Args...), req.Stdin, out, false)
	}
	return fmt.Errorf("unsupported language: %s", req.Language)
}

func frontend(ctx context.Context, base fs.FS, name string, data fstest.MapFS, args []string, out *capture) error {
	f, e := base.Open(name)
	if e != nil {
		return e
	}
	defer f.Close()
	z, e := gzip.NewReader(f)
	if e != nil {
		return e
	}
	defer z.Close()
	b, e := io.ReadAll(z)
	if e != nil {
		return e
	}
	return execute(ctx, b, data, args, "", out, true)
}

func runFrontend(ctx context.Context, base fs.FS, req Request, out *capture, data fstest.MapFS) error {
	var compiler, linker string
	var args, link []string
	if req.Language == "swift" {
		var libs []swiftModule
		if path.Base(req.Entry) == "Package.swift" {
			var err error
			libs, err = swiftProject(&req)
			if err != nil {
				return err
			}
		}
		sdk := fstest.MapFS{}
		if err := unpack(base, "swift-sysroot-core.tar.gz", sdk); err != nil {
			return err
		}
		for k, f := range sdk {
			if k != "." {
				data["sysroot/"+k] = f
			}
		}
		for _, k := range []string{"sysroot", "tmp", "build", "build/module-cache"} {
			data[k] = &fstest.MapFile{Mode: fs.ModeDir | 0755}
		}
		compiler = "swift-frontend.wasm.gz"
		linker = "wasm-ld.wasm.gz"
		const lib = "/sysroot/swift/lib/swift_static"
		const wasi = "/sysroot/wasi-sysroot/lib/wasm32-wasip1"
		args = []string{"swift-frontend", "-frontend", "-c", "-primary-file", "/" + req.Entry, "-target", "wasm32-unknown-wasip1", "-disable-objc-interop", "-sdk", "/sysroot/wasi-sysroot", "-resource-dir", lib, "-use-static-resource-dir", "-module-cache-path", "/build/module-cache", "-no-color-diagnostics", "-empty-abi-descriptor", "-module-name", "main", "-o", "/program.o"}
		var objects []string
		if len(libs) > 0 {
			for _, m := range libs {
				moduleFile := "/tmp/" + m.name + ".swiftmodule"
				object := "/tmp/" + m.name + ".o"
				flags := append([]string{"swift-frontend", "-frontend", "-c", "-whole-module-optimization", "-parse-as-library", "-I", "/tmp"}, args[5:len(args)-4]...)
				flags = append(flags, "-module-name", m.name, "-emit-module-path", moduleFile, "-o", object)
				for _, s := range m.inputs {
					flags = append(flags, "/"+s)
				}
				if err := frontend(ctx, base, compiler, data, flags, out); err != nil {
					return err
				}
				debug.FreeOSMemory()
				if data[moduleFile[1:]] == nil || data[object[1:]] == nil {
					return fmt.Errorf("Swift 库 %s 未生成编译产物", m.name)
				}
				objects = append(objects, object)
			}
			args = append(args, "-I", "/tmp")
		}
		if len(req.Sources) > 0 || hasMainAttribute(string(data[req.Entry].Data)) {
			inputs := []string{"-whole-module-optimization", "/" + req.Entry}
			if path.Base(req.Entry) != "main.swift" || hasMainAttribute(string(data[req.Entry].Data)) {
				inputs = append(inputs, "-parse-as-library")
			}
			for _, source := range req.Sources {
				inputs = append(inputs, "/"+source)
			}
			args = append(append(args[:3:3], inputs...), args[5:]...)
		}
		link = []string{"wasm-ld", "-m", "wasm32", "-L" + lib + "/wasi", "-L" + wasi, wasi + "/crt1-command.o", lib + "/wasi/wasm32/swiftrt.o", "/program.o", "-lswiftSwiftOnoneSupport", "-lswiftCore", "-lswift_Concurrency", "-lswift_StringProcessing", "-lswift_RegexParser", "-ldl", "-lc++", "-lc++abi", "-lm", "-lwasi-emulated-mman", "-lwasi-emulated-signal", "-lwasi-emulated-process-clocks", "--threads=1", "--global-base=4096", "--table-base=4096", "-z", "stack-size=131072", "-lc", lib + "/clang/lib/wasip1/libclang_rt.builtins-wasm32.a", "-o", "/program.wasm"}
		link = append(link, objects...)
	} else {
		if err := unpack(base, "objc-sys.tar.gz", data); err != nil {
			return err
		}
		headers, err := fs.ReadFile(base, "objc-headers.json")
		if err != nil {
			return err
		}
		var h map[string]string
		if err = json.Unmarshal(headers, &h); err != nil {
			return err
		}
		for k, v := range h {
			data[k] = &fstest.MapFile{Data: []byte(v)}
		}
		archive, err := fs.ReadFile(base, "objc-lib.a")
		if err != nil {
			return err
		}
		data["libobjc.a"] = &fstest.MapFile{Data: archive}
		compiler = "objc-clang.gz"
		linker = "objc-lld.gz"
		lang := "objective-c"
		args = []string{"clang", "-cc1", "-triple", "wasm32-wasi", "-emit-obj", "-disable-free", "-isysroot", "/", "-resource-dir", "/lib/clang/22"}
		if req.Language == "objcpp" {
			lang = "objective-c++"
			args = append(args, "-internal-isystem", "/include/c++/v1")
		}
		args = append(args, "-internal-isystem", "/lib/clang/22/include", "-internal-isystem", "/include/wasm32-wasi", "-internal-isystem", "/include", "-I/", "-ferror-limit", "5", "-O1", "-o", "/program.o", "-x", lang, "-fobjc-runtime=gnustep-2.0", "-fblocks", "/"+req.Entry)
		src := string(data[req.Entry].Data)
		if strings.Contains(src, "@implementation") {
			data["sauger_ctor.c"] = &fstest.MapFile{Data: []byte("\nextern void sauger_load(void) __asm__(\".objcv2_load_function\") __attribute__((weak));\n__attribute__((constructor)) static void sauger_ctor(void) { if (sauger_load) sauger_load(); }\n")}
		}
		if data["sauger_ctor.c"] != nil && strings.Contains(src, "@implementation") {
			ctor := []string{"clang", "-cc1", "-triple", "wasm32-wasi", "-emit-obj", "-disable-free", "-o", "/program.o", "-x", "c", "/sauger_ctor.c"}
			if err := frontend(ctx, base, compiler, data, ctor, out); err != nil {
				return err
			}
			if data["program.o"] == nil {
				return fmt.Errorf("constructor compilation failed")
			}
			data["ctor.o"] = data["program.o"]
			delete(data, "program.o")
			debug.FreeOSMemory()
		}
		link = []string{"wasm-ld", "--export-dynamic", "--gc-sections", "--threads=1", "-z", "stack-size=1048576", "-L/lib/wasm32-wasi/noeh", "-L/lib/wasm32-wasi", "/lib/wasm32-wasi/crt1.o", "/program.o", "/libobjc.a", "-lwasi-emulated-mman", "-lc", "-lc++", "-lc++abi", "-lm", "-L/lib/clang/22/lib/wasi", "-lclang_rt.builtins-wasm32", "-o", "/program.wasm"}
	}
	if data["ctor.o"] != nil {
		link = append(link, "/ctor.o")
	}
	if err := frontend(ctx, base, compiler, data, args, out); err != nil {
		return err
	}
	debug.FreeOSMemory()
	if data["program.o"] == nil {
		return fmt.Errorf("compiler produced no output")
	}
	if err := frontend(ctx, base, linker, data, link, out); err != nil {
		return err
	}
	debug.FreeOSMemory()
	if data["program.wasm"] == nil {
		return fmt.Errorf("linker produced no output")
	}
	return execute(ctx, data["program.wasm"].Data, data, append([]string{"program"}, req.Args...), req.Stdin, out, false)
}

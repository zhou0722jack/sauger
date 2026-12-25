package main

import (
	"archive/tar"
	"compress/gzip"
	"crypto/sha256"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
)

// Trust only the same pinned archives as ci/extra-languages.py. No package
// manager, package scripts or native executables are involved.
func toolchainVersion(kind string) string {
	switch kind {
	case "swift":
		return "b1cce23311377901d09df9737b6e0f55293ee44313180b41113bfbf03764a437"
	case "objc":
		return "a6f2d6b79dd938c52f12b8daa2a08f71494445eba24accdcc2e06d2bd49e0ec3"
	case "rust":
		return "fd80c81ec74ea3d1393a196c164a874be5471d5f4aaa6d1ac2d54e6702696625"
	}
	return ""
}

type component struct{ member, name, hash string }

var packs = map[string][]component{
	"swift": {
		{"toolchain/swift-frontend.wasm.gz", "swift-frontend.wasm.gz", "e0a1adc961d9ce9d396fd57a113046cfbe475f51af292b20ed042d7c13e85194"},
		{"toolchain/swift-sysroot-core.tar.gz", "swift-sysroot-core.tar.gz", "92be8bfe12128b07bce73c0afa540aa8247ff93c2d35508af6646cd29f5d981a"},
		{"toolchain/wasm-ld.wasm.gz", "wasm-ld.wasm.gz", "773a938c2b7a39de30780e3bd57b109b55e8b6da394c4c4dc8933f331ab5fcb1"},
	},
	"objc": {
		{"assets/bin/clang.wasm.gz", "objc-clang.gz", "b1174438d9a67b7ff11e623541b9a0572c024a9e798084b9b021dd9da2da0874"},
		{"assets/bin/lld.wasm.gz", "objc-lld.gz", "f842a9b5df3c6d326f0260bfd313c11c2e22bc8b8ae0387deede9a4af55779cd"},
		{"assets/bin/sysroot.tar.gz", "objc-sys.tar.gz", "195e8083bace1baf86014f134a210db354cd77825988eaac7d262161cf496c4f"},
		{"assets/objective-c/headers.json", "objc-headers.json", "64bf5a09feffa612e6f82cfc52f3d6a9c5e4fc3064c3824c24aeea59cb544d8e"},
		{"assets/objective-c/libobjc.a", "objc-lib.a", "1dde20d4ce78eed271ab725062ef25f1923b20d51384943c9b8f7177eb1fc2d9"},
	},
	"rust": {
		{"bin/miri.opt.1718474653.wasm", "miri.wasm", "f798916b905aa271292b124e3afceaf4d9f0109a29d2aeb8b027e0d0616f24a5"},
		{"", "rustlibs.tar.gz", "9d41378158a2546c992cfddc03094e4e8774a73c8ed20edc59c6f178e2f77b51"},
	},
}

func checkAsset(file, expected string) error {
	st, err := os.Lstat(file)
	if err != nil {
		return err
	}
	if !st.Mode().IsRegular() || st.Size() > 128<<20 {
		return fmt.Errorf("invalid resource")
	}
	f, err := os.Open(file)
	if err != nil {
		return err
	}
	defer f.Close()
	hash := sha256.New()
	if _, err = io.Copy(hash, f); err != nil {
		return err
	}
	if fmt.Sprintf("%x", hash.Sum(nil)) != expected {
		return fmt.Errorf("checksum mismatch: %s %x", filepath.Base(file), hash.Sum(nil))
	}
	return nil
}

func verifyToolchain(kind, dest string) error {
	if len(packs[kind]) == 0 {
		return fmt.Errorf("unknown toolchain")
	}
	info, err := os.Lstat(dest)
	if err != nil {
		return err
	}
	if !info.IsDir() {
		return fmt.Errorf("invalid toolchain path")
	}
	for _, p := range packs[kind] {
		if err := checkAsset(filepath.Join(dest, p.name), p.hash); err != nil {
			return err
		}
	}
	return nil
}

func installToolchain(kind, archive, dest string) error {
	if len(packs[kind]) == 0 {
		return fmt.Errorf("unknown toolchain")
	}
	if err := checkAsset(archive, toolchainVersion(kind)); err != nil {
		return err
	}
	temp, err := os.MkdirTemp(filepath.Dir(dest), ".install-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(temp)
	if err = extractPack(kind, archive, temp); err != nil {
		return err
	}
	if err = verifyToolchain(kind, temp); err != nil {
		return err
	}
	if _, err = os.Lstat(dest); !os.IsNotExist(err) {
		return fmt.Errorf("destination already exists")
	}
	return os.Rename(temp, dest)
}

func extractPack(kind, archive, dest string) error {
	file, err := os.Open(archive)
	if err != nil {
		return err
	}
	defer file.Close()
	gz, err := gzip.NewReader(file)
	if err != nil {
		return err
	}
	defer gz.Close()
	tr := tar.NewReader(io.LimitReader(gz, 768<<20))
	var libs *tar.Writer
	var zipped *gzip.Writer
	if kind == "rust" {
		out, err := os.OpenFile(filepath.Join(dest, "rustlibs.tar.gz"), os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
		if err != nil {
			return err
		}
		defer out.Close()
		zipped, _ = gzip.NewWriterLevel(out, gzip.BestSpeed)
		libs = tar.NewWriter(zipped)
	}
	for {
		h, err := tr.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			return err
		}
		if h.Typeflag != tar.TypeReg {
			continue
		}
		if libs != nil && strings.HasPrefix(h.Name, "package/lib/rustlib/") &&
			(strings.HasSuffix(h.Name, ".rlib") || strings.HasSuffix(h.Name, ".so")) && fs.ValidPath(h.Name) {
			name := "sysroot/" + strings.TrimPrefix(h.Name, "package/")
			if err = libs.WriteHeader(&tar.Header{Name: name, Mode: 0644, Size: h.Size}); err != nil {
				return err
			}
			if _, err = io.CopyN(libs, tr, h.Size); err != nil {
				return err
			}
			continue
		}
		for _, p := range packs[kind] {
			if p.member == "" || h.Name != "package/"+p.member {
				continue
			}
			out, err := os.OpenFile(filepath.Join(dest, p.name), os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
			if err != nil {
				return err
			}
			_, err = io.CopyN(out, tr, h.Size)
			closeErr := out.Close()
			if err != nil {
				return err
			}
			if closeErr != nil {
				return closeErr
			}
		}
	}
	if libs != nil {
		if err = libs.Close(); err != nil {
			return err
		}
		return zipped.Close()
	}
	return nil
}

package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestInvalidToolchain(t *testing.T) {
	root := t.TempDir()
	archive := filepath.Join(root, "broken.tgz")
	dest := filepath.Join(root, "installed")
	if err := os.WriteFile(archive, []byte("corrupt"), 0600); err != nil {
		t.Fatal(err)
	}
	if installToolchain("swift", archive, dest) == nil {
		t.Fatal("accepted corrupt download")
	}
	if _, err := os.Stat(dest); !os.IsNotExist(err) {
		t.Fatal("partial installation survived")
	}
}

func installedPack(t *testing.T, kind string) string {
	t.Helper()
	archive := map[string]string{"rust": "wasm-rustc-0.1.0.tgz", "swift": "swift-wasm-0.1.0.tgz", "objc": "clang-wasm-0.3.0.tgz"}[kind]
	dir := os.Getenv("SAUGER_ARCHIVES")
	if archive == "" || dir == "" {
		return os.Getenv("SAUGER_LANGS")
	}
	dest := filepath.Join(t.TempDir(), kind)
	if err := installToolchain(kind, filepath.Join(dir, archive), dest); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if err := os.WriteFile(filepath.Join(dest, packs[kind][0].name), []byte("oops"), 0600); err != nil {
			t.Fatal(err)
		}
		if verifyToolchain(kind, dest) == nil {
			t.Fatal("accepted modified installation")
		}
	})
	return dest
}

func TestInstallPacks(t *testing.T) {
	if os.Getenv("SAUGER_ARCHIVES") == "" {
		t.Skip("SAUGER_ARCHIVES is unset")
	}
	for _, kind := range []string{"swift", "objc", "rust"} {
		t.Run(kind, func(t *testing.T) { installedPack(t, kind) })
	}
}

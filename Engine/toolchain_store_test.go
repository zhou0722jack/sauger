package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestPackStoreBoundaries(t *testing.T) {
	var s packStore
	if s.configure(".") || s.manage("swift", "check", "") != -1 {
		t.Fatal("accepted an uninitialized installation root")
	}
	if !s.configure(t.TempDir()) {
		t.Fatal("failed to register storage")
	}
	for _, bad := range []string{"", "../swift", ".", "go", "objcpp", "objc/x"} {
		if s.manage(bad, "remove", "") != -1 {
			t.Fatalf("accepted non-canonical toolchain %q", bad)
		}
	}
	if packLanguage("objcpp") != "objc" || packLanguage("go") != "" ||
		s.manage("objc", "check", "") != 0 {
		t.Fatal("incorrect language mapping or initial state")
	}
	s.mu.RLock()
	if s.manage("swift", "remove", "") != -3 {
		t.Fatal("removed toolchain during execution")
	}
	s.mu.RUnlock()
	if err := os.Mkdir(filepath.Join(s.root, "swift"), 0700); err != nil {
		t.Fatal(err)
	}
	if s.manage("swift", "check", "") != -2 || s.manage("swift", "remove", "") != 0 {
		t.Fatal("incorrect corruption detection or cleanup")
	}
}

func TestPackStoreOfflineUse(t *testing.T) {
	dir := os.Getenv("SAUGER_ARCHIVES")
	if dir == "" {
		t.Skip("SAUGER_ARCHIVES is unset")
	}
	var s, relaunched packStore
	base := t.TempDir()
	archive := filepath.Join(dir, "clang-wasm-0.3.0.tgz")
	if !s.configure(base) || s.manage("objc", "install", archive) != 1 {
		t.Fatal("install failed")
	}
	if !relaunched.configure(base) || relaunched.manage("objc", "check", "") != 1 {
		t.Fatal("offline copy not found after restart")
	}
	root, issue := relaunched.runtimeFS(packLanguage("objcpp"))
	if issue != "" {
		t.Fatal(issue)
	}
	file, err := root.Open("objc-headers.json")
	if err != nil {
		t.Fatal(err)
	}
	file.Close()
	if relaunched.manage("objc", "remove", "") != 0 || s.manage("objc", "check", "") != 0 {
		t.Fatal("failed to remove installed toolchain")
	}
}

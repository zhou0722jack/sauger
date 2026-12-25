package main

import (
	"io/fs"
	"os"
	"path/filepath"
	"sync"
)

type packStore struct {
	mu   sync.RWMutex
	root string
}

func packLanguage(language string) string {
	switch language {
	case "swift", "rust", "objc":
		return language
	case "objcpp":
		return "objc"
	}
	return ""
}

func privateDirectory(path string) bool {
	info, err := os.Lstat(path)
	return err == nil && info.IsDir()
}

func (s *packStore) configure(path string) bool {
	if !filepath.IsAbs(path) || !privateDirectory(path) || !s.mu.TryLock() {
		return false
	}
	defer s.mu.Unlock()
	s.root = path
	return true
}

// Verify every time before running, including the first invocation after a
// restart. These directories are only available to the trusted host loader.
// Caller holds the read or write lock.
func (s *packStore) runtimeFS(kind string) (fs.FS, string) {
	if kind == "" || kind != packLanguage(kind) || !privateDirectory(s.root) {
		return nil, "工具链目录不可用，请在设置中检查开发工具链"
	}
	dest := filepath.Join(s.root, kind)
	if !privateDirectory(dest) {
		return nil, "请先在「设置 → 开发工具链」下载对应语言资源"
	}
	if err := verifyToolchain(kind, dest); err != nil {
		return nil, "离线工具链校验失败，请在「设置 → 开发工具链」重新下载"
	}
	return os.DirFS(dest), ""
}

// Values shared with Toolchains.swift. Only a fixed kind can select an
// installation. Project paths and user-provided filenames are never accepted.
func (s *packStore) manage(kind, action, archive string) int {
	if kind == "" || kind != packLanguage(kind) {
		return -1
	}
	if action == "check" {
		s.mu.RLock()
		defer s.mu.RUnlock()
		if !privateDirectory(s.root) {
			return -1
		}
		if _, err := os.Lstat(filepath.Join(s.root, kind)); os.IsNotExist(err) {
			return 0
		}
		if _, issue := s.runtimeFS(kind); issue != "" {
			return -2
		}
		return 1
	}
	if !s.mu.TryLock() {
		return -3
	}
	defer s.mu.Unlock()
	if !privateDirectory(s.root) {
		return -1
	}
	dest := filepath.Join(s.root, kind)
	switch action {
	case "remove":
		if os.RemoveAll(dest) != nil {
			return -4
		}
	case "install":
		// Never discard a valid offline copy. A failed install may be retried.
		if _, issue := s.runtimeFS(kind); issue == "" {
			return 1
		}
		if !filepath.IsAbs(archive) || os.RemoveAll(dest) != nil ||
			installToolchain(kind, archive, dest) != nil {
			return -4
		}
		if _, issue := s.runtimeFS(kind); issue != "" {
			return -2
		}
		return 1
	default:
		return -1
	}
	return 0
}

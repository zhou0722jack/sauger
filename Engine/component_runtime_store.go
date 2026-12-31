package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"sync"
)

const (
	componentRuntimeMaxAssetBytes  int64 = 256 << 20 // 256 MiB per WASI binary / sysroot
	componentFrontendMaxAssetBytes int64 = 8 << 20   // 8 MiB per frontend JS asset
	componentMaxRuntimeEntries           = 32
)

const liteMissingFrontendMessage = "当前轻量化版本未内置 Vue/React 预览组件，请前往「设置 → 组件中心」导入 Vue/React 预览组件包（ZIP）后再预览。"

var requiredFrontendAssetNames = []string{
	"compiler.js",
	"vue.js",
	"react.js",
	"jsx.js",
	"dom.js",
}

type componentRuntimeManifest struct {
	Runtimes    []componentRuntimeSpec `json:"runtimes"`
	FrontendDir string                 `json:"frontend_dir"`
}

type componentRuntimeSpec struct {
	Language   string            `json:"language"`
	Directory  string            `json:"directory"`
	Wasm       string            `json:"wasm"`
	Sysroot    string            `json:"sysroot,omitempty"`
	LinkerWasm string            `json:"linker_wasm,omitempty"`
	Extras     map[string]string `json:"extras,omitempty"`
}

type mappedAssetEntry struct {
	relPath  string
	maxBytes int64
}

// mappedAssetFS presents a fixed allowlist of validated files inside a trusted
// component directory under the virtual names expected by runtime.go / extra.go / frontend.go.
type mappedAssetFS struct {
	canonicalDir string
	files        map[string]mappedAssetEntry
}

func (m *mappedAssetFS) openValidated(name string) (*os.File, int64, error) {
	entry, ok := m.files[name]
	if !ok {
		return nil, 0, &fs.PathError{Op: "open", Path: name, Err: fs.ErrNotExist}
	}
	fullPath, err := validateFileInDirectory(m.canonicalDir, entry.relPath, entry.maxBytes)
	if err != nil {
		return nil, 0, &fs.PathError{Op: "open", Path: name, Err: err}
	}
	f, err := os.Open(fullPath)
	if err != nil {
		return nil, 0, err
	}
	st, err := f.Stat()
	if err != nil || !st.Mode().IsRegular() || st.Size() <= 0 || st.Size() > entry.maxBytes {
		f.Close()
		return nil, 0, &fs.PathError{Op: "open", Path: name, Err: errors.New("component asset changed or exceeds size limit")}
	}
	return f, entry.maxBytes, nil
}

func (m *mappedAssetFS) Open(name string) (fs.File, error) {
	f, _, err := m.openValidated(name)
	if err != nil {
		return nil, err
	}
	return f, nil
}

func (m *mappedAssetFS) ReadFile(name string) ([]byte, error) {
	f, maxBytes, err := m.openValidated(name)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	data, err := io.ReadAll(io.LimitReader(f, maxBytes+1))
	if err != nil {
		return nil, err
	}
	if int64(len(data)) > maxBytes {
		return nil, &fs.PathError{Op: "read", Path: name, Err: errors.New("component asset exceeds size limit")}
	}
	return data, nil
}

type missingFrontendFS struct {
	message string
}

func (m missingFrontendFS) Open(name string) (fs.File, error) {
	return nil, errors.New(m.message)
}

func (m missingFrontendFS) ReadFile(name string) ([]byte, error) {
	return nil, errors.New(m.message)
}

type componentRuntimeStore struct {
	mu          sync.RWMutex
	runtimes    map[string]*mappedAssetFS
	frontend    *mappedAssetFS
	frontendDir string
}

var componentRuntimes componentRuntimeStore

func canonicalRuntimeLanguage(lang string) string {
	switch strings.ToLower(strings.TrimSpace(lang)) {
	case "python", "python3", "unittest":
		return "python"
	case "js", "javascript", "qjs", "quickjs", "node":
		return "js"
	case "go", "golang":
		return "go"
	case "c":
		return "c"
	case "cpp", "c++", "cxx":
		return "cpp"
	case "swift":
		return "swift"
	case "rust", "rs":
		return "rust"
	case "objc", "objective-c":
		return "objc"
	case "objcpp", "objective-c++":
		return "objcpp"
	default:
		return ""
	}
}

func languageDisplayName(lang string) string {
	switch strings.ToLower(strings.TrimSpace(lang)) {
	case "python", "python3", "unittest":
		return "Python"
	case "js", "javascript", "qjs", "quickjs":
		return "JavaScript"
	case "node":
		return "Node.js / QuickJS"
	case "go", "golang":
		return "Go"
	case "c":
		return "C"
	case "cpp", "c++", "cxx":
		return "C++"
	case "swift":
		return "Swift"
	case "rust", "rs":
		return "Rust"
	case "objc", "objective-c":
		return "Objective-C"
	case "objcpp", "objective-c++":
		return "Objective-C++"
	default:
		return lang
	}
}

func liteMissingRuntimeMessage(lang string) string {
	return fmt.Sprintf("当前轻量化版本未内置「%s」运行组件，请前往「设置 → 组件中心」导入对应组件包（ZIP）后再运行。", languageDisplayName(lang))
}

func validateCleanRelativePath(raw string) (string, error) {
	if raw == "" || strings.ContainsAny(raw, "\\:\x00") || strings.HasPrefix(raw, "/") || strings.HasSuffix(raw, "/") {
		return "", fmt.Errorf("invalid relative path: %q", raw)
	}
	if !fs.ValidPath(raw) {
		return "", fmt.Errorf("invalid relative path: %q", raw)
	}
	parts := strings.Split(raw, "/")
	for _, p := range parts {
		if p == "" || p == "." || p == ".." {
			return "", fmt.Errorf("path traversal rejected: %q", raw)
		}
	}
	return raw, nil
}

func validateRealDirectory(dir string) (string, error) {
	if strings.TrimSpace(dir) == "" || strings.ContainsRune(dir, 0) || !filepath.IsAbs(dir) {
		return "", fmt.Errorf("directory must be an absolute path: %q", dir)
	}
	info, err := os.Lstat(dir)
	if err != nil {
		return "", fmt.Errorf("directory unavailable: %w", err)
	}
	if info.Mode()&os.ModeSymlink != 0 || !info.IsDir() {
		return "", fmt.Errorf("directory must be a real directory (symlinks rejected): %q", dir)
	}
	canonical, err := filepath.EvalSymlinks(dir)
	if err != nil {
		return "", fmt.Errorf("failed to resolve directory: %w", err)
	}
	canonInfo, err := os.Lstat(canonical)
	if err != nil || !canonInfo.IsDir() {
		return "", fmt.Errorf("resolved path is not a directory: %q", dir)
	}
	return filepath.Clean(canonical), nil
}

func validateFileInDirectory(canonicalDir, relPath string, maxBytes int64) (string, error) {
	cleanRel, err := validateCleanRelativePath(relPath)
	if err != nil {
		return "", err
	}
	cur := canonicalDir
	for _, seg := range strings.Split(cleanRel, "/") {
		cur = filepath.Join(cur, seg)
		st, err := os.Lstat(cur)
		if err != nil {
			return "", fmt.Errorf("component file unavailable (%s): %w", cleanRel, err)
		}
		if st.Mode()&os.ModeSymlink != 0 {
			return "", fmt.Errorf("symlink rejected in component path: %s", cleanRel)
		}
	}
	finalInfo, err := os.Lstat(cur)
	if err != nil {
		return "", err
	}
	if !finalInfo.Mode().IsRegular() {
		return "", fmt.Errorf("component asset must be a regular file: %s", cleanRel)
	}
	if finalInfo.Size() <= 0 || finalInfo.Size() > maxBytes {
		return "", fmt.Errorf("component asset size out of range (%d bytes): %s", finalInfo.Size(), cleanRel)
	}
	resolved, err := filepath.EvalSymlinks(cur)
	if err != nil {
		return "", err
	}
	prefix := canonicalDir
	if !strings.HasSuffix(prefix, string(filepath.Separator)) {
		prefix += string(filepath.Separator)
	}
	if !strings.HasPrefix(filepath.Clean(resolved), prefix) {
		return "", fmt.Errorf("component asset escaped directory boundary: %s", cleanRel)
	}
	return cur, nil
}

func buildRuntimeAssetFS(lang string, spec componentRuntimeSpec) (*mappedAssetFS, error) {
	canonicalDir, err := validateRealDirectory(spec.Directory)
	if err != nil {
		return nil, err
	}
	if strings.TrimSpace(spec.Wasm) == "" {
		return nil, fmt.Errorf("runtime %s missing wasm path", lang)
	}
	files := map[string]mappedAssetEntry{}
	addFile := func(virtualName, relPath string) error {
		if strings.TrimSpace(relPath) == "" {
			return nil
		}
		if _, err := validateFileInDirectory(canonicalDir, relPath, componentRuntimeMaxAssetBytes); err != nil {
			return err
		}
		files[virtualName] = mappedAssetEntry{relPath: relPath, maxBytes: componentRuntimeMaxAssetBytes}
		return nil
	}

	switch lang {
	case "python":
		if err := addFile("python-3.11.3.wasm", spec.Wasm); err != nil {
			return nil, err
		}
		if err := addFile("python-3.11.3.tar.gz", spec.Sysroot); err != nil {
			return nil, err
		}
	case "js":
		if err := addFile("wasmedge_quickjs.wasm", spec.Wasm); err != nil {
			return nil, err
		}
	case "go":
		if err := addFile("go.wasm", spec.Wasm); err != nil {
			return nil, err
		}
	case "c", "cpp":
		if err := addFile("clang.wasm", spec.Wasm); err != nil {
			return nil, err
		}
		if err := addFile("wasm-ld.wasm", spec.LinkerWasm); err != nil {
			return nil, err
		}
		if err := addFile("clang-fs.tar.gz", spec.Sysroot); err != nil {
			return nil, err
		}
	case "swift":
		if err := addFile("swift-frontend.wasm.gz", spec.Wasm); err != nil {
			return nil, err
		}
		if err := addFile("wasm-ld.wasm.gz", spec.LinkerWasm); err != nil {
			return nil, err
		}
		if err := addFile("swift-sysroot-core.tar.gz", spec.Sysroot); err != nil {
			return nil, err
		}
	case "rust":
		if err := addFile("miri.wasm", spec.Wasm); err != nil {
			return nil, err
		}
		if err := addFile("rustlibs.tar.gz", spec.Sysroot); err != nil {
			return nil, err
		}
	case "objc", "objcpp":
		if err := addFile("objc-clang.gz", spec.Wasm); err != nil {
			return nil, err
		}
		if err := addFile("objc-lld.gz", spec.LinkerWasm); err != nil {
			return nil, err
		}
		if err := addFile("objc-sys.tar.gz", spec.Sysroot); err != nil {
			return nil, err
		}
		for virtualName, candidates := range map[string][]string{
			"objc-headers.json": {"objc-headers.json", "sysroot/objc-headers.json", "objective-c/headers.json"},
			"objc-lib.a":        {"objc-lib.a", "sysroot/objc-lib.a", "objective-c/libobjc.a"},
		} {
			if explicit := spec.Extras[virtualName]; explicit != "" {
				if err := addFile(virtualName, explicit); err != nil {
					return nil, err
				}
				continue
			}
			for _, candidate := range candidates {
				if _, err := validateFileInDirectory(canonicalDir, candidate, componentRuntimeMaxAssetBytes); err == nil {
					files[virtualName] = mappedAssetEntry{relPath: candidate, maxBytes: componentRuntimeMaxAssetBytes}
					break
				}
			}
		}
	default:
		return nil, fmt.Errorf("unsupported component runtime language: %q", spec.Language)
	}

	for virtualName, relPath := range spec.Extras {
		if _, exists := files[virtualName]; exists {
			continue
		}
		if _, err := validateCleanRelativePath(virtualName); err != nil {
			return nil, err
		}
		if err := addFile(virtualName, relPath); err != nil {
			return nil, err
		}
	}

	return &mappedAssetFS{
		canonicalDir: canonicalDir,
		files:        files,
	}, nil
}

func buildFrontendAssetFS(dir string) (*mappedAssetFS, error) {
	canonicalDir, err := validateRealDirectory(dir)
	if err != nil {
		return nil, err
	}
	files := make(map[string]mappedAssetEntry, len(requiredFrontendAssetNames))
	for _, leaf := range requiredFrontendAssetNames {
		if _, err := validateFileInDirectory(canonicalDir, leaf, componentFrontendMaxAssetBytes); err != nil {
			return nil, fmt.Errorf("invalid frontend asset %s: %w", leaf, err)
		}
		files["assets/frontend/"+leaf] = mappedAssetEntry{
			relPath:  leaf,
			maxBytes: componentFrontendMaxAssetBytes,
		}
	}
	return &mappedAssetFS{
		canonicalDir: canonicalDir,
		files:        files,
	}, nil
}

func (s *componentRuntimeStore) syncJSON(manifestJSON string) error {
	var manifest componentRuntimeManifest
	if err := json.Unmarshal([]byte(manifestJSON), &manifest); err != nil {
		return fmt.Errorf("invalid component runtime manifest JSON: %w", err)
	}
	if len(manifest.Runtimes) > componentMaxRuntimeEntries {
		return fmt.Errorf("too many runtime entries (%d > %d)", len(manifest.Runtimes), componentMaxRuntimeEntries)
	}

	nextRuntimes := make(map[string]*mappedAssetFS, len(manifest.Runtimes))
	for _, spec := range manifest.Runtimes {
		lang := canonicalRuntimeLanguage(spec.Language)
		if lang == "" {
			return fmt.Errorf("unsupported runtime language: %q", spec.Language)
		}
		mapped, err := buildRuntimeAssetFS(lang, spec)
		if err != nil {
			return err
		}
		nextRuntimes[lang] = mapped
	}

	var nextFrontend *mappedAssetFS
	nextFrontendDir := strings.TrimSpace(manifest.FrontendDir)
	if nextFrontendDir != "" {
		mapped, err := buildFrontendAssetFS(nextFrontendDir)
		if err != nil {
			return err
		}
		nextFrontend = mapped
	}

	s.mu.Lock()
	s.runtimes = nextRuntimes
	s.frontend = nextFrontend
	s.frontendDir = nextFrontendDir
	s.mu.Unlock()
	return nil
}

func (s *componentRuntimeStore) clear() {
	s.mu.Lock()
	s.runtimes = nil
	s.frontend = nil
	s.frontendDir = ""
	s.mu.Unlock()
}

func (s *componentRuntimeStore) lookupRuntime(lang string) *mappedAssetFS {
	canonical := canonicalRuntimeLanguage(lang)
	if canonical == "" {
		return nil
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	if fs, ok := s.runtimes[canonical]; ok && fs != nil {
		return fs
	}
	if canonical == "objcpp" {
		if fs, ok := s.runtimes["objc"]; ok && fs != nil {
			return fs
		}
	}
	return nil
}

func (s *componentRuntimeStore) lookupFrontend() *mappedAssetFS {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.frontend
}

// resolveRuntimeFS selects the asset filesystem for executing a language request:
//  1. Active external component synced via sg_component_runtimes_sync.
//  2. Legacy on-demand SaugerToolchains pack (swift / rust / objc / objcpp) when onDemand is enabled.
//  3. Built-in embedded assets when !liteMode.
//  4. Honest Chinese Lite missing-component error otherwise.
func (s *componentRuntimeStore) resolveRuntimeFS(
	language string,
	onDemandMode bool,
	liteMode bool,
	embeddedFS fs.FS,
	packs *packStore,
) (fs.FS, func(), string) {
	if ext := s.lookupRuntime(language); ext != nil {
		return ext, nil, ""
	}
	if kind := packLanguage(language); onDemandMode && kind != "" && packs != nil {
		packs.mu.RLock()
		root, issue := packs.runtimeFS(kind)
		if issue == "" {
			return root, packs.mu.RUnlock, ""
		}
		packs.mu.RUnlock()
		if !liteMode {
			return nil, nil, issue
		}
		return nil, nil, liteMissingRuntimeMessage(language)
	}
	if !liteMode && embeddedFS != nil {
		if sub, err := fs.Sub(embeddedFS, "assets"); err == nil {
			return sub, nil, ""
		}
	}
	return nil, nil, liteMissingRuntimeMessage(language)
}

func hasEmbeddedFrontend(embeddedLibs fs.FS) bool {
	if embeddedLibs == nil {
		return false
	}
	info, err := fs.Stat(embeddedLibs, "assets/frontend/compiler.js")
	return err == nil && info.Mode().IsRegular() && info.Size() > 0
}

func (s *componentRuntimeStore) resolveFrontendCompiler(liteMode bool, embeddedLibs fs.FS) (string, error) {
	if ext := s.lookupFrontend(); ext != nil {
		data, err := ext.ReadFile("assets/frontend/compiler.js")
		if err != nil {
			return "", err
		}
		return string(data), nil
	}
	if embeddedLibs != nil {
		if data, err := fs.ReadFile(embeddedLibs, "assets/frontend/compiler.js"); err == nil && len(data) > 0 {
			return string(data), nil
		}
	}
	if liteMode {
		return "", errors.New(liteMissingFrontendMessage)
	}
	return "", errors.New("Vue 编译器资源不可用")
}

func (s *componentRuntimeStore) resolveFrontendBuild(liteMode bool, embeddedLibs fs.FS, req frontendInput) frontendOutput {
	if ext := s.lookupFrontend(); ext != nil {
		return frontendBuild(ext, req)
	}
	if hasEmbeddedFrontend(embeddedLibs) {
		return frontendBuild(embeddedLibs, req)
	}
	if liteMode {
		return frontendBuild(missingFrontendFS{message: liteMissingFrontendMessage}, req)
	}
	return frontendBuild(missingFrontendFS{message: "前端预览运行库不可用"}, req)
}

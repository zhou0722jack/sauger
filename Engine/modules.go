package main

import (
	"fmt"
	"io/fs"
	"path"
	"regexp"
	"sort"
	"strings"
	"testing/fstest"
)

// A project is evaluated strictly from the guest's source snapshot. Never
// execute a manifest, a build hook or a dependency installer on the host.
func localPath(p string) bool {
	return p != "" && p != "." && fs.ValidPath(p) && !strings.ContainsAny(p, "\\:\x00")
}
func nextArg(req *Request) string {
	if len(req.Args) == 0 {
		return ""
	}
	s := req.Args[0]
	req.Args = req.Args[1:]
	return s
}
func skipDash(req *Request) {
	if len(req.Args) > 0 && req.Args[0] == "--" {
		nextArg(req)
	}
}
func under(dir string) string {
	if dir == "." {
		return ""
	}
	return dir + "/"
}

func goProject(req *Request, data fstest.MapFS) (string, error) {
	root := path.Dir(req.Entry)
	spec := req.Files[req.Entry]
	m := regexp.MustCompile("(?m)^\\s*module\\s+\"?([^\"\\s]+)").FindStringSubmatch(spec)
	if m == nil || !localPath(m[1]) || strings.HasPrefix(m[1], ".") {
		return "", fmt.Errorf("go.mod 缺少有效 module 路径")
	}
	module := m[1]
	dir := nextArg(req)
	if dir == "" {
		dir = "."
	}
	if dir != "." && (!strings.HasPrefix(dir, "./") || !localPath(strings.TrimPrefix(dir, "./"))) {
		return "", fmt.Errorf("请使用 go run . 或 go run ./cmd/app")
	}
	target := path.Join(module, dir)
	skipDash(req)
	const src = "sauger-package/src/"
	for name := range data {
		if strings.HasPrefix(name, "sauger-package/") {
			return "", fmt.Errorf("保留路径冲突 sauger-package")
		}
	}
	aliases := 0
	mirror := func(folder, pkg string) error {
		prefix := under(folder)
		for name := range req.Files {
			if !strings.HasPrefix(name, prefix) || !strings.HasSuffix(name, ".go") || strings.HasSuffix(name, "_test.go") {
				continue
			}
			k := src + pkg + "/" + strings.TrimPrefix(name, prefix)
			if _, ok := data[k]; ok {
				return fmt.Errorf("重复模块 %s", pkg)
			}
			aliases++
			if aliases > 2048 {
				return fmt.Errorf("Go 本地映射过多")
			}
			data[k] = data[name]
		}
		return nil
	}
	if err := mirror(root, module); err != nil {
		return "", err
	}
	// Local replaces and a checked-in vendor tree are available offline.
	for _, line := range strings.Split(spec, "\n") {
		fields := strings.Fields(strings.SplitN(line, "//", 2)[0])
		if len(fields) > 0 && fields[0] == "replace" {
			fields = fields[1:]
		}
		if len(fields) < 3 {
			continue
		}
		if fields[1] != "=>" && (len(fields) < 4 || fields[2] != "=>") {
			continue
		}
		dest := fields[len(fields)-1]
		if !localPath(fields[0]) || !strings.HasPrefix(dest, "./") || !localPath(strings.TrimPrefix(dest, "./")) {
			return "", fmt.Errorf("仅支持项目内 ./ 路径的 replace")
		}
		if err := mirror(path.Join(root, dest), fields[0]); err != nil {
			return "", err
		}
	}
	mainDecl := regexp.MustCompile("(?m)^\\s*func\\s+main\\s*\\(\\s*\\)")
	mainPackage := regexp.MustCompile("(?m)^\\s*package\\s+main\\b")
	for name, v := range data {
		if path.Dir(name) == src+target && mainPackage.Match(v.Data) && mainDecl.Match(v.Data) {
			return target, nil
		}
	}
	return "", fmt.Errorf("找不到可执行 Go 包 %s 的 main() 入口", target)
}

type swiftModule struct {
	name   string
	inputs []string
}

// Accept static SwiftPM declarations only. Dynamic Package.swift expressions
// cannot be evaluated safely as configuration and are not executed.
func swiftProject(req *Request) ([]swiftModule, error) {
	dir := path.Dir(req.Entry)
	spec := regexp.MustCompile(`(?m)//[^\n]*`).ReplaceAllString(req.Files[req.Entry], "")
	if regexp.MustCompile(`\.package\s*\(|\b(exclude|resources|sources|plugins|swiftSettings|linkerSettings)\s*:`).MatchString(spec) {
		return nil, fmt.Errorf("SwiftPM 仅支持清单内的本地 Swift 目标和默认源码选择")
	}
	wanted := ""
	if len(req.Args) > 0 && req.Args[0] != "--" {
		wanted = nextArg(req)
	}
	skipDash(req)
	re := regexp.MustCompile(`\.(executableTarget|target)\s*\(\s*name\s*:\s*"([a-zA-Z_][\w-]*)"([^)]*)\)`)
	targets := map[string]string{}
	selected := ""
	for _, t := range re.FindAllStringSubmatch(spec, -1) {
		if _, ok := targets[t[2]]; ok {
			return nil, fmt.Errorf("目标名称重复 %s", t[2])
		}
		targets[t[2]] = t[3]
		if t[1] != "executableTarget" || wanted != "" && t[2] != wanted {
			continue
		}
		if selected != "" {
			return nil, fmt.Errorf("请用 swift run 目标名 选择可执行目标")
		}
		selected = t[2]
	}
	if selected == "" {
		return nil, fmt.Errorf("Package.swift 未找到匹配的 .executableTarget")
	}
	visited := map[string]bool{}
	var libs []swiftModule
	var visit func(string) error
	visit = func(name string) error {
		if done, seen := visited[name]; seen {
			if done {
				return nil
			}
			return fmt.Errorf("SwiftPM 目标循环依赖 %s", name)
		}
		visited[name] = false
		if len(visited) > 4 {
			return fmt.Errorf("本机最多编译 4 个 Swift 目标")
		}
		options, ok := targets[name]
		if !ok {
			return fmt.Errorf("找不到本地 Swift 目标 %s", name)
		}
		if strings.Contains(options, "dependencies") {
			match := regexp.MustCompile(`\bdependencies\s*:\s*\[([^\]]*)\]`).FindStringSubmatch(options)
			if match == nil {
				return fmt.Errorf("请使用本地字符串目标名作为 Swift 依赖")
			}
			for _, decl := range strings.Split(match[1], ",") {
				decl = strings.TrimSpace(decl)
				if decl == "" {
					continue
				}
				if len(decl) < 3 || decl[0] != '"' || decl[len(decl)-1] != '"' {
					return fmt.Errorf("仅支持字符串 Swift 依赖")
				}
				if err := visit(decl[1 : len(decl)-1]); err != nil {
					return err
				}
			}
		}
		folder := "Sources/" + name
		if match := regexp.MustCompile(`\bpath\s*:\s*"([^"]+)"`).FindStringSubmatch(options); match != nil {
			folder = strings.TrimPrefix(match[1], "./")
		}
		if !localPath(folder) {
			return fmt.Errorf("SwiftPM 目标路径无效")
		}
		prefix := path.Join(dir, folder) + "/"
		if len(targets) == 1 && folder == "Sources/"+name {
			// Recent swift package init --type executable can place main.swift directly in Sources/.
			hasSources := false
			for file := range req.Files {
				if strings.HasPrefix(file, prefix) && strings.HasSuffix(file, ".swift") {
					hasSources = true
					break
				}
			}
			if !hasSources {
				prefix = path.Join(dir, "Sources") + "/"
			}
		}
		var files []string
		var entry string
		for file, code := range req.Files {
			if !strings.HasPrefix(file, prefix) || !strings.HasSuffix(file, ".swift") {
				continue
			}
			if name == selected && (path.Base(file) == "main.swift" || hasMainAttribute(code)) {
				if entry != "" {
					return fmt.Errorf("目标存在多个 Swift 入口")
				}
				entry = file
			} else {
				files = append(files, file)
			}
		}
		sort.Strings(files)
		if name == selected {
			if entry == "" {
				return fmt.Errorf("目标 %s 缺少 main.swift 或 @main", name)
			}
			req.Entry, req.Sources = entry, files
		} else {
			if len(files) == 0 {
				return fmt.Errorf("Swift 库 %s 无源码", name)
			}
			libs = append(libs, swiftModule{strings.ReplaceAll(name, "-", "_"), files})
		}
		visited[name] = true
		return nil
	}
	err := visit(selected)
	return libs, err
}

var mainAttribute = regexp.MustCompile(`(?m)^\s*@main\b`)

func hasMainAttribute(code string) bool { return mainAttribute.MatchString(code) }

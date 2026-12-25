package main

import (
	"fmt"
	"path"
	"regexp"
	"sort"
	"strings"
	"testing/fstest"
)

type cargoManifest struct {
	name, edition, library string
	binaries               []cargoBin
	dependencies           map[string]string
}
type cargoBin struct{ name, file string }

var cargoID = regexp.MustCompile("^[a-zA-Z_][a-zA-Z_0-9-]*$")
var cargoPath = regexp.MustCompile("^[a-zA-Z0-9_./-]+$")
var cargoString = regexp.MustCompile("^['\"]([^'\"]+)['\"]$")
var pathDependency = regexp.MustCompile("^\\{\\s*path\\s*=\\s*['\"]([^'\"]+)['\"]\\s*,?\\s*\\}$")

// Restricted local Cargo manifest. Reject registry and build features rather
// than selecting a different version, executing scripts or fetching packages.
func parseCargo(text string) (cargoManifest, error) {
	c := cargoManifest{dependencies: map[string]string{}, edition: "2015"}
	section := ""
	for _, line := range strings.Split(text, "\n") {
		line = strings.TrimSpace(strings.SplitN(line, "#", 2)[0])
		if line == "" {
			continue
		}
		if strings.HasPrefix(line, "[") {
			section = line
			switch section {
			case "[package]", "[lib]", "[dependencies]", "[dev-dependencies]", "[profile.dev]", "[profile.release]":
			case "[[bin]]":
				c.binaries = append(c.binaries, cargoBin{})
			default:
				return c, fmt.Errorf("离线 Cargo 不支持清单段 %s", line)
			}
			continue
		}
		lhs, rhs, ok := strings.Cut(line, "=")
		if !ok {
			return c, fmt.Errorf("无法解析 Cargo.toml 字段")
		}
		key, value := strings.TrimSpace(lhs), strings.TrimSpace(rhs)
		quoted := cargoString.FindStringSubmatch(value)
		switch section {
		case "[package]":
			if key == "build" && value != "false" {
				return c, fmt.Errorf("无法运行 Cargo build.rs")
			}
			if key == "name" || key == "edition" {
				if quoted == nil {
					return c, fmt.Errorf("无效 Cargo %s", key)
				}
				if key == "name" {
					c.name = quoted[1]
				} else {
					c.edition = quoted[1]
				}
			}
		case "[dependencies]":
			match := pathDependency.FindStringSubmatch(value)
			if !cargoID.MatchString(key) || match == nil {
				return c, fmt.Errorf("依赖 %s 仅支持项目内 path 本地库，不支持 crates.io 或 Git", key)
			}
			folder := strings.TrimPrefix(match[1], "./")
			if !localPath(folder) || !cargoPath.MatchString(folder) {
				return c, fmt.Errorf("Cargo 依赖必须在项目内")
			}
			c.dependencies[strings.ReplaceAll(key, "-", "_")] = folder
		case "[[bin]]":
			b := &c.binaries[len(c.binaries)-1]
			if quoted == nil {
				return c, fmt.Errorf("无效的 [[bin]]")
			}
			switch key {
			case "name":
				b.name = quoted[1]
			case "path":
				b.file = strings.TrimPrefix(quoted[1], "./")
			default:
				return c, fmt.Errorf("不支持的 bin 字段 %s", key)
			}
		case "[lib]":
			if key != "path" || quoted == nil {
				return c, fmt.Errorf("仅支持 [lib] 的 path 配置")
			}
			c.library = strings.TrimPrefix(quoted[1], "./")
		}
	}
	if !cargoID.MatchString(c.name) {
		return c, fmt.Errorf("Cargo.toml 缺少有效 [package] name")
	}
	if c.edition != "2015" && c.edition != "2018" && c.edition != "2021" {
		return c, fmt.Errorf("Miri 仅支持 Rust 2015、2018、2021")
	}
	return c, nil
}

func cargoProject(req *Request, data fstest.MapFS) (string, error) {
	c, err := parseCargo(req.Files[req.Entry])
	if err != nil {
		return "", err
	}
	dir := path.Dir(req.Entry)
	if data[path.Join(dir, "build.rs")] != nil {
		return "", fmt.Errorf("不支持含 build.rs 的 Cargo 项目")
	}
	wanted := c.name
	if len(req.Args) > 0 && req.Args[0] == "--bin" {
		nextArg(req)
		wanted = nextArg(req)
		if !cargoID.MatchString(wanted) {
			return "", fmt.Errorf("请指定有效的 --bin 名称")
		}
	}
	if len(req.Args) > 0 && req.Args[0] != "--" {
		return "", fmt.Errorf("支持 cargo run [--bin 名称] [-- 参数]")
	}
	skipDash(req)
	file := "src/bin/" + wanted + ".rs"
	if data[path.Join(dir, file)] == nil {
		file = "src/bin/" + wanted + "/main.rs"
	}
	if wanted == c.name && data[path.Join(dir, "src/main.rs")] != nil {
		file = "src/main.rs"
	}
	if len(c.binaries) == 1 && c.binaries[0].name != wanted && wanted == c.name && data[path.Join(dir, file)] == nil {
		wanted = c.binaries[0].name
	}
	for _, b := range c.binaries {
		if b.name == wanted && b.file != "" {
			file = b.file
		}
	}
	if !localPath(file) || !strings.HasSuffix(file, ".rs") {
		return "", fmt.Errorf("无效的 Rust 源码路径")
	}
	req.Entry = path.Join(dir, file)
	if data[req.Entry] == nil {
		return "", fmt.Errorf("未找到 %s，请指定 --bin 目标", req.Entry)
	}
	// Miri can load basic local libraries as source modules. It does not
	// support external rlibs, procedural macros or cross-crate visibility.
	imports := []string{}
	for name, folder := range c.dependencies {
		dep := path.Join(dir, folder)
		manifest := path.Join(dep, "Cargo.toml")
		child, err := parseCargo(req.Files[manifest])
		if err != nil {
			return "", fmt.Errorf("%s: %w", manifest, err)
		}
		if len(child.dependencies) > 0 || data[path.Join(dep, "build.rs")] != nil {
			return "", fmt.Errorf("仅支持无二级依赖或构建脚本的 Cargo 路径库")
		}
		library := child.library
		if library == "" {
			library = "src/lib.rs"
		}
		if !localPath(library) || !cargoPath.MatchString(library) || data[path.Join(dep, library)] == nil {
			return "", fmt.Errorf("未找到本地库 %s", name)
		}
		imports = append(imports, fmt.Sprintf("#[path = %q] mod %s;\n", "/"+path.Join(dep, library), name))
	}
	library := c.library
	if library == "" && data[path.Join(dir, "src/lib.rs")] != nil {
		library = "src/lib.rs"
	}
	if library != "" {
		if !localPath(library) || !cargoPath.MatchString(library) || data[path.Join(dir, library)] == nil {
			return "", fmt.Errorf("无效 Cargo 本地库路径")
		}
		imports = append(imports, fmt.Sprintf("#[path = %q] mod %s;\n", "/"+path.Join(dir, library), strings.ReplaceAll(c.name, "-", "_")))
	}
	if len(imports) > 0 {
		sort.Strings(imports)
		for name := range req.Files {
			if strings.HasPrefix(name, "sauger-package/") {
				return "", fmt.Errorf("保留路径冲突 sauger-package")
			}
			data["sauger-package/"+name] = data[name]
		}
		req.Entry = "sauger-package/" + req.Entry
		data[req.Entry] = &fstest.MapFile{Data: append([]byte(strings.Join(imports, "")), data[req.Entry].Data...), Mode: 0444}
	}
	return c.edition, nil
}

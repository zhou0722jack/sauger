package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"net/url"
	"path"
	"strings"

	"github.com/evanw/esbuild/pkg/api"
)

type frontendInput struct {
	Entries []string
	Files   map[string]string
	Assets  []string
	Styles  map[string]string
}

type frontendOutput struct {
	Code, CSS, Problem string
}

var webModules = map[string]string{
	"vue": "vue.js", "react": "react.js", "react/jsx-runtime": "jsx.js",
	"react-dom": "dom.js", "react-dom/client": "dom.js",
}
var webLoaders = map[string]api.Loader{
	".js": api.LoaderJSX, ".jsx": api.LoaderJSX, ".mjs": api.LoaderJS,
	".ts": api.LoaderTS, ".tsx": api.LoaderTSX, ".vue": api.LoaderTS,
	".json": api.LoaderJSON, ".css": api.LoaderCSS,
}

// All module lookups terminate in a virtual namespace or an explicit error.
// esbuild never receives a project filesystem path, package plugin or config.
func frontendBuild(libs fs.FS, in frontendInput) frontendOutput {
	if len(in.Entries) == 0 || len(in.Entries) > 16 || len(in.Files) > 1000 {
		return frontendOutput{Problem: "预览入口或项目文件过多"}
	}
	assets := map[string]bool{}
	for _, p := range in.Assets {
		assets[p] = true
	}
	var entry strings.Builder
	for _, p := range in.Entries {
		source, _ := json.Marshal(p)
		fmt.Fprintf(&entry, "import %s;\n", source)
	}
	plugin := api.Plugin{Name: "sauger", Setup: func(b api.PluginBuild) {
		b.OnResolve(api.OnResolveOptions{Filter: ".*"}, func(a api.OnResolveArgs) (api.OnResolveResult, error) {
			bad := func() (api.OnResolveResult, error) {
				return api.OnResolveResult{}, fmt.Errorf("未找到本地资源或不支持此模块 %q", a.Path)
			}
			if a.Kind == api.ResolveEntryPoint {
				return api.OnResolveResult{Namespace: "root", Path: "entry"}, nil
			}
			if lib, ok := webModules[a.Path]; ok {
				return api.OnResolveResult{Namespace: "builtin", Path: lib}, nil
			}
			if a.Namespace == "builtin" {
				return bad()
			}
			if a.Path == "sauger:style" && a.Namespace == "project" && in.Styles[a.Importer] != "" {
				return api.OnResolveResult{Namespace: "style", Path: a.Importer}, nil
			}
			file, _, _ := strings.Cut(a.Path, "?")
			if strings.ContainsAny(file, ":\\#") || strings.HasPrefix(file, "//") {
				return bad()
			}
			switch {
			case strings.HasPrefix(file, "@/"):
				file = "src/" + file[2:]
			case strings.HasPrefix(file, "/"):
				file = file[1:]
			case strings.HasPrefix(file, "./") || strings.HasPrefix(file, "../") ||
				a.Kind == api.ResolveCSSURLToken || a.Kind == api.ResolveCSSImportRule:
				file = path.Join(path.Dir(a.Importer), file)
			default:
				return bad()
			}
			file = path.Clean(file)
			if !fs.ValidPath(file) {
				return bad()
			}
			if assets[file] || assets["public/"+file] {
				if a.Kind == api.ResolveCSSURLToken {
					return api.OnResolveResult{Path: "/" + (&url.URL{Path: file}).EscapedPath(), External: true}, nil
				}
				return api.OnResolveResult{Namespace: "resource", Path: file}, nil
			}
			for _, ext := range []string{"", ".ts", ".tsx", ".js", ".jsx", ".mjs", ".vue", ".json", "/index.ts", "/index.js", "/index.tsx", "/index.jsx"} {
				if _, ok := in.Files[file+ext]; ok {
					return api.OnResolveResult{Namespace: "project", Path: file + ext}, nil
				}
			}
			return bad()
		})
		b.OnLoad(api.OnLoadOptions{Filter: ".*"}, func(a api.OnLoadArgs) (api.OnLoadResult, error) {
			var body string
			loader := api.LoaderJS
			switch a.Namespace {
			case "root":
				body = entry.String()
			case "builtin":
				data, err := fs.ReadFile(libs, "assets/frontend/"+a.Path)
				if err != nil {
					return api.OnLoadResult{}, err
				}
				body = string(data)
			case "resource":
				encoded, _ := json.Marshal("/" + (&url.URL{Path: a.Path}).EscapedPath())
				body = "export default " + string(encoded)
			case "style":
				body = in.Styles[a.Path]
				loader = api.LoaderCSS
			case "project":
				body = in.Files[a.Path]
				loader = webLoaders[path.Ext(a.Path)]
				if loader == api.LoaderNone {
					return api.OnLoadResult{}, errors.New("不支持这种文件类型")
				}
				if in.Styles[a.Path] != "" {
					body += "\nimport 'sauger:style';"
				}
			default:
				return api.OnLoadResult{}, errors.New("不允许直接读取本机文件")
			}
			return api.OnLoadResult{Contents: &body, Loader: loader}, nil
		})
	}}
	result := api.Build(api.BuildOptions{
		EntryPoints: []string{"entry"}, Bundle: true, Write: false, Outfile: "preview.js",
		Plugins: []api.Plugin{plugin}, Platform: api.PlatformBrowser, Format: api.FormatIIFE,
		Target: api.ES2020, JSX: api.JSXAutomatic, LogLevel: api.LogLevelSilent, LogLimit: 5,
		Define: map[string]string{"process.env.NODE_ENV": "\"production\"", "import.meta.env": "{\"MODE\":\"production\",\"BASE_URL\":\"/\",\"DEV\":false,\"PROD\":true,\"SSR\":false}"},
	})
	out := frontendOutput{}
	if len(result.Errors) > 0 {
		err := result.Errors[0]
		out.Problem = err.Text
		if l := err.Location; l != nil {
			out.Problem = fmt.Sprintf("%s:%d:%d · %s", l.File, l.Line, l.Column+1, err.Text)
		}
		return out
	}
	for _, file := range result.OutputFiles {
		switch path.Ext(file.Path) {
		case ".js":
			out.Code = string(file.Contents)
		case ".css":
			out.CSS = string(file.Contents)
		}
	}
	if out.Code == "" || len(out.Code)+len(out.CSS) > 12<<20 {
		return frontendOutput{Problem: "预览输出为空或超过 12 MiB"}
	}
	return out
}

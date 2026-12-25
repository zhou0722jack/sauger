package main

import (
	"context"
	"os"
	"strings"
	"testing"
	"testing/fstest"
	"time"
)

func TestModuleExamples(t *testing.T) {
	for _, req := range []Request{
		{Language: "go", Entry: "go.mod", Args: []string{"."}, Files: map[string]string{
			"go.mod":              "module example.org/demo\ngo 1.21\nrequire x.local/base v1.0.0\nreplace x.local/base => ./deps/base",
			"main.go":             "package main\nimport \"fmt\"\nfunc main(){fmt.Println(answer())}",
			"other.go":            "package main\nimport \"example.org/demo/mathx\"\nfunc answer()int{return mathx.Double(21)}",
			"mathx/math.go":       "package mathx\nimport \"x.local/base\"\nfunc Double(n int)int{return n*base.Factor()}",
			"deps/base/go.mod":    "module x.local/base\ngo 1.21",
			"deps/base/factor.go": "package base\nfunc Factor()int{return 2}",
		}},
		{Language: "swift", Entry: "Package.swift", Files: map[string]string{
			"Package.swift":               "import PackageDescription\nlet package = Package(name: \"Demo\", targets:[.target(name: \"Utils\"),.executableTarget(name: \"App\", dependencies:[\"Utils\"])])",
			"Sources/App/main.swift":      "import Utils\nprint(double(answer()))",
			"Sources/App/other.swift":     "func answer() -> Int { 21 }",
			"Sources/Utils/library.swift": "public func double(_ n: Int) -> Int { n * 2 }",
		}},
		{Language: "rust", Entry: "Cargo.toml", Files: map[string]string{
			"Cargo.toml":      "[package]\nname = \"app\"\nedition = \"2021\"\n[dependencies]\nlocal-math = { path = \"math\" }",
			"src/main.rs":     "mod value;\nfn main(){println!(\"{}\",local_math::double(value::answer()));}",
			"src/value.rs":    "pub fn answer()->i32{21}",
			"math/Cargo.toml": "[package]\nname = \"local-math\"\nedition = \"2021\"",
			"math/src/lib.rs": "pub fn double(n:i32)->i32{n*2}",
		}},
	} {
		t.Run(req.Language, func(t *testing.T) {
			base := os.Getenv("SAUGER_LANGS")
			if base == "" {
				t.Skip("SAUGER_LANGS not set")
			}
			got := evaluate(context.Background(), os.DirFS(base), req, 180*time.Second)
			if got.Code != 0 || !strings.Contains(got.Output, "42") {
				t.Fatalf("%d %.1000s", got.Code, got.Output)
			}
		})
	}
}

func TestLocalProjectChecks(t *testing.T) {
	for _, manifest := range []string{
		"[package]\nname='bad'\nedition='2024'",
		"[package]\nname='bad'\n[dependencies]\nlib = { path = '../outside' }",
		"[package]\nname='bad'\n[dependencies]\nlib = '1.2.3'",
	} {
		if _, err := parseCargo(manifest); err == nil {
			t.Fatalf("unsupported manifest accepted: %s", manifest)
		}
	}
	cargo := Request{Entry: "demo/Cargo.toml", Args: []string{"--bin", "calc", "--", "hi"}, Files: map[string]string{
		"demo/Cargo.toml": "[package]\nname='tool'\nedition='2018'\n[[bin]]\nname='calc'\npath='app.rs'",
	}}
	edition, err := cargoProject(&cargo, fstest.MapFS{"demo/app.rs": {}})
	if err != nil || edition != "2018" || cargo.Entry != "demo/app.rs" || strings.Join(cargo.Args, ",") != "hi" {
		t.Fatalf("Cargo target %v %v", cargo, err)
	}
	goReq := Request{Entry: "go.mod", Args: []string{"./cmd/tool"}, Files: map[string]string{
		"go.mod":           "module a.local/tool\nreplace b.local/dep => ./deps/b",
		"cmd/tool/main.go": "package main\nfunc main(){}",
		"deps/b/code.go":   "package dep",
	}}
	data := fstest.MapFS{}
	for k, v := range goReq.Files {
		data[k] = &fstest.MapFile{Data: []byte(v)}
	}
	name, err := goProject(&goReq, data)
	if err != nil || name != "a.local/tool/cmd/tool" || data["sauger-package/src/b.local/dep/code.go"] == nil {
		t.Fatalf("Go module %s %v", name, err)
	}
	swift := Request{Entry: "Package.swift", Files: map[string]string{
		"Package.swift": ".executableTarget(name:\"App\", dependencies:[\"Lib\"]),.target(name:\"Lib\", dependencies:[\"App\"])",
	}}
	if _, err := swiftProject(&swift); err == nil || !strings.Contains(err.Error(), "循环") {
		t.Fatalf("cycle not rejected: %v", err)
	}
}

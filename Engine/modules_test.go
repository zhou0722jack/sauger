package main

import (
	"context"
	"os"
	"strings"
	"testing"
	"time"
)

func TestModuleExamples(t *testing.T) {
	for _, req := range []Request{
		{Language: "go", Entry: "go.mod", Args: []string{"."}, Files: map[string]string{"go.mod": "module example.org/demo\ngo 1.21", "main.go": "package main\nimport \"fmt\"\nfunc main(){fmt.Println(answer())}", "other.go": "package main\nimport \"example.org/demo/mathx\"\nfunc answer()int{return mathx.Double(21)}", "mathx/math.go": "package mathx\nfunc Double(n int)int{return n*2}"}},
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

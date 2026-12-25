package main

import (
	"os"
	"strings"
	"testing"
)

func TestBrowserBuild(t *testing.T) {
	libs := os.DirFS(".")
	if _, err := os.Stat("assets/frontend/react.js"); err != nil {
		t.Skip("run ci/frontend.py first")
	}
	result := frontendBuild(libs, frontendInput{
		Entries: []string{"/src/main.tsx"},
		Files: map[string]string{
			"src/main.tsx":  "import {createRoot} from 'react-dom/client'; import App from '@/App'; import './style.css'; createRoot(document.getElementById('root')).render(<App />);",
			"src/App.tsx":   "import {useState} from 'react'; export default function App(){ const [n,set] = useState<number>(41); return <button onClick={()=>set(n+1)}>{n}</button> }",
			"src/style.css": "button { color: red; background-image: url('./test.png') }",
		}, Assets: []string{"src/test.png"},
	})
	if result.Problem != "" || !strings.Contains(result.Code, "createRoot") || !strings.Contains(result.CSS, "/src/test.png") {
		t.Fatalf("React bundle: %s %s", result.Problem, result.CSS)
	}
	if preview := os.Getenv("SAUGER_FRONTEND_CHECK"); preview != "" {
		if err := os.WriteFile(preview+"/react.js", []byte(result.Code), 0600); err != nil {
			t.Fatal(err)
		}
		vue, err := os.ReadFile(preview + "/compiled.js")
		if err != nil {
			t.Fatal(err)
		}
		page := frontendBuild(libs, frontendInput{
			Entries: []string{"/src/main.ts"},
			Files:   map[string]string{"src/main.ts": "import {createApp} from 'vue'; import App from './Counter.vue'; createApp(App).mount('#root')", "src/Counter.vue": string(vue)},
			Styles:  map[string]string{"src/Counter.vue": "button{font-weight:bold}"},
		})
		if page.Problem != "" || page.CSS == "" {
			t.Fatal(page.Problem)
		}
		if err := os.WriteFile(preview+"/vue.js", []byte(page.Code), 0600); err != nil {
			t.Fatal(err)
		}
	}
}

func TestBrowserIsolation(t *testing.T) {
	for _, spec := range []string{"../go.mod", "file:///tmp/x", "https://example.org/r.js", "fs", "./missing", "node:child_process"} {
		out := frontendBuild(os.DirFS("."), frontendInput{Entries: []string{"/main.js"}, Files: map[string]string{"main.js": "import '" + spec + "'"}})
		if out.Problem == "" || out.Code != "" {
			t.Fatalf("unexpected module %q", spec)
		}
	}
}

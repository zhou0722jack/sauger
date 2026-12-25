package main

import (
	"context"
	_ "embed"
	"encoding/json"
	"fmt"
	"io/fs"
	"strings"
	"testing/fstest"
	"time"

	wsys "github.com/tetratelabs/wazero/sys"
)

// A CommonJS adapter over the same interpreted QuickJS guest as "js".
// The only files available to require() and fs are the WASI snapshot.
func runNode(ctx context.Context, base fs.FS, req Request, out *capture, data fstest.MapFS) error {
	bin, err := fs.ReadFile(base, "wasmedge_quickjs.wasm")
	if err != nil {
		return err
	}
	marker := fmt.Sprintf("__SAUGER_COMPLETED_%d__", time.Now().UnixNano())
	config, _ := json.Marshal(map[string]any{"argv": append([]string{"node", "/" + req.Entry}, req.Args...), "stdin": req.Stdin, "marker": marker})
	data[".sauger-node.js"] = &fstest.MapFile{Data: []byte("import * as std from 'std';\nconst config=" + string(config) + ";\n" + nodeBuffer + "\n" + nodeCore + "\n" + nodePrelude)}
	if err := execute(ctx, bin, data, []string{"qjs", "/.sauger-node.js"}, req.Stdin, out, false); err != nil {
		return err
	}
	text := out.String()
	index := strings.LastIndex(text, marker+"\n")
	if index < 0 {
		return wsys.NewExitError(1)
	}
	out.Reset()
	out.Buffer.WriteString(text[:index] + text[index+len(marker)+1:])
	return nil
}

//go:embed node_buffer.js
var nodeBuffer string

//go:embed node_core.js
var nodeCore string

//go:embed node_loader.js
var nodePrelude string

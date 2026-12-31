//go:build cgo && sauger && ios && !sauger_lite

package main

import "embed"

const onDemand = true
const liteEmbedded = false

// Explicit allowlist. Even CI builds with every test fixture present must
// leave the downloadable language files out of the application.
//
//go:embed assets/clang-fs.tar.gz assets/clang.wasm assets/wasm-ld.wasm assets/go.wasm assets/python-3.11.3.wasm assets/python-3.11.3.tar.gz assets/wasmedge_quickjs.wasm
var embedded embed.FS

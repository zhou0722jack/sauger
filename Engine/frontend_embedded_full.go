//go:build cgo && sauger && !sauger_lite

package main

import "embed"

//go:embed assets/frontend/*.js
var embeddedFrontendLibs embed.FS

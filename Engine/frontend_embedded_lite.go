//go:build cgo && sauger && sauger_lite

package main

import (
	"io/fs"
	"testing/fstest"
)

var embeddedFrontendLibs fs.FS = fstest.MapFS{}

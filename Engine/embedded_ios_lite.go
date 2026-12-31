//go:build cgo && sauger && ios && sauger_lite

package main

import (
	"io/fs"
	"testing/fstest"
)

const onDemand = true
const liteEmbedded = true

var embedded fs.FS = fstest.MapFS{}

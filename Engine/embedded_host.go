//go:build cgo && sauger && !ios

package main

import "embed"

const onDemand = false
const liteEmbedded = false

// Host integration tests run all supported languages directly.
//
//go:embed assets/*
var embedded embed.FS

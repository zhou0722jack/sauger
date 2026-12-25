// This helper runs as a WASI guest, never in the host Go runtime.
package main

import (
	"fmt"
	"github.com/traefik/yaegi/interp"
	"github.com/traefik/yaegi/stdlib"
	"os"
)

func main() {
	if len(os.Args) < 2 {
		os.Exit(2)
	}
	entry := os.Args[1]
	i := interp.New(interp.Options{Stdin: os.Stdin, Stdout: os.Stdout, Stderr: os.Stderr, Args: os.Args[1:], GoPath: "/sauger-package"})
	err := i.Use(stdlib.Symbols)
	if err == nil {
		// A module invocation uses a canonical import path. Single-file
		// programs keep the existing absolute guest path.
		if len(entry) > 0 && entry[0] == '/' {
			var code []byte
			if code, err = os.ReadFile(entry); err == nil {
				_, err = i.Eval(string(code))
			}
		} else {
			_, err = i.EvalPath(entry)
		}
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

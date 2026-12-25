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
	code, err := os.ReadFile(entry)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	i := interp.New(interp.Options{Stdin: os.Stdin, Stdout: os.Stdout, Stderr: os.Stderr, Args: os.Args[1:]})
	if err = i.Use(stdlib.Symbols); err == nil {
		_, err = i.Eval(string(code))
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

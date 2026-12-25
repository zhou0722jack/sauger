package main

import (
	"fmt"
	"io/fs"
	"strings"
)

// Keep all compiler options on a narrow cc1 allowlist. In particular no
// response files, plugin options, output paths or host include directories.
func compilerInvocation(base []string, source, language string, flags []string) ([]string, error) {
	if len(flags) > 64 || !fs.ValidPath(source) {
		return nil, fmt.Errorf("invalid compiler arguments")
	}
	args := append([]string{}, base...)
	for _, flag := range flags {
		if len(flag) > 1024 || strings.ContainsAny(flag, "\r\n\x00") {
			return nil, fmt.Errorf("invalid compiler flag")
		}
		switch flag {
		case "-O0", "-O1", "-O2", "-O3", "-Os", "-Oz", "-Wall", "-Wextra", "-Werror", "-Wpedantic", "-pedantic", "-w":
			args = append(args, flag)
		case "-std=c++11", "-std=c++14", "-std=c++17", "-std=gnu++17":
			if language != "c++" {
				return nil, fmt.Errorf("C++ option used for C source")
			}
			args = append(args, flag)
		case "-std=c99", "-std=c11", "-std=gnu11", "-std=gnu99":
			if language != "c" {
				return nil, fmt.Errorf("C option used for C++ source")
			}
			args = append(args, flag)
		default:
			if strings.HasPrefix(flag, "-I") && fs.ValidPath(flag[2:]) && !strings.ContainsAny(flag, "\\:") {
				args = append(args, "-I/"+flag[2:])
			} else if (strings.HasPrefix(flag, "-D") || strings.HasPrefix(flag, "-U")) && len(flag) > 2 {
				args = append(args, flag)
			} else {
				return nil, fmt.Errorf("unsupported compiler option: %s", flag)
			}
		}
	}
	return append(args, "/"+source), nil
}

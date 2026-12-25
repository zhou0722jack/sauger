package main

import (
	"archive/tar"
	"archive/zip"
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	"crypto/sha512"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"io"
	"io/fs"
	"path"
	"strings"
	"unicode"
	"unicode/utf8"
)

type packageContents struct {
	Files map[string]string
	Error string
}

// Archives are never extracted on the host. Return only bounded text to the
// caller. Ignore package lifecycle scripts, links, .pth files and native code.
func unpackPackage(kind, digest string, data []byte) (packageContents, error) {
	var result = packageContents{Files: map[string]string{}}
	if len(data) == 0 || len(data) > 4<<20 {
		return result, fmt.Errorf("archive size outside 1..4 MiB")
	}
	sum := sha256.Sum256(data)
	if kind == "npm" {
		integrity := sha512.Sum512(data)
		if digest != "sha512-"+base64.StdEncoding.EncodeToString(integrity[:]) {
			return result, fmt.Errorf("npm SHA-512 mismatch")
		}
	} else if kind != "pip" || digest != hex.EncodeToString(sum[:]) {
		return result, fmt.Errorf("wheel SHA-256 mismatch")
	}
	total, count, selected := 0, 0, 0
	accept := func(name string, size int64, r io.Reader) error {
		count++
		if count > 4096 || size < 0 || size > 16<<20 || total+int(size) > 16<<20 {
			return fmt.Errorf("archive expansion limit")
		}
		total += int(size)
		if kind == "npm" {
			if !strings.HasPrefix(name, "package/") {
				return fmt.Errorf("invalid npm root")
			}
			name = strings.TrimPrefix(name, "package/")
		}
		if len(name) > 512 || !fs.ValidPath(name) || strings.ContainsAny(name, ":\\") || strings.IndexFunc(name, unicode.IsControl) >= 0 {
			return fmt.Errorf("invalid package path")
		}
		for _, part := range strings.Split(name, "/") {
			if strings.HasPrefix(part, ".") || part == "node_modules" || strings.HasSuffix(part, ".dist-info") || strings.HasSuffix(part, ".data") {
				return nil
			}
		}
		ext := path.Ext(name)
		if kind == "pip" && ext != ".py" && ext != ".json" {
			return nil
		}
		if kind == "npm" && ext != ".js" && ext != ".cjs" && ext != ".mjs" && ext != ".json" {
			return nil
		}
		selected += int(size)
		if len(result.Files) >= 512 || selected > 4<<20 || size > 1<<20 {
			return fmt.Errorf("package source limit")
		}
		if _, ok := result.Files[name]; ok {
			return fmt.Errorf("duplicate package file")
		}
		text, err := io.ReadAll(io.LimitReader(r, size+1))
		if err != nil || int64(len(text)) != size || !utf8.Valid(text) || bytes.IndexByte(text, 0) >= 0 {
			return fmt.Errorf("invalid package source")
		}
		result.Files[name] = string(text)
		return nil
	}
	if kind == "pip" {
		reader, err := zip.NewReader(bytes.NewReader(data), int64(len(data)))
		if err != nil {
			return result, err
		}
		if len(reader.File) > 4096 {
			return result, fmt.Errorf("too many entries")
		}
		for _, f := range reader.File {
			if f.FileInfo().IsDir() {
				continue
			}
			if !f.Mode().IsRegular() {
				return result, fmt.Errorf("unsupported wheel file type")
			}
			rc, err := f.Open()
			if err != nil {
				return result, err
			}
			err = accept(f.Name, int64(f.UncompressedSize64), rc)
			rc.Close()
			if err != nil {
				return result, err
			}
		}
	} else {
		gz, err := gzip.NewReader(bytes.NewReader(data))
		if err != nil {
			return result, err
		}
		defer gz.Close()
		archive := tar.NewReader(io.LimitReader(gz, 20<<20))
		for {
			header, err := archive.Next()
			if err == io.EOF {
				break
			}
			if err != nil {
				return result, err
			}
			if header.Typeflag == tar.TypeDir {
				continue
			}
			if header.Typeflag != tar.TypeReg {
				return result, fmt.Errorf("unsupported tar file type")
			}
			if err := accept(header.Name, header.Size, archive); err != nil {
				return result, err
			}
		}
		if result.Files["package.json"] == "" {
			return result, fmt.Errorf("missing package.json")
		}
	}
	if len(result.Files) == 0 {
		return result, fmt.Errorf("no supported sources")
	}
	return result, nil
}

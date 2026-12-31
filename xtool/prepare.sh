#!/usr/bin/env bash
# Run only in the Linux snapshot, via build.py.
set -euo pipefail
: "${SDKROOT:?}" "${GOCACHE:?}" "${GOPATH:?}"
base="$PWD/.vendor"
licenses="$base/engine-licenses"
mkdir -p "$licenses"
lite="${SAUGER_LITE:-0}"

if [ "$lite" = "1" ]; then
    go_tags="sauger sauger_lite"
else
    go_tags="sauger"
    python3 ci/prepare-languages.py
    python3 ci/extra-languages.py
    python3 ci/frontend.py
    cp "$base/node-mobile-license.txt" "$licenses/node-mobile.txt"
fi

cd Engine
if [ "$lite" != "1" ]; then
    (
        cd gorunner
        go mod download
        go mod verify
        cp "$(go list -m -f '{{.Dir}}' github.com/traefik/yaegi)/LICENSE" "$licenses/yaegi.txt"
        GOOS=wasip1 GOARCH=wasm CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o ../assets/go.wasm .
    )
fi
go mod download
go mod verify
cp "$(go env GOROOT)/LICENSE" "$licenses/go.txt"
cp "$(go list -m -f '{{.Dir}}' github.com/evanw/esbuild)/LICENSE.md" "$licenses/esbuild.txt"
cp "$(go list -m -f '{{.Dir}}' github.com/tetratelabs/wazero)/LICENSE" "$licenses/wazero.txt"
cp "$(go list -m -f '{{.Dir}}' golang.org/x/sys)/LICENSE" "$licenses/xsys.txt"

flags="-target arm64-apple-ios17.0 -isysroot $SDKROOT"
GOOS=ios GOARCH=arm64 CGO_ENABLED=1 CC=clang AR=llvm-ar \
    CGO_CFLAGS="$flags" CGO_LDFLAGS="$flags -fuse-ld=lld" \
    go build -tags "$go_tags" -trimpath -buildmode=c-archive -ldflags=-extar=llvm-ar \
    -o "$base/engine-iphoneos.a" .

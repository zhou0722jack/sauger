#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 ci/prepare-languages.py
python3 ci/extra-languages.py
base="$PWD/.vendor"
cd Engine
(
  cd gorunner
  go mod download
  go mod verify
  cp "$(go list -m -f '{{.Dir}}' github.com/traefik/yaegi)/LICENSE" "$base/engine-licenses/yaegi.txt"
  GOOS=wasip1 GOARCH=wasm CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o ../assets/go.wasm .
)
go mod download
go mod verify
cp "$(go env GOROOT)/LICENSE" "$base/engine-licenses/go.txt"
cp "$(go list -m -f '{{.Dir}}' github.com/tetratelabs/wazero)/LICENSE" "$base/engine-licenses/wazero.txt"
cp "$(go list -m -f '{{.Dir}}' golang.org/x/sys)/LICENSE" "$base/engine-licenses/xsys.txt"
for platform in "$@"; do
  case "$platform" in
    macosx) target=arm64-apple-macos13; os=darwin ;;
    iphoneos) target=arm64-apple-ios17.0; os=ios ;;
    iphonesimulator) target=arm64-apple-ios17.0-simulator; os=ios ;;
    *) exit 2 ;;
  esac
  sdk=$(xcrun --sdk "$platform" --show-sdk-path)
  flags="-target $target -isysroot $sdk"
  env GOOS="$os" GOARCH=arm64 CGO_ENABLED=1 CC="$(xcrun --sdk "$platform" -f clang)" \
    CGO_CFLAGS="$flags" CGO_LDFLAGS="$flags" \
    go build -tags sauger -trimpath -buildmode=c-archive -o "$base/engine-$platform.a" .
done

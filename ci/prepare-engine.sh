#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 ci/prepare-languages.py
python3 ci/extra-languages.py
python3 ci/frontend.py
base="$PWD/.vendor"
curl -fsSL --retry 3 --max-time 240 https://github.com/nodejs-mobile/nodejs-mobile/releases/download/v18.20.4/nodejs-mobile-v18.20.4-ios.zip -o "$base/node-ios.zip"
echo "8c5ca3a0d1e38de7f182a5642593e82593b820efd375a14b3ecafc4bcfee620e  $base/node-ios.zip" | shasum -a 256 -c -
unzip -oq "$base/node-ios.zip" 'NodeMobile.xcframework/*' -d "$base"
curl -fsSL --retry 3 --max-time 120 https://raw.githubusercontent.com/nodejs-mobile/nodejs-mobile/v18.20.4/LICENSE -o "$base/engine-licenses/node-mobile.txt"
echo "66233b87054d6bca9b0c2f23b027bb2caf1ebd961a6f981616d098dade33af34  $base/engine-licenses/node-mobile.txt" | shasum -a 256 -c -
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
cp "$(go list -m -f '{{.Dir}}' github.com/evanw/esbuild)/LICENSE.md" "$base/engine-licenses/esbuild.txt"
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

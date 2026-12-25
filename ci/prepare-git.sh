#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .vendor
archive=.vendor/libgit2.zip
curl --fail --silent --show-error --location --retry 3 --max-time 120 \
  https://github.com/Lakr233/libgit2.xcframework/releases/download/upstream.22ebbe6b0404.1/libgit2.xcframework.zip \
  -o "$archive"
echo "5e94c4c91990146f2acd672af23bfc7059d6614fdff9b302130f92bef69d569a  $archive" | shasum -a 256 -c -
unzip -oq "$archive" -d .vendor

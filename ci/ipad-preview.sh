#!/bin/bash
set -euo pipefail
device=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
devices = [d for k, group in json.load(sys.stdin)["devices"].items()
           if ".iOS-" in k for d in group if d["name"].startswith("iPad")]
print(next((d for d in devices if "11-inch" in d["name"]), devices[0])["udid"])
')
mkdir -p "$RUNNER_TEMP/preview"
xcrun simctl boot "$device"
results="$RUNNER_TEMP/Tablet.xcresult"
export_shots() {
  if [[ -d "$results" ]]; then
    xcrun xcresulttool get test-results summary --path "$results" || true
    xcrun xcresulttool export attachments --path "$results" --output-path "$RUNNER_TEMP/preview"
  fi
}
trap export_shots EXIT
xcodebuild test -project Sauger.xcodeproj -scheme iPadChecks \
  -destination "platform=iOS Simulator,id=$device,arch=arm64" ARCHS=arm64 ONLY_ACTIVE_ARCH=YES -parallel-testing-enabled NO \
  -derivedDataPath "$RUNNER_TEMP/TabletDerived" -resultBundlePath "$results"

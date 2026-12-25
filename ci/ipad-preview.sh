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
xcodebuild -quiet -project Sauger.xcodeproj -target Sauger \
  -sdk iphonesimulator -configuration Debug ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
  SYMROOT="$RUNNER_TEMP/Simulator" OBJROOT="$RUNNER_TEMP/SimulatorObj" build
xcrun simctl bootstatus "$device" -b
xcrun simctl install "$device" "$RUNNER_TEMP/Simulator/Debug-iphonesimulator/Sauger.app"
for layout in portrait landscape; do
  SIMCTL_CHILD_SAUGER_PREVIEW="$layout" xcrun simctl launch --terminate-running-process "$device" local.sauger.mobile
  sleep 6
  xcrun simctl io "$device" screenshot "$RUNNER_TEMP/preview/$layout.png"
done
python3 - "$RUNNER_TEMP/preview" <<'PY'
import sys, struct
from pathlib import Path
for name in ("portrait","landscape"):
    raw = (Path(sys.argv[1]) / (name+".png")).read_bytes()
    width,height = struct.unpack(">II", raw[16:24])
    print(name, width, height)
    assert (width > height) == (name == "landscape")
PY

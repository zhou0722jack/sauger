#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")/../.."
ref="${1:-.vendor/skyphone/CellUse}"
hub="${2:-$ref/.build/guarded}"
if [ -z "${2:-}" ] && [ ! -d "$hub" ]; then hub="$ref/.build/devicehub"; fi
if [ ! -d "$hub/Packages/DeviceHubKit/Sources/DeviceHubCore" ]; then
    echo "Usage: bash SkyPhone/Tests/gestures.sh CELLUSE_ROOT PINNED_DEVICEHUB_ROOT" >&2
    exit 2
fi
mkdir -p .build
out=$(mktemp -d "$PWD/.build/sky-input.XXXXXXXX")
# Compile the pinned mapper and input implementation without a transport.
swiftc -parse-as-library -emit-library -static -emit-module -module-name DeviceHubCore \
    -emit-module-path "$out/DeviceHubCore.swiftmodule" -o "$out/libDeviceHubCore.a" \
    "$hub"/Packages/DeviceHubKit/Sources/DeviceHubCore/*.swift
swiftc -parse-as-library -emit-library -static -emit-module -module-name CellUse \
    -emit-module-path "$out/CellUse.swiftmodule" -o "$out/libCellUse.a" \
    "$ref/Sources/CellUse/PhoneAgent.swift" "$ref/Sources/CellUse/PhoneInputDelivery.swift"
# The binding is the only declaration in this file depending on Sauger's chat stack.
sed '/^struct SkyBinding {/,/^}/d' Sources/SaugerCore/SkyPhone.swift > "$out/Loop.swift"
sed -n '/^struct SkyPastePermit {/,/^}/p' Sources/SaugerCore/SkyPhoneHistory.swift >> "$out/Loop.swift"
swiftc -parse-as-library -I "$out" -L "$out" -lCellUse -lDeviceHubCore "$out/Loop.swift" \
    Sources/SaugerCore/SkyPhoneInput.swift \
    SkyPhone/Native/SkyNativeGestures.swift SkyPhone/Tests/Gestures.swift -o "$out/gestures"
"$out/gestures"

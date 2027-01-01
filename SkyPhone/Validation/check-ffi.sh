set -eu
w="$WORK"
ev="$EVIDENCE"
base="$APPLE_BASE"
cd "$ev"
mkdir -p arm64-apple-ios include
cp "$w/target/aarch64-apple-ios/release/libdevice_hub_ffi.a" arm64-apple-ios/
cp "$GUARDED"/Rust/DeviceHubFFI/include/* include/
sha256sum arm64-apple-ios/*.a include/* >SHA256SUMS
sha256sum -c SHA256SUMS
lib=arm64-apple-ios/libdevice_hub_ffi.a
member=$(llvm-ar t "$lib" | grep '^device_hub_ffi-' | head -1)
test -n "$member"
llvm-ar p "$lib" "$member" >"$ev/exports.o"
llvm-objdump --macho --private-headers "$ev/exports.o" >macho.log
llvm-nm --no-llvm-bc -gU "$ev/exports.o" | grep ' _dh_' >exports.log
grep ' _dh_ffi_abi_version' exports.log
echo 'import DeviceHubFFI
public func readDeviceHubABIVersion() -> UInt32 { dh_ffi_abi_version() }' >Import.swift
swiftc -frontend -emit-object -parse-as-library -module-name FFIRead -enable-objc-interop -swift-version 5 -target arm64-apple-ios27.0 -sdk "$base/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk" -resource-dir "$base/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift" -module-cache-path "${SKY_CACHE:-$w/cache}" -I "$ev/include" Import.swift -o Import.o
llvm-nm -u Import.o >imports.log
grep _dh_ffi_abi_version imports.log
grep -A5 LC_BUILD_VERSION macho.log | head -6

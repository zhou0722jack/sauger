set -eu
w="$WORK"
ev="$EVIDENCE"
cd "$w"
out=${SKY_MODULES:-$w/modules}
hostTools=${SKY_HOST:-$w/host}
mkdir -p "$out" "$hostTools" "$ev"
base="$APPLE_BASE"
hub="$HUB"
kit="$GUARDED/Packages/DeviceHubKit/Sources"
ffi="$GUARDED/Rust/DeviceHubFFI/include"
host=/opt/swift/usr/lib/swift/host
plugin=$hostTools/DependenciesMacrosPlugin
flags=(-enable-objc-interop -enable-cross-import-overlays -plugin-path "$host/plugins" -external-plugin-path "$base/../OpenAppleMacrosPlugins#$base/../OpenAppleMacrosServer" -target arm64-apple-ios27.0 -sdk "$base/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk" -resource-dir "$base/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift" -module-cache-path "${SKY_CACHE:-$w/cache}" -I "$out" -I "$ffi" -I "$w/FluidAudio/Sources/FastClusterWrapper/include" -I "$w/FluidAudio/Sources/MachTaskSelfWrapper/include")
extra=(-enable-upcoming-feature ExistentialAny -enable-upcoming-feature ImmutableWeakCaptures -enable-upcoming-feature InferIsolatedConformances -enable-upcoming-feature InternalImportsByDefault -enable-upcoming-feature MemberImportVisibility -enable-upcoming-feature NonisolatedNonsendingByDefault)
mod(){
 name=$1; path=$2; shift 2
 echo "Compiling $name"
 mapfile -t files < <(find -L "$path" -not -path "*/Documentation.docc/*" -name '*.swift' | sort)
 local emit=(-emit-module -o "$out/$name.swiftmodule")
 if [ -n "${SKY_OBJECTS:-}" ]; then
   mkdir -p "$SKY_OBJECTS"
   emit=(-c -parse-as-library -Osize -file-prefix-map "$w=/SkyPhone" -file-prefix-map "$hub=/DeviceHub"
         -emit-module-path "$out/$name.swiftmodule" -o "$SKY_OBJECTS/$name.o")
 fi
 swiftc -frontend "${emit[@]}" "${flags[@]}" -swift-version "${version:-6}" "$@" -package-name SkyPhoneCheck -module-name "$name" "${files[@]}" > "$ev/mod-$name.log" 2>&1 || { head -35 "$ev/mod-$name.log"; exit 1; }
 echo "$name OK"
}
case "$1" in
plugin)
for ver in 509 510 600 601 602 603; do
 swiftc -emit-module -module-name SwiftSyntax$ver -o "$hostTools/SwiftSyntax$ver.swiftmodule" swift-syntax/Sources/VersionMarkerModules/SwiftSyntax$ver/*.swift
done
swiftc -parse-as-library -emit-library -static -emit-module -module-name SwiftCompilerPlugin -I "$host" -L "$host" -emit-module-path "$hostTools/SwiftCompilerPlugin.swiftmodule" -o "$hostTools/libSwiftCompilerPlugin.a" swift-syntax/Sources/SwiftCompilerPlugin/*.swift
swiftc -parse-as-library -module-name DependenciesMacrosPlugin -I "$host" -I "$hostTools" -L "$host" -L "$hostTools" -lSwiftCompilerPlugin -lSwiftCompilerPluginMessageHandling -Xlinker -rpath -Xlinker "$host" swift-dependencies/Sources/DependenciesMacrosPlugin/*.swift -o "$plugin"
;;
voice)
mod LuxTtsG2pResources FluidAudio/Sources/LuxTtsG2pResources
mod FluidAudio FluidAudio/Sources/FluidAudio -D TTS
version=5 mod SkyVoice Adapted/Voice/Sources/SkyVoice
;;
core)
mod CellUse Adapted/Sources/CellUse
mod PhoneProbeCore Adapted/Runtime/Sources/PhoneProbeCore
mod DeviceHubCore "$kit/DeviceHubCore"
mod DeviceHubDiagnostics "$kit/DeviceHubDiagnostics"
echo 'import DeviceHubFFI' > "$w/testImport.swift"
swiftc -frontend -typecheck "${flags[@]}" "$w/testImport.swift"
echo "C module OK"
;;
deps)
mod IssueReporting xctest-dynamic-overlay/Sources/IssueReporting "${extra[@]}"
mod XCTestDynamicOverlay xctest-dynamic-overlay/Sources/XCTestDynamicOverlay "${extra[@]}"
mod ConcurrencyExtras swift-concurrency-extras/Sources/ConcurrencyExtras -enable-upcoming-feature NonisolatedNonsendingByDefault
mod Clocks swift-clocks/Sources/Clocks "${extra[@]}"
mod CombineSchedulers combine-schedulers/Sources/CombineSchedulers
mod Dependencies swift-dependencies/Sources/Dependencies -D Foundation -D FoundationNetworking -D Clocks -D CombineSchedulers -enable-upcoming-feature MemberImportVisibility
test -x "$plugin"
mod DependenciesMacros swift-dependencies/Sources/DependenciesMacros -load-plugin-executable "$plugin#DependenciesMacrosPlugin"
;;
hub)
flags+=(-load-plugin-executable "$plugin#DependenciesMacrosPlugin")
for name in DeviceHubClient DeviceHubPersistence DeviceHubMedia DeviceHubTransport; do
 mod "$name" "$kit/$name"
done
mod DeviceHubLive "$GUARDED/Sources/DeviceHubLive"
mod PhoneProbeRouting Adapted/Runtime/Sources/PhoneProbeRouting
mod CellUseRuntime Adapted/Runtime/Sources/CellUseRuntime
;;
host)
# Check every 011 host file in the context of the application. No stand-ins
# for package declarations and no device connections, signing or app link.
cd "$PROJECT"
bridge="$ev/bridge"
mkdir -p "$bridge"
echo "module DeviceShell { umbrella \"$PROJECT/Sources/DeviceShell/include\" export * }" > "$bridge/module.modulemap"
args=()
while IFS= read -r file; do
    case "$file" in
        SkyPhone/Native/*|App/SkyPhone*|Sources/SaugerCore/SkyPhone*) args+=(-primary-file) ;;
    esac
    args+=("$file")
done < <(find App Sources/SaugerCore SkyPhone/Native -name '*.swift' | sort)
swiftc -frontend -typecheck "${flags[@]}" -I "$bridge" -load-plugin-executable "$plugin#DependenciesMacrosPlugin" \
    -import-objc-header Sources/DeviceShell/include/DeviceShell.h \
    -swift-version 5 -D SAUGER_NATIVE_GIT -D SAUGER_WASI -D SAUGER_CELLUSE \
    -module-name Sauger "${args[@]}" > "$ev/native-host.log" 2>&1
echo "Native host type checks passed"
;;
*) exit 2 ;;
esac

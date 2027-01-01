"""Only the two unsigned Debug device targets. A historical kit is usable ONLY with --typecheck."""
import argparse
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from sources import ROOT, TUNNEL, stage
sys.path.insert(1, str(ROOT / "xtool"))
import local_sdk
import skyphone

APP = "SkyPhoneDebug"
EXT = "SkyPhoneTunnel"
TARGET = "arm64-apple-ios27.0"
OBJECTS = (
    "IssueReporting", "XCTestDynamicOverlay", "ConcurrencyExtras", "Clocks", "CombineSchedulers",
    "Dependencies", "DependenciesMacros", "DeviceHubCore", "DeviceHubDiagnostics", "DeviceHubClient",
    "DeviceHubPersistence", "DeviceHubMedia", "DeviceHubTransport", "DeviceHubLive", "CellUse",
    "PhoneProbeCore", "PhoneProbeRouting", "CellUseRuntime",
)


def compile_targets(work, kit, typecheck=False, cache=None):
    bundle = local_sdk.DEFAULT_BUNDLE
    sdk = local_sdk.bundle_sdk(bundle)
    metadata = local_sdk.inspect(sdk, "27.3")
    if metadata["settingsSHA256"] != "8aa1d25ca421f52bde0a9b21634db6193142435d502e49b90c6d5095b709ab7d":
        raise ValueError("Unexpected SDK settings")
    if not typecheck:
        skyphone.validate_kit(kit, sdk, ROOT)
    src = work / "Sources"
    inputs = stage(src)
    swift = Path(shutil.which("swiftc")).resolve()
    tools = bundle / "toolset/bin"
    report = dict(configuration="Debug", sdk=metadata, swift=skyphone.swift_version(), inputs=inputs,
                  staged={p.name:skyphone.sha(p) for p in sorted(src.glob("*.swift"))}, commands=[],
                  kit=skyphone.sha(kit / "kit.json"), objects={}, prebuilt=list(OBJECTS), dwarf={})

    def run(*args):
        command = list(map(str, args))
        report["commands"].append(command)
        print(" ".join(command), flush=True)
        subprocess.run(command, cwd=work, check=True)

    out = work / "Debug-iphoneos"
    out.mkdir()
    for name in (EXT, APP):
        tunnel = name == EXT
        sources = [src / p for p in TUNNEL] if tunnel else sorted(p for p in src.glob("*.swift")
                                                                 if p.name != "PacketTunnelProvider.swift")
        obj = out / (name + ".o")
        imports = ["-I", kit / "modules", "-I", kit / "include/DeviceHubFFI", "-D", "SAUGER_CELLUSE"]
        run(swift.parent / "swiftc", "-frontend", "-typecheck" if typecheck else "-c",
            "-parse-as-library", "-enable-objc-interop", "-enable-cross-import-overlays",
            "-plugin-path", swift.parent.parent / "lib/swift/host/plugins",
            "-external-plugin-path", f"{bundle}/OpenAppleMacrosPlugins#{bundle}/OpenAppleMacrosServer",
            "-target", TARGET, "-sdk", sdk, "-resource-dir",
            bundle / "Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift",
            "-module-cache-path", cache or work / "cache", "-swift-version", "6" if tunnel else "5",
            "-module-name", name, "-D", "DEBUG", "-assert-config", "Debug", "-Onone", "-g", "-debug-info-format=dwarf",
            *(["-application-extension"] if tunnel else imports), *sources,
            *([] if typecheck else ["-o", obj]))
        if typecheck:
            continue
        skyphone.check_device_object(obj)
        if not all(section in obj.read_bytes() for section in (b"__debug_info", b"__debug_line", b"__DWARF")):
            raise ValueError(f"Missing object DWARF in {obj}")
        report["objects"][name] = skyphone.sha(obj)
        pieces = [kit / "objects" / (p + ".o") for p in OBJECTS] + [kit / skyphone.BRIDGE]
        binary = out / name
        run(tools / "ld64.lld", "-arch", "arm64", "-platform_version", "ios", "27.0", "27.3",
            "-syslibroot", sdk, f"-L{sdk}/usr/lib/swift", f"-F{sdk}/System/Library/Frameworks",
            "-no_adhoc_codesign", "-lSystem", "-lobjc", "-dead_strip",
            "-e", "_NSExtensionMain" if tunnel else "_main", obj,
            *(["-application_extension"] if tunnel else [*pieces, "-lz", "-liconv", "-lresolv",
                "-framework", "Security", "-framework", "SystemConfiguration", "-framework", "CoreFoundation"]),
            "-o", binary)
        dwarf = out / (name + ".dSYM")
        run(tools / "dsymutil", binary, "-o", dwarf)
        report["dwarf"][name] = skyphone.sha(dwarf / "Contents/Resources/DWARF" / name)
    (work / "commands.json").write_text(json.dumps(report, indent=2))
    return report


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--kit", required=True, type=Path)
    parser.add_argument("--typecheck", action="store_true", required=True)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="skyphone-check-") as folder:
        compile_targets(Path(folder), args.kit.resolve(), typecheck=True)
        print("Both targets type checked. No objects, link or IPA.")

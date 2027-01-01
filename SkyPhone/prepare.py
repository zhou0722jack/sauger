#!/usr/bin/env python3
"""Generate a separate, opt-in iOS 27 project. Never sign, build or package an app."""
import argparse
import hashlib
import io
import json
from pathlib import Path
import plistlib
import subprocess
import tempfile
import urllib.request
import zipfile

ROOT = Path(__file__).resolve().parents[1]
PIN = "42217f274467e1bb375b81fd816a3a921d20c469"
ARCHIVE_SHA = "a0e5ac899220c215a58990909769a4ea387b311c915946c5f7acc756bdbd26ca"
VENDOR = ROOT / ".vendor" / "skyphone" / "CellUse"
HUB = VENDOR / ".build" / "devicehub"
GUARDED = VENDOR / ".build" / "guarded"
FFI = GUARDED / "Rust" / "Artifacts" / "DeviceHubFFI.xcframework"

def extract(data, folder):
    from Validation import external_runtime
    if hashlib.sha256(data).hexdigest() != ARCHIVE_SHA:
        raise ValueError("SkyPhone source archive hash mismatch")
    prefix = f"skydive-ios-{PIN}/"
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        helper = archive.read(prefix + "Sources/CellUseTunnel/ExistingLocalRoute.swift")
        verifier = folder / "Runtime/Sources/CellUseRuntime/ExistingLocalRoute.swift"
        verifier.parent.mkdir(parents=True, exist_ok=True)
        adapted = external_runtime.route_source(helper)
        if verifier.exists() and verifier.read_bytes() != adapted:
            raise ValueError("Preserving a previously generated route verifier. Use a fresh source directory.")
        verifier.write_bytes(adapted)
        for file in archive.infolist():
            path = file.filename.removeprefix(prefix)
            if file.is_dir() or not (path.startswith(("Runtime/", "Sources/CellUse/", "Voice/",
                                                       "Tests/CellUseTests/", "Licenses/")) or path in {
                    "Package.swift", "dependencies.json", "LICENSE", "NOTICE", "THIRD_PARTY_NOTICES.md",
                    "Scripts/bootstrap.py", "Patches/devicehub-media-diagnostics.patch"}):
                continue
            target = folder / path
            if not target.resolve().is_relative_to(folder.resolve()):
                raise ValueError("Unsafe source path")
            target.parent.mkdir(parents=True, exist_ok=True)
            content = archive.read(file)
            if path == "Package.swift":
                # The pinned manifest declares one product/target per line.
                content = b"".join(line for line in content.splitlines(keepends=True) if b"CellUseTunnel" not in line)
            if path.endswith("/CellUseConnection.swift"):
                content = external_runtime.adapt_connection(content)
            if path == "Runtime/Sources/PhoneProbeRouting/RoutedNativeClient.swift":
                content = external_runtime.replace_once(content.decode(), "    func verification(for id:",
                    '    public func wasRejected(_ id: String) -> Bool { checks[id]?.1 == "rejected" }\n'
                    '    func verification(for id:').encode()
            if path == "Runtime/Package.swift":
                content = external_runtime.replace_once(content.decode(), "../.build/devicehub/Packages/DeviceHubKit",
                                                        "../.build/guarded/Packages/DeviceHubKit").encode()
                content = external_runtime.replace_once(content.decode(),
                    '    .product(name: "CellUseTunnel", package: "CellUse"),', '').encode()
            if target.exists() and target.read_bytes() != content:
                raise ValueError(f"Preserving edited source at {target}")
            if not target.exists():
                target.write_bytes(content)
    info = plistlib.loads((ROOT / "Info.plist").read_bytes())
    info["NSLocalNetworkUsageDescription"] = "授权后仅连接本机 iPhone 或 iPad 的配对和开发者服务。"
    info["NSBonjourServices"] = ["_remotepairing-pairable-host._tcp", "_remotepairing._tcp",
                                "_remotepairing-manual-pairing._tcp"]
    info["UIBackgroundModes"] = sorted(set(info.get("UIBackgroundModes", [])) | {"audio"})
    info["LSApplicationQueriesSchemes"] = ["maps", "music", "shortcuts", "weixin", "alipays",
                                          "googlechrome", "comgooglemaps", "youtube", "spotify", "tg",
                                          "whatsapp", "slack", "msteams", "notion", "zoomus", "googlegmail"]
    (folder / "SaugerPhone.plist").write_bytes(plistlib.dumps(info))


def project():
    root = VENDOR.relative_to(ROOT).as_posix()
    hub = HUB.relative_to(ROOT).as_posix()
    framework = FFI.relative_to(ROOT).as_posix()
    common = ["DeviceHubCore", "DeviceHubClient", "DeviceHubDiagnostics", "DeviceHubPersistence", "DeviceHubTransport"]
    def products(names, link=True):
        return [{"package": "DeviceHubKit", "product": name, "link": link} for name in names]
    def extension(suffix, plist, sources, settings=None):
        return {"type": "app-extension", "platform": "iOS", "sources": sources,
                "settings": {"base": {"PRODUCT_BUNDLE_IDENTIFIER": f"$(SAUGER_ID).{suffix}",
                                       "APPLICATION_EXTENSION_API_ONLY": "YES", "INFOPLIST_FILE": plist,
                                       "SKIP_INSTALL": "YES", **(settings or {})}}}
    targets = {
        "SkyPhoneActivity": extension("activity", "SkyPhone/Activity/Info.plist",
                                      ["SkyPhone/Activity/SkyPhoneWidget.swift", "App/SkyPhoneAttributes.swift"]),
        "SkyPhoneTunnel": extension("tunnel", "SkyPhone/Tunnel/Info.plist",
                                    ["SkyPhone/Tunnel/PacketTunnelProvider.swift", "SkyPhone/Native/SkyLoopbackProfile.swift"],
                                    {"CODE_SIGN_ENTITLEMENTS": "SkyPhone/Tunnel/Tunnel.entitlements",
                                     "SWIFT_VERSION": "6.0"}),
        "LiveProcess": extension("LiveProcess", "LiveProcess/Info.plist",
                                 [{"path": "LiveProcess", "excludes": ["*.plist", "*.entitlements"]}],
                                 {"CODE_SIGN_ENTITLEMENTS": "LiveProcess/LiveProcess.entitlements",
                                  "GCC_PREPROCESSOR_DEFINITIONS": "$(inherited) SAUGER_LIVE_PROCESS=1",
                                  "HEADER_SEARCH_PATHS": "$(inherited) $(SRCROOT)/LiveProcess $(SRCROOT)/LiveProcess/Bootstrap",
                                  "OTHER_LDFLAGS": "$(inherited) -framework Foundation -framework UIKit -framework CoreFoundation"}),
        "DeviceHubLive": {
            "platform": "iOS", "type": "library.static",
            "sources": [(GUARDED / "Sources/DeviceHubLive").relative_to(ROOT).as_posix()],
            "settings": {"base": {"DEFINES_MODULE": "YES", "SKIP_INSTALL": "YES",
                                  "SWIFT_INSTALL_OBJC_HEADER": "NO", "SWIFT_VERSION": "6.0"}},
            "dependencies": [{"framework": framework, "embed": False, "link": False}] + products(common, False)
        },
        "Sauger": {
            "platform": "iOS", "type": "application",
            "sources": ["App", "Sources", "SkyPhone/Native",
                        {"path": "Notices", "type": "folder", "buildPhase": "resources"},
                        {"path": f"{hub}/Licenses", "type": "folder", "buildPhase": "resources"}],
            "configFiles": {"Debug": "Sauger.xcconfig", "Release": "Sauger.xcconfig"},
            "settings": {"base": {"INFOPLIST_FILE": f"{root}/SaugerPhone.plist",
                                   "CODE_SIGN_ENTITLEMENTS": "SkyPhone/Tunnel/Host.entitlements",
                                   "PRODUCT_BUNDLE_IDENTIFIER": "$(SAUGER_ID)",
                                   "GCC_PREPROCESSOR_DEFINITIONS": "$(inherited) SAUGER_LIVE_PROCESS=1",
                                   "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "$(inherited) SAUGER_NATIVE_GIT SAUGER_WASI SAUGER_CELLUSE SAUGER_LIVE_PROCESS"}},
            "dependencies": [
                {"framework": ".vendor/NodeMobile.xcframework", "embed": True},
                {"target": "LiveProcess", "embed": True}, {"target": "SkyPhoneActivity", "embed": True},
                {"target": "SkyPhoneTunnel", "embed": True}, {"sdk": "NetworkExtension.framework"},
                {"target": "DeviceHubLive", "embed": False},
                {"framework": framework, "embed": False}, {"package": "SkyVoice", "product": "SkyVoice"},
                {"package": "CellUse", "product": "CellUse"},
                {"package": "CellUseNative", "product": "CellUseRuntime"}
            ] + products(common + ["DeviceHubMedia"])
        }
    }
    targets["SkyPhoneTunnel"]["dependencies"] = [{"sdk": "NetworkExtension.framework"}]
    return {"name": "SaugerPhone", "options": {"deploymentTarget": {"iOS": "27.0"}},
            "settings": {"base": {"SWIFT_VERSION": "5.0", "TARGETED_DEVICE_FAMILY": "1,2",
                                  "SAUGER_ID": "local.sauger.mobile", "CURRENT_PROJECT_VERSION": "18",
                                  "MARKETING_VERSION": "1.1.0", "EXCLUDED_ARCHS[sdk=iphonesimulator*]": "x86_64"}},
            "packages": {"CellUse": {"path": root}, "CellUseNative": {"path": f"{root}/Runtime"},
                         "DeviceHubKit": {"path": (GUARDED / "Packages/DeviceHubKit").relative_to(ROOT).as_posix()},
                         "SkyVoice": {"path": f"{root}/Voice"}},
            "targets": targets}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--archive", type=Path)
    parser.add_argument("--check", action="store_true", help="Verify sources and composition only")
    parser.add_argument("--generate", action="store_true", help="Generate the project after preparing native dependencies")
    parser.add_argument("--guard-pairing", action="store_true", help="Prepare a separate local-only PIN transport for Xcode")
    args = parser.parse_args()
    if args.guard_pairing:
        import shutil
        from Validation import pairing_guard
        pairing_guard.prepare(HUB, GUARDED)
        for name in ("BuildSupport", "Scripts", "Vendor/patches"):
            shutil.copytree(HUB / name, GUARDED / name)
        return
    if args.generate:
        if not FFI.is_dir() or not (VENDOR / "SaugerPhone.plist").exists():
            raise SystemExit("Prepare the pinned sources and DeviceHubFFI first.")
        with tempfile.NamedTemporaryFile(dir=ROOT, mode="w", suffix=".json") as spec:
            json.dump(project(), spec)
            spec.flush()
            subprocess.run(["xcodegen", "generate", "--spec", spec.name], cwd=ROOT, check=True)
        return
    data = args.archive.read_bytes() if args.archive else urllib.request.urlopen(
        f"https://codeload.github.com/anandx/skydive-ios/zip/{PIN}", timeout=60).read()
    if args.check:
        (ROOT / ".build").mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir=ROOT / ".build") as temp:
            test = Path(temp)
            extract(data, test)
            assert "saugerCommand" in (test / "Runtime/Sources/CellUseRuntime/CellUseConnection.swift").read_text()
            assert not (test / "Patches/idevice-same-device.patch").exists()
            assert "audio" in plistlib.loads((test / "SaugerPhone.plist").read_bytes())["UIBackgroundModes"]
            assert set(project()["targets"]) == {"Sauger", "SkyPhoneActivity", "LiveProcess", "SkyPhoneTunnel", "DeviceHubLive"}
            assert not (test / "Templates").exists() and not (test / "Sources/CellUseTunnel").exists()
            assert all("CellUseTunnel" not in (test / package).read_text()
                       for package in ("Package.swift", "Runtime/Package.swift"))
            print("Pinned Swift sources, local route guard, extension metadata and target graph checked.")
    else:
        extract(data, VENDOR)
        print(f"Prepared {VENDOR}. No build, installation or signing was performed.")


if __name__ == "__main__":
    main()

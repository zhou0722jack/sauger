"""Offline source, configuration, object and unsigned link checks. No package or signing steps."""
import argparse
import contextlib
import hashlib
import json
from pathlib import Path
import plistlib
import shutil
import struct
import subprocess
import tempfile
import unittest
import sys

import build
import local_sdk
import skyphone
import verify

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "SkyPhone"))
import prepare


class PhoneTests(unittest.TestCase):
    def test_host_project_and_inputs(self):
        project = prepare.project()
        targets = project["targets"]
        self.assertEqual(set(targets), {"Sauger", "LiveProcess", "SkyPhoneActivity", "SkyPhoneTunnel", "DeviceHubLive"})
        self.assertTrue(project["packages"]["DeviceHubKit"]["path"].endswith("/guarded/Packages/DeviceHubKit"))
        self.assertTrue(targets["DeviceHubLive"]["sources"][0].endswith("/guarded/Sources/DeviceHubLive"))
        host = targets["Sauger"]
        for target, name in (("Sauger", "Host"), ("SkyPhoneTunnel", "Tunnel")):
            self.assertEqual(targets[target]["settings"]["base"]["CODE_SIGN_ENTITLEMENTS"],
                             "SkyPhone/Tunnel/" + name + ".entitlements")
        self.assertEqual({d["target"] for d in host["dependencies"] if "target" in d and d["embed"]},
                         {"LiveProcess", "SkyPhoneActivity", "SkyPhoneTunnel"})
        self.assertEqual(set(targets["SkyPhoneTunnel"]["sources"]), set(skyphone.TUNNEL_SOURCES))
        self.assertNotIn("CellUseTunnel", skyphone.MODULES)
        self.assertTrue({"PhoneProbeCore", "PhoneProbeRouting", "DeviceHubLive"} <= set(skyphone.MODULES))
        self.assertFalse(any(path.startswith("template/") for path in skyphone.required_files()))
        self.assertIn("SkyPhone/Validation/external_runtime.py", skyphone.source_stamp(ROOT))
        self.assertIn("SkyPhone/Validation/readiness.rs", skyphone.source_stamp(ROOT))
        self.assertIn("SkyPhone/Validation/display_info.rs", skyphone.source_stamp(ROOT))
        self.assertIn("SkyPhone/Validation/diagnostics.py", skyphone.source_stamp(ROOT))
        self.assertEqual(skyphone.sha(ROOT / skyphone.HERO_SOURCE), skyphone.HERO_SHA256)

    def test_manual_tunnel_registration(self):
        cfg = dict(PRODUCT_BUNDLE_IDENTIFIER="test.sauger", MARKETING_VERSION="1.0", CURRENT_PROJECT_VERSION="1")
        report = dict(bundle="test.sauger", version="1.0", build="1")
        info = skyphone.extension_info(ROOT / skyphone.TUNNEL_INFO, cfg, skyphone.TUNNEL)
        verify.check_phone_info(info, skyphone.TUNNEL, report)
        for key, value in (("MinimumOSVersion", "17.0"), ("CFBundleIdentifier", "other.tunnel"),
                           ("NSExtension", {"NSExtensionPointIdentifier": "com.apple.widgetkit-extension"})):
            with self.assertRaises(ValueError):
                verify.check_phone_info(info | {key: value}, skyphone.TUNNEL, report)
        with tempfile.TemporaryDirectory() as folder:
            tmp = Path(folder)
            for name in skyphone.SIGNING_FILES:
                shutil.copyfile(ROOT / "SkyPhone/Tunnel" / name, tmp / name)
            skyphone.signing_requirements(tmp)
            for name in skyphone.SIGNING_FILES:
                (tmp / name).write_bytes(plistlib.dumps({}))
                with self.assertRaises(ValueError):
                    skyphone.signing_requirements(tmp)
                shutil.copyfile(ROOT / "SkyPhone/Tunnel" / name, tmp / name)

    def test_manual_controller_isolated_from_startup_and_pairing(self):
        sources = [path for folder in ("App", "SkyPhone/Native", "Sources/SaugerCore")
                   for path in (ROOT / folder).rglob("*.swift")]
        controller = ROOT / "App/SkyLoopbackToggle.swift"
        for source in sources:
            if source == controller:
                continue
            code = source.read_text(encoding="utf-8")
            for api in ("NETunnelProviderManager", "startVPNTunnel(", "stopVPNTunnel(", "SkyLoopbackController"):
                self.assertNotIn(api, code, str(source))
        self.assertEqual((ROOT / "App/SkyPhoneView.swift").read_text().count("SkyLoopbackToggle()"), 1)
        self.assertIn('accessibilityIdentifier("skyphone-loopback")', controller.read_text())

    def test_shortcut_collection_fails_closed_without_processor(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            report = {}
            build.include_intents(root, root / "copy", report)
            self.assertEqual(report["appIntents"], {})
            meta = root / "Metadata.appintents"
            meta.mkdir()
            with self.assertRaises(ValueError):
                build.include_intents(root, root / "copy", report)
            (meta / "extract.actionsdata").touch()
            with self.assertRaises(ValueError):
                build.include_intents(root, root / "copy", report)
            # Synthetic bytes only check the copy and digest boundary.
            content = b"fixture"
            (meta / "extract.actionsdata").write_bytes(content)
            build.include_intents(root, root / "copy", report)
            self.assertEqual(report["appIntents"]["Metadata.appintents/extract.actionsdata"],
                             hashlib.sha256(content).hexdigest())

    def test_swiftbuild_metadata_must_belong_to_this_host(self):
        with tempfile.TemporaryDirectory() as tmp:
            stage = Path(tmp)
            host = stage / "host"
            host.mkdir()
            (host / "Sauger").write_bytes(b"host fixture")
            out = stage / ".build/out/Products/Release-iphoneos"
            (out / "Metadata.appintents").mkdir(parents=True)
            manifest = stage / ".build/out/Intermediates.noindex/XCBuildData/test.xcbuilddata/manifest.json"
            manifest.parent.mkdir(parents=True)
            args = ["/usr/bin/appintentsmetadataprocessor", "--binary-file", str(out / "Sauger"),
                    "--bundle-identifier", "test.host", "--output", str(out)]
            manifest.write_text(json.dumps({"commands": {"AppIntentsMetadataTaskProducer": {},
                                                         "ExtractAppIntentsMetadata": {"args": args}}}))
            (out / "Sauger").write_bytes(b"different fixture")
            self.assertIsNone(build.intent_outputs(stage, host, "test.host"))
            shutil.copyfile(host / "Sauger", out / "Sauger")
            self.assertIsNone(build.intent_outputs(stage, host, "test.other"))
            self.assertEqual(build.intent_outputs(stage, host, "test.host"), out)

    def test_rejects_implicit_native_fallback(self):
        for args in ((True, None, "27.3", False), (True, "inputs", "26.5", False),
                     (False, "inputs", "27.3", False), (True, "inputs", "27.3", True)):
            with self.assertRaises(ValueError):
                skyphone.check_options(*args)
        skyphone.check_options(False, None, None, False)
        skyphone.check_options(True, "inputs", "27.3", False)

    def test_missing_kit_rejected(self):
        with tempfile.TemporaryDirectory() as d:
            with self.assertRaisesRegex(ValueError, "Missing SkyPhone"):
                skyphone.validate_kit(Path(d), Path(d), ROOT)

    def test_no_host_or_simulator_objects(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "wrong.o"
            for cpu, platform, sdk in ((0x1000007, 2, 0x1b0300), (0x100000c, 7, 0x1b0300),
                                       (0x100000c, 2, 0x1a0500)):
                path.write_bytes(struct.pack("<14I", 0xfeedfacf, cpu, 0, 1, 1, 24, 0, 0,
                                             0x32, 24, platform, 27 << 16, sdk, 0))
                with self.assertRaises(ValueError):
                    skyphone.check_device_object(path)

    def test_extension_metadata(self):
        cfg = dict(PRODUCT_BUNDLE_IDENTIFIER="test.sauger", MARKETING_VERSION="1.0", CURRENT_PROJECT_VERSION="1")
        report = dict(bundle="test.sauger", version="1.0", build="1")
        info = skyphone.extension_info(ROOT / "SkyPhone/Activity/Info.plist", cfg, skyphone.ACTIVITY)
        verify.check_phone_info(info, skyphone.ACTIVITY, report)
        self.assertEqual(info["UIDeviceFamily"], [1, 2])
        host = plistlib.loads((ROOT / "Info.plist").read_bytes())
        self.assertIn("screen-capture", host["UIBackgroundModes"])
        self.assertTrue(any("sauger-phone" in item["CFBundleURLSchemes"] for item in host["CFBundleURLTypes"]))
        for key, value in (("MinimumOSVersion", "27.0"), ("CFBundleIdentifier", "test.other.activity"),
                           ("CFBundleVersion", "2"), ("NSExtension", {})):
            with self.assertRaises(ValueError):
                verify.check_phone_info(info | {key: value}, skyphone.ACTIVITY, report)


def source_plan(stage, sdk, kit, lite=False, live=False, mdk=False):
    stage.mkdir()
    with (stage / "snapshot.log").open("w") as stream, contextlib.redirect_stdout(stream):
        report = build.snapshot(stage, False, mdk, live, bool(kit))
    cfg = build.generate(stage, native=mdk, live_process=live, selected_sdk=sdk, lite=lite, phone_kit=kit)
    manifest = (stage / "Package.swift").read_text()
    parsed = subprocess.check_output(["swift", "package", "dump-package"], cwd=stage)
    (stage / "manifest.json").write_bytes(parsed)
    version = "27.0" if kit else "17.0"
    verify.check(json.loads(parsed)["platforms"][0]["version"] == version, "SwiftPM target")
    verify.check(skyphone.ACTIVITY_SOURCE in report["files"] and skyphone.ATTRIBUTES in report["files"], "activity sources")
    swift = stage / "XtoolSources/Sauger"
    verify.check(not list(swift.rglob("SkyPhoneWidget.swift")), "widget must not enter the app module")
    verify.check((swift / skyphone.ATTRIBUTES).is_file(), "shared widget attributes")
    for source in skyphone.NATIVE_SOURCES:
        verify.check((swift / "SkyPhone/Native" / source).exists() == bool(kit), f"native source {source}")
    verify.check(skyphone.sha(stage / skyphone.HERO_SOURCE) == skyphone.HERO_SHA256, "hero snapshot")
    for framework in ("Metal", "MetalKit", "AVFAudio", "Speech", "AppIntents"):
        verify.check(f'.linkedFramework("{framework}")' in manifest, framework)
    verify.check(("NetworkExtension" in manifest) == bool(kit) and "CellUseTunnel" not in manifest,
                 "only the native host manages its own manual profile")
    verify.check(not list(swift.rglob("PacketTunnelProvider.swift")), "packet provider entered host module")
    verify.check((stage / skyphone.TUNNEL_INFO).exists() == bool(kit), "packet tunnel variant")
    for marker, enabled in (("SAUGER_CELLUSE", bool(kit)), ("SAUGER_ARM64", not lite), ("runner.a", not lite),
                            ("SAUGER_LIVE_PROCESS", live), ("SAUGER_NYXIAN", mdk), ("SAUGER_LITE", lite),
                            ("SAUGER_WASI", True), ("SAUGER_NATIVE_GIT", True), ("libdevice_hub_ffi.a", bool(kit))):
        verify.check((marker in manifest) == enabled, marker)
    archives = [value for value in manifest.split('"') if value.endswith(".a") and "/.vendor/linux/" in value]
    verify.check(archives == ([] if lite else [str(stage / ".vendor/linux/runner.a")]), "single Linux engine")
    info = plistlib.loads((stage / "Info.plist").read_bytes())
    verify.check(info["NSSupportsLiveActivities"] is True, "activity host permission")
    if kit:
        verify.check(all(value in manifest for value in skyphone.link_inputs(kit)), "device link inputs")
        verify.check(all(info.get(k) for k in skyphone.PERMISSIONS) and
                     {"audio", "processing"} <= set(info["UIBackgroundModes"]), "native permissions")
        verify.check(info["MinimumOSVersion"] == "27.0", "native Info.plist minimum")
    else:
        verify.check("NSLocalNetworkUsageDescription" not in info, "unrequested local network capability")
    print(f"{stage.name}: {version}, {len(report['files'])} source files, manifest checked")
    return cfg


def host_objects(stage, sdk, bundle, kit=None):
    """Compile assistant sources and the app entry point with the rest of Sauger as context."""
    header = stage / "XtoolSources/DeviceShell/include"
    module = header / "module.modulemap"
    if not module.exists():
        module.write_text('module DeviceShell { umbrella "." export * }\n')
    dest = stage / "primary-objects"
    dest.mkdir()
    sources = sorted((stage / "XtoolSources/Sauger").rglob("*.swift"))
    required = {"SaugerApp.swift", "SaugerStartupPermissions.swift", "StartupPermissionSequence.swift",
                "SkyLoopbackToggle.swift", "SkyPhoneBloom.swift", "SkyPhoneAudio.swift", "SkyPhoneSession.swift",
                "SkyPhoneView.swift", "SkyPhoneOverlay.swift", "SkyPhoneOverlayLayout.swift"}
    primary = [src for src in sources if src.name.startswith("Sky") or src.name in required]
    if kit:
        required.update(skyphone.NATIVE_SOURCES)
    verify.check(required <= {src.name for src in primary}, "missing phone host files")
    minimum = "27.0" if kit else "17.0"
    swift = Path(shutil.which("swiftc")).resolve()
    args = ["swiftc", "-frontend", "-c", "-parse-as-library", "-enable-objc-interop",
            "-enable-cross-import-overlays", "-plugin-path", swift.parent.parent / "lib/swift/host/plugins",
            "-external-plugin-path", f"{bundle}/OpenAppleMacrosPlugins#{bundle}/OpenAppleMacrosServer",
            "-swift-version", "5", "-Osize", "-target", "arm64-apple-ios" + minimum,
            "-sdk", sdk, "-resource-dir", bundle / "Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift",
            "-module-cache-path", (stage.parent / "cache").resolve(), "-module-name", "Sauger", "-I", header]
    if kit:
        args.extend(skyphone.include_flags(kit))
    manifest = (stage / "Package.swift").read_text()
    for name in ("SAUGER_CELLUSE", "SAUGER_WASI", "SAUGER_NATIVE_GIT", "SAUGER_ARM64", "SAUGER_LIVE_PROCESS",
                 "SAUGER_NYXIAN", "SAUGER_LITE"):
        if name in manifest:
            args.extend(["-D", name, "-Xcc", f"-D{name}=1"])
    # Compiler evidence only. Never substitute these intermediates for Metadata.appintents.
    protocols = stage / "intent-protocols.json"
    protocols.write_text(json.dumps(["AppIntent", "AppShortcutsProvider",
                                     "AppIntents.AppIntent", "AppIntents.AppShortcutsProvider"]))
    args.extend(["-const-gather-protocols-file", protocols])
    for source in sources:
        if source in primary:
            args.append("-primary-file")
        args.append(source)
    for source in primary:
        args.extend(["-o", dest / (source.stem + ".o"),
                     "-emit-const-values-path", dest / (source.stem + ".swiftconstvalues")])
    with (stage / "objects.log").open("w") as log:
        subprocess.run(args, stderr=log, stdout=log, check=True)
    for source in primary:
        obj = dest / (source.stem + ".o")
        verify.check(struct.unpack_from("<4I", obj.read_bytes()) == (0xfeedfacf, 0x100000c, 0, 1), str(obj))
        if kit:
            skyphone.check_device_object(obj)
    print(stage.name, len(primary), "SkyPhone primary objects compiled")
    values = {entry["typeName"]: entry for path in dest.glob("*.swiftconstvalues")
              for entry in json.loads(path.read_text())}
    provider = values["Sauger.SkyPhoneShortcuts"]
    verify.check("AppIntents.AppShortcutsProvider" in provider["conformances"], "App Shortcuts provider")
    shortcuts = next(p for p in provider["properties"] if p["label"] == "appShortcuts")
    for name in ("Sauger.OpenSkyPhone", "Sauger.PauseSkyPhone", "Sauger.StopSkyPhone"):
        verify.check("AppIntents.AppIntent" in values[name]["conformances"] and name in str(shortcuts["value"]),
                     f"compiler-extracted shortcut {name}")
    print("Swift extracted three App Intents and their provider. System registration requires Apple metadata.")


def native_probe(folder, sdk, bundle, kit):
    source = folder / "PhoneBoundary.swift"
    source.write_text("""import DeviceHubFFI
import CellUseRuntime
import DeviceHubLive
import DeviceHubTransport
import SkyVoice
import FluidAudio
import MetalKit
import Speech
import AVFAudio
@main enum PhoneBoundary {
    static func main() {
        print(dh_ffi_abi_version(), sauger_local_pairing_version(), sauger_readiness_version(), sauger_diagnostics_version(),
              String(reflecting: CellUseConnection.self),
              String(reflecting: NativeSessionClient.self), ReplyVoice.speaks("en"), VoiceFiles.bytes,
              MTKView.self, MTLCreateSystemDefaultDevice() != nil, SFSpeechRecognizer.self, AVAudioEngine.self)
    }
}
""")
    output = folder / "native.probe"
    obj = folder / "native.o"
    subprocess.run(["swiftc", "-frontend", "-c", "-parse-as-library", "-enable-objc-interop", "-swift-version", "5",
                    "-Osize", "-target", "arm64-apple-ios27.0", "-sdk", sdk, "-resource-dir",
                    bundle / "Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift",
                    "-module-cache-path", (folder / "cache").resolve(), "-module-name", "SkyNativeProbe",
                    *skyphone.include_flags(kit), "-o", obj, source], check=True)
    with (folder / "native-link.log").open("w") as log:
        subprocess.run([bundle / "toolset/bin/ld64.lld", "-arch", "arm64", "-platform_version", "ios", "27.0",
                        "27.3", "-syslibroot", sdk, f"-L{sdk}/usr/lib/swift", f"-F{sdk}/System/Library/Frameworks",
                        "-no_adhoc_codesign", "-e", "_main", "-lSystem", "-lobjc", "-framework", "Foundation",
                        "-framework", "Security", "-framework", "SystemConfiguration", "-framework", "CoreFoundation",
                        "-framework", "Accelerate", "-lc++", "-lz", "-liconv", "-lresolv", "-S", obj,
                        *skyphone.link_inputs(kit), "-o", output], check=True, stderr=log)
    data = output.read_bytes()
    commands = dict(verify.commands(data))
    verify.check(struct.unpack_from("<4I", data) == (0xfeedfacf, 0x100000c, 0, 2), "arm64 probe executable")
    verify.check(0x1d not in commands and struct.unpack_from("<III", commands[0x32], 8) ==
                 (2, 27 << 16, (27 << 16) | (3 << 8)), "unsigned iOS 27.0 probe")
    for marker in (b"_dh_ffi_abi_version", b"_dh_session_send_touch", b"_dh_remote_session_create",
                   b"_sauger_readiness_version", b"_sauger_local_pairing_version", b"_sauger_diagnostics_version",
                   b"CellUseConnection",
                   b"ExistingLocalRoute", b"PhoneProbeRouting", b"ReplyVoice", b"ParadeeManager"):
        verify.check(marker in data, f"missing {marker!r}")
    print("Native dependency link probe:", output.stat().st_size, skyphone.sha(output))
    # Also check the actual SwiftPM flag representation via the Swift driver.
    manifest = json.loads((folder / "native/manifest.json").read_bytes())
    app = next(target for target in manifest["targets"] if target["name"] == "Sauger")
    flags = []
    for setting in app["settings"]:
        if setting["tool"] != "linker" or "unsafeFlags" not in setting["kind"]:
            continue
        values = setting["kind"]["unsafeFlags"]["_0"]
        if "-isysroot" in values or "-mlinker-version=520" in values or str(kit / skyphone.BRIDGE) in values:
            flags.extend(values)
    verify.check("-no_adhoc_codesign" in flags and all(p in flags for p in skyphone.link_inputs(kit)),
                 "missing native SwiftPM linker flags")
    driver = folder / "driver.probe"
    with (folder / "driver-link.log").open("w") as log:
        subprocess.run(["swiftc", "-target", "arm64-apple-ios27.0", "-sdk", sdk, "-resource-dir",
                        bundle / "Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift", "-emit-executable",
                        f"-use-ld={bundle}/toolset/bin/ld64.lld", "-Xlinker", "-S", obj, *flags,
                        "-lc++", "-lz", "-liconv", "-lresolv", "-framework", "Accelerate",
                        "-framework", "Security", "-framework", "CoreFoundation", "-framework", "SystemConfiguration",
                        "-o", driver], check=True, stderr=log)
    driver_data = driver.read_bytes()
    for executable in (data, driver_data):
        deps = {verify.string_arg(raw) for cmd, raw in verify.commands(executable)
                if cmd in (0xc, 0x80000018, 0x8000001f, 0x80000023)}
        for framework in ("Metal", "MetalKit", "AVFAudio", "Speech"):
            verify.check(any(dep.endswith(f"/{framework}.framework/{framework}") for dep in deps), framework)
        verify.check(not any("/NetworkExtension.framework/" in dep for dep in deps), "unexpected VPN dependency")
    table = dict(verify.commands(driver_data))
    verify.check(0x1d not in table and table[0x32] == commands[0x32] and b"_dh_session_send_touch" in driver_data,
                 "Swift driver probe, SDK and signed state")
    print("SwiftPM flag link probe:", driver.stat().st_size, skyphone.sha(driver))


def check_entries(folder, kit, cfg, sdk):
    """Feed the verifier real unbundled executables and metadata without an IPA."""
    entries = {"SkydiveHero.png": (ROOT / skyphone.HERO_SOURCE).read_bytes()}
    for name in skyphone.NOTICES + (skyphone.NATIVE_NOTICES if kit else ()):
        path = "Notices/SkyPhone/" + name
        entries[path] = (ROOT / path).read_bytes()
    meta = dict(native=bool(kit), sdk=sdk)
    extensions = [(skyphone.ACTIVITY, ROOT / "SkyPhone/Activity/Info.plist")]
    if kit:
        extensions.append((skyphone.TUNNEL, ROOT / skyphone.TUNNEL_INFO))
        meta["entitlements"] = skyphone.signing_requirements(ROOT / "SkyPhone/Tunnel")
        meta.update(modules=list(skyphone.MODULES), pins=skyphone.PINS,
                    inputs=json.loads((kit / "kit.json").read_text())["files"])
        for source, dest in ((kit / "resources", "LuxTtsG2pResources.bundle"),
                             (kit / "licenses", "Notices/SkyPhone/Dependencies")):
            for path in source.iterdir():
                entries[dest + "/" + path.name] = path.read_bytes()
        entries["LuxTtsG2pResources.bundle/Info.plist"] = plistlib.dumps({
            "CFBundleIdentifier": cfg["PRODUCT_BUNDLE_IDENTIFIER"] + ".luxg2p", "CFBundlePackageType": "BNDL",
            "CFBundleName": "LuxTtsG2pResources", "CFBundleVersion": cfg["CURRENT_PROJECT_VERSION"]})
    for name, source in extensions:
        prefix = f"PlugIns/{name}.appex/"
        entries[prefix + name] = (folder / (name + ".probe")).read_bytes()
        entries[prefix + "Info.plist"] = plistlib.dumps(skyphone.extension_info(source, cfg, name))
    meta["files"] = {key: hashlib.sha256(value).hexdigest() for key, value in entries.items()}
    report = dict(skyPhone=meta, bundle=cfg["PRODUCT_BUNDLE_IDENTIFIER"], version=cfg["MARKETING_VERSION"],
                  build=cfg["CURRENT_PROJECT_VERSION"], selectedSDK={"version": sdk},
                  target="arm64-apple-ios27.0" if kit else "arm64-apple-ios17.0")

    class Reader:
        @staticmethod
        def read(key):
            return entries[key.removeprefix(verify.ROOT)]

    verify.check_phone(Reader(), report)
    for path, digest in meta["files"].items():
        meta["files"][path] = "0" * 64
        with unittest.TestCase().assertRaises(ValueError):
            verify.check_phone(Reader(), report)
        meta["files"][path] = digest
    print(len(entries), "unbundled entries verified, changed digests rejected")


def probes(folder, sdk, bundle, kit):
    folder.mkdir(parents=True, exist_ok=False)
    cfg = source_plan(folder / "basic", sdk, None)
    source_plan(folder / "lite", sdk, None, lite=True, live=True)
    version = json.loads((sdk / "SDKSettings.json").read_text())["Version"]
    report = dict(bundle=cfg["PRODUCT_BUNDLE_IDENTIFIER"], version=cfg["MARKETING_VERSION"],
                  build=cfg["CURRENT_PROJECT_VERSION"])
    extensions = [(skyphone.ACTIVITY, [ROOT / skyphone.ATTRIBUTES, ROOT / skyphone.ACTIVITY_SOURCE],
                   ROOT / "SkyPhone/Activity/Info.plist")]
    if kit:
        skyphone.validate_kit(kit, sdk, ROOT)
        extensions.append((skyphone.TUNNEL, [ROOT / src for src in skyphone.TUNNEL_SOURCES], ROOT / skyphone.TUNNEL_INFO))
        source_plan(folder / "native", sdk, kit, live=True, mdk=True)
        # Test corruption without changing existing inputs.
        with tempfile.TemporaryDirectory(dir=folder) as temp:
            altered = Path(temp) / "kit"
            shutil.copytree(kit, altered)
            (altered / "objects/SkyVoice.o").write_bytes(b"corrupt")
            with unittest.TestCase().assertRaisesRegex(ValueError, "Damaged SkyPhone"):
                skyphone.validate_kit(altered, sdk, ROOT)
    for name, sources, template in extensions:
        output = folder / (name + ".probe")
        skyphone.compile_extension(name, sources, sdk, bundle, output)
        verify.check_phone_executable(output.read_bytes(), name, version)
        verify.check_phone_info(skyphone.extension_info(template, cfg, name), name, report)
        with unittest.TestCase().assertRaises(ValueError):
            verify.check_phone_executable(output.read_bytes(), name, "1.0")
        print("Unsigned extension probe:", name, output.stat().st_size, skyphone.sha(output))
    check_entries(folder, kit, cfg, version)
    host_objects(folder / "basic", sdk, bundle)
    if kit:
        host_objects(folder / "native", sdk, bundle, kit)
        native_probe(folder, sdk, bundle, kit)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    local_sdk.add_options(parser)
    parser.add_argument("--probe-dir", type=Path, help="New isolated directory for object/link probes")
    parser.add_argument("--skyphone-kit", type=Path)
    options = parser.parse_args()
    results = unittest.TextTestRunner().run(unittest.defaultTestLoader.loadTestsFromTestCase(PhoneTests))
    if not results.wasSuccessful():
        raise SystemExit(1)
    if options.probe_dir:
        selected = local_sdk.select(options, release=True)
        if not selected:
            parser.error("--probe-dir requires --sdk-path and --sdk-version")
        probes(options.probe_dir.resolve(), selected[0], selected[1],
               options.skyphone_kit.resolve() if options.skyphone_kit else None)
    elif options.skyphone_kit or options.sdk_path or options.sdk_version or options.check_sdk:
        parser.error("Use --probe-dir to test SDK and kit inputs")

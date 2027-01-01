"""SkyPhone build inputs and unsigned, standalone extension compilation.

Never substitute host modules, a different deployment target or another SDK.
The containing app is built only by the normal xtool pipeline.
"""
import hashlib
import json
from pathlib import Path
import plistlib
import re
import shutil
import struct
import subprocess

SKY_PIN = "42217f274467e1bb375b81fd816a3a921d20c469"
HUB_PIN = "1fcdfb0a6799b62f05625d0cbb359bec57256b94"
VOICE_PIN = "7e73ea3099706a21cf06e478c4440d1e9cdd0830"
PINS = {"skyphone": SKY_PIN, "devicehub": HUB_PIN, "fluidAudio": VOICE_PIN}
SDK_VERSION = "27.3"
ACTIVITY = "SkyPhoneActivity"
TUNNEL = "SkyPhoneTunnel"
TUNNEL_SOURCES = ("SkyPhone/Native/SkyLoopbackProfile.swift", "SkyPhone/Tunnel/PacketTunnelProvider.swift")
TUNNEL_INFO = "SkyPhone/Tunnel/Info.plist"
ENTITLEMENTS = {"com.apple.developer.networking.networkextension": ["packet-tunnel-provider"]}
SIGNING_FILES = ("Host.entitlements", "Tunnel.entitlements")
HERO_SOURCE = "App/SkyPhoneArt/SkydiveHero.png"
HERO_SHA256 = "b41ff7bbc33bb94b4caa99aafee5d7ec8d5473b4af074e6542a4641e258a1797"
NOTICES = ("LICENSE", "NOTICE", "THIRD_PARTY_NOTICES.md", "SAUGER.md")
NATIVE_NOTICES = ("SkyVoice.txt", "DeviceHub-MIT.txt", "Licenses/webpki-roots-CDLA.txt")
ACTIVITY_SOURCE = "SkyPhone/Activity/SkyPhoneWidget.swift"
ATTRIBUTES = "App/SkyPhoneAttributes.swift"
PERMISSIONS = ("NSLocalNetworkUsageDescription", "NSBonjourServices", "LSApplicationQueriesSchemes")
MODULES = (
    "IssueReporting", "XCTestDynamicOverlay", "ConcurrencyExtras", "Clocks", "CombineSchedulers",
    "Dependencies", "DependenciesMacros", "DeviceHubCore", "DeviceHubDiagnostics", "DeviceHubClient",
    "DeviceHubPersistence", "DeviceHubMedia", "DeviceHubTransport", "DeviceHubLive", "CellUse",
    "PhoneProbeCore", "PhoneProbeRouting", "CellUseRuntime", "LuxTtsG2pResources",
    "FluidAudio", "SkyVoice",
)
WRAPPERS = ("FastClusterWrapper", "MachTaskSelfWrapper")
OBJECTS = MODULES + WRAPPERS
RESOURCES = ("luxtts_en_us_lexicon.tsv.zz", "luxtts_en_us_g2p_aux.json")
INCLUDES = ("DeviceHubFFI", *WRAPPERS)
BRIDGE = "libdevice_hub_ffi.a"
NATIVE_SOURCES = ("SkyNativeDevice.swift", "SkyNativeAccess.swift", "SkyNativeGestures.swift", "SkyLocalVoice.swift",
                  "SkyPairingFile.swift", "SkyConnectionStatus.swift", "SkyLoopbackProfile.swift")
DEPENDENCY_LICENSES = ("FluidAudio", "combine-schedulers", "swift-clocks", "swift-concurrency-extras",
                       "swift-dependencies", "xctest-dynamic-overlay", "swift-syntax")


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def required_files():
    return ({f"modules/{name}.swiftmodule" for name in MODULES}
            | {f"objects/{name}.o" for name in OBJECTS}
            | {f"include/{name}/module.modulemap" for name in INCLUDES}
            | {f"resources/{name}" for name in RESOURCES}
            | {f"licenses/{name}.txt" for name in DEPENDENCY_LICENSES}
            | {BRIDGE, "include/DeviceHubFFI/device_hub_ffi.h", "include/FastClusterWrapper/FastClusterWrapper.h",
               "include/MachTaskSelfWrapper/MachTaskSelf.h", "permissions.plist", "licenses/DeviceHub.txt",
               "licenses/Swift.md", "licenses/idevice-MIT.txt"})


def source_stamp(root):
    return {name: hashlib.sha256((root / name).read_bytes().replace(b"\r\n", b"\n")).hexdigest()
            for name in ("SkyPhone/prepare.py", "SkyPhone/Validation/check-modules.sh",
                         "SkyPhone/Validation/wsl.py", "SkyPhone/Validation/local_peer.rs",
                         "SkyPhone/Validation/readiness.rs", "SkyPhone/Validation/display_info.rs",
                         "SkyPhone/Validation/diagnostics.py",
                         "SkyPhone/Validation/pairing_guard.py", "SkyPhone/Validation/external_runtime.py",
                         "xtool/skyphone.py")}


def swift_version():
    return subprocess.check_output(["swift", "--version"], text=True).splitlines()[0]


def check_device_object(path):
    with path.open("rb") as stream:
        header = stream.read(32)
        if len(header) != 32 or struct.unpack_from("<4I", header) != (0xfeedfacf, 0x100000c, 0, 1):
            raise ValueError(f"Expected an arm64 Mach-O object: {path.name}")
        count, size = struct.unpack_from("<II", header, 16)
        if size > 8_388_608 or count > size // 8:
            raise ValueError(f"Invalid Mach-O commands: {path.name}")
        data = stream.read(size)
    versions = []
    pos = 0
    for _ in range(count):
        if pos + 8 > len(data):
            raise ValueError(f"Truncated Mach-O commands: {path.name}")
        cmd, length = struct.unpack_from("<II", data, pos)
        if length < 8 or pos + length > len(data):
            raise ValueError(f"Invalid Mach-O command: {path.name}")
        if cmd == 0x32 and length >= 24:
            versions.append(struct.unpack_from("<III", data, pos + 8))
        pos += length
    if pos != size or versions != [(2, 27 << 16, (27 << 16) | (3 << 8))]:
        raise ValueError(f"Expected iPhoneOS 27.3 device object targeting 27.0: {path.name}")


def validate_kit(folder, sdk, root):
    manifest = folder / "kit.json"
    if not manifest.is_file():
        raise ValueError(f"Missing SkyPhone kit {manifest}. Run SkyPhone/Validation/wsl.py --xtool-output first.")
    meta = json.loads(manifest.read_text())
    if (meta.get("pins") != PINS or meta.get("target") != "arm64-apple-ios27.0"
            or meta.get("swift") != swift_version() or meta.get("sources") != source_stamp(root)
            or meta.get("sdk") != sha(sdk / "SDKSettings.json")
            or json.loads((sdk / "SDKSettings.json").read_text()).get("Version") != SDK_VERSION):
        raise ValueError("SkyPhone inputs changed. Rebuild the native kit with this checkout, Swift and iPhoneOS 27.3.")
    expected = required_files()
    files = {p.relative_to(folder).as_posix() for p in folder.rglob("*") if p.is_file()}
    if set(meta.get("files", {})) != expected or files != expected | {"kit.json"}:
        raise ValueError(f"Incomplete or unexpected SkyPhone kit contents: {sorted(files ^ (expected | {'kit.json'}))}")
    for name in sorted(expected):
        path = folder / name
        if (path.is_symlink() or not path.resolve().is_relative_to(folder.resolve()) or not path.stat().st_size
                or sha(path) != meta["files"][name]):
            raise ValueError(f"Damaged SkyPhone input: {name}")
        if path.suffix == ".o":
            check_device_object(path)
    with (folder / BRIDGE).open("rb") as stream:
        if stream.read(8) != b"!<arch>\n":
            raise ValueError("Not a DeviceHubFFI archive")
        archive = stream.read()
        for symbol in (b"_sauger_local_pairing_version", b"_sauger_readiness_version", b"_sauger_diagnostics_version"):
            if symbol not in archive:
                raise ValueError(f"DeviceHubFFI lacks the required guard {symbol.decode()}")
    info = plistlib.loads((folder / "permissions.plist").read_bytes())
    if set(info) != set(PERMISSIONS) or not all(info.values()) or len(info["LSApplicationQueriesSchemes"]) != 16:
        raise ValueError("Invalid SkyPhone permission declarations")
    return meta


def compile_wrappers(work, sdk, objects):
    for name in WRAPPERS:
        src = work / "FluidAudio/Sources" / name
        source = ["-std=c++17", src / "FastClusterWrapper.cpp"] if name == "FastClusterWrapper" else [src / "MachTaskSelf.c"]
        subprocess.run(["clang", "-target", "arm64-apple-ios27.0", "-isysroot", sdk, "-I", src / "include",
                        "-Os", "-c", *source, "-o", objects / f"{name}.o"], check=True)


def make_kit(folder, objects, modules, work, sdk, hub, root, guarded):
    """Collect only validated build inputs, never an application or an IPA."""
    folder.mkdir(parents=True, exist_ok=False)
    ref = work / "Adapted"
    fluid = work / "FluidAudio/Sources"
    sources = {BRIDGE: work / "target/aarch64-apple-ios/release" / BRIDGE,
               "licenses/DeviceHub.txt": hub / "LICENSE", "licenses/Swift.md": hub / "Licenses/Swift.md",
               "licenses/idevice-MIT.txt": hub / "Licenses/idevice-MIT.txt"}
    for name in DEPENDENCY_LICENSES:
        sources[f"licenses/{name}.txt"] = work / name / ("LICENSE.txt" if name == "swift-syntax" else "LICENSE")
    for name in required_files() - sources.keys() - {"permissions.plist"}:
        top, rel = name.split("/", 1)
        if top == "include":
            target, header = rel.split("/", 1)
            base = guarded / "Rust/DeviceHubFFI" if target == "DeviceHubFFI" else fluid / target
            sources[name] = base / "include" / header
        else:
            base = {"modules": modules, "objects": objects,
                    "resources": fluid / "LuxTtsG2pResources/Resources"}[top]
            sources[name] = base / rel
    for name, source in sorted(sources.items()):
        (folder / name).parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, folder / name)
    info = plistlib.loads((ref / "SaugerPhone.plist").read_bytes())
    (folder / "permissions.plist").write_bytes(plistlib.dumps({key: info[key] for key in PERMISSIONS}))
    meta = dict(pins=PINS, target="arm64-apple-ios27.0", sdk=sha(sdk / "SDKSettings.json"), swift=swift_version(),
                sources=source_stamp(root), files={name: sha(folder / name) for name in sorted(required_files())})
    (folder / "kit.json").write_text(json.dumps(meta, indent=2, sort_keys=True) + "\n")
    return validate_kit(folder, sdk, root)


def include_flags(kit):
    return [flag for path in [kit / "modules", *(kit / "include" / name for name in INCLUDES)]
            for flag in ("-I", str(path))]


def link_inputs(kit):
    return [str(kit / "objects" / f"{name}.o") for name in OBJECTS] + [str(kit / BRIDGE)]


def settings(kit):
    swift = '.define("SAUGER_CELLUSE"), .unsafeFlags(' + json.dumps(include_flags(kit)) + '),'
    links = [arg for path in link_inputs(kit) for arg in ("-Xlinker", path)]
    return swift, ('.unsafeFlags(' + json.dumps(links) + '), .linkedLibrary("c++"), '
                   '.linkedFramework("Accelerate"), .linkedFramework("NetworkExtension"),')


def native_info(info, kit):
    info.update(plistlib.loads((kit / "permissions.plist").read_bytes()))
    info["UIBackgroundModes"] = sorted(set(info.get("UIBackgroundModes", [])) | {"audio"})
    info["MinimumOSVersion"] = "27.0"


def extension_info(template, cfg, name):
    if name not in (ACTIVITY, TUNNEL):
        raise ValueError(f"Unknown SkyPhone extension: {name}")
    suffix = ".activity" if name == ACTIVITY else ".tunnel"
    values = dict(PRODUCT_BUNDLE_IDENTIFIER=cfg["PRODUCT_BUNDLE_IDENTIFIER"] + suffix,
                  EXECUTABLE_NAME=name, PRODUCT_MODULE_NAME=name, PRODUCT_NAME=name,
                  MARKETING_VERSION=cfg["MARKETING_VERSION"], CURRENT_PROJECT_VERSION=cfg["CURRENT_PROJECT_VERSION"])
    raw = template.read_text()
    for key, value in values.items():
        raw = raw.replace(f"$({key})", value)
    if re.search(r"\$[(\{]", raw):
        raise ValueError(f"Unexpanded {name} extension plist variable")
    info = plistlib.loads(raw.encode())
    info.update(MinimumOSVersion="17.0" if name == ACTIVITY else "27.0", CFBundleSupportedPlatforms=["iPhoneOS"],
                UIDeviceFamily=[1, 2], CFBundleDevelopmentRegion="zh-Hans")
    return info


def check_options(enabled, kit, version, lite, checking=False):
    if kit and not enabled:
        raise ValueError("--skyphone-kit requires --skyphone-native")
    if enabled:
        if lite or version != SDK_VERSION:
            raise ValueError("--skyphone-native requires the full build and explicit iPhoneOS 27.3 SDK selection")
        if not kit and not checking:
            raise ValueError("--skyphone-native requires --skyphone-kit with real target objects")


def compile_extension(name, sources, sdk, bundle, output):
    """Link a single arm64 device executable. Never sign or create an app."""
    if name not in (ACTIVITY, TUNNEL):
        raise ValueError(f"Invalid SkyPhone extension configuration: {name}")
    if output.exists() or output.with_suffix(".o").exists():
        raise FileExistsError(output)
    base = bundle / "Developer"
    linker = bundle / "toolset/bin/ld64.lld"
    if not linker.is_file():
        raise FileNotFoundError(f"Missing selected Darwin SDK linker: {linker}")
    version = json.loads((sdk / "SDKSettings.json").read_text())["Version"]
    if not re.fullmatch(r"\d+\.\d+(?:\.\d+)?", version):
        raise ValueError(f"Invalid SDK version: {version}")
    minimum = "17.0" if name == ACTIVITY else "27.0"
    if name == TUNNEL and version != SDK_VERSION:
        raise ValueError("Local loopback extension requires the native SDK")
    output.parent.mkdir(parents=True, exist_ok=True)
    obj = output.with_suffix(".o")
    swift = Path(shutil.which("swiftc") or "/missing/swiftc").resolve()
    cmd = ["swiftc", "-frontend", "-c", "-parse-as-library", "-enable-objc-interop",
           "-enable-cross-import-overlays", "-plugin-path", swift.parent.parent / "lib/swift/host/plugins",
           "-external-plugin-path", f"{bundle}/OpenAppleMacrosPlugins#{bundle}/OpenAppleMacrosServer",
           "-application-extension", "-swift-version", "5" if name == ACTIVITY else "6", "-Osize",
           "-target", f"arm64-apple-ios{minimum}", "-sdk", sdk, "-resource-dir",
           base / "Toolchains/XcodeDefault.xctoolchain/usr/lib/swift", "-module-name", name,
           "-module-cache-path", output.parent / "cache", "-o", obj]
    subprocess.run([*cmd, *sources], check=True)
    subprocess.run([linker, "-arch", "arm64", "-platform_version", "ios", minimum, version,
                    "-syslibroot", sdk, f"-L{sdk}/usr/lib/swift", f"-F{sdk}/System/Library/Frameworks",
                    "-no_adhoc_codesign", "-application_extension", "-e", "_main" if name == ACTIVITY else "_NSExtensionMain",
                    "-lSystem", "-lobjc", "-rpath", "@executable_path/Frameworks",
                    "-rpath", "@executable_path/../../Frameworks", "-S", obj, "-o", output], check=True)


def signing_requirements(folder):
    for name in SIGNING_FILES:
        if plistlib.loads((folder / name).read_bytes()) != ENTITLEMENTS:
            raise ValueError(f"Invalid packet tunnel signing requirements in {name}")
    return {name: sha(folder / name) for name in SIGNING_FILES}


def prepare_extensions(stage, cfg, sdk, bundle, kit=None):
    if not (stage / ATTRIBUTES).exists():
        if kit or (stage / ACTIVITY_SOURCE).exists():
            raise ValueError("Missing SkyPhone activity attributes")
        return None  # Legacy --head without the phone assistant.
    out = stage / "phone-resources"
    binary = stage / "phone-objects" / ACTIVITY
    compile_extension(ACTIVITY, [stage / ATTRIBUTES, stage / ACTIVITY_SOURCE], sdk, bundle, binary)
    ext = out / "PlugIns" / f"{ACTIVITY}.appex"
    ext.mkdir(parents=True)
    shutil.copyfile(binary, ext / ACTIVITY)
    (ext / ACTIVITY).chmod(0o755)
    template = stage / "SkyPhone/Activity/Info.plist"
    (ext / "Info.plist").write_bytes(plistlib.dumps(extension_info(template, cfg, ACTIVITY)))
    if sha(stage / HERO_SOURCE) != HERO_SHA256:
        raise ValueError("Unexpected SkyPhone artwork")
    shutil.copyfile(stage / HERO_SOURCE, out / "SkydiveHero.png")
    notices = out / "Notices/SkyPhone"
    shutil.copytree(stage / "Notices/SkyPhone", notices)
    report = {"native": bool(kit), "sdk": json.loads((sdk / "SDKSettings.json").read_text())["Version"]}
    if kit:
        report["entitlements"] = signing_requirements(stage / "SkyPhone/Tunnel")
        tunnel = out / "PlugIns" / f"{TUNNEL}.appex"
        tunnel.mkdir()
        binary = stage / "phone-objects" / TUNNEL
        compile_extension(TUNNEL, [stage / source for source in TUNNEL_SOURCES], sdk, bundle, binary)
        shutil.copyfile(binary, tunnel / TUNNEL)
        (tunnel / TUNNEL).chmod(0o755)
        (tunnel / "Info.plist").write_bytes(plistlib.dumps(extension_info(stage / TUNNEL_INFO, cfg, TUNNEL)))
        resources = out / "LuxTtsG2pResources.bundle"
        shutil.copytree(kit / "resources", resources)
        (resources / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": cfg["PRODUCT_BUNDLE_IDENTIFIER"] + ".luxg2p", "CFBundlePackageType": "BNDL",
            "CFBundleName": "LuxTtsG2pResources", "CFBundleVersion": cfg["CURRENT_PROJECT_VERSION"]}))
        shutil.copytree(kit / "licenses", notices / "Dependencies")
        report.update(pins=PINS, modules=list(MODULES), inputs=json.loads((kit / "kit.json").read_text())["files"])
    report["files"] = {p.relative_to(out).as_posix(): sha(p) for p in sorted(out.rglob("*")) if p.is_file()}
    return report

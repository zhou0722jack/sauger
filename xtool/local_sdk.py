"""Explicit local device SDK selection. No downloads, installs or global SDK edits."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess

DEVICE = "arm64-apple-ios"
DEFAULT_BUNDLE = Path.home() / ".swiftpm/swift-sdks/darwin.artifactbundle"


def version_arg(value):
    if not re.fullmatch(r"[0-9]{1,2}\.[0-9]{1,2}(?:\.[0-9]{1,2})?", value):
        raise ValueError("Expected a numeric iPhoneOS version such as 26.5")
    return value


def add_options(parser):
    parser.add_argument("--sdk-path", type=Path, help="Trusted local iPhoneOS.sdk or xtool darwin.artifactbundle")
    parser.add_argument("--sdk-version", type=version_arg, help="Required exact version with --sdk-path")
    parser.add_argument("--check-sdk", action="store_true", help="Check SDK selection only, do not compile")


def bundle_sdk(bundle):
    spec = bundle / "swift-sdk.json"
    if not spec.is_file():
        raise ValueError(f"Missing xtool Swift SDK manifest: {spec}")
    triple = json.loads(spec.read_text()).get("targetTriples", {}).get(DEVICE, {})
    if not triple.get("sdkRootPath"):
        raise ValueError(f"No {DEVICE} in {spec}")
    root = bundle / triple["sdkRootPath"]
    if not root.resolve().is_relative_to(bundle.resolve()):
        raise ValueError(f"SDK escapes the selected bundle: {root}")
    return root


def inspect(root, expected):
    settings = root / "SDKSettings.json"
    if not root.is_dir() or not settings.is_file():
        raise ValueError(f"Missing iPhoneOS SDK directory or SDKSettings.json: {root}")
    data = settings.read_bytes()
    info = json.loads(data)
    actual = info.get("Version")
    if actual != expected:
        raise ValueError(f"Expected iPhoneOS {expected}, found {actual!r} in {settings}")
    if info.get("CanonicalName") != "iphoneos" + expected:
        raise ValueError(f"Expected iphoneos{expected}, found {info.get('CanonicalName')!r}")
    archs = info.get("SupportedTargets", {}).get("iphoneos", {}).get("Archs", [])
    if not isinstance(archs, list) or "arm64" not in archs:
        raise ValueError("SDKSettings.json does not declare iPhoneOS arm64")
    if not (root / "usr/include").is_dir() or not (root / "usr/lib/libSystem.tbd").is_file():
        raise ValueError(f"Missing usr/include or usr/lib/libSystem.tbd: {root}")
    result = {"version":actual, "canonical":info["CanonicalName"], "archs":archs,
              "settingsSHA256":hashlib.sha256(data).hexdigest()}
    for module, directory in (("Swift", "usr/lib/swift"),
                              ("SwiftUI", "System/Library/Frameworks/SwiftUI.framework/Modules")):
        for arch in ("arm64", "arm64e"):
            file = root / directory / (module + ".swiftmodule") / (arch + "-apple-ios.swiftinterface")
            if not file.is_file():
                continue
            with file.open("rb") as stream:
                header = stream.read(4096).decode("utf8", errors="replace")
            match = re.search(r"Swift version ([0-9.]+)", header)
            if not match or not re.search(r"-target arm64e?-apple-ios[0-9.]+\b", header):
                raise ValueError(f"Invalid arm64 iPhoneOS {module} interface header: {file}")
            result[module] = {"compiler":match[1], "arch":arch}
            break
        else:
            raise ValueError(f"Missing arm64/arm64e iPhoneOS {module}.swiftinterface")
    return result


def select(args, release=False):
    path, expected = args.sdk_path, args.sdk_version
    if path is None and not expected and not args.check_sdk:
        return None
    if path is None or not expected:
        raise ValueError("--sdk-path and --sdk-version must be specified together. No SDK fallback.")
    path = path.expanduser().resolve()
    if not path.is_dir():
        raise ValueError(f"SDK directory does not exist: {path}")
    bundle = next((p for p in (path, *path.parents) if p.name == "darwin.artifactbundle"), None)
    root = bundle_sdk(bundle) if bundle == path else path
    metadata = inspect(root, expected)
    if release:
        # SwiftBuild also needs the matching iPhoneOS.platform and Darwin toolset.
        # A bare SDK is sufficient for the standalone compiler test, not xtool dev.
        if bundle is None:
            raise ValueError("Full xtool Release requires the selected SDK inside a matching "
                             "darwin.artifactbundle. Use test_native.py for a standalone SDK.")
        if not bundle_sdk(bundle).samefile(root):
            raise ValueError("Selected SDK differs from the bundle's arm64-apple-ios SDK")
        platform = bundle / "Developer/Platforms/iPhoneOS.platform"
        sdks = platform / "Developer/SDKs"
        if not (platform / "Info.plist").is_file() or not (bundle / "toolset-swb.json").is_file():
            raise ValueError("Missing iPhoneOS.platform/Info.plist or toolset-swb.json")
        if {p.resolve() for p in sdks.glob("*.sdk")} != {root.resolve()}:
            raise ValueError("iPhoneOS.platform must contain only the selected SDK and its aliases")
        root = bundle_sdk(bundle)
    print(f"Selected local SDK {root}: {json.dumps(metadata, sort_keys=True)}", flush=True)
    return root, bundle, metadata


def isolated_env(work, bundle, sdk):
    home = work / "sdk-home"
    config = home / ".config"
    isolated = config / "swiftpm/swift-sdks/darwin.artifactbundle"
    isolated.parent.mkdir(parents=True)
    isolated.symlink_to(bundle, target_is_directory=True)
    env = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home), XDG_CONFIG_HOME=str(config),
               XDG_CACHE_HOME=str(home / ".cache"), CLANG_MODULE_CACHE_PATH=str(home / "clang"))
    for key in ("SDKROOT", "XCODE_EXTRA_PLATFORM_FOLDERS", "SWIFT_SDK", "SWIFT_SDK_PATH"):
        env.pop(key, None)
    status = subprocess.check_output(["xtool", "sdk", "status"], env=env, text=True)
    if f"Path: {isolated}\n" not in status:
        raise ValueError("xtool did not select the isolated SDK bundle")
    swift = subprocess.check_output(["swift", "sdk", "configure", "darwin", DEVICE, "--show-configuration"],
                                    env=env, text=True)
    selected = re.search(r"^sdkRootPath: (.+)$", swift, re.M)
    if not selected or not Path(selected[1]).samefile(sdk):
        raise ValueError("SwiftPM resolved a different SDK")
    print(f"xtool + SwiftPM selected isolated {selected[1]}", flush=True)
    return env


def audit_build(stage, sdk, metadata):
    """Check SwiftBuild's actual SDK selection, not just a directory name or SDKROOT."""
    seen = set()
    for manifest in (stage / ".build").glob("out/Intermediates.noindex/XCBuildData/*.xcbuilddata/manifest.json"):
        for name, task in json.loads(manifest.read_text())["commands"].items():
            match = re.search(r"SDKROOT:(iphoneos[0-9.]+):", name)
            if match:
                if match[1] != metadata["canonical"]:
                    raise ValueError(f"Unexpected build task SDK {match[1]}")
                if "SwiftDriver Compilation" in name:
                    seen.add("Swift")
                if "CompileC " in name:
                    seen.add("Clang")
            args = task.get("args", [])
            for i, arg in enumerate(args):
                if arg in ("-sdk", "-isysroot", "-syslibroot"):
                    pos = i + 1
                    if pos < len(args) and args[pos] == "-Xclang-linker":
                        pos += 1
                    if pos >= len(args) or not Path(args[pos]).samefile(sdk):
                        raise ValueError(f"Unexpected {arg} in SwiftBuild task {name}")
                    if "-emit-executable" in args:
                        seen.add("link")
    if seen != {"Swift", "Clang", "link"}:
        raise ValueError(f"Missing SwiftBuild SDK evidence: {sorted(seen)}")
    if inspect(sdk, metadata["version"]) != metadata:
        raise ValueError("SDK metadata changed during build")
    return sorted(seen)

"""Build and stage the optional AGPL-3.0 LiveProcess.appex shell and host bridge."""
import hashlib
import json
from pathlib import Path
import plistlib
import re
import shutil
import subprocess

FORBIDDEN_SOURCE_MARKERS = (
    "posix_spawn",
    "execve(",
    "fork(",
    "Process(",
    "EPSL",
    "NXPhaseEngine",
    "LindChain",
    "LiveShim",
    "ksurface",
    "KextLoader",
    "ServiceKit",
    "applicationmgmtd",
    "ZSign",
    "OpenSSL",
    "dyld_cache_format",
    "fixup-chains",
    "CFRuntime.h",
)


def _find_linker(sdk, bundle=None):
    candidates = []
    if bundle is not None:
        candidates.append(Path(bundle) / "toolset/bin/ld64.lld")
    for parent in Path(sdk).resolve().parents:
        if parent.name.endswith(".artifactbundle"):
            candidates.append(parent / "toolset/bin/ld64.lld")
            break
    for candidate in candidates:
        if candidate.is_file():
            return str(candidate)
    fallback = shutil.which("ld64.lld")
    if fallback:
        return fallback
    raise SystemExit("Missing ld64.lld for LiveProcess linking")


def _sdk_version(sdk):
    settings = Path(sdk) / "SDKSettings.json"
    info = json.loads(settings.read_text())
    version = info.get("Version")
    if not version or not re.fullmatch(r"[0-9]+(?:\.[0-9]+){1,2}", version):
        raise ValueError(f"Invalid SDK Version in {settings}: {version!r}")
    return version


def _check_clean_sources(paths):
    for path in paths:
        text = path.read_text(encoding="utf-8")
        for marker in FORBIDDEN_SOURCE_MARKERS:
            if marker in text:
                raise ValueError(f"Forbidden marker {marker!r} in {path}")


def _expand_plist(value, mapping):
    if isinstance(value, str):
        for key, replacement in mapping.items():
            value = value.replace(f"$({key})", replacement)
        return value
    if isinstance(value, list):
        return [_expand_plist(item, mapping) for item in value]
    if isinstance(value, dict):
        return {k: _expand_plist(v, mapping) for k, v in value.items()}
    return value


def prepare(stage, sdk, cfg, bundle=None, remove_host_rpath=None):
    bridge_dir = stage / "Sources/LiveContainerBridge"
    bridge_inc = bridge_dir / "include"
    bridge_src = bridge_dir / "GuestProcessHost.m"
    bridge_scene_hdr = bridge_dir / "GuestSceneHostViewController.h"
    bridge_scene_src = bridge_dir / "GuestSceneHostViewController.m"
    bridge_compiler_src = bridge_dir / "DynamicCompilerBridge.m"
    bridge_hdr = bridge_inc / "LiveContainerBridge.h"
    lp_dir = stage / "LiveProcess"
    lp_bootstrap_dir = lp_dir / "Bootstrap"
    lp_src = lp_dir / "main.m"
    lp_plist = lp_dir / "Info.plist"
    license_file = stage / "LICENSE"
    notices_src = stage / "Notices/LiveContainer"

    expected_bootstrap_sources = (
        lp_bootstrap_dir / "litehook.c",
        lp_bootstrap_dir / "Swizzle.c",
        lp_bootstrap_dir / "SGUtils.m",
        lp_bootstrap_dir / "DyldHook.m",
        lp_bootstrap_dir / "LCBootstrap.m",
        lp_bootstrap_dir / "Dyld.m",
        lp_bootstrap_dir / "dyld_bypass_validation.m",
        lp_bootstrap_dir / "mach_excServer.c",
        lp_bootstrap_dir / "GuestHooks.m",
    )
    expected_bootstrap_headers = (
        lp_bootstrap_dir / "dsc_minimal.h",
        lp_bootstrap_dir / "litehook.h",
        lp_bootstrap_dir / "Swizzle.h",
        lp_bootstrap_dir / "SGUtils.h",
        lp_bootstrap_dir / "DyldHook.h",
        lp_bootstrap_dir / "LCBootstrap.h",
        lp_bootstrap_dir / "dyld_bypass_validation.h",
        lp_bootstrap_dir / "mach_excServer.h",
        lp_bootstrap_dir / "GuestHooks.h",
    )

    required = (
        bridge_src,
        bridge_scene_hdr,
        bridge_scene_src,
        bridge_compiler_src,
        bridge_hdr,
        lp_src,
        lp_plist,
        license_file,
        notices_src / "README.txt",
        *expected_bootstrap_sources,
        *expected_bootstrap_headers,
    )
    for req in required:
        if not req.is_file():
            raise FileNotFoundError(f"Missing required LiveProcess source file: {req}")

    all_lp_code = sorted(
        p for p in lp_dir.rglob("*")
        if p.is_file() and p.suffix in (".h", ".c", ".m")
    )
    _check_clean_sources((bridge_src, bridge_scene_hdr, bridge_scene_src, bridge_compiler_src, bridge_hdr, *all_lp_code))

    # 1. Compile host-side dynamic bridge objects linked into Sauger.
    for src_path, out_name, extra_flags in (
        (bridge_src, "GuestProcessHost.o", []),
        (bridge_scene_src, "GuestSceneHostViewController.o", []),
        (bridge_compiler_src, "DynamicCompilerBridge.o", ["-Wall", "-Wextra", "-Werror"]),
    ):
        subprocess.run(
            [
                "clang",
                "-target", "arm64-apple-ios17.0",
                "-isysroot", str(sdk),
                "-fobjc-arc",
                "-Os",
                *extra_flags,
                "-DSAUGER_LIVE_PROCESS=1",
                "-I", str(bridge_dir),
                "-I", str(bridge_inc),
                "-c", str(src_path),
                "-o", str(stage / out_name),
            ],
            check=True,
        )

    # 2. Cross-compile & link LiveProcess.appex/LiveProcess (public frameworks only).
    lp_compile_sources = [lp_src, *sorted(
        p for p in lp_bootstrap_dir.glob("*")
        if p.is_file() and p.suffix in (".c", ".m")
    )]
    lp_obj_dir = stage / "lp_obj"
    lp_obj_dir.mkdir(parents=True, exist_ok=True)
    lp_objs = []
    for src in lp_compile_sources:
        rel_stem = str(src.relative_to(lp_dir)).replace("/", "_").replace("\\", "_")
        obj = lp_obj_dir / (rel_stem + ".o")
        cmd = [
            "clang",
            "-target", "arm64-apple-ios17.0",
            "-isysroot", str(sdk),
            "-fapplication-extension",
            "-Os",
            "-DSAUGER_LIVE_PROCESS=1",
            "-I", str(lp_dir),
            "-I", str(lp_bootstrap_dir),
        ]
        if src.suffix == ".m":
            cmd.append("-fobjc-arc")
        cmd.extend(["-c", str(src), "-o", str(obj)])
        subprocess.run(cmd, check=True)
        lp_objs.append(str(obj))

    out_root = stage / "liveprocess"
    appex_dir = out_root / "PlugIns/LiveProcess.appex"
    appex_dir.mkdir(parents=True, exist_ok=True)
    lp_bin = appex_dir / "LiveProcess"

    linker = _find_linker(sdk, bundle=bundle)
    sdk_ver = _sdk_version(sdk)
    subprocess.run(
        [
            linker,
            "-arch", "arm64",
            "-platform_version", "ios", "17.0", sdk_ver,
            "-syslibroot", str(sdk),
            "-application_extension",
            "-e", "_NSExtensionMain",
            "-framework", "Foundation",
            "-framework", "UIKit",
            "-framework", "CoreFoundation",
            "-lSystem",
            "-lobjc",
            "-rpath", "@executable_path/Frameworks",
            "-rpath", "@executable_path/../../Frameworks",
            "-S",
            *lp_objs,
            "-o", str(lp_bin),
        ],
        check=True,
    )
    if remove_host_rpath is not None:
        remove_host_rpath(lp_bin)
    lp_bin.chmod(0o755)

    # 3. Expand and write PlugIns/LiveProcess.appex/Info.plist.
    ext_bundle_id = cfg["PRODUCT_BUNDLE_IDENTIFIER"] + ".LiveProcess"
    mapping = {
        "PRODUCT_BUNDLE_IDENTIFIER": ext_bundle_id,
        "MARKETING_VERSION": cfg["MARKETING_VERSION"],
        "CURRENT_PROJECT_VERSION": cfg["CURRENT_PROJECT_VERSION"],
    }
    raw_info = plistlib.loads(lp_plist.read_bytes())
    expanded_info = _expand_plist(raw_info, mapping)
    if re.search(r"\$[(\{]", str(expanded_info)):
        raise ValueError("Unexpanded variable in LiveProcess/Info.plist")
    (appex_dir / "Info.plist").write_bytes(plistlib.dumps(expanded_info))

    # 4. Stage AGPL-3.0 license and LiveContainer notices into app bundle.
    notices_out = out_root / "Notices"
    lc_notices_out = notices_out / "LiveContainer"
    lc_notices_out.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(license_file, notices_out / "AGPL-3.0.txt")
    for item in sorted(notices_src.glob("*.txt")):
        shutil.copyfile(item, lc_notices_out / item.name)

    files = {
        str(p.relative_to(out_root)): hashlib.sha256(p.read_bytes()).hexdigest()
        for p in sorted(out_root.rglob("*"))
        if p.is_file()
    }
    ns_ext = expanded_info.get("NSExtension", {})
    return {
        "stage": "phase3_ready",
        "extensionBundleIdentifier": ext_bundle_id,
        "extensionPointIdentifier": ns_ext.get("NSExtensionPointIdentifier", ""),
        "principalClass": ns_ext.get("NSExtensionPrincipalClass", ""),
        "minimumOSVersion": expanded_info.get("MinimumOSVersion", ""),
        "files": files,
    }


def linker_settings(stage):
    return (
        f'.unsafeFlags(["-Xlinker", "{stage / "GuestProcessHost.o"}", '
        f'"-Xlinker", "{stage / "GuestSceneHostViewController.o"}", '
        f'"-Xlinker", "{stage / "DynamicCompilerBridge.o"}"]),\n'
    )

"""Local, unsigned iOS Release build. Run in Ubuntu with xtool installed."""
import argparse
from datetime import datetime, timezone
import fcntl
import hashlib
import io
import json
import mmap
import os
from pathlib import Path
import plistlib
import re
import shutil
import struct
import subprocess
import tarfile
import tempfile
import zipfile
import nyxian
import liveprocess
import local_sdk
import skyphone

from verify import verify, asset_probes, asset_probes_from_bytes, commands, string_arg, EMBEDDED, DEFERRED
from node_mobile import strip_debug

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
CACHE = Path.home() / ".cache/sauger-local-xtool"
DOWNLOADS = CACHE / "downloads"
DIST = HERE / "dist"
IPA = "Sauger-unsigned.ipa"
GO = "go1.27.5.linux-amd64.tar.gz"
# go.dev/dl/?mode=json, Linux x86_64
PINS = {
    **nyxian.PINS,
    GO: ("https://dl.google.com/go/" + GO,
         "174b28eaedab04ef98bf14ee72d24122d14f66fcde618c76028b61d9f88fff91"),
    "libgit2.zip": ("https://github.com/Lakr233/libgit2.xcframework/releases/download/"
                    "upstream.22ebbe6b0404.1/libgit2.xcframework.zip",
                    "5e94c4c91990146f2acd672af23bfc7059d6614fdff9b302130f92bef69d569a"),
    "node-ios.zip": ("https://github.com/nodejs-mobile/nodejs-mobile/releases/download/"
                     "v18.20.4/nodejs-mobile-v18.20.4-ios.zip",
                     "8c5ca3a0d1e38de7f182a5642593e82593b820efd375a14b3ecafc4bcfee620e"),
    "node-mobile-license.txt": ("https://raw.githubusercontent.com/nodejs-mobile/nodejs-mobile/v18.20.4/LICENSE",
                                "66233b87054d6bca9b0c2f23b027bb2caf1ebd961a6f981616d098dade33af34"),
}


def sha(data):
    return hashlib.sha256(data).hexdigest()


def fetch(name):
    url, digest = PINS[name]
    target = DOWNLOADS / name
    if target.exists() and sha(target.read_bytes()) == digest:
        return target
    tmp = target.with_suffix(".part")
    subprocess.run(["curl", "-fsSL", "--retry", "3", "--max-time", "300", url, "-o", tmp], check=True)
    if sha(tmp.read_bytes()) != digest:
        raise ValueError(f"SHA256 mismatch: {name}")
    tmp.replace(target)
    return target


def setup(sdk=None):
    for tool in ("xtool", "swift", "clang", "ld64.lld", "llvm-ar", "curl", "unzip"):
        if not shutil.which(tool):
            raise SystemExit(f"Missing {tool}")
    sdks = Path.home() / ".swiftpm/swift-sdks"
    if sdk is None:
        for spec in sorted(sdks.glob("*.artifactbundle/swift-sdk.json")):
            triple = json.loads(spec.read_text()).get("targetTriples", {}).get("arm64-apple-ios")
            if triple and (spec.parent / triple["sdkRootPath"] / "usr/include").is_dir():
                sdk = spec.parent / triple["sdkRootPath"]
                break
    if sdk is None:
        raise SystemExit(f"No Swift SDK with arm64-apple-ios in {sdks}")
    tools = CACHE / "tools"
    tools.mkdir(exist_ok=True)
    archive = fetch(GO)
    if not (tools / "go/bin/go").exists():
        subprocess.run(["tar", "-xzf", archive, "-C", tools], check=True)
    os.environ.pop("GOROOT", None)
    os.environ.update(PATH=f"{tools}/go/bin:{os.environ['PATH']}", GOENV="off", GOTOOLCHAIN="local",
                      GOPATH=str(CACHE / "gopath"), GOCACHE=str(CACHE / "gocache"),
                      GOMODCACHE=str(CACHE / "gopath/pkg/mod"), GOWORK="off",
                      XDG_CACHE_HOME=str(CACHE / "xdg"), CLANG_MODULE_CACHE_PATH=str(CACHE / "clang"))
    versions = {t: subprocess.check_output([t, flag], text=True).splitlines()[0]
                for t, flag in (("go", "version"), ("swift", "--version"), ("xtool", "--version"))}
    if versions["go"] != "go version go1.27.5 linux/amd64":
        raise SystemExit(f"Unexpected local Go: {versions['go']}")
    print(versions, sdk.name, flush=True)
    return sdk, versions


def snapshot(stage, head_only, native=False, live_process=False, phone=False):
    gitfile = ROOT / ".git"
    windows_tree = gitfile.is_file() and re.match(r"gitdir: [A-Za-z]:", gitfile.read_text())
    git = "git.exe" if windows_tree else "git"

    def read(*args):
        return subprocess.check_output([git, "--no-optional-locks", *args], cwd=ROOT)

    commit = read("rev-parse", "HEAD").decode().strip()
    paths = ["App", "Sources/DeviceShell", "Sources/SaugerCore", "Engine", "Info.plist",
             "Sauger.xcconfig", "ci/prepare-languages.py", "ci/extra-languages.py",
             "ci/frontend.py", "ci/frontend-sfc.js"]
    paths.extend(["xtool", "SkyPhone/Activity", "Notices/SkyPhone"])
    if phone:
        paths.extend(["SkyPhone/Native", "SkyPhone/Tunnel", "SkyPhone/prepare.py", "SkyPhone/Validation"])
    if live_process:
        paths.extend(["LICENSE", "Notices/LiveContainer", "LiveProcess", "Sources/LiveContainerBridge"])
    pattern = (r"(?:App/.+\.swift|App/NativeNode\.c|App/Assets\.xcassets/AppIcon\.appiconset/AppIcon\.png"
               r"|App/BotMascots/[A-Z][0-9]\.webp|App/BotMascots/Orca-Bot-Assets-LICENSE\.txt"
               r"|Sources/DeviceShell/.+\.(?:c|h)|Sources/SaugerCore/.+\.swift"
               r"|SkyPhone/Activity/(?:SkyPhoneWidget\.swift|Info\.plist)|xtool/skyphone\.py"
               r"|xtool/native/(?:NyxianBridge\.m|cmark\.txt)"
               r"|xtool/(?:arm64\.py|linux/[^/]+\.(?:c|patch))"
               r"|Engine/(?!assets/)(?:.+\.(?:go|js|mod|sum)|notices/.+\.txt)"
               r"|Info\.plist|Sauger\.xcconfig|ci/[^/]+\.(?:py|js)")
    notices = skyphone.NOTICES + (skyphone.NATIVE_NOTICES if phone else ())
    pattern += "|" + re.escape(skyphone.HERO_SOURCE)
    pattern += r"|Notices/SkyPhone/(?:" + "|".join(map(re.escape, notices)) + ")"
    if phone:
        pattern += (r"|SkyPhone/(?:Native/[^/]+\.swift|prepare\.py|Validation/(?:check-modules\.sh|wsl\.py|"
                    r"local_peer\.rs|readiness\.rs|display_info\.rs|pairing_guard\.py|diagnostics\.py|external_runtime\.py)"
                    r"|Tunnel/(?:PacketTunnelProvider\.swift|Info\.plist|Host\.entitlements|Tunnel\.entitlements))")
    if live_process:
        pattern += (r"|LICENSE|Notices/LiveContainer/.+\.txt"
                    r"|LiveProcess/(?:Info\.plist|LiveProcess\.entitlements|main\.m|Bootstrap/.+\.(?:h|c|m))"
                    r"|Sources/LiveContainerBridge/(?:include/LiveContainerBridge\.h|GuestProcessHost\.m|GuestSceneHostViewController\.[hm]|DynamicCompilerBridge\.m)")
    pattern += ")"
    allowed = re.compile(pattern)
    head_entries = [p for p in read("ls-tree", "-z", "--name-only", commit, "--", *paths).decode().split("\0") if p]
    if head_entries:
        with tarfile.open(fileobj=io.BytesIO(read("archive", commit, *head_entries))) as tar:
            stable = {m.name: tar.extractfile(m).read() for m in tar if m.isfile() and allowed.fullmatch(m.name)}
    else:
        stable = {}
    if head_only:
        files = stable
    else:
        names = read("ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", *paths)
        files = {}
        for name in names.decode().split("\0"):
            if allowed.fullmatch(name) and (ROOT / name).is_file():
                path = ROOT / name
                if not path.resolve().is_relative_to(ROOT):
                    raise ValueError(name)
                files[name] = path.read_bytes()
    if not head_only and "xtool/arm64.py" not in files:
        raise ValueError("Missing LinuxRunner build script in workspace snapshot")
    if not head_only or phone or skyphone.ATTRIBUTES in files:
        required = {skyphone.ATTRIBUTES, skyphone.ACTIVITY_SOURCE, "SkyPhone/Activity/Info.plist",
                    skyphone.HERO_SOURCE, "App/SkyPhoneBloom.swift", "App/SkyPhoneOverlay.swift",
                    "Sources/SaugerCore/SkyPhoneOverlayLayout.swift"}
        required.update(f"Notices/SkyPhone/{name}" for name in notices)
        if phone:
            required.update(f"SkyPhone/Native/{name}" for name in skyphone.NATIVE_SOURCES)
            required.add("SkyPhone/Validation/external_runtime.py")
            required.add("SkyPhone/Validation/readiness.rs")
            required.add("SkyPhone/Validation/display_info.rs")
            required.update(("App/SkyLoopbackToggle.swift", "SkyPhone/Validation/diagnostics.py",
                             skyphone.TUNNEL_INFO, *skyphone.TUNNEL_SOURCES))
            required.update(f"SkyPhone/Tunnel/{name}" for name in skyphone.SIGNING_FILES)
        if required - files.keys():
            raise ValueError(f"Missing SkyPhone sources: {sorted(required - files.keys())}")
    for name, data in files.items():
        target = stage / name
        target.parent.mkdir(exist_ok=True, parents=True)
        if target.suffix not in (".png", ".webp"):
            data = data.replace(b"\r\n", b"\n")
        target.write_bytes(data)
    def normalized(name, data):
        if data is None:
            return None
        return data if Path(name).suffix in (".png", ".webp") else data.replace(b"\r\n", b"\n")
    changed = sorted(k for k in files.keys() | stable.keys()
                     if normalized(k, files.get(k)) != normalized(k, stable.get(k)))
    hashes = {k: sha(v) for k, v in files.items()}
    fingerprint = sha(json.dumps(hashes, sort_keys=True).encode())
    print(commit, fingerprint, "Changes:", changed, flush=True)
    return dict(commit=commit, source="HEAD" if head_only else "workspace", changed=changed,
                files=hashes, snapshot=fingerprint, utc=datetime.now(timezone.utc).isoformat())


def prepare(stage, sdk, lite=False):
    vendor = stage / ".vendor"
    vendor.mkdir()
    archives = ("libgit2.zip",) if lite else ("libgit2.zip", "node-ios.zip")
    for name in archives:
        entries = ["NodeMobile.xcframework/*"] if name == "node-ios.zip" else []
        subprocess.run(["unzip", "-oq", fetch(name), *entries, "-d", vendor], check=True)
    if not lite:
        shutil.copy(fetch("node-mobile-license.txt"), vendor)
        # CI Python scripts validate these archives before use, including cached ones.
        for name in ("runno-0.10.3.tgz", "wasm-rustc-0.1.0.tgz", "swift-wasm-0.1.0.tgz",
                     "clang-wasm-0.3.0.tgz", "frontend/vue-3.5.13.tgz", "frontend/compiler-sfc-3.5.13.tgz",
                     "frontend/react-18.3.1.tgz", "frontend/react-dom-18.3.1.tgz"):
            for cache in (DOWNLOADS, ROOT / ".vendor"):
                if (cache / name).is_file():
                    (vendor / name).parent.mkdir(exist_ok=True)
                    shutil.copyfile(cache / name, vendor / name)
                    break
    script = (HERE / "prepare.sh").read_text()
    prep_env = dict(os.environ, SDKROOT=str(sdk))
    if lite:
        prep_env["SAUGER_LITE"] = "1"
    else:
        subprocess.run(["python3", "-B", "xtool/arm64.py", vendor / "linux", "--cache", DOWNLOADS / "linux"],
                       cwd=stage, env=prep_env, check=True)
    subprocess.run(["bash", "-c", script], cwd=stage, env=prep_env, check=True)
    if not lite:
        for pattern in ("*.tgz", "frontend/*.tgz"):
            for src in vendor.glob(pattern):
                target = DOWNLOADS / src.relative_to(vendor)
                target.parent.mkdir(exist_ok=True)
                if not target.exists():
                    shutil.copyfile(src, target)


def lite_asset_probes(stage):
    """Build 512-byte probes for every excluded WASI / frontend asset so verify()
    can cryptographically prove none of them are embedded in the Lite binary."""
    assets = {}
    local_assets = ROOT / "Engine/assets"
    for name in EMBEDDED + DEFERRED:
        candidate = local_assets / name
        if candidate.is_file():
            assets[name] = candidate.read_bytes()

    def find_cached(rel):
        for cache in (DOWNLOADS, ROOT / ".vendor"):
            path = cache / rel
            if path.is_file():
                return path
        return None

    runno_needed = [n for n in ("python-3.11.3.wasm", "python-3.11.3.tar.gz", "wasmedge_quickjs.wasm",
                                "clang.wasm", "wasm-ld.wasm", "clang-fs.tar.gz") if n not in assets]
    if runno_needed:
        runno = find_cached("runno-0.10.3.tgz")
        if runno:
            with tarfile.open(runno) as pkg:
                for n in runno_needed:
                    assets[n] = pkg.extractfile("package/dist/langs/" + n).read()

    frontend_specs = [
        ("frontend/vue-3.5.13.tgz", {"dist/vue.runtime.esm-browser.prod.js": "frontend/vue.js"}),
        ("frontend/compiler-sfc-3.5.13.tgz", {"dist/compiler-sfc.esm-browser.js": "frontend/compiler.js"}),
        ("frontend/react-18.3.1.tgz", {"umd/react.production.min.js": "frontend/react.js",
                                       "cjs/react-jsx-runtime.production.min.js": "frontend/jsx.js"}),
        ("frontend/react-dom-18.3.1.tgz", {"umd/react-dom.production.min.js": "frontend/dom.js"}),
    ]
    for archive_rel, mapping in frontend_specs:
        missing = {src: dst for src, dst in mapping.items() if dst not in assets}
        if not missing:
            continue
        tgz = find_cached(archive_rel)
        if tgz:
            with tarfile.open(tgz) as pkg:
                for src, dst in missing.items():
                    raw = pkg.extractfile("package/" + src).read()
                    if dst == "frontend/compiler.js":
                        body, marker, _ = raw.rpartition(b"\nexport { ")
                        if marker:
                            raw = b"(function(){\n" + body + b"\n" + (stage / "ci/frontend-sfc.js").read_bytes() + b"\n})()"
                    assets[dst] = raw

    deferred_specs = [
        ("swift-wasm-0.1.0.tgz", "package/toolchain/swift-frontend.wasm.gz", "swift-frontend.wasm.gz"),
        ("clang-wasm-0.3.0.tgz", "package/assets/bin/clang.wasm.gz", "objc-clang.gz"),
        ("wasm-rustc-0.1.0.tgz", "package/bin/miri.opt.1718474653.wasm", "miri.wasm"),
    ]
    for archive_rel, member, dst in deferred_specs:
        if dst not in assets:
            tgz = find_cached(archive_rel)
            if tgz:
                with tarfile.open(tgz) as pkg:
                    assets[dst] = pkg.extractfile(member).read()

    if "go.wasm" not in assets:
        probe_go = stage / ".vendor/probe-go.wasm"
        subprocess.run(
            ["go", "build", "-trimpath", "-ldflags=-s -w", "-o", str(probe_go), "."],
            cwd=stage / "Engine/gorunner",
            env=dict(os.environ, GOOS="wasip1", GOARCH="wasm", CGO_ENABLED="0"),
            check=True,
        )
        assets["go.wasm"] = probe_go.read_bytes()

    return asset_probes_from_bytes(assets)


def generate(stage, native=False, live_process=False, selected_sdk=None, lite=False, phone_kit=None):
    cfg = dict(re.findall(r"^(\w+)\s*=\s*(\S+)", (stage / "Sauger.xcconfig").read_text(), re.M))
    yml = re.sub(r"^bundleID: .+$", "bundleID: " + cfg["PRODUCT_BUNDLE_IDENTIFIER"],
                 (HERE / "xtool.yml").read_text(), flags=re.M)
    (stage / "xtool.yml").write_text(yml)
    manifest = (HERE / "Package.swift.in").read_text().replace("@STAGE@", str(stage))
    phone_swift, phone_link = "", ""
    if phone_kit:
        if lite or not selected_sdk:
            raise ValueError("Native SkyPhone requires a full build and an explicit 27.3 SDK")
        skyphone.validate_kit(phone_kit, selected_sdk, stage)
        phone_swift, phone_link = skyphone.settings(phone_kit)
        info = plistlib.loads((stage / "Info.plist").read_bytes())
        skyphone.native_info(info, phone_kit)
        (stage / "Info.plist").write_bytes(plistlib.dumps(info))
    manifest = (manifest.replace("@IOS_MIN@", '"27.0"' if phone_kit else ".v17")
                .replace("@SKYPHONE_SWIFT@", phone_swift).replace("@SKYPHONE_LINK@", phone_link))
    node_target = "" if lite else (
        '.binaryTarget(\n'
        '            name: "NodeMobile",\n'
        '            path: ".vendor/NodeMobile.xcframework"\n'
        '        ),'
    )
    manifest = manifest.replace("@NODEMOBILE_TARGET@", node_target)
    manifest = manifest.replace("@NODEMOBILE_DEP@", "" if lite else ', "NodeMobile"')
    manifest = manifest.replace("@LITE_C@", '.define("SAUGER_LITE", to: "1"),' if lite else "")
    if not lite and not (stage / "xtool/arm64.py").is_file():
        raise ValueError("Full builds require a snapshot containing LinuxRunner ARM64")
    manifest = manifest.replace("@LINUX_C@", "" if lite else '.define("SAUGER_ARM64", to: "1"),')
    manifest = manifest.replace("@LINUX_SWIFT@", "" if lite else '.define("SAUGER_ARM64"),')
    manifest = manifest.replace("@LINUX_LINK@", "" if lite else
                                f'.unsafeFlags(["-Xlinker", "{stage}/.vendor/linux/runner.a"]),')
    manifest = manifest.replace(
        "@LITE_SWIFT@",
        '.define("SAUGER_LITE"),\n                .unsafeFlags(["-Xcc", "-DSAUGER_LITE=1"]),' if lite else "",
    )
    manifest = manifest.replace("@NYXIAN_SWIFT@", '.define("SAUGER_NYXIAN"),' if native else "")
    manifest = manifest.replace("@LIVEPROCESS_C@", '.define("SAUGER_LIVE_PROCESS", to: "1"),' if live_process else "")
    manifest = manifest.replace("@LIVEPROCESS_SWIFT@", '.define("SAUGER_LIVE_PROCESS"),' if live_process else "")
    link = nyxian.linker_settings(stage) if native else ""
    if selected_sdk:
        # The Linux Swift driver passes --sysroot to clang. Darwin's Clang
        # driver needs -isysroot as well to read the SDK version for LLD.
        local_root = stage / "iPhoneOS.sdk"
        local_root.symlink_to(selected_sdk, target_is_directory=True)
        link += f'.unsafeFlags(["-Xclang-linker", "-isysroot", "-Xclang-linker", "{local_root}"]),\n'
        if phone_kit:
            # Select Clang's modern Darwin -platform_version invocation. With
            # the Linux default the standalone driver omits it and LLD refuses.
            link += '.unsafeFlags(["-Xclang-linker", "-mlinker-version=520", "-Xlinker", "-no_adhoc_codesign"]),\n'
    manifest = manifest.replace("@NYXIAN_LINK@", link)
    manifest = manifest.replace("@LIVEPROCESS_LINK@", liveprocess.linker_settings(stage) if live_process else "")
    (stage / "Package.swift").write_text(manifest.replace("@ENGINE@", str(stage / ".vendor/engine-iphoneos.a")))
    dest = stage / "XtoolSources"
    shutil.copytree(stage / "Sources/DeviceShell", dest / "DeviceShell")
    if lite:
        header_path = dest / "DeviceShell/include/DeviceShell.h"
        header_text = header_path.read_text()
        header_path.write_text(
            "#pragma once\n#ifndef SAUGER_LITE\n#define SAUGER_LITE 1\n#endif\n"
            + header_text.replace("#pragma once\n", "", 1)
        )
    if native:
        with (dest / "DeviceShell/include/DeviceShell.h").open("a") as header:
            header.write("\nchar *sg_nyxian_step(const char *json);\n")
    if live_process:
        with (dest / "DeviceShell/include/DeviceShell.h").open("a") as header:
            header.write(
                "\n#ifndef SAUGER_LIVE_PROCESS\n#define SAUGER_LIVE_PROCESS 1\n#endif\n"
                "#ifndef SG_LIVEPROCESS_BRIDGE_DECLS\n#define SG_LIVEPROCESS_BRIDGE_DECLS\n"
                "typedef void (*sg_guest_exit_callback_t)(const char *session_id,\n"
                "                                         int exit_code,\n"
                "                                         const char *reason,\n"
                "                                         void *context);\n"
                "char *sg_liveprocess_probe_json(void);\n"
                "char *sg_liveprocess_ping_json(void);\n"
                "char *sg_guest_launch_json(const char *request_json,\n"
                "                           sg_guest_exit_callback_t exit_cb,\n"
                "                           void *exit_ctx);\n"
                "void *sg_guest_copy_scene_view_controller(const char *session_id);\n"
                "int sg_guest_set_foreground(const char *session_id, int foreground);\n"
                "void sg_guest_terminate(const char *session_id);\n"
                "int sg_guest_is_running(const char *session_id);\n"
                "int sg_dynamic_compiler_load_json(const char *dylib_paths_json, char **error_out);\n"
                "int sg_dynamic_compiler_is_loaded(void);\n"
                "char *sg_dynamic_compiler_step(const char *request_json);\n"
                "#endif\n"
            )
    if not lite:
        shutil.copyfile(stage / "App/NativeNode.c", dest / "DeviceShell/NativeNode.c")
    for folder in ("App", "Sources/SaugerCore", *(("SkyPhone/Native",) if phone_kit else ())):
        for src in (stage / folder).rglob("*.swift"):
            code = src.read_text()
            if re.search(r"^(?!\s*//).*\bsg_\w+\(", code, re.M) and "import DeviceShell" not in code:
                code = "import DeviceShell\n" + code
            file = dest / "Sauger" / src.relative_to(stage)
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_text(code)
    for file in dest.rglob("*"):
        if file.suffix in (".swift", ".c", ".h") and re.search(
                r"posix_spawn|execve\(|fork\(|Process\(", file.read_text()):
            raise ValueError(f"External process API: {file}")
    return cfg


def remove_host_rpath(exe):
    # The Linux Swift driver injects its own absolute stdlib search directory.
    # Compact only the unsigned load command table, leaving all file offsets intact.
    with exe.open("r+b") as f, mmap.mmap(f.fileno(), 0) as data:
        entries = list(commands(data))
        if any(cmd == 0x1d for cmd, _ in entries):
            raise ValueError("Expected unsigned executable")
        keep = [raw for cmd, raw in entries if not (
            cmd == 0x8000001c and string_arg(raw).startswith("/") and
            not string_arg(raw).startswith("/usr/lib/"))]
        table = b"".join(keep)
        old_size, = struct.unpack_from("<I", data, 20)
        data[32:32 + old_size] = table.ljust(old_size, b"\0")
        struct.pack_into("<II", data, 16, len(keep), len(table))


def intent_outputs(stage, built, bundle_id):
    """Find SwiftBuild's official host output even if xtool copied only the executable."""
    outputs = set()
    for manifest in (stage / ".build").glob("out/Intermediates.noindex/XCBuildData/*.xcbuilddata/manifest.json"):
        for task in json.loads(manifest.read_text())["commands"].values():
            args = task.get("args", [])
            if not args or Path(args[0]).name != "appintentsmetadataprocessor":
                continue  # Empty AppIntentsMetadataTaskProducer gates are not extraction tasks.
            def option(key):
                return args[args.index(key) + 1] if key in args[:-1] else None
            if option("--bundle-identifier") != bundle_id or not option("--binary-file") or not option("--output"):
                continue
            exe = Path(option("--binary-file")).resolve()
            out = Path(option("--output")).resolve()
            if (not exe.is_relative_to(stage.resolve()) or not out.is_relative_to(stage.resolve())
                    or not exe.is_file() or not (out / "Metadata.appintents").is_dir()):
                continue
            if skyphone.sha(exe) == skyphone.sha(built / "Sauger"):
                outputs.add(out)
    if len(outputs) > 1:
        raise ValueError("Ambiguous generated AppIntents metadata")
    return next(iter(outputs), None)


def include_intents(built, app, report, stage=None):
    """Only consume metadata produced alongside this exact host."""
    source = built
    if stage and not (built / "Metadata.appintents").exists():
        source = intent_outputs(stage, built, report["bundle"]) or built
    directory = source / "Metadata.appintents"
    if not directory.exists():
        report["appIntents"] = {}
        print("No Metadata.appintents from the host toolchain. Shortcuts registration is unavailable.", flush=True)
        return
    entries = {}
    for path in directory.rglob("*"):
        if path.is_symlink() or not path.resolve().is_relative_to(source.resolve()):
            raise ValueError("Unexpected AppIntents metadata path")
        if path.is_file():
            name = path.relative_to(source).as_posix()
            entries[name] = sha(path.read_bytes())
    if directory.is_symlink() or not any(name.endswith(".actionsdata") and (source / name).stat().st_size
                                         for name in entries):
        raise ValueError("Incomplete generated Metadata.appintents")
    shutil.copytree(directory, app / directory.name)
    report["appIntents"] = entries


def package(stage, cfg, report, phone_kit=None, output_dir=None):
    built = stage / "xtool/Sauger.app"
    app = stage / "Payload/Sauger.app"
    app.mkdir(parents=True)
    for name in ("Sauger", "AppIcon.png"):
        shutil.copyfile(built / name, app / name)
    report["bundle"] = cfg["PRODUCT_BUNDLE_IDENTIFIER"]
    include_intents(built, app, report, stage)
    remove_host_rpath(app / "Sauger")
    info = plistlib.loads((built / "Info.plist").read_bytes())
    info.update(plistlib.loads((stage / "Info.plist").read_bytes()))
    info.update(CFBundleIdentifier=cfg["PRODUCT_BUNDLE_IDENTIFIER"],
                CFBundleShortVersionString=cfg["MARKETING_VERSION"],
                CFBundleVersion=cfg["CURRENT_PROJECT_VERSION"],
                CFBundleDevelopmentRegion="zh-Hans", CFBundleLocalizations=["zh-Hans"],
                SaugerGitHubClientID=cfg["SAUGER_GITHUB_CLIENT_ID"],
                BGTaskSchedulerPermittedIdentifiers=[cfg["PRODUCT_BUNDLE_IDENTIFIER"] + ".run.*"],
                UIApplicationSceneManifest={"UIApplicationSupportsMultipleScenes": True,
                                            "UISceneConfigurations": {}},
                UILaunchScreen={}, UIDeviceFamily=[1, 2],
                UISupportedInterfaceOrientations=["UIInterfaceOrientationPortrait"])
    (app / "Info.plist").write_bytes(plistlib.dumps(info))
    lite = bool(report.get("lite"))
    if lite:
        (app / "Sauger").chmod(0o755)
    else:
        node = Path("Frameworks/NodeMobile.framework")
        (app / node).mkdir(parents=True)
        shutil.copyfile(built / node / "Info.plist", app / node / "Info.plist")
        binary = (built / node / "NodeMobile").read_bytes()
        (app / node / "NodeMobile").write_bytes(strip_debug(binary))
        for exe in (app / "Sauger", app / node / "NodeMobile"):
            exe.chmod(0o755)
    shutil.copytree(stage / ".vendor/libgit2.xcframework/Licenses", app / "Notices/libgit2")
    shutil.copytree(stage / ".vendor/engine-licenses", app / "Notices/languages")
    if not lite:
        linux = stage / ".vendor/linux"
        for name in ("Debian.gz", "Debian.sha256"):
            shutil.copyfile(linux / name, app / name)
        runner = app / "Notices/LinuxRunner"
        runner.mkdir()
        for name in ("runner-LICENSE.md", "runner-LICENSE.IOS", "runner-SOURCE_ORIGIN.txt",
                     "runner-THIRD_PARTY_NOTICES.md", "runner-sources.txt", "debian-packages.txt",
                     "GPL-3.txt", "GPL-2.txt"):
            shutil.copyfile(linux / name, runner / name)
        report["linuxRunner"] = dict(seed=(linux / "Debian.sha256").read_text().strip(),
                                     sources=sha((linux / "runner-sources.txt").read_bytes()),
                                     archive=sha((linux / "runner.a").read_bytes()),
                                     packages=sha((linux / "debian-packages.txt").read_bytes()))
    mascots_src = stage / "App/BotMascots"
    if mascots_src.is_dir():
        mascots_dst = app / "BotMascots"
        mascots_dst.mkdir(parents=True, exist_ok=True)
        mascot_hashes = {}
        for asset in sorted(mascots_src.glob("*.webp")):
            shutil.copyfile(asset, mascots_dst / asset.name)
            mascot_hashes["BotMascots/" + asset.name] = sha(asset.read_bytes())
        orca_notice = mascots_src / "Orca-Bot-Assets-LICENSE.txt"
        if orca_notice.is_file():
            (app / "Notices/orca").mkdir(parents=True, exist_ok=True)
            shutil.copyfile(orca_notice, app / "Notices/orca/LICENSE.txt")
        if mascot_hashes:
            report["botMascots"] = mascot_hashes
    if "nyxian" in report:
        shutil.copytree(stage / "nyxian", app, dirs_exist_ok=True)
    if "liveProcess" in report:
        shutil.copytree(stage / "liveprocess", app, dirs_exist_ok=True)
        (app / "PlugIns/LiveProcess.appex/LiveProcess").chmod(0o755)
    if "skyPhone" in report:
        shutil.copytree(stage / "phone-resources", app, dirs_exist_ok=True)
    ipa = stage / IPA
    with zipfile.ZipFile(ipa, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as z:
        for path in sorted(app.rglob("*")):
            if path.is_file():
                z.write(path, path.relative_to(stage))
    probes = lite_asset_probes(stage) if lite else asset_probes(stage / "Engine/assets")
    report.update(version=info["CFBundleShortVersionString"], build=info["CFBundleVersion"],
                  bundle=info["CFBundleIdentifier"], client=info["SaugerGitHubClientID"],
                  assets=probes, size=ipa.stat().st_size,
                  sha256=sha(ipa.read_bytes()))
    verify(ipa, report)
    (stage / "build.json").write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n")
    (stage / (IPA + ".sha256")).write_text(report["sha256"] + "  " + IPA + "\n")
    has_nyxian = "nyxian" in report
    has_live = "liveProcess" in report
    if lite and has_live:
        output = DIST / "lite-liveprocess"
    elif lite:
        output = DIST / "lite"
    elif has_nyxian and has_live:
        output = DIST / "mdk-liveprocess"
    elif has_nyxian:
        output = DIST / "mdk"
    elif has_live:
        output = DIST / "liveprocess"
    else:
        output = DIST
    if phone_kit:
        output /= "skyphone-native"
    if "selectedSDK" in report:
        output /= "iphoneos-" + report["selectedSDK"]["version"]
    if output_dir is not None:
        output = output_dir
    output.mkdir(exist_ok=output_dir is None, parents=True)
    signing = skyphone.SIGNING_FILES if phone_kit else ()
    for name in signing:
        shutil.copyfile(stage / "SkyPhone/Tunnel" / name, stage / name)
    for name in (*signing, IPA, IPA + ".sha256", "build.json"):
        tmp = output / (name + ".partial")
        shutil.copyfile(stage / name, tmp)
        tmp.replace(output / name)
    print(output / IPA, flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--head", action="store_true", help="Use committed source instead of workspace")
    parser.add_argument("--lite", action="store_true", help="Build lightweight core app without embedded WASI/frontend/NodeMobile")
    parser.add_argument("--nyxian", action="store_true", help="Include the optional MDK compiler bundle")
    parser.add_argument("--live-process", action="store_true", help="Include the optional AGPL-3.0 LiveProcess.appex shell")
    parser.add_argument("--skyphone-native", action="store_true", help="Opt in to iOS 27 device control and SkyVoice")
    parser.add_argument("--skyphone-kit", type=Path, help="Verified arm64 inputs from SkyPhone/Validation/wsl.py")
    parser.add_argument("--output-dir", type=Path, help="Write this variant to a new, dedicated directory")
    local_sdk.add_options(parser)
    args = parser.parse_args()
    if args.output_dir and args.output_dir.exists():
        parser.error("--output-dir must be a new directory")
    if args.lite and args.nyxian:
        parser.error("--lite cannot be combined with --nyxian (use -Nyxian -LiveProcess for full compiler build, or Stage 4 native_dylib components)")
    try:
        skyphone.check_options(args.skyphone_native, args.skyphone_kit, args.sdk_version, args.lite, args.check_sdk)
        selected = local_sdk.select(args, release=True)
        supplied = args.skyphone_kit.resolve() if args.skyphone_kit else None
        if supplied:
            skyphone.validate_kit(supplied, selected[0], ROOT)
    except (OSError, ValueError) as error:
        parser.error(str(error))
    if args.check_sdk:
        with tempfile.TemporaryDirectory(prefix="sauger-sdk-") as tmp:
            local_sdk.isolated_env(Path(tmp), selected[1], selected[0])
        print("SDK check only. No compilation or packaging.")
        return
    DOWNLOADS.mkdir(parents=True, exist_ok=True)
    with (CACHE / "build.lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        sdk, versions = setup(selected[0] if selected else None)
        with tempfile.TemporaryDirectory(dir=CACHE, prefix="release-") as tmp:
            stage = Path(tmp)
            env = local_sdk.isolated_env(stage, selected[1], sdk) if selected else None
            report = snapshot(stage, args.head, args.nyxian, args.live_process, args.skyphone_native)
            kit = None
            if supplied:
                kit = stage / "phone-inputs"
                shutil.copytree(supplied, kit)
            report.update(sdk=sdk.name, tools=versions,
                          target="arm64-apple-ios27.0" if kit else "arm64-apple-ios17.0", configuration="Release")
            if args.lite:
                report["lite"] = True
            cfg = generate(stage, args.nyxian, args.live_process, sdk if selected else None, lite=args.lite, phone_kit=kit)
            bundle = selected[1] if selected else next(p for p in sdk.parents if p.name.endswith(".artifactbundle"))
            phone = skyphone.prepare_extensions(stage, cfg, sdk, bundle, kit)
            if phone:
                report["skyPhone"] = phone
            if args.nyxian:
                report["nyxian"] = nyxian.prepare(stage, sdk, fetch)
            if args.live_process:
                report["liveProcess"] = liveprocess.prepare(
                    stage, sdk, cfg,
                    bundle=selected[1] if selected else None,
                    remove_host_rpath=remove_host_rpath,
                )
            prepare(stage, sdk, lite=args.lite)
            subprocess.run(["xtool", "dev", "build", "-c", "release", "--triple", report["target"]],
                           cwd=stage, env=env, check=True)
            if selected:
                report["selectedSDK"] = selected[2]
                report["swiftBuildTasks"] = local_sdk.audit_build(stage, sdk, selected[2])
            package(stage, cfg, report, phone_kit=kit, output_dir=args.output_dir)


if __name__ == "__main__":
    main()

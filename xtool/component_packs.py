#!/usr/bin/env python3
"""Generate and validate official Sauger v1 split component ZIP packs."""

from __future__ import annotations

import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import zipfile

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))
import nyxian

ROOT = HERE.parent
DEFAULT_CACHE = Path.home() / ".cache/sauger-local-xtool"
DEFAULT_OUT = HERE / "dist/component-packs"
VALIDATOR = ROOT / "scripts/validate-components.py"

NATIVE_COMPILER_TOPOLOGICAL_LIBS = (
    "Frameworks/lib_CompilerSwiftSyntax.dylib",
    "Frameworks/lib_CompilerSwiftBasicFormat.dylib",
    "Frameworks/lib_CompilerSwiftDiagnostics.dylib",
    "Frameworks/lib_CompilerSwiftParser.dylib",
    "Frameworks/lib_CompilerSwiftIDEUtils.dylib",
    "Frameworks/lib_CompilerSwiftOperators.dylib",
    "Frameworks/lib_CompilerSwiftParserDiagnostics.dylib",
    "Frameworks/lib_CompilerSwiftSyntaxBuilder.dylib",
    "Frameworks/lib_CompilerSwiftIfConfig.dylib",
    "Frameworks/lib_CompilerSwiftLexicalLookup.dylib",
    "Frameworks/lib_CompilerSwiftSyntaxMacros.dylib",
    "Frameworks/lib_CompilerSwiftSyntaxMacroExpansion.dylib",
    "Frameworks/lib_CompilerSwiftCompilerPluginMessageHandling.dylib",
    "Frameworks/CoreCompiler.framework/CoreCompiler",
    "Frameworks/MobileDevelopmentKit.framework/MobileDevelopmentKit",
)

PINNED_ARCHIVES = {
    "runno-0.10.3.tgz": (
        "https://registry.npmjs.org/@runno/sandbox/-/sandbox-0.10.3.tgz",
        "dea5d72759983224d0ea976b442be8f3698c2257cee5d596def5239755aeac70",
    ),
    "frontend/vue-3.5.13.tgz": (
        "https://registry.npmjs.org/vue/-/vue-3.5.13.tgz",
        "d28cf28245139a84ab37fa3aee023be0857d235ad5887af5d856ccbe57a0e1df",
    ),
    "frontend/compiler-sfc-3.5.13.tgz": (
        "https://registry.npmjs.org/@vue/compiler-sfc/-/compiler-sfc-3.5.13.tgz",
        "dcb60c8aee871af3715e208a2a0f45c876821c100d528359fb27d1f3a00c4e9f",
    ),
    "frontend/react-18.3.1.tgz": (
        "https://registry.npmjs.org/react/-/react-18.3.1.tgz",
        "8d9bed01a672e7eaf387942d781ad47c6a43089a30a0306060f9fd5ac7870347",
    ),
    "frontend/react-dom-18.3.1.tgz": (
        "https://registry.npmjs.org/react-dom/-/react-dom-18.3.1.tgz",
        "031d4427a99f2f3f6cac18bbbf308594a67e4f47d10f4896fdec446505b040e0",
    ),
}

ZIP_FIXED_TIME = (2026, 1, 1, 0, 0, 0)


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def resolve_cached_archive(rel: str, cache_dir: Path) -> Path:
    url, expected_sha = PINNED_ARCHIVES[rel]
    downloads = cache_dir / "downloads"
    candidates = [downloads / rel, ROOT / ".vendor" / rel]
    for candidate in candidates:
        if candidate.is_file():
            digest = sha256_bytes(candidate.read_bytes())
            if digest == expected_sha:
                return candidate
            raise ValueError(f"SHA-256 mismatch for cached {candidate}: got {digest}, expected {expected_sha}")
    target = downloads / rel
    target.parent.mkdir(parents=True, exist_ok=True)
    tmp = target.with_suffix(target.suffix + ".part")
    subprocess.run(["curl", "-fsSL", "--retry", "3", "--max-time", "240", url, "-o", str(tmp)], check=True)
    digest = sha256_bytes(tmp.read_bytes())
    if digest != expected_sha:
        tmp.unlink(missing_ok=True)
        raise ValueError(f"SHA-256 mismatch for downloaded {rel}: got {digest}, expected {expected_sha}")
    tmp.replace(target)
    return target


def read_notice(name: str) -> str:
    path = ROOT / "Engine/notices" / name
    if not path.is_file():
        return ""
    return f"=== {name} ===\n" + path.read_text(encoding="utf-8", errors="replace").strip() + "\n"


def combine_licenses(sections: list[str]) -> bytes:
    body = "\n\n".join(s.strip() for s in sections if s and s.strip()) + "\n"
    return body.replace("\r\n", "\n").encode("utf-8")


def json_bytes(obj: dict) -> bytes:
    return (json.dumps(obj, indent=2, ensure_ascii=False) + "\n").encode("utf-8")


def checksums_bytes(files: dict[str, bytes]) -> bytes:
    lines = [
        f"{sha256_bytes(files[rel])}  {rel}"
        for rel in sorted(files)
        if rel != "checksums.sha256"
    ]
    return ("\n".join(lines) + "\n").encode("utf-8")


def finalize_component_files(files: dict[str, bytes]) -> dict[str, bytes]:
    out = dict(files)
    out["checksums.sha256"] = checksums_bytes(out)
    return out


def write_deterministic_zip(zip_path: Path, files: dict[str, bytes]) -> None:
    zip_path.parent.mkdir(parents=True, exist_ok=True)
    tmp = zip_path.with_suffix(zip_path.suffix + ".part")
    with zipfile.ZipFile(tmp, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
        for rel in sorted(files):
            info = zipfile.ZipInfo(filename=rel, date_time=ZIP_FIXED_TIME)
            info.compress_type = zipfile.ZIP_DEFLATED
            info.create_system = 3  # Unix
            is_exec = rel.startswith("Frameworks/") and not rel.endswith(".plist")
            info.external_attr = (0o100755 if is_exec else 0o100644) << 16
            info.flag_bits |= 0x800  # UTF-8 filename flag
            zf.writestr(info, files[rel])
    tmp.replace(zip_path)


def resolve_nyxian_pinned(name: str, cache_dir: Path) -> Path:
    url, expected_sha = nyxian.PINS[name]
    downloads = cache_dir / "downloads"
    target = downloads / name
    if target.is_file():
        digest = sha256_bytes(target.read_bytes())
        if digest == expected_sha:
            return target
        raise ValueError(f"SHA-256 mismatch for cached {target}: got {digest}, expected {expected_sha}")
    downloads.mkdir(parents=True, exist_ok=True)
    tmp = target.with_suffix(target.suffix + ".part")
    subprocess.run(["curl", "-fsSL", "--retry", "3", "--max-time", "300", url, "-o", str(tmp)], check=True)
    digest = sha256_bytes(tmp.read_bytes())
    if digest != expected_sha:
        tmp.unlink(missing_ok=True)
        raise ValueError(f"SHA-256 mismatch for downloaded {name}: got {digest}, expected {expected_sha}")
    tmp.replace(target)
    return target


def resolve_iphoneos_sdk(explicit_sdk_path: Path | None) -> Path:
    def extract_from_bundle(candidate: Path) -> Path | None:
        if (candidate / "SDKSettings.json").is_file() and (candidate / "usr/include").is_dir():
            return candidate
        spec_file = candidate / "swift-sdk.json"
        if spec_file.is_file():
            spec = json.loads(spec_file.read_text(encoding="utf-8"))
            triple = spec.get("targetTriples", {}).get("arm64-apple-ios")
            if triple:
                sdk_root = candidate / triple["sdkRootPath"]
                if (sdk_root / "usr/include").is_dir():
                    return sdk_root
        return None

    if explicit_sdk_path is not None:
        resolved = extract_from_bundle(explicit_sdk_path)
        if resolved is None:
            raise FileNotFoundError(f"Invalid iPhoneOS SDK path: {explicit_sdk_path}")
        return resolved

    candidates = [
        Path("/root/.cache/sauger-iphoneos-26.5/config/swiftpm/swift-sdks/darwin.artifactbundle"),
        *sorted((Path.home() / ".swiftpm/swift-sdks").glob("*.artifactbundle")),
    ]
    for cand in candidates:
        if cand.exists():
            resolved = extract_from_bundle(cand)
            if resolved is not None:
                return resolved
    raise FileNotFoundError("Missing iPhoneOS SDK (pass --sdk-path to build official.ios-native-compiler)")


def _macho_rpath_deps(data: bytes) -> list[str]:
    pos = 32
    count, size = struct.unpack_from("<II", data, 16)
    deps: list[str] = []
    for _ in range(count):
        kind, length = struct.unpack_from("<II", data, pos)
        if kind in (0xC, 0x80000018, 0x8000001F, 0x80000023):
            off, = struct.unpack_from("<I", data, pos + 8)
            dep = data[pos + off : pos + length].split(b"\0", 1)[0].decode("utf-8", "replace")
            if dep.startswith("@rpath/"):
                deps.append("Frameworks/" + dep[len("@rpath/"):])
        pos += length
    return deps


def build_native_compiler_pack(cache_dir: Path, sdk: Path) -> dict[str, bytes]:
    expected_set = {"Frameworks/" + name for name in nyxian.LIBS}
    if set(NATIVE_COMPILER_TOPOLOGICAL_LIBS) != expected_set or len(NATIVE_COMPILER_TOPOLOGICAL_LIBS) != 15:
        raise ValueError("NATIVE_COMPILER_TOPOLOGICAL_LIBS mismatch against nyxian.LIBS")

    def fetch(name: str) -> Path:
        return resolve_nyxian_pinned(name, cache_dir)

    with tempfile.TemporaryDirectory(prefix="sauger-native-compiler-pack-") as tmp:
        stage = Path(tmp)
        notices = stage / "nyxian/Notices/Nyxian"
        notices.mkdir(parents=True)
        for name in nyxian.LICENSES:
            shutil.copyfile(fetch(name), notices / name)
        shutil.copyfile(ROOT / "xtool/native/cmark.txt", notices / "cmark.txt")
        nyxian.build_runtime(stage, sdk, fetch(nyxian.CRT_SOURCE), notices)

        support: dict[str, io.BytesIO] = {}
        with tarfile.open(fetch(nyxian.HEADERS), "r|gz") as archive:
            for entry in archive:
                parts = Path(entry.name).parts
                if entry.isfile() and parts[1:] in (("Shared", "swift.zip"), ("Shared", "include.zip")):
                    support[parts[-1]] = io.BytesIO(archive.extractfile(entry).read())
                if (
                    not entry.isfile()
                    or len(parts) < 4
                    or parts[1] != "Frameworks"
                    or parts[2] not in nyxian.FRAMEWORKS
                ):
                    continue
                if parts[-1] == "CCSwiftCompiler.cpp":
                    data = archive.extractfile(entry).read()
                    (notices / "MIT.txt").write_bytes(data.split(b"\n#")[0])
                elif parts[-1] == "CFRuntime.h":
                    # Preserve only the APSL license attribution notice text, never ship CFRuntime.h header.
                    data = archive.extractfile(entry).read()
                    (notices / "CFRuntime.txt").write_bytes(data)

        nyxian.resources(stage / "nyxian/NativeToolchain", support)
        (notices / "Sources.txt").write_text(
            f"CoreCompiler and MobileDevelopmentKit 0.11.4 (MIT) from https://github.com/emexlab/Nyxian/tree/{nyxian.NX}/Frameworks\n"
            f"Apple CFRuntime.h source (APSL 2.0) included verbatim in CFRuntime.txt and available at\n"
            f"https://github.com/emexlab/Nyxian/blob/{nyxian.NX}/Frameworks/CoreCompiler/CFRuntime.h\n"
            f"LLVM-On-iOS build scripts (MIT) https://github.com/emexlab/LLVM-On-iOS/tree/{nyxian.LLVM}\n"
            f"LLVM, Clang, LLD, Swift, SwiftSyntax support libraries and headers: {nyxian.SWIFT}, Apache 2.0 with exceptions.\n"
            "Swift copyright Apple Inc. and the Swift project authors. See also cmark.txt.\n"
            "Arm64 builtins compiled locally from LLVM compiler-rt 21.1.8 under Apache 2.0 with LLVM exceptions.\n",
            encoding="utf-8",
        )

        fw = stage / "nyxian/Frameworks"
        forbidden_markers = (
            b"NXPhaseEngine",
            b"NXProject",
            b"LDEFilesFinder",
            b"LindChain",
            b"engineWithProject:error:",
            b"LiveShim",
            b"ksurface",
            b"ZSign",
            b"KextLoader",
            b"ServiceKit",
            b"applicationmgmtd",
        )
        forbidden_name_markers = ("EPSL", "NXPhaseEngine", "LindChain", ".tbd", "CFRuntime.h")
        with zipfile.ZipFile(fetch(nyxian.RELEASE)) as ipa:
            for name in sorted(nyxian.LIBS | {f"{f}.framework/Info.plist" for f in nyxian.FRAMEWORKS}):
                src = ("CoreCompiler.framework/Frameworks/" if name.endswith(".dylib") else "") + name
                dest = fw / name
                dest.parent.mkdir(parents=True, exist_ok=True)
                with ipa.open("Payload/Nyxian.app/Frameworks/" + src) as source, dest.open("wb") as output:
                    shutil.copyfileobj(source, output)
                if name in nyxian.LIBS:
                    binary = dest.read_bytes()
                    for marker in forbidden_markers:
                        if marker in binary:
                            raise ValueError(f"Forbidden marker {marker!r} found in {name}")

        # Verify topological order against actual Mach-O LC_LOAD_DYLIB dependencies.
        seen_so_far: set[str] = set()
        for rel in NATIVE_COMPILER_TOPOLOGICAL_LIBS:
            bin_bytes = (stage / "nyxian" / rel).read_bytes()
            for dep in _macho_rpath_deps(bin_bytes):
                if dep in expected_set and dep not in seen_so_far:
                    raise ValueError(f"Topological order violation: {rel} depends on {dep} which was not loaded earlier")
            seen_so_far.add(rel)

        manifest = {
            "format": "sauger.component.toolchain/v1",
            "id": "official.ios-native-compiler",
            "name": "iOS 原生编译器 (Swift 6.3.3 / Clang / LLD)",
            "version": "0.11.4",
            "summary": "CoreCompiler + MobileDevelopmentKit 0.11.4 侧载动态库与 NativeToolchain，需本机同 Team 证书重签加载",
            "author": "Sauger Official",
            "license": "MIT AND Apache-2.0 WITH LLVM-exception AND APSL-2.0",
            "homepage": "https://github.com/zhou0722jack/sauger",
            "min_sauger_version": "1.2.0",
            "requires_host": ["keychain_sign", "native_dylib_resign"],
            "dependencies": [],
            "permissions": ["workspace_read", "workspace_write", "keychain_sign"],
            "secrets": [],
            "checksums": "checksums.sha256",
            "toolchain": {
                "role": "native_dylib",
                "languages": ["swift", "c", "cpp", "objc", "objcpp"],
                "libraries": list(NATIVE_COMPILER_TOPOLOGICAL_LIBS),
                "native_toolchain": "NativeToolchain",
            },
        }

        pack_files: dict[str, bytes] = {
            "sauger.toolchain.json": json_bytes(manifest),
            "LICENSE": combine_licenses([
                (notices / "Sources.txt").read_text(encoding="utf-8", errors="replace"),
                (notices / "MIT.txt").read_text(encoding="utf-8", errors="replace"),
                (notices / "LLVM-On-iOS.txt").read_text(encoding="utf-8", errors="replace"),
            ]),
        }
        nyxian_root = stage / "nyxian"
        for path in sorted(nyxian_root.rglob("*")):
            if not path.is_file():
                continue
            rel = path.relative_to(nyxian_root).as_posix()
            for bad_name in forbidden_name_markers:
                if bad_name in rel:
                    raise ValueError(f"Forbidden file {rel!r} (matched {bad_name!r}) in native compiler pack")
            pack_files[rel] = path.read_bytes()

        return finalize_component_files(pack_files)


def extract_runno_assets(cache_dir: Path) -> tuple[dict[str, bytes], str]:
    archive = resolve_cached_archive("runno-0.10.3.tgz", cache_dir)
    wanted = (
        "python-3.11.3.wasm",
        "python-3.11.3.tar.gz",
        "wasmedge_quickjs.wasm",
        "clang.wasm",
        "wasm-ld.wasm",
        "clang-fs.tar.gz",
    )
    out: dict[str, bytes] = {}
    with tarfile.open(archive, "r:gz") as tar:
        runno_license = tar.extractfile("package/LICENSE").read().decode("utf-8", errors="replace")
        for asset in wanted:
            out[asset] = tar.extractfile("package/dist/langs/" + asset).read()
    return out, runno_license


def extract_frontend_assets(cache_dir: Path) -> tuple[dict[str, bytes], str]:
    sfc_wrapper = (ROOT / "ci/frontend-sfc.js").read_bytes()
    specs = [
        ("frontend/vue-3.5.13.tgz", "vue", {"dist/vue.runtime.esm-browser.prod.js": "vue.js"}),
        ("frontend/compiler-sfc-3.5.13.tgz", "@vue/compiler-sfc", {"dist/compiler-sfc.esm-browser.js": "compiler.js"}),
        (
            "frontend/react-18.3.1.tgz",
            "react",
            {
                "umd/react.production.min.js": "react.js",
                "cjs/react-jsx-runtime.production.min.js": "jsx.js",
            },
        ),
        ("frontend/react-dom-18.3.1.tgz", "react-dom", {"umd/react-dom.production.min.js": "dom.js"}),
    ]
    assets: dict[str, bytes] = {}
    license_sections: list[str] = []
    for rel, label, mapping in specs:
        archive = resolve_cached_archive(rel, cache_dir)
        with tarfile.open(archive, "r:gz") as tar:
            lic = tar.extractfile("package/LICENSE").read().decode("utf-8", errors="replace")
            license_sections.append(f"=== {label} LICENSE ===\n{lic.strip()}")
            for src, dst in mapping.items():
                raw = tar.extractfile("package/" + src).read()
                if dst == "compiler.js":
                    body, marker, exports = raw.rpartition(b"\nexport { ")
                    if not marker or b"parse$2 as parse" not in exports:
                        raise ValueError("Unexpected @vue/compiler-sfc bundle format")
                    raw = b"(function(){\n" + body + b"\n" + sfc_wrapper + b"\n})()"
                assets[dst] = raw
    return assets, "\n\n".join(license_sections)


def load_or_build_go_wasm(cache_dir: Path) -> tuple[bytes, str]:
    go_bin = cache_dir / "tools/go/bin/go"
    go_cmd = str(go_bin) if go_bin.is_file() else shutil.which("go")
    local_go_wasm = ROOT / "Engine/assets/go.wasm"
    if local_go_wasm.is_file():
        data = local_go_wasm.read_bytes()
        if data[:4] == b"\x00asm":
            go_bytes = data
        else:
            go_bytes = b""
    else:
        go_bytes = b""

    env = dict(os.environ)
    env.update(
        GOENV="off",
        GOTOOLCHAIN="local",
        GOPATH=str(cache_dir / "gopath"),
        GOCACHE=str(cache_dir / "gocache"),
        GOMODCACHE=str(cache_dir / "gopath/pkg/mod"),
        GOWORK="off",
    )
    if go_bin.is_file():
        env.pop("GOROOT", None)
        env["PATH"] = f"{go_bin.parent}:{env.get('PATH', '')}"

    if not go_bytes:
        if not go_cmd:
            raise RuntimeError("Missing go binary and Engine/assets/go.wasm; cannot build go.wasm")
        with tempfile.TemporaryDirectory(prefix="sauger-go-wasm-") as tmp:
            out_wasm = Path(tmp) / "go.wasm"
            subprocess.run(
                [go_cmd, "build", "-trimpath", "-ldflags=-s -w", "-o", str(out_wasm), "."],
                cwd=ROOT / "Engine/gorunner",
                env=dict(env, GOOS="wasip1", GOARCH="wasm", CGO_ENABLED="0"),
                check=True,
            )
            go_bytes = out_wasm.read_bytes()

    license_sections: list[str] = []
    yaegi_candidates = sorted((cache_dir / "gopath/pkg/mod/github.com/traefik").glob("yaegi@*/LICENSE"))
    if yaegi_candidates:
        license_sections.append("=== github.com/traefik/yaegi LICENSE ===\n" + yaegi_candidates[-1].read_text(encoding="utf-8", errors="replace").strip())
    elif go_cmd:
        try:
            yaegi_dir = subprocess.check_output(
                [go_cmd, "list", "-m", "-f", "{{.Dir}}", "github.com/traefik/yaegi"],
                cwd=ROOT / "Engine/gorunner",
                env=env,
                text=True,
            ).strip()
            if yaegi_dir and (Path(yaegi_dir) / "LICENSE").is_file():
                license_sections.append("=== github.com/traefik/yaegi LICENSE ===\n" + (Path(yaegi_dir) / "LICENSE").read_text(encoding="utf-8", errors="replace").strip())
        except Exception:
            pass
    go_lic = cache_dir / "tools/go/LICENSE"
    if go_lic.is_file():
        license_sections.append("=== Go Standard Library LICENSE ===\n" + go_lic.read_text(encoding="utf-8", errors="replace").strip())
    if not license_sections:
        license_sections.append(
            "Yaegi is licensed under the Apache License 2.0.\n"
            "The Go standard library is licensed under the BSD-3-Clause License."
        )
    return go_bytes, "\n\n".join(license_sections)


def load_example_component(name: str, default_license_text: str) -> dict[str, bytes]:
    src_dir = ROOT / "Examples/Components" / name
    if not src_dir.is_dir():
        raise FileNotFoundError(f"Missing example component directory: {src_dir}")
    files: dict[str, bytes] = {}
    for path in sorted(src_dir.rglob("*")):
        if not path.is_file():
            continue
        rel = path.relative_to(src_dir).as_posix()
        if rel == "checksums.sha256":
            continue
        data = path.read_bytes()
        if path.suffix in (".json", ".md", ".txt", ".plist", ".js"):
            data = data.replace(b"\r\n", b"\n")
        files[rel] = data
    if "LICENSE" not in files:
        files["LICENSE"] = default_license_text.encode("utf-8")
    return finalize_component_files(files)


def build_all_packs(cache_dir: Path, out_dir: Path, sdk_path: Path | None = None) -> list[Path]:
    runno_assets, runno_license = extract_runno_assets(cache_dir)
    frontend_assets, frontend_license = extract_frontend_assets(cache_dir)
    go_wasm, go_license = load_or_build_go_wasm(cache_dir)
    sdk = resolve_iphoneos_sdk(sdk_path)
    native_compiler_files = build_native_compiler_pack(cache_dir, sdk)

    mit_stub = (
        "MIT License\n\n"
        "Copyright (c) Sauger Contributors\n\n"
        "Permission is hereby granted, free of charge, to any person obtaining a copy\n"
        "of this software and associated documentation files (the \"Software\"), to deal\n"
        "in the Software without restriction, including without limitation the rights\n"
        "to use, copy, modify, merge, publish, distribute, sublicense, and/or sell\n"
        "copies of the Software, subject to the following conditions:\n"
        "THE SOFTWARE IS PROVIDED \"AS IS\", WITHOUT WARRANTY OF ANY KIND.\n"
    )

    # 1. official.python-3.11-wasi-3.11.3.zip
    python_manifest = {
        "format": "sauger.component.runtime/v1",
        "id": "official.python-3.11-wasi",
        "name": "Python 3.11 (WASI)",
        "version": "3.11.3",
        "summary": "离线 Python 3.11 WASI 运行时与标准库，支持 python / python3 / unittest 执行",
        "author": "Sauger Official",
        "license": "PSF-2.0 AND Apache-2.0",
        "homepage": "https://github.com/zhou0722jack/sauger",
        "min_sauger_version": "1.2.0",
        "requires_host": ["wasi"],
        "dependencies": [],
        "permissions": ["workspace_read", "workspace_write"],
        "secrets": [],
        "checksums": "checksums.sha256",
        "runtime": {
            "language": "python",
            "engine": "wasi",
            "wasm": "bin/python-3.11.3.wasm",
            "sysroot": "sysroot/python-3.11.3.tar.gz",
            "commands": ["python", "python3", "test-python"],
            "file_extensions": [".py"],
            "default_timeout_seconds": 90,
            "memory_limit_mb": 680,
        },
    }
    python_files = finalize_component_files({
        "sauger.runtime.json": json_bytes(python_manifest),
        "LICENSE": combine_licenses([
            read_notice("CPython-3.11.3.txt"),
            read_notice("VMware-WASI.txt"),
            read_notice("wasi-libc.txt"),
            "=== @runno/sandbox LICENSE ===\n" + runno_license,
        ]),
        "bin/python-3.11.3.wasm": runno_assets["python-3.11.3.wasm"],
        "sysroot/python-3.11.3.tar.gz": runno_assets["python-3.11.3.tar.gz"],
    })

    # 2. official.quickjs-wasi-0.10.3.zip
    quickjs_manifest = {
        "format": "sauger.component.runtime/v1",
        "id": "official.quickjs-wasi",
        "name": "QuickJS / Node (WASI)",
        "version": "0.10.3",
        "summary": "轻量级离线 JavaScript 与 CommonJS node 兼容层 WASI 运行时",
        "author": "Sauger Official",
        "license": "MIT AND Apache-2.0",
        "homepage": "https://github.com/zhou0722jack/sauger",
        "min_sauger_version": "1.2.0",
        "requires_host": ["wasi"],
        "dependencies": [],
        "permissions": ["workspace_read", "workspace_write"],
        "secrets": [],
        "checksums": "checksums.sha256",
        "runtime": {
            "language": "js",
            "engine": "wasi",
            "wasm": "bin/wasmedge_quickjs.wasm",
            "commands": ["js", "qjs", "quickjs", "node"],
            "file_extensions": [".js", ".mjs", ".cjs"],
            "default_timeout_seconds": 90,
            "memory_limit_mb": 256,
        },
    }
    quickjs_files = finalize_component_files({
        "sauger.runtime.json": json_bytes(quickjs_manifest),
        "LICENSE": combine_licenses([
            read_notice("QuickJS.txt"),
            read_notice("WasmEdge-QuickJS.txt"),
            "=== @runno/sandbox LICENSE ===\n" + runno_license,
        ]),
        "bin/wasmedge_quickjs.wasm": runno_assets["wasmedge_quickjs.wasm"],
    })

    # 3. official.go-yaegi-wasi-1.0.0.zip
    go_manifest = {
        "format": "sauger.component.runtime/v1",
        "id": "official.go-yaegi-wasi",
        "name": "Go / Yaegi (WASI)",
        "version": "1.0.0",
        "summary": "离线 Go (Yaegi) WASI 运行时，支持单文件与 go.mod 本地项目运行",
        "author": "Sauger Official",
        "license": "Apache-2.0 AND BSD-3-Clause",
        "homepage": "https://github.com/zhou0722jack/sauger",
        "min_sauger_version": "1.2.0",
        "requires_host": ["wasi"],
        "dependencies": [],
        "permissions": ["workspace_read", "workspace_write"],
        "secrets": [],
        "checksums": "checksums.sha256",
        "runtime": {
            "language": "go",
            "engine": "wasi",
            "wasm": "bin/go.wasm",
            "commands": ["go"],
            "file_extensions": [".go"],
            "default_timeout_seconds": 180,
            "memory_limit_mb": 2048,
        },
    }
    go_files = finalize_component_files({
        "sauger.runtime.json": json_bytes(go_manifest),
        "LICENSE": combine_licenses([go_license]),
        "bin/go.wasm": go_wasm,
    })

    # 4. official.clang-wasi-0.10.3.zip
    clang_manifest = {
        "format": "sauger.component.toolchain/v1",
        "id": "official.clang-wasi",
        "name": "Clang / C++ (WASI)",
        "version": "0.10.3",
        "summary": "离线 C / C++17 WASI 编译器、wasm-ld 链接器与标准库 sysroot",
        "author": "Sauger Official",
        "license": "Apache-2.0 WITH LLVM-exception AND MIT",
        "homepage": "https://github.com/zhou0722jack/sauger",
        "min_sauger_version": "1.2.0",
        "requires_host": ["wasi"],
        "dependencies": [],
        "permissions": ["workspace_read", "workspace_write"],
        "secrets": [],
        "checksums": "checksums.sha256",
        "toolchain": {
            "role": "wasi_compiler",
            "languages": ["c", "cpp"],
            "compiler_wasm": "bin/clang.wasm",
            "linker_wasm": "bin/wasm-ld.wasm",
            "sysroot": "sysroot/clang-fs.tar.gz",
        },
    }
    clang_files = finalize_component_files({
        "sauger.toolchain.json": json_bytes(clang_manifest),
        "LICENSE": combine_licenses([
            read_notice("LLVM.txt"),
            read_notice("clang.txt"),
            read_notice("LLD.txt"),
            read_notice("libcxx.txt"),
            read_notice("libcxxabi.txt"),
            read_notice("wasi-libc.txt"),
            read_notice("wasi-libc-MIT.txt"),
            read_notice("wasi-libc-ApacheLLVM.txt"),
            read_notice("musl.txt"),
            read_notice("musl-fts.txt"),
            read_notice("cloudlibc.txt"),
            "=== @runno/sandbox LICENSE ===\n" + runno_license,
        ]),
        "bin/clang.wasm": runno_assets["clang.wasm"],
        "bin/wasm-ld.wasm": runno_assets["wasm-ld.wasm"],
        "sysroot/clang-fs.tar.gz": runno_assets["clang-fs.tar.gz"],
    })

    # 5. official.vue-react-preview-1.0.0.zip
    frontend_manifest = {
        "format": "sauger.component.workspace/v1",
        "id": "official.vue-react-preview",
        "name": "Vue 3 / React 18 离线预览组件",
        "version": "1.0.0",
        "summary": "提供离线 Vue 3 SFC 编译器与 React 18 运行时模块，支持本地 HTML / Vite 预览",
        "author": "Sauger Official",
        "license": "MIT",
        "homepage": "https://github.com/zhou0722jack/sauger",
        "min_sauger_version": "1.2.0",
        "requires_host": ["wasi", "wkwebview"],
        "dependencies": [],
        "permissions": ["workspace_read"],
        "secrets": [],
        "checksums": "checksums.sha256",
        "workspace": {
            "surface": "web_preview",
            "frontend_assets": [
                "frontend/compiler.js",
                "frontend/vue.js",
                "frontend/react.js",
                "frontend/jsx.js",
                "frontend/dom.js",
            ],
        },
    }
    frontend_files = finalize_component_files({
        "sauger.workspace.json": json_bytes(frontend_manifest),
        "LICENSE": combine_licenses([frontend_license]),
        "frontend/compiler.js": frontend_assets["compiler.js"],
        "frontend/vue.js": frontend_assets["vue.js"],
        "frontend/react.js": frontend_assets["react.js"],
        "frontend/jsx.js": frontend_assets["jsx.js"],
        "frontend/dom.js": frontend_assets["dom.js"],
    })

    # 6. official.starter-bundle-1.0.0.zip
    swift_conventions_files = load_example_component("swift-conventions", mit_stub)
    sim_devices_files = load_example_component("sim-devices", mit_stub)
    bundle_manifest = {
        "format": "sauger.component.bundle/v1",
        "id": "official.starter-bundle",
        "name": "Sauger 轻量化起步套装",
        "version": "1.0.0",
        "summary": "一键导入 QuickJS 运行时、Vue/React 离线预览、Swift 编码规范与测试机型预设",
        "author": "Sauger Official",
        "license": "MIT AND Apache-2.0",
        "homepage": "https://github.com/zhou0722jack/sauger",
        "min_sauger_version": "1.2.0",
        "requires_host": [],
        "dependencies": [],
        "permissions": [],
        "secrets": [],
        "checksums": "checksums.sha256",
        "bundle": {
            "components": [
                {"path": "packages/quickjs-wasi", "optional": False},
                {"path": "packages/vue-react-preview", "optional": False},
                {"path": "packages/swift-conventions", "optional": False},
                {"path": "packages/sim-devices", "optional": True},
            ]
        },
    }
    bundle_raw: dict[str, bytes] = {
        "sauger.bundle.json": json_bytes(bundle_manifest),
        "LICENSE": combine_licenses([
            "=== Sauger Official Starter Bundle ===\nContains QuickJS WASI, Vue/React Preview, Swift Conventions, and Simulator Devices.",
            quickjs_files["LICENSE"].decode("utf-8", errors="replace"),
            frontend_files["LICENSE"].decode("utf-8", errors="replace"),
            mit_stub,
        ]),
    }
    for prefix, subfiles in (
        ("packages/quickjs-wasi", quickjs_files),
        ("packages/vue-react-preview", frontend_files),
        ("packages/swift-conventions", swift_conventions_files),
        ("packages/sim-devices", sim_devices_files),
    ):
        for rel, content in subfiles.items():
            bundle_raw[f"{prefix}/{rel}"] = content
    bundle_files = finalize_component_files(bundle_raw)

    packs = [
        ("official.python-3.11-wasi-3.11.3.zip", python_files),
        ("official.quickjs-wasi-0.10.3.zip", quickjs_files),
        ("official.go-yaegi-wasi-1.0.0.zip", go_files),
        ("official.clang-wasi-0.10.3.zip", clang_files),
        ("official.vue-react-preview-1.0.0.zip", frontend_files),
        ("official.starter-bundle-1.0.0.zip", bundle_files),
        ("official.ios-native-compiler-0.11.4.zip", native_compiler_files),
    ]

    out_dir.mkdir(parents=True, exist_ok=True)
    produced: list[Path] = []
    sha_lines: list[str] = []
    for filename, content_map in packs:
        zip_path = out_dir / filename
        write_deterministic_zip(zip_path, content_map)
        raw = zip_path.read_bytes()
        digest = sha256_bytes(raw)
        sha_lines.append(f"{digest}  {filename}")
        produced.append(zip_path)
        print(f"[PACK] {filename:42s} {len(raw):10d} bytes  SHA256 {digest}", flush=True)

    sha_lines.sort(key=lambda line: line.split("  ", 1)[1])
    sums_path = out_dir / "SHA256SUMS.txt"
    sums_path.write_text("\n".join(sha_lines) + "\n", encoding="utf-8")
    print(f"[SUMS] {sums_path}", flush=True)

    # Validate every generated ZIP with scripts/validate-components.py
    subprocess.run(
        [sys.executable, str(VALIDATOR), *[str(p) for p in produced]],
        check=True,
    )
    return produced


def main() -> int:
    parser = argparse.ArgumentParser(description="Build and validate official Sauger split component ZIP packs.")
    parser.add_argument("--cache-dir", type=Path, default=DEFAULT_CACHE)
    parser.add_argument("--out-dir", type=Path, default=DEFAULT_OUT)
    parser.add_argument("--sdk-path", type=Path, default=None)
    args = parser.parse_args()
    build_all_packs(args.cache_dir, args.out_dir, sdk_path=args.sdk_path)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

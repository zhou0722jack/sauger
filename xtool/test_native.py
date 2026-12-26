"""Local cross-compilation and actual SaugerCore ZIP export tests, no device or CI.
Run from Ubuntu-xtool with python3 -B xtool/test_native.py.
"""
from pathlib import Path
import argparse
import hashlib
import json
import os
import plistlib
import re
import shutil
import struct
import subprocess
import tempfile
import zipfile

import build
import local_sdk
import nyxian
from verify import check, commands

ROOT = Path(__file__).resolve().parent.parent


def test(work, fixtures, sdk, sdk_bundle, frontend):
    version = json.loads((sdk / "SDKSettings.json").read_text())["Version"]
    linker = sdk_bundle / "toolset/bin/ld64.lld"
    shutil.copytree(ROOT / "xtool/native", work / "xtool/native")
    nyxian.prepare(work, sdk, build.fetch)
    tools = work / "nyxian/NativeToolchain"
    if version == "26.5":
        # The xtool platform adds XCTest symlinks outside the SDK. Exercise
        # app discovery against the untouched device SDK from the same XIP.
        original = sdk_bundle / "Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk"
        if not sdk.is_relative_to(sdk_bundle / "Developer") or not original.is_dir():
            original = sdk
        check(local_sdk.inspect(original, version) == local_sdk.inspect(sdk, version), "matching device SDK")
        subprocess.run(["swift", "test", "--scratch-path", work / "discovery", "--jobs", "4",
                        "--filter", "NativeBuildTests.testLocalSDKDiscovery"], cwd=ROOT, check=True,
                       env=dict(os.environ, SAUGER_TEST_IPHONEOS_SDK=str(original),
                                SAUGER_TEST_NATIVE_TOOLS=str(tools)))
    src = work / "src"
    src.mkdir()
    overlay = src / "inputs.json"
    overlay.write_text(json.dumps({"version": 0, "redirecting-with": "redirect-only", "roots": [
        {"type": "directory-remap", "name": str(d), "external-contents": str(d)} for d in (src, tools, sdk)]}))
    target = "arm64-apple-ios17.0"
    clang = ["clang", "-target", target, "-c", "-ivfsoverlay", overlay, "-resource-dir", tools / "swift/clang",
             "-fno-gnu-inline-asm", "-ferror-limit=12"]
    base = [linker, "-arch", "arm64", "-platform_version", "ios", "17.0", version, "-no_adhoc_codesign",
            "-rpath", "@executable_path/Frameworks"]
    libs = ["-syslibroot", sdk, "-L" + str(sdk / "usr/lib"), "-L" + str(sdk / "usr/lib/swift"),
            "-F" + str(sdk / "System/Library/Frameworks"), "-lSystem", "-lobjc"]
    crt = tools / nyxian.CRT

    def run(*args):
        subprocess.run(args, check=True, cwd=work)

    def image(file, kind):
        data = file.read_bytes()
        check(struct.unpack_from("<4I", data) == (0xfeedfacf, 0x100000c, 0, kind), file.name)
        entries = dict(commands(data))
        check(0x1d not in entries and struct.unpack_from("<I", entries[0x32], 8)[0] == 2, "unsigned iOS")
        if kind in (2, 6):
            components = [int(x) for x in version.split(".")]
            encoded = sum(v << shift for v, shift in zip(components, [16, 8, 0]))
            check(struct.unpack_from("<I", entries[0x32], 16)[0] == encoded, "linked SDK version")
        print("arm64 iPhoneOS", file.name, len(data), flush=True)
        return data

    for ext, text in {
        "c": "#include <stddef.h>\nint main(void) { return 0; }",
        "m": "#import <Foundation/Foundation.h>\nint main(void) { return (int)@\"hi\".length; }",
        "cpp": "#include <vector>\nint main() { return std::vector<int>{0}.front(); }",
        "mm": "#import <Foundation/Foundation.h>\n#include <vector>\nint main() { return std::vector<int>{(int)@\"hi\".length}.front(); }"
    }.items():
        source = src / ("main." + ext)
        source.write_text(text)
        obj, executable = work / (ext + ".o"), work / ("main-" + ext)
        flags = ["-isysroot", sdk, "-fmodules", "-fmodules-cache-path=" + str(work / "modules")]
        if ext == "c":
            flags = ["-nostdinc", "-isystem", tools / "swift/clang/include", "-fno-stack-protector"]
        if ext in ("mm", "m"):
            flags += ["-fobjc-arc"]
        if ext in ("cpp", "mm"):
            flags += ["-std=c++17"]
        run(*clang, *flags, source, "-o", obj)
        image(obj, 1)
        run(*base, "-e", "_main", *([] if ext == "c" else libs + ["-lc++"]), obj, crt, "-o", executable)
        image(executable, 2)
    outside = work / "outside.h"
    outside.write_text("#define OUTSIDE 1")
    (src / "invalid.c").write_text(f'#include "{outside}"\n')
    result = subprocess.run(clang + ["-nostdinc", src / "invalid.c", "-o", work / "invalid.o"],
                            cwd=work, capture_output=True)
    check(result.returncode != 0 and b"file not found" in result.stderr, "Clang VFS isolation")

    sample = ROOT / "Examples/NativeBuild/HelloSwiftUI"
    shutil.copyfile(sample / "App.swift", src / "App.swift")
    flags = ["-target", target, "-sdk", sdk, "-resource-dir", tools / "swift",
             "-module-cache-path", src / "modules", "-vfsoverlay", overlay,
             "-Xcc", "-ivfsoverlay", "-Xcc", overlay, "-enable-objc-interop", "-parse-as-library",
             "-module-name", "SaugerModule", src / "App.swift"]
    print(f"HelloSwiftUI/App.swift typecheck + compile against {sdk}", flush=True)
    run(frontend, "-typecheck", *flags)
    print("Swift typecheck OK", flush=True)
    run(frontend, "-c", *flags, "-o", work / "Swift.o")
    image(work / "Swift.o", 1)
    run(*base, "-e", "_main", *libs, "-rpath", "/usr/lib/swift", "-lswiftCore", work / "Swift.o", crt, "-o", work / "Demo")
    demo = image(work / "Demo", 2)
    (fixtures / "Objects").mkdir()
    for name in ("c", "cpp", "m", "mm", "Swift"):
        shutil.copy(work / (name + ".o"), fixtures / "Objects")

    def bundle(name, data):
        folder = fixtures / (name + ".app")
        folder.mkdir()
        info = dict(CFBundleIdentifier="local.sauger.example", CFBundlePackageType="APPL",
                    CFBundleExecutable=name, CFBundleVersion="1", CFBundleShortVersionString="1.0")
        (folder / "Info.plist").write_bytes(plistlib.dumps(info))
        (folder / name).write_bytes(data)
        return folder

    folder = bundle("Demo", demo)
    (folder / "demo.strings").write_text('"title" = "Sauger";')
    (folder / ".env").write_text("excluded")
    (folder / "Config.json").write_text("{}")
    (folder / "iPhoneOS.sdk").mkdir()
    (folder / "iPhoneOS.sdk/invalid.png").write_bytes(b"excluded")
    shutil.copytree(sample, fixtures / "Source")
    # A real dylib and a consumer, plus a second consumer with a missing dependency.
    (src / "Kit.c").write_text("int answer(void){return 42;}")
    (src / "consumer.c").write_text("int answer(void); int main(void){return answer();}")
    for file in ("Kit", "consumer"):
        run(*clang, "-nostdinc", src / (file + ".c"), "-o", work / (file + ".o"))
    run(*base, "-dylib", "-install_name", "@rpath/Kit.framework/Kit", *libs, work / "Kit.o", "-o", work / "Kit")
    run(*base, *libs, work / "consumer.o", work / "Kit", "-o", work / "consumer")
    consumer = image(work / "consumer", 2)
    kit = bundle("WithKit", consumer) / "Frameworks/Kit.framework"
    kit.mkdir(parents=True)
    (kit / "Kit").write_bytes(image(work / "Kit", 6))
    (kit / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "Kit", "CFBundlePackageType": "FMWK"}))
    bundle("Missing", consumer)
    (bundle("Escaped", demo) / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "../Demo"}))
    for name, replacement in (("Simulator", 7), ("Signed", 0x1d)):
        data = bytearray(demo)
        pos = 32
        for kind, raw in commands(data):
            if kind == 0x32:
                struct.pack_into("<I", data, pos + (8 if name == "Simulator" else 0), replacement)
                break
            pos += len(raw)
        bundle(name, data)

    def windows(path):
        return subprocess.check_output(["wslpath", "-w", path], text=True).strip()

    # Exercise the same Swift export and LocalTools dispatch as the app.
    env = dict(os.environ, SAUGER_NATIVE_FIXTURE=windows(fixtures),
               WSLENV=os.environ.get("WSLENV", "") + ":SAUGER_NATIVE_FIXTURE")
    subprocess.run(["swift.exe", "test", "--scratch-path", windows(fixtures.parent / "scratch"),
                    "--jobs", "5", "--filter", "NativeBuildTests"], cwd=ROOT, env=env, check=True)
    archives = list(fixtures.rglob("*.ipa"))
    check(sorted(p.stem for p in archives) == ["Demo", "HelloSauger", "WithKit"], "export set")
    for ipa in archives:
        name = ipa.stem
        prefix = f"Payload/{name}.app/"
        expected = {"Info.plist", name}
        if name == "WithKit":
            expected |= {"Frameworks/Kit.framework/Kit", "Frameworks/Kit.framework/Info.plist"}
        else:
            expected.add("zh-Hans.lproj/Localizable.strings" if name == "HelloSauger" else "demo.strings")
        with zipfile.ZipFile(ipa) as z:
            check(z.testzip() is None, "ZIP CRC")
            check(set(z.namelist()) == {prefix + item for item in expected}, "IPA paths")
            check(z.read(prefix + name) == (consumer if name == "WithKit" else demo), "executable")
            check(plistlib.loads(z.read(prefix + "Info.plist"))["CFBundleExecutable"] == name, "plist")
            for item in expected:
                mode = z.getinfo(prefix + item).external_attr >> 16
                check(mode == (0o100755 if item == name or item.endswith("/Kit") else 0o100644), "permissions")
        print("Verified", ipa.name, ipa.stat().st_size, hashlib.sha256(ipa.read_bytes()).hexdigest())


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    local_sdk.add_options(parser)
    parser.add_argument("--swift-frontend", default=os.environ.get("SAUGER_TEST_FRONTEND", "swift-frontend"))
    args = parser.parse_args()
    try:
        selected = local_sdk.select(args)
        sdk = (selected[0] if selected else local_sdk.bundle_sdk(local_sdk.DEFAULT_BUNDLE)).resolve(strict=True)
        sdk_bundle = (selected and selected[1]) or local_sdk.DEFAULT_BUNDLE
        frontend = shutil.which(args.swift_frontend)
        if not frontend:
            parser.error("Missing requested Swift frontend")
        frontend = str(Path(frontend).absolute())
        version_text = subprocess.check_output([frontend, "-version"], text=True).splitlines()[0]
        print(version_text, flush=True)
        if args.sdk_version == "26.5" and not re.search(r"Swift version 6\.3\.3\b", version_text):
            parser.error("26.5 Nyxian check requires --swift-frontend pointing to Swift 6.3.3")
    except (OSError, ValueError) as error:
        parser.error(str(error))
    if args.check_sdk:
        print("SDK and frontend check only. No compilation or packaging.")
        raise SystemExit(0)
    out = ROOT / "xtool/dist/native-tests"
    if selected:
        out /= "iphoneos-" + args.sdk_version
    out.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="native-test-") as work:
        test(Path(work), Path(tempfile.mkdtemp(dir=out, prefix="fixture-")), sdk, sdk_bundle, frontend)

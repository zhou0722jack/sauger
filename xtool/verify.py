"""Validate the actual IPA, including Mach-O commands and embedded WASI assets."""
import base64
import hashlib
import json
from pathlib import Path
import plistlib
import re
import stat
import struct
import zipfile
import nyxian
import local_sdk

ROOT = "Payload/Sauger.app/"
NODE = "Frameworks/NodeMobile.framework/NodeMobile"
# Unsigned arm64 v18.20.4 after Xcode Release stripping (iOS run 51933895291).
NODE_SHA256 = "e6523c956baf4c9ed89710233d3c160b890c4f72d90a85b23bc8f5b586783e45"
EMBEDDED = ("go.wasm", "wasmedge_quickjs.wasm", "python-3.11.3.wasm", "clang.wasm",
            "clang-fs.tar.gz", "python-3.11.3.tar.gz", "wasm-ld.wasm",
            "frontend/compiler.js", "frontend/vue.js", "frontend/react.js",
            "frontend/jsx.js", "frontend/dom.js")
DEFERRED = ("swift-frontend.wasm.gz", "objc-clang.gz", "miri.wasm")
BOT_MASCOTS = ("A1", "B1", "D1", "E1", "F1", "G1", "H1", "H2", "I1", "J1",
               "K2", "L2", "M1", "N1", "O1", "P3", "Q1", "R3", "S2", "T1")


def check(ok, what):
    if not ok:
        raise ValueError(f"Failed verification: {what}")


def asset_probes(folder):
    probes = {}
    for name in EMBEDDED + DEFERRED:
        data = (folder / name).read_bytes()
        offset = min(len(data) - 512, 32768)
        marker = data[offset:offset + 512]
        check(len(marker) == 512, name)
        probes[name] = dict(marker=base64.b64encode(marker).decode(), offset=offset,
                            size=len(data), sha256=hashlib.sha256(data).hexdigest())
    return probes


def commands(data):
    pos = 32
    count, size = struct.unpack_from("<II", data, 16)
    for _ in range(count):
        kind, length = struct.unpack_from("<II", data, pos)
        check(length >= 8 and pos + length <= 32 + size, "load command size")
        yield kind, data[pos:pos+length]
        pos += length
    check(pos == 32 + size, "Mach-O command table")


def string_arg(command):
    offset, = struct.unpack_from("<I", command, 8)
    return command[offset:].split(b"\0", 1)[0].decode()


def check_macho(data, main, native=False, library=None):
    magic, arch, _, kind = struct.unpack_from("<4I", data)
    check((magic, arch, kind) == (0xfeedfacf, 0x100000c, 2 if main else 6), "arm64 Mach-O type")
    versions, deps, paths = [], [], []
    for cmd, raw in commands(data):
        check(cmd != 0x1d, "unexpected LC_CODE_SIGNATURE")
        if cmd == 0x32:
            versions.append(struct.unpack_from("<II", raw, 8))
        elif cmd in (0xc, 0x80000018, 0x8000001f, 0x80000023):
            deps.append(string_arg(raw))
        elif cmd == 0x8000001c:
            paths.append(string_arg(raw))
        elif cmd == 0xd:
            check(not main and string_arg(raw) == "@rpath/" + (library or NODE[11:]), "install name")
    check(len(versions) == 1 and versions[0][0] == 2, "iPhoneOS platform")
    check(versions[0][1] == 17 << 16 if main else versions[0][1] <= 17 << 16, "minimum iOS")
    extra = [dep for dep in deps if not dep.startswith(("/System/Library/", "/usr/lib/"))]
    expected = {"@rpath/" + NODE[11:]} if main else set()
    if main and native:
        expected |= {f"@rpath/{f}.framework/{f}" for f in nyxian.FRAMEWORKS}
    if library == "CoreCompiler.framework/CoreCompiler":
        expected = {"@rpath/" + f for f in nyxian.LIBS if f.endswith(".dylib")}
    elif library == "MobileDevelopmentKit.framework/MobileDevelopmentKit":
        expected = {"@rpath/CoreCompiler.framework/CoreCompiler"}
    elif library:
        check(set(extra) <= {"@rpath/" + f for f in nyxian.LIBS if f.endswith(".dylib")}, library)
        expected = set(extra)
    check(set(extra) == expected, f"dependencies {extra}")
    if not library:
        check("@executable_path/Frameworks" in paths, "framework search path")
    check(all(p.startswith(("@executable_path/", "@loader_path", "/usr/lib/")) for p in paths), paths)
    if main:
        for symbol in (b"_sg_runtime_execute", b"_sg_git_action", b"_git_repository_open", b"_sg_node_host"):
            check(symbol in data, symbol)


def symbol_names(data, imported):
    entries = dict(commands(data))
    table, _, strings = struct.unpack_from("<3I", entries[2], 8)
    first, count = struct.unpack_from("<II", entries[11], 24 if imported else 16)
    for i in range(first, first + count):
        pos = strings + struct.unpack_from("<I", data, table + 16 * i)[0]
        yield data[pos:data.index(b"\0", pos)]


def check_compiler_calls(data):
    """Follow arm64 BL targets in the linked Release image, including the
    indirect symbol table for the CoreCompiler import. No target code runs."""
    entries = dict(commands(data))
    table, count, strings = struct.unpack_from("<3I", entries[2], 8)
    indirect = struct.unpack_from("<I", entries[11], 56)[0]
    addresses, symbols = set(), {}
    for i in range(count):
        name, _, section, _, value = struct.unpack_from("<IBBHQ", data, table + 16*i)
        pos = strings + name
        label = data[pos:data.index(b"\0", pos)]
        if section == 1:
            addresses.add(value)
            if b"NativeBuildO6invoke" in label:
                symbols["invoke"] = value
            elif label == b"_sg_nyxian_step":
                symbols["bridge"] = value
        elif label == b"_CCJobExecuteJob":
            symbols["import"] = i
    check(set(symbols) == {"invoke", "bridge", "import"}, "compiler symbols")
    for cmd, segment in commands(data):
        if cmd != 0x19 or segment[8:14] != b"__TEXT":
            continue
        for i in range(struct.unpack_from("<I", segment, 64)[0]):
            pos = 72 + i*80
            name = segment[pos:pos+16].rstrip(b"\0")
            address, size, offset = struct.unpack_from("<QQI", segment, pos+32)
            if name == b"__text":
                symbols["base"] = address - offset
            elif name == b"__stubs":
                first, stride = struct.unpack_from("<2I", segment, pos+68)
                for j in range(size // stride):
                    if struct.unpack_from("<I", data, indirect + 4*(first+j))[0] == symbols["import"]:
                        symbols["stub"] = address + stride*j
    check("base" in symbols and "stub" in symbols, "CCJobExecuteJob stub")
    for start, target in (("invoke", "bridge"), ("bridge", "stub")):
        entry = symbols[start]
        limit = min(v for v in addresses if v > entry)
        for pc in range(entry, limit, 4):
            word = struct.unpack_from("<I", data, pc-symbols["base"])[0]
            # A64 BL has a signed 26-bit word displacement.
            if word >> 26 == 0b100101 and pc + 4 * ((word & 0x3ffffff) - ((word & 0x2000000) << 1)) == symbols[target]:
                break
        else:
            raise ValueError(f"Missing arm64 call {start} -> {target}")
    print("Verified arm64 BL NativeBuild.invoke -> sg_nyxian_step -> CCJobExecuteJob")


def check_nyxian(z, info):
    check((info["nx"], info["llvm"], info["ipa"]) ==
          (nyxian.NX, nyxian.LLVM, nyxian.PINS[nyxian.RELEASE][1]), "Nyxian pins")
    files = info["files"]
    resources = {name for name in files if name.startswith("NativeToolchain/")}
    check(all(name[16:].startswith(nyxian.RESOURCE_PREFIXES) or name[16:] == nyxian.CRT
              for name in resources), "native support resources only")
    for name in ("swift/clang/include/stddef.h", "swift/shims/module.modulemap", "swift/module.modulemap"):
        check("NativeToolchain/" + name in resources, name)
    check(z.read(ROOT + "NativeToolchain/" + nyxian.CRT).startswith(b"!<arch>\n"), "arm64 compiler-rt")
    libs = {"Frameworks/" + f for f in nyxian.LIBS}
    expected = libs | resources | {"Notices/Nyxian/" + f for f in nyxian.NOTICES}
    expected |= {f"Frameworks/{f}.framework/Info.plist" for f in nyxian.FRAMEWORKS}
    check(set(files) == expected, "Nyxian file list")
    for name in sorted(expected):
        data = z.read(ROOT + name)
        check(data and hashlib.sha256(data).hexdigest() == files[name], name)
        if name in libs:
            check_macho(data, False, library=name[11:])
        if name.endswith("/CoreCompiler"):
            check(b"Swift version 6.3.3 (swift-6.3.3-RELEASE)" in data, "Swift frontend version")
            check({b"_CCDriverCreateJobs", b"_CCCompilerJobExecute", b"_CCSwiftCompilerJobExecute",
                   b"_CCLinkerJobExecute", b"_CCJobExecuteJob"} <= set(symbol_names(data, False)),
                  "CoreCompiler exports")
        if name.endswith("/MobileDevelopmentKit"):
            check(b"_CCDriverCreateJobs" in symbol_names(data, True), "MDK driver binding")
            check(b"generatePhases" in data, "MDK phases")
    return libs, expected


def verify(ipa, report):
    with zipfile.ZipFile(ipa) as z:
        check(z.testzip() is None, "ZIP CRC")
        names = z.namelist()
        check(len(names) == len(set(names)), "duplicate paths")
        check(all(n.startswith(ROOT) and ".." not in n.split("/") and "\\" not in n for n in names), "Payload")
        items = {n[len(ROOT):] for n in names}
        native = "nyxian" in report
        libs, extra = check_nyxian(z, report["nyxian"]) if native else (set(), set())
        mascots = set()
        if "botMascots" in report:
            expected_mascots = {f"BotMascots/{name}.webp" for name in BOT_MASCOTS}
            check(set(report["botMascots"]) == expected_mascots, "bot mascot list")
            for rel in sorted(expected_mascots):
                raw = z.read(ROOT + rel)
                check(raw[:4] == b"RIFF" and raw[8:12] == b"WEBP", rel + " WebP header")
                check(hashlib.sha256(raw).hexdigest() == report["botMascots"][rel], rel + " digest")
            check(z.getinfo(ROOT + "Notices/orca/LICENSE.txt").file_size > 0, "orca license notice")
            mascots = expected_mascots
        check({n for n in items if not n.startswith("Notices/")} ==
              {"Sauger", "Info.plist", "AppIcon.png", NODE, "Frameworks/NodeMobile.framework/Info.plist"}
              | {n for n in extra if not n.startswith("Notices/")} | mascots,
              "app contents, signatures, frameworks")
        for name in ("libgit2/libgit2-COPYING.txt", "languages/node-mobile.txt", "languages/go.txt",
                     "languages/yaegi.txt", "languages/esbuild.txt", "languages/wazero.txt",
                     "languages/xsys.txt", "languages/runno.txt", "languages/compiler-sfc.txt"):
            check(z.getinfo(ROOT + "Notices/" + name).file_size > 0, name)
        binaries = set()
        for item in z.infolist():
            mode = item.external_attr >> 16
            check(stat.S_ISREG(mode), item.filename)
            with z.open(item) as f:
                if f.read(4) in (bytes.fromhex("cffaedfe"), bytes.fromhex("cafebabe")):
                    binaries.add(item.filename[len(ROOT):])
                    check(mode & 0o111 == 0o111, item.filename + " executable")
        check(binaries == {"Sauger", NODE} | libs, "arm64 binaries")
        info = plistlib.loads(z.read(ROOT + "Info.plist"))
        check(not re.search(r"\$[(\{]", str(info)), "unexpanded plist variables")
        expected = dict(CFBundleIdentifier=report["bundle"], CFBundleVersion=report["build"],
                        CFBundleShortVersionString=report["version"], CFBundleExecutable="Sauger",
                        CFBundlePackageType="APPL", CFBundleSupportedPlatforms=["iPhoneOS"],
                        MinimumOSVersion="17.0", CFBundleDevelopmentRegion="zh-Hans",
                        SaugerGitHubClientID=report["client"], UIDeviceFamily=[1, 2],
                        BGTaskSchedulerPermittedIdentifiers=[report["bundle"] + ".run.*"],
                        UIFileSharingEnabled=True, LSSupportsOpeningDocumentsInPlace=True,
                        UISupportedInterfaceOrientations=["UIInterfaceOrientationPortrait"])
        for key, value in expected.items():
            check(info.get(key) == value, key)
        check(re.fullmatch("[A-Za-z0-9]{8,32}", report["client"]), "GitHub client ID")
        check(len(set(info["UISupportedInterfaceOrientations~ipad"])) == 4, "iPad orientations")
        check("UILaunchScreen" in info and "UISceneConfigurations" in info["UIApplicationSceneManifest"], "scene")
        for key in ("NSMicrophoneUsageDescription", "NSSpeechRecognitionUsageDescription"):
            check(re.search("[\u4e00-\u9fff]", info[key]), key)
        node = z.read(ROOT + NODE)
        check_macho(node, False)
        check(hashlib.sha256(node).hexdigest() == NODE_SHA256, "NodeMobile Xcode Release digest")
        data = z.read(ROOT + "Sauger")
        check_macho(data, True, native)
        check(b"sauger-local-xtool/release-" not in data, "local build paths")
        check(b"https://nyxian.app/bootstrap/iPhoneOS26.5.sdk.zip" in data, "manual SDK preset")
        check(b"357fa38f5985f838998e9897b48b14c4adcd0e40241e12b5ef41b50bf75e5bbb" in data, "SDK archive pin")
        check(len(mascots) == len(BOT_MASCOTS), "Bundled Bot mascots")
        for marker in (b"NXPhaseEngine", b"NXProject", b"LDEFilesFinder", b"engineWithProject:error:", b"LindChain"):
            check(marker not in data, "excluded IDE symbol " + marker.decode())
        check(not any("EPSL" in n or "NXPhaseEngine" in n or ".sdk/" in n for n in names), "no IDE or SDK")
        if "selectedSDK" in report:
            actual = struct.unpack_from("<I", dict(commands(data))[0x32], 16)[0]
            version = report["selectedSDK"]["version"]
            expected = sum(int(n) << shift for n, shift in zip(version.split("."), (16, 8, 0)))
            check(actual == expected, f"LC_BUILD_VERSION SDK expected {version}, found 0x{actual:x}")
            print(f"Verified Sauger Mach-O SDK {version} and minimum iOS 17.0")
        if native:
            check_compiler_calls(data)
            check({b"_CCJobGetTypeID", b"_CCJobExecuteJob", b"_OBJC_CLASS_$_MDKPhaseEngine",
                   b"_OBJC_CLASS_$_MDKJob"} <= set(symbol_names(data, True)), "native imports")
            for marker in (b"engineWithSwiftFlags:withOtherClangFlags:withOtherLinkerFlags:",
                           b"engineWithClangFlags:withOtherLinkerFlags:", b"generatePhases",
                           b"_sg_nyxian_step", b"native_build"):
                check(marker in data, marker)
            print("Verified NativePlan dispatch, MobileDevelopmentKit, CoreCompiler, 13 Swift dylibs and toolchain resources")
        for name in EMBEDDED + DEFERRED:
            probe = report["assets"][name]
            index = data.find(base64.b64decode(probe["marker"]))
            if name in DEFERRED:
                check(index == -1, "unexpected " + name)
            else:
                start = index - probe["offset"]
                block = memoryview(data)[start:start + probe["size"]]
                check(start >= 0 and hashlib.sha256(block).hexdigest() == probe["sha256"], "embedded " + name)
    digest = hashlib.sha256(ipa.read_bytes()).hexdigest()
    check(report["size"] == ipa.stat().st_size and report["sha256"] == digest, "IPA digest")
    print(f"Verified unsigned iOS 17 arm64, NodeMobile, native Git and WASI. {report['size']} bytes  SHA256 {digest}")


if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser()
    parser.add_argument("--nyxian", action="store_true")
    parser.add_argument("--sdk-version", type=local_sdk.version_arg)
    args = parser.parse_args()
    native = args.nyxian
    dist = Path(__file__).resolve().parent / "dist"
    if native:
        dist /= "mdk"
    if args.sdk_version:
        dist /= "iphoneos-" + args.sdk_version
    archive = dist / "Sauger-unsigned.ipa"
    metadata = json.loads((dist / "build.json").read_text())
    check(native == ("nyxian" in metadata), "build variant")
    if args.sdk_version:
        check(metadata.get("selectedSDK", {}).get("version") == args.sdk_version and
              metadata.get("swiftBuildTasks") == ["Clang", "Swift", "link"], "selected SDK build evidence")
    verify(archive, metadata)
    check((dist / (archive.name + ".sha256")).read_text().strip() ==
          metadata["sha256"] + "  " + archive.name, "checksum file")

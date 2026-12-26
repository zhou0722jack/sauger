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

ROOT = "Payload/Sauger.app/"
NODE = "Frameworks/NodeMobile.framework/NodeMobile"
# Unsigned arm64 v18.20.4 after Xcode Release stripping (iOS run 51933895291).
NODE_SHA256 = "e6523c956baf4c9ed89710233d3c160b890c4f72d90a85b23bc8f5b586783e45"
EMBEDDED = ("go.wasm", "wasmedge_quickjs.wasm", "python-3.11.3.wasm", "clang.wasm",
            "clang-fs.tar.gz", "python-3.11.3.tar.gz", "wasm-ld.wasm",
            "frontend/compiler.js", "frontend/vue.js", "frontend/react.js",
            "frontend/jsx.js", "frontend/dom.js")
DEFERRED = ("swift-frontend.wasm.gz", "objc-clang.gz", "miri.wasm")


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


def check_macho(data, main):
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
            check(not main and string_arg(raw) == "@rpath/NodeMobile.framework/NodeMobile", "install name")
    check(len(versions) == 1 and versions[0][0] == 2, "iPhoneOS platform")
    check(versions[0][1] == 17 << 16 if main else versions[0][1] <= 17 << 16, "minimum iOS")
    extra = [dep for dep in deps if not dep.startswith(("/System/Library/", "/usr/lib/"))]
    check(extra == (["@rpath/NodeMobile.framework/NodeMobile"] if main else []), f"dependencies {extra}")
    check("@executable_path/Frameworks" in paths, "framework search path")
    check(all(p.startswith(("@executable_path/", "@loader_path", "/usr/lib/")) for p in paths), paths)
    if main:
        for symbol in (b"_sg_runtime_execute", b"_sg_git_action", b"_git_repository_open", b"_sg_node_host"):
            check(symbol in data, symbol)


def verify(ipa, report):
    with zipfile.ZipFile(ipa) as z:
        check(z.testzip() is None, "ZIP CRC")
        names = z.namelist()
        check(len(names) == len(set(names)), "duplicate paths")
        check(all(n.startswith(ROOT) and ".." not in n.split("/") and "\\" not in n for n in names), "Payload")
        items = {n[len(ROOT):] for n in names}
        check({n for n in items if not n.startswith("Notices/")} ==
              {"Sauger", "Info.plist", "AppIcon.png", NODE, "Frameworks/NodeMobile.framework/Info.plist"},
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
        check(binaries == {"Sauger", NODE}, "exactly two arm64 binaries")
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
        check_macho(data, True)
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
    dist = Path(__file__).resolve().parent / "dist"
    archive = dist / "Sauger-unsigned.ipa"
    metadata = json.loads((dist / "build.json").read_text())
    verify(archive, metadata)
    check((dist / (archive.name + ".sha256")).read_text().strip() ==
          metadata["sha256"] + "  " + archive.name, "checksum file")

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
import skyphone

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


def asset_probes_from_bytes(assets):
    probes = {}
    for name in EMBEDDED + DEFERRED:
        data = assets[name]
        offset = min(len(data) - 512, 32768)
        marker = data[offset:offset + 512]
        check(len(marker) == 512, name)
        probes[name] = dict(marker=base64.b64encode(marker).decode(), offset=offset,
                            size=len(data), sha256=hashlib.sha256(data).hexdigest())
    return probes


def asset_probes(folder):
    return asset_probes_from_bytes({name: (folder / name).read_bytes() for name in EMBEDDED + DEFERRED})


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


def check_macho(data, main, native=False, library=None, lite=False, phone=False):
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
    minimum = (27 if phone else 17) << 16
    check(versions[0][1] == minimum if main else versions[0][1] <= minimum, "minimum iOS")
    check(not any("PrivateFrameworks" in dep for dep in deps), f"unexpected PrivateFrameworks link: {deps}")
    if lite:
        check(not any("NodeMobile" in dep for dep in deps), f"unexpected NodeMobile link in lite build: {deps}")
    extra = [dep for dep in deps if not dep.startswith(("/System/Library/", "/usr/lib/"))]
    expected = set() if (not main or lite) else {"@rpath/" + NODE[11:]}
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
    if not library and not lite:
        check("@executable_path/Frameworks" in paths, "framework search path")
    check(all(p.startswith(("@executable_path/", "@loader_path", "/usr/lib/")) for p in paths), paths)
    if main:
        required_symbols = [
            b"_sg_runtime_execute",
            b"_sg_git_action",
            b"_git_repository_open",
            b"_sg_mcp_wasi_call",
            b"_sg_component_runtimes_sync",
        ]
        if not lite:
            required_symbols.append(b"_sg_node_host")
            required_symbols.extend([b"_sg_linux_open", b"_sg_linux_read", b"_sg_linux_write",
                                     b"_sg_debian_install", b"_sg_linux_close", b"_sg_linux_ports",
                                     b"_sg_linux_resize"])
        for symbol in required_symbols:
            check(symbol in data, symbol)
        if lite:
            check(b"_sg_node_host" not in data, b"unexpected _sg_node_host in lite build")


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


def check_liveprocess_macho(data, selected_sdk=None):
    magic, arch, _, kind = struct.unpack_from("<4I", data)
    check((magic, arch, kind) == (0xfeedfacf, 0x100000c, 2), "LiveProcess arm64 MH_EXECUTE")
    versions, deps, paths = [], [], []
    for cmd, raw in commands(data):
        check(cmd != 0x1d, "LiveProcess unexpected LC_CODE_SIGNATURE")
        if cmd == 0x32:
            versions.append(struct.unpack_from("<III", raw, 8))
        elif cmd in (0xc, 0x80000018, 0x8000001f, 0x80000023):
            deps.append(string_arg(raw))
        elif cmd == 0x8000001c:
            paths.append(string_arg(raw))
    check(len(versions) == 1 and versions[0][0] == 2, "LiveProcess iPhoneOS platform")
    check(versions[0][1] == 17 << 16, "LiveProcess minimum iOS 17.0")
    if selected_sdk:
        version = selected_sdk["version"]
        expected_sdk = sum(int(n) << shift for n, shift in zip(version.split("."), (16, 8, 0)))
        check(versions[0][2] == expected_sdk,
              f"LiveProcess LC_BUILD_VERSION SDK expected {version}, found 0x{versions[0][2]:x}")
    check(set(paths) == {"@executable_path/Frameworks", "@executable_path/../../Frameworks"},
          f"LiveProcess rpaths {paths}")
    check(all(dep.startswith(("/System/Library/Frameworks/", "/usr/lib/")) for dep in deps),
          f"LiveProcess public system dependencies only: {deps}")
    check(any(dep.endswith("/Foundation.framework/Foundation") for dep in deps), "LiveProcess Foundation link")
    check(any(dep.endswith("/UIKit.framework/UIKit") for dep in deps), "LiveProcess UIKit link")
    check(not any("PrivateFrameworks" in dep for dep in deps), f"LiveProcess PrivateFrameworks link: {deps}")
    exports = set(symbol_names(data, False))
    check(b"_NSExtensionMain" in exports, "LiveProcess exported _NSExtensionMain")
    check(b"_SGBootstrapGuestExecutable" in exports, "LiveProcess exported _SGBootstrapGuestExecutable")
    check(b"_NSExtensionMain" in data and b"SaugerLiveProcessHandler" in data and b"_SGBootstrapGuestExecutable" in data,
          "LiveProcess entry, handler & bootstrap")
    for marker in (b"EPSL", b"NXPhaseEngine", b"LindChain", b".tbd", b"dyld_cache_format",
                   b"fixup-chains", b"CFRuntime.h", b"LiveShim", b"ksurface",
                   b"CoreCompiler", b"MobileDevelopmentKit", b"PrivateFrameworks",
                   b"KextLoader", b"ServiceKit", b"applicationmgmtd", b"ZSign", b"OpenSSL",
                   b"sauger-local-xtool/release-"):
        check(marker not in data, "LiveProcess excluded marker " + marker.decode())
    return deps, paths


def check_liveprocess_sources(repo_root):
    scan_dirs = [Path(repo_root) / "LiveProcess", Path(repo_root) / "Sources/LiveContainerBridge"]
    forbidden = (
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
        ".tbd",
    )
    for root_dir in scan_dirs:
        if not root_dir.is_dir():
            continue
        for src in sorted(root_dir.rglob("*")):
            if src.is_file() and src.suffix in (".h", ".c", ".m"):
                text = src.read_text(encoding="utf-8")
                for marker in forbidden:
                    check(marker not in text, f"LiveProcess source forbidden marker {marker!r} in {src}")


def check_liveprocess(z, info, host_bundle, selected_sdk=None):
    expected_ext_id = host_bundle + ".LiveProcess"
    check(info.get("stage") in ("phase0_probe", "phase2_ready", "phase3_ready"), "LiveProcess stage")
    check(info.get("extensionBundleIdentifier") == expected_ext_id, "LiveProcess metadata bundle ID")
    check(info.get("extensionPointIdentifier") == "com.apple.ar.viewer", "LiveProcess extension point")
    files = info.get("files", {})
    required = {
        "PlugIns/LiveProcess.appex/LiveProcess",
        "PlugIns/LiveProcess.appex/Info.plist",
        "Notices/AGPL-3.0.txt",
        "Notices/LiveContainer/README.txt",
    }
    check(required <= set(files), "LiveProcess required files")
    for rel, digest in sorted(files.items()):
        raw = z.read(ROOT + rel)
        check(raw and hashlib.sha256(raw).hexdigest() == digest, "LiveProcess file " + rel)
    lp_info = z.getinfo(ROOT + "PlugIns/LiveProcess.appex/LiveProcess")
    lp_mode = lp_info.external_attr >> 16
    check(stat.S_ISREG(lp_mode) and (lp_mode & 0o111) == 0o111, "LiveProcess executable permissions")
    lp_data = z.read(ROOT + "PlugIns/LiveProcess.appex/LiveProcess")
    deps, paths = check_liveprocess_macho(lp_data, selected_sdk=selected_sdk)
    plist_data = z.read(ROOT + "PlugIns/LiveProcess.appex/Info.plist")
    ext_plist = plistlib.loads(plist_data)
    check(not re.search(r"\$[(\{]", str(ext_plist)), "LiveProcess unexpanded plist variables")
    check(ext_plist.get("CFBundlePackageType") == "XPC!", "LiveProcess CFBundlePackageType")
    check(ext_plist.get("CFBundleIdentifier") == expected_ext_id, "LiveProcess CFBundleIdentifier")
    check(ext_plist.get("CFBundleExecutable") == "LiveProcess", "LiveProcess CFBundleExecutable")
    check(ext_plist.get("CFBundleSupportedPlatforms") == ["iPhoneOS"], "LiveProcess platform")
    check(ext_plist.get("MinimumOSVersion") == "17.0", "LiveProcess MinimumOSVersion")
    ns_ext = ext_plist.get("NSExtension", {})
    check(ns_ext.get("NSExtensionPointIdentifier") == "com.apple.ar.viewer", "LiveProcess NSExtensionPointIdentifier")
    check(ns_ext.get("NSExtensionPrincipalClass") == "SaugerLiveProcessHandler", "LiveProcess principal class")
    check(ns_ext.get("NSExtensionContextClass") == "NSExtensionContext", "LiveProcess context class")
    check(ns_ext.get("NSExtensionContextHostClass") == "NSExtensionContext", "LiveProcess context host class")
    check(ns_ext.get("NSExtensionAttributes", {}).get("NSExtensionActivationRule") == "FALSEPREDICATE",
          "LiveProcess activation rule")
    xpc = ext_plist.get("XPCService", {})
    check(xpc == {"ServiceType": "Application", "_MultipleInstances": True, "_ProcessType": "App"},
          "LiveProcess XPCService")
    agpl = z.read(ROOT + "Notices/AGPL-3.0.txt").decode("utf-8")
    check("GNU AFFERO GENERAL PUBLIC LICENSE" in agpl, "AGPL-3.0 notice text")
    readme = z.read(ROOT + "Notices/LiveContainer/README.txt").decode("utf-8")
    check("0c61cfb57ee3d85d96a7102132db4268bcaa1db3" in readme, "LiveContainer provenance notice")
    check("Lars Fröder" in readme and "MIT License" in readme, "litehook MIT license notice")
    print(f"Verified LiveProcess.appex (arm64 iOS 17.0 MH_EXECUTE, stage={info.get('stage')}, {len(deps)} public system deps, rpaths={paths})")
    return {"PlugIns/LiveProcess.appex/LiveProcess"}, set(files)


def check_phone_executable(data, name, sdk):
    magic, arch, _, kind = struct.unpack_from("<4I", data)
    check((magic, arch, kind) == (0xfeedfacf, 0x100000c, 2), f"{name} arm64 executable")
    check(name in (skyphone.ACTIVITY, skyphone.TUNNEL), "unknown phone extension")
    activity = name == skyphone.ACTIVITY
    version = sum(int(n) << shift for n, shift in zip(sdk.split("."), (16, 8, 0)))
    deps, paths, builds = [], [], []
    main = False
    for cmd, raw in commands(data):
        check(cmd != 0x1d, f"{name} must be unsigned")
        if cmd == 0x32:
            builds.append(struct.unpack_from("<III", raw, 8))
        elif cmd == 0x80000028:
            main = True
        elif cmd == 0x8000001c:
            paths.append(string_arg(raw))
        elif cmd in (0xc, 0x80000018, 0x8000001f, 0x80000023):
            deps.append(string_arg(raw))
    check(main and builds == [(2, (17 if activity else 27) << 16, version)], f"{name} entry and SDK")
    check(set(paths) == {"@executable_path/Frameworks", "@executable_path/../../Frameworks"}, f"{name} rpaths")
    check(all(d.startswith(("/System/Library/Frameworks/", "/usr/lib/")) for d in deps), f"{name} public dependencies")
    for framework in (("WidgetKit", "ActivityKit") if activity else ("NetworkExtension",)):
        check(any(d.endswith(f"/{framework}.framework/{framework}") for d in deps), f"{name} {framework}")
    markers = ((b"SkyPhoneWidget", b"SkyPhoneAttributes") if activity else
               (b"_NSExtensionMain", b"NEPacketTunnelProvider", b"LocalPacketRoute",
                b"_TtC14SkyPhoneTunnel20PacketTunnelProvider"))
    check(b"NETunnelProviderManager" not in data, "extension must not manage VPN preferences")
    check(all(marker in data for marker in markers), f"{name} implementation")


def check_phone_info(info, name, report):
    check(name in (skyphone.ACTIVITY, skyphone.TUNNEL), "unknown phone extension")
    activity = name == skyphone.ACTIVITY
    check(not re.search(r"\$[(\{]", str(info)), f"{name} unexpanded property")
    expected = dict(CFBundleIdentifier=report["bundle"] + (".activity" if activity else ".tunnel"),
                    CFBundleVersion=report["build"], CFBundleShortVersionString=report["version"],
                    CFBundlePackageType="XPC!", CFBundleSupportedPlatforms=["iPhoneOS"], CFBundleExecutable=name,
                    MinimumOSVersion="17.0" if activity else "27.0")
    for key, value in expected.items():
        check(info.get(key) == value, f"{name} {key}")
    ext = ({"NSExtensionPointIdentifier": "com.apple.widgetkit-extension"} if activity else
           {"NSExtensionPointIdentifier": "com.apple.networkextension.packet-tunnel",
            "NSExtensionPrincipalClass": "SkyPhoneTunnel.PacketTunnelProvider"})
    check(info.get("NSExtension") == ext, f"{name} extension registration")


def check_phone(z, report):
    meta = report.get("skyPhone")
    if not meta:
        check(skyphone.ATTRIBUTES not in report.get("files", {}), "missing activity metadata")
        return set(), set()
    native = meta["native"]
    files = meta["files"]
    sdk = meta["sdk"]
    check(isinstance(native, bool) and re.fullmatch(r"\d+\.\d+(?:\.\d+)?", sdk), "phone build mode")
    check(report.get("selectedSDK", {}).get("version", sdk) == sdk, "extension SDK selection")
    check(report["target"] == ("arm64-apple-ios27.0" if native else "arm64-apple-ios17.0"), "phone deployment")
    expected = {"Notices/SkyPhone/" + name for name in skyphone.NOTICES}
    expected.add("SkydiveHero.png")
    check(files.get("SkydiveHero.png") == skyphone.HERO_SHA256, "original SkyPhone artwork")
    check(("entitlements" in meta) == native, "phone signing requirements")
    if native:
        check(set(meta["entitlements"]) == set(skyphone.SIGNING_FILES) and
              all(re.fullmatch("[0-9a-f]{64}", d) for d in meta["entitlements"].values()), "VPN signing files")
        check(not report.get("lite") and report.get("selectedSDK", {}).get("version") == skyphone.SDK_VERSION,
              "native phone full SDK selection")
        check(meta["modules"] == list(skyphone.MODULES) and meta["pins"] == skyphone.PINS, "native phone dependencies")
        check(set(meta["inputs"]) == skyphone.required_files() and
              all(re.fullmatch("[0-9a-f]{64}", value) for value in meta["inputs"].values()), "native input hashes")
        for resource in skyphone.RESOURCES:
            rel = "LuxTtsG2pResources.bundle/" + resource
            expected.add(rel)
            check(files.get(rel) == meta["inputs"]["resources/" + resource], rel)
        expected.add("LuxTtsG2pResources.bundle/Info.plist")
        resource_info = plistlib.loads(z.read(ROOT + "LuxTtsG2pResources.bundle/Info.plist"))
        check(resource_info.get("CFBundleIdentifier") == report["bundle"] + ".luxg2p" and
              resource_info.get("CFBundlePackageType") == "BNDL" and
              resource_info.get("CFBundleVersion") == report["build"], "voice G2P bundle registration")
        for name in skyphone.NATIVE_NOTICES:
            expected.add("Notices/SkyPhone/" + name)
        for path, digest in meta["inputs"].items():
            if path.startswith("licenses/"):
                rel = "Notices/SkyPhone/Dependencies/" + path.split("/", 1)[1]
                check(files.get(rel) == digest, rel)
                expected.add(rel)
    bins = set()
    for name in ([skyphone.ACTIVITY, skyphone.TUNNEL] if native else [skyphone.ACTIVITY]):
        prefix = f"PlugIns/{name}.appex/"
        bins.add(prefix + name)
        expected.update((prefix + name, prefix + "Info.plist"))
        check_phone_executable(z.read(ROOT + prefix + name), name, sdk)
        check_phone_info(plistlib.loads(z.read(ROOT + prefix + "Info.plist")), name, report)
    check(set(files) == expected, "phone resource list")
    for rel, digest in files.items():
        data = z.read(ROOT + rel)
        check(data and hashlib.sha256(data).hexdigest() == digest, f"phone resource {rel}")
    return bins, expected


def verify(ipa, report):
    with zipfile.ZipFile(ipa) as z:
        check(z.testzip() is None, "ZIP CRC")
        names = z.namelist()
        check(len(names) == len(set(names)), "duplicate paths")
        check(all(n.startswith(ROOT) and ".." not in n.split("/") and "\\" not in n for n in names), "Payload")
        items = {n[len(ROOT):] for n in names}
        lite = bool(report.get("lite"))
        check((not lite) == ("linuxRunner" in report), "LinuxRunner build manifest")
        native = "nyxian" in report
        live_process = "liveProcess" in report
        phone = bool(report.get("skyPhone", {}).get("native"))
        phone_bins, phone_extra = check_phone(z, report)
        check(not (lite and native), "lite and nyxian are mutually exclusive")
        if lite:
            check(not any("NodeMobile" in n for n in names), "unexpected NodeMobile in lite IPA")
            check(ROOT + "Notices/languages/node-mobile.txt" not in names, "unexpected node-mobile notice in lite IPA")
        libs, extra = check_nyxian(z, report["nyxian"]) if native else (set(), set())
        lp_bins, lp_extra = check_liveprocess(
            z, report["liveProcess"], report["bundle"], selected_sdk=report.get("selectedSDK")
        ) if live_process else (set(), set())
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
        base_items = {"Sauger", "Info.plist", "AppIcon.png"}
        intents = report.get("appIntents", {})
        if intents:
            check(any(k.endswith(".actionsdata") and z.getinfo(ROOT + k).file_size for k in intents),
                  "AppIntents metadata incomplete")
            for path, digest in intents.items():
                check(path.startswith("Metadata.appintents/") and
                      hashlib.sha256(z.read(ROOT + path)).hexdigest() == digest, "AppIntents digest")
            base_items.update(intents)
        else:
            print("Host has no AppIntents metadata. Shortcuts registration unverified.")
        if not lite:
            base_items |= {NODE, "Frameworks/NodeMobile.framework/Info.plist"}
            base_items |= {"Debian.gz", "Debian.sha256"}
            digest = hashlib.sha256(z.read(ROOT + "Debian.gz")).hexdigest()
            check(digest == z.read(ROOT + "Debian.sha256").decode().strip() == report["linuxRunner"]["seed"],
                  "Debian ARM64 rootfs seed SHA256")
            runner = ROOT + "Notices/LinuxRunner/"
            for name in ("runner-LICENSE.md", "runner-LICENSE.IOS", "runner-SOURCE_ORIGIN.txt",
                         "runner-THIRD_PARTY_NOTICES.md", "GPL-3.txt", "GPL-2.txt"):
                check(z.getinfo(runner + name).file_size > 0, name)
            for name, key in (("runner-sources.txt", "sources"), ("debian-packages.txt", "packages")):
                check(hashlib.sha256(z.read(runner + name)).hexdigest() == report["linuxRunner"][key], name)
        check({n for n in items if not n.startswith("Notices/")} ==
              base_items
              | {n for n in extra if not n.startswith("Notices/")}
              | {n for n in lp_extra if not n.startswith("Notices/")}
              | {n for n in phone_extra if not n.startswith("Notices/")}
              | mascots,
              "app contents, signatures, frameworks")
        required_notices = (
            ("libgit2/libgit2-COPYING.txt", "languages/go.txt", "languages/esbuild.txt",
             "languages/wazero.txt", "languages/xsys.txt")
            if lite else
            ("libgit2/libgit2-COPYING.txt", "languages/node-mobile.txt", "languages/go.txt",
             "languages/yaegi.txt", "languages/esbuild.txt", "languages/wazero.txt",
             "languages/xsys.txt", "languages/runno.txt", "languages/compiler-sfc.txt")
        )
        for name in required_notices:
            check(z.getinfo(ROOT + "Notices/" + name).file_size > 0, name)
        binaries = set()
        for item in z.infolist():
            mode = item.external_attr >> 16
            check(stat.S_ISREG(mode), item.filename)
            with z.open(item) as f:
                if f.read(4) in (bytes.fromhex("cffaedfe"), bytes.fromhex("cafebabe")):
                    binaries.add(item.filename[len(ROOT):])
                    check(mode & 0o111 == 0o111, item.filename + " executable")
        expected_bins = {"Sauger"} | libs | lp_bins | phone_bins
        if not lite:
            expected_bins.add(NODE)
        check(binaries == expected_bins, "arm64 binaries")
        info = plistlib.loads(z.read(ROOT + "Info.plist"))
        check(not re.search(r"\$[(\{]", str(info)), "unexpanded plist variables")
        expected = dict(CFBundleIdentifier=report["bundle"], CFBundleVersion=report["build"],
                        CFBundleShortVersionString=report["version"], CFBundleExecutable="Sauger",
                        CFBundlePackageType="APPL", CFBundleSupportedPlatforms=["iPhoneOS"],
                        MinimumOSVersion="27.0" if phone else "17.0", CFBundleDevelopmentRegion="zh-Hans",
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
        if not lite:
            node = z.read(ROOT + NODE)
            check_macho(node, False)
            check(hashlib.sha256(node).hexdigest() == NODE_SHA256, "NodeMobile Xcode Release digest")
        data = z.read(ROOT + "Sauger")
        check_macho(data, True, native, lite=lite, phone=phone)
        if "skyPhone" in report:
            check(info.get("NSSupportsLiveActivities") is True, "Live Activities opt-in")
            deps = {string_arg(raw) for cmd, raw in commands(data)
                    if cmd in (0xc, 0x80000018, 0x8000001f, 0x80000023)}
            for framework in ("Metal", "MetalKit", "AVFAudio", "Speech", "AppIntents"):
                check(any(dep.endswith(f"/{framework}.framework/{framework}") for dep in deps), framework)
            check(any("/NetworkExtension.framework/" in dep for dep in deps) == phone, "VPN framework variant")
            # Swift can inline the short artwork name. Check the compiled renderer and PNG separately.
            for marker in (b"rotateGlass", b"shadeGlass", b"newLibraryWithSource:options:error:",
                           b"_OBJC_CLASS_$_MTKView", b"_OBJC_CLASS_$_SFSpeechRecognizer", b"SkyPhoneShortcuts"):
                check(marker in data, f"SkyPhone implementation {marker}")
            if phone:
                check(all(info.get(key) for key in skyphone.PERMISSIONS) and "audio" in info["UIBackgroundModes"],
                      "native phone permissions")
                declared = plistlib.dumps({key: info[key] for key in skyphone.PERMISSIONS})
                check(hashlib.sha256(declared).hexdigest() == report["skyPhone"]["inputs"]["permissions.plist"],
                      "native phone permission scope")
                for marker in (b"_dh_session_send_touch", b"_dh_remote_session_create", b"_sauger_local_pairing_version",
                               b"_sauger_readiness_version", b"_sauger_diagnostics_version",
                               b"SkyLoopbackController", b"NETunnelProviderManager", b"PhoneProbeRouting", b"ExistingLocalRoute",
                               b"SkyNativeDevice", b"SkyLocalVoice",
                               b"ReplyVoice", b"ParadeeManager"):
                    check(marker in data, f"native phone link {marker}")
            else:
                check(b"_dh_remote_session_create" not in data and b"SkyNativeDevice" not in data,
                      "native device control in basic host")
        check(b"sauger-local-xtool/release-" not in data, "local build paths")
        check(b"https://nyxian.app/bootstrap/iPhoneOS26.5.sdk.zip" in data, "manual SDK preset")
        check(b"357fa38f5985f838998e9897b48b14c4adcd0e40241e12b5ef41b50bf75e5bbb" in data, "SDK archive pin")
        check(len(mascots) == len(BOT_MASCOTS), "Bundled Bot mascots")
        for marker in (b"NXPhaseEngine", b"NXProject", b"LDEFilesFinder", b"engineWithProject:error:",
                       b"LindChain", b"dyld_cache_format", b"fixup-chains", b"LiveShim",
                       b"KextLoader", b"ServiceKit", b"applicationmgmtd"):
            check(marker not in data, "excluded IDE/restricted symbol " + marker.decode())
        check(not any(any(bad in n for bad in ("EPSL", "NXPhaseEngine", "LindChain", ".tbd",
                                               "dyld_cache_format", "fixup-chains", ".sdk/"))
                      for n in names), "no IDE, EPSL, .tbd, APSL header or SDK")
        if live_process:
            for marker in (
                b"_sg_liveprocess_probe_json",
                b"_sg_liveprocess_ping_json",
                b"_sg_guest_launch_json",
                b"_sg_guest_copy_scene_view_controller",
                b"_sg_guest_set_foreground",
                b"_sg_guest_terminate",
                b"_sg_guest_is_running",
                b"_sg_dynamic_compiler_load_json",
                b"_sg_dynamic_compiler_is_loaded",
                b"_sg_dynamic_compiler_step",
            ):
                check(marker in data, "missing LiveProcess bridge symbol " + marker.decode())
        if "selectedSDK" in report:
            actual = struct.unpack_from("<I", dict(commands(data))[0x32], 16)[0]
            version = report["selectedSDK"]["version"]
            expected = sum(int(n) << shift for n, shift in zip(version.split("."), (16, 8, 0)))
            check(actual == expected, f"LC_BUILD_VERSION SDK expected {version}, found 0x{actual:x}")
            print(f"Verified Sauger Mach-O SDK {version} and minimum iOS {info['MinimumOSVersion']}")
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
            if lite or name in DEFERRED:
                check(index == -1, "unexpected " + name)
            else:
                start = index - probe["offset"]
                block = memoryview(data)[start:start + probe["size"]]
                check(start >= 0 and hashlib.sha256(block).hexdigest() == probe["sha256"], "embedded " + name)
    digest = hashlib.sha256(ipa.read_bytes()).hexdigest()
    check(report["size"] == ipa.stat().st_size and report["sha256"] == digest, "IPA digest")
    if lite:
        check(report["size"] < 25_000_000, f"lite IPA exceeds 25 MB budget: {report['size']} bytes")
        print(f"Verified unsigned Lite iOS 17 arm64 (no NodeMobile, no embedded WASI/frontend), native Git and WASI shell. {report['size']} bytes  SHA256 {digest}")
    else:
        print(f"Verified unsigned iOS {info['MinimumOSVersion']} arm64, NodeMobile, native Git and WASI. {report['size']} bytes  SHA256 {digest}")


if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser()
    parser.add_argument("--lite", action="store_true")
    parser.add_argument("--nyxian", action="store_true")
    parser.add_argument("--live-process", action="store_true")
    parser.add_argument("--skyphone-native", action="store_true")
    parser.add_argument("--output-dir", type=Path, help="Verify a dedicated build directory")
    parser.add_argument("--sdk-version", type=local_sdk.version_arg)
    args = parser.parse_args()
    if args.lite and args.nyxian:
        parser.error("--lite cannot be combined with --nyxian")
    lite = args.lite
    native = args.nyxian
    live_process = args.live_process
    dist = Path(__file__).resolve().parent / "dist"
    if lite and live_process:
        dist /= "lite-liveprocess"
    elif lite:
        dist /= "lite"
    elif native and live_process:
        dist /= "mdk-liveprocess"
    elif native:
        dist /= "mdk"
    elif live_process:
        dist /= "liveprocess"
    if args.skyphone_native:
        skyphone.check_options(True, None, args.sdk_version, lite, checking=True)
        dist /= "skyphone-native"
    if args.sdk_version:
        dist /= "iphoneos-" + args.sdk_version
    if args.output_dir:
        dist = args.output_dir
    archive = dist / "Sauger-unsigned.ipa"
    metadata = json.loads((dist / "build.json").read_text())
    check(lite == bool(metadata.get("lite")), "lite build variant")
    check(native == ("nyxian" in metadata), "nyxian build variant")
    check(live_process == ("liveProcess" in metadata), "live-process build variant")
    check(args.skyphone_native == bool(metadata.get("skyPhone", {}).get("native")), "phone variant")
    if args.skyphone_native:
        check(skyphone.signing_requirements(dist) == metadata["skyPhone"]["entitlements"],
              "host and extension signing requirements")
    if args.sdk_version:
        check(metadata.get("selectedSDK", {}).get("version") == args.sdk_version and
              metadata.get("swiftBuildTasks") == ["Clang", "Swift", "link"], "selected SDK build evidence")
    verify(archive, metadata)
    if live_process:
        check_liveprocess_sources(Path(__file__).resolve().parent.parent)
    check((dist / (archive.name + ".sha256")).read_text().strip() ==
          metadata["sha256"] + "  " + archive.name, "checksum file")

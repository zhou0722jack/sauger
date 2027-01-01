"""Verify the shipped ZIP, not just the source tree. Runs offline on Ubuntu-xtool."""
import argparse
import json
from pathlib import Path
import plistlib
import re
import struct
import subprocess
import tempfile
import zipfile

from bundle import (APP, EXT, ROOT, DISTRIBUTION, MAIN, PLUGIN, EXECUTABLES, IPA, BUNDLE_ID, BUILD, resources)
from compile_debug import OBJECTS, TARGET, local_sdk, skyphone
from sources import stage, digest, TUNNEL

GUARDS = {"local_pairing":1, "readiness":1, "diagnostics":5}
MARKERS = ("display_field_missing", "display_backlight", "display_integrated_backlight",
           "display_wireless_backlight", "display_state_conflict", "display_selection",
           "display_check_changed", "display_check_expired", "display_check_orientation", "display_mirrored",
           "display_check_direction", "display_check_dimensions")
BANNED = (b"SkyPhoneActivity", b"LiveProcess", b"SkyLocalVoice", b"SkyVoice.", b"FluidAudio", b"LuxTts",
          b"_sg_linux", b"_sg_node", b"_sg_nyxian", b"_sg_debian", b"_sg_git", b"_sg_mcp_wasi",
          b"MobileDevelopmentKit", b"CoreCompiler", b"NodeMobile", b"BotRuntime", b"OrdinaryChat",
          b"SimulatorRuntime", b"LinuxTerminal", b"SkyRealtimeChannel", b"SkyWebSocket",
          b"AgentSettings", b"ChatWorkflowSession", b"SkyPhoneWidget", b"SkyPhoneAlerts",
          b"BEGIN PRIVATE KEY", b"BEGIN EC PRIVATE KEY", b"BEGIN RSA PRIVATE KEY", b"sk-proj-",
          b"an on-device coding agent", b"fixture-key")


def require(ok, why):
    if not ok:
        raise ValueError(why)


def inspect(data, kind=2):
    magic,cpu,sub,filetype,num,size = struct.unpack_from("<6I",data)
    require((magic,cpu,sub,filetype) == (0xfeedfacf,0x100000c,0,kind), "Not an arm64 device image")
    pos = 32
    versions, deps, ids, symbols, sections = [], [], [], {}, {}
    for _ in range(num):
        cmd,n = struct.unpack_from("<II",data,pos)
        require(8 <= n <= 32+size-pos and cmd not in (0x1d,0xd,0x8000001c), "Signature, rpath, dylib id or malformed command")
        if cmd == 0x32:
            versions.append(struct.unpack_from("<III",data,pos+8))
        if cmd == 0x1b:
            ids.append(data[pos+8:pos+24].hex())
        if cmd in (0xc,0x80000018,0x8000001f,0x80000023):
            offset, = struct.unpack_from("<I",data,pos+8)
            lib = data[pos+offset:pos+n].split(b"\0")[0].decode()
            require(lib.startswith(("/System/Library/Frameworks/", "/usr/lib/")) and ".." not in lib
                    and "PrivateFrameworks" not in lib, f"Non-system dependency {lib}")
            deps.append(lib)
        if cmd == 0x19:
            for i in range(struct.unpack_from("<I",data,pos+64)[0]):
                name,seg,addr,length,offset = struct.unpack_from("<16s16sQQI",data,pos+72+80*i)
                sections[name.rstrip(b"\0").decode()] = (addr,length,offset)
        if cmd == 2 and kind == 2:
            syms,count,strings,slen = struct.unpack_from("<4I",data,pos+8)
            for i in range(count):
                index,t,_,_,value = struct.unpack_from("<IBBHQ",data,syms+i*16)
                if t & 0xe0 or t & 14 != 14 or not value:
                    continue
                start = strings+index
                name = data[start:data.index(b"\0",start,strings+slen)].decode(errors="replace")
                symbols[name] = value
        pos += n
    require(pos == 32+size and len(ids) == 1, "Malformed Mach-O UUID or load commands")
    if kind == 2:
        require(versions == [(2,0x1b0000,0x1b0300)] and deps and symbols, "Wrong SDK, minimum or stripped binary")
    else:
        for section in ("__debug_info", "__debug_line", "__debug_abbrev"):
            require(sections[section][1] > 0, f"Missing DWARF {section}")
    return dict(uuid=ids[0], bytes=len(data), sha256=digest(data), dependencies=deps), symbols, sections


def audit_calls(data, symbols, sections):
    start,size,offset = sections["__text"]
    names = [key for key in symbols if "Sky" in key or "Control" in key]
    human = subprocess.check_output(["swift-demangle","-compact"], input="\n".join(names)+"\n",text=True).splitlines()
    human = [re.sub(r"\((\w+) in _[A-F0-9]{32}\)",r"\1",label) for label in human]
    named = dict(zip(human,(symbols[key] for key in names),strict=True))
    evidence = {}
    for key in ("SkyNativeDevice.begin(", "SkyNativeDevice.checkLocal(", "SkyNativeDevice.generate(",
                "SkyNativeDevice.importRecord(", "SkyNativeDevice.deliver(", "SkyNativeGestures.perform(",
                "SkyPhoneSession.approve(", "SkyPhoneSession.send(", "SkyPhoneSession.revoke(",
                "SkyPhoneSharing.start(", "SkyPhoneSharing.answer(", "SkyDisplayDevice.verifyUpload(",
                "SkyDisplayDevice.frame(", "SkyDisplayDevice.deliver(", "SkyPhoneDictation.start(",
                "SkyPhoneDictation.endRecognition(", "SkyLoopbackController.userChanged(",
                "DisplayCheck.accept(", "DisplayCheck.refresh(", "SkyNativeDevice.inspect(",
                "DisplayLayout.invalid(", "DisplayLayout.sample(", "DisplaySettlement.observe(",
                "SkyConnectionStatus.record(", "SkyPairingDocument.load(", "SkyDisplayCapture.start(",
                "SkyRunner.run(", "SkyPhoneRelay.decide("):
        values = [addr for label,addr in named.items() if label.startswith((APP+"."+key, "static "+APP+"."+key))
                  and start <= addr < start+size]
        require(values, f"Missing control function {key}")
        evidence[key] = hex(min(values))
    begin = int(evidence["SkyNativeDevice.begin("],16)
    targets = {}
    for pc in range(begin,min(begin+4096,start+size),4):
        op, = struct.unpack_from("<I",data,pc-start+offset)
        if op >> 26 == 37:
            targets.setdefault(pc+(((op&0x3ffffff)^0x2000000)-0x2000000)*4, []).append(pc)
    for key, version in GUARDS.items():
        target = symbols["_sauger_" + key + "_version"]
        require(targets.get(target) and struct.unpack_from("<II",data,target-start+offset) ==
                (0x52800000 | version<<5, 0xd65f03c0), f"Wrong or uncalled {key} guard")
        evidence[key] = dict(call=hex(targets[target].pop(0)),target=hex(target),version=version)
    require("_dh_session_send_touch" in symbols, "No native touch transport")
    require("_sauger_session_start_check" in symbols, "No read-only inspection transport")
    return evidence


def audit_commands(report, kit, sdk):
    require(report["configuration"] == "Debug" and report["prebuilt"] == list(OBJECTS), "Unexpected build configuration")
    commands = report["commands"]
    require(len(commands) == 6, "Unexpected command count")
    for i, name in enumerate((EXT,APP)):
        swift, link, dsym = commands[i*3:i*3+3]
        require(Path(swift[0]).name == "swiftc" and "-frontend" in swift and "-c" in swift and "-g" in swift
                and "-debug-info-format=dwarf" in swift and "-Onone" in swift and "DEBUG" in swift
                and swift[swift.index("-assert-config")+1] == "Debug"
                and [x for x in swift if x.startswith("-O")] == ["-Onone"]
                and swift[swift.index("-target")+1] == TARGET and swift[swift.index("-sdk")+1] == str(sdk)
                and swift[swift.index("-module-name")+1] == name, "Wrong Debug Swift flags")
        expected = set(TUNNEL) if name == EXT else set(report["staged"]) - {"PacketTunnelProvider.swift"}
        require({Path(arg).name for arg in swift if arg.endswith(".swift")} == expected, "Unexpected Swift sources")
        require("-no_adhoc_codesign" in link and "-S" not in link and link[link.index("-syslibroot")+1] == str(sdk)
                and link[link.index("-platform_version")+1:link.index("-platform_version")+4] == ["ios","27.0","27.3"]
                and Path(dsym[0]).name == "dsymutil", "Link or debug info changed")
        parts = [str(kit/"objects"/(mod+".o")) for mod in OBJECTS] + [str(kit/skyphone.BRIDGE)] if name == APP else []
        require([x for x in link if x.endswith((".o",".a"))] == [swift[-1], *parts], "Unapproved link inputs")


def verify(out, kit):
    sdk = local_sdk.bundle_sdk(local_sdk.DEFAULT_BUNDLE)
    meta = skyphone.validate_kit(kit,sdk,ROOT)
    report = json.loads((out/"build.json").read_text())
    require(report["regression"] == skyphone.sha(out/"Regression.log"), "Regression evidence changed")
    require(report["kit"] == skyphone.sha(kit/"kit.json") and report["kitFiles"] == meta["files"]
            and report["sources"] == meta["sources"], "Native dependency provenance")
    audit_commands(report,kit,sdk)
    require(report["entitlements"] == skyphone.signing_requirements(out), "Entitlements mismatch")
    with tempfile.TemporaryDirectory() as folder:
        src = Path(folder)/"Sources"
        require(stage(src) == report["inputs"] and {p.name:skyphone.sha(p) for p in src.iterdir()} == report["staged"],
                "Staged sources differ from workspace")
    ipa = out / IPA
    require(list(out.glob("*.ipa")) == [ipa], "Expected one IPA")
    sha = skyphone.sha(ipa)
    require((out/(IPA+".sha256")).read_text() == f"{sha}  {IPA}\n", "Wrong IPA digest")
    expected = resources(kit)
    result = dict(sha256=sha, bytes=ipa.stat().st_size, resources=sum(map(len,expected.values())), executables={})
    with zipfile.ZipFile(ipa) as archive:
        names = archive.namelist()
        require(len(names)==len(set(names)) and set(names)==set(expected)|set(EXECUTABLES), "Unexpected or duplicate ZIP entries")
        require(archive.testzip() is None, "CRC mismatch")
        result.update(entries=len(names),expanded=sum(z.file_size for z in archive.infolist()))
        for item in archive.infolist():
            mode = 0o100755 if item.filename in EXECUTABLES else 0o100644
            require(item.external_attr >> 16 == mode and item.flag_bits & 1 == 0, "Unexpected ZIP mode")
        require(all(archive.read(path)==data for path,data in expected.items()), "Unexpected bundled resources")
        info = plistlib.loads(archive.read(MAIN+"Info.plist"))
        ext = plistlib.loads(archive.read(PLUGIN+"Info.plist"))
        for item, suffix in ((info,""),(ext,".tunnel")):
            require(item["CFBundleIdentifier"] == BUNDLE_ID+suffix and item["MinimumOSVersion"] == "27.0"
                    and item["CFBundleVersion"] == BUILD
                    and item["UIDeviceFamily"] == [1,2] and item["CFBundleSupportedPlatforms"] == ["iPhoneOS"], "Device metadata")
        require(ext["NSExtension"] == dict(NSExtensionPointIdentifier="com.apple.networkextension.packet-tunnel",
                                          NSExtensionPrincipalClass=EXT+".PacketTunnelProvider"), "Tunnel registration")
        require(set(info["UIBackgroundModes"]) == {"audio","screen-capture"} and
                {x for x in info if x.startswith("NS")} == {"NSLocalNetworkUsageDescription","NSBonjourServices",
                "NSSpeechRecognitionUsageDescription","NSMicrophoneUsageDescription"}, "Unexpected permission scope")
        bridge = (kit/skyphone.BRIDGE).read_bytes()
        for path,name in EXECUTABLES.items():
            data = archive.read(path)
            image,syms,sections = inspect(data)
            require(image["sha256"] == report["executables"][name], "Shipped executable differs from link output")
            for forbidden in BANNED:
                require(forbidden not in data, f"Excluded marker found {forbidden!r}")
            dwarf = (out/"Symbols"/(name+".dSYM")/"Contents/Resources/DWARF"/name).read_bytes()
            debug,_,_ = inspect(dwarf,10)
            require(debug["uuid"]==image["uuid"] and debug["sha256"]==report["dwarf"][name],
                    f"DWARF does not match {name}")
            require((b"ControlSession.swift" if name == APP else b"PacketTunnelProvider.swift") in dwarf,
                    "No Debug source information")
            image["debugBytes"] = len(dwarf)
            result["executables"][name] = image
            if name == APP:
                for marker in MARKERS:
                    require(marker.encode() in data and marker.encode() in bridge, "Missing diagnostic " + marker)
                for framework in ("NetworkExtension","ScreenCaptureKit","Speech","AVFAudio"):
                    require(any("/"+framework+".framework/" in lib for lib in image["dependencies"]), framework)
                result["evidence"] = audit_calls(data,syms,sections)
            else:
                require(b"PacketTunnelProvider" in data, "Provider missing")
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--kit", type=Path, required=True)
    parser.add_argument("--output", type=Path, default=DISTRIBUTION)
    args = parser.parse_args()
    print(json.dumps(verify(args.output,args.kit.resolve()),indent=2))

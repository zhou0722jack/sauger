"""Allowlisted plist, licenses, generated RGB icons and ZIP entries only."""
import plistlib
import struct
from zipfile import ZIP_DEFLATED, ZipInfo
import zlib

from compile_debug import APP, EXT, ROOT, skyphone

BUNDLE_ID = "local.sauger.skyphone.debug"
VERSION = "1.0"
BUILD = "6"
MAIN = f"Payload/{APP}.app/"
PLUGIN = MAIN + f"PlugIns/{EXT}.appex/"
EXECUTABLES = {MAIN + APP: APP, PLUGIN + EXT: EXT}
IPA = APP + "-unsigned.ipa"
DISTRIBUTION = ROOT / f"xtool/dist/skyphone-debug-v{BUILD}/iphoneos-27.3"
ICON_SIZES = (120, 180, 152, 167)
LICENSES = (
    "DeviceHub.txt", "Swift.md", "idevice-MIT.txt", "combine-schedulers.txt", "swift-clocks.txt",
    "swift-concurrency-extras.txt", "swift-dependencies.txt", "xctest-dynamic-overlay.txt", "swift-syntax.txt"
)


def icon(side):
    """Device outline and a tap target on a blue background, no external assets."""
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    def color(x, y):
        dx = max(abs(x-.47)-.115, 0)
        dy = max(abs(y-.50)-.248, 0)
        radius = dx*dx + dy*dy
        hit = (x-.66)**2 + (y-.62)**2
        if hit < .078**2 or .115**2 < hit < .14**2:
            return (74, 246, 201)
        if hit > .16**2 and (.047**2 < radius < .09**2 or (abs(x-.47) < .057 and .23 < y < .255)):
            return (248, 252, 255)
        return (int(25+23*y), int(54+70*(1-y)), int(145+96*(1-x)))

    pixels = bytearray()
    for y in range(side):
        pixels.append(0)
        for x in range(side):
            samples = [color((x+i)/side, (y+j)/side) for i in (.25, .75) for j in (.25, .75)]
            pixels.extend(sum(channel)//4 for channel in zip(*samples))
    header = struct.pack(">IIBBBBB", side, side, 8, 2, 0, 0, 0)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header)
            + chunk(b"IDAT", zlib.compress(pixels, 9)) + chunk(b"IEND", b""))


def resources(kit):
    cfg = dict(PRODUCT_BUNDLE_IDENTIFIER=BUNDLE_ID, MARKETING_VERSION=VERSION, CURRENT_PROJECT_VERSION=BUILD)
    extension = skyphone.extension_info(ROOT / skyphone.TUNNEL_INFO, cfg, EXT)
    extension["CFBundleDisplayName"] = "SkyPhone Debug 回环"
    info = dict(CFBundleName=APP, CFBundleExecutable=APP, CFBundleDisplayName="SkyPhone Debug",
                CFBundleIdentifier=BUNDLE_ID, CFBundlePackageType="APPL", CFBundleDevelopmentRegion="zh-Hans",
                CFBundleVersion=BUILD, CFBundleShortVersionString=VERSION, CFBundleInfoDictionaryVersion="6.0",
                CFBundleSupportedPlatforms=["iPhoneOS"], UIDeviceFamily=[1, 2], MinimumOSVersion="27.0",
                LSRequiresIPhoneOS=True, UIRequiredDeviceCapabilities=["arm64"], UILaunchScreen={},
                UIApplicationSceneManifest=dict(UIApplicationSupportsMultipleScenes=False),
                UIBackgroundModes=["audio", "screen-capture"],
                NSMicrophoneUsageDescription="仅在确认语音共享并选屏后开启麦克风，切到其他应用仍可听写。点停止即可关闭。",
                NSSpeechRecognitionUsageDescription="仅使用本机识别，停顿后将文字指令和系统共享画面发送给你配置的模型。")
    info.update(plistlib.loads((kit / "permissions.plist").read_bytes()))
    info["CFBundleIcons"] = dict(CFBundlePrimaryIcon=dict(CFBundleIconFiles=["Phone60"]))
    info["CFBundleIcons~ipad"] = dict(CFBundlePrimaryIcon=dict(CFBundleIconFiles=["Pad76", "Pad83"]))
    info["UISupportedInterfaceOrientations"] = ["UIInterfaceOrientationPortrait"]
    info["UISupportedInterfaceOrientations~ipad"] = ["UIInterfaceOrientation" + x for x in
                                                    ("Portrait", "PortraitUpsideDown", "LandscapeLeft", "LandscapeRight")]
    data = {MAIN + "Info.plist": plistlib.dumps(info), PLUGIN + "Info.plist": plistlib.dumps(extension)}
    for name, side in zip(("Phone60@2x", "Phone60@3x", "Pad76@2x~ipad", "Pad83@2x~ipad"), ICON_SIZES):
        data[MAIN + name + ".png"] = icon(side)
    for name in ("LICENSE", "NOTICE", "THIRD_PARTY_NOTICES.md", "DeviceHub-MIT.txt", "Licenses/webpki-roots-CDLA.txt"):
        data[MAIN + "Notices/" + name] = (ROOT / "Notices/SkyPhone" / name).read_bytes()
    for name in LICENSES:
        data[MAIN + "Notices/Dependencies/" + name] = (kit / "licenses" / name).read_bytes()
    data[MAIN + "Notices/Changes.txt"] = (
        "SkyPhone Debug adapts CellUse, CellUseRuntime and the manual loopback extension of skydive-ios "
        + skyphone.SKY_PIN + ". Local route, pairing identity, readiness and input checks are required. "
        "DeviceHub " + skyphone.HUB_PIN + " includes the guarded display and diagnostics patches. "
        "The upstream notices cover optional components not included here.\n").encode()
    data[MAIN + "Notices/Sauger-LICENSE"] = (ROOT / "LICENSE").read_bytes()
    return data


def entry(archive, path, data):
    item = ZipInfo(path)
    item.create_system = 3
    item.external_attr = (0o100755 if path in EXECUTABLES else 0o100644) << 16
    archive.writestr(item, data, compress_type=ZIP_DEFLATED, compresslevel=9)

"""Closed input list. Assemble the shared Swift declarations in an isolated build tree."""
from pathlib import Path
import hashlib
import re

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).parent.relative_to(ROOT)
CORE = Path("Sources/SaugerCore")
NATIVE = Path("SkyPhone/Native")
TUNNEL = ("SkyLoopbackProfile.swift", "PacketTunnelProvider.swift")
TESTS = ("SkyPhoneDisplayTests.swift", "SkyPhoneOverlayTests.swift", "SkyPhoneInputTests.swift")
SHARED = ("SkyPhone", "SkyPhoneInput", "SkyPhoneOverlayLayout", "SkyPhoneRelay", "SkyPhoneScreen")


def digest(data):
    return hashlib.sha256(data).hexdigest()


def cut(text, start="", end=""):
    left = text.index(start)
    return text[left:text.index(end, left) if end else None]


def stage(folder, testing=False):
    files = {}
    inputs = {}

    def read(path):
        path = Path(path)
        data = (ROOT / path).read_bytes()
        inputs[str(path)] = digest(data)
        return data.decode().replace("\r\n", "\n")

    for name in SHARED:
        files[name] = read(CORE / (name + ".swift"))
    # Keep the control state machine, without the main application's configuration copy.
    for code, message in {
        "configuration": "请先填写 HTTPS 地址、密钥与模型。",
        "changed": "授权、模型或密钥已变化。请重新开启。",
        "unsupported": "请检查系统共享以及模型的图像与工具支持。",
        "focus": "为保护授权和设置界面，不能在控制测试页执行触控和输入。"
    }.items():
        files["SkyPhone"], count = re.subn(rf'case \.{code}: return "[^"]+"',
                                           f'case .{code}: return "{message}"', files["SkyPhone"])
        if count != 1:
            raise ValueError(f"SkyIssue.{code} changed")
    files["SkyPhoneRelay"] = files["SkyPhoneRelay"].replace("In Sauger only", "In SkyPhone Debug only")
    files["SkyPastePermit"] = "import Foundation\n" + cut(read(CORE / "SkyPhoneHistory.swift"), "struct SkyPastePermit")
    files["SkySpeechLanguage"] = cut(read(CORE / "SkyPhoneRealtime.swift"), end="/// GA Realtime")
    # Only SHA-256 is used by SkyPhoneConsent. No signer is linked.
    files["ConsentDigest"] = cut(read(CORE / "AppleCodeSigning.swift"), end="    static func sha256Hex") + "}\n"
    if testing:
        files["ConsentDigest"] += "#if !canImport(CryptoKit)\n" + cut(
            read(CORE / "DispatchRequests.swift"), "struct PureSHA256")
    # Reuse endpoint validation, SSE, protocol conversion and the redirect refusal.
    # Exclude the coding prompt, tools, profile storage, ordinary agent and usage journal.
    relay = read(CORE / "Relay.swift")
    files["RelayTypes"] = (cut(relay, end="    static func modelRequest") + "}\n"
                           + cut(relay, "struct EventStream", "struct Relay: Transport")
                           .replace("private final class NoRedirect", "final class NoRedirect")
                           + cut(read(CORE / "Context.swift"), end="struct ContextWindow")
                           + cut(read(CORE / "Agent.swift"), end="struct Agent {"))
    files["ProtocolAdapter"] = read(CORE / "ProtocolAdapter.swift").replace(
        'case "reasoning_summary":', 'case "reasoning_summary": continue')
    for name in ("RelayTypes", "ProtocolAdapter"):
        files[name] = re.sub(r'^ +ResponseSummary\.current\?.*\n', '', files[name], flags=re.M)
    files["ControlRelay"] = read(HERE / "ControlRelay.swift")
    files["DisplayCheck"] = read(HERE / "DisplayCheck.swift")
    if testing:
        files["InspectionTypes"] = cut(read(NATIVE / "SkyConnectionStatus.swift"), "struct SkyInspectionEvidence")
    if not testing:
        for name in ("ControlSession", "ControlPage"):
            files[name] = read(HERE / (name + ".swift"))
        for name in ("SkyNativeDevice", "SkyConnectionStatus", "SkyNativeAccess", "SkyNativeGestures",
                     "SkyPairingFile", "SkyLoopbackProfile"):
            files[name] = read(NATIVE / (name + ".swift"))
        for name in ("SkyPhoneCapture", "SkyLoopbackToggle"):
            files[name] = read(Path("App") / (name + ".swift"))
        # Isolate user-facing pairing and VPN names. Preserve SaugerConnectionStage etc.
        for name in ("SkyNativeDevice", "SkyConnectionStatus", "SkyLoopbackToggle"):
            files[name] = re.sub(r'\bSauger\b', "SkyPhone Debug", files[name])
        files["PacketTunnelProvider"] = read("SkyPhone/Tunnel/PacketTunnelProvider.swift")
        audio = read("App/SkyPhoneAudio.swift")
        files["SkyPhoneAudio"] = (cut(audio, end="/// Each generation") + "@MainActor enum SkyPhoneAudio {\n"
                                  + cut(audio, "    static var authorized:", "    var playedMS:") + "}\n"
                                  + cut(audio, "enum SkyVoiceStop:", "@MainActor enum SkyPhoneSpeech"))
    folder.mkdir(parents=True)
    for name, source in sorted(files.items()):
        (folder / (name + ".swift")).write_text(source)
    return inputs

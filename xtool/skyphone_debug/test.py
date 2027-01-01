"""No-device regression suite. Compiles the debug app's actual control core with synthetic peers."""
from pathlib import Path
import shutil
import subprocess
import tempfile

from sources import ROOT, HERE, TESTS, stage, cut


def test(work):
    path = work / "Regression"
    stage(path / "Sources/SaugerCore", testing=True)
    (path / "Package.swift").write_text("""// swift-tools-version: 5.10
import PackageDescription
let package = Package(name:"ControlTests",targets:[
    .target(name:"SaugerCore"),
    .testTarget(name:"ControlTests",dependencies:["SaugerCore"])
])
""")
    tests = path / "Tests/ControlTests"
    tests.mkdir(parents=True)
    for name in TESTS:
        shutil.copyfile(ROOT / "Tests/SaugerTests" / name, tests / name)
    # Exercise the device gates themselves with inert UIKit records and
    # synthetic grayscale samples. Keep both fixtures outside device inputs.
    display = (ROOT / HERE / "DisplayCheck.swift").read_text()
    start = cut(display, "    func start(", "    private func geometry(")
    refresh = cut(display, "    private func invalid()", "    private func drawPattern(").replace("private func invalid()", "func invalid()")
    accept = cut(display, "    func accept(", "        guard let space = CGColorSpace")
    accept += "        let levels = image.levels\n" + cut(display, "        if let reason = invalid() { throw reason }\n        let end", "    func stop()")
    checks = start.replace("#selector(refresh(_:))", "()") + refresh.replace("@objc ", "") + accept
    replay = (ROOT / HERE / "DisplayReplay.swift").read_text().replace("// INSERT DISPLAY METHODS", checks)
    (tests / "ControlTests.swift").write_text((ROOT / HERE / "ControlTests.swift").read_text() + "\n" + replay)
    fixture = (ROOT / HERE / "SessionTests.swift").read_text()
    audio = (ROOT / "App/SkyPhoneAudio.swift").read_text()
    doubles = (ROOT / "SkyPhone/Tests/VoiceLifecycle.swift").read_text()
    session = (ROOT / HERE / "ControlSession.swift").read_text()
    (tests / "SessionTests.swift").write_text(
        fixture + "\n" + cut(doubles,"enum SkyPhoneAudio","struct AVSpeechSynthesisVoice")
        + cut(audio,"enum SkyVoiceStop:", "@MainActor enum SkyPhoneSpeech")
        + cut(session,"@MainActor final class SkyPhoneSession").replace(": ObservableObject","").replace("@Published ",""))
    subprocess.run(["swift", "test", "--disable-automatic-resolution", "-j", "4"], cwd=path, check=True)
    for name in ("voice_lifecycle.py", "loopback.py"):
        subprocess.run(["python3", "-B", ROOT / "SkyPhone/Tests" / name], cwd=path, check=True)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="skyphone-tests-") as path:
        test(Path(path))

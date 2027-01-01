"""Run the app's speech pipeline against deterministic, in-memory platform doubles."""
from pathlib import Path
import subprocess
import tempfile

here = Path(__file__).resolve().parent
app = here.parents[1] / "App"
audio = (app / "SkyPhoneAudio.swift").read_text(encoding="utf-8")
session = (app / "SkyPhoneSession.swift").read_text(encoding="utf-8")


def section(source, start, end):
    first = source.index(start)
    return source[first:source.index(end, first)]


# Only the on-device API and the external app/relay boundary are substituted.
# Keep the actual recognition, cancellation, timing, playback and input tap code.
pipeline = section(audio, "enum SkyVoiceStop:", "struct SkyPhoneVoiceOptions")
methods = (section(session, "    func enteredBackground()", "    func micTest()")
           + section(session, "    private func holdMicForReply()", "    private func activityStart()")
           + section(session, "    private func realtimeFailure(", "        let previous = realtimeTurn.failure")
           + "        stop()\n    }\n")
send = section(session, "    func send(_ command:", "        job = Task")
assert "holdMicForReply()" in send and "stopMic()" not in send
assert "try checkVoiceContinuity()" in section(session, "    private func checkedBinding(", "    private func issue(")
assert "stopMic()" in section(session, "    func pause(", "    func stop()")
fixture = (here / "VoiceLifecycle.swift").read_text(encoding="utf-8")
source = fixture.replace("// APP_AUDIO", pipeline).replace("// APP_METHODS", methods)
with tempfile.TemporaryDirectory(prefix="sky-voice-") as temp:
    directory = Path(temp)
    swift = directory / "Voice.swift"
    swift.write_text(source, encoding="utf-8")
    binary = directory / "voice"
    subprocess.run(["swiftc", "-parse-as-library", "-swift-version", "5", swift, "-o", binary], check=True)
    subprocess.run([binary], check=True, timeout=35)

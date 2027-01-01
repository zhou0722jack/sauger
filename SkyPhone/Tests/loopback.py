"""Run the real host state machine and packet filter without NetworkExtension or sockets."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
source = (root / "App/SkyLoopbackToggle.swift").read_text()
controller = source[source.index("@MainActor private final class"):source.index("@MainActor struct SkyLoopbackToggle")]
controller = controller.replace("private final class SkyLoopbackController: ObservableObject", "final class SkyLoopbackController")
controller = controller.replace("@Published ", "")
controller = controller[:controller.index("    private var identifier")] + """
    private var identifier: String? { Fixture.provider }
""" + controller[controller.index("    private func read("):]
controller = controller[:controller.index("    private func competingRoute")] + """
    private func competingRoute() -> Bool { Fixture.external }
""" + controller[controller.index("    private func state("):]
controller = controller.replace("UIApplication.shared.applicationState == .active", "Fixture.foreground")
assert "import NetworkExtension" not in controller
with tempfile.TemporaryDirectory(prefix="sauger-loopback-") as temp:
    path = Path(temp)
    (path / "Controller.swift").write_text("import Foundation\n" + controller)
    subprocess.run(["swiftc", "-swift-version", "5", "-parse-as-library", path / "Controller.swift",
                    root / "SkyPhone/Tests/Loopback.swift", root / "SkyPhone/Native/SkyLoopbackProfile.swift",
                    root / "SkyPhone/Tunnel/PacketTunnelProvider.swift", "-o", path / "loopback"], check=True)
    subprocess.run([path / "loopback"], check=True, timeout=15)

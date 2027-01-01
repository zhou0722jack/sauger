#!/usr/bin/env python3
"""Offline exercise of the pinned setup, runtime driver, host and vault guards.

Only the adapters for DeviceHub, UIKit, Darwin and Keychain are fixtures. The
iOS type check in Validation/check-modules.sh uses the real dependencies.
Run python3 -B SkyPhone/Tests/connection.py /path/to/pinned.zip [GUARDED]
"""
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(root))
import prepare
from Validation.external_runtime import section


def check_pinned_vault(out, guarded, vault):
    """Exercise actual v1 model coding, sizes, dates and vault canonicalization.

    The synthetic fingerprint is a fixture only in this temporary Linux test
    executable. Neither a Security driver nor a transport is compiled here.
    """
    sources = guarded / "Packages/DeviceHubKit/Sources"
    store = sources / "DeviceHubPersistence"
    models = (store / "PairingModels.swift").read_text()
    models = models.replace("import CryptoKit", "").replace("import DeviceHubCore", "")
    models = section(models, "        let privateKey:", "/// Durable milestone",
                     "        try HostIdentityFingerprint(data:Data(repeating:1,count:32))\n    }\n}\n")
    identity = (sources / "DeviceHubCore/DeviceIdentity.swift").read_text()
    codec = (store / "KeychainPairingStore.swift").read_text()
    driver = (store / "KeychainDriver.swift").read_text()
    driver = driver[:driver.index("/// Security.framework implementation")].replace("import Security", "")
    fixtures = (root / "Tests/Connection.swift").read_text()
    code = out / "VaultSchema.swift"
    code.write_text("\n".join([
        "import Foundation\nimport Glibc",
        identity[:identity.index("/// Whether this controller")], models,
        "let errSecDuplicateItem = -25299, errSecItemNotFound = -25300", driver,
        fixtures[fixtures.index("struct SecurityKeychainDriver:"):fixtures.index("enum Lease")],
        codec[codec.index("public actor KeychainPairingStore"):codec.index("private func traceDecodeFailure")],
        codec[codec.index("private enum DateValidationForStore"):codec.index("/// Generates controller credentials")],
        "private func traceDecodeFailure(_ error:PairingPersistenceError) {}",
        "private func traceKeychainReadFailure(_ error:KeychainDriverError) {}",
        vault[:vault.index("    func persistence()")] + "}",
        """@main enum Sample {
    static func main() async throws {
        let stamp = Date(timeIntervalSince1970:1700000000)
        let controller = try ControllerIdentity(identifier:.init(rawValue:UUID()),udid:.init(rawValue:"test"),
            longTermSecretKey:.init(data:Data(repeating:2,count:32)),
            alternateIRK:.init(data:Data(repeating:3,count:16)),createdAt:stamp)
        var vault = PairingVault(controller:controller)
        let target = try TargetPairingRecord(deviceID:.init(rawValue:"local"),accountIdentifier:.init(rawValue:"test"),
            peerIdentifier:.init(rawValue:"test"),peerPublicKey:.init(data:Data(repeating:4,count:32)),
            peerAlternateIRK:.init(data:Data(repeating:5,count:16)),hostIdentityFingerprint:controller.fingerprint(),
            displayName:"Sample iPad",productType:"iPadTest",operatingSystemVersion:nil,
            completion:.committedAfterM6(verifiedAt:stamp,committedAt:stamp))
        vault.targets = [target]
        let data = try PairingVaultCodec.encode(vault)
        let checked = try SkyPairingDocument.checked(data)
        let decoded = try PairingVaultCodec.decode(checked)
        precondition(decoded.targets == [target] && decoded.controller == controller && checked == data)
        var object = try JSONSerialization.jsonObject(with:data) as! [String:Any]
        var targets = object["targets"] as! [[String:Any]]
        for field in ["peerPublicKey","peerAlternateIRK","hostIdentityFingerprint"] {
            var bad = targets
            bad[0][field] = Data([0]).base64EncodedString()
            object["targets"] = bad
            let malformed = try JSONSerialization.data(withJSONObject:object)
            precondition((try? SkyPairingDocument.checked(malformed)) == nil)
        }
        targets[0]["completion"] = ["stage":"committedAfterM6","verifiedAt":2,"committedAt":1]
        object["targets"] = targets
        let wrongDate = try JSONSerialization.data(withJSONObject:object)
        precondition((try? SkyPairingDocument.checked(wrongDate)) == nil)
        print("PASS pinned DeviceHub v1 vault codec round trip, key sizes and M6 date checks (mock fingerprint)")

        let fields: [String:Any] = ["HostID":"fixture", "UDID":"local", "identifier":UUID().uuidString,
            "public_key":Data(repeating:8,count:32), "private_key":Data(repeating:9,count:32),
            "alt_irk":Data(repeating:5,count:16)]
        let plist = try PropertyListSerialization.data(fromPropertyList:fields,format:.binary,options:0)
        guard case .needsPairing(let hints) = try SkyPairingImport.inspect(plist) else { fatalError() }
        let service = "synthetic", key = KeychainItemDescriptor.pairingVault(service:service)
        let candidate = try SkyPairingCandidate(pairing:hints,service:service)
        let store = KeychainPairingStore(driver:candidate,descriptor:key,generateControllerIdentity:{ controller })
        let generated = try await store.loadOrCreateControllerIdentity()
        precondition(generated == controller)
        let mockPeer = try VerifiedM5Pairing(deviceID:target.deviceID,accountIdentifier:target.accountIdentifier,
            peerIdentifier:target.peerIdentifier,peerPublicKey:target.peerPublicKey,peerAlternateIRK:target.peerAlternateIRK,
            displayName:target.displayName,productType:target.productType,verifiedAt:stamp)
        _ = try await store.saveVerifiedM5(mockPeer)
        let pending = SkyPairingCandidate.pendingKey(service).service
        let staged = try PairingVaultCodec.decode(SecurityKeychainDriver.items[pending]!)
        guard case .provisionalAfterVerifiedM5 = staged.targets.first?.completion else { fatalError() }
        _ = try await store.commitM6(for:target.deviceID,committedAt:stamp)
        precondition(SecurityKeychainDriver.items[service] == nil && SecurityKeychainDriver.items[pending] == data)
        try candidate.promote(authenticated:true,verifiedRoute:true,ready:true)
        precondition(SecurityKeychainDriver.items == [service:data])
        print("PASS pinned KeychainPairingStore synthetic M5/M6 staging and promotion, independent controller")
    }
}"""]))
    subprocess.run(["swiftc", "-swift-version", "5", "-parse-as-library", code,
                    store / "PairingIdentifiers.swift", store / "PairingKeyMaterial.swift",
                    "-o", out / "schema"], check=True)
    subprocess.run([out / "schema"], check=True, timeout=10)


with tempfile.TemporaryDirectory(prefix="sauger-pair-") as folder:
    out = Path(folder)
    prepare.extract(Path(sys.argv[1]).read_bytes(), out)
    runtime = out / "Runtime/Sources"
    client = (runtime / "CellUseRuntime/CellUseConnection.swift").read_text()
    route = (runtime / "CellUseRuntime/ExistingLocalRoute.swift").read_text()
    routed = (runtime / "PhoneProbeRouting/RoutedNativeClient.swift").read_text()
    for forbidden in ("NetworkExtension", "CellUseTunnel", "TunnelConfiguration", "loadAllFromPreferences",
                      "startVPNTunnel", "stopVPNTunnel", ".localVPN"):
        assert forbidden not in client + route
    assert "probeUDP(route)" in route and "await probeTCP" in route and "reply == nonce" in route
    assert "guard gate.valid" in client and "remoteTargetPolicy: .authenticatedDevices" in client
    assert "mode:.skyPhone" in client and "route.port(advertised:" in routed
    assert 'checks[id]?.1 == "rejected"' in routed
    # Keep the generated driver/event consumers and production state machine.
    client = client[client.index("public enum SaugerConnectionStage"):client.index("#endif")]
    client = section(client, "        let route = try ConnectionRoute", "        setup = ",
                     """        let failures = SaugerFailures()
        Lab.failure = { failures.record($0) }
        driver = NativeConnectionDriver(client:DeviceHubClient(persistence:persistence), gate:SaugerRouteGate(),
                                        routing:RouteDiagnostics(), failures:failures)
""")
    client = section(client, "    /// Creates a runtime", "@MainActor private final class NativeConnectionDriver", "}\n")
    status = (root / "Native/SkyConnectionStatus.swift").read_text()
    host = (root / "Native/SkyNativeDevice.swift").read_text()
    host = host[host.index("@MainActor protocol SkyDisplayInspection"):host.index("    func frame(after:")] + """
    // Fixture-only call to the actual transport gate. No native FFI is linked.
    func attemptFixtureCommand() async throws {
        guard let connection else { fatalError("Expected an open session") }
        try await connection.saugerCommand(DeviceCommand())
    }
}
"""
    assert "seconds(120)" not in host and "120_000" not in host
    host = section(host, "    func checkLocal", "    func close(", "")
    host = host.replace("@Published ", "").replace(": ObservableObject, SkyDevice", "")
    host = host.replace("Bundle.main.bundleIdentifier", 'Optional("test.app")')
    vault = (root / "Native/SkyPairingFile.swift").read_text()
    assert ".disabled(" not in vault and "onCancellation:" in vault
    assert "startAccessingSecurityScopedResource()" in vault and "stopAccessingSecurityScopedResource()" in vault
    assert "NSFileCoordinator()" in vault and "onPicking(false)" in vault
    assert vault.count('Button("导入配对文件")') == 1 and ".propertyList" in vault
    assert "device.generate(matching:hints)" in vault and "device.importRecord(bytes)" in vault
    assert not any(term in vault for term in (" print(", "NSLog(", "UIPasteboard", "Data(contentsOf:"))
    vault = vault[vault.index("enum SkyPairingFileIssue"):vault.index("struct SkyPairingFilePicker")]
    vault = section(vault, "        var system = utsname()", "    static func checked(",
                    '        return "iPadTest"\n    }\n')
    vault = section(vault, "    static func load(", "    static func readLocal(", "")
    vault = section(vault, "    func persistence()", "struct SkyPairingSelection",
                    "    func persistence() -> PairingPersistenceClient { .init(candidate:self) }\n}\n")
    source = out / "Production.swift"
    flags = []
    native = ""
    if len(sys.argv) > 2:
        guarded = Path(sys.argv[2])
        check_pinned_vault(out, guarded, vault)
        transport = guarded / "Packages/DeviceHubKit/Sources/DeviceHubTransport"
        boundary = (transport / "NativeSessionBoundary.swift").read_text()
        decoder = (guarded / "Sources/DeviceHubLive/DeviceHubNativeFailureDecoder.swift").read_text()
        mapping = (transport / "DeviceHubClientLive+Mapping.swift").read_text()
        native = "\n".join((boundary[boundary.index("public struct NativeSessionFailure"):boundary.index("/// Stable controller")],
                            decoder[decoder.index("enum DeviceHubNativeFailureDecoder"):],
                            mapping[mapping.index("func mapNativeFailure("):]))
        flags = ["-D", "GUARDED"]
    core = root.parent / "Sources/SaugerCore"
    direction = (core / "SkyPhone.swift").read_text().split("enum SkyOrientation:",1)[1].split("struct SkyFrame",1)[0]
    panel = (core / "SkyPhoneScreen.swift").read_text().split("enum SkySource:",1)[0]
    source.write_text("\n".join(["import Foundation\nimport Glibc", "enum SkyOrientation:" + direction, panel,
                                 native, client, host, vault,
                                 status[status.index("struct SkyConnectionStatus"):]]))
    subprocess.run(["swiftc", *flags, "-swift-version", "5", "-parse-as-library", source,
                    out / "Sources/CellUse/PhoneConnectionSetup.swift",
                    runtime / "PhoneProbeCore/ConnectionRoute.swift", root / "Tests/Connection.swift",
                    "-o", out / "tests"], check=True)
    subprocess.run([out / "tests"], check=True, timeout=60)

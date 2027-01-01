// Adapted from anandx/skydive-ios 42217f27, CellUsePacketTunnelProvider and LocalPacketRoute.
// Copyright 2026 Raynan Wuyep and cell-use contributors. Apache-2.0, see Notices/SkyPhone.
// Sauger restricts the profile to the host's embedded provider and a fixed local /32.
#if os(iOS)
import Foundation
@preconcurrency import NetworkExtension
import Darwin

final class PacketTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    // All mutable provider state is confined to this queue. Generation checks
    // discard callbacks from a stopped/replaced packet flow.
    private enum TunnelError: Error { case invalidConfiguration, connectionStopped, packetWriteFailed }
    private let queue = DispatchQueue(label: "local.sauger.packet-route")
    private var generation: UUID?
    private var route: LocalPacketRoute?

    override func startTunnel(options: [String: NSObject]?,
                                   completionHandler: @escaping (Error?) -> Void) {
        let completion = StartCompletion(completionHandler)
        queue.async {
            do {
                guard let tunnelProtocol = self.protocolConfiguration as? NETunnelProviderProtocol else {
                    throw TunnelError.invalidConfiguration
                }
                guard let identifier = Bundle.main.bundleIdentifier,
                      SkyLoopbackProfile.matches(tunnelProtocol.providerConfiguration),
                      tunnelProtocol.providerBundleIdentifier == identifier,
                      tunnelProtocol.serverAddress == SkyLoopbackProfile.peer,
                      !tunnelProtocol.includeAllNetworks else { throw TunnelError.invalidConfiguration }
                let id = UUID()
                self.generation = id
                self.route = LocalPacketRoute()
                let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: SkyLoopbackProfile.peer)
                let ipv4 = NEIPv4Settings(addresses: [SkyLoopbackProfile.local],
                                         subnetMasks: ["255.255.255.255"])
                ipv4.includedRoutes = [NEIPv4Route(destinationAddress: SkyLoopbackProfile.peer,
                                                  subnetMask: "255.255.255.255")]
                ipv4.excludedRoutes = [.default()]
                settings.ipv4Settings = ipv4
                settings.mtu = 1500
                // No DNS, IPv6 or default-route interception; no external server.
                self.setTunnelNetworkSettings(settings) { error in
                    self.queue.async {
                        guard self.generation == id else {
                            completion.call(TunnelError.connectionStopped)
                            return
                        }
                        if let error {
                            self.generation = nil
                            self.route = nil
                            completion.call(error)
                            return
                        }
                        self.readPackets(generation: id)
                        completion.call(nil)
                    }
                }
            } catch {
                self.generation = nil
                self.route = nil
                completion.call(error)
            }
        }
    }

    private func readPackets(generation id: UUID) {
        guard generation == id else { return }
        packetFlow.readPackets { packets, families in
            self.queue.async {
                guard self.generation == id, let route = self.route else { return }
                var reflected: [Data] = []
                for (packet, family) in zip(packets, families) where family.int32Value == AF_INET {
                    if let output = route.reflect(packet) { reflected.append(output) }
                }
                if !reflected.isEmpty && !self.packetFlow.writePackets(
                    reflected, withProtocols: reflected.map { _ in NSNumber(value: AF_INET) }) {
                    self.generation = nil
                    self.route = nil
                    self.cancelTunnelWithError(TunnelError.packetWriteFailed)
                    return
                }
                self.readPackets(generation: id)
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason,
                                  completionHandler: @escaping () -> Void) {
        let completion = StopCompletion(completionHandler)
        queue.async {
            self.generation = nil
            self.route = nil
            completion.call()
        }
    }
}

// NetworkExtension's completion blocks predate Sendable annotations. Each is
// transferred to the serial provider queue and invoked exactly once there.
private final class StartCompletion: @unchecked Sendable {
    let call: (Error?) -> Void
    init(_ call: @escaping (Error?) -> Void) { self.call = call }
}
private final class StopCompletion: @unchecked Sendable {
    let call: () -> Void
    init(_ call: @escaping () -> Void) { self.call = call }
}
#endif

import Foundation

/// Reflects only TCP/UDP traffic addressed to this tunnel's configured peer.
/// Source/destination exchange preserves IPv4 and TCP/UDP pseudoheader sums.
struct LocalPacketRoute: Sendable {
    private let source = SkyLoopbackProfile.localBytes
    private let destination = SkyLoopbackProfile.peerBytes

    func reflect(_ packet: Data) -> Data? {
        var bytes = Array(packet)
        guard bytes.count >= 20, bytes[0] >> 4 == 4 else { return nil }
        let headerLength = Int(bytes[0] & 0x0f) * 4
        let totalLength = Int(bytes[2]) * 256 + Int(bytes[3])
        guard headerLength >= 20, headerLength <= bytes.count,
              totalLength == bytes.count, totalLength >= headerLength,
              bytes[9] == 6 || bytes[9] == 17,
              Array(bytes[12..<16]) == source,
              Array(bytes[16..<20]) == destination else { return nil }
        // Preserve options, fragmentation fields, payload and checksums verbatim.
        bytes.replaceSubrange(12..<16, with: destination)
        bytes.replaceSubrange(16..<20, with: source)
        return Data(bytes)
    }
}

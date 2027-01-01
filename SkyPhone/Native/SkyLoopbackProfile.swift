/// Shared by the native host and its packet-tunnel extension. No address is user-configurable.
enum SkyLoopbackProfile {
    static let localBytes: [UInt8] = [10, 7, 1, 1]
    static let peerBytes: [UInt8] = [10, 7, 0, 1]
    static let local = localBytes.map(String.init).joined(separator: ".")
    static let peer = peerBytes.map(String.init).joined(separator: ".")
    static let values = ["cellUseTunnelVersion":"1", "interfaceAddress":local, "deviceAddress":peer]

    static func matches(_ values: [String:Any]?) -> Bool {
        (values as? [String:String]) == Self.values
    }

    static func provider(host: String?) -> String? {
        guard let host, !host.isEmpty else { return nil }
        return host + ".tunnel"
    }

    // Never re-enable an existing disabled profile. iOS may have selected another VPN.
    enum State { case missing, disabled, idle, active, changing }
    enum Request { case inspect, start, stop }
    enum Action { case none, install, connect, disconnect, conflict, selectInSettings }

    static func decide(_ request: Request, state: State, competingRoute: Bool) -> Action {
        switch (request, state) {
        case (.stop, .active): return .disconnect
        case (.start, .disabled): return .selectInSettings
        case (.start, .missing): return competingRoute ? .conflict : .install
        case (.start, .idle): return competingRoute ? .conflict : .connect
        default: return .none
        }
    }
}

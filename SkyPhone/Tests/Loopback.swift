import Foundation

let NEVPNErrorDomain = "NEVPNErrorDomain"
let NEVPNConnectionErrorDomain = "NEVPNConnectionErrorDomain"

// Linux fixtures. Only the iOS boundaries are simulated.
@MainActor enum Fixture {
    static var provider: String? = "test.sauger.tunnel"
    static var external = false
    static var foreground = true
    static var profiles: [NETunnelProviderManager] = []
    static var events: [String] = []
    static var save: () throws -> Void = {}
}

final class NETunnelProviderProtocol {
    var providerBundleIdentifier: String?
    var serverAddress: String?
    var providerConfiguration: [String:Any]?
    var includeAllNetworks = false
}

@MainActor final class Link {
    enum State { case connected, connecting, reasserting, disconnecting, disconnected, invalid }
    var status: State = .disconnected
    func startVPNTunnel() throws { Fixture.events.append("start"); status = .connected }
    func stopVPNTunnel() { Fixture.events.append("stop"); status = .disconnected }
    func fetchLastDisconnectError(_ done: (Error?) -> Void) { done(nil) }
}

@MainActor final class NETunnelProviderManager {
    let connection = Link()
    var protocolConfiguration: Any?
    var localizedDescription: String?
    var isOnDemandEnabled = false
    var onDemandRules: [String]?
    var isEnabled = false
    static func loadAllFromPreferences() async throws -> [NETunnelProviderManager] { Fixture.profiles }
    func saveToPreferences() async throws {
        Fixture.events.append("save")
        try Fixture.save()
        Fixture.profiles.append(self)
    }
}

@main struct Loopback {
    @MainActor static func main() async throws {
        let control = SkyLoopbackController.shared
        func check(_ events: [String]) async {
            while control.busy { await Task.yield() }
            precondition(Fixture.events == events)
            Fixture.events = []
        }
        precondition(SkyLoopbackProfile.provider(host:"test.sauger") == Fixture.provider)
        precondition(SkyLoopbackProfile.provider(host:nil) == nil)
        precondition(SkyLoopbackProfile.local == "10.7.1.1" && SkyLoopbackProfile.peer == "10.7.0.1")
        for state: SkyLoopbackProfile.State in [.missing,.idle,.disabled,.changing,.active] {
            for route in [false,true] {
                precondition(SkyLoopbackProfile.decide(.inspect,state:state,competingRoute:route) == .none)
            }
        }
        control.refresh()
        await check([])
        Fixture.external = true
        control.userChanged(true)
        await check([])
        precondition(control.failure != nil)
        Fixture.external = false
        Fixture.save = { throw NSError(domain:"TestDenied",code:5,
                                       userInfo:[NSLocalizedDescriptionKey:"permission denied: FIXTURE_PRIVATE"]) }
        control.userChanged(true)
        await check(["save"])
        precondition(control.failure?.contains("TestDenied 5") == true)
        precondition(control.failure?.contains("拒绝") == true && control.failure?.contains("FIXTURE_PRIVATE") == false)
        Fixture.save = { throw NSError(domain:NEVPNErrorDomain,code:1,
                                       userInfo:[NSLocalizedDescriptionKey:"missing entitlement"]) }
        control.userChanged(true)
        await check(["save"])
        precondition(control.failure?.contains("签名权限") == true)
        Fixture.save = { Fixture.external = true }
        control.userChanged(true)
        await check(["save"])
        precondition(control.failure != nil)
        Fixture.external = false
        Fixture.profiles = []
        Fixture.save = { Fixture.foreground = false }
        control.userChanged(true)
        await check(["save"])
        Fixture.foreground = true
        control.refresh()
        await check([])
        Fixture.profiles = []
        Fixture.save = { control.cancelPending() }
        control.userChanged(true)
        await check(["save"])
        control.refresh()
        await check([])
        Fixture.profiles = []
        Fixture.save = {}
        control.userChanged(true)
        control.userChanged(true)
        await check(["save","start"])
        precondition(control.enabled)
        control.refresh()
        await check([])
        let ours = Fixture.profiles[0]
        let foreign = NETunnelProviderManager()
        foreign.connection.status = .connected
        Fixture.profiles.append(foreign)
        control.userChanged(false)
        await check(["stop"])
        precondition(!control.enabled && foreign.connection.status == .connected)
        Fixture.profiles = [foreign]
        control.userChanged(false)
        await check([])
        control.userChanged(true)
        await check([])
        Fixture.profiles = [ours,ours]
        control.userChanged(true)
        await check([])
        Fixture.profiles = [ours]
        control.userChanged(true)
        await check(["start"])
        control.cancelPending()
        control.refresh()
        await check([])
        precondition(ours.connection.status == .connected)
        control.userChanged(false)
        await check(["stop"])
        ours.isEnabled = false
        control.userChanged(true)
        await check([])
        ours.isEnabled = true
        ours.isOnDemandEnabled = true
        control.userChanged(true)
        await check([])
        ours.isOnDemandEnabled = false
        (ours.protocolConfiguration as! NETunnelProviderProtocol).providerConfiguration = [:]
        control.userChanged(true)
        await check([])
        Fixture.provider = nil
        control.userChanged(true)
        await check([])
        precondition(control.failure?.contains("签名") == true)
        print("PASS manual switch, denial, conflict, background, ownership, duplicate and invalid profile")

        let route = LocalPacketRoute()
        var packet = Data([0x45,0,0,28,0,0,0,0,64,17,0,0,10,7,1,1,10,7,0,1,1,2,3,4,0,8,0,0])
        let result = route.reflect(packet)!
        precondition(Array(result[12..<20]) == [10,7,0,1,10,7,1,1] && result[20...] == packet[20...])
        precondition(route.reflect(result) == nil && route.reflect(packet.dropLast()) == nil)
        packet[9] = 6
        precondition(route.reflect(packet) != nil)
        for (index,value) in [(0,0x65),(9,1),(15,2),(19,2),(3,27)] {
            var wrong = packet
            wrong[index] = UInt8(value)
            precondition(route.reflect(wrong) == nil)
        }
        print("PASS TCP/UDP direction, fixed addresses, protocol, length and version")
    }
}

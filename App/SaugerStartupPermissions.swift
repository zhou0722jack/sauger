import AVFAudio
import Combine
import Speech
import UIKit
import UserNotifications
#if SAUGER_CELLUSE
import Darwin
#endif

/// Coordinates iOS prompts only. No audio session, speech task, notifications
/// preference, screen capture, pairing, or network tunnel is started here.
@MainActor final class SaugerStartupPermissions {
    static let shared = SaugerStartupPermissions()
    private typealias Permission = StartupPermissionSequence.Permission
    private let sequence: StartupPermissionSequence

    private init() {
        #if SAUGER_CELLUSE
        let info = Bundle.main.infoDictionary
        let pairing = (info?["NSLocalNetworkUsageDescription"] as? String)?.isEmpty == false &&
            (info?["NSBonjourServices"] as? [String])?.contains("_remotepairing._tcp") == true
        #else
        let pairing = false
        #endif
        sequence = StartupPermissionSequence(defaults:.standard,pairing:pairing,
            interactive:Self.waitForWindow,needsPrompt:Self.needsPrompt,prompt:Self.prompt)
    }

    func prepare() async {
        #if DEBUG
        if UserDefaults.standard.bool(forKey:"SaugerSkipStartupPermissions") { return }
        #endif
        await sequence.prepare()
    }

    private static func waitForWindow() async -> Bool {
        let app = UIApplication.shared
        func ready() -> Bool {
            app.applicationState == .active && app.connectedScenes.contains { scene in
                guard let scene = scene as? UIWindowScene, scene.activationState == .foregroundActive,
                      let key = scene.keyWindow else { return false }
                return !key.isHidden && key.rootViewController != nil
            }
        }
        guard app.isProtectedDataAvailable, app.applicationState != .background else { return false }
        if ready() { return true }
        // Permission alerts can temporarily deactivate every scene. Resume on
        // activation, but leave unfinished steps for a fresh foreground batch
        // if the app was actually backgrounded or the device locked.
        let events = [UIApplication.didBecomeActiveNotification, UIScene.didActivateNotification,
                      UIWindow.didBecomeKeyNotification, UIApplication.didEnterBackgroundNotification,
                      UIApplication.protectedDataWillBecomeUnavailableNotification]
        let changes = events.map { NotificationCenter.default.publisher(for:$0) }
        for await change in Publishers.MergeMany(changes).values {
            if change.name == UIApplication.didEnterBackgroundNotification ||
               change.name == UIApplication.protectedDataWillBecomeUnavailableNotification ||
               !app.isProtectedDataAvailable || app.applicationState == .background { return false }
            if ready() { return true }
        }
        return false
    }

    private static func needsPrompt(_ item: Permission) async -> Bool {
        switch item {
        case .microphone: return AVAudioApplication.shared.recordPermission == .undetermined
        case .speech: return SFSpeechRecognizer.authorizationStatus() == .notDetermined
        case .notifications:
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            return settings.authorizationStatus == .notDetermined
        case .localNetwork:
            // No public status query. The system owns and enforces the actual
            // decision, including during subsequent user-initiated pairing.
            return true
        }
    }

    private static func prompt(_ item: Permission) async {
        switch item {
        case .microphone:
            _ = await AVAudioApplication.requestRecordPermission()
        case .speech:
            await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { _ in continuation.resume() }
            }
        case .notifications:
            _ = await SkyPhoneAlerts.shared.authorize()
        case .localNetwork:
            #if SAUGER_CELLUSE
            if triggerLocalNetworkAlert() {
                // The implicit alert has no completion handler. Give iOS a
                // chance to deactivate the app before checking the window.
                try? await Task.sleep(for:.milliseconds(500))
            }
            #endif
        }
    }

    #if SAUGER_CELLUSE
    /// Apple TN3179, "Trigger the local network alert". Bind a UDP peer on
    /// a local IPv6 link, then close without any send, receive or discovery.
    /// This is best effort. Absence of a link doesn't imply a denial or grant.
    private static func triggerLocalNetworkAlert() -> Bool {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return false }
        defer { freeifaddrs(first) }
        for entry in Swift.sequence(first:first,next:{ $0.pointee.ifa_next }) {
            let interface = entry.pointee
            let flags = UInt32(IFF_UP | IFF_BROADCAST)
            guard interface.ifa_flags & flags == flags,
                  let address = interface.ifa_addr, address.pointee.sa_family == AF_INET6,
                  address.pointee.sa_len >= MemoryLayout<sockaddr_in6>.size else { continue }
            var peer = UnsafeRawPointer(address).load(as:sockaddr_in6.self)
            let local = withUnsafeBytes(of:peer.sin6_addr) { $0[0] == 0xfe && ($0[1] & 0xc0) == 0x80 }
            guard local else { continue }
            peer.sin6_port = UInt16(9).bigEndian
            withUnsafeMutableBytes(of:&peer.sin6_addr) { bytes in
                for index in 8..<16 { bytes[index] = UInt8.random(in:0...255) }
            }
            let descriptor = Darwin.socket(AF_INET6,SOCK_DGRAM,0)
            guard descriptor >= 0 else { return false }
            defer { Darwin.close(descriptor) }
            withUnsafePointer(to:&peer) { pointer in
                pointer.withMemoryRebound(to:sockaddr.self,capacity:1) { destination in
                    _ = Darwin.connect(descriptor,destination,socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            return true
        }
        return false
    }
    #endif
}

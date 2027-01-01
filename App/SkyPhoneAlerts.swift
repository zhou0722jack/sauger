import UIKit
import UserNotifications

@MainActor final class SkyPhoneAlerts: NSObject, UNUserNotificationCenterDelegate {
    static let shared = SkyPhoneAlerts()
    private let center = UNUserNotificationCenter.current()
    private let prefix = "Sauger.SkyPhone."
    private var generation = UUID()
    private var current: String?

    func install() {
        center.delegate = self
        // An interrupted process has no active authorization to restore.
        center.getDeliveredNotifications { notifications in
            let ids = notifications.map(\.request.identifier).filter { $0.hasPrefix("Sauger.SkyPhone.") }
            Task { @MainActor in self.center.removeDeliveredNotifications(withIdentifiers:ids.filter { $0 != self.current }) }
        }
    }

    func authorize() async -> Bool {
        do { return try await center.requestAuthorization(options:[.alert,.sound]) }
        catch { return false }
    }

    func permissionStillActive() async -> Bool {
        let settings = await center.notificationSettings()
        return settings.authorizationStatus == .authorized && settings.alertSetting == .enabled
    }

    func clear() {
        generation = UUID()
        guard let current else { return }
        center.removePendingNotificationRequests(withIdentifiers:[current])
        center.removeDeliveredNotifications(withIdentifiers:[current])
        self.current = nil
    }

    func show(_ note: SkyNote, route: SkyReplyRoute, preview: String?, enabled: Bool) {
        clear()
        let privacy = SkyNoticeSettings.shared
        let revision = privacy.revision
        guard enabled, privacy.banners, UIApplication.shared.applicationState == .background,
              SkyPresentation.shared.active?.permitsNotice(route) == true, let url = route.url else { return }
        let token = generation
        let identifier = prefix + token.uuidString
        current = identifier
        Task {
            let settings = await center.notificationSettings()
            guard generation == token, privacy.revision == revision,
                  SkyPresentation.shared.active?.permitsNotice(route) == true,
                  note.banner(background:UIApplication.shared.applicationState == .background,enabled:privacy.banners,
                              authorized:settings.authorizationStatus == .authorized && settings.alertSetting == .enabled)
            else { return }
            let content = UNMutableNotificationContent()
            content.title = "手机助手 · " + note.title
            let body = privacy.previews ? preview : nil
            content.body = body ?? "打开 Sauger 查看"
            content.userInfo = ["route":url.absoluteString]
            content.sound = .default
            do { try await center.add(UNNotificationRequest(identifier:identifier,content:content,trigger:nil)) }
            catch { return }
            if generation != token || privacy.revision != revision || !privacy.banners ||
                SkyPresentation.shared.active?.permitsNotice(route) != true ||
                (body != nil && !privacy.previews) {
                center.removePendingNotificationRequests(withIdentifiers:[identifier])
                center.removeDeliveredNotifications(withIdentifiers:[identifier])
            }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                             withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = response.notification.request.identifier
        let value = response.notification.request.content.userInfo["route"] as? String
        let opened = response.actionIdentifier == UNNotificationDefaultActionIdentifier
        Task { @MainActor in
            defer { completionHandler() }
            guard opened, self.current == id, let value, let url = URL(string:value) else { return }
            SkyPresentation.shared.active?.openReply(url)
        }
    }
}

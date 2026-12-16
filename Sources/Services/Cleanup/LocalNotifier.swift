import Foundation
import UserNotifications

protocol AlertNotifying: Sendable {
    func notify(_ alerts: [MonitorAlert]) async
}

final class LocalNotifier: AlertNotifying {
    private let cooldown = AlertCooldownTracker()

    /// Avoids touching UNUserNotificationCenter in unit test hostless or non-bundled contexts.
    private static var canUseUserNotifications: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    /// Requests notification authorization only when the user explicitly opts in from Settings.
    static func requestAuthorizationIfNeeded() async {
        guard canUseUserNotifications else { return }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }
    }

    func notify(_ alerts: [MonitorAlert]) async {
        guard Self.canUseUserNotifications else { return }
        let deliverable = cooldown.filterNotifiable(alerts)
        guard !deliverable.isEmpty else { return }

        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
            return
        }

        for alert in deliverable {
            let content = UNMutableNotificationContent()
            content.title = alert.title
            content.body = alert.message
            content.sound = .default

            let request = UNNotificationRequest(
                identifier: "com.local.sukima.alert.\(alert.kind.rawValue)",
                content: content,
                trigger: nil
            )
            try? await center.add(request)
        }
    }
}

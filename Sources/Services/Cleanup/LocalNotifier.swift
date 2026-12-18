import Foundation
import UserNotifications

protocol AlertNotifying: Sendable {
    func notify(_ alerts: [MonitorAlert]) async
}

final class LocalNotifier: NSObject, AlertNotifying, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let alertIdentifierPrefix = "io.github.2dachs.fukuro.alert."

    private let lock = NSLock()
    private var onNotificationClickedHandler: (@MainActor @Sendable () -> Void)?

    /// Avoids touching UNUserNotificationCenter in unit test hostless or non-bundled contexts.
    private static var canUseUserNotifications: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    override init() {
        super.init()
        if Self.canUseUserNotifications {
            UNUserNotificationCenter.current().delegate = self
        }
    }

    func setOnNotificationClicked(_ handler: @escaping @MainActor @Sendable () -> Void) {
        lock.withLock {
            onNotificationClickedHandler = handler
        }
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
        guard Self.canUseUserNotifications, !alerts.isEmpty else { return }

        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
            return
        }

        for alert in alerts {
            let content = UNMutableNotificationContent()
            content.title = alert.title
            content.body = alert.message
            content.sound = .default

            let request = UNNotificationRequest(
                identifier: "\(Self.alertIdentifierPrefix)\(alert.kind.rawValue)",
                content: content,
                trigger: nil
            )
            try? await center.add(request)
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let handler = lock.withLock { onNotificationClickedHandler }
        if let handler {
            Task { @MainActor in
                handler()
            }
        }
        completionHandler()
    }
}

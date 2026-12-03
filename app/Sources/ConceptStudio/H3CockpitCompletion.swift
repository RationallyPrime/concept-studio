import AppKit
import Foundation
import UserNotifications

@MainActor
enum H3CockpitCompletion {
    private static let presentation = Presentation()

    static func prepareNotifications(enabled: Bool) async {
        guard enabled, Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = presentation
        guard await center.notificationSettings().authorizationStatus == .notDetermined else { return }
        _ = try? await center.requestAuthorization(options: [.alert])
    }

    static func announce(notifications: Bool, sound: Bool) async {
        if sound, NSSound(named: "Glass")?.play() != true { NSSound.beep() }
        guard notifications, Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = presentation
        let authorization = await center.notificationSettings().authorizationStatus
        guard authorization == .authorized || authorization == .provisional else { return }
        let content = UNMutableNotificationContent()
        content.title = "Cockpit finished"
        content.body = "Your result is ready in ConceptStudio."
        let identifier = "cockpit-" + UUID().uuidString
        try? await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }

    private final class Presentation: NSObject, UNUserNotificationCenterDelegate {
        func userNotificationCenter(
            _: UNUserNotificationCenter, willPresent notification: UNNotification
        ) async -> UNNotificationPresentationOptions {
            notification.request.identifier.hasPrefix("cockpit-") ? [.banner, .list] : []
        }
    }
}

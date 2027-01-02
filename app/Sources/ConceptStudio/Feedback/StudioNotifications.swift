import AppKit
import SwiftUI
import UserNotifications

@MainActor
protocol NotificationDelivery: AnyObject {
    /// Called with the id of the notification the person clicked.
    var clicked: (String) -> Void { get set }
    /// Asks macOS once; later calls answer from what was said.
    func askPermission() async
    func isRefused() async -> Bool
    func deliver(id: String, title: String, body: String)
}

/// Says when long work finishes or needs the person, only while Studio isn't in front.
@MainActor @Observable
final class StudioNotifications {
    static let shared = StudioNotifications(delivery: SystemNotificationDelivery.installed())
    static let enabledKey = "ConceptStudio.notifications"

    var enabled: Bool {
        didSet { preferences.set(enabled, forKey: Self.enabledKey) }
    }

    @ObservationIgnored private let preferences: UserDefaults
    @ObservationIgnored private let delivery: (any NotificationDelivery)?
    @ObservationIgnored private let isFront: () -> Bool
    @ObservationIgnored private var targets: [String: NotificationTarget] = [:]
    @ObservationIgnored private var asked = false
    @ObservationIgnored private var watcher: WorkWatcher?

    init(
        delivery: (any NotificationDelivery)?, preferences: UserDefaults = .standard,
        isFront: @escaping () -> Bool = { NSApp?.isActive == true }
    ) {
        self.delivery = delivery
        self.preferences = preferences
        self.isFront = isFront
        enabled = preferences.object(forKey: Self.enabledKey) as? Bool ?? true
    }

    /// Long work has started: the first moment a notification is worth asking about.
    func workStarted() {
        guard enabled, !asked, let delivery else { return }
        asked = true
        Task { await delivery.askPermission() }
    }

    func post(_ event: WorkEvent) {
        guard enabled, !isFront(), let delivery else { return }
        let id = UUID().uuidString
        targets[id] = event.target
        delivery.deliver(id: id, title: event.title, body: event.body)
    }

    /// For a request that may come before any long work has asked macOS for permission.
    func postAskingFirst(_ event: WorkEvent) {
        guard enabled, !isFront(), let delivery else { return }
        asked = true
        Task {
            await delivery.askPermission()
            post(event)
        }
    }

    func target(of id: String) -> NotificationTarget? {
        targets[id]
    }

    func isRefused() async -> Bool {
        await delivery?.isRefused() == true
    }

    /// `showWindow` brings the Studio window forward, reopening it if it was closed. The app's delegate hands it
    /// over, because `NSApp.delegate` is SwiftUI's own object.
    func watch(_ session: StudioSession, showWindow: @escaping () -> Void) {
        guard watcher == nil else { return }
        delivery?.clicked = { [weak self, weak session] id in
            guard let self, let session else { return }
            showWindow()
            target(of: id).map(session.open)
        }
        StudioNavigator.shared.session = session
        StudioNavigator.shared.showCompute = { [weak session] in
            session?.workspace = .compute
            showWindow()
        }
        watcher = WorkWatcher(session: session, notifications: self)
    }
}

@MainActor
private final class SystemNotificationDelivery: NSObject, NotificationDelivery, UNUserNotificationCenterDelegate {
    var clicked: (String) -> Void = { _ in }

    /// macOS only serves a real app bundle; asking from a test runner or a bare build crashes.
    static func installed() -> SystemNotificationDelivery? {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        let delivery = SystemNotificationDelivery()
        UNUserNotificationCenter.current().delegate = delivery
        return delivery
    }

    func askPermission() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    func isRefused() async -> Bool {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied
    }

    func deliver(id: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let id = response.notification.request.identifier
        await MainActor.run { clicked(id) }
    }
}

struct NotificationSettingsSection: View {
    @Bindable private var notifications = StudioNotifications.shared
    @Environment(\.openURL) private var openURL
    @State private var refused = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Notifications").font(.headline)
            Toggle("Tell me when long work finishes or needs me", isOn: $notifications.enabled)
            Text("Only while Studio isn’t in front. A notification never names a film, project or file.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if notifications.enabled, refused {
                Text("macOS is not letting Studio show notifications.").font(.callout)
                Button("Open Notification Settings") {
                    URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")
                        .map { openURL($0) }
                }
            }
        }
        .task(id: notifications.enabled) { refused = await notifications.isRefused() }
    }
}

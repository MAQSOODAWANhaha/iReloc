import Foundation
import UserNotifications

@MainActor
protocol LocationLossNotifying: AnyObject {
    func requestPermission()
    func deliver(title: String, body: String)
    func clear()
}

@MainActor
final class SystemLocationLossNotifier: LocationLossNotifying {
    private static let identifier = "com.ireloc.location-loss"

    // The system asks only once. Later calls return the earlier answer.
    func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func deliver(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: Self.identifier, content: content, trigger: nil),
            withCompletionHandler: nil
        )
    }

    func clear() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.identifier])
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.identifier])
    }
}

/// Tells the user once when a confirmed target is lost while the app is in the background.
/// A loss that was visible in the foreground needs no notification later.
@MainActor
final class LocationLossAlert {
    static let cooldown: TimeInterval = 300

    private let notifier: LocationLossNotifying
    private let now: () -> TimeInterval
    private var askedForPermission = false
    private var isHandled = false
    private var isShown = false
    private var lastDelivery: TimeInterval?

    init(notifier: LocationLossNotifying, now: @escaping () -> TimeInterval = { LocationDiagnosticClock.now }) {
        self.notifier = notifier
        self.now = now
    }

    /// Ask once the feature has something to protect, and only while the prompt can be seen.
    func requestPermissionIfNeeded() {
        guard !askedForPermission else { return }
        askedForPermission = true
        notifier.requestPermission()
    }

    /// Returns true when a notification was handed to the system.
    func locationLost(inForeground: Bool, title: String, body: String) -> Bool {
        guard !isHandled else { return false }
        if !inForeground {
            // Repeated losses wait here. The next reading checks again after the pause.
            if let lastDelivery, now() - lastDelivery < Self.cooldown { return false }
            lastDelivery = now()
            isShown = true
            notifier.deliver(title: title, body: body)
        }
        isHandled = true
        return !inForeground
    }

    /// The target is confirmed again, or the session ended.
    func resolve() {
        isHandled = false
        dismiss()
    }

    func dismiss() {
        guard isShown else { return }
        isShown = false
        notifier.clear()
    }
}

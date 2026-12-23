import Foundation
import UserNotifications

enum LocationNotificationOutcome: String, Sendable {
    case foreground, cooldown, scheduled, failed
    case permissionDenied = "permission_denied"
}

@MainActor
protocol LocationLossNotifying: AnyObject {
    func requestPermission()
    func deliver(id: String, title: String, body: String) async -> LocationNotificationOutcome
    func clear(id: String)
}

@MainActor
final class SystemLocationLossNotifier: LocationLossNotifying {
    // The system asks only once. Later calls return the earlier answer.
    func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func deliver(id: String, title: String, body: String) async -> LocationNotificationOutcome {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard !Task.isCancelled else { return .failed }
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral: break
        case .denied: return .permissionDenied
        case .notDetermined: return .failed
        @unknown default: return .failed
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        do {
            try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
            return .scheduled
        } catch {
            return .failed
        }
    }

    func clear(id: String) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id])
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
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
    private var reportedCooldown = false
    private var pendingID: String?
    private var shownID: String?
    private var lastDelivery: TimeInterval?
    private(set) var deliveryTask: Task<Void, Never>?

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

    deinit { deliveryTask?.cancel() }

    /// Skip constructing a diagnostic snapshot when this loss already has its outcome.
    func shouldReportLoss(inForeground: Bool, at eventTime: TimeInterval) -> Bool {
        !isHandled && (inForeground || !reportedCooldown || !isCoolingDown(at: eventTime))
    }

    func locationLost(inForeground: Bool, title: String, body: String, at eventTime: TimeInterval? = nil,
                      onOutcome: @escaping (LocationNotificationOutcome) -> Void) {
        let time = eventTime ?? now()
        guard shouldReportLoss(inForeground: inForeground, at: time) else { return }
        if inForeground {
            isHandled = true
            onOutcome(.foreground)
            return
        }
        if isCoolingDown(at: time) {
            reportedCooldown = true
            onOutcome(.cooldown)
            return
        }
        isHandled = true
        let id = "com.ireloc.location-loss." + UUID().uuidString
        pendingID = id
        // A cancelled add can still succeed. Settle it before checking the next request's budget.
        let previous = deliveryTask
        deliveryTask = Task { @MainActor [weak self, notifier] in
            await previous?.value
            let outcome: LocationNotificationOutcome
            if Task.isCancelled {
                outcome = .foreground
            } else if let self, self.isCoolingDown(at: self.now()) {
                outcome = .cooldown
            } else {
                outcome = await notifier.deliver(id: id, title: title, body: body)
            }
            if outcome == .scheduled {
                if let self { self.lastDelivery = self.now() }
                if Task.isCancelled || self == nil { notifier.clear(id: id) }
                else { self?.shownID = id }
            }
            guard let self, self.pendingID == id else { return }
            self.deliveryTask = nil
            self.pendingID = nil
            if outcome == .cooldown {
                self.isHandled = false
                self.reportedCooldown = true
            }
            onOutcome(Task.isCancelled && outcome == .failed ? .foreground : outcome)
        }
    }

    private func isCoolingDown(at instant: TimeInterval) -> Bool {
        lastDelivery.map { instant - $0 < Self.cooldown } ?? false
    }

    /// The target is confirmed again, or the session ended.
    func resolve() {
        isHandled = false
        reportedCooldown = false
        pendingID = nil
        dismiss()
    }

    func dismiss() {
        deliveryTask?.cancel()
        guard let shownID else { return }
        self.shownID = nil
        notifier.clear(id: shownID)
    }
}

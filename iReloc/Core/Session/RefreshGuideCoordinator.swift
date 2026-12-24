import Foundation

/// The system display owns AVKit objects. Its coordinator owns the presentation lifetime,
/// including every task that only makes sense while the guide is in progress.
@MainActor
protocol RefreshGuideDisplay: AnyObject {
    var isActive: Bool { get }
    var language: AppLanguage { get set }
    var onClose: ((RefreshGuideCoordinator.CloseReason) -> Void)? { get set }
    func start(countdownSeconds: Int, isDistant: Bool) -> Bool
    func update(step: Int, headline: String, subtitle: String, countdown: Int?)
    func finish(succeeded: Bool, message: String, headline: String?)
    func teardown()
}

@MainActor
final class RefreshGuideCoordinator {
    enum CloseReason { case stopped, failedToStart }
    enum Work { case countdown, stopDebounce, recovery }

    // PiP and its audio session are shared by all scenes in the process.
    private static weak var owner: RefreshGuideCoordinator?
    private let display: RefreshGuideDisplay
    private var dismissTask: Task<Void, Never>?
    private var presentationID: UUID?
    private var work: [Work: Task<Void, Never>] = [:]
    /// Location Services was seen off during the current guide.
    var sawServicesDisabled = false
    private(set) var retryCount = 0
    var onGuideClosed: ((CloseReason) -> Void)?

    init(display: RefreshGuideDisplay) {
        self.display = display
    }

    var language: AppLanguage {
        get { display.language }
        set { display.language = newValue }
    }

    func startLocationRefreshGuide(id: UUID, countdownSeconds: Int, isDistant: Bool) {
        guard Self.owner == nil || Self.owner === self else {
            onGuideClosed?(.failedToStart)
            return
        }
        teardown()
        Self.owner = self
        presentationID = id
        display.onClose = { [weak self] reason in
            guard let self, self.presentationID == id else { return }
            self.close(reason)
        }
        if !display.start(countdownSeconds: countdownSeconds, isDistant: isDistant) {
            close(.failedToStart)
        }
    }

    // MARK: - Work scoped to a guide in progress

    /// Replaces earlier work of the same kind. Finishing, closing or replacing the guide cancels it.
    func run(_ kind: Work, _ operation: @escaping @MainActor () async -> Void) {
        guard presentationID != nil, dismissTask == nil else { return }
        work[kind]?.cancel()
        work[kind] = Task { @MainActor in await operation() }
    }

    /// Stays true after the work returns, so repeated system callbacks cannot start it twice.
    func hasStarted(_ kind: Work) -> Bool { work[kind] != nil }

    func cancel(_ kind: Work) {
        work.removeValue(forKey: kind)?.cancel()
    }

    /// Lets work that is ending allow a successor without cancelling itself.
    func release(_ kind: Work) {
        work[kind] = nil
    }

    func startCountdown(from seconds: Int, startedAt: TimeInterval = LocationDiagnosticClock.now,
                        headline: String, subtitle: String, completed: @escaping @MainActor () -> Void) {
        let deadline = startedAt + TimeInterval(seconds)
        run(.countdown) { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let remaining = Int(ceil(deadline - LocationDiagnosticClock.now))
                if remaining <= 0 {
                    completed()
                    return
                }
                self.updateLocationRefresh(step: 2, headline: headline, subtitle: subtitle, countdown: remaining)
                let nextTick = deadline - TimeInterval(remaining - 1)
                guard await LocationEventTime.wait(until: nextTick) != nil else { return }
            }
        }
    }

    /// Ask for another off/on cycle within the same guide.
    func beginRetry() {
        cancel(.recovery)
        retryCount += 1
        sawServicesDisabled = false
    }

    private func endWork() {
        work.values.forEach { $0.cancel() }
        work.removeAll()
        sawServicesDisabled = false
        retryCount = 0
    }

    func updateLocationRefresh(step: Int, headline: String, subtitle: String, countdown: Int? = nil) {
        guard presentationID != nil, dismissTask == nil else { return }
        display.update(step: step, headline: headline, subtitle: subtitle, countdown: countdown)
    }

    func finishLocationRefresh(succeeded: Bool, message: String, headline: String? = nil) {
        guard let presentationID, dismissTask == nil else { return }
        guard display.isActive else {
            teardown()
            return
        }
        endWork()
        display.finish(succeeded: succeeded, message: message, headline: headline)
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: succeeded ? 3_500_000_000 : 2_500_000_000)
            guard !Task.isCancelled, self?.presentationID == presentationID else { return }
            self?.teardown()
        }
    }

    // PiP can stay unavailable without sending either start or failure callbacks.
    func closeIfInactive(reason: CloseReason) {
        guard !display.isActive else { return }
        close(reason)
    }

    func close(_ reason: CloseReason = .stopped) {
        guard presentationID != nil else { return }
        let notify = dismissTask == nil
        teardown()
        if notify { onGuideClosed?(reason) }
    }

    func teardown() {
        guard Self.owner === self else { return }
        presentationID = nil
        endWork()
        dismissTask?.cancel()
        dismissTask = nil
        display.onClose = nil
        display.teardown()
        Self.owner = nil
    }
}

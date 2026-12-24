import Foundation

/// Everything learned about the current target since its observation window began:
/// the confirmation state, the evidence behind it and the moment that evidence expires.
/// Resets go through one method, so no part can survive from an earlier target.
@MainActor
final class LocationConfirmationTracker {
    enum Reset {
        /// `subscribedInterval` is the cadence the system already asked for, if any.
        case restart(expectedInterval: TimeInterval?, fixed: Bool, subscribedInterval: TimeInterval?)
        case interrupted(LocationConfirmationFilter.InterruptionKind)
        case targetChanged
    }

    private(set) var filter = LocationConfirmationFilter()
    /// Fixed targets keep the range measured at the start, before accessory fixes replace it.
    private(set) var lockedRange: LocationTargetRange?
    private(set) var trend = LocationVerticalTrend()
    private var window = LocationObservationWindow()
    private var review = LocationRefreshReview()
    private var expiryTask: Task<Void, Never>?
    private var expiryDeadline: TimeInterval = 0

    var onEvidenceExpired: ((LocationEventTime) -> Void)?

    var state: LocationConfirmationFilter.State { filter.state }
    var isConfirmed: Bool { filter.state == .confirmed }

    deinit { expiryTask?.cancel() }

    // MARK: - Windows

    func lockRange(_ range: LocationTargetRange?) {
        lockedRange = range
    }

    func reset(_ reset: Reset, now: Date) {
        cancelExpiry()
        if case .interrupted(.softReconnect) = reset {
            review.subscriptionChanged()
        } else {
            clearReview()
        }
        window = LocationObservationWindow(start: now)
        trend = LocationVerticalTrend()
        switch reset {
        case .targetChanged:
            filter.interrupt(kind: .targetChanged)
        case .interrupted(let kind):
            filter.interrupt(kind: kind)
        case .restart(let expectedInterval, let fixed, let subscribedInterval):
            filter = LocationConfirmationFilter(
                expectedInterval: expectedInterval ?? filter.configuredInterval, fixed: fixed
            )
            if expectedInterval == nil, let subscribedInterval {
                filter.setSubscriptionInterval(subscribedInterval)
            }
        }
        if let lockedRange { filter.setTargetRange(lockedRange) }
    }

    /// A new subscription starts its own evidence, but keeps the confirmation state.
    func subscriptionGained(at event: LocationEventTime) {
        cancelExpiry()
        window = LocationObservationWindow(start: event.wall)
        trend = LocationVerticalTrend()
        filter.noteCadenceBreak()
        review.subscriptionChanged()
    }

    func noteCadenceBreak() {
        filter.noteCadenceBreak()
    }

    /// Returns true when the system asked for a different cadence, so earlier deadlines are void.
    func setSubscriptionInterval(_ minimum: TimeInterval) -> Bool {
        let previous = filter.expectedInterval
        filter.setSubscriptionInterval(minimum)
        guard filter.expectedInterval != previous else { return false }
        cancelExpiry()
        return true
    }

    // MARK: - Evidence

    func clockMovedBack(at now: Date) -> Bool {
        window.clockMovedBack(at: now)
    }

    func restartWindow(at now: Date) {
        window = LocationObservationWindow(start: now)
    }

    func gapBeforeWindow(_ timestamp: Date) -> TimeInterval? {
        window.gapBeforeStart(timestamp)
    }

    func admit(
        _ timestamp: Date, now: Date, authorized: Bool, reducedAccuracy: Bool
    ) -> LocationObservationWindow.Rejection? {
        window.ingest(timestamp: timestamp, now: now, authorized: authorized, reducedAccuracy: reducedAccuracy)
    }

    func observeTrend(_ telemetry: LiveLocationTelemetry, fixed: Bool, receivedAt: TimeInterval) {
        trend.observe(
            telemetry,
            fixed: fixed,
            silenceLimit: fixed ? filter.candidatePairingWindow : filter.silenceLimit,
            receivedAt: receivedAt
        )
    }

    func evaluate(_ sample: LocationFixAssessment, measuredAt timestamp: Date,
                  at event: LocationEventTime, sustainedDeviation: Bool) {
        filter.evaluate(sample, measuredAt: timestamp, at: event, sustainedDeviation: sustainedDeviation)
    }

    func checkFreshness(at event: LocationEventTime) -> TimeInterval? {
        filter.checkFreshness(at: event)
    }

    // MARK: - Deferred review

    var isObservingSubscription: Bool { review.observingSubscription }

    func requestReview(_ reason: String) {
        review.request(reason)
    }

    func takeReview(_ decision: ConfirmationDecision, promptVisible: Bool, observingQuality: Bool) -> String? {
        review.takeIfReady(decision, promptVisible: promptVisible, observingQuality: observingQuality)
    }

    func clearReview() {
        review = LocationRefreshReview()
    }

    // MARK: - Expiry

    /// A confirmed fix can expire even if link ACKs continue. One task sleeps until
    /// the earliest deadline. An earlier one already pending is kept.
    func scheduleExpiry(health: TimeInterval?, evidence: TimeInterval?,
                        decision: ConfirmationDecision?, at event: LocationEventTime) {
        var remaining = [health]
        if !isConfirmed {
            remaining += [evidence, decision?.dwellRemainingSeconds, decision?.candidateRemainingSeconds]
        }
        guard let delay = remaining.compactMap({ $0 }).min() else { return }
        let deadline = event.monotonic + delay
        if expiryTask != nil, expiryDeadline <= deadline { return }
        expiryTask?.cancel()
        expiryDeadline = deadline
        expiryTask = Task { @MainActor [weak self] in
            guard let wake = await LocationEventTime.wait(until: deadline),
                  !Task.isCancelled, let self, self.expiryDeadline == deadline else { return }
            self.expiryTask = nil
            self.onEvidenceExpired?(wake)
        }
    }

    func cancelExpiry() {
        expiryTask?.cancel()
        expiryTask = nil
    }
}

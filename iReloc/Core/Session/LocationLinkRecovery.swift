import Foundation

/// A departure outlives the observation windows opened by a soft reconnect.
struct LocationLossRecovery: Equatable, Sendable {
    enum Phase: Sendable { case reviewing, reconnecting, verifying, failed }
    enum Trigger: String, Sendable { case automatic, manual }
    enum Outcome: String, Sendable { case confirmed, timeout, cancelled }

    let startedAt: TimeInterval
    var deadline: TimeInterval
    var phase: Phase = .reviewing
    var trigger: Trigger?
    var attemptStartedAt: TimeInterval?
    var usedCandidateGrace = false

    var retryBlockedReason: String? {
        switch phase {
        case .reviewing: return nil
        case .reconnecting, .verifying: return "recovery_in_progress"
        case .failed: return "recovery_exhausted"
        }
    }

    func fields(at now: TimeInterval) -> [String: Any] {
        func seconds(_ value: TimeInterval) -> Double { (max(0, value) * 1000).rounded() / 1000 }
        var fields: [String: Any] = [
            "since_loss_s": seconds(now - startedAt),
            "recovery_attempt": trigger == nil ? 0 : 1,
            "recovery_remaining_s": phase == .failed ? 0 : seconds(deadline - now)
        ]
        if let trigger, let attemptStartedAt {
            fields["recovery_trigger"] = trigger.rawValue
            let end = phase == .failed ? deadline : now
            fields["recovery_elapsed_s"] = seconds(end - attemptStartedAt)
        }
        return fields
    }
}

/// Brings back a missing location request or a missing lock while a session runs.
/// It owns the three timers, the reconnect state and the retry limits. The session's owner
/// describes the current situation and carries out each step.
@MainActor
final class LocationLinkRecovery {
    struct Status {
        var isRunning = false
        var isSubscribed = false
        var isConfirmed = false
        var isGuideActive = false
        var isPreciseLocationUnavailable = false
        /// Matching fixes still arrive although the system withdrew its request.
        var isStillMatching = false
        /// Readings with a working link exclude the target that was confirmed before.
        var hasLeftTarget = false
    }

    enum Step: Equatable {
        case wakeSubscription(attempt: Int)
        case reconnect
        case resumeAfterStop
        case boostLock
        case retryLock
        case reconnectLock
        case review(reason: String)
    }

    typealias Sleep = @Sendable (TimeInterval) async -> Void

    static let reconnectCooldown: TimeInterval = 90
    static let manualRetryCooldown: TimeInterval = 4
    static let driftNudgeInterval: TimeInterval = 120
    static let driftNudgeLimit = 3

    var status: () -> Status = { Status() }
    var onStep: ((Step) -> Void)?

    private(set) var isReconnecting = false
    /// The lock watch makes the first recovery attempt, so periodic checks leave it alone.
    var isWatchingLock: Bool { lockTask != nil }

    private let confirmation: LocationConfirmationTracker
    private let sleep: Sleep
    private let uptime: () -> TimeInterval
    private var subscriptionTask: Task<Void, Never>?
    private var stopTask: Task<Void, Never>?
    private var lockTask: Task<Void, Never>?
    private var lastReconnectAt: TimeInterval?
    private var lastManualRetryAt: TimeInterval?
    private var reconnectedForLoss = false
    private var driftNudges = 0
    private var lastDriftNudgeAt: TimeInterval?

    init(
        confirmation: LocationConfirmationTracker,
        uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sleep: @escaping Sleep = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }
    ) {
        self.confirmation = confirmation
        self.uptime = uptime
        self.sleep = sleep
    }

    deinit {
        subscriptionTask?.cancel()
        stopTask?.cancel()
        lockTask?.cancel()
    }

    // MARK: - Link state

    /// A session starts or ends. Nothing carries over, including the retry limits.
    func reset() {
        cancel()
        isReconnecting = false
        lastReconnectAt = nil
        lastManualRetryAt = nil
        renewAttempts()
    }

    private func renewAttempts() {
        reconnectedForLoss = false
        driftNudges = 0
        lastDriftNudgeAt = nil
    }

    func cancel() {
        cancelSubscriptionWait()
        cancelLockWatch()
    }

    func cancelSubscriptionWait() {
        subscriptionTask?.cancel()
        subscriptionTask = nil
        stopTask?.cancel()
        stopTask = nil
    }

    func cancelLockWatch() {
        lockTask?.cancel()
        lockTask = nil
    }

    func linkDropped() {
        cancelSubscriptionWait()
        isReconnecting = true
    }

    /// The user asked for a new link while a subscription exists.
    func reconnectRequested() {
        isReconnecting = true
    }

    func linkRestored() {
        cancelSubscriptionWait()
        isReconnecting = false
    }

    // MARK: - Retry limits

    var canReconnect: Bool {
        lastReconnectAt.map { uptime() - $0 >= Self.reconnectCooldown } ?? true
    }

    var isManualRetryCoolingDown: Bool {
        lastManualRetryAt.map { uptime() - $0 < Self.manualRetryCooldown } ?? false
    }

    /// A manual retry also delays the next automatic reconnect.
    func noteManualRetry() {
        let now = uptime()
        lastManualRetryAt = now
        lastReconnectAt = now
    }

    /// A new target may reconnect at once.
    func allowReconnect() {
        lastReconnectAt = nil
        renewAttempts()
    }

    /// The target was confirmed again after a loss, so a later loss gets its own attempts.
    func lockConfirmed() {
        cancelLockWatch()
        renewAttempts()
    }

    /// Returns the attempt number when the matching fix may be refreshed without risking the lock.
    func takeDriftNudge() -> Int? {
        let now = uptime()
        guard driftNudges < Self.driftNudgeLimit,
              lastDriftNudgeAt.map({ now - $0 >= Self.driftNudgeInterval }) ?? true else { return nil }
        driftNudges += 1
        lastDriftNudgeAt = now
        return driftNudges
    }

    // MARK: - Waiting for a subscription

    /// Escalates if `locationd` doesn't dispatch 0xFFFA promptly: two accuracy-tier nudges that keep
    /// the active consumer, one hard pulse, then a cooldown-guarded iAP2 reconnect to clear stale
    /// `iap2d` state. A reconnect that isn't allowed yet asks for a review instead.
    func waitForSubscription() {
        cancelSubscriptionWait()
        subscriptionTask = Task { @MainActor [weak self] in
            for attempt in 1...3 {
                guard let status = await self?.missingSubscription(after: attempt == 1 ? 1.5 : 2) else { return }
                // Preserve the listener while the system is still delivering matching fixes.
                if attempt == 3 && status.isStillMatching { continue }
                self?.onStep?(.wakeSubscription(attempt: attempt))
            }
            guard let status = await self?.missingSubscription(after: 2.5), let self else { return }
            if self.canReconnect && !status.isStillMatching {
                self.lastReconnectAt = self.uptime()
                self.isReconnecting = true
                self.onStep?(.reconnect)
            } else {
                self.isReconnecting = false
                self.onStep?(.review(reason: "subscription_timeout"))
            }
        }
    }

    /// Returns nil when the wait ended or no longer applies.
    private func missingSubscription(after delay: TimeInterval) async -> Status? {
        guard let status = await runningStatus(after: delay),
              !status.isSubscribed, !status.isPreciseLocationUnavailable else { return nil }
        return status
    }

    /// Debounces an unexpected 0xFFFC during a long background session, then wakes 0xFFFA
    /// without dropping the background location assertion.
    func recoverFromUnexpectedStop() {
        stopTask?.cancel()
        stopTask = Task { @MainActor [weak self] in
            guard let status = await self?.runningStatus(after: 2),
                  !status.isGuideActive, !status.isSubscribed, let self else { return }
            self.stopTask = nil
            self.onStep?(.resumeAfterStop)
        }
    }

    // MARK: - Waiting for a lock

    func watchLock() {
        guard lockTask == nil else { return }
        lockTask = Task { @MainActor [weak self] in
            // Boost the valid NMEA stream first. Void NMEA (quality=0) or a torn-down 0xFFFA endpoint
            // drops external GPS authority and lets CLNMEAScreener lock onto real Wi-Fi/Cell fixes.
            guard let early = await self?.runningStatus(after: 2) else { return }
            if !early.isConfirmed { self?.onStep?(.boostLock) }
            guard let later = await self?.runningStatus(after: 3) else { return }
            if !later.isConfirmed { self?.onStep?(.retryLock) }

            await self?.waitForConfirmation(elapsed: 5)
            guard !Task.isCancelled, let self else { return }
            let status = self.status()
            guard status.isRunning else { return }
            self.lockTask = nil
            if !status.isConfirmed {
                // The device already left the target, so a new link has no lock to lose.
                if status.hasLeftTarget && status.isSubscribed && !status.isGuideActive
                    && !status.isPreciseLocationUnavailable && !self.reconnectedForLoss && self.canReconnect {
                    self.reconnectedForLoss = true
                    self.lastReconnectAt = self.uptime()
                    self.isReconnecting = true
                    self.onStep?(.reconnectLock)
                    return
                }
                let isRecovering = self.confirmation.state == .recovering
                self.onStep?(.review(reason: isRecovering ? "recovery_timeout" : "confirmation_timeout"))
            }
        }
    }

    /// Wait once for a second good fix if the first one arrived near the deadline.
    /// Further callbacks cannot keep moving a pending refresh into the future.
    func waitForConfirmation(elapsed: TimeInterval, minimumWait: TimeInterval = 0) async {
        let remaining = max(minimumWait, confirmation.filter.confirmationTimeout - elapsed)
        guard let status = await runningStatus(after: remaining), !status.isConfirmed else { return }
        // PiP can start before the first subscription announces a slower cadence.
        // Adjust the original deadline once without restarting the recovery cycle.
        let adjustment = confirmation.filter.confirmationTimeout - elapsed - remaining
        if adjustment > 0 {
            guard let status = await runningStatus(after: adjustment), !status.isConfirmed else { return }
        }
        let grace = confirmation.filter.candidateGraceRemaining()
        if grace > 0 { await sleep(grace) }
    }

    private func runningStatus(after delay: TimeInterval) async -> Status? {
        await sleep(delay)
        guard !Task.isCancelled else { return nil }
        let status = status()
        return status.isRunning ? status : nil
    }
}

import Foundation

/// A departure outlives the observation windows opened by a soft reconnect.
struct LocationLossRecovery: Equatable, Sendable {
    enum Phase: Sendable { case reviewing, reconnecting, verifying, failed }
    enum Trigger: String, Sendable { case automatic, manual }
    enum Outcome: String, Sendable { case confirmed, timeout, cancelled }
    enum FailureReason: String, Sendable, CaseIterable {
        case subscriptionTimeout = "subscription_timeout"
        case awaitingAck = "awaiting_ack"
        case noUsableFix = "no_usable_fix"
        case unknownSource = "unknown_source"
        case nonAccessory = "non_accessory"
        case lowAccuracy = "low_accuracy"
        case outsideTarget = "outside_target"
        case incompleteConfirmation = "incomplete_confirmation"

        init(_ reason: LocationFixAssessment.Reason) {
            switch reason {
            case .noSubscription: self = .subscriptionTimeout
            case .staleFix: self = .noUsableFix
            case .awaitingAck: self = .awaitingAck
            case .unknownSource: self = .unknownSource
            case .nonAccessory: self = .nonAccessory
            case .lowAccuracy, .qualityDegraded: self = .lowAccuracy
            case .outsideTarget: self = .outsideTarget
            case .matched: self = .incompleteConfirmation
            }
        }
    }

    let startedAt: TimeInterval
    var deadline: TimeInterval
    var phase: Phase = .reviewing
    var trigger: Trigger?
    var attemptStartedAt: TimeInterval?
    var usedCandidateGrace = false
    /// Historical result at the cutoff. The map evaluates the live link and fix separately.
    var failureReason: FailureReason?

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

    typealias Sleep = @MainActor @Sendable (TimeInterval) async -> Void

    static let reconnectCooldown: TimeInterval = 90
    static let manualRetryCooldown: TimeInterval = 4
    static let driftNudgeInterval: TimeInterval = 120
    static let driftNudgeLimit = 3

    struct Settlement {
        let recovery: LocationLossRecovery
        let outcome: LocationLossRecovery.Outcome
        let accessoryCount: Int
        let nonAccessoryCount: Int

        func fields(at now: TimeInterval) -> [String: Any] {
            var fields = recovery.fields(at: now)
            fields["recovery_outcome"] = outcome.rawValue
            fields["recovery_accessory_fix_count"] = accessoryCount
            fields["recovery_non_accessory_fix_count"] = nonAccessoryCount
            fields["recovery_failure_reason"] = recovery.failureReason?.rawValue
            return fields
        }
    }

    /// All effects of a recovery decision have the time of the input that caused it.
    struct Update {
        let time: LocationEventTime
        var startedLoss = false
        var step: Step?
        var settlement: Settlement?
        var stallReport: LocationStallRecovery.Report?
    }

    var status: (LocationEventTime) -> Status = { _ in Status() }
    var onUpdate: ((Update) -> Void)?

    private(set) var isReconnecting = false
    private(set) var loss: LocationLossRecovery?
    private(set) var stall = LocationStallRecovery()
    var onStallReport: ((LocationStallRecovery.Report, LocationEventTime) -> Void)?
    private var accessoryCount = 0
    private var nonAccessoryCount = 0
    private var lastFailure: LocationLossRecovery.FailureReason = .noUsableFix
    private var pendingAckGeneration: LocationAcknowledgements.Generation?
    // A reconnect request can precede the transport's disconnect callback.
    // Authentication alone also doesn't establish a new location subscription.
    var acceptsLocationAcknowledgements: Bool { !isReconnecting && loss?.phase != .reconnecting }
    var isWatchingLock: Bool { lockTask != nil }
    var isWaitingForSubscription: Bool { subscriptionTask != nil }

    private let confirmation: LocationConfirmationTracker
    private let sleep: Sleep
    private let uptime: () -> TimeInterval
    private var subscriptionTask: Task<Void, Never>?
    private var stopTask: Task<Void, Never>?
    private var lockTask: Task<Void, Never>?
    private var lastReconnectAt: TimeInterval?
    private var lastManualRetryAt: TimeInterval?
    private(set) var driftNudges = 0
    private var lastDriftNudgeAt: TimeInterval?

    init(
        confirmation: LocationConfirmationTracker,
        uptime: @escaping () -> TimeInterval = { LocationDiagnosticClock.now },
        sleep: @escaping Sleep = { try? await Task.sleep(for: .seconds($0)) }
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

    private func eventTime() -> LocationEventTime {
        LocationEventTime(wall: Date(), monotonic: uptime())
    }

    // MARK: - Link state

    /// A session starts or ends. Nothing carries over, including the retry limits.
    func reset(at time: LocationEventTime? = nil) {
        cancel(at: time)
        isReconnecting = false
        lastReconnectAt = nil
        lastManualRetryAt = nil
        renewAttempts()
    }

    private func renewAttempts() {
        driftNudges = 0
        lastDriftNudgeAt = nil
    }

    func cancel(at time: LocationEventTime? = nil) {
        pauseForGuide()
        let event = time ?? eventTime()
        settleStall(at: event, cancelling: true)
        cancelLoss(at: event)
    }

    func pauseForGuide() {
        cancelSubscriptionWait()
        cancelLockWatch()
    }

    /// Only a real observation reset (such as a permission change) retires the old attempt.
    func resumeAfterGuide(at time: LocationEventTime? = nil) {
        let event = time ?? eventTime()
        if loss == nil {
            if status(event).hasLeftTarget { beginLoss(at: event) }
        } else if !checkLossDeadline(at: event) {
            watchLock(includeNudges: false, at: event)
        }
    }

    func cancelSubscriptionWait() {
        subscriptionTask?.cancel()
        subscriptionTask = nil
        cancelStopDebounce()
    }

    private func cancelStopDebounce() {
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

    enum ListenerActivation { case skip, activate, forceRestart }

    /// Activation also nudges a background listener. Preserve that wake for an
    /// actual resumption or reconnect, and ignore duplicate fixed-mode auth.
    func listenerActivation(fixed: Bool, listening: Bool, resuming: Bool = false) -> ListenerActivation {
        if stall.isRecovering { return .skip }
        if resuming || (isReconnecting && listening) { return .activate }
        return fixed && listening ? .skip : .forceRestart
    }

    func linkRestored() {
        cancelSubscriptionWait()
        isReconnecting = false
    }

    /// The first subscription after our attempt gets a full window. Repeated
    /// requests and later short outages cannot move this deadline.
    func subscriptionResumed(at time: LocationEventTime? = nil) {
        let event = time ?? eventTime()
        linkRestored()
        guard let loss else { return }
        guard loss.phase == .reconnecting else {
            if loss.phase != .failed, event.monotonic < loss.deadline, lastFailure == .subscriptionTimeout {
                lastFailure = .noUsableFix
            }
            checkLossDeadline(at: event)
            return
        }
        cancelLockWatch()
        let current = status(event)
        guard event.monotonic < loss.deadline else {
            onUpdate?(timeout(at: event, current: current))
            return
        }
        self.loss?.phase = .verifying
        lastFailure = .noUsableFix
        self.loss?.usedCandidateGrace = false
        self.loss?.deadline = event.monotonic + confirmation.filter.confirmationTimeout
        if !current.isGuideActive { watchLock(at: event) }
    }

    func beginLoss(at time: LocationEventTime? = nil) {
        guard loss == nil else { return }
        let event = time ?? eventTime()
        cancelLockWatch()
        accessoryCount = 0
        nonAccessoryCount = 0
        lastFailure = status(event).isSubscribed ? .noUsableFix : .subscriptionTimeout
        loss = LocationLossRecovery(startedAt: event.monotonic,
                                    deadline: event.monotonic + confirmation.filter.confirmationTimeout)
        watchLock(at: event)
    }

    /// The verification timer belongs to the departure, not the current subscription.
    func observationInterrupted(softReconnect: Bool, at time: LocationEventTime? = nil) {
        let event = time ?? eventTime()
        // The owner settles delivery after opening a soft-reconnect window
        // so a simultaneous timeout reaches the guide.
        if !softReconnect { settleStall(at: event, cancelling: true) }
        if softReconnect && loss != nil {
            // The old candidate can still grant grace. Resolve it before its window is cleared.
            checkLossDeadline(at: event)
            if let loss, loss.phase != .failed, event.monotonic < loss.deadline {
                lastFailure = .subscriptionTimeout
            }
            return
        }
        cancelLockWatch()
        cancelLoss(at: event)
    }

    private func beginAttempt(_ trigger: LocationLossRecovery.Trigger, at event: LocationEventTime) {
        lastReconnectAt = event.monotonic
        guard loss?.phase == .reviewing else { return }
        cancelLockWatch()
        loss?.trigger = trigger
        loss?.attemptStartedAt = event.monotonic
        loss?.phase = .reconnecting
        lastFailure = .subscriptionTimeout
        loss?.deadline = event.monotonic + confirmation.filter.confirmationTimeout
        watchLock(includeNudges: false, at: event)
    }

    /// Check the previous candidate before a reading can consume or replace it.
    private func grantGraceIfDue(at event: LocationEventTime, guided: Bool) {
        guard let loss, loss.phase == .reviewing || loss.phase == .verifying,
              event.monotonic >= loss.deadline, !loss.usedCandidateGrace,
              let deadline = confirmation.filter.graceDeadline(at: event, acceptedBefore: loss.deadline) else { return }
        cancelLockWatch()
        self.loss?.usedCandidateGrace = true
        self.loss?.deadline = deadline
        if !guided { watchLock(includeNudges: false, at: event) }
    }

    /// A timer can wake late. Its only authority is the current phase and absolute deadline.
    @discardableResult
    func checkLossDeadline(at time: LocationEventTime? = nil) -> Bool {
        guard let loss, loss.phase != .failed else { return false }
        let event = time ?? eventTime()
        guard event.monotonic >= loss.deadline else { return false }
        let current = status(event)
        grantGraceIfDue(at: event, guided: current.isGuideActive)
        if let update = resolveDeadline(at: event, current: current) { onUpdate?(update) }
        return true
    }

    private func resolveDeadline(at event: LocationEventTime, current: Status) -> Update? {
        guard let loss, loss.phase != .failed, event.monotonic >= loss.deadline,
              !current.isGuideActive else { return nil }
        cancelLockWatch()
        if loss.phase == .reviewing && current.hasLeftTarget && current.isSubscribed
            && !current.isPreciseLocationUnavailable && canReconnect(at: event) {
            beginAttempt(.automatic, at: event)
            isReconnecting = true
            return Update(time: event, step: .reconnectLock)
        }
        return timeout(at: event, current: current)
    }

    private func timeout(at event: LocationEventTime, current: Status) -> Update {
        var update = Update(time: event, settlement: endLoss(.timeout, at: event))
        if !current.isGuideActive && !current.isConfirmed {
            let missingSubscription = update.settlement?.recovery.failureReason == .subscriptionTimeout
            update.step = .review(reason: missingSubscription ? "subscription_timeout" : "recovery_timeout")
        }
        return update
    }

    private func cancelLoss(at event: LocationEventTime) {
        if let result = endLoss(.cancelled, at: event) {
            onUpdate?(Update(time: event, settlement: result))
        }
    }

    /// Retain a timeout for presentation. A later confirmation can clear it exactly once.
    private func endLoss(_ outcome: LocationLossRecovery.Outcome, at event: LocationEventTime) -> Settlement? {
        guard var final = loss else { return nil }
        let alreadySettled = final.phase == .failed
        let expired = outcome == .timeout || (outcome == .confirmed && event.monotonic >= final.deadline)
        if expired {
            cancelSubscriptionWait()
            final.phase = .failed
            final.failureReason = lastFailure
            // A timely second ACK still requires another reading. A later stop
            // may already have retired this generation on the transport queue.
            if lastFailure == .awaitingAck, let readyAt = pendingAckGeneration?.readyAt, readyAt < final.deadline {
                final.failureReason = .noUsableFix
            }
        }
        pendingAckGeneration = nil
        loss = outcome == .timeout ? final : nil
        guard !alreadySettled else { return nil }
        return Settlement(recovery: final, outcome: expired ? .timeout : outcome,
                          accessoryCount: accessoryCount, nonAccessoryCount: nonAccessoryCount)
    }

    // MARK: - Fixed location delivery

    func servicesRestored(at event: LocationEventTime) {
        stall.servicesRestored(at: event.monotonic)
    }

    func endServiceWait() {
        stall.endServiceWait()
    }

    /// A missing request may already require a listener pulse. Share its result
    /// with an armed delivery watch without cancelling the 8 s subscription wait.
    func requestSubscriptionRestart(at event: LocationEventTime) -> LocationStallRecovery.Request? {
        guard stall.isArmed || stall.awaitingServiceFix, loss?.phase != .failed else { return nil }
        let current = status(event)
        guard current.isRunning, !current.isSubscribed, !current.isGuideActive,
              !current.isPreciseLocationUnavailable, !current.isStillMatching else { return nil }
        return beginStallRestart(.subscription, at: event)
    }

    /// A departure keeps its own review during a subscription pulse. A guide
    /// keeps its timeout while the automatic second attempt is paused.
    func prioritizesListenerRecovery(guideActive: Bool, retryBlocked: Bool) -> Bool {
        if stall.isSubscriptionRestart { return loss == nil }
        return stall.isRecovering || (stall.isBackingOff && !guideActive && retryBlocked)
    }

    func requestStallRecovery(_ trigger: LocationStallRecovery.Trigger, at event: LocationEventTime,
                              active: Bool, healthy: Bool) -> LocationStallRecovery.Request? {
        let current = status(event)
        guard active, healthy, current.isRunning, current.isSubscribed, acceptsLocationAcknowledgements,
              !current.isPreciseLocationUnavailable, !current.isConfirmed, !current.hasLeftTarget,
              !current.isGuideActive || stall.awaitingServiceFix,
              loss == nil || loss?.phase == .failed else { return nil }
        let decision = confirmation.filter.decision(at: event)
        guard stall.isDue(decision, at: event.monotonic) else { return nil }
        let threshold = stall.isArmed ? stall.silenceThreshold(for: decision) : nil
        cancelSubscriptionWait()
        if trigger == .manual { lastManualRetryAt = event.monotonic }
        return beginStallRestart(trigger, at: event, silenceThreshold: threshold)
    }

    private func beginStallRestart(_ trigger: LocationStallRecovery.Trigger, at event: LocationEventTime,
                                   silenceThreshold: TimeInterval? = nil) -> LocationStallRecovery.Request {
        // A subscription pulse can overlap a departure with its own deadline.
        if loss == nil { cancelLockWatch() }
        let request = stall.request(trigger, at: event.monotonic, silenceThreshold: silenceThreshold)
        onStallReport?(.init(request: request, reason: .requested), event)
        return request
    }

    /// An aged measurement can release the lock before the delivery clock expires.
    /// In the background only the latter may spend the nudge for pure silence.
    func defersLockNudge(_ decision: ConfirmationDecision, at event: LocationEventTime,
                         background: Bool, healthy: Bool) -> Bool {
        guard healthy else { return false }
        if stall.isBackingOff || stall.deliveryFailed || stall.isDue(decision, at: event.monotonic) { return true }
        return background && loss == nil && stall.isArmed && decision.decisionReason == "callback_timeout"
    }

    func takeStallNudge(at event: LocationEventTime) -> Bool {
        let current = status(event)
        guard current.isRunning, current.isSubscribed, !current.isGuideActive, !current.isPreciseLocationUnavailable,
              !current.hasLeftTarget, acceptsLocationAcknowledgements,
              stall.isDue(confirmation.filter.decision(at: event), at: event.monotonic) else { return false }
        return stall.takeNudge()
    }

    @discardableResult
    func completeStallRestart(_ request: LocationStallRecovery.Request, started: Bool,
                              at event: LocationEventTime) -> Bool {
        guard let report = stall.complete(request, started: started, at: event.monotonic,
                                          timeout: confirmation.filter.confirmationTimeout) else { return false }
        onStallReport?(report, event)
        return true
    }

    @discardableResult
    func settleStall(at event: LocationEventTime, cancelling: Bool = false) -> LocationStallRecovery.Reason? {
        guard let report = stall.settle(at: event.monotonic, cancelling: cancelling) else { return nil }
        onStallReport?(report, event)
        return report.reason
    }

    // MARK: - Retry limits

    func canReconnect(at event: LocationEventTime) -> Bool {
        guard loss?.retryBlockedReason == nil else { return false }
        // A missing subscription can outlive any listener restart, including
        // one started before the guide took over.
        if stall.isRecovering && !stall.isSubscriptionRestart && status(event).isSubscribed { return false }
        return lastReconnectAt.map { event.monotonic - $0 >= Self.reconnectCooldown } ?? true
    }

    func isManualRetryCoolingDown(at event: LocationEventTime) -> Bool {
        lastManualRetryAt.map { event.monotonic - $0 < Self.manualRetryCooldown } ?? false
    }

    /// A manual retry also delays the next automatic reconnect.
    @discardableResult
    func noteManualRetry(at time: LocationEventTime? = nil, reconnecting: Bool = true) -> Bool {
        let event = time ?? eventTime()
        guard !stall.isRecovering else { return false }
        if let loss {
            guard loss.phase == .reviewing, event.monotonic < loss.deadline,
                  status(event).isSubscribed else { return false }
        }
        lastManualRetryAt = event.monotonic
        if reconnecting { beginAttempt(.manual, at: event) }
        return true
    }

    /// The subscription wait and its pulse belong to the link across target changes.
    func allowReconnect(at time: LocationEventTime? = nil) {
        cancelLockWatch()
        cancelStopDebounce()
        cancelLoss(at: time ?? eventTime())
        lastReconnectAt = nil
        renewAttempts()
    }

    private func recordRecoverySample(_ sample: LocationFixAssessment,
                                      ackGeneration: LocationAcknowledgements.Generation?, at now: TimeInterval) {
        guard let loss, loss.phase != .failed, now < loss.deadline, sample.fresh else { return }
        if sample.simulated != true, let accessory = sample.accessory {
            if accessory { accessoryCount += 1 } else { nonAccessoryCount += 1 }
        }
        guard loss.phase != .reconnecting else { return }
        lastFailure = .init(sample.reason)
        pendingAckGeneration = lastFailure == .awaitingAck ? ackGeneration : nil
    }

    /// Decide against the previous candidate, then the new position. The caller
    /// publishes this update only after the evidence for this sample is committed.
    func evaluate(_ sample: LocationFixAssessment, measuredAt timestamp: Date,
                  evidence: LocationEvidence?, ackGeneration: LocationAcknowledgements.Generation? = nil,
                  at event: LocationEventTime) -> (decision: ConfirmationDecision, update: Update) {
        let previous = confirmation.state
        let departed = evidence?.position == "outside_target"
        let guided = (loss != nil || departed) && status(event).isGuideActive
        grantGraceIfDue(at: event, guided: guided)
        recordRecoverySample(sample, ackGeneration: ackGeneration, at: event.monotonic)
        confirmation.evaluate(sample, measuredAt: timestamp, at: event,
                              sustainedDeviation: evidence?.sustainedDeviation == true)
        let decision = confirmation.filter.decision(at: event)
        // The same reading can end a listener outage and establish a departure.
        // Release the delivery watch before the departure starts its own timer.
        var stallReport: LocationStallRecovery.Report?
        if sample.fixed && sample.fresh {
            stallReport = stall.accepted(at: event.monotonic, confirmed: decision.state == .confirmed,
                                         minimumSilence: decision.prolongedSilenceThreshold)
        }
        var update = Update(time: event)
        if decision.state == .confirmed {
            if previous == .degraded {
                // A brief quality dip belongs to the same lock and keeps its nudge budget.
                cancelLockWatch()
            } else if previous != .confirmed {
                update.settlement = lockConfirmed(at: event)
            }
        } else if departed && !guided && loss == nil {
            beginLoss(at: event)
            update.startedLoss = true
        } else if let loss, event.monotonic >= loss.deadline, loss.phase != .failed {
            var current = status(event)
            // The diagnostic store still describes the previous reading.
            current.hasLeftTarget = departed
            if let expired = resolveDeadline(at: event, current: current) { update = expired }
        }
        update.stallReport = stallReport
        return (decision, update)
    }

    func lockConfirmed(at event: LocationEventTime) -> Settlement? {
        guard loss == nil || acceptsLocationAcknowledgements else { return nil }
        cancelLockWatch()
        let result = endLoss(.confirmed, at: event)
        renewAttempts()
        return result
    }

    /// Returns the attempt number when the matching fix may be refreshed without risking the lock.
    func takeDriftNudge(at time: LocationEventTime? = nil) -> Int? {
        let now = time?.monotonic ?? uptime()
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
    func waitForSubscription(at event: LocationEventTime? = nil) {
        cancelSubscriptionWait()
        let event = event ?? eventTime()
        guard loss?.phase != .failed, !status(event).isSubscribed else { return }
        let start = event.monotonic
        subscriptionTask = Task { @MainActor [weak self] in
            defer {
                if !Task.isCancelled { self?.subscriptionTask = nil }
            }
            // A delayed wake skips obsolete attempts instead of replaying them in a burst.
            let offsets = [1.5, 3.5, 5.5, 8.0]
            for index in 0..<3 {
                guard let wake = await self?.missingSubscription(until: start + offsets[index]) else { return }
                if wake.time.monotonic >= start + offsets[index + 1] || self?.stall.isRecovering == true { continue }
                if index == 2 && wake.status.isStillMatching { continue }
                self?.onUpdate?(Update(time: wake.time, step: .wakeSubscription(attempt: index + 1)))
            }
            guard let wake = await self?.missingSubscription(until: start + offsets[3]), let self else { return }
            if self.canReconnect(at: wake.time) && !wake.status.isStillMatching {
                self.beginAttempt(.automatic, at: wake.time)
                self.isReconnecting = true
                self.onUpdate?(Update(time: wake.time, step: .reconnect))
            } else if self.loss == nil {
                self.isReconnecting = false
                self.onUpdate?(Update(time: wake.time, step: .review(reason: "subscription_timeout")))
            }
        }
    }

    private typealias Wake = (time: LocationEventTime, status: Status)

    private func missingSubscription(until deadline: TimeInterval) async -> Wake? {
        // The departure watch settles its own cutoff. A retired target must
        // never advance a pending wake or move the link's deadline.
        guard let wake = await runningStatus(until: deadline),
              !wake.status.isSubscribed, !wake.status.isGuideActive,
              !wake.status.isPreciseLocationUnavailable, !checkLossDeadline(at: wake.time) else { return nil }
        return wake
    }

    /// Debounce a stop without dropping the background location assertion.
    func recoverFromUnexpectedStop(at event: LocationEventTime? = nil) {
        stopTask?.cancel()
        let deadline = (event?.monotonic ?? uptime()) + 2
        stopTask = Task { @MainActor [weak self] in
            guard let wake = await self?.runningStatus(until: deadline),
                  !wake.status.isGuideActive, !wake.status.isSubscribed, let self else { return }
            self.stopTask = nil
            self.onUpdate?(Update(time: wake.time, step: .resumeAfterStop))
        }
    }

    // MARK: - Waiting for a lock

    func watchLock(includeNudges: Bool = true, at time: LocationEventTime? = nil) {
        guard lockTask == nil, loss?.phase != .failed, !stall.isRecovering || loss != nil else { return }
        let start = time ?? eventTime()
        let deadline = loss?.deadline ?? (start.monotonic + confirmation.filter.confirmationTimeout)
        lockTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled, self?.checkLossDeadline() == false else { return }
            if includeNudges && self?.loss?.phase != .reconnecting {
                for (offset, step) in [(2.0, Step.boostLock), (5.0, Step.retryLock)] {
                    let due = min(start.monotonic + offset, deadline)
                    guard let wake = await self?.runningStatus(until: due),
                          self?.checkLossDeadline(at: wake.time) == false else { return }
                    if wake.time.monotonic >= deadline { break }
                    if step == .boostLock && wake.time.monotonic >= start.monotonic + 5 { break }
                    if !wake.status.isConfirmed && (wake.status.isSubscribed || self?.loss == nil) {
                        self?.onUpdate?(Update(time: wake.time, step: step))
                    }
                }
            }
            if let activeDeadline = self?.loss?.deadline {
                guard let wake = await self?.runningStatus(until: activeDeadline),
                      self?.loss?.deadline == activeDeadline else { return }
                self?.checkLossDeadline(at: wake.time)
                return
            }
            guard let event = await self?.waitForConfirmation(startedAt: start.monotonic, deadline: deadline),
                  !Task.isCancelled, let self else { return }
            self.lockTask = nil
            if !self.status(event).isConfirmed {
                let reason = self.confirmation.state == .recovering ? "recovery_timeout" : "confirmation_timeout"
                self.onUpdate?(Update(time: event, step: .review(reason: reason)))
            }
        }
    }

    /// A slow subscription can adjust the initial wait once. A candidate must have
    /// been accepted before that cutoff, even if the task resumes much later.
    func waitForConfirmation(startedAt: TimeInterval? = nil, deadline: TimeInterval) async -> LocationEventTime? {
        guard var wake = await runningStatus(until: deadline) else { return nil }
        if wake.status.isConfirmed { return wake.time }
        // A listener that already started has a locked cutoff, including in PiP.
        let cutoff = startedAt.map { max(deadline, $0 + confirmation.filter.confirmationTimeout) } ?? deadline
        if cutoff > deadline {
            guard let adjusted = await runningStatus(until: cutoff) else { return nil }
            wake = adjusted
        }
        if !wake.status.isConfirmed,
           let grace = confirmation.filter.graceDeadline(at: wake.time, acceptedBefore: cutoff) {
            return await runningStatus(until: grace)?.time
        }
        return wake.time
    }

    private func runningStatus(until deadline: TimeInterval) async -> Wake? {
        guard let event = await LocationEventTime.wait(until: deadline, uptime: uptime, sleep: sleep),
              !Task.isCancelled else { return nil }
        let current = status(event)
        return current.isRunning ? (event, current) : nil
    }
}

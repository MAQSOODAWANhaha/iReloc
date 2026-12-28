import Foundation

/// Captured when an event enters the main actor. Only the wall clock is comparable
/// to a Core Location timestamp. Elapsed time includes suspension of the app.
struct LocationEventTime: Equatable, Sendable {
    let wall: Date
    let monotonic: TimeInterval

    static var now: Self {
        Self(wall: Date(), monotonic: LocationDiagnosticClock.now)
    }

    /// An early wake only changes the remaining wait. Capture the event on the
    /// main actor so a queued callback and its effects agree on the time.
    @MainActor
    static func wait(
        until deadline: TimeInterval,
        uptime: () -> TimeInterval = { LocationDiagnosticClock.now },
        sleep: @MainActor @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
    ) async -> Self? {
        while !Task.isCancelled {
            let now = uptime()
            if now >= deadline { return Self(wall: Date(), monotonic: now) }
            await sleep(deadline - now)
        }
        return nil
    }
}

/// The distance band is an app policy, not a claim about system location thresholds.
enum LocationTargetRange: String {
    case unknown, near, far

    init(distance: Double?) {
        guard let distance, distance.isFinite, distance >= 0 else {
            self = .unknown
            return
        }
        self = distance > 15_000 ? .far : .near
    }
}

/// Inputs to the confirmation decision. No absolute coordinates are stored.
struct LocationFixAssessment {
    enum Reason: String {
        case noSubscription = "no_subscription"
        case awaitingAck = "awaiting_ack"
        case staleFix = "stale_fix"
        case unknownSource = "unknown_source"
        case nonAccessory = "non_accessory"
        case qualityDegraded = "quality_degraded"
        case lowAccuracy = "low_accuracy"
        case outsideTarget = "outside_target"
        case matched
    }

    let range: LocationTargetRange
    let accessory: Bool?
    let simulated: Bool?
    let horizontal: Double
    let vertical: Double
    let age: TimeInterval
    let distance: Double
    let tolerance: Double
    let increases: Int
    let subscribed: Bool
    let hasAcknowledgement: Bool
    let frozen: Bool
    var fixed = false

    static let maximumAge: TimeInterval = 10
    var fresh: Bool { age >= 0 && age < Self.maximumAge }
    var lowAccuracy: Bool { !horizontal.isFinite || horizontal < 0 || horizontal > tolerance }
    var verticalRisk: Bool { fixed && frozen }
    var nearTarget: Bool { distance.isFinite && distance >= 0 && distance < tolerance }
    var clearlyOutside: Bool {
        distance.isFinite && horizontal.isFinite && horizontal >= 0 && distance > tolerance + horizontal
    }

    var reason: Reason {
        guard subscribed else { return .noSubscription }
        guard hasAcknowledgement else { return .awaitingAck }
        guard fresh else { return .staleFix }
        guard let accessory, !fixed || simulated != true else { return .unknownSource }
        guard accessory else { return .nonAccessory }
        if fixed && lowAccuracy { return .lowAccuracy }
        if frozen && !fixed { return .qualityDegraded }
        guard nearTarget else { return .outsideTarget }
        guard horizontal.isFinite, horizontal >= 0 else { return .lowAccuracy }
        if range != .near && lowAccuracy { return .lowAccuracy }
        return .matched
    }
}

/// Compare wall-clock timestamps only within a single observation window.
struct LocationObservationWindow {
    enum Rejection: String, CaseIterable {
        case unauthorized = "ignored_unauthorized"
        case reducedAccuracy = "ignored_reduced_accuracy"
        case beforeRestart = "ignored_before_restart"
        case beforeWindow = "ignored_before_window"
        case future = "ignored_future"
        case stale = "ignored_stale"
        case duplicate = "ignored_duplicate"
        case outOfOrder = "ignored_out_of_order"
        case invalidCoordinate = "ignored_invalid_coordinate"
    }

    private let start: Date
    private var lastTimestamp: Date?

    init(start: Date = Date()) {
        self.start = start
    }

    func clockMovedBack(at now: Date) -> Bool {
        now < (lastTimestamp ?? start)
    }

    func gapBeforeStart(_ timestamp: Date) -> TimeInterval? {
        timestamp < start ? start.timeIntervalSince(timestamp) : nil
    }

    /// Only an accepted sample advances the window. Count a rejected callback once.
    mutating func ingest(timestamp: Date, now: Date, authorized: Bool = true, reducedAccuracy: Bool = false) -> Rejection? {
        guard authorized else { return .unauthorized }
        guard !reducedAccuracy else { return .reducedAccuracy }
        guard timestamp >= start else { return .beforeWindow }
        guard timestamp <= now else { return .future }
        guard now.timeIntervalSince(timestamp) < LocationFixAssessment.maximumAge else { return .stale }
        if let lastTimestamp, timestamp <= lastTimestamp {
            return timestamp == lastTimestamp ? .duplicate : .outOfOrder
        }
        lastTimestamp = timestamp
        return nil
    }
}

/// Single source of truth produced by `LocationConfirmationFilter` for UI, watchdogs, retries, and diagnostics.
struct ConfirmationDecision: Equatable, Sendable {
    let state: LocationConfirmationFilter.State
    let protocolLock: Bool
    let validSampleCount: Int
    let requiredFixes: Int
    let awaitingSecondFix: Bool
    let awaitingRecoveryDwell: Bool
    let dwellRemainingSeconds: TimeInterval?
    let candidateRemainingSeconds: TimeInterval?
    let candidateExpired: Bool
    let candidateResetReason: String?
    let decisionReason: String
    let verticalRiskActive: Bool
    let hasConfirmedTarget: Bool
    let requiresStrictReconfirmation: Bool
    let observedInterval: TimeInterval?
    let awaitingUpdateThreshold: TimeInterval
    let candidatePairingWindow: TimeInterval
    let prolongedSilenceThreshold: TimeInterval
}

/// A transient miss must not display a healthy fix or reset the session.
/// Hold motion only on sustained loss, with fresh evidence required to resume.
struct LocationConfirmationFilter {
    enum State: String {
        case pending, confirmed, degraded, recovering

        var hasLock: Bool { self == .confirmed || self == .degraded }
    }

    enum InterruptionKind: Equatable {
        case softReconnect
        case callbackSilence
        case deviationOrNonAccessory
        case authorizationOrClock
        case longOutage
        case targetChanged
        case motionInterrupt
    }

    private(set) var state: State = .pending
    private struct Candidate {
        let timestamp: Date
        let measuredAt: TimeInterval
        let acceptedAt: TimeInterval
        let deadline: TimeInterval
    }

    private var candidate: Candidate?
    private var candidateExpiredFlag = false
    private var candidateResetReason: String?
    private var lastDecisionReason = "pending"
    private var verticalRiskActive = false
    private(set) var hasConfirmedTarget = false
    private var needsTargetPair = false
    private var needsPairAfterAuthorizationOrClockChange = false
    var requiresStrictReconfirmation: Bool { needsTargetPair || needsPairAfterAuthorizationOrClockChange }
    private var lastGoodTime: TimeInterval?
    private var lastBadTime: TimeInterval?
    // A quiet fixed target can keep its existing send policy after verification expires.
    // This flag never qualifies a measurement or releases a motion driver.
    private var steadyDuringSilence = false
    var protocolLock: Bool { state.hasLock || steadyDuringSilence }
    private var dwell: (acceptedAt: TimeInterval, deadline: TimeInterval)?
    private var lastCleanSampleTime: TimeInterval?
    private var recentIntervals: [TimeInterval] = []
    private var misses = 0
    private var fixedMode: Bool
    private var confirmedFixes = 0
    private var lastRange: LocationTargetRange = .unknown

    // Several callbacks may arrive in a fraction of a second during a network change.
    // Only grant this grace period for uncertain accuracy while the source and point still match.
    private static let accuracyGrace: TimeInterval = 2
    private static let recoveryDwell: TimeInterval = 1
    /// Matches the existing motion keep-alive stall threshold. Silence never renews a lock.
    static let stallTimeout: TimeInterval = 25
    private static let longOutageThreshold: TimeInterval = 120
    // The subscription can request slower updates than the settings UI allows.
    // Bound the interval by the existing stall policy, independently of sample age.
    let configuredInterval: TimeInterval
    private(set) var expectedInterval: TimeInterval

    var observedInterval: TimeInterval? {
        guard !recentIntervals.isEmpty else { return nil }
        let sorted = recentIntervals.sorted()
        return sorted[sorted.count / 2]
    }

    /// Fixed mode: >= 20s and monotonically below `candidatePairingWindow`.
    /// Motion mode: keeps historical 10..25s limit untouched.
    var awaitingUpdateThreshold: TimeInterval {
        guard fixedMode else {
            return min(Self.stallTimeout, max(10, expectedInterval + 2))
        }
        let floor = max(20, expectedInterval + 2)
        guard let observed = observedInterval else { return floor }
        let ceiling = max(40, floor)
        return min(ceiling, max(floor, observed * 1.35 + 3))
    }

    /// Fixed mode: >= 25s on cold start, strictly above `awaitingUpdateThreshold`.
    var candidatePairingWindow: TimeInterval {
        guard fixedMode else { return silenceLimit }
        let awaiting = awaitingUpdateThreshold
        let floor = max(25, awaiting + 5)
        guard let observed = observedInterval else { return floor }
        let ceiling = max(45, floor)
        return min(ceiling, max(floor, observed * 1.6 + 5))
    }

    /// Fixed mode: >= 45s unified foreground/background recovery threshold, strictly above `candidatePairingWindow`.
    var prolongedSilenceThreshold: TimeInterval {
        guard fixedMode else { return Self.stallTimeout }
        let awaiting = awaitingUpdateThreshold
        let pairing = candidatePairingWindow
        let floor = max(45, awaiting * 2, pairing + 5)
        guard let observed = observedInterval else { return floor }
        let ceiling = max(90, floor)
        return min(ceiling, max(floor, observed * 3))
    }

    var silenceLimit: TimeInterval { awaitingUpdateThreshold }

    var confirmationTimeout: TimeInterval {
        guard fixedMode else { return max(8, 2 * expectedInterval + 2) }
        return awaitingUpdateThreshold
    }

    init(expectedInterval: TimeInterval = 1, fixed: Bool = false) {
        configuredInterval = expectedInterval.isFinite ? min(Self.stallTimeout, max(1, expectedInterval)) : 1
        self.expectedInterval = configuredInterval
        self.fixedMode = fixed
    }

    func requiredFixes(for range: LocationTargetRange, fixed: Bool) -> Int {
        if fixed && requiresStrictReconfirmation { return 2 }
        if range == .near { return 1 }
        if fixed && hasConfirmedTarget { return 1 }
        return 2
    }

    mutating func setTargetRange(_ range: LocationTargetRange) {
        lastRange = range
    }

    /// Use the same bounded cadence for the two-fix check and the UI watchdog.
    mutating func setSubscriptionInterval(_ minimum: TimeInterval) {
        let interval = minimum.isFinite ? min(Self.stallTimeout, max(configuredInterval, minimum)) : configuredInterval
        guard interval != expectedInterval else { return }
        expectedInterval = interval
        if candidate != nil { candidateResetReason = "cadence_changed" }
        candidate = nil
        dwell = nil
        candidateExpiredFlag = false
        lastCleanSampleTime = nil
    }

    /// Marks an external pause/permission break so the next callback interval does not skew cadence learning.
    mutating func noteCadenceBreak() {
        lastCleanSampleTime = nil
    }

    mutating func interrupt(kind: InterruptionKind = .motionInterrupt) {
        // Candidates and dwell evidence belong to the current subscription.
        // A same-target interruption retains the time of the last confirmation,
        // so repeated resets cannot extend the single-fix recovery period.
        let wasActive = state != .pending || hasConfirmedTarget
        steadyDuringSilence = false
        state = wasActive ? .recovering : .pending
        confirmedFixes = 0
        candidate = nil
        dwell = nil
        lastBadTime = nil
        lastCleanSampleTime = nil
        misses = 0
        candidateExpiredFlag = false
        verticalRiskActive = false
        candidateResetReason = "interrupted"
        lastDecisionReason = "interrupted"

        if !fixedMode || kind == .targetChanged || kind == .authorizationOrClock {
            lastGoodTime = nil
            recentIntervals.removeAll()
            hasConfirmedTarget = false
            needsTargetPair = false
        }
        switch kind {
        case .targetChanged:
            state = .pending
            candidateResetReason = "target_changed"
            lastDecisionReason = "pending"
        case .softReconnect:
            candidateResetReason = "reconnecting"
            lastDecisionReason = "reconnecting"
        case .callbackSilence:
            lastDecisionReason = "callback_timeout"
        case .deviationOrNonAccessory, .longOutage:
            needsTargetPair = fixedMode
            lastDecisionReason = kind == .longOutage ? "callback_timeout" : "deviation"
        case .authorizationOrClock:
            // This boundary belongs to the session, even across target changes.
            needsPairAfterAuthorizationOrClockChange = fixedMode
        case .motionInterrupt:
            break
        }
    }

    // Motion retains its timestamp-based safety rules. Fixed positioning uses elapsed time.
    private func instant(_ event: LocationEventTime) -> TimeInterval {
        fixedMode ? event.monotonic : event.wall.timeIntervalSinceReferenceDate
    }

    /// The same target must still require a fresh pair after a long outage.
    private func longOutage(at now: TimeInterval) -> Bool {
        guard fixedMode, hasConfirmedTarget, let lastGoodTime else { return false }
        return now - lastGoodTime >= Self.longOutageThreshold
    }

    private mutating func recordCleanInterval(at time: TimeInterval) {
        guard fixedMode else { return }
        if let prev = lastCleanSampleTime {
            let gap = time - prev
            if gap > 0.2 && gap <= 60 {
                recentIntervals.append(gap)
                if recentIntervals.count > 5 { recentIntervals.removeFirst() }
            }
        }
        lastCleanSampleTime = time
    }

    // A missed callback has no bad timestamp. During noisy bursts, only a clean
    // interval before the first good fix can justify waiting for another one.
    private var stableCandidateTime: TimeInterval? {
        guard let candidate else { return nil }
        if let lastBadTime, candidate.measuredAt - lastBadTime < Self.recoveryDwell { return nil }
        return candidate.measuredAt
    }

    /// The cutoff belongs to the old phase. Only evidence already accepted in that
    /// phase can postpone its review, and only until the original evidence expires.
    func graceDeadline(at event: LocationEventTime, acceptedBefore cutoff: TimeInterval) -> TimeInterval? {
        guard !state.hasLock else { return nil }
        if fixedMode {
            if let candidate {
                guard candidate.acceptedAt < cutoff, candidate.measuredAt <= event.monotonic,
                      candidate.deadline > event.monotonic else { return nil }
                return candidate.deadline
            }
            guard let dwell, dwell.acceptedAt < cutoff, dwell.deadline > event.monotonic else { return nil }
            return dwell.deadline
        }
        guard let measuredAt = stableCandidateTime else { return nil }
        let age = instant(event) - measuredAt
        let window = min(Self.stallTimeout, expectedInterval + 2)
        guard age >= 0, age < window else { return nil }
        return event.monotonic + (window - age)
    }

    private func dwellRemaining(at now: TimeInterval) -> TimeInterval? {
        guard let dwell, now < dwell.deadline else { return nil }
        return dwell.deadline - now
    }

    /// Single source of truth snapshot for UI, diagnostics, retry guards, and watchdogs.
    func decision(at event: LocationEventTime) -> ConfirmationDecision {
        let now = instant(event)
        let awaiting = awaitingUpdateThreshold
        let stall = prolongedSilenceThreshold
        let liveCandidate = candidate.flatMap { now < $0.deadline && now >= $0.measuredAt ? $0 : nil }
        let pairing = liveCandidate.map { $0.deadline - $0.measuredAt } ?? candidatePairingWindow
        let remaining = liveCandidate.map { $0.deadline - now }
        let expired = candidate.map { now >= $0.deadline } ?? candidateExpiredFlag
        let dwell = dwellRemaining(at: now)
        let strict = requiresStrictReconfirmation || longOutage(at: now)
        let needed = strict ? 2 : requiredFixes(for: lastRange, fixed: fixedMode)
        let awaitingSecond = liveCandidate != nil && dwell == nil
        let validCount: Int
        if state == .confirmed {
            validCount = confirmedFixes
        } else if dwell != nil {
            validCount = liveCandidate == nil ? 1 : 2
        } else {
            validCount = awaitingSecond ? 1 : 0
        }
        let reason = dwell != nil ? "awaiting_dwell" : (awaitingSecond ? "awaiting_stability" : lastDecisionReason)
        return ConfirmationDecision(
            state: state,
            protocolLock: protocolLock,
            validSampleCount: validCount,
            requiredFixes: state == .confirmed ? confirmedFixes : needed,
            awaitingSecondFix: awaitingSecond,
            awaitingRecoveryDwell: dwell != nil,
            dwellRemainingSeconds: dwell,
            candidateRemainingSeconds: remaining,
            candidateExpired: expired,
            candidateResetReason: expired ? "expired" : candidateResetReason,
            decisionReason: reason,
            verticalRiskActive: verticalRiskActive,
            hasConfirmedTarget: hasConfirmedTarget,
            requiresStrictReconfirmation: strict,
            observedInterval: observedInterval,
            awaitingUpdateThreshold: awaiting,
            candidatePairingWindow: pairing,
            prolongedSilenceThreshold: stall
        )
    }

    /// Returns the next deadline without rescheduling a timer on every GPS update.
    mutating func checkFreshness(at event: LocationEventTime) -> TimeInterval? {
        let now = instant(event)
        if let dwell, now >= dwell.deadline { self.dwell = nil }
        if let currentCandidate = candidate, now >= currentCandidate.deadline {
            candidate = nil
            candidateExpiredFlag = true
            candidateResetReason = "expired"
        }
        guard state.hasLock, let lastGoodTime else {
            if longOutage(at: now) { needsTargetPair = true }
            return dwellRemaining(at: now) ?? candidate.map { $0.deadline - now }
        }
        let age = now - lastGoodTime
        let awaiting = awaitingUpdateThreshold
        var expiry = prolongedSilenceThreshold
        if fixedMode {
            if let currentCandidate = candidate {
                let candidateOffset = currentCandidate.deadline - lastGoodTime
                if currentCandidate.measuredAt - lastGoodTime < expiry {
                    expiry = max(expiry, candidateOffset)
                }
            }
        } else if let candidateTime = stableCandidateTime {
            // Preserve exact motion-mode extension semantics for 1 missed/noisy fix at slow cadence.
            let candidateAge = candidateTime - lastGoodTime
            if candidateAge < expiry { expiry = max(expiry, candidateAge + awaiting) }
        }
        if age >= expiry || age < 0 {
            let lastNoise = lastBadTime
            let candidateExpired = candidateExpiredFlag
            let kind: InterruptionKind
            if fixedMode {
                kind = (age < 0 || age >= Self.longOutageThreshold) ? .longOutage : .callbackSilence
            } else {
                kind = .motionInterrupt
            }
            interrupt(kind: kind)
            steadyDuringSilence = fixedMode && age >= 0 && lastNoise == nil
            candidateExpiredFlag = candidateExpired
            if age >= 0 { lastBadTime = lastNoise }
            return nil
        }
        if age >= awaiting { state = .degraded }
        var delay = (state == .degraded ? expiry : awaiting) - age
        if let currentCandidate = candidate, currentCandidate.deadline > now {
            delay = min(delay, currentCandidate.deadline - now)
        }
        if let dwell = dwellRemaining(at: now) { delay = min(delay, dwell) }
        return delay
    }

    mutating func evaluate(_ fix: LocationFixAssessment, measuredAt timestamp: Date,
                           at event: LocationEventTime, sustainedDeviation: Bool = false) {
        if fix.fixed && !fixedMode {
            fixedMode = true
        }
        lastRange = fix.range
        let arrival = instant(event)
        let sampleAge = fix.fresh ? fix.age : 0
        let time = fix.fixed ? arrival - sampleAge : timestamp.timeIntervalSinceReferenceDate
        if fix.fixed && !requiresStrictReconfirmation && longOutage(at: arrival) {
            if state.hasLock {
                let quiet = lastBadTime == nil
                interrupt(kind: .longOutage)
                steadyDuringSilence = quiet
            } else {
                needsTargetPair = true
            }
        }
        dwell = nil

        let reason = fix.reason
        guard reason == .matched else {
            recordMismatch(fix, reason: reason, measuredAt: time, at: event, sustainedDeviation: sustainedDeviation)
            return
        }

        recordCleanInterval(at: time)
        let required = requiredFixes(for: fix.range, fixed: fix.fixed)
        misses = 0
        verticalRiskActive = fix.verticalRisk
        lastDecisionReason = "pending"
        if required > 1 && state != .confirmed {
            let window = fix.fixed ? candidatePairingWindow : silenceLimit
            // An expired candidate cannot be paired by a delayed delivery even
            // when its expiry timer has not had a chance to run.
            let comparisonTime = fix.fixed ? arrival : time
            guard let existing = candidate, comparisonTime < existing.deadline else {
                candidateResetReason = candidate != nil || candidateExpiredFlag ? "expired" : nil
                candidate = Candidate(timestamp: timestamp, measuredAt: time, acceptedAt: arrival,
                                      deadline: time + window)
                candidateExpiredFlag = false
                return
            }
            guard timestamp > existing.timestamp else { return }
        }
        // Count elapsed clean time, not just a pair of callbacks in one burst.
        if let lastBadTime, time - lastBadTime < Self.recoveryDwell {
            // Expiry only releases the wait. A new fix must still qualify.
            if fix.fixed {
                dwell = (arrival, lastBadTime + Self.recoveryDwell)
            }
            return
        }
        lastBadTime = nil
        steadyDuringSilence = false
        candidateResetReason = candidate == nil ? nil : "confirmed"
        candidate = nil
        candidateExpiredFlag = false
        lastGoodTime = time
        state = .confirmed
        confirmedFixes = required
        if fix.fixed {
            hasConfirmedTarget = true
            needsTargetPair = false
            needsPairAfterAuthorizationOrClockChange = false
        }
        lastDecisionReason = "matched"
    }

    private mutating func recordMismatch(_ fix: LocationFixAssessment, reason: LocationFixAssessment.Reason,
                                         measuredAt time: TimeInterval, at event: LocationEventTime,
                                         sustainedDeviation: Bool) {
        lastCleanSampleTime = nil
        steadyDuringSilence = false
        let lostCandidate = candidate != nil
        if lostCandidate {
            candidate = nil
            candidateExpiredFlag = false
            candidateResetReason = "disqualified"
        }
        let departure = fix.fixed && (reason == .nonAccessory || (reason == .outsideTarget && fix.clearlyOutside))
        if fix.fixed {
            verticalRiskActive = fix.frozen
            if departure || sustainedDeviation { needsTargetPair = true }
        }
        // A candidate may have extended the lock. Recheck its original deadline on rejection.
        if lostCandidate && state == .degraded {
            _ = checkFreshness(at: event)
        }
        if state == .recovering { lastBadTime = time }
        lastDecisionReason = reason.rawValue
        guard state.hasLock else { return }

        misses += 1
        let requiredMisses = fix.accessory == true ? 3 : 2
        let briefAccuracyDrop = fix.range != .near && reason == .lowAccuracy
            && fix.horizontal.isFinite && fix.horizontal >= 0
            && lastGoodTime.map { time - $0 < Self.accuracyGrace } == true
        let repeatedMisses = misses >= requiredMisses && !briefAccuracyDrop
        if (departure && sustainedDeviation) || (!fix.fixed && fix.frozen) || !fix.subscribed || repeatedMisses {
            interrupt(kind: departure ? .deviationOrNonAccessory : .motionInterrupt)
            lastDecisionReason = reason.rawValue
            verticalRiskActive = fix.verticalRisk
        } else {
            state = .degraded
        }
        lastBadTime = time
    }
}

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

    var reason: Reason {
        guard subscribed else { return .noSubscription }
        guard hasAcknowledgement else { return .awaitingAck }
        guard fresh else { return .staleFix }
        guard let accessory, !fixed || simulated != true else { return .unknownSource }
        guard accessory else { return .nonAccessory }
        if fixed && lowAccuracy { return .lowAccuracy }
        if frozen && !fixed { return .qualityDegraded }
        guard distance.isFinite, distance >= 0, distance < tolerance else { return .outsideTarget }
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
    private var candidate: (time: Date, deadline: Date, fixed: Bool)?
    private var candidateExpiredFlag = false
    private var candidateResetReason: String?
    private var lastDecisionReason = "pending"
    private var verticalRiskActive = false
    private(set) var hasConfirmedTarget = false
    private(set) var requiresStrictReconfirmation = false
    private var lastGoodTime: Date?
    private var lastBadTime: Date?
    private var dwellDeadline: Date?
    private var lastCleanSampleTime: Date?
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
        dwellDeadline = nil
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
        state = wasActive ? .recovering : .pending
        confirmedFixes = 0
        candidate = nil
        dwellDeadline = nil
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
            requiresStrictReconfirmation = false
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
            requiresStrictReconfirmation = fixedMode
            lastDecisionReason = kind == .longOutage ? "callback_timeout" : "deviation"
        case .authorizationOrClock:
            requiresStrictReconfirmation = fixedMode
        case .motionInterrupt:
            break
        }
    }

    /// A normal timeout or soft reconnect may already have released the lock.
    /// The same target must still require a fresh pair after a long outage.
    private func longOutage(at now: Date) -> Bool {
        guard fixedMode, hasConfirmedTarget, let lastGoodTime else { return false }
        return now.timeIntervalSince(lastGoodTime) >= Self.longOutageThreshold
    }

    private mutating func recordCleanInterval(at time: Date) {
        guard fixedMode else { return }
        if let prev = lastCleanSampleTime {
            let gap = time.timeIntervalSince(prev)
            if gap > 0.2 && gap <= 60 {
                recentIntervals.append(gap)
                if recentIntervals.count > 5 { recentIntervals.removeFirst() }
            }
        }
        lastCleanSampleTime = time
    }

    // A missed callback has no bad timestamp. During noisy bursts, only a clean
    // interval before the first good fix can justify waiting for another one.
    private var stableCandidateTime: Date? {
        guard let candidateTime = candidate?.time else { return nil }
        if let lastBadTime, candidateTime.timeIntervalSince(lastBadTime) < Self.recoveryDwell { return nil }
        return candidateTime
    }

    /// This one-off UI wait never extends a lock. For a fixed target a second
    /// fix can still qualify after the dwell, even if the first followed noise.
    func candidateGraceRemaining(at now: Date = Date()) -> TimeInterval {
        guard !state.hasLock else { return 0 }
        guard let candidate else { return dwellRemaining(at: now) ?? 0 }
        let age = now.timeIntervalSince(candidate.time)
        guard age >= 0 else { return 0 }
        if candidate.fixed {
            return max(0, candidate.deadline.timeIntervalSince(now))
        }
        guard stableCandidateTime != nil else { return 0 }
        let window = min(Self.stallTimeout, expectedInterval + 2)
        return max(0, window - age)
    }

    private func dwellRemaining(at now: Date) -> TimeInterval? {
        guard let dwellDeadline, now < dwellDeadline else { return nil }
        return dwellDeadline.timeIntervalSince(now)
    }

    /// Single source of truth snapshot for UI, diagnostics, retry guards, and watchdogs.
    func decision(at now: Date = Date()) -> ConfirmationDecision {
        let awaiting = awaitingUpdateThreshold
        let stall = prolongedSilenceThreshold
        let liveCandidate = candidate.flatMap { now < $0.deadline && now >= $0.time ? $0 : nil }
        let pairing = liveCandidate.map { $0.deadline.timeIntervalSince($0.time) } ?? candidatePairingWindow
        let remaining = liveCandidate.map { max(0, $0.deadline.timeIntervalSince(now)) }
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
            protocolLock: state.hasLock,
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
    mutating func checkFreshness(at now: Date) -> TimeInterval? {
        if let dwellDeadline, now >= dwellDeadline { self.dwellDeadline = nil }
        if let currentCandidate = candidate, now >= currentCandidate.deadline {
            candidate = nil
            candidateExpiredFlag = true
            candidateResetReason = "expired"
        }
        guard state.hasLock, let lastGoodTime else {
            if longOutage(at: now) { requiresStrictReconfirmation = true }
            return dwellRemaining(at: now) ?? candidate?.deadline.timeIntervalSince(now)
        }
        let age = now.timeIntervalSince(lastGoodTime)
        let awaiting = awaitingUpdateThreshold
        var expiry = prolongedSilenceThreshold
        if fixedMode {
            if let currentCandidate = candidate {
                let candidateOffset = currentCandidate.deadline.timeIntervalSince(lastGoodTime)
                if currentCandidate.time.timeIntervalSince(lastGoodTime) < expiry {
                    expiry = max(expiry, candidateOffset)
                }
            }
        } else if let candidateTime = stableCandidateTime {
            // Preserve exact motion-mode extension semantics for 1 missed/noisy fix at slow cadence.
            let candidateAge = candidateTime.timeIntervalSince(lastGoodTime)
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
            candidateExpiredFlag = candidateExpired
            if age >= 0 { lastBadTime = lastNoise }
            return nil
        }
        if age >= awaiting { state = .degraded }
        var delay = (state == .degraded ? expiry : awaiting) - age
        if let currentCandidate = candidate, currentCandidate.deadline > now {
            delay = min(delay, currentCandidate.deadline.timeIntervalSince(now))
        }
        if let dwell = dwellRemaining(at: now) { delay = min(delay, dwell) }
        return delay
    }

    mutating func evaluate(_ fix: LocationFixAssessment, at time: Date, sustainedDeviation: Bool = false) {
        if fix.fixed && !fixedMode {
            fixedMode = true
        }
        lastRange = fix.range
        let arrival = fix.fresh ? time.addingTimeInterval(fix.age) : time
        if fix.fixed && !requiresStrictReconfirmation && longOutage(at: arrival) {
            if state.hasLock {
                interrupt(kind: .longOutage)
            } else {
                requiresStrictReconfirmation = true
            }
        }
        dwellDeadline = nil

        if fix.reason == .matched {
            recordCleanInterval(at: time)
        } else {
            lastCleanSampleTime = nil
        }

        let required = requiredFixes(for: fix.range, fixed: fix.fixed)

        guard fix.reason == .matched else {
            let lostCandidate = candidate != nil
            if lostCandidate {
                candidate = nil
                candidateExpiredFlag = false
                candidateResetReason = "disqualified"
            }
            let departure = fix.fixed && (fix.reason == .nonAccessory
                || (fix.reason == .outsideTarget && fix.distance.isFinite && fix.distance > fix.tolerance + fix.horizontal))
            if fix.fixed {
                verticalRiskActive = fix.frozen
                if departure || sustainedDeviation { requiresStrictReconfirmation = true }
            }
            // The timer may already be waiting past stallTimeout for this candidate.
            // Recheck at receipt time as soon as the follow-up disqualifies it.
            if lostCandidate && state == .degraded {
                _ = checkFreshness(at: time.addingTimeInterval(fix.age))
            }
            if state == .recovering { lastBadTime = time }
            lastDecisionReason = fix.reason.rawValue
            guard state.hasLock else { return }
            misses += 1
            let requiredMisses = fix.accessory == true ? 3 : 2
            let briefAccuracyDrop = fix.range != .near && fix.reason == .lowAccuracy
                && fix.horizontal.isFinite && fix.horizontal >= 0
                && lastGoodTime.map { time.timeIntervalSince($0) < Self.accuracyGrace } == true
            if (departure && sustainedDeviation) || (!fix.fixed && fix.frozen)
                || !fix.subscribed || (misses >= requiredMisses && !briefAccuracyDrop) {
                interrupt(kind: departure ? .deviationOrNonAccessory : .motionInterrupt)
                lastDecisionReason = fix.reason.rawValue
                verticalRiskActive = fix.verticalRisk
            } else {
                state = .degraded
            }
            lastBadTime = time
            return
        }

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
                candidate = (time, time.addingTimeInterval(window), fix.fixed)
                candidateExpiredFlag = false
                return
            }
            guard time > existing.time else { return }
        }
        // Count elapsed clean time, not just a pair of callbacks in one burst.
        if let lastBadTime, time.timeIntervalSince(lastBadTime) < Self.recoveryDwell {
            // Expiry only releases the wait. A new fix must still qualify.
            if fix.fixed {
                dwellDeadline = lastBadTime.addingTimeInterval(Self.recoveryDwell)
            }
            return
        }
        lastBadTime = nil
        candidateResetReason = candidate == nil ? nil : "confirmed"
        candidate = nil
        candidateExpiredFlag = false
        lastGoodTime = time
        state = .confirmed
        confirmedFixes = required
        if fix.fixed {
            hasConfirmedTarget = true
            requiresStrictReconfirmation = false
        }
        lastDecisionReason = "matched"
    }
}

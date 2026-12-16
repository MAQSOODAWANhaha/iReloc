import Foundation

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

    var reason: Reason {
        guard subscribed else { return .noSubscription }
        guard hasAcknowledgement else { return .awaitingAck }
        guard fresh else { return .staleFix }
        guard let accessory, !fixed || simulated != true else { return .unknownSource }
        guard accessory else { return .nonAccessory }
        if frozen && !fixed { return .qualityDegraded }
        guard distance.isFinite, distance >= 0, distance < tolerance else { return .outsideTarget }
        guard horizontal.isFinite, horizontal >= 0 else { return .lowAccuracy }
        if (fixed || range != .near) && lowAccuracy { return .lowAccuracy }
        guard !frozen else { return .qualityDegraded }
        return .matched
    }
}

/// Compare wall-clock timestamps only within a single observation window.
struct LocationObservationWindow {
    enum Rejection: String, CaseIterable {
        case unauthorized = "ignored_unauthorized"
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
    mutating func ingest(timestamp: Date, now: Date, authorized: Bool = true) -> Rejection? {
        guard authorized else { return .unauthorized }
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

/// A transient miss must not display a healthy fix or reset the session.
/// Hold motion only on sustained loss, with fresh evidence required to resume.
struct LocationConfirmationFilter {
    enum State: String {
        case pending, confirmed, degraded, recovering

        var hasLock: Bool { self == .confirmed || self == .degraded }
    }

    private(set) var state: State = .pending
    private var candidate: (time: Date, fixed: Bool)?
    private var lastGoodTime: Date?
    private var lastBadTime: Date?
    private var misses = 0

    // Several callbacks may arrive in a fraction of a second during a network change.
    // Only grant this grace period for uncertain accuracy while the source and point still match.
    private static let accuracyGrace: TimeInterval = 2
    private static let recoveryDwell: TimeInterval = 1
    /// Matches the existing keep-alive stall threshold. Silence never renews a lock.
    static let stallTimeout: TimeInterval = 25
    // The subscription can request slower updates than the settings UI allows.
    // Bound the interval by the existing stall policy, independently of sample age.
    let configuredInterval: TimeInterval
    private(set) var expectedInterval: TimeInterval
    var silenceLimit: TimeInterval { min(Self.stallTimeout, max(10, expectedInterval + 2)) }
    var confirmationTimeout: TimeInterval { max(8, 2 * expectedInterval + 2) }

    init(expectedInterval: TimeInterval = 1) {
        configuredInterval = expectedInterval.isFinite ? min(Self.stallTimeout, max(1, expectedInterval)) : 1
        self.expectedInterval = configuredInterval
    }

    /// Use the same bounded cadence for the two-fix check and the UI watchdog.
    mutating func setSubscriptionInterval(_ minimum: TimeInterval) {
        let interval = minimum.isFinite ? min(Self.stallTimeout, max(configuredInterval, minimum)) : configuredInterval
        guard interval != expectedInterval else { return }
        expectedInterval = interval
        candidate = nil
    }

    mutating func interrupt() {
        let hadLock = state != .pending
        let interval = expectedInterval
        self = Self(expectedInterval: configuredInterval)
        expectedInterval = interval
        if hadLock { state = .recovering }
    }

    // A missed callback has no bad timestamp. During noisy bursts, only a clean
    // interval before the first good fix can justify waiting for another one.
    private var stableCandidateTime: Date? {
        guard let candidateTime = candidate?.time else { return nil }
        if let lastBadTime, candidateTime.timeIntervalSince(lastBadTime) < Self.recoveryDwell { return nil }
        return candidateTime
    }

    /// Several readings can arrive during the dwell without replacing the first candidate.
    func candidateAge(at now: Date) -> TimeInterval? {
        candidate.map { now.timeIntervalSince($0.time) }
    }

    /// This one-off UI wait never extends a lock. For a fixed target a second
    /// fix can still qualify after the dwell, even if the first followed noise.
    func candidateGraceRemaining(at now: Date = Date()) -> TimeInterval {
        guard !state.hasLock, let candidate, candidate.fixed || stableCandidateTime != nil,
              let age = candidateAge(at: now), age >= 0 else { return 0 }
        let window = candidate.fixed ? silenceLimit : min(Self.stallTimeout, expectedInterval + 2)
        return max(0, window - age)
    }

    /// Returns the next deadline without rescheduling a timer on every GPS update.
    mutating func checkFreshness(at now: Date) -> TimeInterval? {
        guard state.hasLock, let lastGoodTime else { return nil }
        let age = now.timeIntervalSince(lastGoodTime)
        // If one missing or noisy fix was followed by a healthy one at a slow cadence,
        // allow one more update. An endless stream of noisy fixes cannot extend this deadline.
        var expiry = Self.stallTimeout
        if let candidateTime = stableCandidateTime {
            let candidateAge = candidateTime.timeIntervalSince(lastGoodTime)
            if candidateAge < expiry { expiry = max(expiry, candidateAge + silenceLimit) }
        }
        if age >= expiry || age < 0 {
            let lastNoise = lastBadTime
            interrupt()
            if age >= 0 { lastBadTime = lastNoise }
            return nil
        }
        if age >= silenceLimit { state = .degraded }
        return (state == .degraded ? expiry : silenceLimit) - age
    }

    mutating func evaluate(_ fix: LocationFixAssessment, at time: Date) {
        guard fix.reason == .matched else {
            let lostCandidate = candidate != nil
            candidate = nil
            // The timer may already be waiting past stallTimeout for this candidate.
            // Recheck at receipt time as soon as the follow-up disqualifies it.
            if lostCandidate && state == .degraded {
                _ = checkFreshness(at: time.addingTimeInterval(fix.age))
            }
            if state == .recovering { lastBadTime = time }
            guard state.hasLock else { return }
            // A stationary target can have a good horizontal fix while altitude
            // uncertainty grows. Keep the original expiry and require fresh proof.
            if fix.fixed && fix.reason == .qualityDegraded {
                misses = 0
                state = .degraded
                lastBadTime = time
                return
            }
            misses += 1
            let requiredMisses = fix.accessory == true ? 3 : 2
            let briefAccuracyDrop = fix.range != .near && fix.reason == .lowAccuracy
                && fix.horizontal.isFinite && fix.horizontal >= 0
                && lastGoodTime.map { time.timeIntervalSince($0) < Self.accuracyGrace } == true
            if fix.frozen || !fix.subscribed || (misses >= requiredMisses && !briefAccuracyDrop) {
                interrupt()
            } else {
                state = .degraded
            }
            lastBadTime = time
            return
        }

        misses = 0
        if fix.range != .near && state != .confirmed {
            guard let candidateTime = candidate?.time else {
                candidate = (time, fix.fixed)
                return
            }
            let gap = time.timeIntervalSince(candidateTime)
            guard gap > 0 else { return }
            if gap >= silenceLimit {
                candidate = (time, fix.fixed)
                return
            }
        }
        // Count elapsed clean time, not just a pair of callbacks in one burst.
        if let lastBadTime, time.timeIntervalSince(lastBadTime) < Self.recoveryDwell { return }
        lastBadTime = nil
        candidate = nil
        lastGoodTime = time
        state = .confirmed
    }
}

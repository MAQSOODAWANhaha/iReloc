import Foundation
import GeoKit

/// A vertical trend is meaningful only across consecutive accessory readings.
/// Coordinates stay in memory and never enter the diagnostic payload.
struct LocationVerticalTrend {
    private(set) var previous: LiveLocationTelemetry?
    private var lastDelivery: TimeInterval?
    private(set) var increases = 0
    private(set) var movementBand = "unknown"

    private var peakVertical: Double?
    private var lastIncrease: Date?
    private var bestHorizontal: Double?
    private var bestVertical: Double?

    /// One flat reading does not mean that the system resumed using the accessory.
    private static let plateauLimit: TimeInterval = 60
    private static let recoveredShare = 0.9

    var frozen: Bool { increases >= 6 && (previous?.verticalAccuracy ?? 0) >= 20 }

    /// Both error estimates keep growing around an unchanged position. The fix still
    /// matches, but the system may be extrapolating it instead of taking new input.
    var degrading: Bool {
        guard frozen, let bestHorizontal, let horizontal = previous?.horizontalAccuracy else { return false }
        return horizontal >= max(15, 2 * bestHorizontal)
    }

    var accuracyFields: [String: Any] {
        guard let previous, previous.isProducedByAccessory == true,
              previous.isSimulatedBySoftware != true, previous.horizontalAccuracy.isFinite,
              previous.horizontalAccuracy > 0, previous.verticalAccuracy.isFinite,
              previous.verticalAccuracy > 0 else { return [:] }
        let horizontal = bestHorizontal ?? previous.horizontalAccuracy
        let vertical = bestVertical ?? previous.verticalAccuracy
        return [
            "best_horizontal_accuracy_m": (horizontal * 100).rounded() / 100,
            "horizontal_growth_m": ((previous.horizontalAccuracy - horizontal) * 100).rounded() / 100,
            "vertical_growth_m": ((previous.verticalAccuracy - vertical) * 100).rounded() / 100
        ]
    }

    mutating func observe(_ location: LiveLocationTelemetry, fixed: Bool,
                          silenceLimit: TimeInterval, receivedAt: TimeInterval) {
        defer { previous = location; lastDelivery = receivedAt }
        guard let prev = previous, let lastDelivery else { return }
        let gap = location.timestamp.timeIntervalSince(prev.timestamp)
        if fixed && (gap <= 0 || gap >= silenceLimit || receivedAt - lastDelivery >= silenceLimit) {
            restart()
            movementBand = "unknown"
            return
        }
        let movement = RouteGeometry.distanceMeters(
            lat1: prev.latitude, lon1: prev.longitude, lat2: location.latitude, lon2: location.longitude
        )
        let floor = fixed ? 1.5 : 0.5
        movementBand = movement < floor ? "stationary" : (movement < 80 ? "local" : "large")
        if movement < floor, prev.isProducedByAccessory == true, location.isProducedByAccessory == true,
           (!fixed || (prev.isSimulatedBySoftware != true && location.isSimulatedBySoftware != true)),
           prev.verticalAccuracy.isFinite, prev.verticalAccuracy > 0,
           location.verticalAccuracy.isFinite, location.verticalAccuracy > 0 {
            if fixed {
                observeGrowth(from: prev, to: location)
            } else {
                // Motion releases its lock on this flag, so it keeps the strict consecutive rule.
                increases = location.verticalAccuracy > prev.verticalAccuracy + 0.05 ? increases + 1 : 0
            }
        } else {
            restart()
        }
    }

    private mutating func observeGrowth(from prev: LiveLocationTelemetry, to location: LiveLocationTelemetry) {
        let vertical = location.verticalAccuracy
        let peak = peakVertical ?? prev.verticalAccuracy
        if vertical > peak + 0.05 {
            increases += 1
            peakVertical = vertical
            lastIncrease = location.timestamp
        } else if vertical < peak * Self.recoveredShare {
            restart()
            peakVertical = vertical
        } else if let lastIncrease, location.timestamp.timeIntervalSince(lastIncrease) >= Self.plateauLimit {
            increases = 0
            peakVertical = vertical
            self.lastIncrease = nil
        } else {
            peakVertical = peak
        }
        for horizontal in [prev.horizontalAccuracy, location.horizontalAccuracy] where horizontal.isFinite && horizontal > 0 {
            bestHorizontal = min(bestHorizontal ?? horizontal, horizontal)
        }
        bestVertical = min(bestVertical ?? prev.verticalAccuracy, vertical)
    }

    private mutating func restart() {
        increases = 0
        peakVertical = nil
        lastIncrease = nil
        bestHorizontal = nil
        bestVertical = nil
    }
}

/// Compare two subsequent measurements with the estimates at the time of a nudge.
/// Changes smaller than 10% or conflicting changes are inconclusive.
struct LocationDriftObservation {
    enum Outcome: String {
        case improved, unchanged, worsened
        case sourceChanged = "source_changed"
        case insufficient = "insufficient_samples"
    }

    private let attempt: Int
    private let horizontal: Double
    private let vertical: Double
    let deadline: TimeInterval
    private var appliedAt: TimeInterval?
    private var first: Outcome?

    init(fix: LocationFixAssessment, attempt: Int, now: TimeInterval) {
        self.attempt = attempt
        horizontal = fix.horizontal
        vertical = fix.vertical
        deadline = now + 60
    }

    func resultFields(_ outcome: Outcome) -> [String: Any] {
        ["attempt": attempt, "drift_nudge_outcome": outcome.rawValue]
    }

    mutating func markApplied(at now: TimeInterval) {
        appliedAt = now
    }

    mutating func observe(_ fix: LocationFixAssessment, now: TimeInterval) -> Outcome? {
        if now >= deadline { return .insufficient }
        guard let appliedAt, fix.fresh, now - fix.age >= appliedAt else { return nil }
        if fix.accessory == false || fix.simulated == true { return .sourceChanged }
        guard fix.accessory == true, fix.subscribed, fix.hasAcknowledgement,
              fix.horizontal.isFinite, fix.horizontal > 0, fix.vertical.isFinite, fix.vertical > 0 else { return nil }
        let horizontalRatio = fix.horizontal / horizontal
        let verticalRatio = fix.vertical / vertical
        let improved = min(horizontalRatio, verticalRatio) < 0.9
        let worsened = max(horizontalRatio, verticalRatio) > 1.1
        let outcome: Outcome
        if improved == worsened { outcome = .unchanged }
        else if improved { outcome = .improved }
        else { outcome = .worsened }
        if let first { return first == outcome ? outcome : .unchanged }
        first = outcome
        return nil
    }
}

/// Evidence about a fixed target, independent of the motion gate and packet counters.
struct LocationEvidence {
    static let deviationContinuityLimit: TimeInterval = 60
    static let referenceLifetime: TimeInterval = 300

    private var reference: LiveLocationTelemetry?
    private(set) var confirmedTarget = false
    private(set) var referenceStatus = "unavailable"
    /// The last reading of a departure that was established before the link was reset.
    private var carriedDeparture: Date?
    private var firstOutside: Date?
    private var previousOutside: Date?
    private var outsideAccessory: Bool?
    private var firstNearReference: Date?
    private(set) var outsideStreak = 0
    private(set) var deviceStreak = 0
    private var firstFarDevice: Date?
    private var previousFarDevice: Date?
    private(set) var farNonAccessoryStreak = 0
    private(set) var baselineRelation = "unknown"
    private(set) var position = "unknown"
    private(set) var notice: LocationNotice?

    // An independent device streak can require a fresh pair even with no link.
    // Only linked readings can establish an off-target position or a snapback.
    var sustainedDeviation: Bool {
        if position == "outside_target" { return true }
        guard outsideStreak == 0, let firstFarDevice, let previousFarDevice else { return false }
        return previousFarDevice.timeIntervalSince(firstFarDevice) >= 1
    }

    mutating func start(reference: LiveLocationTelemetry?, at now: Date) {
        self = Self()
        if let reference, reference.isSimulatedBySoftware == false,
           reference.isUsableDeviceFix(at: now, maximumAge: 15) {
            self.reference = reference
            self.referenceStatus = "valid"
        }
    }

    /// Until the target is confirmed, a device reading still shows where the device really is.
    /// This covers a session that started before the first reading arrived.
    mutating func adoptReference(_ fix: LiveLocationTelemetry, at now: Date) -> Bool {
        guard !confirmedTarget, fix.isSimulatedBySoftware == false,
              fix.isUsableDeviceFix(at: now, maximumAge: 15) else { return false }
        reference = fix
        referenceStatus = "valid"
        return true
    }

    mutating func resetWindow(discardReference: Bool = false, preserveConfirmedTarget: Bool = false) {
        let retainedRef = discardReference ? nil : reference
        let retainedConfirmed = !discardReference && preserveConfirmedTarget && confirmedTarget
        // A reconnect is not evidence of a return, so it must not withdraw a departure.
        let departure = retainedConfirmed ? (position == "outside_target" ? previousOutside : carriedDeparture) : nil
        let retainedRefStatus: String
        if discardReference {
            retainedRefStatus = "unavailable"
        } else if retainedRef != nil {
            retainedRefStatus = "valid"
        } else {
            retainedRefStatus = referenceStatus == "expired" ? "expired" : "unavailable"
        }
        self = Self()
        reference = retainedRef
        confirmedTarget = retainedConfirmed
        carriedDeparture = departure
        referenceStatus = retainedRefStatus
    }

    mutating func breakStreak() {
        firstFarDevice = nil
        previousFarDevice = nil
        farNonAccessoryStreak = 0
        breakLinkedStreak()
    }

    private mutating func breakLinkedStreak() {
        if position == "outside_target" || position == "checking_deviation" {
            position = "unknown"
            notice = nil
            baselineRelation = "unknown"
        }
        firstOutside = nil
        firstNearReference = nil
        previousOutside = nil
        outsideAccessory = nil
        outsideStreak = 0
        deviceStreak = 0
    }

    mutating func confirmTarget() { confirmedTarget = true }

    mutating func observe(_ fix: LocationFixAssessment, location: LiveLocationTelemetry,
                          confirmed: Bool, silenceLimit: TimeInterval, now: Date) {
        guard fix.distance.isFinite, fix.distance >= 0 else {
            breakStreak()
            position = "unknown"
            baselineRelation = "unknown"
            notice = .unusable
            return
        }
        let close = fix.distance < fix.tolerance
        position = close ? "near_target" : "uncertain"
        baselineRelation = "unknown"
        notice = nil
        if confirmed { confirmedTarget = true }
        if close { carriedDeparture = nil }
        guard fix.fixed, fix.fresh else {
            breakStreak()
            return
        }
        // Count system observations even when the link is down. This counter
        // never grants a lock or decides whether the device returned to its baseline.
        let time = location.timestamp
        let clearlyOutside = fix.horizontal.isFinite && fix.horizontal >= 0
            && fix.distance > fix.tolerance + fix.horizontal
        let distantDevice = confirmedTarget && fix.accessory == false && fix.simulated == false && clearlyOutside
        if distantDevice {
            let gap = previousFarDevice.map { time.timeIntervalSince($0) } ?? 0
            if gap <= 0 || gap >= Self.deviationContinuityLimit {
                firstFarDevice = time
                farNonAccessoryStreak = 0
            }
            farNonAccessoryStreak += 1
            previousFarDevice = time
        } else {
            firstFarDevice = nil
            previousFarDevice = nil
            farNonAccessoryStreak = 0
        }
        guard fix.subscribed, fix.hasAcknowledgement else {
            breakLinkedStreak()
            return
        }
        guard let accessory = fix.accessory, fix.simulated != true else {
            breakStreak()
            notice = .unknownSource
            return
        }
        // A coarse device fix may still exclude the entire target area. It cannot
        // confirm the target or establish that the device returned to its baseline.
        guard !fix.lowAccuracy || distantDevice else {
            breakStreak()
            notice = .lowAccuracy
            return
        }
        if close {
            breakStreak()
            if !accessory { notice = .deviceSource }
            else if fix.frozen { notice = .verticalTrend }
            return
        }
        guard confirmedTarget, clearlyOutside else {
            breakStreak()
            notice = accessory || confirmedTarget ? .checkingDeviation : .deviceSource
            return
        }

        let deviationGapLimit = fix.fixed ? max(Self.deviationContinuityLimit, silenceLimit) : silenceLimit
        if let previousOutside {
            let gap = time.timeIntervalSince(previousOutside)
            if gap <= 0 || gap >= deviationGapLimit || outsideAccessory != accessory { breakLinkedStreak() }
        }
        previousOutside = time
        outsideAccessory = accessory
        outsideStreak += 1
        if firstOutside == nil { firstOutside = time }
        let resumed = !accessory && carriedDeparture.map {
            (0..<Self.deviationContinuityLimit).contains(time.timeIntervalSince($0))
        } == true
        let sustained = resumed || time.timeIntervalSince(firstOutside ?? time) >= 1
        position = sustained ? "outside_target" : "checking_deviation"
        notice = sustained ? .outsideTarget : .checkingDeviation

        guard !accessory, fix.simulated == false else {
            firstNearReference = nil
            deviceStreak = 0
            return
        }
        deviceStreak += 1
        guard !fix.lowAccuracy else {
            firstNearReference = nil
            return
        }
        guard let reference, reference.isUsableDeviceFix(at: now, maximumAge: Self.referenceLifetime) else {
            if self.reference != nil { referenceStatus = "expired" }
            self.reference = nil
            firstNearReference = nil
            return
        }
        let separation = RouteGeometry.distanceMeters(
            lat1: reference.latitude, lon1: reference.longitude,
            lat2: location.latitude, lon2: location.longitude
        )
        // Triangle inequality gives a lower bound on the separation of the two targets.
        guard separation + fix.horizontal + reference.horizontalAccuracy <= fix.tolerance,
              fix.distance - separation > 2 * fix.tolerance else {
            baselineRelation = separation > fix.tolerance + fix.horizontal + reference.horizontalAccuracy ? "far" : "unknown"
            firstNearReference = nil
            return
        }
        baselineRelation = "near"
        if let firstNearReference {
            if sustained && time.timeIntervalSince(firstNearReference) >= 1 { notice = .nearBaseline }
        } else {
            firstNearReference = time
        }
    }
}

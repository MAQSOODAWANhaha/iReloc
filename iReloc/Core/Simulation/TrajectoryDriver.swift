import CoreLocation
import Foundation

// MARK: - Realistic Kinematic Trajectory Driver (Background-Safe, Monotonic Clock)

/// Thread-safe kinematic simulator evaluated directly on `AccessoryLocationSession`'s background
/// NMEA tick loop using monotonic time. Produces smooth speed waves, look-ahead turn deceleration,
/// physically bounded acceleration, and subtle perpendicular GPS meander with zero main-thread timers.
public final class TrajectoryDriver: @unchecked Sendable {
    private let lock = NSLock()

    private let points: [RoutePoint]
    private let segmentLengths: [Double]
    private let cumulativeDistances: [Double]
    private let segmentBearings: [Double]
    private let vertexTurnAngles: [Double]
    public let totalDistanceMeters: Double
    private let isClosedCircuit: Bool

    private var preset: RouteTransportPreset
    private var baseSpeedMps: Double
    private var loopMode: RouteLoopMode
    private var realisticMotionEnabled: Bool
    private var targetTotalDistanceMeters: Double?
    private var targetLaps: Int?
    private var briefStopsEnabled: Bool
    private var briefStopRemainingSeconds: TimeInterval = 0.0
    private var nextBriefStopAtCumulativeMeters: Double?
    private var isPaused: Bool = false
    private var isWaitingForStartLock: Bool
    private var isCompleted: Bool = false
    private var isReversing: Bool = false
    private var lapCount: Int = 1

    private var distanceAlongPath: Double = 0.0
    private var cumulativeTraveledMeters: Double = 0.0
    private var currentSpeedMps: Double = 0.0
    private var lastAdvanceTime: TimeInterval?
    private var elapsedMovingTime: TimeInterval = 0.0
    private var paceRandomWalk: Double = 0.0
    private var lateralOffsetMeters: Double = 0.0
    private var altitudeNoiseMeters: Double = 0.0
    private var lastEmittedLocation: TargetLocation

    public init?(
        points: [RoutePoint],
        preset: RouteTransportPreset,
        speedMetersPerSecond: Double,
        loopMode: RouteLoopMode,
        realisticMotionEnabled: Bool = true,
        waitForStartLock: Bool = true,
        initialProgress: Double = 0.0,
        targetTotalDistanceMeters: Double? = nil,
        targetLaps: Int? = nil,
        briefStopsEnabled: Bool = false
    ) {
        // Deduplicate tiny zero-length segments while preserving endpoints.
        var cleaned: [RoutePoint] = []
        cleaned.reserveCapacity(points.count)
        for pt in points {
            if let prev = cleaned.last, RouteGeometry.distanceMeters(from: prev, to: pt) < 0.25 {
                continue
            }
            cleaned.append(pt)
        }
        guard cleaned.count >= 2 else { return nil }

        let segCount = cleaned.count - 1
        var lengths = [Double](repeating: 0, count: segCount)
        var cumulative = [Double](repeating: 0, count: cleaned.count)
        var bearings = [Double](repeating: 0, count: segCount)

        var running = 0.0
        for i in 0..<segCount {
            let len = RouteGeometry.distanceMeters(from: cleaned[i], to: cleaned[i + 1])
            lengths[i] = len
            running += len
            cumulative[i + 1] = running
            bearings[i] = RouteGeometry.bearingDegrees(from: cleaned[i], to: cleaned[i + 1])
        }
        guard running > 0.5 else { return nil }

        var turns = [Double](repeating: 0, count: cleaned.count)
        if cleaned.count >= 3 {
            for i in 1..<(cleaned.count - 1) {
                turns[i] = RouteGeometry.turnAngleDegrees(from: bearings[i - 1], to: bearings[i])
            }
        }

        let startEndGap = RouteGeometry.distanceMeters(from: cleaned.first!, to: cleaned.last!)
        let closedCircuit = startEndGap <= 30.0
        if closedCircuit, bearings.count >= 2 {
            let wrapTurn = RouteGeometry.turnAngleDegrees(from: bearings[bearings.count - 1], to: bearings[0])
            turns[0] = wrapTurn
            turns[cleaned.count - 1] = wrapTurn
        }
        self.points = cleaned
        self.segmentLengths = lengths
        self.cumulativeDistances = cumulative
        self.segmentBearings = bearings
        self.vertexTurnAngles = turns
        self.totalDistanceMeters = running
        self.isClosedCircuit = closedCircuit

        self.preset = preset
        let safeSpeed = speedMetersPerSecond.isFinite ? speedMetersPerSecond : preset.defaultSpeedMps
        self.baseSpeedMps = max(0.3, min(50.0, safeSpeed))
        self.loopMode = loopMode
        self.realisticMotionEnabled = realisticMotionEnabled
        self.targetTotalDistanceMeters = targetTotalDistanceMeters.flatMap { $0 >= 10.0 ? $0 : nil }
        self.targetLaps = targetLaps.flatMap { $0 >= 1 ? $0 : nil }
        self.briefStopsEnabled = briefStopsEnabled
        self.isWaitingForStartLock = waitForStartLock

        let clampedStart = min(0.95, max(0.0, initialProgress))
        let startDist = clampedStart * running
        self.distanceAlongPath = startDist

        if briefStopsEnabled {
            self.nextBriefStopAtCumulativeMeters = Self.nextBriefStopInterval(for: preset)
        }

        // Compute exact initial location at `startDist`.
        var lo = 0
        var hi = lengths.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if cumulative[mid] <= startDist {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        let segIdx = min(lengths.count - 1, max(0, lo))
        let segLen = lengths[segIdx]
        let frac = segLen > 1e-6 ? min(1.0, max(0.0, (startDist - cumulative[segIdx]) / segLen)) : 0.0
        let a = cleaned[segIdx]
        let b = cleaned[segIdx + 1]
        self.lastEmittedLocation = TargetLocation(
            latitude: a.latitude + (b.latitude - a.latitude) * frac,
            longitude: a.longitude + (b.longitude - a.longitude) * frac,
            altitude: a.altitude + (b.altitude - a.altitude) * frac,
            speedKnots: 0.0,
            courseDegrees: 0.0
        )
    }

    private static func nextBriefStopInterval(for preset: RouteTransportPreset) -> Double {
        switch preset {
        case .walking: return Double.random(in: 220...420)
        case .running: return Double.random(in: 500...950)
        case .cycling: return Double.random(in: 650...1300)
        case .driving: return Double.random(in: 700...1600)
        }
    }

    private static func briefStopDuration(for preset: RouteTransportPreset) -> TimeInterval {
        switch preset {
        case .walking: return Double.random(in: 4.0...9.0)
        case .running: return Double.random(in: 3.0...7.0)
        case .cycling: return Double.random(in: 5.0...12.0)
        case .driving: return Double.random(in: 7.0...16.0)
        }
    }

    public func currentTargetLocation() -> TargetLocation {
        lock.lock()
        defer { lock.unlock() }
        return lastEmittedLocation
    }

    public func initialProgress() -> TrajectoryProgress {
        lock.lock()
        defer { lock.unlock() }
        let sample = sampleAtDistanceLocked(distanceAlongPath, reversing: isReversing)
        return makeProgressLocked(location: lastEmittedLocation, bearing: sample.bearing)
    }

    public func isWaitingForLock() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isWaitingForStartLock
    }

    @discardableResult
    public func releaseStartLock(atMonotonicTime now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if isWaitingForStartLock {
            isWaitingForStartLock = false
            lastAdvanceTime = now
            return true
        }
        return false
    }

    /// Holds trajectory progression in place if system CoreLocation stops accepting external NMEA
    /// (e.g. `CLNmeaScreener` rejection or dead-reckoning stall) until lock is genuinely re-confirmed.
    @discardableResult
    public func holdForRelock() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isCompleted else { return false }
        let changed = !isWaitingForStartLock
        isWaitingForStartLock = true
        currentSpeedMps = 0.0
        return changed
    }

    public func setPaused(_ paused: Bool, atMonotonicTime now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.lock()
        isPaused = paused
        if !paused {
            lastAdvanceTime = now
        } else {
            currentSpeedMps = 0.0
        }
        lock.unlock()
    }

    public func setTargetSpeed(_ mps: Double) {
        guard mps.isFinite else { return }
        lock.lock()
        baseSpeedMps = max(0.3, min(50.0, mps))
        lock.unlock()
    }

    public func setPreset(_ newPreset: RouteTransportPreset) {
        lock.lock()
        preset = newPreset
        lock.unlock()
    }

    public func setLoopMode(_ newMode: RouteLoopMode) {
        lock.lock()
        loopMode = newMode
        if newMode != .once && isCompleted {
            let hitDistGoal = targetTotalDistanceMeters.map { cumulativeTraveledMeters >= $0 } ?? false
            let hitLapGoal = targetLaps.map { lapCount >= $0 } ?? false
            if !hitDistGoal && !hitLapGoal {
                isCompleted = false
                lastAdvanceTime = ProcessInfo.processInfo.systemUptime
            }
        }
        lock.unlock()
    }

    public func setRealisticMotionEnabled(_ enabled: Bool) {
        lock.lock()
        realisticMotionEnabled = enabled
        if !enabled {
            lateralOffsetMeters = 0.0
            altitudeNoiseMeters = 0.0
            paceRandomWalk = 0.0
        }
        lock.unlock()
    }

    public func setBriefStopsEnabled(_ enabled: Bool) {
        lock.lock()
        briefStopsEnabled = enabled
        if !enabled {
            briefStopRemainingSeconds = 0.0
            nextBriefStopAtCumulativeMeters = nil
        } else if nextBriefStopAtCumulativeMeters == nil {
            nextBriefStopAtCumulativeMeters = cumulativeTraveledMeters + Self.nextBriefStopInterval(for: preset)
        }
        lock.unlock()
    }

    /// Advances the trajectory smoothly to `now` (monotonic uptime seconds) and returns the next NMEA target.
    public func advance(toMonotonicTime now: TimeInterval, stationaryJitter: Bool) -> TrajectoryStep {
        lock.lock()
        defer { lock.unlock() }

        let dt: TimeInterval
        if let prev = lastAdvanceTime {
            dt = min(5.0, max(0.0, now - prev))
        } else {
            dt = 0.0
        }
        lastAdvanceTime = now

        var didTeleportLap = false

        if isWaitingForStartLock || isPaused || isCompleted {
            currentSpeedMps = 0.0
            let sample = sampleAtDistanceLocked(distanceAlongPath, reversing: isReversing)
            var loc = TargetLocation(
                latitude: sample.latitude,
                longitude: sample.longitude,
                altitude: sample.altitude,
                speedKnots: 0.0,
                courseDegrees: 0.0
            )
            if stationaryJitter {
                loc = CoordinateTransform.applyMicroJitter(to: loc)
            }
            lastEmittedLocation = loc
            let progress = makeProgressLocked(location: loc, bearing: sample.bearing)
            return TrajectoryStep(location: loc, progress: progress, didTeleportLap: false)
        }

        // Handle simulated brief stop (e.g. traffic light / crosswalk / water break).
        if briefStopRemainingSeconds > 0 {
            briefStopRemainingSeconds = max(0.0, briefStopRemainingSeconds - dt)
            currentSpeedMps = 0.0
            let sample = sampleAtDistanceLocked(distanceAlongPath, reversing: isReversing)
            var loc = TargetLocation(
                latitude: sample.latitude,
                longitude: sample.longitude,
                altitude: sample.altitude,
                speedKnots: 0.0,
                courseDegrees: 0.0
            )
            if stationaryJitter {
                loc = CoordinateTransform.applyMicroJitter(to: loc)
            }
            lastEmittedLocation = loc
            let progress = makeProgressLocked(location: loc, bearing: sample.bearing)
            return TrajectoryStep(location: loc, progress: progress, didTeleportLap: false)
        }

        // Compute realistic instantaneous target speed (pace wave + turn deceleration + endpoint braking).
        let targetSpeed = computeDesiredSpeedLocked(dt: dt)
        if dt > 0 {
            let maxDelta = preset.maxAccelerationMps2 * dt
            if targetSpeed > currentSpeedMps {
                currentSpeedMps = min(targetSpeed, currentSpeedMps + maxDelta)
            } else {
                currentSpeedMps = max(targetSpeed, currentSpeedMps - maxDelta * 1.4)
            }
            // Keep gentle minimum forward motion while actively moving so we never stall on a hairpin.
            currentSpeedMps = max(min(baseSpeedMps, 0.35), currentSpeedMps)
            elapsedMovingTime += dt
        } else if currentSpeedMps <= 0 {
            currentSpeedMps = realisticMotionEnabled ? min(baseSpeedMps, max(0.4, baseSpeedMps * 0.35)) : baseSpeedMps
        }

        var stepMeters = currentSpeedMps * dt
        var reachedGoalDistance = false
        if let goalDist = targetTotalDistanceMeters {
            let remainingGoal = goalDist - cumulativeTraveledMeters
            if remainingGoal <= 0.0 {
                stepMeters = 0.0
                reachedGoalDistance = true
            } else if stepMeters >= remainingGoal {
                stepMeters = remainingGoal
                reachedGoalDistance = true
            }
        }

        if stepMeters > 0 {
            var remainingStep = stepMeters
            var actualMovedMeters = 0.0
            var iterations = 0
            while remainingStep > 1e-9 && !isCompleted && iterations < 64 {
                iterations += 1
                if !isReversing {
                    let distToEnd = max(0.0, totalDistanceMeters - distanceAlongPath)
                    if remainingStep < distToEnd {
                        distanceAlongPath += remainingStep
                        actualMovedMeters += remainingStep
                        remainingStep = 0.0
                    } else {
                        actualMovedMeters += distToEnd
                        remainingStep -= distToEnd
                        switch loopMode {
                        case .once:
                            distanceAlongPath = totalDistanceMeters
                            currentSpeedMps = 0.0
                            isCompleted = true
                            remainingStep = 0.0
                        case .roundTrip:
                            distanceAlongPath = totalDistanceMeters
                            isReversing = true
                            currentSpeedMps *= 0.45
                        case .loop:
                            if let maxLaps = targetLaps, lapCount >= maxLaps {
                                distanceAlongPath = totalDistanceMeters
                                currentSpeedMps = 0.0
                                isCompleted = true
                                remainingStep = 0.0
                            } else {
                                distanceAlongPath = 0.0
                                lapCount += 1
                                if !isClosedCircuit {
                                    didTeleportLap = true
                                    currentSpeedMps *= 0.5
                                }
                            }
                        }
                    }
                } else {
                    let distToStart = max(0.0, distanceAlongPath)
                    if remainingStep < distToStart {
                        distanceAlongPath -= remainingStep
                        actualMovedMeters += remainingStep
                        remainingStep = 0.0
                    } else {
                        actualMovedMeters += distToStart
                        remainingStep -= distToStart
                        if loopMode == .once {
                            distanceAlongPath = 0.0
                            isReversing = false
                            currentSpeedMps = 0.0
                            isCompleted = true
                            remainingStep = 0.0
                        } else if let maxLaps = targetLaps, lapCount >= maxLaps {
                            distanceAlongPath = 0.0
                            isReversing = false
                            currentSpeedMps = 0.0
                            isCompleted = true
                            remainingStep = 0.0
                        } else {
                            distanceAlongPath = 0.0
                            isReversing = false
                            lapCount += 1
                            currentSpeedMps *= 0.45
                        }
                    }
                }
            }
            cumulativeTraveledMeters += actualMovedMeters
        }

        let movementSpeedMps = currentSpeedMps
        if reachedGoalDistance {
            currentSpeedMps = 0.0
            isCompleted = true
        } else if briefStopsEnabled && !isCompleted,
                  let nextStop = nextBriefStopAtCumulativeMeters,
                  cumulativeTraveledMeters >= nextStop {
            briefStopRemainingSeconds = Self.briefStopDuration(for: preset)
            nextBriefStopAtCumulativeMeters = cumulativeTraveledMeters + Self.nextBriefStopInterval(for: preset)
            currentSpeedMps = 0.0
        }

        let previousEmitted = lastEmittedLocation
        let sample = sampleAtDistanceLocked(distanceAlongPath, reversing: isReversing)
        var lat = sample.latitude
        var lon = sample.longitude
        var alt = sample.altitude

        if realisticMotionEnabled && !isCompleted {
            // Smooth perpendicular lateral GPS meander, gently damped in tight corners so curved
            // hand-drawn loops stay centered and never wobble outward against the turn tangent.
            let cornerCalm = upcomingTurnSpeedFactorLocked(lookAheadMeters: 12.0)
            let maxDrift = preset.lateralDriftMeters * cornerCalm
            let stepDrift = Double.random(in: -0.14...0.14) * max(0.4, min(1.5, dt)) * cornerCalm
            lateralOffsetMeters = max(-maxDrift, min(maxDrift, lateralOffsetMeters * 0.86 + stepDrift))
            let perpBearing = (sample.bearing + 90.0).truncatingRemainder(dividingBy: 360.0)
            let drifted = RouteGeometry.offset(
                latitude: lat,
                longitude: lon,
                meters: lateralOffsetMeters,
                bearingDegrees: perpBearing
            )
            lat = drifted.latitude
            lon = drifted.longitude

            let altStep = Double.random(in: -0.10...0.10)
            altitudeNoiseMeters = max(-0.35, min(0.35, altitudeNoiseMeters * 0.85 + altStep))
            alt = min(50_000.0, max(-500.0, alt + altitudeNoiseMeters))
        }

        // Derive emitted $GPRMC course & speed from actual geodesic displacement (prev -> cur)
        // whenever moving smoothly so $GPGGA position and $GPRMC velocity vector stay 100%
        // kinematically consistent for iOS locationd / CLNmeaScreener Kalman filtering.
        let prevPt = RoutePoint(
            latitude: previousEmitted.latitude,
            longitude: previousEmitted.longitude,
            altitude: previousEmitted.altitude
        )
        let curPt = RoutePoint(latitude: lat, longitude: lon, altitude: alt)
        let actualStepDist = RouteGeometry.distanceMeters(from: prevPt, to: curPt)
        let useDisplacementKinematics = !isCompleted && !didTeleportLap && dt > 0.05 && actualStepDist >= 0.25

        let emittedSpeedMps: Double
        let emittedCourse: Double
        if isCompleted {
            emittedSpeedMps = 0.0
            emittedCourse = 0.0
        } else if useDisplacementKinematics {
            emittedCourse = RouteGeometry.bearingDegrees(from: prevPt, to: curPt)
            let chordSpeedMps = actualStepDist / dt
            let refSpeed = max(currentSpeedMps, movementSpeedMps)
            let lowerBound = max(0.2, refSpeed * 0.75)
            let upperBound = max(lowerBound, min(baseSpeedMps * 1.35, refSpeed * 1.25))
            emittedSpeedMps = min(upperBound, max(lowerBound, chordSpeedMps))
        } else {
            emittedSpeedMps = currentSpeedMps
            emittedCourse = (currentSpeedMps * RouteGeometry.mpsToKnots < 0.05) ? 0.0 : sample.bearing
        }

        let emittedSpeedKnots = emittedSpeedMps * RouteGeometry.mpsToKnots
        let loc = TargetLocation(
            latitude: lat,
            longitude: lon,
            altitude: alt,
            speedKnots: emittedSpeedKnots,
            courseDegrees: emittedCourse
        )
        lastEmittedLocation = loc
        let displayBearing = useDisplacementKinematics ? emittedCourse : sample.bearing
        let progress = makeProgressLocked(location: loc, bearing: displayBearing)
        return TrajectoryStep(location: loc, progress: progress, didTeleportLap: didTeleportLap)
    }

    private func computeDesiredSpeedLocked(dt: TimeInterval) -> Double {
        guard realisticMotionEnabled else { return baseSpeedMps }

        // 1. Organic pace variation: smooth dual-harmonic wave + low-pass bounded random walk.
        let variance = preset.paceVarianceFraction
        if dt > 0 {
            let walkStep = Double.random(in: -0.025...0.025) * min(2.0, max(0.2, dt))
            paceRandomWalk = max(-variance * 0.6, min(variance * 0.6, paceRandomWalk * 0.92 + walkStep))
        }
        let harmonic = (sin(elapsedMovingTime * 0.21) * 0.6 + sin(elapsedMovingTime * 0.073 + 1.3) * 0.4) * variance * 0.55
        var factor = 1.0 + harmonic + paceRandomWalk

        // 2. Look-ahead turn deceleration.
        let lookAhead = min(45.0, max(8.0, baseSpeedMps * 3.0))
        let turnFactor = upcomingTurnSpeedFactorLocked(lookAheadMeters: lookAhead)
        factor *= turnFactor

        // 3. Smooth braking when approaching stop/turnaround or target total distance.
        var remainingToStop = isReversing ? distanceAlongPath : (totalDistanceMeters - distanceAlongPath)
        var shouldBrakeAtEnd = (loopMode == .once || loopMode == .roundTrip || !isClosedCircuit)
        if let maxLaps = targetLaps, lapCount >= maxLaps {
            shouldBrakeAtEnd = true
        }
        if let goalDist = targetTotalDistanceMeters {
            let remainingGoal = max(0.0, goalDist - cumulativeTraveledMeters)
            if !shouldBrakeAtEnd || remainingGoal < remainingToStop {
                remainingToStop = remainingGoal
                shouldBrakeAtEnd = true
            }
        }
        let brakeZone = min(30.0, max(6.0, baseSpeedMps * 2.5))
        if shouldBrakeAtEnd, remainingToStop < brakeZone {
            let ratio = max(0.0, min(1.0, remainingToStop / brakeZone))
            let brakeFactor = 0.35 + 0.65 * sqrt(ratio)
            factor = min(factor, brakeFactor)
        }

        return max(0.35, baseSpeedMps * factor)
    }

    private func upcomingTurnSpeedFactorLocked(lookAheadMeters: Double) -> Double {
        guard points.count >= 3, lookAheadMeters > 0 else { return 1.0 }
        let floorFactor = preset.sharpTurnSpeedFactor
        var minFactor = 1.0

        if !isReversing {
            let startTarget = distanceAlongPath - 3.0
            let windowEnd = distanceAlongPath + lookAheadMeters
            // Binary search for the first vertex with cumulativeDistances[idx] >= startTarget.
            var lo = 1
            var hi = points.count - 1
            while lo < hi {
                let mid = (lo + hi) / 2
                if cumulativeDistances[mid] < startTarget {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
            if lo < points.count - 1 {
                for idx in lo..<(points.count - 1) {
                    let d = cumulativeDistances[idx]
                    if d > windowEnd { break }
                    let angle = vertexTurnAngles[idx]
                    if angle <= 18.0 { continue }
                    let proximity = 1.0 - max(0.0, d - distanceAlongPath) / lookAheadMeters
                    let severity = min(1.0, (angle - 18.0) / 77.0) // 18° -> 0, 95°+ -> 1
                    let turnMult = 1.0 - (1.0 - floorFactor) * severity * (0.45 + 0.55 * proximity)
                    minFactor = min(minFactor, turnMult)
                }
            }
            if loopMode == .loop && isClosedCircuit && windowEnd > totalDistanceMeters {
                let wrapOverflow = windowEnd - totalDistanceMeters
                for idx in 0..<(points.count - 1) {
                    let dWrapped = cumulativeDistances[idx]
                    if dWrapped > wrapOverflow { break }
                    let angle = vertexTurnAngles[idx]
                    if angle <= 18.0 { continue }
                    let distAhead = (totalDistanceMeters - distanceAlongPath) + dWrapped
                    let proximity = 1.0 - max(0.0, distAhead) / lookAheadMeters
                    let severity = min(1.0, (angle - 18.0) / 77.0)
                    let turnMult = 1.0 - (1.0 - floorFactor) * severity * (0.45 + 0.55 * proximity)
                    minFactor = min(minFactor, turnMult)
                }
            }
        } else {
            let startTarget = distanceAlongPath + 3.0
            let windowStart = distanceAlongPath - lookAheadMeters
            // Binary search for the last vertex with cumulativeDistances[idx] <= startTarget.
            var lo = 0
            var hi = points.count - 2
            while lo < hi {
                let mid = (lo + hi + 1) / 2
                if cumulativeDistances[mid] <= startTarget {
                    lo = mid
                } else {
                    hi = mid - 1
                }
            }
            if lo >= 1 && cumulativeDistances[lo] <= startTarget {
                for idx in stride(from: lo, through: 1, by: -1) {
                    let d = cumulativeDistances[idx]
                    if d < windowStart { break }
                    let angle = vertexTurnAngles[idx]
                    if angle <= 18.0 { continue }
                    let proximity = 1.0 - max(0.0, distanceAlongPath - d) / lookAheadMeters
                    let severity = min(1.0, (angle - 18.0) / 77.0)
                    let turnMult = 1.0 - (1.0 - floorFactor) * severity * (0.45 + 0.55 * proximity)
                    minFactor = min(minFactor, turnMult)
                }
            }
        }
        return minFactor
    }

    private func sampleAtDistanceLocked(
        _ distance: Double,
        reversing: Bool
    ) -> (latitude: Double, longitude: Double, altitude: Double, bearing: Double) {
        let clamped = min(totalDistanceMeters, max(0.0, distance))

        // Binary search cumulativeDistances for active segment.
        var lo = 0
        var hi = segmentLengths.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if cumulativeDistances[mid] <= clamped {
                lo = mid
            } else {
                hi = mid - 1
            }
        }

        let segIdx = min(segmentLengths.count - 1, max(0, lo))
        let segLen = segmentLengths[segIdx]
        let localDist = clamped - cumulativeDistances[segIdx]
        let t = segLen > 1e-6 ? min(1.0, max(0.0, localDist / segLen)) : 0.0

        let a = points[segIdx]
        let b = points[segIdx + 1]
        let lat = a.latitude + (b.latitude - a.latitude) * t
        let lon = a.longitude + (b.longitude - a.longitude) * t
        let alt = a.altitude + (b.altitude - a.altitude) * t
        let forwardBearing = segmentBearings[segIdx]
        let bearing = reversing ? (forwardBearing + 180.0).truncatingRemainder(dividingBy: 360.0) : forwardBearing
        return (lat, lon, alt, bearing)
    }

    private func makeProgressLocked(location: TargetLocation, bearing: Double) -> TrajectoryProgress {
        let ratio: Double
        if let goalDist = targetTotalDistanceMeters, goalDist > 0 {
            ratio = min(1.0, max(0.0, cumulativeTraveledMeters / goalDist))
        } else if let maxLaps = targetLaps, maxLaps > 0, loopMode != .once {
            let lapFrac: Double
            if loopMode == .roundTrip {
                let legProgress = totalDistanceMeters > 0 ? min(1.0, max(0.0, distanceAlongPath / totalDistanceMeters)) : 0.0
                lapFrac = isReversing ? (0.5 + 0.5 * (1.0 - legProgress)) : (0.5 * legProgress)
            } else {
                lapFrac = totalDistanceMeters > 0 ? min(1.0, max(0.0, distanceAlongPath / totalDistanceMeters)) : 0.0
            }
            let overall = isCompleted ? 1.0 : ((Double(max(0, lapCount - 1)) + lapFrac) / Double(maxLaps))
            ratio = min(1.0, max(0.0, overall))
        } else {
            ratio = totalDistanceMeters > 0 ? min(1.0, max(0.0, distanceAlongPath / totalDistanceMeters)) : 0.0
        }
        return TrajectoryProgress(
            currentLocation: location,
            traveledMeters: distanceAlongPath,
            cumulativeTraveledMeters: cumulativeTraveledMeters,
            totalDistanceMeters: totalDistanceMeters,
            targetTotalDistanceMeters: targetTotalDistanceMeters,
            targetLaps: targetLaps,
            progress: ratio,
            currentSpeedMps: currentSpeedMps,
            bearingDegrees: bearing,
            lapCount: lapCount,
            isPaused: isPaused,
            isBriefStopping: briefStopRemainingSeconds > 0,
            isWaitingForStartLock: isWaitingForStartLock,
            isCompleted: isCompleted,
            isReversing: isReversing
        )
    }
}

import Foundation
import Network

/// The path available to the app. This does not identify a Wi-Fi network or the user's radio settings.
enum DiagnosticNetwork: String, Sendable {
    case unknown, offline, wifi, cellular, wired, other
    case requiresConnection = "requires_connection"
    case wifiCellular = "wifi_cellular"

    init(_ path: NWPath) {
        switch path.status {
        case .unsatisfied: self = .offline
        case .requiresConnection: self = .requiresConnection
        case .satisfied:
            let wifi = path.usesInterfaceType(.wifi)
            let cellular = path.usesInterfaceType(.cellular)
            if wifi && cellular { self = .wifiCellular }
            else if wifi { self = .wifi }
            else if cellular { self = .cellular }
            else if path.usesInterfaceType(.wiredEthernet) { self = .wired }
            else { self = .other }
        @unknown default: self = .unknown
        }
    }
}

/// A fixed sample selects its detail once, before either live delivery or history buffering.
enum LocationDiagnosticDetail {
    case heartbeat, sample, transition, recovery, lifecycle, action, full

    static func event(_ name: String, fixed: Bool, hasRecoveryResult: Bool) -> Self {
        guard fixed else { return .full }
        switch name {
        case "location_recovery_result", "auto_lock_reconnect", "location_stall_recovery": return .recovery
        case "app_foreground", "app_background", "session_ended", "session_stop_requested": return .lifecycle
        case "location_loss_notified", "location_silence_notified", "keepalive_background_session",
             "keepalive_location_pulsed": return .action
        case "refresh_required", "location_observation_advisory": return hasRecoveryResult ? .action : .full
        case "accessory_location_confirmed", "accessory_lock_lost", "location_quality_degraded",
             "location_quality_recovered", "location_update_silent": return .transition
        default: return .full
        }
    }
}

extension LocationFixAssessment {
    var sourceLabel: String {
        Self.sourceLabel(accessory: accessory, simulated: simulated)
    }

    static func sourceLabel(accessory: Bool?, simulated: Bool?) -> String {
        if simulated == true { return "simulated" }
        guard let accessory else { return "unknown" }
        return accessory ? "accessory" : "non_accessory"
    }

    var qualityLabel: String {
        if lowAccuracy { return "low_accuracy" }
        return frozen ? "vertical_trend" : "nominal"
    }

    var fields: [String: Any] { measurementFields(detail: fixed ? .transition : .full) }

    func measurementFields(detail: LocationDiagnosticDetail) -> [String: Any] {
        var result: [String: Any] = [
            "is_accessory": accessory as Any? ?? NSNull(),
            "is_subscribed": subscribed, "has_ack": hasAcknowledgement
        ]
        if detail != .heartbeat || simulated != false {
            result["is_simulated"] = simulated as Any? ?? NSNull()
        }
        if detail == .full || detail == .transition {
            result["is_fresh"] = fresh
            result["target_range"] = range.rawValue
            if detail == .full { result["is_frozen"] = frozen }
            if detail == .full || increases > 0 { result["vert_increases"] = increases }
        }
        if detail == .full || lowAccuracy { result["is_low_accuracy"] = lowAccuracy }
        if tolerance.isFinite, detail == .full || lowAccuracy || distance >= tolerance {
            result["max_distance_m"] = (tolerance * 100).rounded() / 100
        }
        for (key, value) in [
            ("accuracy_m", horizontal), ("vert_acc_m", vertical), ("fix_age_s", age),
            ("distance_m", distance)
        ] where value.isFinite {
            result[key] = (value * 100).rounded() / 100
        }
        return result
    }
}

/// Per-session counters and sampling. All mutations happen on the view model's main actor.
struct LocationSessionDiagnostics {
    private struct SampleTiming {
        let callback: Int
        let receivedAt: TimeInterval
        let processedAt: TimeInterval
    }

    private struct SourceSpan {
        let accessory: Bool
        let start: TimeInterval
        let last: TimeInterval
        let deadline: TimeInterval

        var duration: Double { ((last - start) * 1000).rounded() / 1000 }
    }

    // A physical restart can span several subscription and target windows.
    private struct RestartEvidence {
        var appliedAt: TimeInterval?
        var deadline: TimeInterval?
        var latestEarlyReceipt: TimeInterval?
        var windowGapMS: Int?
        var lastRejectedSource: String?
    }

    private(set) var network: DiagnosticNetwork = .unknown
    private(set) var sessionID: UUID?
    private(set) var recoverySessionID: UUID?
    private var startedAt: TimeInterval = 0
    private var servicesRestoredAt: TimeInterval?
    private var subscribedAt: TimeInterval?
    private var firstAccessoryAt: TimeInterval?
    private var confirmedAt: TimeInterval?
    private var targetChangedAt: TimeInterval?
    private var sourceSpan: SourceSpan?
    private var bestHorizontal: Double?
    private var bestVertical: Double?
    private var lastCallback: TimeInterval?
    private var lastAccepted: SampleTiming?
    private var lastMatch: SampleTiming?
    private var lastMatchAge: TimeInterval = 0
    private var lastConfirmedCallback: SampleTiming?
    private var lastFix: LocationFixAssessment?
    private var previousObservation: (fix: LocationFixAssessment, measuredAt: TimeInterval)?
    // Display and passive observation may use a reading from the previous window.
    // Confirmation, deviation streaks and recovery diagnostics only use lastFix.
    private var latestObservedFix: LocationFixAssessment? { lastFix ?? previousObservation?.fix }
    private var latestMeasurementTime: TimeInterval? {
        if let lastFix, let lastAccepted { return lastAccepted.processedAt - lastFix.age }
        return previousObservation?.measuredAt
    }
    private var beforeWindowGapMS: Int?
    private var restartEvidence: RestartEvidence?
    private var windowRevision = 0
    private var callbackCount = 0
    private var deliveryDelay: TimeInterval?
    private var deliveryCount = 0
    private var movement = "unknown"
    private(set) var initialReason: String?
    private var evidence = LocationEvidence()
    private var history = LocationSampleHistory()
    private var recoveryCount = 0
    private(set) var activeRecovery: Int?
    private(set) var fixed = false
    private var stoppedAt: TimeInterval?
    private var lastSubscriptionGap: TimeInterval?
    private var lastSample: TimeInterval?
    private var lastReportedCadence: (interval: TimeInterval?, threshold: TimeInterval)?
    private var awaitingForegroundFixSince: TimeInterval?
    private var lastReason: LocationFixAssessment.Reason?
    private var lastAccessory: Bool?
    private var lastSimulated: Bool?
    private var lastLowAccuracy = false
    private var samples = 0
    private var ignored: [LocationObservationWindow.Rejection: Int] = [:]
    private var revision = 0
    private(set) var confirmations = 0
    private(set) var losses = 0
    private(set) var hasHistoricalConfirmation = false
    private(set) var lastHistoricalMatchAt: TimeInterval?
    private(set) var lastHistoricalDistanceMeters: Double?
    private(set) var lastHistoricalAccuracyMeters: Double?
    private(set) var lastMatchWallClockDate: Date?
    private var lastVerticalRisk = false
    private var referenceExpiresAt: TimeInterval?

    mutating func start(_ id: UUID, now: TimeInterval = LocationDiagnosticClock.now,
                        fixed: Bool = false, reference: LiveLocationTelemetry? = nil, at date: Date = Date()) {
        let currentNetwork = network
        self = Self()
        network = currentNetwork
        sessionID = id
        startedAt = now
        self.fixed = fixed
        if fixed {
            evidence.start(reference: reference, at: date)
            if evidence.referenceStatus == "valid", let reference {
                referenceExpiresAt = now + LocationEvidence.referenceLifetime - date.timeIntervalSince(reference.timestamp)
            }
        }
    }

    /// Returns true when the reading became the reference point for this target.
    @discardableResult
    mutating func adoptReference(_ fix: LiveLocationTelemetry, at date: Date = Date(),
                                 now: TimeInterval = LocationDiagnosticClock.now) -> Bool {
        guard sessionID != nil, fixed, !hasHistoricalConfirmation,
              evidence.adoptReference(fix, at: date) else { return false }
        referenceExpiresAt = now + LocationEvidence.referenceLifetime - date.timeIntervalSince(fix.timestamp)
        return true
    }

    /// Consecutive linked readings exclude the target that was confirmed before.
    func hasLeftTarget(silenceLimit: TimeInterval, now: TimeInterval = LocationDiagnosticClock.now) -> Bool {
        fixed && evidence.position == "outside_target" && callbackStatus(silenceLimit, now) == "recent"
    }

    mutating func end(willRecover: Bool) {
        recoverySessionID = willRecover ? sessionID : nil
        sessionID = nil
        evidence = LocationEvidence()
        history = LocationSampleHistory()
        fixed = false
    }

    mutating func finishRecovery() {
        recoverySessionID = nil
    }

    mutating func beginRecoveryAttempt() -> Int {
        recoveryCount += 1
        activeRecovery = recoveryCount
        return recoveryCount
    }

    mutating func finishRecoveryAttempt(_ result: RecoveryResult) -> [String: Any]? {
        guard let attempt = activeRecovery else { return nil }
        activeRecovery = nil
        return ["recovery_attempt": attempt, "recovery_result": result.rawValue]
    }

    enum RecoveryResult: String, CaseIterable {
        case restored, timeout, cancelled, superseded, restricted
    }

    /// The transport may finish asynchronous cleanup after the next session starts.
    /// Keep that evidence with the original run and drop all other late callbacks.
    func transportEvent(_ event: ProtocolEvent, from id: UUID) -> ProtocolEvent? {
        guard id == sessionID || event.name == "virtual_accessory_closed"
            || event.name == "virtual_accessory_cleanup_error" else { return nil }
        var stamped = event
        stamped.sessionID = id
        return stamped
    }

    /// Track the path even while idle, but only emit transitions during a session.
    mutating func updateNetwork(_ next: DiagnosticNetwork) -> DiagnosticNetwork? {
        guard network != next else { return nil }
        let previous = network
        network = next
        lastSample = nil
        return sessionID == nil ? nil : previous
    }

    mutating func targetChanged(now: TimeInterval = LocationDiagnosticClock.now) {
        revision += 1
        targetChangedAt = now
        resetWindow(changingTarget: true, now: now)
    }

    /// Keep the first evaluated fix after resuming, even during the minute heartbeat.
    mutating func enteredForeground(at time: TimeInterval) {
        awaitingForegroundFixSince = time
    }

    mutating func resetWindow(discardReference: Bool = false,
                              changingTarget: Bool = false,
                              now: TimeInterval = LocationDiagnosticClock.now) {
        guard sessionID != nil else { return }
        evidence.resetWindow(discardReference: discardReference,
                             preserveConfirmedTarget: !changingTarget && !discardReference)
        listenerRestarted()
        lastAccepted = nil
        lastMatch = nil
        lastConfirmedCallback = nil
        lastSubscriptionGap = nil
        if discardReference {
            referenceExpiresAt = nil
            servicesRestoredAt = nil
            sourceSpan = nil
        }
        if changingTarget || discardReference {
            previousObservation = nil
            firstAccessoryAt = nil
            confirmedAt = nil
            hasHistoricalConfirmation = false
            lastHistoricalMatchAt = nil
            lastHistoricalDistanceMeters = nil
            lastHistoricalAccuracyMeters = nil
            lastMatchWallClockDate = nil
        }
    }

    /// The listener has a new admission boundary. Keep the last accepted receipt
    /// and the measurement streak so both 60 s continuity checks still apply.
    mutating func listenerRestarted() {
        guard sessionID != nil else { return }
        if fixed, let lastFix, lastFix.fresh, let measuredAt = latestMeasurementTime {
            previousObservation = (lastFix, measuredAt)
        }
        beforeWindowGapMS = nil
        windowRevision += 1
        history = LocationSampleHistory()
        initialReason = nil
        lastSample = nil
        lastCallback = nil
        lastFix = nil
        deliveryDelay = nil
        movement = "unknown"
        lastVerticalRisk = false
    }

    // A subscription interruption can also be caused by reconnecting. It doesn't prove
    // that the system's Location Services switch was off.
    @discardableResult
    mutating func subscriptionStopped(now: TimeInterval = LocationDiagnosticClock.now) -> Bool {
        guard stoppedAt == nil else { return false }
        subscribedAt = nil
        lastSubscriptionGap = nil
        stoppedAt = now
        return true
    }

    mutating func subscriptionResumed(now: TimeInterval = LocationDiagnosticClock.now) -> TimeInterval? {
        if subscribedAt == nil { subscribedAt = now }
        guard let stoppedAt else { return nil }
        self.stoppedAt = nil
        lastSample = nil
        let gap = max(0, now - stoppedAt)
        lastSubscriptionGap = gap
        return (gap * 1000).rounded() / 1000
    }

    /// Short interruptions and an established target with matching observations
    /// both justify reusing a listener that is already running.
    static let stopDebounce: TimeInterval = 0.9

    func canReuseListener(listening: Bool, guideActive: Bool) -> Bool {
        guard fixed, listening, !guideActive, let lastSubscriptionGap else { return false }
        return lastSubscriptionGap < Self.stopDebounce
            || (hasHistoricalConfirmation && lastObservationWarning == nil)
    }

    mutating func servicesRestored(now: TimeInterval = LocationDiagnosticClock.now) {
        servicesRestoredAt = now
    }

    mutating func recordConfirmation(now: TimeInterval = LocationDiagnosticClock.now) {
        confirmations += 1
        confirmedAt = now
    }
    mutating func recordLoss() { losses += 1 }

    mutating func stallFields(_ report: LocationStallRecovery.Report, now: TimeInterval) -> [String: Any] {
        var fields: [String: Any] = [
            "stall_trigger": report.request.trigger.rawValue,
            "stall_attempt": report.request.attempt,
            "reason": report.reason.rawValue
        ]
        switch report.reason {
        case .requested:
            restartEvidence = RestartEvidence()
            if let threshold = report.request.silenceThreshold {
                fields["stall_threshold_s"] = (threshold * 1000).rounded() / 1000
            }
        case .applied:
            restartEvidence?.appliedAt = now
            restartEvidence?.deadline = report.verificationDeadline
        case .noSample, .sampleReceived, .failed, .cancelled:
            fields["last_rejected_source"] = restartEvidence?.lastRejectedSource
            fields["before_window_gap_ms"] = restartEvidence?.windowGapMS
            if let start = restartEvidence?.appliedAt, let receipt = restartEvidence?.latestEarlyReceipt {
                fields["before_restart_gap_ms"] = Int((min(60, max(0, start - receipt)) * 1000).rounded())
            }
            restartEvidence = nil
        }
        return fields
    }

    mutating func recordIgnoredSample(
        _ reason: LocationObservationWindow.Rejection, delivery: LocationDelivery? = nil,
        beforeWindowGap: TimeInterval? = nil, location: LiveLocationTelemetry? = nil,
        now: TimeInterval = LocationDiagnosticClock.now
    ) {
        guard sessionID != nil else { return }
        recordCallback(delivery, now: now)
        // Queued pre-restart callbacks and duplicates supply no new evidence.
        if reason != .duplicate && reason != .beforeWindow && reason != .beforeRestart { evidence.breakStreak() }
        ignored[reason, default: 0] += 1
        var gapMS: Int?
        if reason == .beforeWindow, let gap = beforeWindowGap, gap.isFinite, gap >= 0 {
            let ms = Int((min(gap, 60) * 1000).rounded())
            beforeWindowGapMS = min(beforeWindowGapMS ?? ms, ms)
            gapMS = ms
        }
        guard var restart = restartEvidence, now < (restart.deadline ?? .infinity) else { return }
        restart.lastRejectedSource = LocationFixAssessment.sourceLabel(
            accessory: location?.isProducedByAccessory, simulated: location?.isSimulatedBySoftware
        )
        if reason == .beforeRestart {
            let receipt = delivery?.receivedAt ?? now
            restart.latestEarlyReceipt = max(restart.latestEarlyReceipt ?? receipt, receipt)
        }
        if let gapMS { restart.windowGapMS = min(restart.windowGapMS ?? gapMS, gapMS) }
        restartEvidence = restart
    }

    private mutating func recordCallback(_ delivery: LocationDelivery?, now: TimeInterval) {
        callbackCount += 1
        let arrival = min(now, delivery?.receivedAt ?? now)
        lastCallback = max(lastCallback ?? arrival, arrival)
        deliveryDelay = now - arrival
        deliveryCount = delivery?.batchCount ?? 1
    }

    // App lifecycle notifications can reach the location manager before the model's
    // RunLoop subscriber has updated its cached foreground flag.
    static func isBackground(appState: String?, fallback: Bool) -> Bool {
        switch appState {
        case "background": return true
        case "foreground": return false
        default: return fallback
        }
    }

    func timeoutReason(silenceLimit: TimeInterval, now: TimeInterval = LocationDiagnosticClock.now) -> String {
        // A delayed recovery candidate can expire before its arrival gap reaches
        // the silence limit. Only callbacks after that match can explain the loss.
        let matchExpired = lastMatch.map { now - $0.processedAt + lastMatchAge >= silenceLimit } ?? false
        // Delegate entry can precede processing of a previous callback on the main actor.
        let baseline = (matchExpired ? lastMatch : lastConfirmedCallback)?.callback ?? 0
        guard let lastCallback, callbackCount > baseline, now - lastCallback < silenceLimit else { return "callback_timeout" }
        guard let lastAccepted, lastAccepted.callback > baseline,
              now - lastAccepted.processedAt < silenceLimit else { return "fix_timeout" }
        return "quality_timeout"
    }

    func context(now: TimeInterval = LocationDiagnosticClock.now, incomingBatch: Bool = false,
                 detail: LocationDiagnosticDetail = .full, includesMeasurement: Bool = false) -> [String: Any] {
        var fields: [String: Any] = ["network": network.rawValue]
        guard sessionID != nil else { return fields }
        fields["elapsed_s"] = (max(0, now - startedAt) * 1000).rounded() / 1000
        fields["target_revision"] = revision
        fields["window_revision"] = windowRevision
        // The previous fix may expire between the summary and the final sample.
        // Only a processed callback advances the count.
        fields["callback_count"] = callbackCount
        if detail == .action { return fields }
        if incomingBatch { fields["batch_callback_index"] = callbackCount + 1 }
        fields["sample_count"] = samples
        if !incomingBatch, let deliveryDelay {
            let milliseconds = (deliveryDelay * 1000).rounded()
            if detail == .full || milliseconds > 0 { fields["delivery_delay_ms"] = milliseconds }
            if detail == .full || deliveryCount != 1 { fields["batch_count"] = deliveryCount }
        }
        if detail == .heartbeat || detail == .sample { return fields }
        if !ignored.isEmpty {
            fields["ignored_samples"] = ignored.values.reduce(0, +)
            for (reason, count) in ignored { fields[reason.rawValue] = count }
        }
        if includesMeasurement || detail == .lifecycle { return fields }
        if detail == .full, lastFix == nil { fields["before_window_gap_ms"] = beforeWindowGapMS }
        if !incomingBatch, let lastCallback {
            fields["last_callback_s"] = (max(0, now - lastCallback) * 1000).rounded() / 1000
        }
        if let lastAccepted {
            fields["last_accepted_s"] = (max(0, now - lastAccepted.processedAt) * 1000).rounded() / 1000
        }
        if let lastMatch {
            fields["last_match_s"] = (max(0, now - lastMatch.processedAt) * 1000).rounded() / 1000
        }
        if let lastConfirmedCallback {
            fields["since_confirmed_callback_s"] = (max(0, now - lastConfirmedCallback.processedAt) * 1000).rounded() / 1000
        }
        return fields
    }

    mutating func startIncident(_ reason: String) {
        if initialReason == nil { initialReason = reason }
    }

    mutating func endIncident() { initialReason = nil }

    mutating func clearHistory() { history = LocationSampleHistory() }

    mutating func captureHistory(now: TimeInterval = LocationDiagnosticClock.now, wallTime: Date = Date()) -> [ProtocolEvent] {
        guard let sessionID else { return [] }
        return history.capture(at: now, wallTime: wallTime, sessionID: sessionID)
    }

    /// A handoff may retain a measurement, but never restarts its lifetime.
    private func observationExpiry(silenceLimit: TimeInterval) -> TimeInterval? {
        latestMeasurementTime.map { $0 + silenceLimit }
    }

    /// An old or rejected reading can leave the last accepted sample expired
    /// while calls are still arriving. Recheck both boundaries without polling.
    func nextEvidenceExpiry(silenceLimit: TimeInterval,
                            now: TimeInterval = LocationDiagnosticClock.now) -> TimeInterval? {
        guard fixed else { return nil }
        let callbackExpiry = lastCallback.map { $0 + silenceLimit }
        let deadlines = [callbackExpiry, observationExpiry(silenceLimit: silenceLimit)]
        return deadlines.compactMap { $0 }.filter { $0 > now }.min().map { $0 - now }
    }

    private func callbackStatus(_ limit: TimeInterval, _ now: TimeInterval) -> String {
        guard let lastCallback else { return "waiting" }
        if now - lastCallback >= limit { return "silent" }
        guard lastFix != nil, let expiry = observationExpiry(silenceLimit: limit), now < expiry else {
            // A delayed but valid measurement ages out before its delivery does.
            // Only a newer rejected callback is evidence of unusable input.
            if lastAccepted?.callback == callbackCount, lastFix?.fresh == true { return "silent" }
            return "unusable"
        }
        return "recent"
    }

    func notice(silenceLimit: TimeInterval, now: TimeInterval = LocationDiagnosticClock.now,
                decision: ConfirmationDecision? = nil) -> LocationNotice? {
        guard fixed else { return nil }
        if decision?.awaitingRecoveryDwell == true { return nil }
        if decision?.awaitingSecondFix == true { return .waitingForSecond }
        switch callbackStatus(silenceLimit, now) {
        case "recent": return evidence.notice
        case "unusable": return .unusable
        default: return .noUpdates
        }
    }

    private mutating func observeSource(_ fix: LocationFixAssessment, arrival: TimeInterval,
                                        silenceLimit: TimeInterval) -> SourceSpan? {
        let previous = sourceSpan
        guard fix.fresh, fix.simulated != true, let accessory = fix.accessory else {
            sourceSpan = nil
            return previous
        }
        if accessory {
            if fix.horizontal.isFinite, fix.horizontal >= 0 {
                bestHorizontal = min(bestHorizontal ?? fix.horizontal, fix.horizontal)
            }
            if fix.vertical.isFinite, fix.vertical > 0 {
                bestVertical = min(bestVertical ?? fix.vertical, fix.vertical)
            }
        }
        // An interval learned from this reading only applies to the next receipt.
        var start = arrival
        if let previous, previous.accessory == accessory,
           arrival >= previous.last, arrival < previous.deadline {
            start = previous.start
        }
        sourceSpan = SourceSpan(accessory: accessory, start: start, last: arrival, deadline: arrival + silenceLimit)
        return previous?.accessory == accessory ? nil : previous
    }

    private func timingFields(at now: TimeInterval) -> [String: Any] {
        var fields: [String: Any] = [:]
        func elapsed(_ origin: TimeInterval?) -> Double? {
            origin.map { (max(0, now - $0) * 1000).rounded() / 1000 }
        }
        fields["since_services_restored_s"] = elapsed(servicesRestoredAt)
        fields["since_subscription_s"] = elapsed(subscribedAt)
        fields["since_first_accessory_fix_s"] = elapsed(firstAccessoryAt)
        fields["since_confirmation_s"] = elapsed(confirmedAt)
        return fields
    }

    func sessionSummary(at now: TimeInterval, listenerStartedAt: TimeInterval?) -> [String: Any] {
        guard fixed, sessionID != nil else { return [:] }
        var fields = timingFields(at: now)
        if let sourceSpan, now < sourceSpan.deadline {
            fields["source_span_s"] = sourceSpan.duration
        }
        fields["session_best_horizontal_accuracy_m"] = bestHorizontal.flatMap(Self.roundedAccuracy)
        fields["session_best_vertical_accuracy_m"] = bestVertical.flatMap(Self.roundedAccuracy)
        fields["since_target_changed_s"] = targetChangedAt.map { (max(0, now - $0) * 1000).rounded() / 1000 }
        if let listenerStartedAt, listenerStartedAt <= now {
            fields["since_listener_started_s"] = ((now - listenerStartedAt) * 1000).rounded() / 1000
        }
        return fields
    }

    private static func roundedAccuracy(_ meters: Double) -> Double? {
        let scaled = meters * 100
        return scaled.isFinite ? scaled.rounded() / 100 : nil
    }

    private func addDecisionFields(_ decision: ConfirmationDecision, to fields: inout [String: Any],
                                   detail: LocationDiagnosticDetail) {
        fields["vertical_risk"] = decision.verticalRiskActive
        if detail == .full || detail == .transition || decision.observedInterval != lastReportedCadence?.interval
            || decision.awaitingUpdateThreshold != lastReportedCadence?.threshold {
            fields["observed_interval_s"] = decision.observedInterval.map { ($0 * 1000).rounded() / 1000 }
            fields["awaiting_update_s"] = (decision.awaitingUpdateThreshold * 1000).rounded() / 1000
        }
        if detail == .heartbeat { return }
        if detail == .full || decision.validSampleCount > 0 || decision.candidateExpired {
            fields["valid_sample_count"] = decision.validSampleCount
            fields["required_fixes"] = decision.requiredFixes
        }
        if detail == .full || decision.isWaitingForEvidence || decision.candidateExpired {
            fields["pairing_window_s"] = (decision.candidatePairingWindow * 1000).rounded() / 1000
        }
        fields["candidate_remaining_s"] = decision.candidateRemainingSeconds.map { ($0 * 1000).rounded() / 1000 }
        fields["dwell_remaining_s"] = decision.dwellRemainingSeconds.map { ($0 * 1000).rounded() / 1000 }
        fields["candidate_reset_reason"] = decision.candidateResetReason
        if detail == .full || decision.requiresStrictReconfirmation {
            fields["requires_strict_reconfirmation"] = decision.requiresStrictReconfirmation
        }
        if detail == .full { fields["awaiting_recovery_dwell"] = decision.awaitingRecoveryDwell }
    }

    func evidenceFields(silenceLimit: TimeInterval, now: TimeInterval = LocationDiagnosticClock.now,
                        decision: ConfirmationDecision? = nil, detail: LocationDiagnosticDetail = .full,
                        includesMeasurement: Bool = false, stallThreshold: TimeInterval? = nil) -> [String: Any] {
        let status = callbackStatus(silenceLimit, now)
        let current = status == "recent"
        var fields: [String: Any] = ["position_status": current ? evidence.position : "unknown"]
        if !includesMeasurement { fields["last_fix_source"] = lastFix?.sourceLabel }
        if let notice = notice(silenceLimit: silenceLimit, now: now, decision: decision) {
            fields["notice"] = notice.rawValue
        }
        if detail == .action {
            fields["since_confirmation_s"] = confirmedAt.map { (max(0, now - $0) * 1000).rounded() / 1000 }
            return fields
        }
        fields["callback_status"] = status
        fields["quality_status"] = current ? lastFix?.qualityLabel ?? "unknown" : "unknown"
        if detail == .full || decision?.awaitingSecondFix == true {
            fields["awaiting_second_fix"] = decision?.awaitingSecondFix ?? false
        }
        if detail == .full || decision?.candidateExpired == true {
            fields["candidate_expired"] = decision?.candidateExpired ?? false
        }
        if fixed {
            if detail == .full {
                fields.merge(timingFields(at: now)) { _, new in new }
                fields["has_historical_confirmation"] = hasHistoricalConfirmation
                fields["last_historical_match_s"] = lastHistoricalMatchAt.map { (max(0, now - $0) * 1000).rounded() / 1000 }
            }
            if detail != .lifecycle {
                fields["reference_status"] = (referenceExpiresAt.map { now >= $0 } == true) ? "expired" : evidence.referenceStatus
            }
        }
        if let initialReason { fields["initial_reason"] = initialReason }
        if let decision, detail != .lifecycle {
            addDecisionFields(decision, to: &fields, detail: detail)
            if detail == .full {
                let threshold = stallThreshold ?? decision.prolongedSilenceThreshold
                fields["stall_threshold_s"] = (threshold * 1000).rounded() / 1000
            }
        }
        if !includesMeasurement, let lastAccepted, let fix = lastFix {
            fields["last_fix_age_s"] = ((max(0, now - lastAccepted.processedAt) + fix.age) * 1000).rounded() / 1000
            if fix.distance.isFinite { fields["last_fix_distance_m"] = (fix.distance * 100).rounded() / 100 }
            if fix.horizontal.isFinite { fields["last_fix_accuracy_m"] = (fix.horizontal * 100).rounded() / 100 }
            if fix.vertical.isFinite, fix.vertical >= 0 {
                fields["last_fix_vert_acc_m"] = (fix.vertical * 100).rounded() / 100
            }
        }
        if current && detail != .lifecycle {
            fields["movement_band"] = movement
            if fixed {
                fields["baseline_relation"] = evidence.baselineRelation
                if detail == .full || evidence.deviceStreak > 0 { fields["device_streak"] = evidence.deviceStreak }
                if detail == .full || evidence.outsideStreak > 0 { fields["outside_streak"] = evidence.outsideStreak }
                if evidence.farNonAccessoryStreak > 0 {
                    fields["far_non_accessory_streak"] = evidence.farNonAccessoryStreak
                }
            }
        }
        return fields
    }

    /// Whether the current position warrants observation instead of a lock retry.
    /// Missing subscriptions, permissions and explicit guides have their own decisions.
    func shouldObservePosition(_ decision: ConfirmationDecision, recovery: LocationLossRecovery?, now: TimeInterval) -> Bool {
        guard fixed else { return false }
        if recovery == nil && (decision.hasConfirmedTarget || hasHistoricalConfirmation) { return true }
        guard let fix = latestObservedFix, fix.fresh,
              let expiry = observationExpiry(silenceLimit: decision.awaitingUpdateThreshold), now < expiry else { return false }
        if recovery != nil {
            return fix.nearTarget && !fix.lowAccuracy && fix.accessory != nil && fix.simulated != true
        }
        return (fix.nearTarget && fix.accessory == false)
            || ((fix.lowAccuracy || fix.reason == .unknownSource) && !fix.clearlyOutside)
    }

    /// Aged evidence can explain what was last seen, never a current departure.
    private var lastObservationWarning: LocationNotice? {
        guard let fix = latestObservedFix else { return nil }
        if fix.simulated == true || fix.accessory == nil { return .unknownSource }
        if fix.clearlyOutside { return .checkingDeviation }
        if fix.lowAccuracy { return .lowAccuracy }
        if !fix.nearTarget { return .checkingDeviation }
        return fix.accessory == false ? .deviceSource : nil
    }

    /// A fresh system reading can justify waiting for a subscription to return.
    /// It never satisfies the subscription or ACK prerequisites for confirmation.
    func matchingWhileUnsubscribed(silenceLimit: TimeInterval, now: TimeInterval) -> Bool {
        guard fixed, hasHistoricalConfirmation, let fix = lastFix,
              !fix.subscribed, fix.fresh, fix.accessory == true, fix.simulated == false,
              !fix.lowAccuracy, fix.nearTarget else {
            return false
        }
        return callbackStatus(silenceLimit, now) == "recent"
    }

    func fixedPresentation(
        decision: ConfirmationDecision,
        permissionBlocked: Bool,
        reducedAccuracy: Bool,
        authenticated: Bool,
        subscribed: Bool,
        acknowledged: Bool = true,
        reconnecting: Bool,
        silenceLimit: TimeInterval,
        refreshRequested: Bool = false,
        guideActive: Bool = false,
        recovery: LocationLossRecovery? = nil,
        recoveringUpdates: Bool = false,
        stallRetryBlocked: Bool = false,
        trafficHealthy: Bool = false,
        now: TimeInterval = LocationDiagnosticClock.now
    ) -> FixedLocationPresentation {
        typealias Presentation = FixedLocationPresentation
        guard !permissionBlocked, !reducedAccuracy else { return Presentation(detail: .serviceFault) }
        let waiting: FixedLocationDetail = hasHistoricalConfirmation || decision.hasConfirmedTarget
            ? .awaitingUpdate : .waitingInitialConfirmation
        if recoveringUpdates {
            return Presentation(detail: waiting, progress: .restoringUpdates, action: guideActive ? .none : .manualRefresh)
        }
        let freshness = callbackStatus(silenceLimit, now)
        let observe = subscribed && shouldObservePosition(decision, recovery: recovery, now: now)
        let refreshAction: Presentation.Action = refreshRequested ? .recommendRecovery : .manualRefresh

        func failedRecoveryHint() -> LocationLossRecovery.FailureReason? {
            guard recovery?.phase == .failed else { return nil }
            guard subscribed else { return .subscriptionTimeout }
            guard authenticated, !reconnecting else { return nil }
            guard acknowledged else { return .awaitingAck }
            guard freshness == "recent", let fix = lastFix, fix.subscribed, fix.hasAcknowledgement else {
                return .noUsableFix
            }
            return .init(fix.reason)
        }

        func result(_ detail: FixedLocationDetail, _ action: Presentation.Action,
                    notice: LocationNotice? = nil) -> Presentation {
            if guideActive || (observe && detail.status != .deviated) {
                return Presentation(detail: detail, notice: notice)
            }
            guard let recovery, decision.state != .confirmed else {
                let available: Presentation.Action = stallRetryBlocked && action != .none ? .manualRefresh : action
                return Presentation(detail: detail, notice: notice, action: available)
            }
            // A single miss can explain the timeout before the evidence proves a departure.
            if recovery.phase == .failed,
               detail == .reviewingDeviation || (notice?.isQualityWarning == true && !refreshRequested) {
                return Presentation(detail: detail, notice: notice, action: .manualRefresh)
            }
            let canRetry = recovery.phase == .reviewing && detail.status == .deviated
            return Presentation(detail: detail, notice: notice, action: canRetry ? .recommendRecovery : .manualRefresh,
                                recovery: recovery, recoveryHint: failedRecoveryHint())
        }

        // A failed recovery describes the previous attempt. Current measurements still count.
        if !subscribed, recovery != nil || (authenticated && !reconnecting),
           matchingWhileUnsubscribed(silenceLimit: silenceLimit, now: now) {
            return Presentation(detail: .awaitingUpdate)
        }
        if let recovery, !guideActive, reconnecting || !authenticated || !subscribed || recovery.phase == .reconnecting {
            if recovery.phase == .failed { return result(.serviceFault, .manualRefresh) }
            return Presentation(detail: waiting, progress: .reconnecting,
                                action: authenticated ? .manualRefresh : .none, recovery: recovery)
        }
        if reconnecting { return Presentation(detail: waiting, progress: .reconnecting) }
        guard authenticated else { return Presentation(detail: waiting, progress: .connecting) }
        guard subscribed else {
            if refreshRequested { return result(.serviceFault, .recommendRecovery) }
            return Presentation(detail: waiting, progress: .waitingSubscription)
        }
        if decision.awaitingRecoveryDwell { return Presentation(detail: waiting, progress: .awaitingDwell) }
        if decision.awaitingSecondFix { return Presentation(detail: waiting, progress: .waitingForSecond) }

        switch freshness {
        case "recent":
            if evidence.notice == .nearBaseline {
                return result(.suspectedSnapback, .recommendRecovery, notice: .nearBaseline)
            }
            if evidence.position == "outside_target" { return result(.sustainedDeviation, .recommendRecovery) }
            let distantDevice = recovery == nil && lastFix?.accessory == false
                && lastFix?.simulated == false && lastFix?.clearlyOutside == true
            if evidence.notice == .checkingDeviation || distantDevice {
                return result(.reviewingDeviation, refreshRequested ? .recommendRecovery : .none,
                              notice: lastFix?.accessory == false ? .deviceSource : nil)
            }
            if decision.state == .confirmed {
                return Presentation(detail: decision.verticalRiskActive ? .horizontalMatchVerticalRisk : .confirmed)
            }
            if let notice = evidence.notice, [.lowAccuracy, .unknownSource, .deviceSource, .unusable].contains(notice) {
                return result(.qualityInsufficient, refreshAction, notice: notice)
            }
        case "unusable":
            return result(.qualityInsufficient, refreshAction, notice: .unusable)
        default: break
        }
        if observe && waiting == .awaitingUpdate {
            let warning = lastObservationWarning
            return Presentation(detail: waiting, notice: warning, recoveryHint: failedRecoveryHint(),
                                trafficHealthy: warning == nil ? trafficHealthy : nil)
        }
        if waiting == .waitingInitialConfirmation {
            let silent = stallRetryBlocked && freshness != "recent"
            return result(waiting, refreshAction, notice: silent ? .noUpdates : nil)
        }
        return result(waiting, .none)
    }

    func measuredSummary(decision: ConfirmationDecision, accuracyDegrading: Bool = false) -> FixedMeasuredSummary? {
        if let fix = latestObservedFix, fix.distance.isFinite {
            let measuredAt = latestMeasurementTime
            let isHistorical = lastFix == nil && measuredAt == lastHistoricalMatchAt
            return FixedMeasuredSummary(
                distanceMeters: fix.distance,
                horizontalAccuracyMeters: fix.horizontal.isFinite && fix.horizontal >= 0 ? fix.horizontal : nil,
                measuredAt: measuredAt,
                isHistorical: isHistorical,
                deviationStreak: evidence.outsideStreak,
                verticalRisk: decision.verticalRiskActive,
                accuracyDegrading: accuracyDegrading
            )
        }
        if hasHistoricalConfirmation, let dist = lastHistoricalDistanceMeters {
            return FixedMeasuredSummary(
                distanceMeters: dist,
                horizontalAccuracyMeters: lastHistoricalAccuracyMeters,
                measuredAt: lastHistoricalMatchAt,
                isHistorical: true,
                deviationStreak: 0,
                verticalRisk: decision.verticalRiskActive
            )
        }
        return nil
    }

    /// Evaluate position once, before the filter decides whether to release its lock.
    /// Commit the result in observe so transitions can be compared with the previous fix.
    func positionEvidence(_ fix: LocationFixAssessment, location: LiveLocationTelemetry,
                          delivery: LocationDelivery? = nil, now: TimeInterval) -> LocationEvidence {
        var next = evidence
        let limit = LocationEvidence.deviationContinuityLimit
        if let lastAccepted, min(now, delivery?.receivedAt ?? now) - lastAccepted.receivedAt >= limit {
            next.breakStreak()
        }
        next.observe(fix, location: location, confirmed: false, silenceLimit: limit,
                     now: location.timestamp.addingTimeInterval(fix.age))
        return next
    }

    /// Compare before observe replaces the previous evidence. Unlinked readings
    /// can require a new pair but cannot establish a deviation on the timeline.
    func beginsDeviation(_ next: LocationEvidence?) -> Bool {
        guard let next, next.position == "outside_target" else { return false }
        return evidence.position != "outside_target" || (next.notice == .nearBaseline && evidence.notice != .nearBaseline)
    }

    /// Source transitions are evidence even while the confirmation state stays unchanged.
    /// Limit fluctuating reasons to once per two seconds and healthy heartbeats to once per minute.
    mutating func observe(
        _ fix: LocationFixAssessment,
        state: LocationConfirmationFilter.State,
        silenceLimit: TimeInterval = 10,
        location: LiveLocationTelemetry? = nil,
        delivery: LocationDelivery? = nil,
        ackCountAtProcessing: Int? = nil,
        trend: LocationVerticalTrend? = nil,
        now: TimeInterval = LocationDiagnosticClock.now,
        wallTime: Date = Date(),
        decision: ConfirmationDecision? = nil,
        positionEvidence: LocationEvidence? = nil,
        recovery: LocationLossRecovery? = nil,
        listenerStartedAt: TimeInterval? = nil,
        afterStallRequest: TimeInterval? = nil
    ) -> [String: Any]? {
        guard sessionID != nil else { return nil }
        samples += 1
        let arrival = min(now, delivery?.receivedAt ?? now)
        let spanExpired = sourceSpan.map { arrival >= $0.deadline } ?? false
        let previousSpan = fixed ? observeSource(fix, arrival: arrival, silenceLimit: silenceLimit) : nil
        if fixed, firstAccessoryAt == nil, fix.accessory == true, fix.simulated != true, fix.fresh {
            firstAccessoryAt = arrival
        }
        let gap = lastCallback.map { max(0, arrival - $0) }
        let acceptedGap = lastAccepted.map { max(0, now - $0.processedAt) }
        let previousFix = lastFix
        let previousTiming = lastAccepted
        let firstForegroundFix = delivery?.activity?.isBackground != true
            && awaitingForegroundFixSince.map { arrival >= $0 } == true
        if firstForegroundFix { awaitingForegroundFixSince = nil }
        let nextEvidence = positionEvidence ?? (fixed ? location.map {
            self.positionEvidence(fix, location: $0, delivery: delivery, now: now)
        } : nil)
        recordCallback(delivery, now: now)
        lastAccepted = SampleTiming(callback: callbackCount, receivedAt: arrival, processedAt: now)
        lastFix = fix
        previousObservation = nil
        movement = trend?.movementBand ?? "unknown"
        let awaitingSecond = decision?.awaitingSecondFix ?? (!fixed && fix.reason == .matched && state != .confirmed)
        let previousPosition = evidence.position
        let previouslySustained = evidence.sustainedDeviation
        let previousBaseline = evidence.baselineRelation
        let wasNearBaseline = evidence.notice == .nearBaseline
        if let nextEvidence {
            evidence = nextEvidence
            if state == .confirmed && fix.reason == .matched { evidence.confirmTarget() }
        }
        if fix.reason == .matched {
            lastMatch = lastAccepted
            lastMatchAge = fix.age
            if state == .confirmed {
                lastConfirmedCallback = lastAccepted
                if fixed {
                    hasHistoricalConfirmation = true
                    lastHistoricalMatchAt = now - fix.age
                    lastHistoricalDistanceMeters = fix.distance.isFinite ? fix.distance : nil
                    lastHistoricalAccuracyMeters = fix.horizontal.isFinite ? fix.horizontal : nil
                    if let location { lastMatchWallClockDate = location.timestamp }
                }
            }
        }
        let verticalRiskNow = decision?.verticalRiskActive ?? (fix.fixed && fix.frozen)
        let verticalRiskChanged = verticalRiskNow != lastVerticalRisk
        let sourceChanged = fix.accessory != lastAccessory || fix.simulated != lastSimulated
        let changed = fix.reason != lastReason || fix.lowAccuracy != lastLowAccuracy
        let interval: TimeInterval = history.isDetailed(at: now) ? 1 : (changed ? 2 : (fix.reason == .matched && !fix.lowAccuracy ? 60 : 15))
        let departure = previousPosition != evidence.position
            && (previousPosition == "outside_target" || evidence.position == "outside_target")
        let repeatedUnlinkedDeparture = (!fix.subscribed || !fix.hasAcknowledgement)
            && (evidence.farNonAccessoryStreak == 2 || (!previouslySustained && evidence.sustainedDeviation))
        let baselineChanged = previousBaseline != evidence.baselineRelation || wasNearBaseline != (evidence.notice == .nearBaseline)
        let transition = firstForegroundFix || afterStallRequest != nil || sourceChanged || verticalRiskChanged
            || departure || repeatedUnlinkedDeparture || baselineChanged || spanExpired
            || lastSample == nil || (acceptedGap ?? 0) >= silenceLimit
        let report = transition || now - (lastSample ?? now) >= interval
        guard report || history.canBuffer(at: now) else { return nil }
        let detail: LocationDiagnosticDetail
        if !fixed { detail = .full }
        else if transition { detail = .transition }
        else if report && state == .confirmed && fix.reason == .matched && decision?.requiredFixes == 1 {
            detail = .heartbeat
        } else { detail = .sample }
        var fields = fix.measurementFields(detail: detail)
        delivery?.addDiagnosticFields(to: &fields, includeTiming: detail == .full || detail == .transition || !report)
        if fixed {
            fields.merge(context(now: now, detail: detail, includesMeasurement: true)) { current, _ in current }
            if detail == .transition {
                fields.merge(evidenceFields(silenceLimit: silenceLimit, now: now, decision: decision,
                                            detail: detail, includesMeasurement: true)) { _, updated in updated }
                if verticalRiskChanged, let trend {
                    fields.merge(trend.accuracyFields) { _, updated in updated }
                }
                if let recovery { fields.merge(recovery.fields(at: now)) { _, updated in updated } }
                if sourceChanged || spanExpired || previousSpan != nil {
                    fields.merge(sessionSummary(at: now, listenerStartedAt: listenerStartedAt)) { _, updated in updated }
                }
            }
            if let previousSpan {
                fields["previous_source_span_s"] = previousSpan.duration
                fields["previous_fix_source"] = previousSpan.accessory ? "accessory" : "non_accessory"
                fields["source_change_gap_s"] = (max(0, arrival - previousSpan.last) * 1000).rounded() / 1000
            }
            if delivery?.networkAtProcessing == delivery?.networkAtReceipt {
                fields.removeValue(forKey: "network_at_processing")
            }
        }
        // has_ack is evaluated at processing time. Preserve the receipt count even for backfilled rows.
        if let receipt = delivery?.activity, let ackCountAtProcessing, receipt.ackCount != ackCountAtProcessing {
            fields["ack_count_at_processing"] = ackCountAtProcessing
        }
        fields["reason"] = decision?.awaitingRecoveryDwell == true ? "awaiting_dwell"
            : (awaitingSecond ? "awaiting_stability" : fix.reason.rawValue)
        fields["state"] = state.rawValue
        if detail != .heartbeat {
            fields["confirmed"] = state == .confirmed
            fields["has_lock"] = decision?.protocolLock ?? state.hasLock
        }
        if let decision, fixed {
            if detail != .transition { addDecisionFields(decision, to: &fields, detail: detail) }
            if detail == .sample && state != .confirmed {
                fields["position_status"] = evidence.position
                if decision.candidateExpired { fields["candidate_expired"] = true }
                if evidence.outsideStreak > 0 { fields["outside_streak"] = evidence.outsideStreak }
                if evidence.farNonAccessoryStreak > 0 { fields["far_non_accessory_streak"] = evidence.farNonAccessoryStreak }
                fields["notice"] = notice(silenceLimit: silenceLimit, now: now, decision: decision)?.rawValue
            }
        } else if let decision {
            fields["vertical_risk"] = decision.verticalRiskActive
            fields["valid_sample_count"] = decision.validSampleCount
            fields["required_fixes"] = decision.requiredFixes
        } else if verticalRiskNow {
            fields["vertical_risk"] = true
        }
        if let gap { fields["callback_gap_s"] = (gap * 1000).rounded() / 1000 }
        if let acceptedGap {
            let rounded = (acceptedGap * 1000).rounded() / 1000
            if detail == .full || detail == .transition || rounded != fields["callback_gap_s"] as? Double {
                fields["accepted_gap_s"] = rounded
            }
        }
        // The preceding accepted fix can be older than the ten-second history buffer.
        if let previousFix, let previousTiming, previousFix.sourceLabel != fix.sourceLabel {
            if previousSpan == nil {
                fields["previous_fix_source"] = previousFix.sourceLabel
                fields["source_change_gap_s"] = (max(0, arrival - previousTiming.receivedAt) * 1000).rounded() / 1000
            }
            for (key, value) in [("previous_fix_distance_m", previousFix.distance),
                                 ("previous_fix_accuracy_m", previousFix.horizontal),
                                 ("previous_fix_vert_acc_m", previousFix.vertical)] where value.isFinite && value >= 0 {
                fields[key] = (value * 100).rounded() / 100
            }
        }
        if let afterStallRequest { fields["after_stall_request_s"] = (afterStallRequest * 1000).rounded() / 1000 }
        if !report {
            if !fixed { fields.merge(context(now: now)) { current, _ in current } }
            if !fixed || decision == nil {
                fields.merge(evidenceFields(silenceLimit: silenceLimit, now: now, decision: decision)) { current, _ in current }
            }
            history.buffer(fields, at: now, wallTime: wallTime)
            return nil
        }
        lastSample = now
        lastReportedCadence = decision.map { ($0.observedInterval, $0.awaitingUpdateThreshold) }
        lastVerticalRisk = verticalRiskNow
        lastAccessory = fix.accessory
        lastSimulated = fix.simulated
        lastReason = fix.reason
        lastLowAccuracy = fix.lowAccuracy
        return fields
    }
}

/// Keep only suppressed samples. A transition flushes up to ten seconds of
/// context into the existing log and enables a short, bounded 1 Hz follow-up.
private struct LocationSampleHistory {
    private var recent: [(time: TimeInterval, timestamp: Date, fields: [String: Any])] = []
    private var started: TimeInterval?
    private var until: TimeInterval?

    func isDetailed(at now: TimeInterval) -> Bool { until.map { now < $0 } ?? false }

    func canBuffer(at now: TimeInterval) -> Bool {
        !isDetailed(at: now) && (recent.last.map { now - $0.time >= 1 } ?? true)
    }

    mutating func buffer(_ fields: [String: Any], at time: TimeInterval, wallTime: Date) {
        if recent.count == 10 { recent.removeFirst() }
        recent.append((time, wallTime, fields))
    }

    mutating func capture(at now: TimeInterval, wallTime: Date, sessionID: UUID) -> [ProtocolEvent] {
        if let started, isDetailed(at: now) {
            until = min(started + 30, now + 20)
        } else if until.map({ now - $0 >= 10 }) ?? true {
            started = now
            until = now + 20
        }
        defer { recent.removeAll(keepingCapacity: true) }
        return recent.compactMap { entry in
            let age = now - entry.time
            guard age >= 0, age <= 10, (0...10).contains(wallTime.timeIntervalSince(entry.timestamp)) else { return nil }
            var fields = entry.fields
            fields["event"] = "location_sample"
            fields["backfilled"] = true
            guard JSONSerialization.isValidJSONObject(fields),
                  let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return nil }
            var event = ProtocolEvent(timestamp: entry.timestamp, name: "location_sample",
                                      detail: String(decoding: data, as: UTF8.self))
            event.sessionID = sessionID
            return event
        }
    }
}

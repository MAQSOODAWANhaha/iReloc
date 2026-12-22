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

extension LocationFixAssessment {
    var sourceLabel: String {
        if simulated == true { return "simulated" }
        guard let accessory else { return "unknown" }
        return accessory ? "accessory" : "non_accessory"
    }

    var qualityLabel: String {
        if lowAccuracy { return "low_accuracy" }
        return frozen ? "vertical_trend" : "nominal"
    }

    var fields: [String: Any] {
        var result: [String: Any] = [
            "target_range": range.rawValue,
            "is_accessory": accessory as Any? ?? NSNull(),
            "is_simulated": simulated as Any? ?? NSNull(),
            "is_subscribed": subscribed, "has_ack": hasAcknowledgement, "is_fresh": fresh,
            "is_frozen": frozen, "vert_increases": increases, "is_low_accuracy": lowAccuracy
        ]
        for (key, value) in [
            ("accuracy_m", horizontal), ("vert_acc_m", vertical), ("fix_age_s", age),
            ("distance_m", distance), ("max_distance_m", tolerance)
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

    private(set) var network: DiagnosticNetwork = .unknown
    private(set) var sessionID: UUID?
    private(set) var recoverySessionID: UUID?
    private var startedAt: TimeInterval = 0
    private var servicesRestoredAt: TimeInterval?
    private var subscribedAt: TimeInterval?
    private var firstAccessoryAt: TimeInterval?
    private var confirmedAt: TimeInterval?
    private var lastCallback: TimeInterval?
    private var lastAccepted: SampleTiming?
    private var lastMatch: SampleTiming?
    private var lastMatchAge: TimeInterval = 0
    private var lastConfirmedCallback: SampleTiming?
    private var lastFix: LocationFixAssessment?
    private enum StallWatch {
        case armed(since: TimeInterval)
        case requested(at: TimeInterval)
    }
    private var stallWatch: StallWatch?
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
        stallWatch = nil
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
        stallWatch = nil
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
        // A reconnect to the same target can retain an unused restart, never
        // a past fix, elapsed outage or an outcome from the old subscription.
        if !discardReference, !changingTarget, case .armed = stallWatch {
            stallWatch = .armed(since: now)
        } else {
            stallWatch = nil
        }
        windowRevision += 1
        evidence.resetWindow(discardReference: discardReference,
                             preserveConfirmedTarget: !changingTarget && !discardReference)
        history = LocationSampleHistory()
        initialReason = nil
        lastSample = nil
        lastCallback = nil
        lastAccepted = nil
        lastMatch = nil
        lastConfirmedCallback = nil
        lastFix = nil
        deliveryDelay = nil
        movement = "unknown"
        lastSubscriptionGap = nil
        lastVerticalRisk = false
        if discardReference { referenceExpiresAt = nil }
        if changingTarget || discardReference {
            firstAccessoryAt = nil
            confirmedAt = nil
            if discardReference { servicesRestoredAt = nil }
            hasHistoricalConfirmation = false
            lastHistoricalMatchAt = nil
            lastHistoricalDistanceMeters = nil
            lastHistoricalAccuracyMeters = nil
            lastMatchWallClockDate = nil
        }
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

    /// Use the same debounce as the guide. A brief subscription gap alone
    /// does not establish that Location Services or the listener was stopped.
    static let stopDebounce: TimeInterval = 0.9

    func canReuseListener(listening: Bool, guideActive: Bool) -> Bool {
        guard fixed, listening, !guideActive, let lastSubscriptionGap else { return false }
        return lastSubscriptionGap < Self.stopDebounce
    }

    mutating func servicesRestored(now: TimeInterval = LocationDiagnosticClock.now) {
        servicesRestoredAt = now
    }

    mutating func recordConfirmation(now: TimeInterval = LocationDiagnosticClock.now) {
        confirmations += 1
        confirmedAt = now
    }
    mutating func recordLoss() { losses += 1 }

    mutating func recordIgnoredSample(
        _ reason: LocationObservationWindow.Rejection, delivery: LocationDelivery? = nil,
        now: TimeInterval = LocationDiagnosticClock.now
    ) {
        guard sessionID != nil else { return }
        recordCallback(delivery, now: now)
        // Replaying an already accepted timestamp supplies no new evidence.
        if reason != .duplicate { evidence.breakStreak() }
        ignored[reason, default: 0] += 1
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

    func context(now: TimeInterval = LocationDiagnosticClock.now, incomingBatch: Bool = false) -> [String: Any] {
        var fields: [String: Any] = ["network": network.rawValue]
        guard sessionID != nil else { return fields }
        fields["elapsed_s"] = (max(0, now - startedAt) * 1000).rounded() / 1000
        fields["target_revision"] = revision
        fields["window_revision"] = windowRevision
        // The previous fix may expire between the summary and the final sample.
        // Only a processed callback advances the count.
        fields["callback_count"] = callbackCount
        if incomingBatch { fields["batch_callback_index"] = callbackCount + 1 }
        fields["sample_count"] = samples
        if !incomingBatch, let deliveryDelay {
            fields["delivery_delay_ms"] = (deliveryDelay * 1000).rounded()
            fields["batch_count"] = deliveryCount
        }
        if !ignored.isEmpty {
            fields["ignored_samples"] = ignored.values.reduce(0, +)
            for (reason, count) in ignored { fields[reason.rawValue] = count }
        }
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

    /// Replayed callbacks do not restart this clock. A fresh but inaccurate
    /// reading does, because the listener is still delivering new positions.
    mutating func takeStallRecovery(
        foreground: Bool,
        currentSubscription: Bool,
        stallThreshold: TimeInterval = LocationConfirmationFilter.stallTimeout,
        now: TimeInterval = LocationDiagnosticClock.now
    ) -> Bool {
        guard fixed, foreground, currentSubscription, case let .armed(since) = stallWatch,
              now - (lastAccepted?.processedAt ?? since) >= stallThreshold else { return false }
        stallWatch = .requested(at: now)
        return true
    }

    mutating func expireStallRecovery(
        stallThreshold: TimeInterval = LocationConfirmationFilter.stallTimeout,
        now: TimeInterval = LocationDiagnosticClock.now
    ) -> Bool {
        guard case let .requested(at) = stallWatch,
              now - at >= stallThreshold else { return false }
        stallWatch = nil
        return true
    }

    mutating func clearHistory() { history = LocationSampleHistory() }

    mutating func captureHistory(now: TimeInterval = LocationDiagnosticClock.now, wallTime: Date = Date()) -> [ProtocolEvent] {
        guard let sessionID else { return [] }
        return history.capture(at: now, wallTime: wallTime, sessionID: sessionID)
    }

    /// The age of the reading includes any delay before it reached this app.
    private func remainingFreshness(silenceLimit: TimeInterval, now: TimeInterval) -> TimeInterval? {
        guard let lastAccepted, let lastFix else { return nil }
        return silenceLimit - (max(0, now - lastAccepted.processedAt) + lastFix.age)
    }

    /// An old or rejected reading can leave the last accepted sample expired
    /// while calls are still arriving. Recheck both boundaries without polling.
    func nextEvidenceExpiry(silenceLimit: TimeInterval,
                            now: TimeInterval = LocationDiagnosticClock.now) -> TimeInterval? {
        guard fixed, let lastCallback else { return nil }
        let silence = silenceLimit - (now - lastCallback)
        guard silence > 0 else { return nil }
        if let freshness = remainingFreshness(silenceLimit: silenceLimit, now: now), freshness > 0 {
            return min(freshness, silence)
        }
        return silence
    }

    private func callbackStatus(_ limit: TimeInterval, _ now: TimeInterval) -> String {
        guard let lastCallback else { return "waiting" }
        if now - lastCallback >= limit { return "silent" }
        guard let remaining = remainingFreshness(silenceLimit: limit, now: now), remaining > 0 else {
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

    func evidenceFields(silenceLimit: TimeInterval, now: TimeInterval = LocationDiagnosticClock.now,
                        decision: ConfirmationDecision? = nil) -> [String: Any] {
        let status = callbackStatus(silenceLimit, now)
        let current = status == "recent"
        var fields: [String: Any] = [
            "callback_status": status,
            "position_status": current ? evidence.position : "unknown",
            "quality_status": current ? lastFix?.qualityLabel ?? "unknown" : "unknown",
            "awaiting_second_fix": decision?.awaitingSecondFix ?? false,
            "candidate_expired": decision?.candidateExpired ?? false
        ]
        if let initialReason { fields["initial_reason"] = initialReason }
        if fixed {
            func elapsed(_ origin: TimeInterval?) -> Double? {
                origin.map { (max(0, now - $0) * 1000).rounded() / 1000 }
            }
            fields["since_services_restored_s"] = elapsed(servicesRestoredAt)
            fields["since_subscription_s"] = elapsed(subscribedAt)
            fields["since_first_accessory_fix_s"] = elapsed(firstAccessoryAt)
            fields["since_confirmation_s"] = elapsed(confirmedAt)
            fields["reference_status"] = (referenceExpiresAt.map { now >= $0 } == true) ? "expired" : evidence.referenceStatus
            fields["has_historical_confirmation"] = hasHistoricalConfirmation
            if let histAt = lastHistoricalMatchAt {
                fields["last_historical_match_s"] = (max(0, now - histAt) * 1000).rounded() / 1000
            }
        }
        if let d = decision {
            fields["awaiting_recovery_dwell"] = d.awaitingRecoveryDwell
            fields["requires_strict_reconfirmation"] = d.requiresStrictReconfirmation
            if let remaining = d.dwellRemainingSeconds {
                fields["dwell_remaining_s"] = (remaining * 1000).rounded() / 1000
            }
            fields["valid_sample_count"] = d.validSampleCount
            fields["required_fixes"] = d.requiredFixes
            fields["vertical_risk"] = d.verticalRiskActive
            fields["awaiting_update_s"] = (d.awaitingUpdateThreshold * 1000).rounded() / 1000
            fields["pairing_window_s"] = (d.candidatePairingWindow * 1000).rounded() / 1000
            fields["stall_threshold_s"] = (d.prolongedSilenceThreshold * 1000).rounded() / 1000
            if let obs = d.observedInterval {
                fields["observed_interval_s"] = (obs * 1000).rounded() / 1000
            }
            if let remaining = d.candidateRemainingSeconds {
                fields["candidate_remaining_s"] = (remaining * 1000).rounded() / 1000
            }
            if let resetReason = d.candidateResetReason {
                fields["candidate_reset_reason"] = resetReason
            }
        }
        if let lastAccepted, let fix = lastFix {
            fields["last_fix_source"] = fix.sourceLabel
            fields["last_fix_age_s"] = ((max(0, now - lastAccepted.processedAt) + fix.age) * 1000).rounded() / 1000
            if fix.distance.isFinite { fields["last_fix_distance_m"] = (fix.distance * 100).rounded() / 100 }
            if fix.horizontal.isFinite { fields["last_fix_accuracy_m"] = (fix.horizontal * 100).rounded() / 100 }
            if fix.vertical.isFinite, fix.vertical >= 0 {
                fields["last_fix_vert_acc_m"] = (fix.vertical * 100).rounded() / 100
            }
            if current {
                fields["movement_band"] = movement
                if fixed {
                    fields["baseline_relation"] = evidence.baselineRelation
                    fields["device_streak"] = evidence.deviceStreak
                    fields["outside_streak"] = evidence.outsideStreak
                    if evidence.farNonAccessoryStreak > 0 {
                        fields["far_non_accessory_streak"] = evidence.farNonAccessoryStreak
                    }
                }
            }
        }
        if let notice = notice(silenceLimit: silenceLimit, now: now, decision: decision) {
            fields["notice"] = notice.rawValue
        }
        return fields
    }

    /// A fresh system reading can justify waiting for a subscription to return.
    /// It never satisfies the subscription or ACK prerequisites for confirmation.
    func matchingWhileUnsubscribed(silenceLimit: TimeInterval, now: TimeInterval) -> Bool {
        guard fixed, hasHistoricalConfirmation, let fix = lastFix,
              !fix.subscribed, fix.fresh, fix.accessory == true, fix.simulated == false,
              !fix.lowAccuracy, fix.distance.isFinite, fix.distance >= 0, fix.distance < fix.tolerance else {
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
        reconnecting: Bool,
        silenceLimit: TimeInterval,
        refreshRequested: Bool = false,
        guideActive: Bool = false,
        recovery: LocationLossRecovery? = nil,
        now: TimeInterval = LocationDiagnosticClock.now
    ) -> FixedLocationPresentation {
        typealias Presentation = FixedLocationPresentation
        guard !permissionBlocked, !reducedAccuracy else { return Presentation(detail: .serviceFault) }
        let waiting: FixedLocationDetail = hasHistoricalConfirmation || decision.hasConfirmedTarget
            ? .awaitingUpdate : .waitingInitialConfirmation
        func result(_ detail: FixedLocationDetail, _ action: Presentation.Action,
                    notice: LocationNotice? = nil) -> Presentation {
            guard let recovery, !guideActive, decision.state != .confirmed else {
                return Presentation(detail: detail, notice: notice, action: guideActive ? .none : action)
            }
            // A current quality advisory takes precedence over the previous attempt's failure.
            if recovery.phase == .failed, notice?.isQualityWarning == true, !refreshRequested {
                return Presentation(detail: detail, notice: notice, action: .manualRefresh)
            }
            let canRetry = recovery.phase == .reviewing && detail.status == .deviated
            return Presentation(detail: detail, notice: notice, action: canRetry ? .recommendRecovery : .manualRefresh,
                                recovery: recovery)
        }
        // A failed recovery describes the previous attempt. Current measurements still count.
        if !subscribed, recovery != nil || (authenticated && !reconnecting),
           matchingWhileUnsubscribed(silenceLimit: silenceLimit, now: now) {
            let action: Presentation.Action = recovery == nil ? .optionalRecovery : .manualRefresh
            return Presentation(detail: .awaitingUpdate, action: guideActive ? .none : action)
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

        switch callbackStatus(silenceLimit, now) {
        case "recent":
            if evidence.notice == .nearBaseline {
                return result(.suspectedSnapback, .recommendRecovery, notice: .nearBaseline)
            }
            if evidence.position == "outside_target" { return result(.sustainedDeviation, .recommendRecovery) }
            if evidence.notice == .checkingDeviation {
                return result(.reviewingDeviation, refreshRequested ? .recommendRecovery : .none)
            }
            if decision.state == .confirmed {
                return Presentation(detail: decision.verticalRiskActive ? .horizontalMatchVerticalRisk : .confirmed)
            }
            if let notice = evidence.notice, [.lowAccuracy, .unknownSource, .deviceSource, .unusable].contains(notice) {
                return result(.qualityInsufficient, refreshRequested ? .recommendRecovery : .manualRefresh, notice: notice)
            }
        case "unusable":
            return result(.qualityInsufficient, refreshRequested ? .recommendRecovery : .manualRefresh, notice: .unusable)
        default: break
        }
        if waiting == .waitingInitialConfirmation {
            return result(waiting, refreshRequested ? .recommendRecovery : .manualRefresh)
        }
        return result(waiting, refreshRequested ? .optionalRecovery : .none)
    }

    func measuredSummary(decision: ConfirmationDecision, accuracyDegrading: Bool = false) -> FixedMeasuredSummary? {
        if let fix = lastFix, fix.distance.isFinite {
            let acc = fix.horizontal.isFinite && fix.horizontal >= 0 ? fix.horizontal : nil
            return FixedMeasuredSummary(
                distanceMeters: fix.distance,
                horizontalAccuracyMeters: acc,
                measuredAt: lastAccepted.map { $0.processedAt - fix.age },
                isHistorical: false,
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
        movementBand: String = "unknown",
        now: TimeInterval = LocationDiagnosticClock.now,
        wallTime: Date = Date(),
        decision: ConfirmationDecision? = nil,
        positionEvidence: LocationEvidence? = nil
    ) -> [String: Any]? {
        guard sessionID != nil else { return nil }
        samples += 1
        let arrival = min(now, delivery?.receivedAt ?? now)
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
        var afterStallRequest: TimeInterval?
        if case let .requested(at) = stallWatch {
            afterStallRequest = max(0, now - at)
            stallWatch = nil
        }
        recordCallback(delivery, now: now)
        lastAccepted = SampleTiming(callback: callbackCount, receivedAt: arrival, processedAt: now)
        lastFix = fix
        movement = movementBand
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
                    stallWatch = .armed(since: now)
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
        let report = firstForegroundFix || afterStallRequest != nil || sourceChanged || verticalRiskChanged
            || departure || repeatedUnlinkedDeparture || baselineChanged || lastSample == nil
            || now - (lastSample ?? now) >= interval || (acceptedGap ?? 0) >= silenceLimit
        guard report || history.canBuffer(at: now) else { return nil }
        var fields = fix.fields
        delivery?.addDiagnosticFields(to: &fields, includeTiming: true)
        // has_ack is evaluated at processing time. Preserve the receipt count even for backfilled rows.
        if let receipt = delivery?.activity, let ackCountAtProcessing, receipt.ackCount != ackCountAtProcessing {
            fields["ack_count_at_processing"] = ackCountAtProcessing
        }
        fields["reason"] = decision?.awaitingRecoveryDwell == true ? "awaiting_dwell"
            : (awaitingSecond ? "awaiting_stability" : fix.reason.rawValue)
        fields["confirmed"] = state == .confirmed
        fields["state"] = state.rawValue
        fields["has_lock"] = state.hasLock
        if let decision {
            fields["vertical_risk"] = decision.verticalRiskActive
            fields["valid_sample_count"] = decision.validSampleCount
            fields["required_fixes"] = decision.requiredFixes
        } else if verticalRiskNow {
            fields["vertical_risk"] = true
        }
        if let gap { fields["callback_gap_s"] = (gap * 1000).rounded() / 1000 }
        if let acceptedGap { fields["accepted_gap_s"] = (acceptedGap * 1000).rounded() / 1000 }
        // The preceding accepted fix can be older than the ten-second history buffer.
        if let previousFix, let previousTiming, previousFix.sourceLabel != fix.sourceLabel {
            let arrivalGap = max(0, arrival - previousTiming.receivedAt)
            fields["previous_fix_source"] = previousFix.sourceLabel
            fields["source_change_gap_s"] = (arrivalGap * 1000).rounded() / 1000
            for (key, value) in [("previous_fix_distance_m", previousFix.distance),
                                 ("previous_fix_accuracy_m", previousFix.horizontal),
                                 ("previous_fix_vert_acc_m", previousFix.vertical)] where value.isFinite && value >= 0 {
                fields[key] = (value * 100).rounded() / 100
            }
        }
        if let afterStallRequest { fields["after_stall_request_s"] = (afterStallRequest * 1000).rounded() / 1000 }
        if !report {
            fields.merge(context(now: now)) { current, _ in current }
            fields.merge(evidenceFields(silenceLimit: silenceLimit, now: now, decision: decision)) { current, _ in current }
            history.buffer(fields, at: now, wallTime: wallTime)
            return nil
        }
        lastSample = now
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

import Foundation
import Network

/// The path available to the app. This does not identify a Wi-Fi network or the user's radio settings.
enum DiagnosticNetwork: String {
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
    private(set) var network: DiagnosticNetwork = .unknown
    private(set) var sessionID: UUID?
    private(set) var recoverySessionID: UUID?
    private var startedAt: TimeInterval = 0
    private var lastCallback: TimeInterval?
    private var lastAccepted: TimeInterval?
    private var lastMatch: TimeInterval?
    private var lastMatchAge: TimeInterval = 0
    private var lastConfirmedCallback: TimeInterval?
    private var stoppedAt: TimeInterval?
    private var lastSample: TimeInterval?
    private var lastReason: LocationFixAssessment.Reason?
    private var lastAccessory: Bool?
    private var lastSimulated: Bool?
    private var lastLowAccuracy = false
    private var samples = 0
    private var ignored: [LocationObservationWindow.Rejection: Int] = [:]
    private var revision = 0
    private(set) var confirmations = 0
    private(set) var losses = 0

    mutating func start(_ id: UUID, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let currentNetwork = network
        self = Self()
        network = currentNetwork
        sessionID = id
        startedAt = now
    }

    mutating func end(willRecover: Bool) {
        recoverySessionID = willRecover ? sessionID : nil
        sessionID = nil
    }

    mutating func finishRecovery() {
        recoverySessionID = nil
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

    mutating func targetChanged() {
        revision += 1
        lastSample = nil
        lastCallback = nil
        lastAccepted = nil
        lastMatch = nil
        lastConfirmedCallback = nil
    }

    // A subscription interruption can also be caused by reconnecting. It doesn't prove
    // that the system's Location Services switch was off.
    mutating func subscriptionStopped(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if stoppedAt == nil { stoppedAt = now }
    }

    mutating func subscriptionResumed(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> TimeInterval? {
        guard let stoppedAt else { return nil }
        self.stoppedAt = nil
        lastSample = nil
        return (max(0, now - stoppedAt) * 1000).rounded() / 1000
    }

    mutating func recordConfirmation() { confirmations += 1 }
    mutating func recordLoss() { losses += 1 }
    mutating func recordIgnoredSample(
        _ reason: LocationObservationWindow.Rejection, now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        guard sessionID != nil else { return }
        lastCallback = now
        ignored[reason, default: 0] += 1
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

    func timeoutReason(silenceLimit: TimeInterval, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> String {
        // A delayed recovery candidate can expire before its arrival gap reaches
        // the silence limit. Only callbacks after that match can explain the loss.
        let matchExpired = lastMatch.map { now - $0 + lastMatchAge >= silenceLimit } ?? false
        let baseline = (matchExpired ? lastMatch : lastConfirmedCallback) ?? -.infinity
        guard let lastCallback, lastCallback > baseline, now - lastCallback < silenceLimit else { return "callback_timeout" }
        guard let lastAccepted, lastAccepted > baseline, now - lastAccepted < silenceLimit else { return "fix_timeout" }
        return "quality_timeout"
    }

    func context(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [String: Any] {
        var fields: [String: Any] = ["network": network.rawValue]
        guard sessionID != nil else { return fields }
        fields["elapsed_s"] = (max(0, now - startedAt) * 1000).rounded() / 1000
        fields["target_revision"] = revision
        fields["sample_count"] = samples
        if !ignored.isEmpty {
            fields["ignored_samples"] = ignored.values.reduce(0, +)
            for (reason, count) in ignored { fields[reason.rawValue] = count }
        }
        if let lastCallback {
            fields["last_callback_s"] = (max(0, now - lastCallback) * 1000).rounded() / 1000
        }
        if let lastAccepted {
            fields["last_accepted_s"] = (max(0, now - lastAccepted) * 1000).rounded() / 1000
        }
        if let lastMatch {
            fields["last_match_s"] = (max(0, now - lastMatch) * 1000).rounded() / 1000
        }
        return fields
    }

    /// Source transitions are evidence even while the confirmation state stays unchanged.
    /// Limit fluctuating reasons to once per two seconds and healthy heartbeats to once per minute.
    mutating func observe(
        _ fix: LocationFixAssessment,
        state: LocationConfirmationFilter.State,
        silenceLimit: TimeInterval = 10,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> [String: Any]? {
        guard sessionID != nil else { return nil }
        samples += 1
        let gap = lastCallback.map { max(0, now - $0) }
        let acceptedGap = lastAccepted.map { max(0, now - $0) }
        lastCallback = now
        lastAccepted = now
        if fix.reason == .matched {
            lastMatch = now
            lastMatchAge = fix.age
            if state == .confirmed { lastConfirmedCallback = now }
        }
        let sourceChanged = fix.accessory != lastAccessory || fix.simulated != lastSimulated
        let changed = fix.reason != lastReason || fix.lowAccuracy != lastLowAccuracy
        let interval: TimeInterval = changed ? 2 : (fix.reason == .matched && !fix.lowAccuracy ? 60 : 15)
        if !sourceChanged, let lastSample, now - lastSample < interval, (acceptedGap ?? 0) < silenceLimit { return nil }
        lastSample = now
        lastAccessory = fix.accessory
        lastSimulated = fix.simulated
        lastReason = fix.reason
        lastLowAccuracy = fix.lowAccuracy
        var fields = fix.fields
        fields["reason"] = fix.reason == .matched && state != .confirmed ? "awaiting_stability" : fix.reason.rawValue
        fields["confirmed"] = state == .confirmed
        fields["state"] = state.rawValue
        if let gap { fields["callback_gap_s"] = (gap * 1000).rounded() / 1000 }
        if let acceptedGap { fields["accepted_gap_s"] = (acceptedGap * 1000).rounded() / 1000 }
        return fields
    }
}

import Foundation

/// One fixed-target delivery outage. A new transport subscription changes which
/// measurements may confirm the target, but does not change this clock.
struct LocationStallRecovery {
    enum Trigger: String {
        case foreground, manual, watchdog, subscription
        case postRefresh = "post_refresh"
    }

    enum Reason: String {
        case requested, applied, cancelled, failed
        case sampleReceived = "sample_received"
        case noSample = "no_sample"
    }

    struct Request: Equatable {
        let id = UUID()
        let trigger: Trigger
        let requestedAt: TimeInterval
    }

    struct Report {
        let request: Request
        let reason: Reason
        var verificationDeadline: TimeInterval?

        var fields: [String: Any] {
            ["stall_trigger": request.trigger.rawValue, "reason": reason.rawValue]
        }
    }

    private enum Phase {
        case idle
        case armed
        case servicesRestored(at: TimeInterval)
        case requested(Request)
        case observing(Request, appliedAt: TimeInterval, deadline: TimeInterval)
        case exhausted
    }

    static let alertDelay: TimeInterval = 120
    private var phase = Phase.idle
    private var lastAcceptedAt: TimeInterval?
    private var nudged = false

    /// The raw callback watchdog is the fallback for sessions without a delivery policy.
    static func needsFallbackNudge(handled: Bool?, reference: TimeInterval?, now: TimeInterval) -> Bool {
        guard handled != true, let reference else { return false }
        return now - reference >= LocationConfirmationFilter.stallTimeout
    }

    var isRecovering: Bool {
        switch phase {
        case .requested, .observing: return true
        default: return false
        }
    }

    /// The subscription wait that initiated this restart still owns its link deadline.
    var isSubscriptionRestart: Bool {
        switch phase {
        case .requested(let request), .observing(let request, _, _): return request.trigger == .subscription
        default: return false
        }
    }

    var isArmed: Bool {
        if case .armed = phase { return true }
        return false
    }

    var exhausted: Bool {
        if case .exhausted = phase { return true }
        return false
    }

    var awaitingServiceFix: Bool {
        if case .servicesRestored = phase { return true }
        return false
    }

    func alertDeadline(for decision: ConfirmationDecision) -> TimeInterval? {
        guard decision.hasConfirmedTarget else { return nil }
        return lastAcceptedAt.map { $0 + Self.alertDelay }
    }

    func deadline(for decision: ConfirmationDecision) -> TimeInterval? {
        switch phase {
        case .armed: return lastAcceptedAt.map { $0 + decision.prolongedSilenceThreshold }
        case .servicesRestored(let start): return start + decision.awaitingUpdateThreshold
        case .observing(_, _, let deadline): return deadline
        default: return nil
        }
    }

    func isDue(_ decision: ConfirmationDecision, at now: TimeInterval) -> Bool {
        guard !isRecovering, let deadline = deadline(for: decision) else { return false }
        return now >= deadline && decision.state != .confirmed && !decision.isWaitingForEvidence
    }

    mutating func servicesRestored(at now: TimeInterval) {
        self = Self()
        phase = .servicesRestored(at: now)
    }

    mutating func endServiceWait() {
        if awaitingServiceFix { phase = .idle }
    }

    mutating func takeNudge() -> Bool {
        guard !nudged else { return false }
        nudged = true
        return true
    }

    mutating func request(_ trigger: Trigger, at now: TimeInterval) -> Request {
        let source = awaitingServiceFix && trigger != .subscription ? Trigger.postRefresh : trigger
        let request = Request(trigger: source, requestedAt: now)
        phase = .requested(request)
        return request
    }

    func isPending(_ request: Request) -> Bool {
        guard case .requested(let pending) = phase else { return false }
        return pending == request
    }

    /// Only the completion of the outstanding physical operation can start the timer.
    mutating func complete(_ request: Request, started: Bool, at now: TimeInterval,
                           timeout: TimeInterval) -> Report? {
        guard isPending(request) else { return nil }
        phase = started ? .observing(request, appliedAt: now, deadline: now + timeout) : .exhausted
        return Report(request: request, reason: started ? .applied : .failed)
    }

    /// A delayed callback may reach the main actor after the restart.
    func acceptsDelivery(receivedAt: TimeInterval) -> Bool {
        switch phase {
        case .requested: return false
        case .observing(_, let applied, _): return receivedAt >= applied
        default: return true
        }
    }

    /// Compare the absolute deadline before any reading, reconnect or cancellation.
    mutating func settle(at now: TimeInterval, cancelling: Bool = false) -> Report? {
        defer { if cancelling { self = Self() } }
        switch phase {
        case .observing(let request, _, let deadline) where now >= deadline:
            phase = .exhausted
            return Report(request: request, reason: .noSample)
        case .requested(let request), .observing(let request, _, _):
            return cancelling ? Report(request: request, reason: .cancelled) : nil
        default: return nil
        }
    }

    /// Only admitted, timestamp-checked measurements enter here. A poor fix
    /// restores delivery. Only confirmation grants another restart.
    mutating func accepted(at now: TimeInterval, confirmed: Bool) -> Report? {
        var report = settle(at: now)
        if case .observing(let request, _, let deadline) = phase {
            report = Report(request: request, reason: .sampleReceived, verificationDeadline: deadline)
            phase = .exhausted
        }
        lastAcceptedAt = now
        nudged = false
        endServiceWait()
        if confirmed { phase = .armed }
        return report
    }
}

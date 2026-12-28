import Foundation

/// The session owns the physical listener. A target's silence is diagnostic
/// evidence only. Service restoration and actual listener operations have timers.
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
        let attempt: Int
        /// Only a first attempt triggered by the delivery deadline has a silence threshold.
        let silenceThreshold: TimeInterval?
    }

    struct Report {
        let request: Request
        let reason: Reason
        var verificationDeadline: TimeInterval?
    }

    private enum Phase {
        case idle
        case armed(minimumSilence: TimeInterval)
        case servicesRestored(at: TimeInterval)
        case requested(Request)
        case observing(Request, appliedAt: TimeInterval, deadline: TimeInterval)
        case backoff(until: TimeInterval)
        case exhausted(delivered: Bool)
    }

    private static let retryDelay: TimeInterval = 30
    private var phase = Phase.idle
    private var lastAcceptedAt: TimeInterval?

    /// The raw callback watchdog is the fallback for sessions without a delivery policy.
    static func needsFallbackNudge(handled: Bool?, reference: TimeInterval?, now: TimeInterval) -> Bool {
        guard handled != true, let reference else { return false }
        return now - reference >= LocationConfirmationFilter.stallTimeout
    }

    var isIdle: Bool {
        if case .idle = phase { return true }
        return false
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

    var isBackingOff: Bool {
        if case .backoff = phase { return true }
        return false
    }

    var exhausted: Bool {
        if case .exhausted = phase { return true }
        return false
    }

    var deliveryFailed: Bool {
        if case .exhausted(delivered: false) = phase { return true }
        return false
    }

    var awaitingServiceFix: Bool {
        if case .servicesRestored = phase { return true }
        return false
    }

    mutating func targetChanged(at now: TimeInterval) -> Report? {
        lastAcceptedAt = nil
        // Finish an actual stop/start gap. Once the listener has started, retire
        // its old verification deadline so the next target gets its full window.
        if case .requested = phase { return nil }
        return settle(at: now, cancelling: true)
    }

    func silenceThreshold(for decision: ConfirmationDecision) -> TimeInterval {
        switch phase {
        case .armed(let minimumSilence):
            return max(minimumSilence, decision.prolongedSilenceThreshold)
        case .requested(let request), .observing(let request, _, _):
            return request.silenceThreshold ?? decision.prolongedSilenceThreshold
        default:
            return decision.prolongedSilenceThreshold
        }
    }

    func deadline(for decision: ConfirmationDecision, manual: Bool = false) -> TimeInterval? {
        switch phase {
        case .armed where manual: return lastAcceptedAt.map { $0 + silenceThreshold(for: decision) }
        case .servicesRestored(let start): return start + decision.awaitingUpdateThreshold
        case .observing(_, _, let deadline): return deadline
        case .backoff(let deadline): return deadline
        default: return nil
        }
    }

    func isDue(_ decision: ConfirmationDecision, at now: TimeInterval, manual: Bool = false) -> Bool {
        guard !isRecovering, let deadline = deadline(for: decision, manual: manual) else { return false }
        return now >= deadline && decision.state != .confirmed && !decision.isWaitingForEvidence
    }

    mutating func servicesRestored(at now: TimeInterval) {
        self = Self()
        phase = .servicesRestored(at: now)
    }

    mutating func endServiceWait() {
        if awaitingServiceFix { phase = .idle }
    }

    mutating func request(_ trigger: Trigger, at now: TimeInterval, silenceThreshold: TimeInterval? = nil) -> Request {
        let source = awaitingServiceFix && trigger != .subscription ? Trigger.postRefresh : trigger
        let request = Request(trigger: source, requestedAt: now, attempt: isBackingOff ? 2 : 1,
                              silenceThreshold: silenceThreshold)
        phase = .requested(request)
        return request
    }

    func isPending(_ request: Request) -> Bool {
        guard case .requested(let pending) = phase else { return false }
        return pending == request
    }

    /// A newly authorized listener has no accepted delivery yet. Its guide owns
    /// the next step. Only an established feed gets one delayed second attempt.
    private func afterFailure(_ request: Request, at failure: TimeInterval) -> Phase {
        guard request.attempt == 1, lastAcceptedAt != nil else { return .exhausted(delivered: false) }
        return .backoff(until: failure + Self.retryDelay)
    }

    /// Only the completion of the outstanding physical operation can start the timer.
    mutating func complete(_ request: Request, started: Bool, at now: TimeInterval,
                           timeout: TimeInterval) -> Report? {
        guard isPending(request) else { return nil }
        guard started else {
            phase = afterFailure(request, at: now)
            return Report(request: request, reason: .failed)
        }
        let deadline = now + timeout
        phase = .observing(request, appliedAt: now, deadline: deadline)
        return Report(request: request, reason: .applied, verificationDeadline: deadline)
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
            phase = afterFailure(request, at: deadline)
            return Report(request: request, reason: .noSample)
        case .requested(let request), .observing(let request, _, _):
            return cancelling ? Report(request: request, reason: .cancelled) : nil
        default: return nil
        }
    }

    /// Only admitted, timestamp-checked measurements enter here. A poor fix
    /// restores delivery. Only confirmation grants another restart.
    mutating func accepted(at now: TimeInterval, confirmed: Bool, minimumSilence: TimeInterval = 0) -> Report? {
        var report = settle(at: now)
        if case .observing(let request, _, let deadline) = phase {
            report = Report(request: request, reason: .sampleReceived, verificationDeadline: deadline)
        }
        lastAcceptedAt = now
        if confirmed || isArmed {
            // Resetting target cadence cannot shorten this reading's watch.
            // A newly negotiated slower subscription may still extend it.
            phase = .armed(minimumSilence: minimumSilence)
        } else if isRecovering || isBackingOff || deliveryFailed {
            phase = .exhausted(delivered: true)
        } else {
            endServiceWait()
        }
        return report
    }
}

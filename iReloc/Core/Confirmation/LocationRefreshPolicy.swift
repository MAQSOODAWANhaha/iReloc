import Foundation

enum LocationRefreshRequest {
    case automatic, explicit, disabled

    init(parameter: String?) {
        switch parameter {
        case "1": self = .explicit
        case "0": self = .disabled
        default: self = .automatic
        }
    }

    func shouldStart(_ decision: ConfirmationDecision, recoveringUpdates: Bool = false,
                     observingPosition: Bool = false) -> Bool {
        switch self {
        case .disabled: return false
        case .explicit: return true
        case .automatic:
            return !recoveringUpdates && !observingPosition && !decision.hasConfirmedTarget
                && decision.state != .confirmed && !decision.isWaitingForEvidence
        }
    }
}

extension ConfirmationDecision {
    var isWaitingForEvidence: Bool { awaitingSecondFix || awaitingRecoveryDwell }

    func retryBlockedReason(reconnecting: Bool, guideActive: Bool, inCooldown: Bool, fixed: Bool = true) -> String? {
        if state == .confirmed { return "already_confirmed" }
        if reconnecting { return "reconnecting" }
        if guideActive { return "guide_active" }
        if fixed && awaitingRecoveryDwell { return "awaiting_dwell" }
        if fixed && awaitingSecondFix { return "awaiting_second_fix" }
        return inCooldown ? "cooldown" : nil
    }
}

/// A late candidate can hide a prompt after the watchdog has already finished.
/// Keep the unanswered review until confirmation, disqualification or expiry.
struct LocationRefreshReview {
    private var pendingReason: String?
    private var advisorySent = false

    var observingSubscription: Bool {
        pendingReason == "subscription_timeout" && advisorySent
    }

    /// A deferred PiP review belongs to the authorization cycle, even when
    /// the link changes while waiting for better quality or foreground access.
    mutating func subscriptionChanged() {
        if pendingReason != "post_refresh_timeout" { self = Self() }
    }

    mutating func request(_ reason: String) {
        if reason != pendingReason { advisorySent = false }
        pendingReason = reason
    }

    mutating func takeIfReady(_ decision: ConfirmationDecision, promptVisible: Bool,
                              observingQuality: Bool = false) -> String? {
        if decision.state == .confirmed {
            self = Self()
            return nil
        }
        if promptVisible && pendingReason == nil && (decision.isWaitingForEvidence || observingQuality) {
            pendingReason = decision.hasConfirmedTarget || decision.state == .recovering
                ? "recovery_timeout" : "confirmation_timeout"
        }
        if decision.isWaitingForEvidence { return nil }
        guard let pendingReason else { return nil }
        if observingQuality {
            guard !advisorySent else { return nil }
            advisorySent = true
        } else {
            self = Self()
        }
        return pendingReason
    }
}

import Foundation

/// Explanation for a fixed target. This never grants or releases a movement lock.
enum LocationNotice: String, Equatable, Sendable, CaseIterable {
    case waitingForSecond = "waiting_for_second"
    case lowAccuracy = "low_accuracy"
    case verticalTrend = "vertical_trend"
    case noUpdates = "no_updates"
    case unusable
    case unknownSource = "unknown_source"
    case outsideTarget = "outside_target"
    case nearBaseline = "near_baseline"
    case deviceSource = "device_source"
    case checkingDeviation = "checking_deviation"

    var isQualityWarning: Bool { self == .lowAccuracy || self == .verticalTrend }
}

enum FixedLocationStatus: String, CaseIterable, Sendable {
    case waiting = "waiting_initial_confirmation"
    case confirmed
    case review
    case deviated = "sustained_deviation"
    case serviceFault = "service_fault"
}

/// Keep the detailed display_state codes stable for existing diagnostic exports.
enum FixedLocationDetail: String, Sendable, CaseIterable {
    case confirmed = "confirmed"
    case horizontalMatchVerticalRisk = "horizontal_match_vertical_risk"
    case waitingInitialConfirmation = "waiting_initial_confirmation"
    case awaitingUpdate = "awaiting_update"
    case qualityInsufficient = "quality_insufficient"
    case reviewingDeviation = "reviewing_deviation"
    case sustainedDeviation = "sustained_deviation"
    case suspectedSnapback = "suspected_snapback"
    case serviceFault = "service_fault"

    var status: FixedLocationStatus {
        switch self {
        case .waitingInitialConfirmation: return .waiting
        case .confirmed, .horizontalMatchVerticalRisk: return .confirmed
        case .awaitingUpdate, .qualityInsufficient, .reviewingDeviation: return .review
        case .sustainedDeviation, .suspectedSnapback: return .deviated
        case .serviceFault: return .serviceFault
        }
    }
}

/// Temporary work that takes precedence over the last fixed-position result.
/// While it is in flight the map shows progress without offering another retry.
enum FixedLocationProgress: String, Sendable {
    case connecting, reconnecting, waitingSubscription, waitingForSecond, awaitingDwell, restoringUpdates
}

/// Publish controls together. A measurement alone must not redraw the map.
struct FixedLocationPresentation: Equatable, Sendable {
    enum Action: Equatable, Sendable {
        case none, manualRefresh, recommendRecovery
    }

    let detail: FixedLocationDetail
    var progress: FixedLocationProgress? = nil
    var notice: LocationNotice? = nil
    var action: Action = .none
    var recovery: LocationLossRecovery? = nil
    var recoveryHint: LocationLossRecovery.FailureReason? = nil
    /// Only presented while waiting for another system reading after a match.
    var trafficHealthy: Bool? = nil
}

/// Snapshot of system-reported measurement vs target for fixed-target UI.
struct FixedMeasuredSummary: Equatable, Sendable {
    let distanceMeters: Double?
    let horizontalAccuracyMeters: Double?
    let measuredAt: TimeInterval?
    let isHistorical: Bool
    let deviationStreak: Int
    let verticalRisk: Bool
    var accuracyDegrading = false

    func age(at now: TimeInterval) -> TimeInterval? {
        guard let measuredAt, now >= measuredAt else { return nil }
        return now - measuredAt
    }

    func elapsedSeconds(at now: TimeInterval) -> Int? {
        guard let age = age(at: now) else { return nil }
        return Int(exactly: age.rounded(.down))
    }
}

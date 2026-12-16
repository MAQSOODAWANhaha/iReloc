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

import Combine
import Foundation

/// Dual-channel in-memory protocol and diagnostics log store isolated from `iRelocViewModel`.
///
/// Diagnostic decisions/measurements and high-volume transport traffic share one chronological
/// timeline but use independent retention budgets so reconnect bursts cannot evict evidence.
@MainActor
public final class ProtocolLogStore: ObservableObject {
    // The default timeline is a view only. Retention and full export are independent.
    static let businessEventNames: Set<String> = [
        "session_started", "session_stop_requested", "session_ended", "target_changed",
        "accessory_location_confirmed", "location_quality_degraded", "location_quality_recovered",
        "accessory_lock_lost", "location_update_silent", "location_observation_advisory", "location_recovery_result",
        "authorization_changed", "reduced_accuracy_detected", "refresh_required", "refresh_started",
        "manual_retry", "manual_retry_blocked", "real_location_recovery_started",
        "real_location_restored", "real_location_recovery_ended",
        "trajectory_lock_released", "joystick_lock_released", "trajectory_held_for_relock", "joystick_held_for_relock",
        "error"
    ]

    static func isBusinessEvent(_ event: ProtocolEvent) -> Bool {
        businessEventNames.contains(event.name) || (event.name == "location_sample" && event.isDeviationTransition)
    }

    // Reserve space for decisions, measurements and user actions. Repeated transport
    // errors and reconnect handshakes use the transport budget even in the Diagnostics tab.
    private static let retainedDiagnosticNames = businessEventNames.union([
        "app_background", "app_foreground", "keepalive_background_session", "location_silence_notified",
        "network_changed", "network_offline_lock_boost", "location_sample", "location_error",
        "location_batch_source_changed", "location_batch_device_observed", "accessory_screening_blocked",
        "refresh_countdown_started", "location_stall_recovery", "location_drift_nudge", "location_drift_result",
        "auto_lock_reconnect", "location_loss_notified", "settings_url_opened", "finished", "stopped"
    ])

    public static let diagnosticEventNames = retainedDiagnosticNames.union([
        "subscription_resumed", "keepalive_prepared", "keepalive_location_activated",
        "post_refresh_wake_subscription", "post_refresh_soft_reconnect", "auto_lock_nudge",
        "auto_subscription_pulse", "auto_subscription_reconnect", "auto_subscription_recovery_after_stop",
        "keepalive_refreshed", "keepalive_location_stalled_nudged", "keepalive_location_restarted",
        "keepalive_location_pulsed", "keepalive_location_nudged",
        "keepalive_location_resumed_after_pause", "virtual_accessory_reconnecting",
        "virtual_accessory_error", "virtual_accessory_input_rejected", "virtual_accessory_output_failed",
        "virtual_accessory_closed", "virtual_accessory_cleanup_error", "iap2_link_reset_sent", "link_ready", "identification_accepted",
        "authentication_succeeded", "location_requested", "location_stopped"
    ])

    private static let diagnosticCapacity = 500
    private static let transportCapacity = 300
    private static let totalCapacity = diagnosticCapacity + transportCapacity

    @Published public private(set) var events: [ProtocolEvent] = []
    /// Parallel channel flags aligned with `events` to avoid repeated `Set<String>` lookups on eviction.
    private var diagnosticFlags: [Bool] = []
    private var diagnosticCount = 0
    private(set) var droppedDiagnosticEvents = 0
    private(set) var droppedTransportEvents = 0
    var droppedEvents: Int { droppedDiagnosticEvents + droppedTransportEvents }

    public init() {}

    public func append(_ event: ProtocolEvent) {
        insert(CollectionOfOne(event), into: &events)
    }

    func insertHistory(_ samples: [ProtocolEvent]) {
        guard !samples.isEmpty else { return }
        insert(samples, into: &events)
    }

    // One inout access to the published array keeps insertions and evictions in one update.
    private func insert<Batch: Collection>(_ samples: Batch, into ordered: inout [ProtocolEvent])
        where Batch.Element == ProtocolEvent {
        if samples.count > 1 {
            // A full channel can hold one extra entry until its oldest item is removed.
            let capacity = min(Self.totalCapacity + 1, ordered.count + samples.count)
            ordered.reserveCapacity(capacity)
            diagnosticFlags.reserveCapacity(capacity)
        }

        for sample in samples {
            let diagnostic = Self.retainedDiagnosticNames.contains(sample.name)
            let full = diagnostic ? diagnosticCount >= Self.diagnosticCapacity
                : ordered.count - diagnosticCount >= Self.transportCapacity

            // Insert after ties so a late delivery never overtakes an earlier arrival.
            if let last = ordered.last, last.timestamp > sample.timestamp {
                let index = Self.upperBoundIndex(for: sample.timestamp, in: ordered)
                ordered.insert(sample, at: index)
                diagnosticFlags.insert(diagnostic, at: index)
            } else {
                ordered.append(sample)
                diagnosticFlags.append(diagnostic)
            }

            if full, let oldest = diagnosticFlags.firstIndex(of: diagnostic) {
                ordered.remove(at: oldest)
                diagnosticFlags.remove(at: oldest)
                if diagnostic { droppedDiagnosticEvents += 1 }
                else { droppedTransportEvents += 1 }
            } else if diagnostic {
                diagnosticCount += 1
            }
        }
    }

    public func clear() {
        droppedDiagnosticEvents = 0
        droppedTransportEvents = 0
        diagnosticCount = 0
        diagnosticFlags.removeAll()
        events.removeAll()
    }

    func export(_ entry: ProtocolEvent? = nil) -> String {
        let containsFirst = entry == nil || entry?.id == events.first?.id
        return ProtocolLogExport.text(
            for: entry.map { [$0] } ?? events,
            droppedDiagnosticEvents: containsFirst ? droppedDiagnosticEvents : 0,
            droppedTransportEvents: containsFirst ? droppedTransportEvents : 0
        )
    }

    /// Returns the first index whose timestamp is strictly greater than `timestamp` (O(log n)).
    private static func upperBoundIndex(for timestamp: Date, in ordered: [ProtocolEvent]) -> Int {
        var low = 0
        var high = ordered.count
        while low < high {
            let mid = low + (high - low) / 2
            if ordered[mid].timestamp <= timestamp {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }
}

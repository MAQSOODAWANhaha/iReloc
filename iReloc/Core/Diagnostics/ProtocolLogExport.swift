import CoreFoundation
import Foundation

/// Clipboard output is a separate, allowlisted projection of local diagnostics.
/// Neither malformed input nor a newly introduced event may expose the original detail.
enum ProtocolLogExport {
    private static let timestampLock = NSLock()
    private static let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// The row's context menu uses the same projection as the full export.
    static func text(for event: ProtocolEvent) -> String {
        text(for: [event])
    }

    static func text(
        for events: [ProtocolEvent],
        droppedDiagnosticEvents: Int = 0,
        droppedTransportEvents: Int = 0
    ) -> String {
        return events.enumerated().map { index, event in
            let line = json(for: event,
                            diagnosticsDropped: index == 0 ? droppedDiagnosticEvents : 0,
                            transportDropped: index == 0 ? droppedTransportEvents : 0)
            let timestamp = timestampLock.withLock { timestampFormatter.string(from: event.timestamp) }
            return "[\(timestamp)] \(line)"
        }.joined(separator: "\n")
    }

    private static func json(for event: ProtocolEvent, diagnosticsDropped: Int, transportDropped: Int) -> String {
        let name = knownEvents.contains(event.name) ? event.name : "unknown"
        var output: [String: Any] = ["event": name]
        // All drop counts come from the store. Raw event details cannot supply or override them.
        if diagnosticsDropped > 0 || transportDropped > 0 {
            output["dropped_events"] = diagnosticsDropped + transportDropped
            output["dropped_diagnostic_events"] = diagnosticsDropped
            output["dropped_protocol_events"] = transportDropped
        }
        if let sessionID = event.sessionID { output["session_id"] = sessionID.uuidString }
        if event.isError { output["is_error"] = true }

        if name != "unknown",
           let fields = try? JSONSerialization.jsonObject(with: Data(event.detail.utf8)) as? [String: Any],
           fields["event"] == nil || fields["event"] as? String == name {
            for (key, value) in fields where key != "event" {
                if key == "recovery_failure_reason", fields["recovery_outcome"] as? String != "timeout" {
                    output["redacted"] = true
                    continue
                }
                if let safe = safeValue(value, for: key, event: name) {
                    output[key] = distances.contains(key) ? coarseDistance(safe) : safe
                } else {
                    output["redacted"] = true
                }
            }
        } else {
            output["redacted"] = true
        }
        guard let data = try? JSONSerialization.data(withJSONObject: output, options: [.sortedKeys]) else {
            return #"{"event":"unknown","redacted":true}"#
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static let distances: Set<String> = ["distance_m", "last_fix_distance_m", "previous_fix_distance_m"]

    /// An exact distance from a known target places the device on a narrow ring.
    /// Only readings around the target need their full precision.
    private static func coarseDistance(_ value: Any) -> Any {
        guard let meters = (value as? NSNumber)?.doubleValue, meters >= 100 else { return value }
        let step: Double = meters < 1_000 ? 100 : 1_000
        return (meters / step).rounded() * step
    }

    private static let knownEvents: Set<String> = [
        "session_started", "session_stop_requested", "session_ended", "network_changed", "location_sample", "location_error",
        "location_batch_source_changed", "location_batch_device_observed", "authorization_changed",
        "location_quality_degraded", "location_quality_recovered", "location_stall_recovery",
        "location_update_silent", "location_observation_advisory",
        "refresh_required", "refresh_started", "refresh_countdown_started", "subscription_resumed",
        "manual_retry", "manual_retry_blocked", "target_changed",
        "network_offline_lock_boost", "real_location_recovery_started", "real_location_restored", "real_location_recovery_ended",
        "auto_subscription_pulse", "auto_subscription_reconnect", "auto_subscription_recovery_after_stop",
        "auto_lock_nudge", "auto_lock_reconnect", "location_drift_nudge", "location_loss_notified",
        "location_silence_notified", "location_drift_result", "location_recovery_result",
        "reduced_accuracy_detected", "accessory_location_confirmed",
        "accessory_lock_lost", "accessory_screening_blocked", "post_refresh_wake_subscription",
        "post_refresh_soft_reconnect", "settings_url_opened", "trajectory_lock_released",
        "joystick_lock_released", "trajectory_held_for_relock", "joystick_held_for_relock",
        "virtual_accessory_reconnecting", "virtual_accessory_error", "virtual_accessory_published",
        "virtual_accessory_detection_confirmed", "virtual_accessory_input_rejected",
        "virtual_accessory_output_failed", "virtual_accessory_closed", "virtual_accessory_cleanup_error",
        "iap2_link_reset_sent", "message", "identification_accepted", "authentication_succeeded",
        "location_requested", "location_stopped", "kalman_reset_void_sent", "location_link_acknowledged",
        "finished", "stopped", "error", "location_void_sent", "link_ready", "retransmit",
        "keepalive_prepared", "keepalive_background_session", "keepalive_location_activated", "keepalive_location_nudged",
        "keepalive_location_pulsed", "keepalive_bridge_armed", "keepalive_refreshed",
        "keepalive_indicator_updated", "keepalive_location_restarted", "keepalive_location_stalled_nudged",
        "keepalive_location_resumed_after_pause", "app_background", "app_foreground"
    ]

    private static let numbers: Set<String> = Set([
        "attempt", "index", "control_session", "max_packet", "retransmit_ms", "count", "sats",
        "location_packets_acknowledged", "backoff_s", "code", "elapsed_s", "fix_age_s", "accuracy_m",
        "vert_acc_m", "distance_m", "max_distance_m", "vert_increases", "samples",
        "confirmations", "losses", "countdown_s", "last_callback_s", "callback_gap_s", "sample_count",
        "target_revision", "subscription_gap_s", "ignored_samples",
        "last_accepted_s", "last_match_s", "accepted_gap_s",
        "batch_count", "source_changes", "non_accessory_count", "fresh_device_count"
    ]).union(LocationObservationWindow.Rejection.allCases.map(\.rawValue))

    private static let flags: Set<String> = [
        "indicator", "endpoint_removed", "connection_removed", "identified", "authenticated",
        "is_frozen", "is_fresh", "is_subscribed", "has_ack", "confirmed", "is_guide_active",
        "is_accessory", "is_simulated", "first_known_accessory", "last_known_accessory"
    ]
    private static let accuracyEvents: Set<String> = [
        "location_sample", "accessory_location_confirmed", "accessory_lock_lost", "accessory_screening_blocked",
        "location_quality_degraded", "location_quality_recovered", "location_update_silent"
    ]
    static let sessionSummaryEvents: Set<String> = [
        "accessory_location_confirmed", "location_quality_recovered", "location_quality_degraded",
        "accessory_lock_lost", "location_update_silent", "location_recovery_result",
        "session_stop_requested", "session_ended"
    ]
    private static let sessionMeasurements: Set<String> = [
        "source_span_s", "session_best_horizontal_accuracy_m", "session_best_vertical_accuracy_m",
        "since_target_changed_s", "since_listener_started_s"
    ]
    static let evidenceEvents = accuracyEvents.union([
        "app_background", "app_foreground",
        "refresh_required", "network_changed", "manual_retry", "manual_retry_blocked", "session_ended", "session_stop_requested",
        "location_stall_recovery", "location_drift_nudge", "auto_lock_reconnect", "location_loss_notified",
        "location_silence_notified", "location_drift_result", "location_recovery_result",
        "keepalive_location_pulsed", "location_observation_advisory"
    ])
    private static let evidenceChoices: [String: Set<String>] = [
        "position_status": ["unknown", "uncertain", "near_target", "checking_deviation", "outside_target"],
        "quality_status": ["unknown", "vertical_trend", "low_accuracy", "nominal"],
        "callback_status": ["waiting", "recent", "silent", "unusable"],
        "last_fix_source": ["unknown", "simulated", "accessory", "non_accessory"],
        "baseline_relation": ["unknown", "near", "far"],
        "movement_band": ["unknown", "stationary", "local", "large"],
        "notice": Set(LocationNotice.allCases.map(\.rawValue)),
        "display_state": Set(FixedLocationDetail.allCases.map(\.rawValue)),
        "candidate_reset_reason": ["expired", "disqualified", "cadence_changed", "reconnecting", "interrupted", "confirmed", "target_changed"],
        "reference_status": ["valid", "expired", "unavailable"],
        "recovery_trigger": ["automatic", "manual"]
    ]
    private static let evidenceNumbers: Set<String> = [
        "last_fix_distance_m", "last_fix_accuracy_m", "last_fix_age_s", "device_streak", "outside_streak",
        "last_fix_vert_acc_m", "far_non_accessory_streak", "since_foreground_s",
        "send_gap_s", "ack_gap_s", "last_send_s", "last_ack_s", "background_duration_s",
        "background_loop_count", "background_send_count", "background_ack_count", "background_callback_count",
        "background_max_loop_gap_s", "background_max_send_gap_s", "background_max_ack_gap_s", "background_max_callback_gap_s",
        "observed_interval_s", "pairing_window_s", "awaiting_update_s", "stall_threshold_s",
        "valid_sample_count", "required_fixes", "candidate_remaining_s", "dwell_remaining_s", "last_historical_match_s",
        "sent_hdop", "sent_sats", "sent_offset_m",
        "since_services_restored_s", "since_subscription_s", "since_first_accessory_fix_s", "since_confirmation_s",
        "since_loss_s", "recovery_elapsed_s", "recovery_remaining_s",
        "best_horizontal_accuracy_m", "horizontal_growth_m", "vertical_growth_m"
    ]

    private static let networks: Set<String> = [
        "unknown", "offline", "requires_connection", "wifi", "cellular", "wired", "other", "wifi_cellular"
    ]
    private static let authorizations: Set<String> = [
        "always", "when_in_use", "denied", "restricted", "not_determined", "unknown"
    ]
    private static let choices: [String: Set<String>] = [
        "network": networks, "previous_network": networks,
        "control_mode": ["fixed", "route", "joystick", "probe"],
        "target_range": ["unknown", "near", "far"],
        "source": ["standalone", "keepalive"],
        "domain": ["kCLErrorDomain", "NSURLErrorDomain", "other"],
        "state": ["confirmed", "pending", "degraded", "recovering", "idle"],
        "app_state": ["background", "foreground"],
        "auth": authorizations, "previous_auth": authorizations,
        "accuracy": ["full", "reduced"],
        "mode": ["nudge", "pulse", "location_only"],
        "scheme": ["App-Prefs", "prefs", "settings-navigation", "app-settings", "unknown"]
    ]

    // Reconnect reasons can also be localized error messages. Never copy arbitrary text.
    private static let reconnectReasons: Set<String> = [
        "waiting_subscription_timeout", "post_refresh_sub_timeout", "manual_retry_soft_reconnect", "lock_recovery"
    ]
    private static let fixReasons: Set<String> = [
        "no_subscription", "awaiting_ack", "stale_fix", "unknown_source",
        "non_accessory", "outside_target", "quality_degraded", "low_accuracy"
    ]
    private static let refreshReasons: Set<String> = [
        "subscription_timeout", "confirmation_timeout", "quality_degraded", "post_refresh_timeout", "recovery_timeout"
    ]
    private static let retryBlockedReasons: Set<String> = [
        "already_confirmed", "reconnecting", "awaiting_second_fix", "awaiting_dwell", "guide_active", "cooldown",
        "recovery_in_progress", "recovery_exhausted", "observing_position"
    ]
    private static let reasons: [String: Set<String>] = [
        "virtual_accessory_reconnecting": reconnectReasons,
        "iap2_link_reset_sent": reconnectReasons,
        "stopped": ["user_cancelled"],
        "accessory_lock_lost": fixReasons.union([
            "dead_reckoning_screening_block", "coordinate_drift", "callback_timeout",
            "authorization_lost", "authorization_regained", "reconnecting", "subscription_stopped", "subscription_withdrawn",
            "accuracy_reduced", "accuracy_restored",
            "clock_changed", "fix_timeout", "quality_timeout", "deviation", "interrupted"
        ]),
        "location_quality_degraded": fixReasons.union([
            "callback_timeout", "fix_timeout", "quality_timeout", "deviation", "interrupted"
        ]),
        "session_stop_requested": ["user_stop", "switch"],
        "session_ended": ["user_stop", "switch", "completed", "error"],
        "refresh_required": refreshReasons,
        "location_observation_advisory": refreshReasons,
        "location_update_silent": ["callback_timeout", "fix_timeout", "quality_timeout"],
        "location_sample": fixReasons.union(["matched", "awaiting_stability", "awaiting_dwell"])
    ]

    private static func safeValue(_ value: Any, for key: String, event: String) -> Any? {
        if key == "background_session_status", event == "keepalive_background_session" || event == "location_stall_recovery",
           let status = value as? String {
            return BackgroundSessionStatus(rawValue: status)?.rawValue
        }
        if event == "location_stall_recovery", let text = value as? String {
            if key == "reason" { return LocationStallRecovery.Reason(rawValue: text)?.rawValue }
            if key == "stall_trigger" { return LocationStallRecovery.Trigger(rawValue: text)?.rawValue }
        }
        if event == "location_recovery_result" {
            if key == "recovery_failure_reason", let text = value as? String {
                return LocationLossRecovery.FailureReason(rawValue: text)?.rawValue
            }
            if key == "recovery_accessory_fix_count" || key == "recovery_non_accessory_fix_count" {
                guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                      let count = value as? Int, count >= 0 else { return nil }
                return count
            }
        }
        if key == "ack_count_at_processing", event == "location_sample" || event.hasPrefix("location_batch_"),
           let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
           let count = value as? Int, count >= 0 { return count }
        if key == "network_at_processing", event == "location_sample" || event.hasPrefix("location_batch_"),
           let path = value as? String, networks.contains(path) { return path }
        if (event == "location_sample" && key == "previous_fix_source")
            || (event == "location_stall_recovery" && key == "last_rejected_source"), let text = value as? String,
           evidenceChoices["last_fix_source"]?.contains(text) == true { return text }
        if evidenceEvents.contains(event) {
            if key == "recovery_outcome", event == "location_recovery_result", let text = value as? String {
                return LocationLossRecovery.Outcome(rawValue: text)?.rawValue
            }
            if key == "drift_nudge_outcome", event == "location_drift_result", let text = value as? String {
                return LocationDriftObservation.Outcome(rawValue: text)?.rawValue
            }
            if key == "notification_outcome", event == "location_loss_notified" || event == "location_silence_notified",
               let text = value as? String {
                return LocationNotificationOutcome(rawValue: text)?.rawValue
            }
            if key == "recovery_attempt" || key == "drift_nudge_count" {
                guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                      let count = value as? Int, (0...(key == "recovery_attempt" ? 1 : 3)).contains(count) else { return nil }
                return count
            }
            if let allowed = evidenceChoices[key] {
                guard let text = value as? String, allowed.contains(text) else { return nil }
                return text
            }
            if key == "initial_reason", let reason = value as? String,
               reasons["accessory_lock_lost"]?.contains(reason) == true || reasons["refresh_required"]?.contains(reason) == true {
                return reason
            }
            if key == "advice", event == "refresh_required", let advice = value as? String,
               ["observe", "check"].contains(advice) { return advice }
            if key == "advice", event == "location_observation_advisory", value as? String == "observe" {
                return "observe"
            }
            if key == "retry_blocked_reason", event == "manual_retry_blocked",
               let text = value as? String, retryBlockedReasons.contains(text) { return text }
        }
        if key == "reference_source", event == "session_started" || event == "target_changed",
           let source = value as? String, ["live", "cached", "none"].contains(source) {
            return source
        }
        if key == "recovery_result", let text = value as? String,
           let result = LocationSessionDiagnostics.RecoveryResult(rawValue: text) {
            let expected = result == .restored ? "real_location_restored" : "real_location_recovery_ended"
            return event == expected ? text : nil
        }
        let diagnostic = evidenceEvents.contains(event) || event == "target_changed" || event == "session_started"
            || event == "subscription_resumed" || event == "authorization_changed" || event == "location_error"
            || event == "refresh_started" || event == "refresh_countdown_started" || event == "auto_lock_nudge"
            || event.hasPrefix("keepalive_")
            || event.hasPrefix("location_batch_")
        if key == "stall_attempt" || key == "raw_callback_count" || key == "ignored_before_restart" {
            guard diagnostic, let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let count = value as? Int, count >= 0 else { return nil }
            if key == "stall_attempt" {
                return event == "location_stall_recovery" && (1...2).contains(count) ? count : nil
            }
            if key == "raw_callback_count" {
                return LocationActivityDiagnostics.callbackCheckpoints.contains(event) ? count : nil
            }
            return count
        }
        if (diagnostic && key == "before_window_gap_ms") || (event == "location_stall_recovery" && key == "before_restart_gap_ms"),
           let number = value as? NSNumber,
           CFGetTypeID(number) != CFBooleanGetTypeID(), let gap = value as? Int, (0...60_000).contains(gap) {
            return gap
        }
        if (diagnostic && ["window_revision", "callback_count", "ack_count", "delivery_delay_ms", "since_confirmed_callback_s"].contains(key))
            || ((event == "location_sample" || sessionSummaryEvents.contains(event)) && sessionMeasurements.contains(key))
            || (event.hasPrefix("location_batch_") && key == "batch_callback_index")
            || (event.hasPrefix("real_location_") && key == "recovery_attempt")
            || (event == "location_sample" && ["after_stall_request_s", "source_change_gap_s", "previous_source_span_s",
                "previous_fix_distance_m", "previous_fix_accuracy_m", "previous_fix_vert_acc_m"].contains(key))
            || (evidenceEvents.contains(event) && evidenceNumbers.contains(key)) {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue >= 0 else { return nil }
            return number
        }
        if (diagnostic && (key == "has_lock" || key == "is_background")) || (event == "location_sample" && key == "backfilled")
            || (key == "is_low_accuracy" && accuracyEvents.contains(event))
            || (event == "keepalive_location_activated" && key == "forced_restart")
            || (event == "session_started" && (key == "micro_jitter" || key == "drift_nudges_enabled"))
            || (key == "listener_active" && ["subscription_resumed", "app_background", "app_foreground", "location_stall_recovery"].contains(event))
            || (evidenceEvents.contains(event) && (
                key == "awaiting_second_fix" || key == "candidate_expired"
                || key == "vertical_risk" || key == "has_historical_confirmation"
                || key == "awaiting_recovery_dwell" || key == "requires_strict_reconfirmation"
            )) {
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
            return number.boolValue
        }
        if numbers.contains(key) {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite else { return nil }
            return number
        }
        if flags.contains(key) {
            if value is NSNull, key == "is_accessory" || key == "is_simulated" { return NSNull() }
            return value as? Bool
        }
        let allowed = key == "reason" ? reasons[event] : choices[key]
        if let allowed, let text = value as? String, allowed.contains(text) { return text }

        switch key {
        case "error_kind" where event == "error" || event == "virtual_accessory_error" || event == "virtual_accessory_reconnecting":
            guard let text = value as? String else { return nil }
            return ProtocolFailureKind(rawValue: text)?.rawValue
        case "os_version", "app_version", "build":
            guard let version = value as? String, !version.isEmpty, version.utf8.count <= 32,
                  version.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                      !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) }
                  }) else { return nil }
            return version
        case "hdop" where event == "location_link_acknowledged":
            guard let text = value as? String, let number = Double(text), number.isFinite else { return nil }
            return number
        case "identifier" where event == "message":
            // This is a 16-bit protocol message type, unrelated to a connection or endpoint UUID.
            guard let identifier = value as? String, identifier.utf8.count == 6, identifier.hasPrefix("0x"),
                  identifier.dropFirst(2).allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
            return identifier
        case "parameters" where event == "message":
            guard let parameters = value as? [[String: Any]] else { return nil }
            return parameters.compactMap { parameter -> [String: Int]? in
                guard let id = parameter["id"] as? UInt16, let bytes = parameter["bytes"] as? UInt16 else {
                    return nil
                }
                return ["id": Int(id), "bytes": Int(bytes)]
            }
        case "sentences" where event == "location_requested" || event == "location_void_sent":
            return (value as? [Int])?.filter { $0 == 1 || $0 == 2 }
        case "min_intervals_ms" where event == "location_requested":
            guard let intervals = value as? [String: Any] else { return nil }
            var safe: [String: UInt32] = [:]
            for id in ["1", "2"] { safe[id] = intervals[id] as? UInt32 }
            return safe
        default:
            return nil
        }
    }
}

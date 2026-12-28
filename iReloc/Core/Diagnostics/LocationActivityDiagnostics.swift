import Foundation

/// Shared by delegate receipt, evidence expiry and logging. Unlike system uptime,
/// elapsed time on this clock includes device sleep.
enum LocationDiagnosticClock {
    private static let origin = ContinuousClock.now
    static var now: TimeInterval { origin.duration(to: .now) / .seconds(1) }
}

/// Lifecycle and system diagnostics of the background activity, independent of location delivery.
enum BackgroundSessionStatus: String, CaseIterable {
    case unsupported, disabled, denied, restricted, pending, nominal
    case awaitingForeground = "awaiting_foreground"
    case diagnosticsUnavailable = "diagnostics_unavailable"
    case globallyDenied = "globally_denied"
    case authorizing
    case insufficientlyInUse = "insufficiently_in_use"
    case serviceSessionRequired = "service_session_required"
}

/// Session-wide traffic timing. A loop gap includes socket waits and alone cannot
/// establish process suspension. Background counts cover one stay, including reconnects.
final class LocationActivityDiagnostics: @unchecked Sendable {
    enum Signal: String, CaseIterable, Sendable { case loop, send, ack, callback }

    static let callbackCheckpoints: Set<String> = [
        "accessory_location_confirmed", "location_quality_degraded", "location_update_silent",
        "location_stall_recovery", "subscription_resumed", "target_changed", "app_foreground", "refresh_required"
    ]

    fileprivate struct Timing: Sendable {
        var last: TimeInterval?
        var gap: TimeInterval?
        var count = 0
        var longest: TimeInterval = 0

        mutating func record(at now: TimeInterval, backgroundStart: TimeInterval?) {
            if let last {
                guard now >= last else { return }
                gap = now - last
            }
            if let start = backgroundStart, now >= start {
                count += 1
                longest = max(longest, now - max(last ?? start, start))
            }
            last = now
        }
    }

    /// What the last sentence claimed. The offset is measured from the target and reveals no coordinates.
    struct SentFix: Sendable {
        let hdop: Double
        let satellites: Int
        let offsetMeters: Double
    }

    /// Capture before hopping to the main actor. Only materialize JSON fields for logged samples.
    struct Snapshot: Sendable {
        let time: TimeInterval
        let isBackground: Bool
        let ackCount: Int
        let rawCallbackCount: Int
        fileprivate let backgroundStart: TimeInterval?
        fileprivate let foregroundStart: TimeInterval?
        fileprivate let timings: [Signal: Timing]
        fileprivate let sent: SentFix?

        private func seconds(_ value: TimeInterval) -> Double { (max(0, value) * 1000).rounded() / 1000 }

        var communicationFields: [String: Any] {
            var fields: [String: Any] = ["is_background": isBackground, "ack_count": ackCount]
            for signal in [Signal.send, .ack] {
                if let last = timings[signal]?.last { fields["last_\(signal.rawValue)_s"] = seconds(time - last) }
                if let gap = timings[signal]?.gap { fields["\(signal.rawValue)_gap_s"] = seconds(gap) }
            }
            if let sent {
                fields["sent_hdop"] = (sent.hdop * 10).rounded() / 10
                fields["sent_sats"] = sent.satellites
                if sent.offsetMeters.isFinite { fields["sent_offset_m"] = (sent.offsetMeters * 100).rounded() / 100 }
            }
            return fields
        }

        var fields: [String: Any] {
            var fields = communicationFields
            if let foregroundStart { fields["since_foreground_s"] = seconds(time - foregroundStart) }
            if let start = backgroundStart {
                fields["background_duration_s"] = seconds(time - start)
                for signal in Signal.allCases {
                    let timing = timings[signal] ?? Timing()
                    // Include both edges, even if no event arrived during the entire stay.
                    let tail = time - max(timing.last ?? start, start)
                    fields["background_\(signal.rawValue)_count"] = timing.count
                    fields["background_max_\(signal.rawValue)_gap_s"] = seconds(max(timing.longest, tail))
                }
            }
            return fields
        }
    }

    private let lock = NSLock()
    private var timings: [Signal: Timing] = [:]
    private var backgroundStart: TimeInterval?
    private var foregroundStart: TimeInterval?
    private var ackCount = 0
    private var rawCallbackCount = 0
    private var sent: SentFix?

    func recordSent(_ fix: SentFix) {
        lock.lock()
        defer { lock.unlock() }
        sent = fix
    }

    var lastSendAt: TimeInterval? { lock.withLock { timings[.send]?.last } }
    var receivedCallbackCount: Int { lock.withLock { rawCallbackCount } }

    func record(_ signal: Signal, at time: TimeInterval? = nil, acknowledged: Int? = nil) {
        lock.lock()
        defer { lock.unlock() }
        timings[signal, default: Timing()].record(at: time ?? LocationDiagnosticClock.now, backgroundStart: backgroundStart)
        if let acknowledged { ackCount = acknowledged }
    }

    func beginBackground(at time: TimeInterval? = nil) {
        lock.lock()
        defer { lock.unlock() }
        startBackgroundIfNeeded(at: time ?? LocationDiagnosticClock.now)
    }

    private func startBackgroundIfNeeded(at time: TimeInterval) {
        guard backgroundStart == nil else { return }
        backgroundStart = time
        foregroundStart = nil
        for signal in Signal.allCases {
            timings[signal]?.count = 0
            timings[signal]?.longest = 0
        }
    }

    func recordCallback(at time: TimeInterval? = nil) -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        let instant = time ?? LocationDiagnosticClock.now
        rawCallbackCount += 1
        timings[.callback, default: Timing()].record(at: instant, backgroundStart: backgroundStart)
        return snapshot(at: instant)
    }

    private func snapshot(at time: TimeInterval, event: String? = nil) -> Snapshot {
        Snapshot(time: time, isBackground: backgroundStart != nil && event != "app_foreground",
                 ackCount: ackCount, rawCallbackCount: rawCallbackCount,
                 backgroundStart: event == "app_background" ? nil : backgroundStart,
                 foregroundStart: foregroundStart, timings: timings, sent: sent)
    }

    func fields(for event: String, now time: TimeInterval? = nil, includeTiming: Bool = true) -> [String: Any] {
        lock.lock()
        // Never close a period earlier than traffic already included in its totals.
        let instant = timings.values.reduce(time ?? LocationDiagnosticClock.now) { max($0, $1.last ?? $0) }
        if event == "app_background" { startBackgroundIfNeeded(at: instant) }
        let result = snapshot(at: instant, event: event)
        if event == "app_foreground", backgroundStart != nil {
            backgroundStart = nil
            foregroundStart = instant
        }
        lock.unlock()
        var fields = includeTiming ? result.fields : ["is_background": result.isBackground, "ack_count": result.ackCount]
        if Self.callbackCheckpoints.contains(event) { fields["raw_callback_count"] = result.rawCallbackCount }
        return fields
    }
}

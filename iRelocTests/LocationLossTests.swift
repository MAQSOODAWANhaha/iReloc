import CoreLocation
import Foundation
import XCTest
@testable import iReloc

/// Reproduces a session that matched its target for fifteen minutes while the system's
/// error estimates kept growing, and then returned to the device's own position.
final class LocationLossTests: XCTestCase {
    private func time(_ seconds: Double) -> Date {
        Date(timeIntervalSince1970: 1_000 + seconds)
    }

    private func reading(_ t: Double, horizontal: Double = 5, vertical: Double = 5,
                         device: Bool = false, simulated: Bool? = false) -> LiveLocationTelemetry {
        LiveLocationTelemetry(
            latitude: 37, longitude: -122, altitude: 10, horizontalAccuracy: horizontal,
            verticalAccuracy: vertical, speed: 0, isSimulatedBySoftware: simulated,
            isProducedByAccessory: !device, timestamp: time(t)
        )
    }

    private func fix(distance: Double = 0.05, accessory: Bool = true) -> LocationFixAssessment {
        LocationFixAssessment(
            range: .far, accessory: accessory, simulated: false, horizontal: 12, vertical: 30,
            age: 0.01, distance: distance, tolerance: 80, increases: 0, subscribed: true,
            hasAcknowledgement: true, frozen: false, fixed: true
        )
    }

    // MARK: - Growing uncertainty

    private func observe(_ trend: inout LocationVerticalTrend, _ t: Double, h: Double = 5, v: Double, fixed: Bool = true) {
        trend.observe(reading(t, horizontal: h, vertical: v), fixed: fixed, silenceLimit: 25, receivedAt: t)
    }

    func testRecordedGrowthStaysFlaggedThroughPlateausUntilTheLoss() {
        // Seconds since confirmation, horizontal and vertical accuracy from the reported session.
        let recorded: [(Double, Double, Double)] = [
            (0, 5, 9.5), (8, 5.26, 18.6), (18, 5.28, 21.56), (31, 5.34, 26.92), (95, 5.62, 45.32),
            (139, 5.78, 54.48), (187, 6, 63.07), (216, 6.11, 67.92), (279, 6.34, 77.37), (340, 8.5, 85.86),
            (400, 17.97, 95.39), (463, 22.35, 106.77), (587, 27.45, 129.82), (744, 30.84, 158.67), (898, 35.04, 189.31)
        ]
        var trend = LocationVerticalTrend()
        var flaggedAt: Double?
        var degradingAt: Double?
        for (start, end) in zip(recorded, recorded.dropFirst()) {
            var t = start.0
            while t < end.0 {
                let share = (t - start.0) / (end.0 - start.0)
                observe(&trend, t, h: start.1 + share * (end.1 - start.1), v: start.2 + share * (end.2 - start.2))
                // Two callbacks can arrive together and repeat the same estimate.
                observe(&trend, t + 0.171, h: start.1 + share * (end.1 - start.1), v: start.2 + share * (end.2 - start.2))
                if trend.frozen, flaggedAt == nil { flaggedAt = t }
                if trend.degrading, degradingAt == nil { degradingAt = t }
                if flaggedAt != nil { XCTAssertTrue(trend.frozen, "The warning disappeared at \(t) s") }
                t += 4
            }
        }
        XCTAssertLessThan(flaggedAt ?? .infinity, 60)
        XCTAssertLessThan(degradingAt ?? .infinity, 420, "Several minutes remain before the loss at 895 s")
        XCTAssertGreaterThan(degradingAt ?? 0, 300, "Vertical growth alone is not enough")
    }

    func testTrendEndsAfterALongPlateauOrARealImprovement() {
        var trend = LocationVerticalTrend()
        for i in 0...10 { observe(&trend, Double(i), v: 15 + Double(i)) }
        XCTAssertTrue(trend.frozen)
        for i in 1...59 { observe(&trend, 10 + Double(i), v: 25) }
        XCTAssertTrue(trend.frozen)
        observe(&trend, 70, v: 25)
        XCTAssertFalse(trend.frozen)

        trend = LocationVerticalTrend()
        for i in 0...10 { observe(&trend, Double(i), h: 5 + 2 * Double(i), v: 15 + Double(i)) }
        XCTAssertTrue(trend.degrading)
        observe(&trend, 11, h: 5, v: 9)
        XCTAssertEqual(trend.increases, 0)
        XCTAssertFalse(trend.frozen || trend.degrading)
    }

    func testMotionKeepsTheStrictConsecutiveRule() {
        var trend = LocationVerticalTrend()
        for i in 0...10 { observe(&trend, Double(i), v: 15 + Double(i), fixed: false) }
        XCTAssertTrue(trend.frozen)
        observe(&trend, 11, v: 25, fixed: false)
        XCTAssertFalse(trend.frozen, "Motion releases its lock on this flag")
    }

    // MARK: - Evidence

    func testReconnectKeepsAnEstablishedDepartureUntilTheTargetReturns() {
        var evidence = LocationEvidence()
        let device = fix(distance: 10_957_000, accessory: false)
        func step(_ t: Double, _ f: LocationFixAssessment) -> String {
            evidence.observe(f, location: reading(t, device: f.accessory == false), confirmed: false,
                             silenceLimit: 20, now: time(t))
            return evidence.position
        }
        evidence.confirmTarget()
        XCTAssertEqual(step(1, device), "checking_deviation")
        XCTAssertEqual(step(3, device), "outside_target")
        evidence.resetWindow(preserveConfirmedTarget: true)
        evidence.resetWindow(preserveConfirmedTarget: true)
        XCTAssertEqual(evidence.position, "unknown", "Nothing was measured on the new link yet")
        XCTAssertEqual(step(5, device), "outside_target")

        evidence.resetWindow(preserveConfirmedTarget: true)
        XCTAssertEqual(step(6, fix()), "near_target")
        XCTAssertEqual(step(7, device), "checking_deviation", "A return ends the earlier departure")
        XCTAssertEqual(step(9, device), "outside_target")
        evidence.resetWindow(preserveConfirmedTarget: true)
        XCTAssertEqual(step(80, device), "checking_deviation", "The earlier departure is too old")
        _ = step(82, device)
        evidence.resetWindow(discardReference: true, preserveConfirmedTarget: true)
        evidence.confirmTarget()
        XCTAssertEqual(step(83, device), "checking_deviation", "A permission change starts over")
    }

    func testFirstDeviceReadingProvidesTheMissingReference() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        func status(_ now: Double) -> String? {
            log.evidenceFields(silenceLimit: 20, now: now)["reference_status"] as? String
        }
        XCTAssertEqual(status(0), "unavailable")
        XCTAssertFalse(log.adoptReference(reading(1), at: time(1), now: 1), "An accessory reading")
        XCTAssertFalse(log.adoptReference(reading(1, device: true, simulated: nil), at: time(1), now: 1))
        XCTAssertFalse(log.adoptReference(reading(1, device: true), at: time(17), now: 17), "An old reading")
        XCTAssertTrue(log.adoptReference(reading(18, device: true), at: time(18), now: 18))
        XCTAssertEqual(status(19), "valid")
        XCTAssertEqual(status(18 + LocationEvidence.referenceLifetime), "expired")

        _ = log.observe(fix(), state: .confirmed, location: reading(20), now: 20)
        XCTAssertFalse(log.adoptReference(reading(21, device: true), at: time(21), now: 21),
                       "A reading after the confirmation may already be the loss")

        var route = LocationSessionDiagnostics()
        route.start(UUID(), now: 0, fixed: false)
        XCTAssertFalse(route.adoptReference(reading(1, device: true), at: time(1), now: 1))
    }

    func testUnchangedAuthorizationIsNotReportedAgain() {
        var report = AuthorizationReport()
        XCTAssertTrue(report.isNew(.authorizedAlways, .fullAccuracy))
        XCTAssertTrue(report.isNew(.denied, .fullAccuracy))
        // Another manager already reported the new permission. This one still holds the old value.
        XCTAssertFalse(report.isNew(.denied, .fullAccuracy))
        XCTAssertTrue(report.isNew(.authorizedAlways, .fullAccuracy))
        XCTAssertTrue(report.isNew(.authorizedAlways, .reducedAccuracy))
    }

    // MARK: - Notification

    @MainActor
    private final class Notifier: LocationLossNotifying {
        var requests = 0, deliveries = 0, clears = 0
        func requestPermission() { requests += 1 }
        func deliver(title: String, body: String) { deliveries += 1 }
        func clear() { clears += 1 }
    }

    @MainActor
    func testBackgroundLossNotifiesOnceUntilTheTargetReturns() {
        let notifier = Notifier()
        var now: TimeInterval = 0
        let alert = LocationLossAlert(notifier: notifier, now: { now })
        func lose(_ foreground: Bool = false) -> Bool { alert.locationLost(inForeground: foreground, title: "", body: "") }
        alert.resolve()
        XCTAssertEqual(notifier.clears, 0, "Nothing was shown")
        XCTAssertTrue(lose())
        XCTAssertFalse(lose())
        alert.resolve()
        XCTAssertEqual(notifier.clears, 1)

        now = 10
        XCTAssertFalse(lose(), "A flapping position must not send a series")
        now = LocationLossAlert.cooldown
        XCTAssertTrue(lose(), "A lasting loss is reported after the pause")
        alert.resolve()
        now *= 3
        XCTAssertFalse(lose(true))
        XCTAssertFalse(lose(), "The user already saw this loss")
        XCTAssertEqual(notifier.deliveries, 2)

        alert.requestPermissionIfNeeded()
        alert.requestPermissionIfNeeded()
        XCTAssertEqual(notifier.requests, 1)
    }

    func testNotificationTextExistsInEveryLanguage() {
        for language in AppLanguage.allCases where language != .system {
            XCTAssertNotEqual(L10n.resources(for: language).tr("notification.location_lost.body"),
                              "notification.location_lost.body")
        }
    }

    // MARK: - Log

    private func export(_ name: String, _ detail: String) throws -> [String: Any] {
        let line = ProtocolLogExport.text(for: ProtocolEvent(name: name, detail: detail))
        let json = try XCTUnwrap(line.firstIndex(of: "{").map { line[$0...] })
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    func testExportRoundsDistancesThatCouldLocateTheDevice() throws {
        let far = try export("location_sample", #"{"distance_m":10957043.24,"last_fix_distance_m":15499.9,"previous_fix_distance_m":467.12}"#)
        XCTAssertEqual(far["distance_m"] as? Double, 10_957_000)
        XCTAssertEqual(far["last_fix_distance_m"] as? Double, 15_000)
        XCTAssertEqual(far["previous_fix_distance_m"] as? Double, 500)
        XCTAssertNil(far["redacted"])
        let near = try export("location_sample", #"{"distance_m":0.05,"last_fix_distance_m":84.21}"#)
        XCTAssertEqual(near["distance_m"] as? Double, 0.05)
        XCTAssertEqual(near["last_fix_distance_m"] as? Double, 84.21)
    }

    func testExportShowsWhatWasSentAroundALoss() throws {
        let activity = LocationActivityDiagnostics()
        XCTAssertNil(activity.recordCallback(at: 1).fields["sent_hdop"])
        activity.recordSent(.init(hdop: 0.4, satellites: 12, offsetMeters: 0.1234))
        let fields = activity.recordCallback(at: 2).fields
        XCTAssertEqual(fields["sent_offset_m"] as? Double, 0.12)
        let detail = String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
        let sample = try export("location_sample", detail)
        XCTAssertEqual(sample["sent_hdop"] as? Double, 0.4)
        XCTAssertEqual(sample["sent_sats"] as? Int, 12)
        XCTAssertEqual(sample["sent_offset_m"] as? Double, 0.12)
        XCTAssertEqual(try export("session_started", #"{"micro_jitter":true}"#)["micro_jitter"] as? Bool, true)
        XCTAssertNil(try export("message", #"{"micro_jitter":true}"#)["micro_jitter"])
        XCTAssertEqual(try export("location_drift_nudge", #"{"attempt":2}"#)["attempt"] as? Int, 2)
        XCTAssertEqual(try export("iap2_link_reset_sent", #"{"reason":"lock_recovery"}"#)["reason"] as? String, "lock_recovery")
        for name in ["auto_lock_reconnect", "location_loss_notified"] {
            XCTAssertEqual(try export(name, "{}")["event"] as? String, name)
        }
    }
}

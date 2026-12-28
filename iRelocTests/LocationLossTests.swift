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

    private func fix(distance: Double = 0.05, accessory: Bool = true,
                     horizontal: Double = 12, vertical: Double = 30, frozen: Bool = false) -> LocationFixAssessment {
        LocationFixAssessment(
            range: .far, accessory: accessory, simulated: false, horizontal: horizontal, vertical: vertical,
            age: 0.01, distance: distance, tolerance: 80, increases: 0, subscribed: true,
            hasAcknowledgement: true, frozen: frozen, fixed: true
        )
    }

    // MARK: - Growing uncertainty

    func testBuild19AccuracyGrowthStillRequiresRealDepartureToReleaseTheLock() {
        var trend = LocationVerticalTrend()
        var filter = LocationConfirmationFilter(fixed: true)
        // Interpolate between observed endpoints. The log exports only a subset of callbacks.
        for index in 0...172 {
            let fraction = Double(index) / 172
            let t = fraction * 897.261
            let horizontal = 5 + (29.11 - 5) * fraction
            let vertical = 9.5 + (175.76 - 9.5) * fraction
            observe(&trend, t, h: horizontal, v: vertical)
            filter.evaluate(fix(horizontal: horizontal, vertical: vertical, frozen: trend.frozen), at: time(t))
            if index > 0 { XCTAssertEqual(filter.state, .confirmed) }
        }
        XCTAssertTrue(trend.degrading)
        XCTAssertEqual(trend.increases, 172)
        XCTAssertEqual(trend.accuracyFields["best_horizontal_accuracy_m"] as? Double, 5)
        XCTAssertEqual(trend.accuracyFields["horizontal_growth_m"] as? Double, 24.11)
        XCTAssertEqual(trend.accuracyFields["vertical_growth_m"] as? Double, 166.26)
        let last = filter.decision(at: time(897.27))
        XCTAssertTrue(last.verticalRiskActive && last.protocolLock)
        filter.evaluate(fix(distance: 10_957_000, accessory: false, horizontal: 7830.11), at: time(912.27))
        XCTAssertEqual(filter.state, .degraded)
        filter.evaluate(fix(distance: 10_957_000, accessory: false, horizontal: 7832.57),
                        at: time(918.25), sustainedDeviation: true)
        XCTAssertEqual(filter.state, .recovering)
        XCTAssertEqual(filter.decision(at: time(919)).requiredFixes, 2)
    }

    func testDriftOutcomesRequireTwoConsistentFollowUpReadings() {
        let baseline = fix(horizontal: 20, vertical: 100)
        let better = fix(horizontal: 14, vertical: 85)
        let worse = fix(horizontal: 25, vertical: 115)
        let cases: [(LocationFixAssessment, LocationFixAssessment, LocationDriftObservation.Outcome)] = [
            (better, better, .improved), (worse, worse, .worsened), (baseline, baseline, .unchanged),
            (better, worse, .unchanged), (better, fix(accessory: false), .sourceChanged)
        ]
        for (first, second, expected) in cases {
            var observation = LocationDriftObservation(fix: baseline, attempt: 1, now: 1)
            XCTAssertNil(observation.observe(worse, now: 1.1))
            observation.markApplied(at: 1.15)
            XCTAssertNil(observation.observe(better, now: 1.155), "The fix predates the applied nudge")
            XCTAssertNil(observation.observe(first, now: 16))
            XCTAssertEqual(observation.observe(second, now: 31), expected)
        }
        var observation = LocationDriftObservation(fix: baseline, attempt: 2, now: 0)
        observation.markApplied(at: 0.15)
        XCTAssertNil(observation.observe(fix(vertical: -1), now: 5))
        XCTAssertNil(observation.observe(better, now: 15))
        XCTAssertEqual(observation.observe(better, now: 60), .insufficient)
        XCTAssertEqual(observation.resultFields(.insufficient)["attempt"] as? Int, 2)
    }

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

    func testRecoveryDisplayTracksFreshEvidenceAndProtectsCandidates() {
        var log = LocationSessionDiagnostics()
        var filter = LocationConfirmationFilter(fixed: true)
        var loss = LocationLossRecovery(startedAt: 20, deadline: 40)
        log.start(UUID(), now: 0, fixed: true)
        func step(_ t: Double, _ sample: LocationFixAssessment) {
            let point = reading(t, device: sample.accessory == false)
            let evidence = log.positionEvidence(sample, location: point, now: t)
            filter.evaluate(sample, at: time(t), sustainedDeviation: evidence.sustainedDeviation)
            _ = log.observe(sample, state: filter.state, location: point, now: t, positionEvidence: evidence)
        }
        func view(_ t: Double, subscribed: Bool = true, refreshRequested: Bool = false) -> FixedLocationPresentation {
            log.fixedPresentation(decision: filter.decision(at: time(t)), permissionBlocked: false,
                                  reducedAccuracy: false, authenticated: true, subscribed: subscribed,
                                  reconnecting: false, silenceLimit: 20, refreshRequested: refreshRequested,
                                  recovery: loss, now: t)
        }
        step(1, fix())
        step(2, fix())
        let far = fix(distance: 10_957_000, accessory: false)
        step(15, far)
        step(20, far)
        XCTAssertEqual(view(20).detail, .sustainedDeviation)
        XCTAssertEqual(view(20).action, .recommendRecovery)
        loss.phase = .reconnecting
        filter.interrupt(kind: .softReconnect)
        log.resetWindow(now: 21)
        XCTAssertEqual(view(21).progress, .reconnecting)
        let disconnected = log.fixedPresentation(decision: filter.decision(at: time(21)), permissionBlocked: false,
                                                 reducedAccuracy: false, authenticated: false, subscribed: false,
                                                 reconnecting: true, silenceLimit: 20, recovery: loss, now: 21)
        XCTAssertEqual(disconnected.progress, .reconnecting)
        XCTAssertEqual(disconnected.action, .none)
        loss.phase = .verifying
        XCTAssertEqual(view(22).detail, .awaitingUpdate)
        step(23, far)
        XCTAssertEqual(view(23).detail, .sustainedDeviation)
        XCTAssertEqual(view(23).action, .manualRefresh)
        XCTAssertEqual(view(44).detail, .awaitingUpdate)
        loss.phase = .failed
        XCTAssertEqual(view(44, subscribed: false).detail, .serviceFault)
        XCTAssertEqual(view(44).action, .manualRefresh)
        step(45, fix(horizontal: 120))
        XCTAssertEqual(view(45).detail, .qualityInsufficient)
        XCTAssertEqual(view(45).notice, .lowAccuracy)
        XCTAssertEqual(view(45).action, .manualRefresh)
        XCTAssertNil(view(45).recovery, "An observation advisory must not display the failed-recovery banner")
        XCTAssertEqual(view(45, refreshRequested: true).recovery?.phase, .failed)
        XCTAssertEqual(view(65).recovery?.phase, .failed, "Expired evidence no longer hides the failure")
        step(48, fix())
        XCTAssertEqual(view(48).progress, .waitingForSecond)
        XCTAssertEqual(view(48).action, .none)
        step(63, fix())
        XCTAssertEqual(view(63).detail, .confirmed)
    }

    func testFailedReviewHintFollowsTheCurrentLinkAndReadings() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        let filter = LocationConfirmationFilter(fixed: true)
        let loss = LocationLossRecovery(startedAt: 0, deadline: 20, phase: .failed,
                                        failureReason: .subscriptionTimeout)
        func view(_ t: Double, subscribed: Bool = true, acknowledged: Bool = true) -> FixedLocationPresentation {
            log.fixedPresentation(decision: filter.decision(at: time(t)), permissionBlocked: false,
                                  reducedAccuracy: false, authenticated: true, subscribed: subscribed,
                                  acknowledged: acknowledged, reconnecting: false, silenceLimit: 20,
                                  refreshRequested: true, recovery: loss, now: t)
        }
        XCTAssertEqual(view(20, subscribed: false).recoveryHint, .subscriptionTimeout)
        XCTAssertEqual(view(21, acknowledged: false).recoveryHint, .awaitingAck)
        XCTAssertEqual(view(22).recoveryHint, .noUsableFix)
        _ = log.observe(fix(distance: 1_000, accessory: false), state: .recovering,
                        location: reading(23, device: true), now: 23)
        XCTAssertEqual(view(23).recoveryHint, .nonAccessory)
        XCTAssertEqual(view(23).recovery?.failureReason, .subscriptionTimeout)
        _ = log.observe(fix(horizontal: 120), state: .recovering, location: reading(24), now: 24)
        XCTAssertEqual(view(24).recoveryHint, .lowAccuracy)
        XCTAssertEqual(view(45).recoveryHint, .noUsableFix)
    }

    func testFailedRecoveryWaitsForSustainedEvidenceBeforeShowingOffTarget() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        _ = log.observe(fix(), state: .confirmed, location: reading(1), now: 1)
        let filter = LocationConfirmationFilter(fixed: true)
        let loss = LocationLossRecovery(startedAt: 2, deadline: 22, phase: .failed,
                                        failureReason: .outsideTarget)
        func present(_ t: Double, distance: Double) -> FixedLocationPresentation {
            _ = log.observe(fix(distance: distance, horizontal: 20), state: .recovering,
                            location: reading(t, horizontal: 20), now: t)
            return log.fixedPresentation(decision: filter.decision(at: time(t)), permissionBlocked: false,
                                         reducedAccuracy: false, authenticated: true, subscribed: true,
                                         reconnecting: false, silenceLimit: 20, refreshRequested: true,
                                         recovery: loss, now: t)
        }
        for view in [present(23, distance: 90), present(24, distance: 1_000)] {
            XCTAssertEqual(view.detail, .reviewingDeviation)
            XCTAssertNil(view.recoveryHint)
            XCTAssertNil(view.recovery)
            XCTAssertEqual(view.action, .manualRefresh)
        }
        let sustained = present(26, distance: 1_000)
        XCTAssertEqual(sustained.detail, .sustainedDeviation)
        XCTAssertEqual(sustained.recoveryHint, .outsideTarget)
    }

    func testFreshUnsubscribedMatchTakesPriorityOverRecoveryFailureUntilItExpires() {
        var log = LocationSessionDiagnostics()
        var filter = LocationConfirmationFilter(fixed: true)
        log.start(UUID(), now: 0, fixed: true)
        func step(_ t: Double, _ sample: LocationFixAssessment) {
            let point = reading(t, device: sample.accessory == false)
            let evidence = log.positionEvidence(sample, location: point, now: t)
            filter.evaluate(sample, at: time(t), sustainedDeviation: evidence.sustainedDeviation)
            _ = log.observe(sample, state: filter.state, location: point, now: t, positionEvidence: evidence)
        }
        step(1, fix())
        step(2, fix())
        step(3, fix(distance: 10_000, accessory: false))
        step(4, fix(distance: 10_000, accessory: false))
        XCTAssertTrue(log.hasLeftTarget(silenceLimit: 20, now: 4))
        XCTAssertFalse(log.hasLeftTarget(silenceLimit: 20, now: 24))
        filter.interrupt(kind: .softReconnect)
        log.resetWindow(now: 6)
        let near = LocationFixAssessment(range: .far, accessory: true, simulated: false,
            horizontal: 5, vertical: 10, age: 0.05, distance: 0.04, tolerance: 80, increases: 0,
            subscribed: false, hasAcknowledgement: false, frozen: false, fixed: true)
        step(23, near)
        let loss = LocationLossRecovery(startedAt: 4, deadline: 24, phase: .failed)
        func view(_ t: Double) -> FixedLocationPresentation {
            log.fixedPresentation(decision: filter.decision(at: time(t)), permissionBlocked: false,
                                  reducedAccuracy: false, authenticated: true, subscribed: false,
                                  reconnecting: false, silenceLimit: 20, recovery: loss, now: t)
        }
        XCTAssertTrue(log.matchingWhileUnsubscribed(silenceLimit: 20, now: 24))
        XCTAssertEqual(view(24).detail, .awaitingUpdate)
        XCTAssertEqual(view(24).action, .none)
        XCTAssertNil(view(24).recovery)
        let disconnected = log.fixedPresentation(decision: filter.decision(at: time(24)), permissionBlocked: false,
                                                reducedAccuracy: false, authenticated: false, subscribed: false,
                                                reconnecting: true, silenceLimit: 20, recovery: loss, now: 24)
        XCTAssertEqual(disconnected, view(24), "A matching reading still suppresses the refresh banner")
        XCTAssertEqual(view(43).detail, .serviceFault)
        XCTAssertFalse(filter.state.hasLock)
        let connecting = log.fixedPresentation(decision: filter.decision(at: time(24)), permissionBlocked: false,
                                               reducedAccuracy: false, authenticated: false, subscribed: false,
                                               reconnecting: true, silenceLimit: 20, now: 24)
        XCTAssertEqual(connecting.progress, .reconnecting)
        XCTAssertEqual(connecting.action, FixedLocationPresentation.Action.none)
    }

    func testSnapbackKeepsTheReferenceNoticeDuringRecovery() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true, reference: reading(0, device: true), at: time(0))
        _ = log.observe(fix(), state: .confirmed, location: reading(1), now: 1)
        let far = fix(distance: 10_000, accessory: false)
        for t in [15.0, 30] {
            _ = log.observe(far, state: .recovering, location: reading(t, device: true), now: t)
        }
        var filter = LocationConfirmationFilter(fixed: true)
        filter.interrupt(kind: .deviationOrNonAccessory)
        for phase in [LocationLossRecovery.Phase.reviewing, .verifying, .failed] {
            let loss = LocationLossRecovery(startedAt: 30, deadline: 50, phase: phase)
            let view = log.fixedPresentation(decision: filter.decision(at: time(30)), permissionBlocked: false,
                                             reducedAccuracy: false, authenticated: true, subscribed: true,
                                             reconnecting: false, silenceLimit: 20, recovery: loss, now: 30)
            XCTAssertEqual(view.detail, .suspectedSnapback)
            XCTAssertEqual(view.notice, .nearBaseline)
        }
    }

    func testReferenceTimesDistinguishTargetFromSubscriptionAndPermission() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        func seconds(_ name: String, at t: Double) -> Double? {
            log.evidenceFields(silenceLimit: 20, now: t)[name] as? Double
        }
        XCTAssertNil(seconds("since_services_restored_s", at: 1))
        log.servicesRestored(now: 1)
        _ = log.subscriptionResumed(now: 2)
        _ = log.subscriptionResumed(now: 3)
        _ = log.observe(fix(), state: .pending, location: reading(4), now: 4)
        log.recordConfirmation(now: 5)
        XCTAssertEqual(seconds("since_subscription_s", at: 8), 6)
        log.subscriptionStopped(now: 10)
        log.resetWindow(now: 11)
        XCTAssertNil(seconds("since_subscription_s", at: 11))
        _ = log.subscriptionResumed(now: 12)
        XCTAssertEqual(seconds("since_services_restored_s", at: 20), 19)
        XCTAssertEqual(seconds("since_subscription_s", at: 20), 8)
        XCTAssertEqual(seconds("since_first_accessory_fix_s", at: 20), 16)
        XCTAssertEqual(seconds("since_confirmation_s", at: 20), 15)
        log.targetChanged()
        XCTAssertNil(seconds("since_first_accessory_fix_s", at: 21))
        XCTAssertNil(seconds("since_confirmation_s", at: 21))
        XCTAssertEqual(seconds("since_subscription_s", at: 21), 9)
        log.resetWindow(discardReference: true, now: 22)
        XCTAssertNil(seconds("since_services_restored_s", at: 22))
    }

    func testFixedHeartbeatKeepsMeasurementAndProgressWithoutRepeatingTheSessionSummary() throws {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        var filter = LocationConfirmationFilter(fixed: true)
        let activity = LocationActivityDiagnostics()
        let point = fix()
        func observe(_ now: Double) -> [String: Any]? {
            filter.evaluate(point, at: time(now))
            let delivery = LocationDelivery(receivedAt: now, batchCount: 1, activity: activity.recordCallback(at: now),
                                            networkAtReceipt: .wifi, networkAtProcessing: .wifi)
            return log.observe(point, state: filter.state, silenceLimit: filter.silenceLimit, location: reading(now),
                               delivery: delivery, now: now, decision: filter.decision(at: time(now)))
        }
        let first = try XCTUnwrap(observe(1))
        XCTAssertNotNil(first["candidate_remaining_s"])
        XCTAssertEqual(first["required_fixes"] as? Int, 2)
        for second in [16.0, 31, 46] { _ = observe(second) }
        let heartbeat = try XCTUnwrap(observe(61))
        XCTAssertEqual(heartbeat["reason"] as? String, "matched")
        XCTAssertEqual(heartbeat["is_accessory"] as? Bool, true)
        XCTAssertEqual(heartbeat["accuracy_m"] as? Double, 12)
        XCTAssertEqual(heartbeat["callback_gap_s"] as? Double, 15)
        XCTAssertEqual(heartbeat["state"] as? String, "confirmed")
        XCTAssertNil(heartbeat["required_fixes"])
        XCTAssertNil(heartbeat["valid_sample_count"])
        XCTAssertNil(heartbeat["has_lock"])
        XCTAssertNil(heartbeat["confirmed"])
        XCTAssertEqual(heartbeat["has_ack"] as? Bool, true)
        XCTAssertEqual(heartbeat["is_background"] as? Bool, false)
        XCTAssertNil(heartbeat["network_at_processing"])
        XCTAssertNil(heartbeat["last_fix_distance_m"])
        XCTAssertNil(heartbeat["pairing_window_s"])
        XCTAssertNil(heartbeat["accepted_gap_s"])
        XCTAssertNil(heartbeat["is_frozen"])
        XCTAssertNil(heartbeat["last_match_s"])
        XCTAssertEqual(heartbeat["callback_count"] as? Int, 5)
    }

    func testSourceSpanUsesThePreviousReceiptDeadlineWhenCadenceSlows() throws {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        for t in [1.0, 2] {
            _ = log.observe(fix(), state: .confirmed, silenceLimit: 20, now: t)
        }
        XCTAssertNil(log.sessionSummary(at: 22, listenerStartedAt: nil)["source_span_s"])
        let next = try XCTUnwrap(log.observe(fix(), state: .confirmed, silenceLimit: 31.35, now: 23))
        XCTAssertEqual(next["callback_gap_s"] as? Double, 21)
        XCTAssertEqual(log.sessionSummary(at: 23, listenerStartedAt: nil)["source_span_s"] as? Double, 0)
        _ = log.observe(fix(), state: .confirmed, silenceLimit: 20, now: 45)
        XCTAssertEqual(log.sessionSummary(at: 45, listenerStartedAt: nil)["source_span_s"] as? Double, 22)
    }

    func testVerticalRiskTransitionsExportGrowthEvenWithoutANudge() throws {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        var trend = LocationVerticalTrend()
        var filter = LocationConfirmationFilter(fixed: true)
        func sample(_ t: Double, horizontal: Double, vertical: Double) -> [String: Any]? {
            observe(&trend, t, h: horizontal, v: vertical)
            let point = fix(horizontal: horizontal, vertical: vertical, frozen: trend.frozen)
            filter.evaluate(point, at: time(t))
            return log.observe(point, state: filter.state, silenceLimit: filter.silenceLimit,
                               location: reading(t, horizontal: horizontal, vertical: vertical),
                               trend: trend, now: t, decision: filter.decision(at: time(t)))
        }
        for index in 0..<6 {
            _ = sample(Double(index) * 15, horizontal: 5, vertical: 10 + Double(index) * 2)
        }
        let risk = try XCTUnwrap(sample(90, horizontal: 12, vertical: 22))
        XCTAssertFalse(trend.degrading)
        let data = try JSONSerialization.data(withJSONObject: risk)
        let row = try export("location_sample", String(decoding: data, as: UTF8.self))
        XCTAssertNil(row["redacted"])
        XCTAssertEqual(row["vertical_risk"] as? Bool, true)
        XCTAssertEqual(row["horizontal_growth_m"] as? Double, 7)
        XCTAssertEqual(row["vertical_growth_m"] as? Double, 12)
        let clear = try XCTUnwrap(sample(105, horizontal: 6, vertical: 10))
        XCTAssertEqual(clear["vertical_risk"] as? Bool, false)
        XCTAssertEqual(clear["vertical_growth_m"] as? Double, 0)
        XCTAssertNil(sample(120, horizontal: 6, vertical: 10))
    }

    func testSnapbackTransitionRetainsReferenceEvidenceAfterSilence() throws {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true, reference: reading(0, device: true), at: time(0))
        let filter = LocationConfirmationFilter(fixed: true)
        _ = log.observe(fix(), state: .confirmed, location: reading(1), now: 1)
        let device = fix(distance: 10_000, accessory: false)
        _ = log.observe(device, state: .recovering, silenceLimit: 20,
                        location: reading(51, device: true), now: 51)
        let loss = LocationLossRecovery(startedAt: 53, deadline: 73)
        let fields = try XCTUnwrap(log.observe(device, state: .recovering, silenceLimit: 20,
            location: reading(53, device: true), now: 53, decision: filter.decision(at: time(53)), recovery: loss))
        let data = try JSONSerialization.data(withJSONObject: fields)
        let row = try export("location_sample", String(decoding: data, as: UTF8.self))
        XCTAssertNil(row["redacted"])
        XCTAssertEqual(row["notice"] as? String, "near_baseline")
        XCTAssertEqual(row["reference_status"] as? String, "valid")
        XCTAssertEqual(row["baseline_relation"] as? String, "near")
        XCTAssertEqual(row["callback_status"] as? String, "recent")
        XCTAssertEqual(row["outside_streak"] as? Int, 2)
        XCTAssertEqual(row["since_loss_s"] as? Double, 0)
        XCTAssertNil(row["last_fix_distance_m"])
    }

    func testSourceContinuityAndBestAccuracyOutliveTargetAndUseUnsampledReceipts() throws {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        _ = log.observe(fix(horizontal: 5, vertical: 9.5), state: .confirmed, silenceLimit: 20, now: 1)
        XCTAssertNil(log.observe(fix(horizontal: 3.55, vertical: 10.27), state: .confirmed,
                                 silenceLimit: 20, now: 12))
        log.targetChanged(now: 15)
        _ = log.observe(fix(horizontal: 14.69, vertical: 54.72), state: .pending, silenceLimit: 20, now: 25)
        let delivery = LocationDelivery(receivedAt: 40, batchCount: 1)
        _ = log.observe(fix(horizontal: 18.98, vertical: 92.59), state: .confirmed, silenceLimit: 20,
                        delivery: delivery, now: 40.1)
        let before = log.sessionSummary(at: 40.1, listenerStartedAt: 0.5)
        XCTAssertEqual(before["source_span_s"] as? Double, 39)
        XCTAssertEqual(before["since_target_changed_s"] as? Double, 25.1)
        XCTAssertEqual(before["since_listener_started_s"] as? Double, 39.6)
        let change = try XCTUnwrap(log.observe(fix(distance: 10_957_000, accessory: false, horizontal: 1, vertical: 1),
                                              state: .degraded, silenceLimit: 20, now: 55.45))
        XCTAssertEqual(change["previous_source_span_s"] as? Double, 39)
        XCTAssertEqual(change["source_change_gap_s"] as? Double, 15.45)
        let after = log.sessionSummary(at: 55.45, listenerStartedAt: nil)
        XCTAssertEqual(after["source_span_s"] as? Double, 0)
        XCTAssertNil(after["since_listener_started_s"])
        XCTAssertEqual(after["session_best_horizontal_accuracy_m"] as? Double, 3.55)
        XCTAssertEqual(after["session_best_vertical_accuracy_m"] as? Double, 9.5)
        log.resetWindow(now: 56)
        _ = log.observe(fix(accessory: false), state: .recovering, silenceLimit: 20, now: 62)
        XCTAssertEqual(log.sessionSummary(at: 62, listenerStartedAt: nil)["source_span_s"] as? Double, 6.55)
        log.resetWindow(discardReference: true, now: 63)
        let reset = log.sessionSummary(at: 63, listenerStartedAt: nil)
        XCTAssertNil(reset["source_span_s"])
        XCTAssertEqual(reset["session_best_horizontal_accuracy_m"] as? Double, 3.55)
        log.start(UUID(), now: 64, fixed: true)
        XCTAssertTrue(log.sessionSummary(at: 64, listenerStartedAt: nil).isEmpty)
    }

    func testSourceStatisticsRejectGapsInvalidMeasurementsAndUnknownOrSimulatedReadings() {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        func record(_ point: LocationFixAssessment, at now: TimeInterval) {
            _ = log.observe(point, state: .pending, silenceLimit: 20, now: now)
        }
        record(fix(horizontal: -1, vertical: 0), at: 1)
        record(fix(horizontal: .nan, vertical: .infinity), at: 2)
        let initial = log.sessionSummary(at: 2, listenerStartedAt: 3)
        XCTAssertEqual(Set(initial.keys), ["source_span_s", "since_first_accessory_fix_s"])
        XCTAssertEqual(initial["since_first_accessory_fix_s"] as? Double, 1)
        for simulated in [true, false] {
            record(LocationFixAssessment(range: .far, accessory: simulated ? true : nil, simulated: simulated,
                                         horizontal: 1, vertical: 1, age: 0, distance: 1, tolerance: 80, increases: 0,
                                         subscribed: true, hasAcknowledgement: true, frozen: false, fixed: true), at: 3)
            let summary = log.sessionSummary(at: 3, listenerStartedAt: nil)
            XCTAssertEqual(Set(summary.keys), ["since_first_accessory_fix_s"])
            XCTAssertEqual(summary["since_first_accessory_fix_s"] as? Double, 2)
        }
        record(fix(), at: 4)
        record(fix(), at: 24)
        XCTAssertEqual(log.sessionSummary(at: 24, listenerStartedAt: nil)["source_span_s"] as? Double, 0)
        log.start(UUID(), now: 25, fixed: false)
        record(fix(), at: 26)
        XCTAssertTrue(log.sessionSummary(at: 26, listenerStartedAt: 25).isEmpty)
    }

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
        var outcome: LocationNotificationOutcome = .scheduled
        var onDelivery: (() -> Void)?
        func requestPermission() { requests += 1 }
        func deliver(id: String, title: String, body: String) async -> LocationNotificationOutcome {
            deliveries += 1
            onDelivery?()
            return outcome
        }
        func clear(id: String) { clears += 1 }
    }

    @MainActor
    func testBackgroundLossNotifiesOnceUntilTheTargetReturns() async {
        let notifier = Notifier()
        var now: TimeInterval = 0
        let alert = LocationLossAlert(notifier: notifier, now: { now })
        var outcomes: [LocationNotificationOutcome] = []
        func lose(_ foreground: Bool = false) {
            alert.locationLost(inForeground: foreground, title: "", body: "") { outcomes.append($0) }
        }
        alert.resolve()
        XCTAssertEqual(notifier.clears, 0, "Nothing was shown")
        XCTAssertTrue(alert.shouldReportLoss(inForeground: false, at: now))
        lose()
        XCTAssertFalse(alert.shouldReportLoss(inForeground: false, at: now))
        lose()
        await alert.deliveryTask?.value
        XCTAssertEqual(outcomes, [.scheduled])
        alert.resolve()
        XCTAssertEqual(notifier.clears, 1)

        now = 10
        lose()
        XCTAssertFalse(alert.shouldReportLoss(inForeground: false, at: now))
        XCTAssertTrue(alert.shouldReportLoss(inForeground: true, at: now))
        lose()
        XCTAssertEqual(outcomes, [.scheduled, .cooldown])
        now = LocationLossAlert.cooldown
        XCTAssertTrue(alert.shouldReportLoss(inForeground: false, at: now))
        lose()
        await alert.deliveryTask?.value
        alert.resolve()
        now *= 3
        lose(true)
        lose()
        XCTAssertEqual(outcomes, [.scheduled, .cooldown, .scheduled, .foreground])
        XCTAssertEqual(notifier.deliveries, 2)

        alert.requestPermissionIfNeeded()
        alert.requestPermissionIfNeeded()
        XCTAssertEqual(notifier.requests, 1)
    }

    @MainActor
    func testSilenceDoesNotConsumeTheNextDepartureNotification() async {
        let notifier = Notifier()
        var now: TimeInterval = 120
        let silence = LocationLossAlert(notifier: notifier, now: { now })
        let departure = LocationLossAlert(notifier: notifier, now: { now })
        var outcomes: [LocationNotificationOutcome] = []
        silence.locationLost(inForeground: false, title: "", body: "") { outcomes.append($0) }
        await silence.deliveryTask?.value
        XCTAssertFalse(silence.shouldReportLoss(inForeground: false, at: 121))
        silence.resolve()
        now = 122
        departure.locationLost(inForeground: false, title: "", body: "") { outcomes.append($0) }
        await departure.deliveryTask?.value
        XCTAssertEqual(outcomes, [.scheduled, .scheduled])
        XCTAssertEqual(notifier.clears, 1)
    }

    @MainActor
    func testCooldownChecksTheLossTimeEvenWhenPublishingIsDelayed() async {
        let notifier = Notifier()
        var now: TimeInterval = 5
        let alert = LocationLossAlert(notifier: notifier, now: { now })
        var outcomes: [LocationNotificationOutcome] = []
        alert.locationLost(inForeground: false, title: "", body: "", at: 4) { outcomes.append($0) }
        await alert.deliveryTask?.value
        alert.resolve()
        now = 305.001
        alert.locationLost(inForeground: false, title: "", body: "", at: 304.999) { outcomes.append($0) }
        XCTAssertEqual(outcomes, [.scheduled, .cooldown])
        alert.locationLost(inForeground: false, title: "", body: "", at: 305) { outcomes.append($0) }
        await alert.deliveryTask?.value
        XCTAssertEqual(outcomes, [.scheduled, .cooldown, .scheduled])
        XCTAssertEqual(notifier.deliveries, 2)
    }

    @MainActor
    func testNotificationFailuresDoNotStartCooldownAndCancelledRequestsCannotOutliveTheirTarget() async {
        let notifier = Notifier()
        let alert = LocationLossAlert(notifier: notifier, now: { 123 })
        var outcomes: [LocationNotificationOutcome] = []
        for outcome in [LocationNotificationOutcome.permissionDenied, .failed] {
            notifier.outcome = outcome
            alert.locationLost(inForeground: false, title: "", body: "") { outcomes.append($0) }
            await alert.deliveryTask?.value
            alert.resolve()
        }
        notifier.outcome = .scheduled
        notifier.onDelivery = { alert.resolve() }
        alert.locationLost(inForeground: false, title: "", body: "") { outcomes.append($0) }
        await alert.deliveryTask?.value
        notifier.onDelivery = nil
        XCTAssertEqual(outcomes, [.permissionDenied, .failed])
        XCTAssertEqual(notifier.clears, 1)
        alert.locationLost(inForeground: false, title: "", body: "") { outcomes.append($0) }
        await alert.deliveryTask?.value
        XCTAssertEqual(outcomes.last, .cooldown, "A previous target's accepted request still counts")
        XCTAssertEqual(notifier.deliveries, 3)
    }

    @MainActor
    func testForegroundDuringNotificationSubmissionClearsTheAlertAndRetainsCooldown() async {
        let notifier = Notifier()
        let alert = LocationLossAlert(notifier: notifier, now: { 10 })
        var outcomes: [LocationNotificationOutcome] = []
        notifier.onDelivery = { alert.dismiss() }
        alert.locationLost(inForeground: false, title: "", body: "") { outcomes.append($0) }
        await alert.deliveryTask?.value
        XCTAssertEqual(notifier.clears, 1)
        XCTAssertEqual(outcomes, [.scheduled])
        alert.resolve()
        notifier.onDelivery = nil
        alert.locationLost(inForeground: false, title: "", body: "") { outcomes.append($0) }
        await alert.deliveryTask?.value
        XCTAssertEqual(notifier.deliveries, 1)
        XCTAssertEqual(outcomes, [.scheduled, .cooldown])
    }

    @MainActor
    func testForegroundBeforeSubmissionRecordsForegroundWithoutStartingCooldown() async {
        let notifier = Notifier()
        let alert = LocationLossAlert(notifier: notifier)
        var outcomes: [LocationNotificationOutcome] = []
        alert.locationLost(inForeground: false, title: "", body: "") { outcomes.append($0) }
        alert.dismiss()
        await alert.deliveryTask?.value
        XCTAssertEqual(outcomes, [.foreground])
        XCTAssertEqual(notifier.deliveries, 0)
        alert.resolve()
        alert.locationLost(inForeground: false, title: "", body: "") { outcomes.append($0) }
        await alert.deliveryTask?.value
        XCTAssertEqual(outcomes, [.foreground, .scheduled])
        alert.resolve()
    }

    @MainActor
    func testNextTargetWaitsForPreviousNotificationResult() async {
        let notifier = Notifier()
        let alert = LocationLossAlert(notifier: notifier, now: { 10 })
        var outcomes: [LocationNotificationOutcome] = []
        notifier.onDelivery = {
            notifier.onDelivery = nil
            alert.resolve()
            alert.locationLost(inForeground: false, title: "", body: "") { outcomes.append($0) }
        }
        alert.locationLost(inForeground: false, title: "", body: "") { outcomes.append($0) }
        await alert.deliveryTask?.value
        await alert.deliveryTask?.value
        XCTAssertEqual(notifier.clears, 1)
        XCTAssertEqual(notifier.deliveries, 1)
        XCTAssertEqual(outcomes, [.cooldown])
    }

    func testNotificationAndRecoveryTextExistsInEveryLanguage() {
        for language in AppLanguage.allCases where language != .system {
            let strings = L10n.resources(for: language)
            let keys = ["notification.location_lost.body", "notification.location_silent.title",
                        "notification.location_silent.body", "map.fixed.restoring_updates.detail",
                        "map.fixed.awaiting_update.title", "map.fixed.traffic_pending.title",
                        "map.fixed.traffic_pending.detail", "map.fixed.traffic_healthy.detail",
                        "settings.drift_nudges.title", "settings.drift_nudges.hint"]
                + LocationLossRecovery.FailureReason.allCases.map { "map.fixed.recovery.\($0.rawValue)" }
            for key in keys {
                XCTAssertNotEqual(strings.tr(key), key)
            }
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

    func testQualityTransitionKeepsReceiptTimingWhenSampleIsSuppressed() throws {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0, fixed: true)
        let activity = LocationActivityDiagnostics()
        activity.beginBackground(at: 0)
        _ = log.observe(fix(), state: .confirmed, location: reading(1), now: 1)
        _ = log.captureHistory(now: 1)
        activity.recordSent(.init(hdop: 0.7, satellites: 9, offsetMeters: 1.6))
        activity.record(.send, at: 1.1)
        activity.record(.ack, at: 1.15, acknowledged: 3)
        let receipt = activity.recordCallback(at: 1.2)
        let delivery = LocationDelivery(receivedAt: 1.2, batchCount: 1, activity: receipt)
        activity.recordSent(.init(hdop: 0.4, satellites: 12, offsetMeters: 0))
        activity.record(.ack, at: 1.3, acknowledged: 4)
        XCTAssertNil(log.observe(fix(horizontal: 150), state: .degraded, location: reading(1.2, horizontal: 150),
                                 delivery: delivery, now: 1.4))
        let data = try JSONSerialization.data(withJSONObject: receipt.communicationFields)
        for name in ["accessory_location_confirmed", "location_quality_degraded",
                     "location_quality_recovered", "accessory_lock_lost", "location_update_silent"] {
            let row = try export(name, String(decoding: data, as: UTF8.self))
            XCTAssertNil(row["redacted"])
            XCTAssertEqual(row["ack_count"] as? Int, 3)
            XCTAssertEqual(row["last_ack_s"] as? Double, 0.05)
            XCTAssertEqual(row["last_send_s"] as? Double, 0.1)
            XCTAssertEqual(row["sent_sats"] as? Int, 9)
            XCTAssertEqual(row["sent_offset_m"] as? Double, 1.6)
            XCTAssertNil(row["background_duration_s"])
        }
    }

    func testDelayedRefreshKeepsRejectionEvidenceAfterSettlement() throws {
        for reason in [LocationObservationWindow.Rejection.stale, .future] {
            var log = LocationSessionDiagnostics()
            log.start(UUID(), now: 0, fixed: true)
            _ = log.observe(fix(horizontal: 120), state: .recovering, location: reading(21), now: 21)
            let sameDecision = LocationDiagnosticDetail.event("location_observation_advisory",
                                                              fixed: true, hasRecoveryResult: true)
            XCTAssertNil(log.context(now: 24, detail: sameDecision)["last_accepted_s"])
            log.recordIgnoredSample(reason, now: 41.1)
            let delayed = LocationDiagnosticDetail.event("refresh_required", fixed: true, hasRecoveryResult: false)
            var fields = log.context(now: 41.1, detail: delayed)
            fields.merge(log.evidenceFields(silenceLimit: 20, now: 41.1, detail: delayed)) { _, new in new }
            let data = try JSONSerialization.data(withJSONObject: fields)
            let row = try export("refresh_required", String(decoding: data, as: UTF8.self))
            XCTAssertNil(row["redacted"])
            XCTAssertEqual(row[reason.rawValue] as? Int, 1)
            XCTAssertEqual(row["last_accepted_s"] as? Double, 20.1)
            XCTAssertEqual(row["last_callback_s"] as? Double, 0)
            XCTAssertEqual(row["callback_status"] as? String, "unusable")
        }
    }
}

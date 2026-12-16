import Foundation
import XCTest
@testable import iReloc

final class ProtocolLogExportTests: XCTestCase {
    private func rows(_ events: [ProtocolEvent]) throws -> [[String: Any]] {
        let text = ProtocolLogExport.text(for: events)
        let lines = text.components(separatedBy: .newlines)
        XCTAssertEqual(lines.count, events.count)
        XCTAssertFalse(text.contains("PRIVATE"))
        return try lines.map { line in
            let end = try XCTUnwrap(line.range(of: "] "))
            let data = Data(line[end.upperBound...].utf8)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
    }

    func testSingleEntryCopyMatchesBatchWithoutPrivateValues() throws {
        let events = [
            ProtocolEvent(
                name: "location_link_acknowledged",
                detail: #"{"lat":37.33182,"lon":-122.03118,"alt":"PRIVATE","count":42,"sats":11}"#
            ),
            ProtocolEvent(
                name: "virtual_accessory_published",
                detail: #"{"connection":"PRIVATE-CONNECTION","endpoint":"PRIVATE-ENDPOINT"}"#
            ),
            ProtocolEvent(
                name: "location_error",
                detail: #"{"code":2,"source":"standalone","domain":"kCLErrorDomain","detail":"PRIVATE-ERROR"}"#,
                isError: true
            ),
            ProtocolEvent(name: "PRIVATE-EVENT", detail: "PRIVATE\ninvalid")
        ]
        let singleLines = events.map { ProtocolLogExport.text(for: $0) }
        XCTAssertEqual(singleLines.joined(separator: "\n"), ProtocolLogExport.text(for: events))
        XCTAssertTrue(singleLines.allSatisfy { !$0.contains("PRIVATE") && !$0.contains("\n") })
        let result = try rows(events)
        XCTAssertEqual(Set(result[0].keys), ["event", "count", "sats", "redacted"])
        XCTAssertEqual(Set(result[1].keys), ["event", "redacted"])
        XCTAssertEqual(result[2]["code"] as? Int, 2)
        XCTAssertEqual(result[2]["is_error"] as? Bool, true)
        XCTAssertEqual(result[3]["event"] as? String, "unknown")
    }

    @MainActor
    func testHistoryInsertionTrimsOldestAndExportsTheActualDropCount() async throws {
        let store = ProtocolLogStore()
        func event(_ time: Double) -> ProtocolEvent {
            ProtocolEvent(timestamp: Date(timeIntervalSince1970: time),
                          name: "location_sample", detail: #"{"lat":1,"lon":2,"backfilled":true}"#)
        }
        for i in 0...500 { store.append(event(Double(i))) }
        store.insertHistory([event(480.25), event(481.5)])
        XCTAssertEqual(store.events.count, 500)
        XCTAssertEqual(store.droppedEvents, 3)
        XCTAssertEqual(store.events.first?.timestamp.timeIntervalSince1970, 3)
        XCTAssertEqual(store.events.map(\.timestamp), store.events.map(\.timestamp).sorted())
        let lines = store.export().components(separatedBy: .newlines)
        XCTAssertEqual(lines.count, 500)
        XCTAssertEqual(lines.first, store.export(try XCTUnwrap(store.events.first)))
        XCTAssertEqual(lines.filter { $0.contains("dropped_events") }.count, 1)
        XCTAssertTrue(lines[0].contains(#""dropped_events":3"#))
        XCTAssertFalse(lines[0].contains(#""lat""#))
        store.clear()
        XCTAssertEqual(store.droppedEvents, 0)
        XCTAssertTrue(store.export().isEmpty)
    }

    func testLocationEvidenceIsTypedAndCannotExportReferencePoints() throws {
        let result = try rows([
            ProtocolEvent(name: "refresh_required", detail: #"{"initial_reason":"callback_timeout","reason":"recovery_timeout","advice":"check","window_revision":2,"since_confirmed_callback_s":25.085,"candidate_expired":true,"awaiting_second_fix":false,"has_lock":false,"last_fix_age_s":12.019,"last_fix_distance_m":0.06,"last_fix_accuracy_m":3.75,"last_fix_source":"accessory","position_status":"unknown","quality_status":"unknown","callback_status":"silent","notice":"no_updates"}"#),
            ProtocolEvent(name: "location_sample", detail: #"{"baseline_relation":"near","movement_band":"large","device_streak":2,"outside_streak":2,"backfilled":true,"delivery_delay_ms":20,"callback_count":12,"distance_to_real_m":12345,"coordinate_delta_m":456,"baseline":"PRIVATE"}"#),
            ProtocolEvent(name: "message", detail: #"{"notice":"no_updates","last_fix_distance_m":100,"quality_status":"nominal","backfilled":true,"dropped_events":999}"#),
            ProtocolEvent(name: "location_sample", detail: #"{"device_streak":true,"last_fix_age_s":-1,"delivery_delay_ms":"PRIVATE","candidate_expired":1,"notice":"PRIVATE","initial_reason":"PRIVATE","baseline_relation":"PRIVATE"}"#)
        ])
        XCTAssertNil(result[0]["redacted"])
        XCTAssertEqual(result[0]["initial_reason"] as? String, "callback_timeout")
        XCTAssertEqual(result[0]["last_fix_distance_m"] as? Double, 0.06)
        XCTAssertEqual(result[0]["since_confirmed_callback_s"] as? Double, 25.085)
        XCTAssertEqual(result[0]["candidate_expired"] as? Bool, true)
        XCTAssertEqual(result[1]["baseline_relation"] as? String, "near")
        XCTAssertEqual(result[1]["movement_band"] as? String, "large")
        XCTAssertEqual(result[1]["delivery_delay_ms"] as? Int, 20)
        XCTAssertNil(result[1]["distance_to_real_m"])
        XCTAssertNil(result[1]["coordinate_delta_m"])
        for row in result.suffix(2) { XCTAssertEqual(Set(row.keys), ["event", "redacted"]) }
    }

    func testStallRecoveryIsDistinctFromPositionConfirmationAndRedactsUnexpectedFields() throws {
        let result = try rows([
            ProtocolEvent(name: "location_stall_recovery", detail: #"{"reason":"requested","callback_status":"unusable","position_status":"unknown","confirmed":false}"#),
            ProtocolEvent(name: "keepalive_location_pulsed", detail: #"{"callback_status":"silent","last_fix_age_s":40,"lat":"PRIVATE"}"#),
            ProtocolEvent(name: "location_sample", detail: #"{"after_stall_request_s":1.25,"reason":"awaiting_stability","confirmed":false}"#),
            ProtocolEvent(name: "location_stall_recovery", detail: #"{"reason":"no_sample","callback_status":"silent"}"#),
            ProtocolEvent(name: "location_stall_recovery", detail: #"{"reason":"PRIVATE","after_stall_request_s":2}"#),
            ProtocolEvent(name: "location_sample", detail: #"{"after_stall_request_s":-1}"#)
        ])
        XCTAssertEqual(result[0]["reason"] as? String, "requested")
        XCTAssertEqual(result[0]["position_status"] as? String, "unknown")
        XCTAssertEqual(result[1]["last_fix_age_s"] as? Double, 40)
        XCTAssertEqual(result[2]["after_stall_request_s"] as? Double, 1.25)
        XCTAssertEqual(result[2]["confirmed"] as? Bool, false)
        XCTAssertEqual(result[3]["reason"] as? String, "no_sample")
        for row in result.suffix(2) { XCTAssertEqual(Set(row.keys), ["event", "redacted"]) }
    }

    func testRecoveryTerminalEventsKeepOnlyTheApplicableOutcome() throws {
        let result = try rows([
            ProtocolEvent(name: "real_location_recovery_ended", detail: #"{"recovery_attempt":2,"recovery_result":"timeout"}"#),
            ProtocolEvent(name: "real_location_restored", detail: #"{"recovery_attempt":3,"recovery_result":"restored"}"#),
            ProtocolEvent(name: "real_location_recovery_ended", detail: #"{"recovery_result":"restored"}"#),
            ProtocolEvent(name: "real_location_restored", detail: #"{"recovery_result":"timeout"}"#)
        ])
        XCTAssertEqual(result[0]["recovery_attempt"] as? Int, 2)
        XCTAssertEqual(result[0]["recovery_result"] as? String, "timeout")
        XCTAssertEqual(result[1]["recovery_result"] as? String, "restored")
        XCTAssertNil(result[2]["recovery_result"])
        XCTAssertNil(result[3]["recovery_result"])
    }

    func testExportsUTCMillisecondsInOrderAndUsesTrustedSessionMetadata() throws {
        XCTAssertTrue(ProtocolLogExport.text(for: []).isEmpty)
        let sessionID = UUID()
        var started = ProtocolEvent(
            timestamp: Date(timeIntervalSince1970: 0.125),
            name: "session_started",
            detail: #"{"event":"session_started","app_version":"1.0.0","build":"42","os_version":"17.4.1","control_mode":"route","session_id":"PRIVATE"}"#
        )
        started.sessionID = sessionID
        XCTAssertTrue(ProtocolLogExport.text(for: [started]).hasPrefix("[1970-01-01T00:00:00.125Z] {"))
        let result = try rows([
            started,
            ProtocolEvent(name: "network_changed", detail: #"{"network":"wifi_cellular","previous_network":"offline"}"#),
            ProtocolEvent(name: "session_ended", detail: #"{"reason":"completed","elapsed_s":1.25,"ack_count":3}"#)
        ])
        XCTAssertEqual(result[0]["event"] as? String, "session_started")
        XCTAssertEqual(result[0]["session_id"] as? String, sessionID.uuidString)
        XCTAssertEqual(result[0]["app_version"] as? String, "1.0.0")
        XCTAssertEqual(result[0]["build"] as? String, "42")
        XCTAssertEqual(result[0]["os_version"] as? String, "17.4.1")
        XCTAssertEqual(result[0]["control_mode"] as? String, "route")
        XCTAssertNil(result[1]["session_id"])
        XCTAssertEqual(result[1]["previous_network"] as? String, "offline")
        XCTAssertEqual(result[1]["network"] as? String, "wifi_cellular")
        XCTAssertEqual(result[2]["reason"] as? String, "completed")
        XCTAssertEqual(result[2]["elapsed_s"] as? Double, 1.25)
        XCTAssertEqual(result[2]["ack_count"] as? Int, 3)
    }

    func testRemovesCoordinatesMovementIdentifiersAndRawErrors() throws {
        let result = try rows([
            ProtocolEvent(name: "real_location_restored", detail: #"{"lat":12.34,"lon":56.78,"accuracy_m":8}"#),
            ProtocolEvent(
                name: "location_link_acknowledged",
                detail: #"{"lat":"12.34","lon":"56.78","alt":"90","geoid":"30","spd_kt":"8","crs":"15","count":60,"sats":12,"hdop":"0.7"}"#
            ),
            ProtocolEvent(name: "accessory_location_confirmed", detail: #"{"distance_m":2,"vert_acc_m":3,"alt_m":4}"#),
            ProtocolEvent(name: "virtual_accessory_published", detail: #"{"connection":"PRIVATE","endpoint":"PRIVATE"}"#),
            ProtocolEvent(name: "virtual_accessory_reconnecting", detail: #"{"reason":"PRIVATE\nerror","backoff_s":0.5}"#),
            ProtocolEvent(name: "virtual_accessory_error", detail: #"{"detail":"PRIVATE","attempt":2}"#, isError: true)
        ])
        XCTAssertEqual(Set(result[0].keys), ["event", "accuracy_m", "redacted"])
        XCTAssertEqual(Set(result[1].keys), ["event", "count", "sats", "hdop", "redacted"])
        XCTAssertEqual(result[1]["hdop"] as? Double, 0.7)
        XCTAssertEqual(Set(result[2].keys), ["event", "distance_m", "vert_acc_m", "redacted"])
        XCTAssertEqual(Set(result[3].keys), ["event", "redacted"])
        XCTAssertEqual(result[4]["backoff_s"] as? Double, 0.5)
        XCTAssertNil(result[4]["reason"])
        XCTAssertEqual(result[5]["is_error"] as? Bool, true)
        XCTAssertEqual(result[5]["attempt"] as? Int, 2)
    }

    func testProtocolFailuresKeepOnlyKnownCategoriesAndNoRawDescriptions() throws {
        let failures: [(Error, String)] = [
            (IAP2LinkError.timeout("PRIVATE"), "timeout"),
            (IAP2LinkError.protocolError("PRIVATE"), "protocol_error"),
            (IAP2LinkError.linkReset, "link_reset"),
            (IAP2LinkError.authenticationFailed("PRIVATE"), "authentication_failed"),
            (IAP2LinkError.identificationRejected("PRIVATE"), "identification_rejected"),
            (NSError(domain: RLErrorDomain, code: 2002), "socket_io"),
            (NSError(domain: RLErrorDomain, code: 2003), "timeout"),
            (NSError(domain: RLErrorDomain, code: 2004), "socket_closed"),
            (NSError(domain: RLErrorDomain, code: 4001), "protocol_error"),
            (NSError(domain: RLErrorDomain, code: -1), "other"),
            (NSError(domain: "PRIVATE", code: 2003), "other"),
            (NSError(domain: "PRIVATE", code: 1), "other")
        ]
        let events = failures.map { error, _ in
            ProtocolEvent(
                name: "virtual_accessory_reconnecting",
                detail: #"{"error_kind":"\#(ProtocolFailureKind(error).rawValue)","reason":"PRIVATE","backoff_s":0.5}"#
            )
        }
        let result = try rows(events)
        XCTAssertEqual(result.compactMap { $0["error_kind"] as? String }, failures.map { $0.1 })
        XCTAssertTrue(result.allSatisfy { $0["reason"] == nil && $0["redacted"] as? Bool == true })

        let extra = try rows([
            ProtocolEvent(name: "error", detail: #"{"error_kind":"authentication_failed","detail":"PRIVATE"}"#),
            ProtocolEvent(name: "virtual_accessory_error", detail: #"{"error_kind":"transport_incompatible"}"#),
            ProtocolEvent(name: "error", detail: #"{"error_kind":"PRIVATE"}"#),
            ProtocolEvent(name: "location_sample", detail: #"{"error_kind":"timeout"}"#)
        ])
        XCTAssertEqual(extra[0]["error_kind"] as? String, "authentication_failed")
        XCTAssertEqual(extra[1]["error_kind"] as? String, "transport_incompatible")
        XCTAssertNil(extra[2]["error_kind"])
        XCTAssertNil(extra[3]["error_kind"])
    }

    func testPreservesOnlyTypedProtocolMetadataInsideNestedParameters() throws {
        let result = try rows([
            ProtocolEvent(
                name: "message",
                detail: #"{"identifier":"0xfffa","parameters":[{"id":32769,"bytes":4,"data":"PRIVATE"},{"id":1,"bytes":0},{"id":"PRIVATE","bytes":10}]}"#
            ),
            ProtocolEvent(
                name: "location_requested",
                detail: #"{"sentences":[1,2],"min_intervals_ms":{"1":250,"2":1000,"PRIVATE":1}}"#
            ),
            ProtocolEvent(name: "message", detail: #"{"identifier":"PRIVATE","parameters":[{"id":1,"bytes":"PRIVATE"}]}"#),
            ProtocolEvent(name: "location_void_sent", detail: #"{"sentences":[1]}"#)
        ])
        XCTAssertEqual(result[0]["identifier"] as? String, "0xfffa")
        XCTAssertEqual(result[0]["parameters"] as? [[String: Int]], [["id": 32769, "bytes": 4], ["id": 1, "bytes": 0]])
        XCTAssertEqual(result[1]["sentences"] as? [Int], [1, 2])
        XCTAssertEqual(result[1]["min_intervals_ms"] as? [String: Int], ["1": 250, "2": 1000])
        XCTAssertNil(result[2]["identifier"])
        XCTAssertEqual(result[3]["sentences"] as? [Int], [1])
    }

    func testPreservesQualityAndConnectionStateWithoutErrorDescriptions() throws {
        let result = try rows([
            ProtocolEvent(
                name: "location_sample",
                detail: #"{"is_accessory":null,"is_simulated":false,"is_low_accuracy":true,"fix_age_s":0.5,"target_range":"near","reason":"unknown_source","state":"pending"}"#
            ),
            ProtocolEvent(name: "location_error", detail: #"{"domain":"kCLErrorDomain","code":0,"source":"keepalive","detail":"PRIVATE"}"#),
            ProtocolEvent(name: "refresh_required", detail: #"{"reason":"quality_degraded"}"#),
            ProtocolEvent(name: "keepalive_prepared", detail: #"{"auth":"when_in_use","mode":"location_only","indicator":true,"accuracy":"full","app_state":"foreground"}"#),
            ProtocolEvent(name: "virtual_accessory_closed", detail: #"{"connection_removed":true,"endpoint_removed":false}"#),
            ProtocolEvent(name: "virtual_accessory_reconnecting", detail: #"{"reason":"waiting_subscription_timeout"}"#)
        ])
        XCTAssertTrue(result[0]["is_accessory"] is NSNull)
        XCTAssertEqual(result[0]["is_simulated"] as? Bool, false)
        XCTAssertEqual(result[0]["is_low_accuracy"] as? Bool, true)
        XCTAssertEqual(result[0]["reason"] as? String, "unknown_source")
        XCTAssertEqual(result[0]["state"] as? String, "pending")
        XCTAssertEqual(result[1]["code"] as? Int, 0)
        XCTAssertEqual(result[1]["domain"] as? String, "kCLErrorDomain")
        XCTAssertEqual(result[1]["source"] as? String, "keepalive")
        XCTAssertEqual(result[2]["reason"] as? String, "quality_degraded")
        XCTAssertEqual(result[3]["auth"] as? String, "when_in_use")
        XCTAssertEqual(result[3]["indicator"] as? Bool, true)
        XCTAssertEqual(result[4]["connection_removed"] as? Bool, true)
        XCTAssertEqual(result[4]["endpoint_removed"] as? Bool, false)
        XCTAssertEqual(result[5]["reason"] as? String, "waiting_subscription_timeout")
    }

    func testTimeoutExportDistinguishesCallbackAcceptanceAndQuality() throws {
        let reasons = ["callback_timeout", "fix_timeout", "quality_timeout"]
        let result = try rows(reasons.map { reason in
            ProtocolEvent(
                name: "accessory_lock_lost",
                detail: #"{"reason":"\#(reason)","last_callback_s":0.5,"last_accepted_s":2,"last_match_s":25,"accepted_gap_s":1.5}"#
            )
        })
        XCTAssertEqual(result.compactMap { $0["reason"] as? String }, reasons)
        for row in result {
            XCTAssertNil(row["redacted"])
            XCTAssertEqual(row["last_callback_s"] as? Double, 0.5)
            XCTAssertEqual(row["last_accepted_s"] as? Int, 2)
            XCTAssertEqual(row["last_match_s"] as? Int, 25)
            XCTAssertEqual(row["accepted_gap_s"] as? Double, 1.5)
        }
    }

    func testExportPreservesStopPhasesAndAggregatedRejections() throws {
        var log = LocationSessionDiagnostics()
        log.start(UUID(), now: 0)
        for reason in LocationObservationWindow.Rejection.allCases {
            log.recordIgnoredSample(reason, now: 1)
        }
        var summary = log.context(now: 2)
        summary["reason"] = "user_stop"
        let json = try JSONSerialization.data(withJSONObject: summary)
        let result = try rows([
            ProtocolEvent(name: "session_stop_requested", detail: #"{"reason":"user_stop"}"#),
            ProtocolEvent(name: "session_ended", detail: String(decoding: json, as: UTF8.self)),
            ProtocolEvent(name: "accessory_lock_lost", detail: #"{"reason":"quality_degraded","is_frozen":true}"#),
            ProtocolEvent(name: "accessory_lock_lost", detail: #"{"reason":"dead_reckoning_screening_block"}"#)
        ])
        XCTAssertEqual(result[0]["event"] as? String, "session_stop_requested")
        XCTAssertEqual(result[0]["reason"] as? String, "user_stop")
        XCTAssertEqual(result[1]["ignored_samples"] as? Int, LocationObservationWindow.Rejection.allCases.count)
        for reason in LocationObservationWindow.Rejection.allCases {
            XCTAssertEqual(result[1][reason.rawValue] as? Int, 1)
        }
        XCTAssertEqual(result[2]["reason"] as? String, "quality_degraded")
        XCTAssertEqual(result[2]["is_frozen"] as? Bool, true)
        XCTAssertEqual(result[3]["reason"] as? String, "dead_reckoning_screening_block")
        XCTAssertTrue(result.allSatisfy { $0["redacted"] == nil })
    }

    func testBatchCallbackIndexOnlyAppearsOnBatchSummaries() throws {
        let result = try rows([
            ProtocolEvent(name: "location_batch_source_changed", detail: #"{"callback_count":2,"batch_callback_index":3}"#),
            ProtocolEvent(name: "location_batch_device_observed", detail: #"{"batch_callback_index":7}"#),
            ProtocolEvent(name: "location_sample", detail: #"{"batch_callback_index":3}"#),
            ProtocolEvent(name: "location_batch_source_changed", detail: #"{"batch_callback_index":true}"#)
        ])
        XCTAssertEqual(result[0]["callback_count"] as? Int, 2)
        XCTAssertEqual(result[0]["batch_callback_index"] as? Int, 3)
        XCTAssertEqual(result[1]["batch_callback_index"] as? Int, 7)
        for row in result.suffix(2) { XCTAssertNil(row["batch_callback_index"]) }
    }

    func testBatchSummaryKeepsSourceEvidenceWithoutCoordinatesOrSamplePayloads() throws {
        let result = try rows([ProtocolEvent(
            name: "location_batch_source_changed",
            detail: #"{"source":"keepalive","batch_count":3,"source_changes":2,"first_known_accessory":true,"last_known_accessory":true,"non_accessory_count":1,"fresh_device_count":1,"lat":37,"locations":["PRIVATE"]}"#
        )])
        let row = try XCTUnwrap(result.first)
        XCTAssertEqual(row["event"] as? String, "location_batch_source_changed")
        XCTAssertEqual(row["source"] as? String, "keepalive")
        XCTAssertEqual(row["batch_count"] as? Int, 3)
        XCTAssertEqual(row["source_changes"] as? Int, 2)
        XCTAssertEqual(row["first_known_accessory"] as? Bool, true)
        XCTAssertEqual(row["last_known_accessory"] as? Bool, true)
        XCTAssertEqual(row["non_accessory_count"] as? Int, 1)
        XCTAssertEqual(row["fresh_device_count"] as? Int, 1)
        XCTAssertNil(row["lat"])
        XCTAssertNil(row["locations"])
        XCTAssertEqual(row["redacted"] as? Bool, true)
    }

    func testDeviceObservationAndAuthorizationHistorySurviveRedaction() throws {
        let result = try rows([
            ProtocolEvent(
                name: "location_batch_device_observed",
                detail: #"{"source":"standalone","batch_count":2,"source_changes":0,"fresh_device_count":1,"lat":12.3,"locations":["PRIVATE"]}"#
            ),
            ProtocolEvent(name: "authorization_changed", detail: #"{"previous_auth":"when_in_use","auth":"denied"}"#),
            ProtocolEvent(name: "authorization_changed", detail: #"{"previous_auth":"denied","auth":"always"}"#),
            ProtocolEvent(name: "authorization_changed", detail: #"{"previous_auth":"PRIVATE","auth":"PRIVATE"}"#)
        ])
        XCTAssertEqual(result[0]["event"] as? String, "location_batch_device_observed")
        XCTAssertEqual(result[0]["source_changes"] as? Int, 0)
        XCTAssertEqual(result[0]["fresh_device_count"] as? Int, 1)
        XCTAssertNil(result[0]["lat"])
        XCTAssertNil(result[0]["locations"])
        XCTAssertEqual(result[1]["event"] as? String, "authorization_changed")
        XCTAssertEqual(result[1]["previous_auth"] as? String, "when_in_use")
        XCTAssertEqual(result[1]["auth"] as? String, "denied")
        XCTAssertEqual(result[2]["previous_auth"] as? String, "denied")
        XCTAssertEqual(result[2]["auth"] as? String, "always")
        XCTAssertNil(result[3]["previous_auth"])
        XCTAssertNil(result[3]["auth"])
    }

    func testAccuracyFlagAppearsOnlyOnLocationQualityEvents() throws {
        let names = [
            "location_sample", "accessory_location_confirmed", "accessory_lock_lost",
            "accessory_screening_blocked", "location_quality_degraded", "location_quality_recovered"
        ]
        let result = try rows((names + ["message"]).map {
            ProtocolEvent(name: $0, detail: #"{"is_low_accuracy":false}"#)
        })
        for row in result.prefix(names.count) {
            XCTAssertEqual(row["is_low_accuracy"] as? Bool, false)
        }
        XCTAssertNil(result.last?["is_low_accuracy"])
    }

    func testRecoveryTimelinePreservesTransitionReasonsAndCounts() throws {
        let result = try rows([
            ProtocolEvent(name: "location_quality_degraded", detail: #"{"state":"degraded","reason":"low_accuracy","accuracy_m":724.8,"ignored_samples":3}"#),
            ProtocolEvent(name: "location_quality_recovered", detail: #"{"state":"confirmed","accuracy_m":5.0}"#),
            ProtocolEvent(name: "accessory_lock_lost", detail: #"{"state":"recovering","reason":"callback_timeout"}"#),
            ProtocolEvent(name: "refresh_required", detail: #"{"reason":"recovery_timeout"}"#)
        ])
        XCTAssertEqual(result[0]["ignored_samples"] as? Int, 3)
        XCTAssertEqual(result[0]["reason"] as? String, "low_accuracy")
        XCTAssertEqual(result[1]["event"] as? String, "location_quality_recovered")
        XCTAssertEqual(result[2]["state"] as? String, "recovering")
        XCTAssertEqual(result[2]["reason"] as? String, "callback_timeout")
        XCTAssertEqual(result[3]["reason"] as? String, "recovery_timeout")
        XCTAssertTrue(result.allSatisfy { $0["redacted"] == nil })
    }

    func testUnknownNamesMalformedJSONAndUnexpectedTypesCannotInjectExtraLines() throws {
        let result = try rows([
            ProtocolEvent(name: "PRIVATE\nforged", detail: #"{"count":99}"#),
            ProtocolEvent(name: "error", detail: "PRIVATE\r\n[2026-01-01] {}", isError: true),
            ProtocolEvent(name: "message", detail: #"["PRIVATE"]"#),
            ProtocolEvent(name: "finished", detail: #"{"event":"PRIVATE","count":99}"#),
            ProtocolEvent(
                name: "location_sample",
                detail: #"{"reason":"private_key","domain":"PRIVATE","network":"PRIVATE","build":"1.PRIVATE","accuracy_m":{"lat":1},"is_fresh":"PRIVATE\u2028","unknown":12}"#
            )
        ])
        XCTAssertEqual(result[0]["event"] as? String, "unknown")
        XCTAssertEqual(result[1]["event"] as? String, "error")
        XCTAssertEqual(result[1]["is_error"] as? Bool, true)
        for row in result {
            XCTAssertTrue(Set(row.keys).isSubset(of: ["event", "is_error", "redacted"]))
            XCTAssertEqual(row["redacted"] as? Bool, true)
        }
    }
}

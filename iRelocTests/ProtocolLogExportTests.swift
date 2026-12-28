import Combine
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
            ProtocolEvent(name: "location_stall_recovery", detail: #"{"reason":"requested","callback_status":"unusable","position_status":"unknown","confirmed":false,"stall_threshold_s":72}"#),
            ProtocolEvent(name: "keepalive_location_pulsed", detail: #"{"callback_status":"silent","last_fix_age_s":40,"lat":"PRIVATE"}"#),
            ProtocolEvent(name: "location_sample", detail: #"{"after_stall_request_s":1.25,"reason":"awaiting_stability","confirmed":false}"#),
            ProtocolEvent(name: "location_stall_recovery", detail: #"{"reason":"no_sample","callback_status":"silent"}"#),
            ProtocolEvent(name: "location_stall_recovery", detail: #"{"reason":"PRIVATE","after_stall_request_s":2}"#),
            ProtocolEvent(name: "location_sample", detail: #"{"after_stall_request_s":-1}"#)
        ])
        XCTAssertEqual(result[0]["reason"] as? String, "requested")
        XCTAssertEqual(result[0]["stall_threshold_s"] as? Double, 72)
        XCTAssertEqual(result[0]["position_status"] as? String, "unknown")
        XCTAssertEqual(result[1]["last_fix_age_s"] as? Double, 40)
        XCTAssertEqual(result[2]["after_stall_request_s"] as? Double, 1.25)
        XCTAssertEqual(result[2]["confirmed"] as? Bool, false)
        XCTAssertEqual(result[3]["reason"] as? String, "no_sample")
        for row in result.suffix(2) { XCTAssertEqual(Set(row.keys), ["event", "redacted"]) }
    }

    func testPassiveRetryReasonIsLimitedToBlockedActions() throws {
        let result = try rows([
            ProtocolEvent(name: "manual_retry_blocked", detail: #"{"retry_blocked_reason":"observing_position","lat":37}"#),
            ProtocolEvent(name: "manual_retry_blocked", detail: #"{"retry_blocked_reason":"PRIVATE"}"#),
            ProtocolEvent(name: "location_sample", detail: #"{"retry_blocked_reason":"observing_position"}"#)
        ])
        XCTAssertEqual(result[0]["retry_blocked_reason"] as? String, "observing_position")
        XCTAssertNil(result[0]["lat"])
        for row in result.suffix(2) { XCTAssertNil(row["retry_blocked_reason"]) }
    }

    func testBackgroundActivityAndRestartFieldsAreScopedAndTyped() throws {
        let statuses = BackgroundSessionStatus.allCases.map {
            ProtocolEvent(name: "keepalive_background_session", detail: #"{"background_session_status":"\#($0.rawValue)"}"#)
        }
        let statusRows = try rows(statuses)
        XCTAssertEqual(statusRows.compactMap { $0["background_session_status"] as? String },
                       BackgroundSessionStatus.allCases.map(\.rawValue))

        let result = try rows([
            ProtocolEvent(name: "location_stall_recovery",
                          detail: #"{"reason":"applied","stall_trigger":"post_refresh","before_window_gap_ms":26}"#),
            ProtocolEvent(name: "location_stall_recovery", detail: #"{"reason":"sample_received","stall_trigger":"foreground"}"#),
            ProtocolEvent(name: "location_silence_notified", detail: #"{"notification_outcome":"scheduled"}"#),
            ProtocolEvent(name: "location_stall_recovery",
                          detail: #"{"reason":"requested","stall_trigger":"subscription","lon":-99}"#),
            ProtocolEvent(name: "keepalive_background_session", detail: #"{"background_session_status":"PRIVATE","lat":32}"#),
            ProtocolEvent(name: "location_stall_recovery", detail: #"{"reason":"PRIVATE","stall_trigger":"PRIVATE","lon":-99}"#),
            ProtocolEvent(name: "message", detail: #"{"stall_trigger":"manual","background_session_status":"nominal","before_window_gap_ms":9}"#),
            ProtocolEvent(name: "location_sample", detail: #"{"notification_outcome":"scheduled","stall_trigger":"watchdog"}"#)
        ])
        XCTAssertEqual(result[0]["reason"] as? String, "applied")
        XCTAssertEqual(result[0]["stall_trigger"] as? String, "post_refresh")
        XCTAssertEqual(result[0]["before_window_gap_ms"] as? Int, 26)
        XCTAssertEqual(result[1]["reason"] as? String, "sample_received")
        XCTAssertEqual(result[1]["stall_trigger"] as? String, "foreground")
        XCTAssertEqual(result[2]["notification_outcome"] as? String, "scheduled")
        XCTAssertEqual(result[3]["stall_trigger"] as? String, "subscription")
        XCTAssertNil(result[3]["lon"])
        for row in result.dropFirst(4) { XCTAssertEqual(Set(row.keys), ["event", "redacted"]) }

        for input in ["true", "-1", "1.25", "60001", #""PRIVATE""#] {
            let event = ProtocolEvent(name: "refresh_required", detail: #"{"before_window_gap_ms":\#(input)}"#)
            XCTAssertNil(try rows([event])[0]["before_window_gap_ms"])
        }
    }

    func testDeliveryHandoffExportsOnlyScopedCountsAndKnownStatus() throws {
        let detail = #"{"stall_attempt":2,"listener_active":true,"background_session_status":"pending","raw_callback_count":165,"ignored_before_restart":1,"before_restart_gap_ms":7,"before_window_gap_ms":4,"last_rejected_source":"simulated"}"#
        let result = try rows([
            ProtocolEvent(name: "location_stall_recovery", detail: detail),
            ProtocolEvent(name: "message", detail: detail),
            ProtocolEvent(name: "location_stall_recovery",
                          detail: #"{"background_session_status":"PRIVATE","last_rejected_source":"PRIVATE","stall_attempt":3,"raw_callback_count":-1,"ignored_before_restart":0.1,"before_restart_gap_ms":60001,"latitude":35}"#),
            ProtocolEvent(name: "location_stall_recovery",
                          detail: #"{"stall_attempt":true,"raw_callback_count":1.5,"before_restart_gap_ms":false,"ignored_before_restart":"PRIVATE","listener_active":1,"lon":45}"#)
        ])
        XCTAssertNil(result[0]["redacted"])
        XCTAssertEqual(result[0]["raw_callback_count"] as? Int, 165)
        XCTAssertEqual(result[0]["stall_attempt"] as? Int, 2)
        XCTAssertEqual(result[0]["background_session_status"] as? String, "pending")
        XCTAssertEqual(result[0]["before_restart_gap_ms"] as? Int, 7)
        XCTAssertEqual(result[0]["last_rejected_source"] as? String, "simulated")
        for row in result.dropFirst() { XCTAssertEqual(Set(row.keys), ["event", "redacted"]) }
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
            "accessory_screening_blocked", "location_quality_degraded", "location_quality_recovered", "location_update_silent"
        ]
        let result = try rows((names + ["message"]).map {
            ProtocolEvent(name: $0, detail: #"{"is_low_accuracy":false}"#)
        })
        for row in result.prefix(names.count) {
            XCTAssertEqual(row["is_low_accuracy"] as? Bool, false)
        }
        XCTAssertNil(result.last?["is_low_accuracy"])
        let numeric = ProtocolEvent(name: "location_update_silent", detail: #"{"is_low_accuracy":1}"#)
        XCTAssertNil(try rows([numeric])[0]["is_low_accuracy"])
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

    @MainActor
    func testBusinessTimelineKeepsAllSamplesInRedactedExport() async throws {
        let store = ProtocolLogStore()
        let important = ["session_started", "target_changed", "accessory_location_confirmed",
                         "location_quality_degraded", "location_update_silent", "accessory_lock_lost",
                         "refresh_required", "manual_retry", "session_stop_requested", "session_ended",
                         "real_location_recovery_started", "real_location_restored"]
        let details = ["location_sample", "keepalive_location_nudged", "message", "location_link_acknowledged"]
        for name in important + details {
            store.append(ProtocolEvent(name: name, detail: #"{"lat":1,"lon":2,"text":"PRIVATE"}"#))
        }
        var transition = ProtocolEvent(name: "location_sample", detail: #"{"display_state":"sustained_deviation"}"#)
        transition.isDeviationTransition = true
        store.append(transition)
        let visible = store.events.filter { ProtocolLogStore.isBusinessEvent($0) }
        XCTAssertEqual(visible.map(\.name), important + ["location_sample"])
        XCTAssertEqual(visible.last?.id, transition.id)
        XCTAssertTrue(ProtocolLogStore.diagnosticEventNames.isSuperset(of: ProtocolLogStore.businessEventNames))
        let exported = store.export()
        XCTAssertEqual(exported.split(separator: "\n").count, important.count + details.count + 1)
        XCTAssertEqual(exported.components(separatedBy: "sustained_deviation").count, 2)
        XCTAssertTrue(exported.contains("location_link_acknowledged"))
        XCTAssertFalse(exported.contains("PRIVATE"))
        XCTAssertFalse(exported.contains("\"lat\""))
    }

    @MainActor
    func testDualChannelLogStoreRetainsDiagnosticsAcrossTransportStorms() async {
        let store = ProtocolLogStore()
        for i in 0..<20 {
            store.append(ProtocolEvent(
                timestamp: Date(timeIntervalSince1970: Double(i)),
                name: "location_sample",
                detail: #"{"reason":"matched","confirmed":true}"#
            ))
        }
        // Burst 400 non-diagnostic transport/ACK events; diagnostic channel must remain intact.
        for j in 0..<400 {
            store.append(ProtocolEvent(
                timestamp: Date(timeIntervalSince1970: 100 + Double(j)),
                name: "location_link_acknowledged",
                detail: #"{"count":\#(j)}"#
            ))
        }
        let retainedSamples = store.events.filter { $0.name == "location_sample" }
        XCTAssertEqual(retainedSamples.count, 20)
        XCTAssertEqual(store.droppedDiagnosticEvents, 0)
        XCTAssertEqual(store.droppedTransportEvents, 100)
        XCTAssertEqual(store.droppedEvents, 100)
    }

    @MainActor
    func testReconnectTrafficSharesTheDiagnosticsFilterButNotTheEvidenceQuota() async throws {
        let store = ProtocolLogStore()
        let evidence = ["session_started", "location_sample", "location_update_silent",
                        "location_observation_advisory", "manual_retry_blocked", "accessory_location_confirmed"]
        let traffic = [
            "iap2_link_reset_sent", "virtual_accessory_reconnecting", "virtual_accessory_closed",
            "link_ready", "identification_accepted", "authentication_succeeded", "location_requested",
            "keepalive_location_activated", "location_stopped", "subscription_resumed",
            "keepalive_refreshed", "keepalive_location_nudged", "auto_lock_nudge", "virtual_accessory_error"
        ]
        XCTAssertTrue(ProtocolLogStore.diagnosticEventNames.isSuperset(of: evidence + traffic))
        for name in evidence { store.append(ProtocolEvent(name: name, detail: "{}")) }
        for _ in 0..<45 {
            for name in traffic {
                store.append(ProtocolEvent(name: name, detail: "{}", isError: name == "virtual_accessory_error"))
            }
        }
        XCTAssertEqual(store.events.prefix(evidence.count).map(\.name), evidence)
        XCTAssertEqual(store.droppedDiagnosticEvents, 0)
        XCTAssertEqual(store.droppedTransportEvents, 45 * traffic.count - 300)
        let first = store.export(try XCTUnwrap(store.events.first))
        XCTAssertTrue(first.contains(#""dropped_diagnostic_events":0"#))
        XCTAssertTrue(first.contains(#""dropped_protocol_events":330"#))
    }

    @MainActor
    func testDelayedEventsAndHistoryPreserveArrivalOrderAcrossTiedTimestamps() async {
        let store = ProtocolLogStore()
        func event(_ time: Double, _ name: String) -> ProtocolEvent {
            ProtocolEvent(timestamp: Date(timeIntervalSince1970: time), name: name, detail: "{}")
        }
        let transport = event(2, "location_requested")
        let fix = event(2, "location_sample")
        let late = event(1, "link_ready")
        let history = event(2, "location_sample")
        let older = event(0, "session_started")
        store.append(transport)
        store.append(fix)
        store.append(late)
        store.insertHistory([history, older])
        XCTAssertEqual(store.events.map(\.id), [older, late, transport, fix, history].map(\.id))
    }

    @MainActor
    func testBackfilledTiesStayAfterEarlierArrivalsAndPublishOnce() async {
        let store = ProtocolLogStore()
        let first = Date(timeIntervalSince1970: 1)
        let original = ProtocolEvent(timestamp: first, name: "location_sample", detail: "{}")
        let latest = ProtocolEvent(timestamp: first.addingTimeInterval(1), name: "message", detail: "{}")
        let lateTransport = ProtocolEvent(timestamp: first, name: "link_ready", detail: "{}")
        let lateFix = ProtocolEvent(timestamp: first, name: "location_sample", detail: "{}")
        store.append(original)
        store.append(latest)

        var published: [[UUID]] = []
        let subscription = store.$events.dropFirst().sink { published.append($0.map(\.id)) }
        defer { subscription.cancel() }
        store.insertHistory([])
        store.insertHistory([lateTransport, lateFix])

        let expected = [original, lateTransport, lateFix, latest].map(\.id)
        XCTAssertEqual(published, [expected])
        XCTAssertEqual(store.events.map(\.id), expected)
    }

    @MainActor
    func testOnlyTheFirstRetainedEventExportsTrustedDropCountsAcrossChannels() async throws {
        let store = ProtocolLogStore()
        let forged = #"{"dropped_events":77,"dropped_diagnostic_events":88,"dropped_protocol_events":99,"lat":37}"#
        let time = Date(timeIntervalSince1970: 1)
        for _ in 0..<501 {
            store.append(ProtocolEvent(timestamp: time, name: "location_sample", detail: forged))
        }
        for _ in 0..<302 {
            store.append(ProtocolEvent(timestamp: time, name: "message", detail: forged))
        }
        let lines = store.export().components(separatedBy: .newlines)
        XCTAssertEqual(lines.count, 800)
        XCTAssertEqual(lines.first, store.export(try XCTUnwrap(store.events.first)))
        XCTAssertEqual(lines.last, store.export(try XCTUnwrap(store.events.last)))
        XCTAssertTrue(lines.dropFirst().allSatisfy { !$0.contains("dropped_") })
        XCTAssertFalse(lines[0].contains(#""lat""#))
        XCTAssertTrue(lines[0].contains(#""dropped_events":3"#))
        XCTAssertTrue(lines[0].contains(#""dropped_diagnostic_events":1"#))
        XCTAssertTrue(lines[0].contains(#""dropped_protocol_events":2"#))
        store.clear()
        store.append(ProtocolEvent(name: "message", detail: forged))
        XCTAssertFalse(store.export().contains("dropped_"))
        XCTAssertEqual(store.droppedEvents, 0)
    }

    func testAdvisorySilenceAndRecoveryDwellExportOnlyAppropriateEvidence() throws {
        let result = try rows([
            ProtocolEvent(name: "location_observation_advisory",
                          detail: #"{"reason":"recovery_timeout","advice":"observe","awaiting_recovery_dwell":false}"#),
            ProtocolEvent(name: "location_update_silent",
                          detail: #"{"reason":"callback_timeout","initial_reason":"fix_timeout","callback_status":"silent"}"#),
            ProtocolEvent(name: "location_sample",
                          detail: #"{"reason":"awaiting_dwell","requires_strict_reconfirmation":true,"dwell_remaining_s":0.75}"#),
            ProtocolEvent(name: "manual_retry_blocked", detail: #"{"retry_blocked_reason":"awaiting_dwell"}"#),
            ProtocolEvent(name: "manual_retry_blocked", detail: #"{"retry_blocked_reason":"guide_active"}"#),
            ProtocolEvent(name: "session_started", detail: #"{"reference_source":"cached"}"#),
            ProtocolEvent(name: "target_changed", detail: #"{"reference_source":"live"}"#),
            ProtocolEvent(name: "location_observation_advisory",
                          detail: #"{"reason":"PRIVATE","advice":"check","retry_blocked_reason":"guide_active"}"#),
            ProtocolEvent(name: "location_update_silent",
                          detail: #"{"reason":"recovery_timeout","dwell_remaining_s":-1,"requires_strict_reconfirmation":1}"#),
            ProtocolEvent(name: "message", detail: #"{"awaiting_recovery_dwell":true,"dwell_remaining_s":0.2,"reference_source":"cached"}"#),
            ProtocolEvent(name: "location_sample", detail: #"{"dwell_remaining_s":true,"awaiting_recovery_dwell":0}"#),
            ProtocolEvent(name: "target_changed", detail: #"{"reference_source":"PRIVATE"}"#)
        ])
        for row in result.prefix(7) { XCTAssertNil(row["redacted"]) }
        XCTAssertEqual(result[0]["advice"] as? String, "observe")
        XCTAssertEqual(result[0]["awaiting_recovery_dwell"] as? Bool, false)
        XCTAssertEqual(result[1]["reason"] as? String, "callback_timeout")
        XCTAssertEqual(result[1]["initial_reason"] as? String, "fix_timeout")
        XCTAssertEqual(result[2]["requires_strict_reconfirmation"] as? Bool, true)
        XCTAssertEqual(result[2]["dwell_remaining_s"] as? Double, 0.75)
        XCTAssertEqual(result[3]["retry_blocked_reason"] as? String, "awaiting_dwell")
        XCTAssertEqual(result[4]["retry_blocked_reason"] as? String, "guide_active")
        XCTAssertEqual(result[5]["reference_source"] as? String, "cached")
        XCTAssertEqual(result[6]["reference_source"] as? String, "live")
        for row in result.dropFirst(7) { XCTAssertEqual(Set(row.keys), ["event", "redacted"]) }
    }

    func testListenerFlagsAreScopedToTheirOwnEvents() throws {
        let result = try rows([
            ProtocolEvent(name: "keepalive_location_activated", detail: #"{"forced_restart":false}"#),
            ProtocolEvent(name: "subscription_resumed", detail: #"{"listener_active":true}"#),
            ProtocolEvent(name: "location_sample", detail: #"{"forced_restart":true,"listener_active":false}"#),
            ProtocolEvent(name: "subscription_resumed", detail: #"{"listener_active":1}"#)
        ])
        XCTAssertEqual(result[0]["forced_restart"] as? Bool, false)
        XCTAssertEqual(result[1]["listener_active"] as? Bool, true)
        for row in result.suffix(2) { XCTAssertEqual(Set(row.keys), ["event", "redacted"]) }
    }

    func testProcessingPathOnlyAllowsKnownNetworksOnLocationSamplesAndBatches() throws {
        let result = try rows([
            ProtocolEvent(name: "location_sample", detail: #"{"network":"wifi","network_at_processing":"cellular"}"#),
            ProtocolEvent(name: "location_batch_source_changed", detail: #"{"network_at_processing":"wifi_cellular"}"#),
            ProtocolEvent(name: "location_sample", detail: #"{"network_at_processing":"PRIVATE"}"#),
            ProtocolEvent(name: "message", detail: #"{"network_at_processing":"wifi"}"#)
        ])
        XCTAssertEqual(result[0]["network"] as? String, "wifi")
        XCTAssertEqual(result[0]["network_at_processing"] as? String, "cellular")
        XCTAssertEqual(result[1]["network_at_processing"] as? String, "wifi_cellular")
        for row in result.suffix(2) { XCTAssertEqual(Set(row.keys), ["event", "redacted"]) }
    }

    func testActivityAndSourceEvidenceSurvivesExportOnlyOnExpectedEvents() throws {
        let activity = LocationActivityDiagnostics()
        _ = activity.fields(for: "app_background", now: 1)
        for signal in LocationActivityDiagnostics.Signal.allCases {
            activity.record(signal, at: 2)
            activity.record(signal, at: 4)
        }
        var summary = activity.fields(for: "app_foreground", now: 6)
        summary["listener_active"] = true
        summary["last_fix_vert_acc_m"] = 167.89
        let json = try JSONSerialization.data(withJSONObject: summary)
        let result = try rows([
            ProtocolEvent(name: "app_foreground", detail: String(decoding: json, as: UTF8.self)),
            ProtocolEvent(name: "location_sample", detail: #"{"previous_fix_source":"accessory","previous_fix_distance_m":0.05,"previous_fix_accuracy_m":37.86,"previous_fix_vert_acc_m":167.89,"source_change_gap_s":11.286,"since_foreground_s":5.519,"far_non_accessory_streak":1}"#),
            ProtocolEvent(name: "message", detail: String(decoding: json, as: UTF8.self)),
            ProtocolEvent(name: "location_sample", detail: #"{"previous_fix_source":"PRIVATE","previous_fix_lat":1,"previous_fix_lon":2,"previous_fix_accuracy_m":true,"source_change_gap_s":-1,"far_non_accessory_streak":"PRIVATE"}"#),
            ProtocolEvent(name: "app_foreground", detail: #"{"previous_fix_source":"accessory","background_duration_s":false,"background_ack_count":-1,"listener_active":1,"last_send_s":"PRIVATE"}"#)
        ])
        XCTAssertNil(result[0]["redacted"])
        XCTAssertEqual(result[0]["background_max_send_gap_s"] as? Double, 2)
        XCTAssertEqual(result[0]["background_callback_count"] as? Int, 2)
        XCTAssertNil(result[1]["redacted"])
        XCTAssertEqual(result[1]["previous_fix_source"] as? String, "accessory")
        XCTAssertEqual(result[1]["far_non_accessory_streak"] as? Int, 1)
        for row in result.suffix(3) { XCTAssertEqual(Set(row.keys), ["event", "redacted"]) }
    }

    func testProcessingAckCountOnlyExportsNonnegativeIntegersForSamplesAndBatches() throws {
        let events = ["location_sample", "location_batch_source_changed", "location_batch_device_observed", "app_foreground"]
        let valid = try rows(events.map { ProtocolEvent(name: $0, detail: #"{"ack_count":1,"ack_count_at_processing":2}"#) })
        for row in valid.prefix(3) {
            XCTAssertEqual(row["ack_count"] as? Int, 1)
            XCTAssertEqual(row["ack_count_at_processing"] as? Int, 2)
            XCTAssertNil(row["redacted"])
        }
        XCTAssertNil(valid.last?["ack_count_at_processing"])
        for value in ["true", "-1", "1.1", "\"PRIVATE\""] {
            let event = ProtocolEvent(name: "location_sample", detail: "{\"ack_count_at_processing\":\(value)}")
            let row = try XCTUnwrap(rows([event]).first)
            XCTAssertEqual(Set(row.keys), ["event", "redacted"])
        }
    }

    func testLossRecoveryAndNudgeResultsAllowOnlyKnownValues() throws {
        let loss = LocationLossRecovery(startedAt: 10, deadline: 42, phase: .verifying,
                                        trigger: .manual, attemptStartedAt: 18)
        var fields = loss.fields(at: 30)
        fields["recovery_outcome"] = "confirmed"
        let detail = try JSONSerialization.data(withJSONObject: fields)
        let events = [
            ProtocolEvent(name: "location_recovery_result", detail: String(decoding: detail, as: UTF8.self)),
            ProtocolEvent(name: "location_drift_result", detail: #"{"drift_nudge_outcome":"source_changed","drift_nudge_count":3,"best_horizontal_accuracy_m":5,"horizontal_growth_m":24.11,"vertical_growth_m":166.26}"#),
            ProtocolEvent(name: "location_loss_notified", detail: #"{"notification_outcome":"permission_denied"}"#),
            ProtocolEvent(name: "location_sample", detail: #"{"since_confirmation_s":2,"since_subscription_s":3,"since_services_restored_s":4,"since_first_accessory_fix_s":2.5}"#),
            ProtocolEvent(name: "manual_retry_blocked", detail: #"{"retry_blocked_reason":"recovery_in_progress"}"#),
            ProtocolEvent(name: "manual_retry_blocked", detail: #"{"retry_blocked_reason":"recovery_exhausted"}"#),
            ProtocolEvent(name: "session_started", detail: #"{"drift_nudges_enabled":false}"#)
        ]
        let result = try rows(events)
        XCTAssertTrue(result.allSatisfy { $0["redacted"] == nil })
        XCTAssertEqual(result[0]["recovery_attempt"] as? Int, 1)
        XCTAssertEqual(result[0]["recovery_trigger"] as? String, "manual")
        XCTAssertEqual(result[0]["since_loss_s"] as? Double, 20)
        XCTAssertEqual(result[0]["recovery_elapsed_s"] as? Double, 12)
        XCTAssertEqual(result[0]["recovery_remaining_s"] as? Double, 12)
        let invalid = [
            ProtocolEvent(name: "location_recovery_result", detail: #"{"recovery_outcome":"PRIVATE","recovery_trigger":"PRIVATE","recovery_attempt":true,"lat":1,"lon":2,"recovery_remaining_s":-1}"#),
            ProtocolEvent(name: "location_drift_result", detail: #"{"drift_nudge_outcome":"PRIVATE","drift_nudge_count":4,"best_horizontal_accuracy_m":false,"horizontal_growth_m":-1}"#),
            ProtocolEvent(name: "location_loss_notified", detail: #"{"notification_outcome":"PRIVATE","body":"PRIVATE"}"#),
            ProtocolEvent(name: "location_sample", detail: #"{"drift_nudge_outcome":"improved","notification_outcome":"scheduled","recovery_outcome":"timeout","since_loss_s":"PRIVATE","recovery_attempt":2}"#),
            ProtocolEvent(name: "message", detail: #"{"recovery_trigger":"manual","since_subscription_s":1,"drift_nudges_enabled":true}"#)
        ]
        for row in try rows(invalid) { XCTAssertEqual(Set(row.keys), ["event", "redacted"]) }
    }

    func testSessionSummaryAndRecoveryCountsAreScopedToTypedEvents() throws {
        let results = try rows([
            ProtocolEvent(name: "location_sample", detail: #"{"previous_source_span_s":896.2,"source_span_s":0,"since_listener_started_s":911.6,"since_target_changed_s":380,"session_best_horizontal_accuracy_m":3.55,"session_best_vertical_accuracy_m":9.5}"#),
            ProtocolEvent(name: "location_recovery_result", detail: #"{"recovery_outcome":"timeout","recovery_failure_reason":"non_accessory","recovery_accessory_fix_count":0,"recovery_non_accessory_fix_count":7}"#),
            ProtocolEvent(name: "location_recovery_result", detail: #"{"recovery_failure_reason":"PRIVATE","recovery_accessory_fix_count":true,"recovery_non_accessory_fix_count":-1,"latitude":1,"longitude":2}"#),
            ProtocolEvent(name: "location_recovery_result", detail: #"{"previous_source_span_s":1,"recovery_accessory_fix_count":1.5,"session_best_horizontal_accuracy_m":-1,"session_best_vertical_accuracy_m":"PRIVATE"}"#),
            ProtocolEvent(name: "location_sample", detail: #"{"source_span_s":false,"since_listener_started_s":-1,"recovery_failure_reason":"low_accuracy","recovery_accessory_fix_count":1}"#),
            ProtocolEvent(name: "message", detail: #"{"source_span_s":10,"since_target_changed_s":1,"session_best_horizontal_accuracy_m":2,"recovery_non_accessory_fix_count":4}"#)
        ])
        XCTAssertNil(results[0]["redacted"])
        XCTAssertEqual(results[0]["previous_source_span_s"] as? Double, 896.2)
        XCTAssertNil(results[1]["redacted"])
        XCTAssertEqual(results[1]["recovery_failure_reason"] as? String, "non_accessory")
        XCTAssertEqual(results[1]["recovery_accessory_fix_count"] as? Int, 0)
        XCTAssertEqual(results[1]["recovery_non_accessory_fix_count"] as? Int, 7)
        for row in results.dropFirst(2) { XCTAssertEqual(Set(row.keys), ["event", "redacted"]) }
        let success = ProtocolEvent(name: "location_recovery_result",
                                    detail: #"{"recovery_outcome":"confirmed","recovery_failure_reason":"non_accessory"}"#)
        let confirmed = try rows([success])[0]
        XCTAssertNil(confirmed["recovery_failure_reason"])
        XCTAssertEqual(confirmed["recovery_outcome"] as? String, "confirmed")
    }

    func testNewDecisionAndRetryFieldsAreAllowlistedWithStrictTypes() throws {
        let result = try rows([
            ProtocolEvent(
                name: "location_sample",
                detail: #"{"display_state":"horizontal_match_vertical_risk","required_fixes":2,"valid_sample_count":1,"candidate_remaining_s":14.5,"candidate_reset_reason":"expired","observed_interval_s":15.0,"pairing_window_s":29.0,"awaiting_update_s":23.25,"stall_threshold_s":46.5,"vertical_risk":true,"has_historical_confirmation":true,"last_historical_match_s":5.2,"reference_status":"valid"}"#
            ),
            ProtocolEvent(
                name: "manual_retry_blocked",
                detail: #"{"retry_blocked_reason":"already_confirmed","confirmed":true,"lat":37.0}"#
            ),
            ProtocolEvent(
                name: "location_sample",
                detail: #"{"display_state":"PRIVATE","candidate_reset_reason":"PRIVATE","reference_status":"PRIVATE","vertical_risk":1,"valid_sample_count":true}"#
            )
        ])
        XCTAssertNil(result[0]["redacted"])
        XCTAssertEqual(result[0]["display_state"] as? String, "horizontal_match_vertical_risk")
        XCTAssertEqual(result[0]["required_fixes"] as? Int, 2)
        XCTAssertEqual(result[0]["valid_sample_count"] as? Int, 1)
        XCTAssertEqual(result[0]["candidate_remaining_s"] as? Double, 14.5)
        XCTAssertEqual(result[0]["candidate_reset_reason"] as? String, "expired")
        XCTAssertEqual(result[0]["observed_interval_s"] as? Double, 15.0)
        XCTAssertEqual(result[0]["pairing_window_s"] as? Double, 29.0)
        XCTAssertEqual(result[0]["awaiting_update_s"] as? Double, 23.25)
        XCTAssertEqual(result[0]["stall_threshold_s"] as? Double, 46.5)
        XCTAssertEqual(result[0]["vertical_risk"] as? Bool, true)
        XCTAssertEqual(result[0]["has_historical_confirmation"] as? Bool, true)
        XCTAssertEqual(result[0]["last_historical_match_s"] as? Double, 5.2)
        XCTAssertEqual(result[0]["reference_status"] as? String, "valid")

        XCTAssertEqual(result[1]["event"] as? String, "manual_retry_blocked")
        XCTAssertEqual(result[1]["retry_blocked_reason"] as? String, "already_confirmed")
        XCTAssertNil(result[1]["lat"])
        XCTAssertEqual(result[1]["redacted"] as? Bool, true)

        XCTAssertEqual(Set(result[2].keys), ["event", "redacted"])
    }
}

import Combine
import CoreLocation
import Foundation
import XCTest
@testable import iReloc

final class LiveCoreLocationMonitorTests: XCTestCase {
    // Supply known and unknown sources without relying on a simulator's sourceInfo round-trip.
    private final class FixtureLocation: CLLocation, @unchecked Sendable {
        private let fixtureSource: CLLocationSourceInformation?
        override var sourceInformation: CLLocationSourceInformation? { fixtureSource }

        init(horizontalAccuracy: Double, timestamp: Date, source: CLLocationSourceInformation?) {
            fixtureSource = source
            super.init(
                coordinate: CLLocationCoordinate2D(latitude: 37, longitude: -122),
                altitude: 0, horizontalAccuracy: horizontalAccuracy, verticalAccuracy: -1, timestamp: timestamp
            )
        }

        required init?(coder: NSCoder) { return nil }
    }

    private func fix(
        horizontalAccuracy: Double = 5, accessory: Bool? = nil, simulated: Bool = false, age: TimeInterval = 0
    ) -> CLLocation {
        let source = accessory.map {
            CLLocationSourceInformation(
                softwareSimulationState: simulated, andExternalAccessoryState: $0
            )
        }
        return FixtureLocation(
            horizontalAccuracy: horizontalAccuracy, timestamp: Date(timeIntervalSinceNow: -age), source: source
        )
    }

    @MainActor
    func testRapidAccuracyChangesAreDeliveredInOrderAfterEachWrite() async {
        let monitor = LiveCoreLocationMonitor()
        monitor.syncAuthorization(status: .authorizedAlways, accuracy: .fullAccuracy)
        var changes: [Bool] = []
        monitor.onAccuracyChange = { [weak monitor] reduced in
            XCTAssertEqual(monitor?.isReducedAccuracy, reduced)
            changes.append(reduced)
        }
        monitor.syncAuthorization(status: .authorizedAlways, accuracy: .reducedAccuracy)
        monitor.syncAuthorization(status: .authorizedAlways, accuracy: .reducedAccuracy)
        monitor.syncAuthorization(status: .authorizedAlways, accuracy: .fullAccuracy)
        XCTAssertEqual(changes, [true, false])
    }

    @MainActor
    func testKeepAliveReportsOneSourceRoundTripAndForwardsOnlyTheLastFix() async throws {
        let keepAlive = BackgroundKeepAlive()
        let manager = CLLocationManager()
        let batch = [fix(accessory: true, age: 2), fix(accessory: false, age: 1), fix(accessory: true)]
        var events: [[String: Any]] = []
        var forwarded: [CLLocation] = []
        keepAlive.onDiagnostic = { name, details in
            if name == "location_batch_source_changed" { events.append(details) }
        }
        keepAlive.onLocationUpdate = { forwarded.append($0) }

        keepAlive.locationManager(manager, didUpdateLocations: batch)
        XCTAssertTrue(events.isEmpty)
        XCTAssertTrue(forwarded.isEmpty)
        keepAlive.prepareForSession()
        defer { keepAlive.stop() }
        keepAlive.locationManager(manager, didUpdateLocations: batch)

        XCTAssertEqual(forwarded.count, 1)
        XCTAssertTrue(forwarded.first === batch.last)
        XCTAssertEqual(events.count, 1)
        let fields = try XCTUnwrap(events.first)
        XCTAssertEqual(Set(fields.keys), [
            "source", "batch_count", "delivery_delay_ms", "source_changes", "first_known_accessory",
            "last_known_accessory", "non_accessory_count", "fresh_device_count", "network", "network_at_processing"
        ])
        XCTAssertEqual(fields["source"] as? String, "keepalive")
        XCTAssertEqual(fields["batch_count"] as? Int, 3)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(fields["delivery_delay_ms"] as? Double), 0)
        XCTAssertEqual(fields["source_changes"] as? Int, 2)
        XCTAssertEqual(fields["first_known_accessory"] as? Bool, true)
        XCTAssertEqual(fields["last_known_accessory"] as? Bool, true)
        XCTAssertEqual(fields["non_accessory_count"] as? Int, 1)
        XCTAssertEqual(fields["fresh_device_count"] as? Int, 1)
    }

    func testBatchSummaryUsesCurrentDeliveryDelayBeforeTheLastFixIsProcessed() throws {
        let batch = [fix(accessory: false), fix(accessory: true)]
        let activity = LocationActivityDiagnostics()
        activity.beginBackground(at: 10)
        activity.record(.ack, at: 11, acknowledged: 1)
        let delivery = LocationDelivery(receivedAt: 12, batchCount: batch.count, activity: activity.recordCallback(at: 12))
        activity.record(.ack, at: 13, acknowledged: 2)
        _ = activity.fields(for: "app_foreground", now: 14)
        for source in [LocationDiagnosticSource.keepalive, .standalone] {
            var events: [[String: Any]] = []
            source.reportBatch(batch, delivery: delivery, processedAt: 15) { name, fields in
                XCTAssertEqual(name, "location_batch_source_changed")
                events.append(fields)
            }
            XCTAssertEqual(events.count, 1)
            let fields = try XCTUnwrap(events.first)
            XCTAssertEqual(fields["batch_count"] as? Int, 2)
            XCTAssertEqual(fields["delivery_delay_ms"] as? Double, 3_000)
            XCTAssertEqual(fields["is_background"] as? Bool, true)
            XCTAssertEqual(fields["ack_count"] as? Int, 1)
            XCTAssertNil(fields["background_duration_s"])
        }
    }

    @MainActor
    func testDeliveryIsForwardedOnceAndOnlyVisibleDuringTheCallback() async throws {
        let keepAlive = BackgroundKeepAlive()
        let monitor = LiveCoreLocationMonitor()
        let manager = CLLocationManager()
        let batch = [fix(accessory: true, age: 1), fix(accessory: true)]
        keepAlive.prepareForSession()
        defer { keepAlive.stop() }
        monitor.setExternalFeedActive(true)
        var deliveries: [LocationDelivery] = []
        var forwardedAt: TimeInterval?
        keepAlive.onLocationUpdate = { [weak keepAlive] loc in
            let delivery = keepAlive?.lastDelivery
            forwardedAt = delivery?.receivedAt
            monitor.ingestExternalLocation(loc, publishToUI: false, delivery: delivery)
        }
        monitor.onTelemetryUpdate = { [weak monitor] _ in
            if let delivery = monitor?.lastDelivery { deliveries.append(delivery) }
        }

        let before = LocationDiagnosticClock.now
        keepAlive.locationManager(manager, didUpdateLocations: [])
        keepAlive.locationManager(manager, didUpdateLocations: batch)
        XCTAssertEqual(deliveries.count, 1)
        let external = try XCTUnwrap(deliveries.first)
        XCTAssertEqual(external.receivedAt, forwardedAt)
        XCTAssertGreaterThanOrEqual(external.receivedAt, before)
        XCTAssertLessThanOrEqual(external.receivedAt, LocationDiagnosticClock.now)
        XCTAssertEqual(external.batchCount, batch.count)
        XCTAssertNil(keepAlive.lastDelivery)
        XCTAssertNil(monitor.lastDelivery)

        monitor.setExternalFeedActive(false)
        monitor.locationManager(manager, didUpdateLocations: [fix()])
        XCTAssertEqual(deliveries.count, 2)
        XCTAssertEqual(deliveries.last?.batchCount, 1)
        XCTAssertNil(monitor.lastDelivery)
    }

    @MainActor
    func testDefaultDeliveryRunsInlineOnMainAndHandsOffFromABackgroundQueue() async {
        let context = LocationDeliveryContext()
        var ranInline = false
        context.runOnMainActor { ranInline = true }
        XCTAssertTrue(ranInline)

        let delivered = XCTestExpectation(description: "Background callback reached the main actor")
        DispatchQueue.global(qos: .userInitiated).async {
            XCTAssertFalse(Thread.isMainThread)
            context.runOnMainActor {
                XCTAssertTrue(Thread.isMainThread)
                delivered.fulfill()
            }
        }
        let result = await XCTWaiter.fulfillment(of: [delivered], timeout: 2)
        XCTAssertEqual(result, .completed)
    }

    @MainActor
    func testQueuedUpdatesCannotCrossSessionOrFeedChanges() async {
        func drainMainQueue() async {
            let drained = XCTestExpectation(description: "Queued location callbacks drained")
            DispatchQueue.main.async { drained.fulfill() }
            let result = await XCTWaiter.fulfillment(of: [drained], timeout: 2)
            XCTAssertEqual(result, .completed)
        }

        let context = LocationDeliveryContext(deliverInlineOnMain: false)
        let keepAlive = BackgroundKeepAlive(deliveryContext: context)
        let monitor = LiveCoreLocationMonitor(deliveryContext: context)
        let manager = CLLocationManager()
        let batch = [fix(accessory: false), fix(accessory: true)]
        keepAlive.prepareForSession()
        defer { keepAlive.stop() }
        var forwarded: [CLLocation] = []
        var updates: [LiveLocationTelemetry] = []
        keepAlive.onLocationUpdate = { forwarded.append($0) }
        monitor.onTelemetryUpdate = { updates.append($0) }
        keepAlive.onDiagnostic = { name, _ in
            if name.hasPrefix("location_batch") || name == "location_error" { XCTFail("Late callback: \(name)") }
        }
        monitor.onDiagnostic = keepAlive.onDiagnostic

        // Capture the old receipts now. Do not yield the main actor until both windows change.
        let error = NSError(domain: kCLErrorDomain, code: 0)
        keepAlive.locationManager(manager, didUpdateLocations: batch)
        monitor.locationManager(manager, didUpdateLocations: batch)
        keepAlive.locationManager(manager, didFailWithError: error)
        monitor.locationManager(manager, didFailWithError: error)

        keepAlive.stop()
        keepAlive.prepareForSession()
        monitor.setExternalFeedActive(true)
        monitor.setExternalFeedActive(false)
        await drainMainQueue()
        XCTAssertTrue(forwarded.isEmpty)
        XCTAssertTrue(updates.isEmpty)
        XCTAssertNil(monitor.latestRaw)

        // The same queue must still deliver a fresh fix from each new window.
        let current = fix(accessory: false)
        keepAlive.locationManager(manager, didUpdateLocations: [current])
        monitor.locationManager(manager, didUpdateLocations: [current])
        await drainMainQueue()
        XCTAssertEqual(forwarded.count, 1)
        XCTAssertTrue(forwarded.first === current)
        XCTAssertEqual(updates.count, 1)
        XCTAssertEqual(updates.first?.isProducedByAccessory, false)
        XCTAssertEqual(monitor.latestRaw?.timestamp, current.timestamp)
    }

    @MainActor
    func testStandaloneBatchDistinguishesSourceFlagsFromFreshDeviceFixes() async throws {
        let monitor = LiveCoreLocationMonitor()
        let manager = CLLocationManager()
        var events: [[String: Any]] = []
        monitor.onDiagnostic = { name, details in
            XCTAssertEqual(name, "location_batch_source_changed")
            events.append(details)
        }
        monitor.locationManager(manager, didUpdateLocations: [fix(accessory: false)])
        monitor.locationManager(manager, didUpdateLocations: [fix(accessory: true), fix(), fix(accessory: true)])
        XCTAssertTrue(events.isEmpty)

        var updates: [LiveLocationTelemetry] = []
        monitor.onTelemetryUpdate = { updates.append($0) }
        let last = fix(accessory: true)
        monitor.locationManager(manager, didUpdateLocations: [
            fix(accessory: false, age: 20), fix(horizontalAccuracy: -1, accessory: false, age: 2),
            fix(accessory: false, simulated: true, age: 1), fix(accessory: false, age: -30), fix(), last
        ])

        XCTAssertEqual(events.count, 1)
        let fields = try XCTUnwrap(events.first)
        XCTAssertEqual(fields["source"] as? String, "standalone")
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(fields["delivery_delay_ms"] as? Double), 0)
        XCTAssertEqual(fields["source_changes"] as? Int, 1)
        XCTAssertEqual(fields["first_known_accessory"] as? Bool, false)
        XCTAssertEqual(fields["last_known_accessory"] as? Bool, true)
        XCTAssertEqual(fields["non_accessory_count"] as? Int, 4)
        XCTAssertEqual(fields["fresh_device_count"] as? Int, 0)
        XCTAssertEqual(updates.count, 1)
        XCTAssertEqual(updates.first?.timestamp, last.timestamp)
        XCTAssertEqual(updates.first?.isProducedByAccessory, true)
        XCTAssertEqual(updates.first?.isSimulatedBySoftware, false)
        XCTAssertEqual(monitor.latestRaw, updates.first)
        XCTAssertEqual(monitor.latest, updates.first)
    }

    @MainActor
    func testFreshDeviceFixBeforeUnknownSourceIsReportedWithoutClaimingASwitch() async throws {
        let monitor = LiveCoreLocationMonitor()
        var events: [[String: Any]] = []
        var updates: [LiveLocationTelemetry] = []
        monitor.onDiagnostic = { name, fields in
            XCTAssertEqual(name, "location_batch_device_observed")
            events.append(fields)
        }
        monitor.onTelemetryUpdate = { updates.append($0) }
        let last = fix()
        monitor.locationManager(CLLocationManager(), didUpdateLocations: [fix(accessory: false, age: 1), last])

        XCTAssertEqual(events.count, 1)
        let fields = try XCTUnwrap(events.first)
        XCTAssertEqual(fields["source"] as? String, "standalone")
        XCTAssertEqual(fields["batch_count"] as? Int, 2)
        XCTAssertEqual(fields["source_changes"] as? Int, 0)
        XCTAssertEqual(fields["first_known_accessory"] as? Bool, false)
        XCTAssertEqual(fields["last_known_accessory"] as? Bool, false)
        XCTAssertEqual(fields["non_accessory_count"] as? Int, 1)
        XCTAssertEqual(fields["fresh_device_count"] as? Int, 1)
        XCTAssertEqual(updates.count, 1)
        XCTAssertEqual(updates.first?.timestamp, last.timestamp)
        XCTAssertNil(updates.first?.isProducedByAccessory)
        XCTAssertEqual(monitor.latestRaw, updates.first)
        XCTAssertEqual(monitor.latest, updates.first)
    }

    func testBatchesWithoutHiddenFreshDeviceOrKnownSwitchStayQuiet() {
        for batch in [
            [fix(), fix()],
            [fix(accessory: true), fix()],
            [fix(accessory: false, age: 1), fix(), fix(accessory: false)],
            [
                fix(accessory: false, age: 20), fix(accessory: false, age: -30),
                fix(horizontalAccuracy: -1, accessory: false), fix(accessory: false, simulated: true), fix()
            ]
        ] {
            let delivery = LocationDelivery(receivedAt: 12, batchCount: batch.count)
            LocationDiagnosticSource.keepalive.reportBatch(batch, delivery: delivery) { name, _ in
                XCTFail("Unexpected batch event: \(name)")
            }
        }
    }

    @MainActor
    func testCompletionSubscriberSeesTheNewFixOnFirstAndSubsequentUpdates() async {
        let monitor = LiveCoreLocationMonitor()
        let manager = CLLocationManager()
        let first = CLLocation(latitude: 37, longitude: -122)
        let second = CLLocation(latitude: 38, longitude: -121)

        // Mirror the map's synchronous fallback read without requesting device permission.
        var latitudesAtCompletion: [Double?] = []
        let observation = monitor.$isRequestingOneShot.dropFirst().sink { requesting in
            guard !requesting else { return }
            latitudesAtCompletion.append(monitor.latest?.latitude)
        }
        defer { observation.cancel() }

        monitor.locationManager(manager, didUpdateLocations: [first])
        monitor.locationManager(manager, didUpdateLocations: [first, second])
        XCTAssertEqual(latitudesAtCompletion, [37, 38])
        XCTAssertEqual(monitor.latestRaw, monitor.latest)
    }

    @MainActor
    func testFailureAndLateStandaloneCallbacksPreserveTheExternalFix() async {
        let monitor = LiveCoreLocationMonitor()
        let manager = CLLocationManager()
        monitor.setExternalFeedActive(true)
        monitor.onDiagnostic = { _, _ in
            XCTFail("The external feed owns diagnostics after handoff")
        }
        monitor.ingestExternalLocation(CLLocation(latitude: 37, longitude: -122), publishToUI: true)
        let externalFix = monitor.latest
        let observation = monitor.$isRequestingOneShot.dropFirst().sink { _ in
            XCTFail("The standalone manager reported a completion after the external feed took over")
        }
        defer { observation.cancel() }

        monitor.locationManager(manager, didFailWithError: NSError(domain: "LiveCoreLocationMonitorTests", code: 1))
        monitor.locationManager(manager, didUpdateLocations: [fix(accessory: false), fix(accessory: true)])

        XCTAssertEqual(monitor.latest, externalFix)
        XCTAssertEqual(monitor.latestRaw, externalFix)
        XCTAssertFalse(monitor.isRequestingOneShot)
    }

    func testOnlyNonAccessoryReadingsWithoutExplicitSimulationCanRepresentDeviceLocation() {
        func reading(accessory: Bool?, simulated: Bool?) -> LiveLocationTelemetry {
            LiveLocationTelemetry(
                latitude: 1, longitude: 2, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                speed: 0, isSimulatedBySoftware: simulated, isProducedByAccessory: accessory, timestamp: Date()
            )
        }
        XCTAssertFalse(reading(accessory: false, simulated: true).hasDeviceSource)
        XCTAssertFalse(reading(accessory: true, simulated: false).hasDeviceSource)
        XCTAssertFalse(reading(accessory: nil, simulated: false).hasDeviceSource)
        XCTAssertTrue(reading(accessory: false, simulated: false).hasDeviceSource)
        XCTAssertTrue(reading(accessory: false, simulated: nil).hasDeviceSource)
    }

    func testDeviceFixValidationForMapCacheAndShorterObservationWindows() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        func reading(
            age: TimeInterval = 0, accessory: Bool? = false, simulated: Bool = false,
            latitude: Double = 37, longitude: Double = -122, accuracy: Double = 5
        ) -> LiveLocationTelemetry {
            LiveLocationTelemetry(
                latitude: latitude, longitude: longitude, altitude: 0, horizontalAccuracy: accuracy,
                verticalAccuracy: -1, speed: -1, isSimulatedBySoftware: simulated,
                isProducedByAccessory: accessory, timestamp: now.addingTimeInterval(-age)
            )
        }
        for invalid in [
            reading(accessory: nil), reading(accessory: true), reading(simulated: true),
            reading(latitude: 91), reading(longitude: -181), reading(latitude: .nan),
            reading(accuracy: -1), reading(accuracy: .nan), reading(accuracy: .infinity),
            reading(age: -1), reading(age: 300)
        ] {
            XCTAssertFalse(invalid.isUsableDeviceFix(at: now, maximumAge: 300))
        }
        XCTAssertTrue(reading(accuracy: 0).isUsableDeviceFix(at: now, maximumAge: 300))
        XCTAssertTrue(reading(age: 299).isUsableDeviceFix(at: now, maximumAge: 300))
        XCTAssertTrue(reading(age: 14).isUsableDeviceFix(at: now, maximumAge: 15))
        XCTAssertFalse(reading(age: 15).isUsableDeviceFix(at: now, maximumAge: 15))
        XCTAssertFalse(reading(age: 10).isUsableDeviceFix(at: now, maximumAge: LocationFixAssessment.maximumAge))
    }

    func testLocationErrorsAreThrottledBySanitizedDomainAndCodeForThirtySeconds() {
        var diagnostics = LocationErrorDiagnostics(source: .standalone)
        let failure = LocationErrorDiagnostics.Failure(NSError(domain: kCLErrorDomain, code: 0))
        let otherCode = LocationErrorDiagnostics.Failure(NSError(domain: kCLErrorDomain, code: 2))
        let otherDomain = LocationErrorDiagnostics.Failure(NSError(domain: NSURLErrorDomain, code: 0))

        XCTAssertNotNil(diagnostics.details(for: failure, now: 0))
        XCTAssertNotNil(diagnostics.details(for: otherCode, now: 1))
        XCTAssertNotNil(diagnostics.details(for: otherDomain, now: 2))
        XCTAssertNil(diagnostics.details(for: failure, now: 29.99))
        XCTAssertNotNil(diagnostics.details(for: failure, now: 30))
        XCTAssertNil(diagnostics.details(for: otherCode, now: 30))
    }

    @MainActor
    func testStandaloneErrorsRedactPrivateFieldsAndResumeAfterAValidFix() async throws {
        let monitor = LiveCoreLocationMonitor()
        let manager = CLLocationManager()
        var events: [[String: Any]] = []
        monitor.onDiagnostic = { name, details in
            XCTAssertEqual(name, "location_error")
            events.append(details)
        }
        let error = NSError(
            domain: "private.example/37,-122", code: -10,
            userInfo: [NSLocalizedDescriptionKey: "private description", "coordinates": [37, -122]]
        )

        monitor.locationManager(manager, didFailWithError: error)
        monitor.locationManager(manager, didUpdateLocations: [fix(horizontalAccuracy: -1)])
        monitor.locationManager(manager, didFailWithError: NSError(domain: "another.private.domain", code: -10))
        XCTAssertEqual(events.count, 1)
        let details = try XCTUnwrap(events.first)
        XCTAssertEqual(Set(details.keys), ["source", "domain", "code"])
        XCTAssertEqual(details["source"] as? String, "standalone")
        XCTAssertEqual(details["domain"] as? String, "other")
        XCTAssertEqual(details["code"] as? Int, -10)

        monitor.locationManager(manager, didUpdateLocations: [fix(horizontalAccuracy: 5)])
        monitor.locationManager(manager, didFailWithError: error)
        XCTAssertEqual(events.count, 2)
        XCTAssertFalse(monitor.isRequestingOneShot)
        XCTAssertEqual(monitor.latest?.latitude, 37)
    }

    @MainActor
    func testKeepAliveReportsErrorsOnlyWhileActiveAndResetsAfterRecovery() async throws {
        let keepAlive = BackgroundKeepAlive()
        let manager = CLLocationManager()
        let error = NSError(domain: kCLErrorDomain, code: 0, userInfo: ["private": "redacted"])
        var events: [[String: Any]] = []
        keepAlive.onDiagnostic = { name, details in
            if name == "location_error" { events.append(details) }
        }
        keepAlive.locationManager(manager, didFailWithError: error)
        XCTAssertTrue(events.isEmpty)

        // Prepare the session without activating a GPS subscription or asking for permission.
        keepAlive.prepareForSession()
        defer { keepAlive.stop() }
        keepAlive.locationManager(manager, didFailWithError: error)
        keepAlive.locationManager(manager, didFailWithError: error)
        XCTAssertEqual(events.count, 1)
        let details = try XCTUnwrap(events.first)
        XCTAssertEqual(Set(details.keys), ["source", "domain", "code"])
        XCTAssertEqual(details["source"] as? String, "keepalive")
        XCTAssertEqual(details["domain"] as? String, kCLErrorDomain)
        XCTAssertEqual(details["code"] as? Int, 0)

        keepAlive.locationManager(manager, didUpdateLocations: [fix(horizontalAccuracy: 5)])
        keepAlive.locationManager(manager, didFailWithError: error)
        XCTAssertEqual(events.count, 2)
        keepAlive.stop()
        keepAlive.locationManager(manager, didFailWithError: error)
        XCTAssertEqual(events.count, 2)
        keepAlive.prepareForSession()
        keepAlive.locationManager(manager, didFailWithError: error)
        XCTAssertEqual(events.count, 3)
    }
}

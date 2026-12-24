import Foundation
import GeoKit
import XCTest
@testable import iReloc

final class LocationAcknowledgementsTests: XCTestCase {
    func testReadinessSurvivesSilenceButRecoveryRequiresRecentCurrentTraffic() {
        let ledger = LocationAcknowledgements()
        let activity = LocationActivityDiagnostics()
        let id = ledger.setSubscribed(true)
        let generation = ledger.generationForPacket()
        func deadline(_ now: TimeInterval) -> TimeInterval? {
            ledger.status(for: id).trafficDeadline(lastSendAt: activity.lastSendAt, at: now, within: 20)
        }
        activity.record(.send, at: 1)
        ledger.acknowledge(generation, at: 1)
        XCTAssertNil(deadline(1))
        ledger.acknowledge(generation, at: 2)
        XCTAssertTrue(ledger.status(for: id).ready)
        XCTAssertEqual(deadline(2), 21)
        XCTAssertNil(deadline(21))
        ledger.acknowledge(generation, at: 300)
        XCTAssertEqual(ledger.status(for: id).readyAt, 2)
        XCTAssertNil(deadline(300))
        activity.record(.send, at: 301)
        XCTAssertNil(deadline(300))
        XCTAssertEqual(deadline(301), 320)
        XCTAssertNil(deadline(320))
        ledger.reset()
        ledger.acknowledge(generation, at: 302)
        XCTAssertNil(ledger.status(for: id).lastAckAt)
        XCTAssertNil(deadline(302))
    }

    func testReadyTimeFollowsTheSecondCurrentAcknowledgementOnly() {
        let acknowledgements = LocationAcknowledgements()
        let id = acknowledgements.setSubscribed(true)
        let generation = acknowledgements.generationForPacket()
        acknowledgements.acknowledge(generation, at: 1)
        XCTAssertNil(acknowledgements.status(for: id).readyAt)
        acknowledgements.acknowledge(generation, at: 2)
        acknowledgements.acknowledge(generation, at: 3)
        XCTAssertEqual(acknowledgements.status(for: id).readyAt, 2)
        XCTAssertNil(acknowledgements.status(for: UUID()).readyAt)
        acknowledgements.reset()
        acknowledgements.acknowledge(generation, at: 4)
        XCTAssertNil(acknowledgements.status(for: id).readyAt)
    }

    func testPendingGenerationCannotBorrowAcksFromAnotherTargetOrSubscription() throws {
        let acknowledgements = LocationAcknowledgements()
        let id = acknowledgements.setSubscribed(true)
        let original = acknowledgements.generationForPacket()
        acknowledgements.acknowledge(original, at: 1)
        let pending = try XCTUnwrap(acknowledgements.status(for: id).generation)
        acknowledgements.reset()
        acknowledgements.acknowledge(original, at: 2)
        let next = acknowledgements.generationForPacket()
        acknowledgements.acknowledge(next, at: 3)
        acknowledgements.acknowledge(next, at: 4)
        acknowledgements.setSubscribed(false)
        let newID = acknowledgements.setSubscribed(true)
        let restarted = acknowledgements.generationForPacket()
        acknowledgements.acknowledge(restarted, at: 5)
        acknowledgements.acknowledge(restarted, at: 6)

        XCTAssertNil(pending.readyAt)
        XCTAssertEqual(next.readyAt, 4)
        XCTAssertNil(acknowledgements.status(for: id).generation)
        XCTAssertEqual(acknowledgements.status(for: newID).readyAt, 6)
    }

    func testMinimumUpdateIntervalFollowsOnlyRequestedSentences() {
        let acknowledgements = LocationAcknowledgements()
        var snapshot = SessionSnapshot()
        let intervals: [UInt16: TimeInterval] = [1: 10, 2: 4, 3: 0.2]
        snapshot.updateSubscription([1], acknowledgements: acknowledgements, minimumIntervals: intervals)
        XCTAssertEqual(snapshot.minimumUpdateInterval, 10)
        let id = snapshot.locationSubscriptionID
        snapshot.updateSubscription([1, 2], acknowledgements: acknowledgements, minimumIntervals: intervals)
        XCTAssertEqual(snapshot.minimumUpdateInterval, 4)
        snapshot.updateSubscription([1, 2], acknowledgements: acknowledgements, minimumIntervals: [1: 10])
        XCTAssertEqual(snapshot.minimumUpdateInterval, 0.25)
        XCTAssertEqual(snapshot.locationSubscriptionID, id)

        // The parser delivers an empty set when no requested sentence is supported.
        let change = snapshot.updateSubscription([], acknowledgements: acknowledgements, minimumIntervals: intervals)
        XCTAssertEqual(change, .withdrawn)
        XCTAssertEqual(snapshot.minimumUpdateInterval, 0)
    }

    func testTargetChangeExcludesThrottledCountsAndAnInFlightReply() {
        let acknowledgements = LocationAcknowledgements()
        var snapshot = SessionSnapshot()
        snapshot.updateSubscription([1], acknowledgements: acknowledgements)
        let original = acknowledgements.generationForPacket()
        // The UI still shows 15 after 29 packets, and packet 30 is awaiting its ACK.
        for _ in 1...29 { acknowledgements.acknowledge(original) }
        snapshot.packetsAcknowledged = 15
        XCTAssertEqual(acknowledgements.total, 29)
        XCTAssertTrue(acknowledgements.hasAcknowledgements(for: snapshot.locationSubscriptionID))

        acknowledgements.reset()
        snapshot.packetsAcknowledged = acknowledgements.acknowledge(original)
        XCTAssertEqual(snapshot.packetsAcknowledged, 30)
        XCTAssertEqual(acknowledgements.total, 30)
        let next = acknowledgements.generationForPacket()
        acknowledgements.acknowledge(next)
        let pending = acknowledgements.status(for: snapshot.locationSubscriptionID)
        acknowledgements.acknowledge(next)
        let ready = acknowledgements.status(for: snapshot.locationSubscriptionID)
        XCTAssertEqual(pending.total, 31)
        XCTAssertFalse(pending.ready)
        XCTAssertEqual(ready.total, 32)
        XCTAssertTrue(ready.ready)
        XCTAssertFalse(acknowledgements.status(for: nil).ready)
    }

    func testAuthorizationRecoveryWorksOnEitherSideOfASubscriptionCallback() {
        for recoveryFirst in [true, false] {
            let acknowledgements = LocationAcknowledgements()
            var snapshot = SessionSnapshot()
            if recoveryFirst { acknowledgements.reset() }
            snapshot.updateSubscription([1], acknowledgements: acknowledgements)
            let queuedSnapshot = snapshot
            if !recoveryFirst {
                let old = acknowledgements.generationForPacket()
                acknowledgements.acknowledge(old)
                acknowledgements.reset()
                acknowledgements.acknowledge(old)
            }
            let current = acknowledgements.generationForPacket()
            acknowledgements.acknowledge(current)
            XCTAssertFalse(acknowledgements.hasAcknowledgements(for: queuedSnapshot.locationSubscriptionID))
            acknowledgements.acknowledge(current)
            XCTAssertTrue(acknowledgements.hasAcknowledgements(for: queuedSnapshot.locationSubscriptionID))
        }
    }

    func testEmptyRequestOnlyWithdrawsAnExistingSubscriptionOnce() {
        let acknowledgements = LocationAcknowledgements()
        var snapshot = SessionSnapshot()
        XCTAssertEqual(snapshot.updateSubscription([], acknowledgements: acknowledgements), .inactive)
        XCTAssertEqual(snapshot.updateSubscription([1], acknowledgements: acknowledgements), .requested)
        let oldID = snapshot.locationSubscriptionID
        let original = acknowledgements.generationForPacket()
        acknowledgements.acknowledge(original)
        XCTAssertEqual(snapshot.updateSubscription([2, 1], acknowledgements: acknowledgements), .requested)
        XCTAssertEqual(snapshot.activeSentences, [1, 2])
        acknowledgements.acknowledge(acknowledgements.generationForPacket())
        XCTAssertTrue(acknowledgements.hasAcknowledgements(for: oldID))

        XCTAssertEqual(snapshot.updateSubscription([], acknowledgements: acknowledgements), .withdrawn)
        XCTAssertTrue(snapshot.activeSentences.isEmpty)
        XCTAssertNil(snapshot.locationSubscriptionID)
        XCTAssertFalse(acknowledgements.hasAcknowledgements(for: oldID))
        XCTAssertEqual(snapshot.updateSubscription([], acknowledgements: acknowledgements), .inactive)
        XCTAssertEqual(snapshot.updateSubscription([1], acknowledgements: acknowledgements), .requested)
        XCTAssertNotEqual(snapshot.locationSubscriptionID, oldID)
        XCTAssertFalse(acknowledgements.hasAcknowledgements(for: snapshot.locationSubscriptionID))
    }

    func testReconnectRejectsStaleSnapshotsEvenAfterTwoNewAcknowledgements() {
        let acknowledgements = LocationAcknowledgements()
        var snapshot = SessionSnapshot()
        snapshot.updateSubscription([1], acknowledgements: acknowledgements)
        let queued = snapshot
        let old = acknowledgements.generationForPacket()
        acknowledgements.setSubscribed(false)
        snapshot.updateSubscription([1], acknowledgements: acknowledgements)
        acknowledgements.acknowledge(old)
        let current = acknowledgements.generationForPacket()
        acknowledgements.acknowledge(current)
        XCTAssertFalse(acknowledgements.hasAcknowledgements(for: snapshot.locationSubscriptionID))
        acknowledgements.acknowledge(current)
        XCTAssertTrue(acknowledgements.hasAcknowledgements(for: snapshot.locationSubscriptionID))
        XCTAssertFalse(acknowledgements.hasAcknowledgements(for: queued.locationSubscriptionID))
    }

    func testTotalSurvivesSubscriptionChangesAndReconnectUntilNextRun() {
        let acknowledgements = LocationAcknowledgements()
        acknowledgements.beginRun()
        for expected in 1...3 {
            acknowledgements.setSubscribed(true)
            XCTAssertEqual(acknowledgements.acknowledge(acknowledgements.generationForPacket()), expected)
            acknowledgements.setSubscribed(false)
            XCTAssertEqual(acknowledgements.total, expected)
        }
        acknowledgements.beginRun()
        XCTAssertEqual(acknowledgements.total, 0)
    }

    func testTransportCleanupReachesLogAfterSessionIsReleased() throws {
        let closed = expectation(description: "closed")
        let failed = expectation(description: "cleanup error")
        var session: AccessoryLocationSession? = AccessoryLocationSession(
            initialLocation: TargetLocation(latitude: 0, longitude: 0),
            onEvent: { event in
                let exported = ProtocolLogExport.text(for: event)
                switch event.name {
                case "virtual_accessory_closed":
                    XCTAssertTrue(exported.contains("endpoint_removed"))
                    closed.fulfill()
                case "virtual_accessory_cleanup_error":
                    XCTAssertTrue(event.isError)
                    XCTAssertFalse(exported.contains("PRIVATE"))
                    failed.fulfill()
                default:
                    XCTFail("Unexpected event \(event.name)")
                }
            },
            onSnapshot: { _ in }
        )
        weak let releasedSession = session
        let handler = try XCTUnwrap(session?.transportEventHandler)
        session = nil
        XCTAssertNil(releasedSession)
        handler("virtual_accessory_closed", ["endpoint_removed": true])
        handler("virtual_accessory_cleanup_error", ["detail": "PRIVATE"])
        wait(for: [closed, failed], timeout: 1)
    }

    func testSuccessfulCompletionClearsATransientErrorAndRetainsTheFinalCount() {
        var snapshot = SessionSnapshot()
        snapshot.lastError = "Temporary connection failure"
        snapshot.packetsAcknowledged = 15
        snapshot.completeSuccessfully(packetCount: 42)
        XCTAssertNil(snapshot.lastError)
        XCTAssertEqual(snapshot.packetsAcknowledged, 42)
    }
}

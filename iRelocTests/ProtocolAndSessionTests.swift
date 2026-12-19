import Darwin
import Foundation
import GeoKit
import XCTest
@testable import iReloc

final class ProtocolAndSessionTests: XCTestCase {

    private func readPacketFromSocket(_ socket: RLStreamSocket, timeout: TimeInterval = 2.0) throws -> RLIAP2Packet? {
        var timedOut: ObjCBool = false
        let header: Data
        do {
            header = try socket.readExactLength(9, timeout: timeout, timedOut: &timedOut)
        } catch {
            if timedOut.boolValue { return nil }
            throw error
        }
        var err: NSError?
        let total = RLIAP2Packet.validateHeaderData(header, error: &err)
        if total == 0 { throw err ?? IAP2LinkError.protocolError("Bad header") }
        if total == 9 { return try RLIAP2Packet.decode(from: header) }
        let rest = try socket.readExactLength(UInt(total - 9), timeout: timeout, timedOut: &timedOut)
        var full = Data(capacity: Int(total))
        full.append(header)
        full.append(rest)
        return try RLIAP2Packet.decode(from: full)
    }

    func testIAP2LinkHandshakeMessageExchangeAndResetHandling() throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)

        let clientSocket = RLStreamSocket(fileDescriptor: fds[0])
        let peerSocket = RLStreamSocket(fileDescriptor: fds[1])
        let link = IAP2Link(socket: clientSocket)
        defer {
            link.close()
            peerSocket.close()
        }

        let peerDone = expectation(description: "peer iAP2 exchange finishes")
        var peerError: Error?
        var peerReceivedMsg: RLIAP2Message?

        DispatchQueue.global(qos: .userInitiated).async {
            defer { peerDone.fulfill() }
            do {
                guard let syn = try self.readPacketFromSocket(peerSocket),
                      (syn.flags & RLIAP2LinkFlags.SYN.rawValue) != 0 else {
                    XCTFail("Expected SYN packet")
                    return
                }
                var peerSeq: UInt8 = 10
                let synAck = RLIAP2Packet(
                    flags: RLIAP2LinkFlags.SYN.rawValue | RLIAP2LinkFlags.ACK.rawValue,
                    sequence: peerSeq,
                    acknowledgement: syn.sequence,
                    session: 0,
                    payload: syn.payload
                )
                try peerSocket.write(synAck.encode(), timeout: 2.0)

                // Read empty ACK finishing handshake
                _ = try self.readPacketFromSocket(peerSocket)

                // Read outgoing control message from initiator
                guard let dataPkt = try self.readPacketFromSocket(peerSocket) else {
                    XCTFail("Expected data packet")
                    return
                }
                let buffer = RLIAP2MessageBuffer()
                let msgs = try buffer.feed(dataPkt.payload)
                peerReceivedMsg = msgs.first

                // ACK initiator's data packet and send reply message
                peerSeq = peerSeq &+ 1
                let reply = RLIAP2Message(identifier: 0xAA02, body: Data([0xCA, 0xFE]))
                let replyPkt = RLIAP2Packet(
                    flags: RLIAP2LinkFlags.ACK.rawValue,
                    sequence: peerSeq,
                    acknowledgement: dataPkt.sequence,
                    session: 1,
                    payload: reply.encode()
                )
                try peerSocket.write(replyPkt.encode(), timeout: 2.0)

                // Read ACK for reply, then send RST
                _ = try self.readPacketFromSocket(peerSocket)
                let rstPkt = RLIAP2Packet(
                    flags: RLIAP2LinkFlags.RST.rawValue,
                    sequence: peerSeq,
                    acknowledgement: dataPkt.sequence,
                    session: 0,
                    payload: nil
                )
                try peerSocket.write(rstPkt.encode(), timeout: 2.0)
            } catch {
                peerError = error
            }
        }

        try link.handshake()

        let request = RLIAP2Message(identifier: 0xFFFA, body: Data([0x01, 0x02]))
        try link.send(request)

        let incoming = try link.receive(timeout: 2.0)
        XCTAssertEqual(incoming?.identifier, 0xAA02)
        XCTAssertEqual(incoming?.body, Data([0xCA, 0xFE]))

        XCTAssertThrowsError(try link.receive(timeout: 2.0)) { err in
            guard case IAP2LinkError.linkReset = err else {
                XCTFail("Expected IAP2LinkError.linkReset, got \(err)")
                return
            }
        }

        wait(for: [peerDone], timeout: 5.0)
        XCTAssertNil(peerError)
        XCTAssertEqual(peerReceivedMsg?.identifier, 0xFFFA)
        XCTAssertEqual(peerReceivedMsg?.body, Data([0x01, 0x02]))
    }

    func testNMEASmoothStationaryJitterIsBoundedAndResetsCleanly() {
        var synth = NMEATelemetrySynthesizer()
        let base = TargetLocation(
            latitude: 51.3721,
            longitude: -0.0728,
            altitude: 40.0,
            speedKnots: 0.0,
            courseDegrees: 90.0
        )

        var prevPoint = RoutePoint(latitude: base.latitude, longitude: base.longitude)
        let basePoint = RoutePoint(latitude: base.latitude, longitude: base.longitude)

        for _ in 0..<50 {
            let frame = synth.synthesize(
                for: base,
                confirmed: true,
                microJitterEnabled: true,
                highAuthority: false,
                applySmoothStationaryJitter: true
            )
            let cur = RoutePoint(latitude: frame.location.latitude, longitude: frame.location.longitude)
            let distFromBase = RouteGeometry.distanceMeters(from: basePoint, to: cur)
            let stepDelta = RouteGeometry.distanceMeters(from: prevPoint, to: cur)
            XCTAssertLessThanOrEqual(distFromBase, 0.35)
            XCTAssertLessThanOrEqual(stepDelta, 0.25)
            prevPoint = cur
        }

        synth.resetStationaryDrift()
        // With jitter disabled, returned location matches base exactly after reset
        let resetFrame = synth.synthesize(
            for: base,
            confirmed: true,
            microJitterEnabled: false,
            highAuthority: false,
            applySmoothStationaryJitter: true
        )
        XCTAssertEqual(resetFrame.location.latitude, base.latitude, accuracy: 1e-12)
        XCTAssertEqual(resetFrame.location.longitude, base.longitude, accuracy: 1e-12)
    }

    func testRouteGeometryRDPSimplifiesCollinearPointsAndHandlesNonFiniteInputs() {
        let track = [
            RoutePoint(latitude: 37.3300, longitude: -122.0100),
            RoutePoint(latitude: 37.3305, longitude: -122.0100), // collinear
            RoutePoint(latitude: 37.3310, longitude: -122.0100), // sharp corner (~111m N)
            RoutePoint(latitude: 37.3310, longitude: -122.00925), // collinear east
            RoutePoint(latitude: 37.3310, longitude: -122.0085), // end (~133m E)
        ]
        let simplified = RouteGeometry.rdp(track, epsilonMeters: 2.0)
        XCTAssertEqual(simplified.count, 3)
        XCTAssertEqual(simplified[0].latitude, track[0].latitude, accuracy: 1e-7)
        XCTAssertEqual(simplified[1].latitude, track[2].latitude, accuracy: 1e-7)
        XCTAssertEqual(simplified[2].longitude, track[4].longitude, accuracy: 1e-7)

        XCTAssertEqual(RouteGeometry.formatDistance(.nan), "0 m")
        XCTAssertEqual(RouteGeometry.formatDistance(.infinity), "0 m")
        XCTAssertEqual(RouteGeometry.formatETA(seconds: .nan), "--")
        XCTAssertEqual(RouteGeometry.formatETA(seconds: -5), "--")

        let hugeETA = RouteGeometry.formatETA(seconds: 1e20)
        XCTAssertFalse(hugeETA.isEmpty)
        XCTAssertNotEqual(hugeETA, "--")
    }

    func testDeadlineDuringBackoffOnlyFailsASessionThatNeverDelivered() {
        var working = SessionSnapshot()
        working.packetsAcknowledged = 12
        working.lastError = "accessoryd restarted"
        working.completeAtDeadline()
        XCTAssertNil(working.lastError)
        XCTAssertEqual(working.packetsAcknowledged, 12)

        var unreachable = SessionSnapshot()
        unreachable.lastError = "unavailable"
        unreachable.completeAtDeadline()
        XCTAssertEqual(unreachable.lastError, "unavailable")
    }
}

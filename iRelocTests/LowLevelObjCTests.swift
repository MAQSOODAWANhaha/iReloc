import Darwin
import Foundation
import XCTest
@testable import iReloc

final class LowLevelObjCTests: XCTestCase {

    // MARK: - RLIAP2Packet

    func testIAP2PacketEncodeDecodeAndChecksumValidation() throws {
        let payload = Data([0x40, 0x40, 0x00, 0x06, 0xAA, 0x00])
        let packet = RLIAP2Packet(
            flags: RLIAP2LinkFlags.ACK.rawValue,
            sequence: 0x2A,
            acknowledgement: 0x19,
            session: 1,
            payload: payload
        )
        let encoded = packet.encode()
        XCTAssertEqual(encoded.count, 9 + payload.count + 1)
        XCTAssertEqual(encoded[0], 0xFF)
        XCTAssertEqual(encoded[1], 0x5A)

        var headerErr: NSError?
        let expectedLen = RLIAP2Packet.validateHeaderData(encoded.prefix(9), error: &headerErr)
        XCTAssertNil(headerErr)
        XCTAssertEqual(Int(expectedLen), encoded.count)

        let decoded = try RLIAP2Packet.decode(from: encoded)
        XCTAssertEqual(decoded.flags, RLIAP2LinkFlags.ACK.rawValue)
        XCTAssertEqual(decoded.sequence, 0x2A)
        XCTAssertEqual(decoded.acknowledgement, 0x19)
        XCTAssertEqual(decoded.session, 1)
        XCTAssertEqual(decoded.payload, payload)

        // Corrupting payload checksum must fail decode
        var corrupted = encoded
        corrupted[corrupted.count - 1] ^= 0x01
        XCTAssertThrowsError(try RLIAP2Packet.decode(from: corrupted))

        // Corrupting header checksum must fail header validation
        var badHeader = Data(encoded.prefix(9))
        badHeader[8] ^= 0xFF
        var badErr: NSError?
        XCTAssertEqual(RLIAP2Packet.validateHeaderData(badHeader, error: &badErr), 0)
        XCTAssertNotNil(badErr)
    }

    // MARK: - RLIAP2Parameter

    func testIAP2ParameterRoundTripAndTruncatedPayloadRejection() throws {
        let binParam = RLIAP2Parameter.encode(0x0003, data: Data([0x01, 0x02, 0x03]))
        let textParam = try RLIAP2Parameter.encodeText(0x0001, string: "iReloc Virtual GPS")
        let emptyParam = RLIAP2Parameter.encode(0x0009, data: nil)

        var combined = Data()
        combined.append(binParam)
        combined.append(textParam)
        combined.append(emptyParam)

        let parsed = try RLIAP2Parameter.parseParameters(from: combined)
        XCTAssertEqual(parsed.count, 3)
        XCTAssertEqual(parsed[0].identifier, 0x0003)
        XCTAssertEqual(parsed[0].data, Data([0x01, 0x02, 0x03]))
        XCTAssertEqual(parsed[1].identifier, 0x0001)
        XCTAssertEqual(parsed[1].data, Data("iReloc Virtual GPS\0".utf8))
        XCTAssertEqual(parsed[2].identifier, 0x0009)
        XCTAssertTrue(parsed[2].data.isEmpty)

        // Truncated parameter frame must be rejected
        let truncated = combined.prefix(combined.count - 1)
        XCTAssertThrowsError(try RLIAP2Parameter.parseParameters(from: truncated))

        // Parameter declaring length < 4 must be rejected
        let invalidLength = Data([0x00, 0x02, 0x00, 0x01])
        XCTAssertThrowsError(try RLIAP2Parameter.parseParameters(from: invalidLength))
    }

    // MARK: - RLIAP2Message & RLIAP2MessageBuffer

    func testIAP2MessageBufferReassemblesSplitAndCoalescedFrames() throws {
        let msg1 = RLIAP2Message(identifier: 0xAA00, body: Data([0x10, 0x20, 0x30]))
        let msg2 = RLIAP2Message(identifier: 0xFFFC, body: Data("NMEA".utf8))

        var stream = Data()
        stream.append(msg1.encode())
        stream.append(msg2.encode())

        let buffer = RLIAP2MessageBuffer()
        var out: [RLIAP2Message] = []
        // Feed 1 byte at a time to test boundary reassembly
        for byte in stream {
            let chunkMsgs = try buffer.feed(Data([byte]))
            out.append(contentsOf: chunkMsgs)
        }

        XCTAssertEqual(out.count, 2)
        XCTAssertEqual(out[0].identifier, 0xAA00)
        XCTAssertEqual(out[0].body, Data([0x10, 0x20, 0x30]))
        XCTAssertEqual(out[1].identifier, 0xFFFC)
        XCTAssertEqual(out[1].body, Data("NMEA".utf8))

        // Bad magic header must fail
        let badMagic = Data([0x00, 0x40, 0x00, 0x06, 0xAA, 0x00])
        XCTAssertThrowsError(try buffer.feed(badMagic))
    }

    // MARK: - RLStreamSocket

    func testStreamSocketRoundTripTimeoutAndCloseUnblock() throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let client = RLStreamSocket(fileDescriptor: fds[0])
        let peerFD = fds[1]
        defer {
            client.close()
            if peerFD >= 0 {
                Darwin.close(peerFD)
            }
        }

        let payload = Data("hello-iap2".utf8)
        try payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let written = Darwin.send(peerFD, base, payload.count, 0)
            XCTAssertEqual(written, payload.count)
        }

        var timedOut: ObjCBool = false
        let readBack = try client.readExactLength(UInt(payload.count), timeout: 1.0, timedOut: &timedOut)
        XCTAssertFalse(timedOut.boolValue)
        XCTAssertEqual(readBack, payload)

        // Read with no available data should time out cleanly
        timedOut = false
        XCTAssertThrowsError(try client.readExactLength(4, timeout: 0.08, timedOut: &timedOut))
        XCTAssertTrue(timedOut.boolValue)

        // Closing socket from another thread must unblock an in-flight read promptly
        let blockedFinished = expectation(description: "blocked read unblocked by close()")
        DispatchQueue.global(qos: .userInitiated).async {
            var to: ObjCBool = false
            _ = try? client.readExactLength(8, timeout: 10.0, timedOut: &to)
            blockedFinished.fulfill()
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.06) {
            client.close()
        }
        wait(for: [blockedFinished], timeout: 2.0)
        XCTAssertTrue(client.isClosed)
    }

    // MARK: - RLASN1DER

    func testASN1DERDecodesValidECDSASignatureAndRejectsMalformedIntegers() {
        // SEQUENCE { INTEGER r (32 bytes, high bit 0x7F), INTEGER s (32 bytes, prefixed 0x00 + 0x80...) }
        let rBytes = [UInt8](repeating: 0x11, count: 32)
        let sMag: [UInt8] = [0x80] + [UInt8](repeating: 0x22, count: 31)
        var validDER = Data([0x30, 34 + 35])
        validDER.append(contentsOf: [0x02, 32])
        validDER.append(contentsOf: rBytes)
        validDER.append(contentsOf: [0x02, 33, 0x00])
        validDER.append(contentsOf: sMag)

        var err: NSError?
        let rawRS = RLDERDecodeECDSASignatureToRawRS(validDER, &err)
        XCTAssertNil(err)
        XCTAssertEqual(rawRS?.count, 64)
        XCTAssertEqual(rawRS?.prefix(32), Data(rBytes))
        XCTAssertEqual(rawRS?.suffix(32), Data(sMag))

        // Reject negative ASN.1 INTEGER (high bit 0x80 set without leading 0x00)
        var negDER = Data([0x30, 34 + 34])
        negDER.append(contentsOf: [0x02, 32])
        negDER.append(contentsOf: rBytes)
        negDER.append(contentsOf: [0x02, 32])
        negDER.append(contentsOf: sMag)
        err = nil
        XCTAssertNil(RLDERDecodeECDSASignatureToRawRS(negDER, &err))
        XCTAssertNotNil(err)

        // Reject non-minimal leading zero (0x00 followed by 0x01 whose high bit is 0)
        var nonMinDER = Data([0x30, 34 + 5])
        nonMinDER.append(contentsOf: [0x02, 32])
        nonMinDER.append(contentsOf: rBytes)
        nonMinDER.append(contentsOf: [0x02, 3, 0x00, 0x01, 0x02])
        err = nil
        XCTAssertNil(RLDERDecodeECDSASignatureToRawRS(nonMinDER, &err))
        XCTAssertNotNil(err)

        // Reject empty INTEGER
        var emptyIntDER = Data([0x30, 34 + 2])
        emptyIntDER.append(contentsOf: [0x02, 32])
        emptyIntDER.append(contentsOf: rBytes)
        emptyIntDER.append(contentsOf: [0x02, 0])
        err = nil
        XCTAssertNil(RLDERDecodeECDSASignatureToRawRS(emptyIntDER, &err))
        XCTAssertNotNil(err)
    }

    func testASN1DERUnwrapPKCS8RejectsUnsupportedVersion() {
        // PKCS#8 PrivateKeyInfo with version = 1 instead of 0
        // SEQUENCE { INTEGER 1, SEQUENCE { OID 1.2.840.10045.2.1 }, OCTET STRING { 0x01 } }
        let pkcs8V1 = Data([
            0x30, 0x10,
            0x02, 0x01, 0x01,
            0x30, 0x07, 0x06, 0x05, 0x2B, 0x81, 0x04, 0x00, 0x22,
            0x04, 0x02, 0xDE, 0xAD,
        ])
        var err: NSError?
        var algOID: NSData?
        var paramOID: NSData?
        var innerKey: NSData?
        let ok = RLDERUnwrapPKCS8PrivateKey(pkcs8V1, &algOID, &paramOID, &innerKey, &err)
        XCTAssertFalse(ok)
        XCTAssertNotNil(err)
    }
}

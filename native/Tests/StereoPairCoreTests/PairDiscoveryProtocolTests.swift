import XCTest
@testable import StereoPairCore

final class PairDiscoveryProtocolTests: XCTestCase {
    func testRoundTripAndWireSize() throws {
        let authenticator = try PairDiscoveryAuthenticator(secret: Data(repeating: 7, count: 32))
        let pairID = Data(repeating: 9, count: 16)
        let packet = PairDiscoveryPacket(
            timestampMilliseconds: 1_700_000_000_000,
            nonce: Data(repeating: 3, count: 16)
        )

        let wire = try authenticator.seal(pairID: pairID, packet: packet)
        XCTAssertLessThan(wire.count, 128)
        XCTAssertEqual(
            try authenticator.open(
                wire,
                pairID: pairID,
                nowMilliseconds: packet.timestampMilliseconds
            ),
            packet
        )
    }

    func testRejectsTamperWrongPairAndStalePacket() throws {
        let authenticator = try PairDiscoveryAuthenticator(secret: Data(repeating: 7, count: 32))
        let pairID = Data(repeating: 9, count: 16)
        let packet = PairDiscoveryPacket(
            timestampMilliseconds: 1_700_000_000_000,
            nonce: Data(repeating: 3, count: 16)
        )
        var wire = try authenticator.seal(pairID: pairID, packet: packet)
        wire[12] ^= 0x01

        XCTAssertThrowsError(
            try authenticator.open(
                wire,
                pairID: pairID,
                nowMilliseconds: packet.timestampMilliseconds
            )
        )
        XCTAssertThrowsError(
            try authenticator.open(
                try authenticator.seal(pairID: pairID, packet: packet),
                pairID: Data(repeating: 8, count: 16),
                nowMilliseconds: packet.timestampMilliseconds
            )
        )
        XCTAssertThrowsError(
            try authenticator.open(
                try authenticator.seal(pairID: pairID, packet: packet),
                pairID: pairID,
                nowMilliseconds: packet.timestampMilliseconds + 30_001
            )
        )
    }

    func testRejectsWrongSecretAndMalformedSizes() throws {
        let secret = Data(repeating: 7, count: 32)
        let signer = try PairDiscoveryAuthenticator(secret: secret)
        let verifier = try PairDiscoveryAuthenticator(secret: Data(repeating: 6, count: 32))
        let pairID = Data(repeating: 9, count: 16)
        let wire = try signer.seal(
            pairID: pairID,
            packet: .init(
                timestampMilliseconds: 1_700_000_000_000,
                nonce: Data(repeating: 3, count: 16)
            )
        )

        XCTAssertThrowsError(
            try verifier.open(wire, pairID: pairID, nowMilliseconds: 1_700_000_000_000)
        )
        XCTAssertThrowsError(
            try signer.open(Data([0x4d, 0x53]), pairID: pairID, nowMilliseconds: 1)
        )
    }

    func testKnownAnswerAndFutureTimestamp() throws {
        let authenticator = try PairDiscoveryAuthenticator(secret: Data(repeating: 7, count: 32))
        let pairID = Data(repeating: 0, count: 16)
        let nonce = Data(repeating: 3, count: 16)
        let packet = PairDiscoveryPacket(
            timestampMilliseconds: 1_700_000_000_000,
            nonce: nonce
        )
        let wire = try authenticator.seal(pairID: pairID, packet: packet)

        XCTAssertEqual(
            wire.suffix(32).map { String(format: "%02x", $0) }.joined(),
            "12c86ec7a80b77463a59023e1e76f49ed6bc1762957c993ec8d60b0fb73c6090"
        )
        XCTAssertThrowsError(
            try authenticator.open(
                wire,
                pairID: pairID,
                nowMilliseconds: packet.timestampMilliseconds - 5_001
            )
        )
    }

    func testRejectsUnsupportedHeaderAndAcceptsFreshnessBoundary() throws {
        let authenticator = try PairDiscoveryAuthenticator(
            secret: Data(repeating: 7, count: 32)
        )
        let pairID = Data(repeating: 9, count: 16)
        let packet = PairDiscoveryPacket(
            timestampMilliseconds: 1_700_000_000_000,
            nonce: Data(repeating: 3, count: 16)
        )
        let wire = try authenticator.seal(pairID: pairID, packet: packet)

        XCTAssertEqual(
            try authenticator.open(
                wire,
                pairID: pairID,
                nowMilliseconds: packet.timestampMilliseconds + 30_000
            ),
            packet
        )
        for index in [0, 4, 5, 6] {
            var tampered = wire
            tampered[index] ^= 0x01
            XCTAssertThrowsError(
                try authenticator.open(
                    tampered,
                    pairID: pairID,
                    nowMilliseconds: packet.timestampMilliseconds
                )
            )
        }
    }
}

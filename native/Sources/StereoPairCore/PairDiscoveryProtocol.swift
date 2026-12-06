import CryptoKit
import Foundation

public enum PairDiscoveryPacketError: Error, Equatable {
    case invalidSecretLength
    case invalidPairIDLength
    case invalidNonceLength
    case malformedPacket
    case unsupportedVersion
    case unsupportedMessageType
    case pairIDMismatch
    case staleTimestamp
    case futureTimestamp
    case authenticationFailed
}

public struct PairDiscoveryPacket: Equatable, Sendable {
    public let timestampMilliseconds: UInt64
    public let nonce: Data

    public init(timestampMilliseconds: UInt64, nonce: Data) {
        self.timestampMilliseconds = timestampMilliseconds
        self.nonce = nonce
    }
}

public struct PairDiscoveryAuthenticator: Sendable {
    private static let magic = Data("MSPD".utf8)
    private static let version: UInt8 = 1
    private static let messageType: UInt8 = 1
    private static let pairIDLength = 16
    private static let nonceLength = 16
    private static let authenticationCodeLength = 32
    private static let authenticatedPrefixLength = 46
    private static let wireLength = 78
    private static let maximumFutureMilliseconds: UInt64 = 5_000

    private let secret: Data

    public init(secret: Data) throws {
        guard secret.count == 32 else {
            throw PairDiscoveryPacketError.invalidSecretLength
        }
        self.secret = secret
    }

    public func seal(pairID: Data, packet: PairDiscoveryPacket) throws -> Data {
        guard pairID.count == Self.pairIDLength else {
            throw PairDiscoveryPacketError.invalidPairIDLength
        }
        guard packet.nonce.count == Self.nonceLength else {
            throw PairDiscoveryPacketError.invalidNonceLength
        }

        var wire = Data(Self.magic)
        wire.append(Self.version)
        wire.append(Self.messageType)
        wire.append(pairID)
        append(packet.timestampMilliseconds, to: &wire)
        wire.append(packet.nonce)
        let authenticationCode = HMAC<SHA256>.authenticationCode(
            for: wire,
            using: SymmetricKey(data: secret)
        )
        wire.append(contentsOf: authenticationCode)
        return wire
    }

    public func open(
        _ data: Data,
        pairID: Data,
        nowMilliseconds: UInt64,
        maximumAgeMilliseconds: UInt64 = 30_000
    ) throws -> PairDiscoveryPacket {
        guard pairID.count == Self.pairIDLength else {
            throw PairDiscoveryPacketError.invalidPairIDLength
        }
        guard data.count == Self.wireLength else {
            throw PairDiscoveryPacketError.malformedPacket
        }
        guard data.prefix(Self.magic.count) == Self.magic else {
            throw PairDiscoveryPacketError.malformedPacket
        }
        guard data[4] == Self.version else {
            throw PairDiscoveryPacketError.unsupportedVersion
        }
        guard data[5] == Self.messageType else {
            throw PairDiscoveryPacketError.unsupportedMessageType
        }
        guard data[6..<22] == pairID else {
            throw PairDiscoveryPacketError.pairIDMismatch
        }

        let timestamp = readTimestamp(from: data)
        if timestamp > nowMilliseconds,
           timestamp - nowMilliseconds > Self.maximumFutureMilliseconds {
            throw PairDiscoveryPacketError.futureTimestamp
        }
        if nowMilliseconds > maximumAgeMilliseconds,
           timestamp < nowMilliseconds - maximumAgeMilliseconds {
            throw PairDiscoveryPacketError.staleTimestamp
        }

        let authenticatedPrefix = data.prefix(Self.authenticatedPrefixLength)
        let authenticationCode = data.suffix(Self.authenticationCodeLength)
        guard HMAC<SHA256>.isValidAuthenticationCode(
            authenticationCode,
            authenticating: authenticatedPrefix,
            using: SymmetricKey(data: secret)
        ) else {
            throw PairDiscoveryPacketError.authenticationFailed
        }

        return PairDiscoveryPacket(
            timestampMilliseconds: timestamp,
            nonce: Data(data[30..<46])
        )
    }

    private func append(_ value: UInt64, to data: inout Data) {
        var bigEndianValue = value.bigEndian
        withUnsafeBytes(of: &bigEndianValue) { bytes in
            data.append(contentsOf: bytes)
        }
    }

    private func readTimestamp(from data: Data) -> UInt64 {
        data[22..<30].reduce(UInt64.zero) { result, byte in
            (result << 8) | UInt64(byte)
        }
    }
}

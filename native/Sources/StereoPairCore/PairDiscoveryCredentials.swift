import Foundation

public enum PairDiscoveryCredentialsError: Error, Equatable {
    case invalidPairIDLength
    case invalidSecretLength
    case invalidMetadata
    case invalidPairID
    case insecurePermissions
}

public struct PairDiscoveryCredentials: Sendable {
    public let pairID: Data
    public let secret: Data

    public init(pairID: Data, secret: Data) throws {
        guard pairID.count == 16 else {
            throw PairDiscoveryCredentialsError.invalidPairIDLength
        }
        guard secret.count == 32 else {
            throw PairDiscoveryCredentialsError.invalidSecretLength
        }
        self.pairID = pairID
        self.secret = secret
    }

    public static func load(from stateDirectory: URL) throws -> PairDiscoveryCredentials {
        try requireOwnerOnlyPermissions(at: stateDirectory)

        let metadataURL = stateDirectory.appendingPathComponent("pair-discovery.json")
        let secretURL = stateDirectory.appendingPathComponent("pair-discovery-secret")
        try requireOwnerOnlyPermissions(at: metadataURL)
        try requireOwnerOnlyPermissions(at: secretURL)

        let metadata = try JSONDecoder().decode(
            Metadata.self,
            from: Data(contentsOf: metadataURL)
        )
        guard metadata.schemaVersion == 1 else {
            throw PairDiscoveryCredentialsError.invalidMetadata
        }
        let pairID = try decodePairID(metadata.pairId)
        let secret = try Data(contentsOf: secretURL)
        return try PairDiscoveryCredentials(pairID: pairID, secret: secret)
    }

    private struct Metadata: Decodable {
        let schemaVersion: Int
        let pairId: String
    }

    private static func requireOwnerOnlyPermissions(at url: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let permissions = attributes[.posixPermissions] as? NSNumber,
              permissions.intValue & 0o077 == 0 else {
            throw PairDiscoveryCredentialsError.insecurePermissions
        }
    }

    private static func decodePairID(_ value: String) throws -> Data {
        let characters = Array(value.utf8)
        guard characters.count == 32 else {
            throw PairDiscoveryCredentialsError.invalidPairID
        }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(16)
        for index in stride(from: 0, to: characters.count, by: 2) {
            guard let high = hexValue(characters[index]),
                  let low = hexValue(characters[index + 1]) else {
                throw PairDiscoveryCredentialsError.invalidPairID
            }
            bytes.append((high << 4) | low)
        }
        return Data(bytes)
    }

    private static func hexValue(_ character: UInt8) -> UInt8? {
        switch character {
        case UInt8(ascii: "0")...UInt8(ascii: "9"):
            character - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"):
            character - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"):
            character - UInt8(ascii: "A") + 10
        default:
            nil
        }
    }
}

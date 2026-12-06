import Darwin
import Foundation

public struct PairNetworkState: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var pairId: String
    public var sourceAddress: String
    public var remoteAddress: String
    public var lastDiscoveredAt: Date
    public var lastRepairedAt: Date

    public init(
        schemaVersion: Int,
        pairId: String,
        sourceAddress: String,
        remoteAddress: String,
        lastDiscoveredAt: Date,
        lastRepairedAt: Date
    ) {
        self.schemaVersion = schemaVersion
        self.pairId = pairId
        self.sourceAddress = sourceAddress
        self.remoteAddress = remoteAddress
        self.lastDiscoveredAt = lastDiscoveredAt
        self.lastRepairedAt = lastRepairedAt
    }
}

enum PairNetworkStateStore {
    static func load(
        from url: URL,
        expectedPairId: String
    ) throws -> PairNetworkState? {
        guard try SecureFile.exists(at: url) else {
            return nil
        }
        try SecureFile.requireOwnerOnlyRegularFile(at: url)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let state = try decoder.decode(
            PairNetworkState.self,
            from: Data(contentsOf: url)
        )
        guard state.schemaVersion == 1,
              isLowercaseHexIdentifier(state.pairId),
              state.pairId == expectedPairId,
              isStrictIPv4Address(state.sourceAddress),
              isStrictIPv4Address(state.remoteAddress) else {
            throw PairNetworkStateStoreError.invalidState
        }
        return state
    }

    static func write(_ state: PairNetworkState, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try SecureFile.write(encoder.encode(state), to: url)
    }
}

enum PairNetworkStateStoreError: Error {
    case invalidState
}

enum SecureFile {
    static func exists(at url: URL) throws -> Bool {
        var information = stat()
        if lstat(url.path, &information) == 0 {
            return true
        }
        if errno == ENOENT {
            return false
        }
        throw CocoaError(.fileReadUnknown)
    }

    static func requireOwnerOnlyRegularFile(at url: URL) throws {
        var information = stat()
        guard lstat(url.path, &information) == 0,
              information.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              information.st_uid == getuid(),
              information.st_mode & mode_t(0o777) & ~mode_t(0o600) == 0 else {
            throw CocoaError(.fileReadNoPermission)
        }
    }

    static func requireOwnedRegularFile(at url: URL) throws {
        var information = stat()
        guard lstat(url.path, &information) == 0,
              information.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              information.st_uid == getuid(),
              information.st_mode & mode_t(0o022) == 0 else {
            throw CocoaError(.fileReadNoPermission)
        }
    }

    static func write(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: directory.path
        )

        let temporary = directory.appendingPathComponent(
            ".\(url.lastPathComponent).\(UUID().uuidString)"
        )
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary)
        guard chmod(temporary.path, 0o600) == 0,
              rename(temporary.path, url.path) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

func isStrictIPv4Address(_ source: String) -> Bool {
    var address = in_addr()
    return source.withCString {
        inet_pton(AF_INET, $0, &address)
    } == 1
}

func isLowercaseHexIdentifier(_ value: String) -> Bool {
    let bytes = Array(value.utf8)
    guard bytes.count == 32 else {
        return false
    }
    return bytes.allSatisfy {
        $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9")
            || $0 >= UInt8(ascii: "a") && $0 <= UInt8(ascii: "f")
    }
}

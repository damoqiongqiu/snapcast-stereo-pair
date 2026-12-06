import Darwin
import Foundation

public enum PairNetworkOutcome: String, Codable, Sendable {
    case unchanged
    case migrated
    case sourceAddressChanged
    case remoteAddressChanged
    case remoteUnavailable
    case pairAuthenticationFailed
    case hostKeyMismatch
    case configurationError
    case networkPermissionDenied
}

public struct LocalIPv4Resolver: Sendable {
    private let runner: any CommandRunning

    public init(runner: any CommandRunning) {
        self.runner = runner
    }

    public func address(routingTo candidateIPv4: String) async -> String? {
        guard isStrictIPv4Address(candidateIPv4),
              let route = try? await runner.run(
                executable: "/sbin/route",
                arguments: ["-n", "get", candidateIPv4],
                environment: [:],
                timeout: 2
              ),
              route.status == 0,
              let interface = routeInterface(route.stdout),
              let result = try? await runner.run(
                executable: "/usr/sbin/ipconfig",
                arguments: ["getifaddr", interface],
                environment: [:],
                timeout: 2
              ),
              result.status == 0 else {
            return nil
        }
        let address = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return isUsableSourceIPv4(address) ? address : nil
    }

    private func routeInterface(_ output: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("interface:") else {
                continue
            }
            let value = trimmed
                .dropFirst("interface:".count)
                .trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty,
                  value.range(
                    of: #"^[A-Za-z0-9._-]+$"#,
                    options: .regularExpression
                  ) != nil else {
                return nil
            }
            return value
        }
        return nil
    }
}

public protocol RemoteEndpointRepairing: Sendable {
    func lastKnownAnnouncement(at: Date) async throws -> PairDiscoveryAnnouncement?
    func repair(using announcement: PairDiscoveryAnnouncement) async throws
        -> PairNetworkOutcome
}

public actor RemoteEndpointRepairer: RemoteEndpointRepairing {
    private let runner: any CommandRunning
    private let supportDirectory: URL
    private let localAddress: @Sendable (String) async -> String?
    private let stateDirectory: URL

    public init(
        runner: any CommandRunning,
        supportDirectory: URL,
        localAddress: @escaping @Sendable (String) async -> String?
    ) {
        self.runner = runner
        self.supportDirectory = supportDirectory
        self.localAddress = localAddress
        stateDirectory = supportDirectory.appendingPathComponent("state", isDirectory: true)
    }

    public func lastKnownAnnouncement(
        at date: Date
    ) async throws -> PairDiscoveryAnnouncement? {
        let credentials = try PairDiscoveryCredentials.load(from: stateDirectory)
        let pairId = credentials.pairID.hexString
        if let state = try PairNetworkStateStore.load(
            from: networkStateURL,
            expectedPairId: pairId
        ), isUsableSourceIPv4(state.remoteAddress) {
            return PairDiscoveryAnnouncement(
                sourceIPv4: state.remoteAddress,
                receivedAt: date
            )
        }

        guard let configuration = try RemoteControlDocument.load(
            from: remoteControlURL
        ), isUsableSourceIPv4(configuration.host) else {
            throw PairNetworkStateStoreError.invalidState
        }
        return PairDiscoveryAnnouncement(
            sourceIPv4: configuration.host,
            receivedAt: date
        )
    }

    public func repair(
        using announcement: PairDiscoveryAnnouncement
    ) async throws -> PairNetworkOutcome {
        guard isUsableSourceIPv4(announcement.sourceIPv4) else {
            return .configurationError
        }

        let credentials: PairDiscoveryCredentials
        let configuration: RemoteControlDocument
        let previousState: PairNetworkState?
        do {
            credentials = try PairDiscoveryCredentials.load(from: stateDirectory)
            configuration = try RemoteControlDocument.load(from: remoteControlURL)
                ?? { throw PairNetworkStateStoreError.invalidState }()
            previousState = try PairNetworkStateStore.load(
                from: networkStateURL,
                expectedPairId: credentials.pairID.hexString
            )
        } catch {
            return .configurationError
        }

        guard let sourceAddress = await localAddress(announcement.sourceIPv4),
              isUsableSourceIPv4(sourceAddress) else {
            return .remoteUnavailable
        }
        do {
            guard try updateAddressesScriptIsAvailable() else {
                return .configurationError
            }
        } catch {
            return .configurationError
        }

        let arguments = PinnedSSHArguments(
            user: configuration.user,
            host: announcement.sourceIPv4,
            supportDirectory: supportDirectory
        ).arguments(remoteCommand: [
            "/bin/zsh",
            configuration.helperPath,
            "set-server",
            sourceAddress
        ])

        let result: CommandResult
        do {
            result = try await runner.run(
                executable: "/usr/bin/ssh",
                arguments: arguments,
                environment: [:],
                timeout: 15
            )
        } catch {
            return .remoteUnavailable
        }

        if result.stderr.localizedCaseInsensitiveContains("Host key verification failed") {
            return .hostKeyMismatch
        }
        switch result.status {
        case 0:
            break
        case 2:
            return .configurationError
        case 3:
            return .remoteUnavailable
        default:
            return .remoteUnavailable
        }

        let outcome: PairNetworkOutcome
        if let previousState {
            if previousState.remoteAddress != announcement.sourceIPv4 {
                outcome = .remoteAddressChanged
            } else if previousState.sourceAddress != sourceAddress {
                outcome = .sourceAddressChanged
            } else {
                outcome = .unchanged
            }
        } else {
            outcome = .migrated
        }

        do {
            try PairNetworkStateStore.write(
                PairNetworkState(
                    schemaVersion: 1,
                    pairId: credentials.pairID.hexString,
                    sourceAddress: sourceAddress,
                    remoteAddress: announcement.sourceIPv4,
                    lastDiscoveredAt: announcement.receivedAt,
                    lastRepairedAt: Date()
                ),
                to: networkStateURL
            )
            var updatedRemote = configuration.document
            updatedRemote["host"] = announcement.sourceIPv4
            let remoteData = try JSONSerialization.data(
                withJSONObject: updatedRemote,
                options: [.sortedKeys]
            )
            try SecureFile.write(remoteData, to: remoteControlURL)
        } catch {
            return .configurationError
        }

        let updateResult = try? await runner.run(
            executable: "/bin/zsh",
            arguments: [updateAddressesScriptURL.path],
            environment: [:],
            timeout: 10
        )
        guard updateResult?.status == 0 else {
            return .configurationError
        }
        return outcome
    }

    private var networkStateURL: URL {
        stateDirectory.appendingPathComponent("pair-network.json")
    }

    private var remoteControlURL: URL {
        stateDirectory.appendingPathComponent("remote-control.json")
    }

    private var updateAddressesScriptURL: URL {
        supportDirectory.appendingPathComponent("update-pair-addresses.sh")
    }

    private func updateAddressesScriptIsAvailable() throws -> Bool {
        guard try SecureFile.exists(at: updateAddressesScriptURL) else {
            return false
        }
        try SecureFile.requireOwnedRegularFile(at: updateAddressesScriptURL)
        return true
    }
}

private struct RemoteControlDocument {
    let document: [String: Any]
    let user: String
    let host: String
    let helperPath: String

    static func load(from url: URL) throws -> RemoteControlDocument? {
        guard try SecureFile.exists(at: url) else {
            return nil
        }
        try SecureFile.requireOwnerOnlyRegularFile(at: url)
        let object = try JSONSerialization.jsonObject(
            with: Data(contentsOf: url)
        )
        guard let document = object as? [String: Any],
              let user = document["user"] as? String,
              let host = document["host"] as? String,
              let helperPath = document["helperPath"] as? String,
              isValidUser(user),
              isStrictIPv4Address(host),
              isValidAbsolutePath(helperPath) else {
            throw PairNetworkStateStoreError.invalidState
        }
        return RemoteControlDocument(
            document: document,
            user: user,
            host: host,
            helperPath: helperPath
        )
    }

    private static func isValidUser(_ user: String) -> Bool {
        !user.isEmpty &&
            !user.hasPrefix("-") &&
            user.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil
    }

    private static func isValidAbsolutePath(_ path: String) -> Bool {
        path.hasPrefix("/") &&
            !path.contains("\0") &&
            !path.contains("\n") &&
            !path.contains("\r")
    }
}

private extension Data {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

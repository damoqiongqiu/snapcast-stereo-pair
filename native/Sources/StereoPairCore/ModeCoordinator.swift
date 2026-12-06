import Foundation

public enum ModeCoordinatorError: Error {
    case invalidMode
    case localFailure(Int32, String)
}

public struct ModeTransitionResult: Codable, Equatable, Sendable {
    public var mode: AudioMode
    public var remoteWarning: String?
    public var networkOutcome: PairNetworkOutcome?

    public init(
        mode: AudioMode,
        remoteWarning: String?,
        networkOutcome: PairNetworkOutcome? = nil
    ) {
        self.mode = mode
        self.remoteWarning = remoteWarning
        self.networkOutcome = networkOutcome
    }
}

public actor ModeCoordinator {
    private struct RemoteConfiguration: Decodable {
        let user: String
        let host: String
        let helperPath: String
    }

    private let runner: any CommandRunning
    private let supportDirectory: URL
    private let networkRecovery: (any PairNetworkPreparing)?

    public init(
        runner: any CommandRunning = SystemCommandRunner(),
        supportDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Snapcast"),
        networkRecovery: (any PairNetworkPreparing)? = nil
    ) {
        self.runner = runner
        self.supportDirectory = supportDirectory
        self.networkRecovery = networkRecovery
    }

    public func setMode(_ mode: AudioMode) async throws -> ModeTransitionResult {
        guard mode != .transitioning else {
            throw ModeCoordinatorError.invalidMode
        }
        let networkOutcome: PairNetworkOutcome?
        if mode == .snapcast {
            networkOutcome = await prepareNetworkForSnapcast()
        } else {
            networkOutcome = nil
        }

        let scriptMode = mode == .snapcast ? "snapcast" : "native"
        let local = try await runner.run(
            executable: "/bin/zsh",
            arguments: [supportDirectory.appendingPathComponent("set-mode.sh").path, scriptMode],
            environment: [:],
            timeout: 30
        )
        guard local.status == 0 else {
            throw ModeCoordinatorError.localFailure(local.status, local.stderr)
        }

        let warning = await applyRemoteModeBestEffort(mode: mode)
        try writeModeMarker(mode)
        return ModeTransitionResult(
            mode: mode,
            remoteWarning: warning,
            networkOutcome: networkOutcome
        )
    }

    private func prepareNetworkForSnapcast() async -> PairNetworkOutcome? {
        guard let networkRecovery else {
            return nil
        }
        return await networkRecovery.prepareForSnapcast(
            timeout: .seconds(20)
        ).outcome
    }

    private func applyRemoteModeBestEffort(mode: AudioMode) async -> String? {
        let configURL = supportDirectory.appendingPathComponent("state/remote-control.json")
        guard let data = try? Data(contentsOf: configURL),
              let config = try? JSONDecoder().decode(RemoteConfiguration.self, from: data) else {
            return "Remote control is not configured"
        }
        do {
            let result = try await runner.run(
                executable: "/usr/bin/ssh",
                arguments: PinnedSSHArguments(
                    user: config.user,
                    host: config.host,
                    supportDirectory: supportDirectory
                ).arguments(remoteCommand: [
                    "/bin/zsh", config.helperPath, mode.rawValue
                ]),
                environment: [:],
                timeout: 8
            )
            return result.status == 0 ? nil : "Remote mode change failed: SSH exit \(result.status)"
        } catch {
            return "Remote mode change failed: \(error.localizedDescription)"
        }
    }

    private func writeModeMarker(_ mode: AudioMode) throws {
        let stateDirectory = supportDirectory.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode([
            "mode": mode.rawValue,
            "updatedAt": ISO8601DateFormatter().string(from: Date())
        ])
        try data.write(to: stateDirectory.appendingPathComponent("audio-mode.json"), options: .atomic)
    }
}

import Foundation

public struct PinnedSSHArguments: Sendable {
    private let user: String
    private let host: String
    private let supportDirectory: URL

    public init(user: String, host: String, supportDirectory: URL) {
        self.user = user
        self.host = host
        self.supportDirectory = supportDirectory
    }

    public func arguments(remoteCommand: [String]) -> [String] {
        let command = remoteCommand
            .map(Self.shellQuote)
            .joined(separator: " ")
        return [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=3",
            "-o", "ServerAliveInterval=2",
            "-o", "ServerAliveCountMax=2",
            "-o", "StrictHostKeyChecking=yes",
            "-o", "GlobalKnownHostsFile=/dev/null",
            "-o", "UserKnownHostsFile=\"\(escapedKnownHostsPath)\"",
            "-o", "HostKeyAlias=pair-remote",
            "\(user)@\(host)",
            command
        ]
    }

    private var knownHostsPath: String {
        supportDirectory.appendingPathComponent("state/ssh_known_hosts").path
    }

    private var escapedKnownHostsPath: String {
        knownHostsPath
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func shellQuote(_ argument: String) -> String {
        "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

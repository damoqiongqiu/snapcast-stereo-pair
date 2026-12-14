import Foundation
import XCTest
@testable import StereoPairCore

final class RemoteEndpointRepairerTests: XCTestCase {
    func testRepairUsesCandidateWithPinnedHostAndFixedHelper() async throws {
        let directory = try makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let runner = ScriptedRunner()
        let repairer = RemoteEndpointRepairer(
            runner: runner,
            supportDirectory: directory,
            localAddress: { _ in "192.0.2.10" }
        )

        let outcome = try await repairer.repair(
            using: .init(sourceIPv4: "192.0.2.11", receivedAt: Date())
        )

        XCTAssertEqual(outcome, .migrated)
        let firstCall = await runner.firstCall()
        let call = try XCTUnwrap(firstCall)
        XCTAssertEqual(call.executable, "/usr/bin/ssh")
        XCTAssertEqual(call.timeout, 15)
        XCTAssertTrue(call.arguments.contains("StrictHostKeyChecking=yes"))
        XCTAssertTrue(call.arguments.contains("HostKeyAlias=pair-remote"))
        XCTAssertTrue(call.arguments.contains("GlobalKnownHostsFile=/dev/null"))
        XCTAssertTrue(call.arguments.contains("tester@192.0.2.11"))
        XCTAssertEqual(call.arguments.suffix(2), [
            "tester@192.0.2.11",
            "'/bin/zsh' '/opt/Snapcast Remote/helper.zsh' 'set-server' '192.0.2.10'"
        ])

        let networkURL = directory.appendingPathComponent("state/pair-network.json")
        let state = try decodeState(networkURL)
        XCTAssertEqual(state.sourceAddress, "192.0.2.10")
        XCTAssertEqual(state.remoteAddress, "192.0.2.11")
        XCTAssertEqual(try permissions(networkURL), 0o600)

        let remote = try remoteControl(at: directory)
        XCTAssertEqual(remote["host"] as? String, "192.0.2.11")
        XCTAssertEqual(remote["volumeReaderPath"] as? String, "/remote/volume-reader")
        XCTAssertEqual(
            try permissions(directory.appendingPathComponent("state/remote-control.json")),
            0o600
        )
    }

    func testLocalResolverUsesTheRouteToTheCandidate() async {
        let runner = ScriptedRunner(responses: [
            "/sbin/route": [.success(stdout: "   interface: en0\n")],
            "/usr/sbin/ipconfig": [.success(stdout: "192.0.2.10\n")]
        ])
        let resolver = LocalIPv4Resolver(runner: runner)

        let resolved = await resolver.address(routingTo: "192.0.2.11")
        XCTAssertEqual(resolved, "192.0.2.10")
        let calls = await runner.executableArguments()
        XCTAssertEqual(calls.map { $0.0 }, ["/sbin/route", "/usr/sbin/ipconfig"])
        XCTAssertEqual(calls.map { $0.1 }, [
            ["-n", "get", "192.0.2.11"],
            ["getifaddr", "en0"]
        ])
    }

    func testPinnedSSHArgumentsAreSharedByEveryMaintenancePath() {
        let directory = URL(fileURLWithPath: "/tmp/Support With Spaces")
        let arguments = PinnedSSHArguments(
            user: "tester",
            host: "192.0.2.11",
            supportDirectory: directory
        ).arguments(remoteCommand: [
            "/bin/zsh",
            "/tmp/helper with spaces.zsh",
            "status"
        ])

        XCTAssertTrue(arguments.contains("StrictHostKeyChecking=yes"))
        XCTAssertTrue(arguments.contains("GlobalKnownHostsFile=/dev/null"))
        XCTAssertTrue(arguments.contains(
            "UserKnownHostsFile=\"\(directory.path)/state/ssh_known_hosts\""
        ))
        XCTAssertTrue(arguments.contains("HostKeyAlias=pair-remote"))
        XCTAssertEqual(arguments.suffix(2), [
            "tester@192.0.2.11",
            "'/bin/zsh' '/tmp/helper with spaces.zsh' 'status'"
        ])
        XCTAssertFalse(arguments.contains("-c"))
    }

    func testPinnedSSHArgumentsQuoteSingleQuotesInRemoteCommand() {
        let arguments = PinnedSSHArguments(
            user: "tester",
            host: "192.0.2.11",
            supportDirectory: URL(fileURLWithPath: "/tmp/Support")
        ).arguments(remoteCommand: [
            "/tmp/helper's with spaces.zsh",
            "status"
        ])

        XCTAssertEqual(
            arguments.last,
            "'/tmp/helper'\\''s with spaces.zsh' 'status'"
        )
    }

    func testSSHFailureLeavesNetworkAndRemoteStateUnchanged() async throws {
        let directory = try makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let networkURL = directory.appendingPathComponent("state/pair-network.json")
        try writeState(
            PairNetworkState(
                schemaVersion: 1,
                pairId: Self.pairID,
                sourceAddress: "192.0.2.10",
                remoteAddress: "192.0.2.20",
                lastDiscoveredAt: Date(timeIntervalSince1970: 1_700_000_000),
                lastRepairedAt: Date(timeIntervalSince1970: 1_700_000_001)
            ),
            to: networkURL
        )
        let remoteURL = directory.appendingPathComponent("state/remote-control.json")
        let networkBefore = try Data(contentsOf: networkURL)
        let remoteBefore = try Data(contentsOf: remoteURL)
        let runner = ScriptedRunner(responses: [
            "/usr/bin/ssh": [.failure(status: 1, stderr: "Connection refused")]
        ])
        let repairer = RemoteEndpointRepairer(
            runner: runner,
            supportDirectory: directory,
            localAddress: { _ in "192.0.2.10" }
        )

        let outcome = try await repairer.repair(
            using: .init(sourceIPv4: "192.0.2.11", receivedAt: Date())
        )

        XCTAssertEqual(outcome, .remoteUnavailable)
        XCTAssertEqual(try Data(contentsOf: networkURL), networkBefore)
        XCTAssertEqual(try Data(contentsOf: remoteURL), remoteBefore)
    }

    func testMissingHelperPathReturnsConfigurationErrorWithoutRunning() async throws {
        let directory = try makeSupportDirectory(helperPath: nil)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runner = ScriptedRunner()
        let repairer = RemoteEndpointRepairer(
            runner: runner,
            supportDirectory: directory,
            localAddress: { _ in "192.0.2.10" }
        )

        let outcome = try await repairer.repair(
            using: .init(sourceIPv4: "192.0.2.11", receivedAt: Date())
        )

        XCTAssertEqual(outcome, .configurationError)
        let callCount = await runner.callCount()
        XCTAssertEqual(callCount, 0)
    }

    func testHostKeyErrorReturnsHostKeyMismatch() async throws {
        let directory = try makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let runner = ScriptedRunner(responses: [
            "/usr/bin/ssh": [
                .failure(status: 255, stderr: "Host key verification failed.")
            ]
        ])
        let repairer = RemoteEndpointRepairer(
            runner: runner,
            supportDirectory: directory,
            localAddress: { _ in "192.0.2.10" }
        )

        let outcome = try await repairer.repair(
            using: .init(sourceIPv4: "192.0.2.11", receivedAt: Date())
        )

        XCTAssertEqual(outcome, .hostKeyMismatch)
    }

    func testCommandTimeoutReturnsRemoteUnavailable() async throws {
        let directory = try makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let runner = ScriptedRunner(responses: [
            "/usr/bin/ssh": [.timeout]
        ])
        let repairer = RemoteEndpointRepairer(
            runner: runner,
            supportDirectory: directory,
            localAddress: { _ in "192.0.2.10" }
        )

        let outcome = try await repairer.repair(
            using: .init(sourceIPv4: "192.0.2.11", receivedAt: Date())
        )

        XCTAssertEqual(outcome, .remoteUnavailable)
    }

    func testInvalidCandidateNeverInvokesRunner() async throws {
        let directory = try makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let runner = ScriptedRunner()
        let repairer = RemoteEndpointRepairer(
            runner: runner,
            supportDirectory: directory,
            localAddress: { _ in "192.0.2.10" }
        )

        let outcome = try await repairer.repair(
            using: .init(sourceIPv4: "not-an-ip", receivedAt: Date())
        )

        XCTAssertEqual(outcome, .configurationError)
        let callCount = await runner.callCount()
        XCTAssertEqual(callCount, 0)
    }

    func testMismatchedStatePairIDReturnsConfigurationErrorWithoutRunning() async throws {
        let directory = try makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeState(
            PairNetworkState(
                schemaVersion: 1,
                pairId: String(repeating: "f", count: 32),
                sourceAddress: "192.0.2.10",
                remoteAddress: "192.0.2.20",
                lastDiscoveredAt: Date(timeIntervalSince1970: 1_700_000_000),
                lastRepairedAt: Date(timeIntervalSince1970: 1_700_000_001)
            ),
            to: directory.appendingPathComponent("state/pair-network.json")
        )
        let runner = ScriptedRunner()
        let repairer = RemoteEndpointRepairer(
            runner: runner,
            supportDirectory: directory,
            localAddress: { _ in "192.0.2.10" }
        )

        let outcome = try await repairer.repair(
            using: .init(sourceIPv4: "192.0.2.11", receivedAt: Date())
        )

        XCTAssertEqual(outcome, .configurationError)
        let callCount = await runner.callCount()
        XCTAssertEqual(callCount, 0)
    }

    func testHelperExitThreeLeavesStateUnchanged() async throws {
        let directory = try makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let networkURL = directory.appendingPathComponent("state/pair-network.json")
        try writeState(
            PairNetworkState(
                schemaVersion: 1,
                pairId: Self.pairID,
                sourceAddress: "192.0.2.10",
                remoteAddress: "192.0.2.20",
                lastDiscoveredAt: Date(timeIntervalSince1970: 1_700_000_000),
                lastRepairedAt: Date(timeIntervalSince1970: 1_700_000_001)
            ),
            to: networkURL
        )
        let before = try Data(contentsOf: networkURL)
        let runner = ScriptedRunner(responses: [
            "/usr/bin/ssh": [.failure(status: 3, stderr: "client did not reconnect")]
        ])
        let repairer = RemoteEndpointRepairer(
            runner: runner,
            supportDirectory: directory,
            localAddress: { _ in "192.0.2.10" }
        )

        let outcome = try await repairer.repair(
            using: .init(sourceIPv4: "192.0.2.11", receivedAt: Date())
        )

        XCTAssertEqual(outcome, .remoteUnavailable)
        XCTAssertEqual(try Data(contentsOf: networkURL), before)
    }

    func testInsecureStateFileReturnsConfigurationErrorWithoutRunning() async throws {
        let directory = try makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let networkURL = directory.appendingPathComponent("state/pair-network.json")
        try writeState(
            PairNetworkState(
                schemaVersion: 1,
                pairId: Self.pairID,
                sourceAddress: "192.0.2.10",
                remoteAddress: "192.0.2.20",
                lastDiscoveredAt: Date(timeIntervalSince1970: 1_700_000_000),
                lastRepairedAt: Date(timeIntervalSince1970: 1_700_000_001)
            ),
            to: networkURL
        )
        try setPermissions(0o640, at: networkURL)
        let runner = ScriptedRunner()
        let repairer = RemoteEndpointRepairer(
            runner: runner,
            supportDirectory: directory,
            localAddress: { _ in "192.0.2.10" }
        )

        let outcome = try await repairer.repair(
            using: .init(sourceIPv4: "192.0.2.11", receivedAt: Date())
        )

        XCTAssertEqual(outcome, .configurationError)
        let callCount = await runner.callCount()
        XCTAssertEqual(callCount, 0)
    }

    func testSuccessfulRepairReportsChangedEndpoint() async throws {
        let directory = try makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeState(
            PairNetworkState(
                schemaVersion: 1,
                pairId: Self.pairID,
                sourceAddress: "192.0.2.10",
                remoteAddress: "192.0.2.20",
                lastDiscoveredAt: Date(timeIntervalSince1970: 1_700_000_000),
                lastRepairedAt: Date(timeIntervalSince1970: 1_700_000_001)
            ),
            to: directory.appendingPathComponent("state/pair-network.json")
        )
        let runner = ScriptedRunner()
        let repairer = RemoteEndpointRepairer(
            runner: runner,
            supportDirectory: directory,
            localAddress: { _ in "192.0.2.10" }
        )

        let outcome = try await repairer.repair(
            using: .init(sourceIPv4: "192.0.2.11", receivedAt: Date())
        )

        XCTAssertEqual(outcome, .remoteAddressChanged)
    }

    func testSuccessfulRepairReportsSourceAddressChange() async throws {
        let directory = try makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeState(
            PairNetworkState(
                schemaVersion: 1,
                pairId: Self.pairID,
                sourceAddress: "192.0.2.10",
                remoteAddress: "192.0.2.11",
                lastDiscoveredAt: Date(timeIntervalSince1970: 1_700_000_000),
                lastRepairedAt: Date(timeIntervalSince1970: 1_700_000_001)
            ),
            to: directory.appendingPathComponent("state/pair-network.json")
        )
        let runner = ScriptedRunner()
        let repairer = RemoteEndpointRepairer(
            runner: runner,
            supportDirectory: directory,
            localAddress: { _ in "192.0.2.12" }
        )

        let outcome = try await repairer.repair(
            using: .init(sourceIPv4: "192.0.2.11", receivedAt: Date())
        )

        XCTAssertEqual(outcome, .sourceAddressChanged)
    }

    func testAddressSaveFailureReturnsConfigurationErrorAfterRepair() async throws {
        let directory = try makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let runner = ScriptedRunner(responses: [
            "/bin/zsh": [.failure(status: 1, stderr: "save failed")]
        ])
        let repairer = RemoteEndpointRepairer(
            runner: runner,
            supportDirectory: directory,
            localAddress: { _ in "192.0.2.10" }
        )

        let outcome = try await repairer.repair(
            using: .init(sourceIPv4: "192.0.2.11", receivedAt: Date())
        )

        XCTAssertEqual(outcome, .configurationError)
        XCTAssertEqual(
            try remoteControl(at: directory)["host"] as? String,
            "192.0.2.11"
        )
    }

    func testLastKnownAnnouncementUsesValidatedNetworkState() async throws {
        let directory = try makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeState(
            PairNetworkState(
                schemaVersion: 1,
                pairId: Self.pairID,
                sourceAddress: "192.0.2.10",
                remoteAddress: "192.0.2.20",
                lastDiscoveredAt: Date(timeIntervalSince1970: 1_700_000_000),
                lastRepairedAt: Date(timeIntervalSince1970: 1_700_000_001)
            ),
            to: directory.appendingPathComponent("state/pair-network.json")
        )
        let repairer = RemoteEndpointRepairer(
            runner: ScriptedRunner(),
            supportDirectory: directory,
            localAddress: { _ in nil }
        )
        let now = Date(timeIntervalSince1970: 1_700_000_100)

        let announcement = try await repairer.lastKnownAnnouncement(at: now)

        XCTAssertEqual(announcement?.sourceIPv4, "192.0.2.20")
        XCTAssertEqual(announcement?.receivedAt, now)
    }

    private static let pairID = "00112233445566778899aabbccddeeff"

    private func makeSupportDirectory(helperPath: String? = "/opt/Snapcast Remote/helper.zsh")
        throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let state = directory.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(
            at: state,
            withIntermediateDirectories: true
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: directory.path
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: state.path
        )

        let metadata = #"{"schemaVersion":1,"pairId":"\#(Self.pairID)"}"#
        try Data(metadata.utf8).write(
            to: state.appendingPathComponent("pair-discovery.json")
        )
        try Data(repeating: 7, count: 32).write(
            to: state.appendingPathComponent("pair-discovery-secret")
        )
        try setPermissions(0o600, at: state.appendingPathComponent("pair-discovery.json"))
        try setPermissions(0o600, at: state.appendingPathComponent("pair-discovery-secret"))

        var remote: [String: Any] = [
            "user": "tester",
            "host": "192.0.2.20",
            "volumeReaderPath": "/remote/volume-reader"
        ]
        if let helperPath {
            remote["helperPath"] = helperPath
        }
        let remoteData = try JSONSerialization.data(
            withJSONObject: remote,
            options: [.sortedKeys]
        )
        let remoteURL = state.appendingPathComponent("remote-control.json")
        try remoteData.write(to: remoteURL)
        try setPermissions(0o600, at: remoteURL)

        let script = directory.appendingPathComponent("update-pair-addresses.sh")
        try Data("#!/bin/zsh\n".utf8).write(to: script)
        try setPermissions(0o700, at: script)
        return directory
    }

    private func writeState(_ state: PairNetworkState, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(state).write(to: url)
        try setPermissions(0o600, at: url)
    }

    private func decodeState(_ url: URL) throws -> PairNetworkState {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(PairNetworkState.self, from: Data(contentsOf: url))
    }

    private func remoteControl(at directory: URL) throws -> [String: Any] {
        let data = try Data(
            contentsOf: directory.appendingPathComponent("state/remote-control.json")
        )
        return try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
    }

    private func setPermissions(_ permissions: Int, at url: URL) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: permissions],
            ofItemAtPath: url.path
        )
    }

    private func permissions(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue
    }
}

private actor ScriptedRunner: CommandRunning {
    enum Response: Sendable {
        case success(stdout: String)
        case failure(status: Int32, stderr: String)
        case timeout
    }

    struct Invocation: Sendable {
        let executable: String
        let arguments: [String]
        let timeout: TimeInterval
    }

    private var responses: [String: [Response]]
    private var invocations: [Invocation] = []

    init(responses: [String: [Response]] = [:]) {
        self.responses = responses
    }

    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval
    ) async throws -> CommandResult {
        invocations.append(Invocation(
            executable: executable,
            arguments: arguments,
            timeout: timeout
        ))
        guard var queued = responses[executable], !queued.isEmpty else {
            return CommandResult(status: 0, stdout: "", stderr: "")
        }
        let response = queued.removeFirst()
        responses[executable] = queued
        switch response {
        case .success(let stdout):
            return CommandResult(status: 0, stdout: stdout, stderr: "")
        case .failure(let status, let stderr):
            return CommandResult(status: status, stdout: "", stderr: stderr)
        case .timeout:
            throw CommandRunnerError.timedOut
        }
    }

    func firstCall() -> Invocation? {
        invocations.first
    }

    func callCount() -> Int {
        invocations.count
    }

    func executableArguments() -> [(String, [String])] {
        invocations.map { ($0.executable, $0.arguments) }
    }
}

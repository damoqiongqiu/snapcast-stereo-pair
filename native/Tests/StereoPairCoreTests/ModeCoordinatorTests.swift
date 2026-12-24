import XCTest
@testable import StereoPairCore

private actor RecordingRunner: CommandRunning {
    struct Invocation: Equatable, Sendable {
        let executable: String
        let arguments: [String]
    }

    private(set) var invocations: [Invocation] = []
    var remoteStatus: Int32 = 1

    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval
    ) async throws -> CommandResult {
        invocations.append(Invocation(executable: executable, arguments: arguments))
        let status: Int32 = executable == "/usr/bin/ssh" ? remoteStatus : 0
        return CommandResult(status: status, stdout: "", stderr: status == 0 ? "" : "offline")
    }

    func calls() -> [Invocation] {
        invocations
    }

    func firstExecutable() -> String? {
        invocations.first?.executable
    }
}

final class ModeCoordinatorTests: XCTestCase {
    func testSystemModeSwitchesLocalAndReportsRemoteFailure() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("state"),
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: directory) }

        let remote = """
        {"user":"tester","host":"remote.test","helperPath":"/tmp/remote-mode.sh"}
        """
        try Data(remote.utf8).write(to: directory.appendingPathComponent("state/remote-control.json"))

        let runner = RecordingRunner()
        let coordinator = ModeCoordinator(runner: runner, supportDirectory: directory)
        let result = try await coordinator.setMode(.system)

        XCTAssertEqual(result.mode, .system)
        XCTAssertEqual(result.remoteWarning, "Remote mode change failed: SSH exit 1")
        let calls = await runner.invocations
        XCTAssertEqual(calls[0].executable, "/bin/zsh")
        XCTAssertEqual(calls[0].arguments, [directory.appendingPathComponent("set-mode.sh").path, "native"])
        XCTAssertEqual(calls[1].executable, "/usr/bin/ssh")
        XCTAssertTrue(calls[1].arguments.contains("tester@remote.test"))

        let marker = try JSONDecoder().decode(
            [String: String].self,
            from: Data(contentsOf: directory.appendingPathComponent("state/audio-mode.json"))
        )
        XCTAssertEqual(marker["mode"], "system")
    }

    func testSnapcastPreparesNetworkBeforeLocalModeChange() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeRemoteConfiguration(in: directory)

        let runner = RecordingRunner()
        let recorder = RecordingNetworkRecovery(outcome: .sourceAddressChanged)
        let coordinator = ModeCoordinator(
            runner: runner,
            supportDirectory: directory,
            networkRecovery: recorder
        )

        let result = try await coordinator.setMode(.snapcast)

        XCTAssertEqual(result.networkOutcome, .sourceAddressChanged)
        let recoveryCalls = await recorder.calls()
        XCTAssertEqual(recoveryCalls, ["prepare"])
        let firstExecutable = await runner.firstExecutable()
        XCTAssertEqual(firstExecutable, "/bin/zsh")
        let ssh = await runner.calls()[1]
        XCTAssertEqual(ssh.executable, "/usr/bin/ssh")
        XCTAssertTrue(ssh.arguments.contains("HostKeyAlias=pair-remote"))
        XCTAssertTrue(ssh.arguments.contains("GlobalKnownHostsFile=/dev/null"))
        XCTAssertTrue(ssh.arguments.contains("StrictHostKeyChecking=yes"))
    }

    func testSystemModeSkipsNetworkRecovery() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeRemoteConfiguration(in: directory)

        let recorder = RecordingNetworkRecovery(outcome: .unchanged)
        let coordinator = ModeCoordinator(
            runner: RecordingRunner(),
            supportDirectory: directory,
            networkRecovery: recorder
        )

        _ = try await coordinator.setMode(.system)

        let recoveryCalls = await recorder.calls()
        XCTAssertTrue(recoveryCalls.isEmpty)
    }

    func testNetworkFailureDoesNotSkipLocalRestart() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let runner = RecordingRunner()
        let recorder = RecordingNetworkRecovery(outcome: .remoteUnavailable)
        let coordinator = ModeCoordinator(
            runner: runner,
            supportDirectory: directory,
            networkRecovery: recorder
        )

        let result = try await coordinator.setMode(.snapcast)

        XCTAssertEqual(result.networkOutcome, .remoteUnavailable)
        let calls = await runner.calls()
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.executable, "/bin/zsh")
    }

    func testBackgroundAndManualRepairsShareTheFiveSecondLimiter() async {
        let clock = TestClock(start: 1_700_000_000)
        let announcement = PairDiscoveryAnnouncement(
            sourceIPv4: "192.0.2.11",
            receivedAt: clock.date
        )
        let repairer = CountingRepairer(known: announcement)
        let recovery = PairNetworkRecovery(
            repairer: repairer,
            health: PairDiscoveryHealth(),
            now: { clock.date }
        )

        await recovery.receive(announcement)
        await recovery.receive(announcement)
        var repairCount = await repairer.count()
        XCTAssertEqual(repairCount, 1)

        _ = await recovery.prepareForSnapcast(timeout: .milliseconds(10))
        repairCount = await repairer.count()
        XCTAssertEqual(repairCount, 1)

        clock.advance(seconds: 5)
        _ = await recovery.prepareForSnapcast(timeout: .seconds(1))
        repairCount = await repairer.count()
        XCTAssertEqual(repairCount, 2)
    }

    func testFailedRepairStartsCooldownAfterCompletion() async {
        let clock = TestClock(start: 1_700_000_000)
        let announcement = PairDiscoveryAnnouncement(
            sourceIPv4: "192.0.2.11",
            receivedAt: clock.date
        )
        let repairer = AdvancingRepairer(clock: clock)
        let recovery = PairNetworkRecovery(
            repairer: repairer,
            health: PairDiscoveryHealth(),
            now: { clock.date }
        )

        await recovery.receive(announcement)
        await recovery.receive(
            PairDiscoveryAnnouncement(
                sourceIPv4: announcement.sourceIPv4,
                receivedAt: clock.date
            )
        )
        var repairCount = await repairer.count()
        XCTAssertEqual(repairCount, 1)

        clock.advance(seconds: 5)
        await recovery.receive(
            PairDiscoveryAnnouncement(
                sourceIPv4: announcement.sourceIPv4,
                receivedAt: clock.date
            )
        )
        repairCount = await repairer.count()
        XCTAssertEqual(repairCount, 2)
    }

    func testBackgroundAnnouncementsSkipRepairOutsideSnapcastMode() async {
        let clock = TestClock(start: 1_700_000_000)
        let announcement = PairDiscoveryAnnouncement(
            sourceIPv4: "192.0.2.11",
            receivedAt: clock.date
        )
        let repairer = CountingRepairer(known: announcement)
        let automaticRepair = AutomaticRepairFlag()
        let recovery = PairNetworkRecovery(
            repairer: repairer,
            health: PairDiscoveryHealth(),
            now: { clock.date },
            automaticRepairAllowed: { automaticRepair.isEnabled }
        )

        await recovery.receive(announcement)
        var repairCount = await repairer.count()
        XCTAssertEqual(repairCount, 0)

        automaticRepair.isEnabled = true
        clock.advance(seconds: 1)
        await recovery.receive(
            PairDiscoveryAnnouncement(
                sourceIPv4: announcement.sourceIPv4,
                receivedAt: clock.date
            )
        )
        repairCount = await repairer.count()
        XCTAssertEqual(repairCount, 1)
    }

    func testDiscoveryIssuesDegradeActiveModeButNotSystemMode() {
        var active = RuntimeSnapshot.fixture(mode: .snapcast, health: .healthy, issues: [])
        active = PairDiscoverySnapshotPolicy.apply(
            ["Discovery socket is unavailable"],
            to: active
        )
        XCTAssertEqual(active.health, .degraded)
        XCTAssertEqual(active.issues, ["Discovery socket is unavailable"])

        var system = RuntimeSnapshot.fixture(mode: .system, health: .disabled, issues: [])
        system = PairDiscoverySnapshotPolicy.apply(
            ["Discovery socket is unavailable"],
            to: system
        )
        XCTAssertEqual(system.health, .disabled)
        XCTAssertEqual(system.issues, ["Discovery socket is unavailable"])

        var failed = RuntimeSnapshot.fixture(mode: .snapcast, health: .failed, issues: [])
        failed = PairDiscoverySnapshotPolicy.apply(
            ["Discovery socket is unavailable"],
            to: failed
        )
        XCTAssertEqual(failed.health, .failed)
    }

    func testNoCandidateOrAnnouncementReturnsRemoteUnavailable() async {
        let repairer = CountingRepairer(known: nil)
        let recovery = PairNetworkRecovery(
            repairer: repairer,
            health: PairDiscoveryHealth(),
            now: Date.init
        )

        let result = await recovery.prepareForSnapcast(timeout: .milliseconds(20))

        XCTAssertEqual(result.outcome, .remoteUnavailable)
        let repairCount = await repairer.count()
        XCTAssertEqual(repairCount, 0)
    }

    func testWaitingManualRepairUsesNextAnnouncement() async {
        let clock = TestClock(start: 1_700_000_000)
        let candidate = PairDiscoveryAnnouncement(
            sourceIPv4: "192.0.2.11",
            receivedAt: clock.date
        )
        let repairer = CountingRepairer(known: candidate, outcome: .remoteUnavailable)
        let recovery = PairNetworkRecovery(
            repairer: repairer,
            health: PairDiscoveryHealth(),
            now: { clock.date }
        )

        let preparationTask = Task {
            await recovery.prepareForSnapcast(timeout: .seconds(1))
        }
        while await repairer.count() == 0 {
            await Task.yield()
        }
        clock.advance(seconds: 5)
        await recovery.receive(
            PairDiscoveryAnnouncement(
                sourceIPv4: "192.0.2.12",
                receivedAt: clock.date
            )
        )

        let preparation = await preparationTask.value
        XCTAssertEqual(preparation.outcome, .remoteUnavailable)
        let repairCount = await repairer.count()
        XCTAssertEqual(repairCount, 2)
    }

    func testManualPreparationUsesAnnouncementsOutsideSnapcastMode() async {
        let clock = TestClock(start: 1_700_000_000)
        let candidate = PairDiscoveryAnnouncement(
            sourceIPv4: "192.0.2.11",
            receivedAt: clock.date
        )
        let repairer = CountingRepairer(known: candidate, outcome: .remoteUnavailable)
        let automaticRepair = AutomaticRepairFlag()
        let recovery = PairNetworkRecovery(
            repairer: repairer,
            health: PairDiscoveryHealth(),
            now: { clock.date },
            automaticRepairAllowed: { automaticRepair.isEnabled }
        )

        let preparationTask = Task {
            await recovery.prepareForSnapcast(timeout: .seconds(1))
        }
        while await repairer.count() == 0 {
            await Task.yield()
        }
        clock.advance(seconds: 5)
        await recovery.receive(
            PairDiscoveryAnnouncement(
                sourceIPv4: "192.0.2.12",
                receivedAt: clock.date
            )
        )

        let preparation = await preparationTask.value
        XCTAssertEqual(preparation.outcome, .remoteUnavailable)
        let repairCount = await repairer.count()
        XCTAssertEqual(repairCount, 2)
    }

    func testHostKeyMismatchIsRecordedAndClearedAfterSuccessfulRepair() async {
        let clock = TestClock(start: 1_700_000_000)
        let announcement = PairDiscoveryAnnouncement(
            sourceIPv4: "192.0.2.11",
            receivedAt: clock.date
        )
        let repairer = CountingRepairer(known: announcement, outcome: .hostKeyMismatch)
        let health = PairDiscoveryHealth()
        let recovery = PairNetworkRecovery(
            repairer: repairer,
            health: health,
            now: { clock.date }
        )

        await recovery.receive(announcement)
        var issues = await health.issues()
        XCTAssertEqual(
            issues,
            [PairDiscoveryHealthIssue.hostKeyMismatch.rawValue]
        )

        clock.advance(seconds: 5)
        await repairer.updateOutcome(.unchanged)
        await recovery.receive(
            PairDiscoveryAnnouncement(
                sourceIPv4: announcement.sourceIPv4,
                receivedAt: clock.date
            )
        )
        issues = await health.issues()
        XCTAssertTrue(issues.isEmpty)
    }

    func testAnnouncementQueuedAtRepairCompletionIsIgnored() async {
        let clock = TestClock(start: 1_700_000_000)
        let queued = PairDiscoveryAnnouncement(
            sourceIPv4: "192.0.2.11",
            receivedAt: clock.date
        )
        let repairer = CountingRepairer(known: queued, outcome: .sourceAddressChanged)
        let recovery = PairNetworkRecovery(
            repairer: repairer,
            health: PairDiscoveryHealth(),
            now: { clock.date }
        )

        await recovery.receive(queued)
        clock.advance(seconds: 5)
        await recovery.receive(queued)
        var repairCount = await repairer.count()
        XCTAssertEqual(repairCount, 1)

        await recovery.receive(
            PairDiscoveryAnnouncement(
                sourceIPv4: "192.0.2.11",
                receivedAt: clock.date
            )
        )
        repairCount = await repairer.count()
        XCTAssertEqual(repairCount, 2)
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("state"),
            withIntermediateDirectories: true
        )
        return directory
    }

    private func writeRemoteConfiguration(in directory: URL) throws {
        let remote = """
        {"user":"tester","host":"192.0.2.10","helperPath":"/tmp/remote-mode.sh"}
        """
        try Data(remote.utf8).write(
            to: directory.appendingPathComponent("state/remote-control.json")
        )
    }
}

private actor RecordingNetworkRecovery: PairNetworkPreparing {
    private let outcome: PairNetworkOutcome
    private var recordedCalls: [String] = []

    init(outcome: PairNetworkOutcome) {
        self.outcome = outcome
    }

    func prepareForSnapcast(timeout: Duration) async -> PairNetworkPreparation {
        recordedCalls.append("prepare")
        return PairNetworkPreparation(outcome: outcome)
    }

    func calls() -> [String] {
        recordedCalls
    }
}

private actor CountingRepairer: RemoteEndpointRepairing {
    private var repairs = 0
    private let known: PairDiscoveryAnnouncement?
    private var outcome: PairNetworkOutcome

    init(
        known: PairDiscoveryAnnouncement?,
        outcome: PairNetworkOutcome = .remoteUnavailable
    ) {
        self.known = known
        self.outcome = outcome
    }

    func lastKnownAnnouncement(at: Date) async throws -> PairDiscoveryAnnouncement? {
        known
    }

    func repair(using announcement: PairDiscoveryAnnouncement) async throws -> PairNetworkOutcome {
        repairs += 1
        return outcome
    }

    func count() -> Int {
        repairs
    }

    func updateOutcome(_ value: PairNetworkOutcome) {
        outcome = value
    }
}

private actor AdvancingRepairer: RemoteEndpointRepairing {
    private let clock: TestClock
    private var repairs = 0

    init(clock: TestClock) {
        self.clock = clock
    }

    func lastKnownAnnouncement(at: Date) async throws -> PairDiscoveryAnnouncement? {
        nil
    }

    func repair(
        using announcement: PairDiscoveryAnnouncement
    ) async throws -> PairNetworkOutcome {
        repairs += 1
        clock.advance(seconds: 20)
        return .remoteUnavailable
    }

    func count() -> Int {
        repairs
    }
}

private final class AutomaticRepairFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = false

    var isEnabled: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return enabled
        }
        set {
            lock.lock()
            enabled = newValue
            lock.unlock()
        }
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(start: TimeInterval) {
        value = Date(timeIntervalSince1970: start)
    }

    var date: Date {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func advance(seconds: TimeInterval) {
        lock.lock()
        value = value.addingTimeInterval(seconds)
        lock.unlock()
    }
}

private extension RuntimeSnapshot {
    static func fixture(
        mode: AudioMode,
        health: HealthLevel,
        issues: [String]
    ) -> RuntimeSnapshot {
        RuntimeSnapshot(
            protocolVersion: controlProtocolVersion,
            mode: mode,
            health: health,
            services: [],
            channels: [],
            streams: [],
            issues: issues,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }
}

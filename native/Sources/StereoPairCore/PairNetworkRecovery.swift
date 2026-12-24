import Foundation

public struct PairNetworkPreparation: Sendable {
    public let outcome: PairNetworkOutcome

    public init(outcome: PairNetworkOutcome) {
        self.outcome = outcome
    }
}

public protocol PairNetworkPreparing: Sendable {
    func prepareForSnapcast(timeout: Duration) async -> PairNetworkPreparation
}

public enum PairDiscoveryHealthIssue: String, Sendable, CaseIterable {
    case discoverySocketUnavailable = "Discovery socket is unavailable"
    case discoveryConfigurationInvalid = "Discovery configuration is invalid"
    case hostKeyMismatch = "Remote discovery host key does not match"
}

public actor PairDiscoveryHealth {
    private var recordedIssues: Set<PairDiscoveryHealthIssue> = []

    public init() {}

    public func record(_ issue: PairDiscoveryHealthIssue) {
        recordedIssues.insert(issue)
    }

    public func clear(_ issue: PairDiscoveryHealthIssue) {
        recordedIssues.remove(issue)
    }

    public func issues() -> [String] {
        recordedIssues.map(\.rawValue).sorted()
    }
}

public enum PairDiscoverySnapshotPolicy {
    public static func apply(
        _ discoveryIssues: [String],
        to snapshot: RuntimeSnapshot
    ) -> RuntimeSnapshot {
        guard !discoveryIssues.isEmpty else {
            return snapshot
        }
        var result = snapshot
        for issue in discoveryIssues where !result.issues.contains(issue) {
            result.issues.append(issue)
        }
        if result.health == .healthy,
           result.mode == .snapcast || result.mode == .transitioning {
            result.health = .degraded
        }
        return result
    }
}

public actor PairNetworkRecovery: PairNetworkPreparing {
    private struct WaitingPreparation {
        let id: UUID
        let continuation: CheckedContinuation<PairNetworkPreparation, Never>
        let timeoutTask: Task<Void, Never>
    }

    private static let retryInterval: TimeInterval = 5

    private let repairer: any RemoteEndpointRepairing
    private let health: PairDiscoveryHealth
    private let now: @Sendable () -> Date
    private let automaticRepairAllowed: @Sendable () -> Bool

    private var lastAttemptAt: Date?
    private var lastAttemptOutcome: PairNetworkOutcome?
    private var repairInFlight = false
    private var lastSuccessfulRepairCompletion: Date?
    private var waitingPreparation: WaitingPreparation?
    private var deferredAnnouncement: PairDiscoveryAnnouncement?
    private var deferredRepairTask: Task<Void, Never>?

    public init(
        repairer: any RemoteEndpointRepairing,
        health: PairDiscoveryHealth,
        now: @escaping @Sendable () -> Date,
        automaticRepairAllowed: @escaping @Sendable () -> Bool = { true }
    ) {
        self.repairer = repairer
        self.health = health
        self.now = now
        self.automaticRepairAllowed = automaticRepairAllowed
    }

    public func receive(_ announcement: PairDiscoveryAnnouncement) async {
        guard automaticRepairAllowed() || waitingPreparation != nil else {
            return
        }
        if let completedAt = lastSuccessfulRepairCompletion,
           announcement.receivedAt <= completedAt {
            return
        }

        if isCoolingDown {
            guard waitingPreparation != nil else {
                return
            }
            deferredAnnouncement = announcement
            scheduleDeferredRepair()
            return
        }

        let outcome = await repairIfAllowed(using: announcement)
        if let outcome {
            resumeWaitingPreparation(with: outcome)
        }
    }

    public func prepareForSnapcast(
        timeout: Duration
    ) async -> PairNetworkPreparation {
        guard waitingPreparation == nil else {
            return PairNetworkPreparation(outcome: .remoteUnavailable)
        }

        let candidate: PairDiscoveryAnnouncement?
        do {
            candidate = try await repairer.lastKnownAnnouncement(at: now())
        } catch {
            await health.record(.discoveryConfigurationInvalid)
            return PairNetworkPreparation(outcome: .configurationError)
        }
        guard let candidate else {
            return PairNetworkPreparation(outcome: .remoteUnavailable)
        }

        if let recent = recentAttemptOutcome {
            if isSuccessfulOutcome(recent) || isTerminalOutcome(recent) {
                return PairNetworkPreparation(outcome: recent)
            }
            return await waitForAnnouncement(timeout: timeout)
        }

        let outcome = await repairIfAllowed(using: candidate)
            ?? .remoteUnavailable
        if outcome == .remoteUnavailable {
            return await waitForAnnouncement(timeout: timeout)
        }
        return PairNetworkPreparation(outcome: outcome)
    }

    private var isCoolingDown: Bool {
        guard let lastAttemptAt else {
            return false
        }
        return now().timeIntervalSince(lastAttemptAt) < Self.retryInterval
    }

    private var recentAttemptOutcome: PairNetworkOutcome? {
        isCoolingDown ? lastAttemptOutcome : nil
    }

    private func repairIfAllowed(
        using announcement: PairDiscoveryAnnouncement
    ) async -> PairNetworkOutcome? {
        guard !repairInFlight, !isCoolingDown else {
            return nil
        }
        repairInFlight = true
        defer { repairInFlight = false }
        lastAttemptAt = now()

        let outcome: PairNetworkOutcome
        do {
            outcome = try await repairer.repair(using: announcement)
        } catch {
            outcome = .configurationError
        }
        lastAttemptAt = now()
        lastAttemptOutcome = outcome

        if outcome == .hostKeyMismatch {
            await health.record(.hostKeyMismatch)
        } else if isSuccessfulOutcome(outcome) {
            await health.clear(.hostKeyMismatch)
            lastSuccessfulRepairCompletion = now()
        }
        return outcome
    }

    private func waitForAnnouncement(
        timeout: Duration
    ) async -> PairNetworkPreparation {
        let id = UUID()
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let timeoutTask = Task { [weak self] in
                    try? await Task.sleep(for: timeout)
                    guard !Task.isCancelled else {
                        return
                    }
                    await self?.finishWaitingPreparation(
                        id: id,
                        outcome: .remoteUnavailable
                    )
                }
                waitingPreparation = WaitingPreparation(
                    id: id,
                    continuation: continuation,
                    timeoutTask: timeoutTask
                )
            }
        } onCancel: {
            Task { [weak self] in
                await self?.finishWaitingPreparation(
                    id: id,
                    outcome: .remoteUnavailable
                )
            }
        }
        deferredRepairTask?.cancel()
        deferredRepairTask = nil
        deferredAnnouncement = nil
        return result
    }

    private func finishWaitingPreparation(
        id: UUID,
        outcome: PairNetworkOutcome
    ) {
        guard let waiting = waitingPreparation, waiting.id == id else {
            return
        }
        waitingPreparation = nil
        waiting.timeoutTask.cancel()
        waiting.continuation.resume(
            returning: PairNetworkPreparation(outcome: outcome)
        )
    }

    private func resumeWaitingPreparation(with outcome: PairNetworkOutcome) {
        guard let waiting = waitingPreparation else {
            return
        }
        waitingPreparation = nil
        waiting.timeoutTask.cancel()
        waiting.continuation.resume(
            returning: PairNetworkPreparation(outcome: outcome)
        )
    }

    private func scheduleDeferredRepair() {
        guard deferredRepairTask == nil, let lastAttemptAt else {
            return
        }
        let deadline = lastAttemptAt.addingTimeInterval(Self.retryInterval)
        let delay = max(0, deadline.timeIntervalSince(now()))
        deferredRepairTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else {
                return
            }
            await self?.attemptDeferredRepair()
        }
    }

    private func attemptDeferredRepair() async {
        deferredRepairTask = nil
        guard waitingPreparation != nil,
              let announcement = deferredAnnouncement,
              !isCoolingDown else {
            return
        }
        deferredAnnouncement = nil
        let outcome = await repairIfAllowed(using: announcement)
        if let outcome {
            resumeWaitingPreparation(with: outcome)
        }
    }

    private func isSuccessfulOutcome(_ outcome: PairNetworkOutcome) -> Bool {
        switch outcome {
        case .unchanged, .migrated, .sourceAddressChanged, .remoteAddressChanged:
            true
        default:
            false
        }
    }

    private func isTerminalOutcome(_ outcome: PairNetworkOutcome) -> Bool {
        switch outcome {
        case .pairAuthenticationFailed, .hostKeyMismatch, .configurationError,
             .networkPermissionDenied:
            true
        default:
            false
        }
    }
}

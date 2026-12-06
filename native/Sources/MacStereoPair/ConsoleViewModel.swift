import Foundation
import StereoPairCore

enum ConsolePollingPolicy {
    static let visibleInterval: Duration = .milliseconds(250)
    static let hiddenInterval: Duration = .seconds(1)

    static func snapshotInterval(consoleVisible: Bool) -> Duration {
        consoleVisible ? visibleInterval : hiddenInterval
    }
}

@MainActor
final class ConsoleViewModel: ObservableObject {
    @Published var snapshot: RuntimeSnapshot?
    @Published var isWorking = false
    @Published var message: String?
    @Published var messageLocalizationKey: String?
    @Published private(set) var isRefreshingHardwareVolume = false
    @Published private(set) var isRestartingServices = false
    @Published private(set) var connectionState: AgentConnectionState = .failed
    @Published private(set) var isVolumeInteractionActive = false
    let menuBar = MenuBarStatus()
    let liveChannels = LiveChannelsStatus()

    private let transport: any ControlTransport
    private var pollingTask: Task<Void, Never>?
    private var refreshGeneration = 0
    private var volumeInteractionCount = 0
    private var consoleVisible = true

    init(transport: (any ControlTransport)? = nil) {
        self.transport = transport ?? UnixControlTransport(
            socketURL: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Snapcast/run/control.sock")
        )
    }

    var left: ChannelStatus? { snapshot?.channels.first { $0.streamId == "LeftAudio" } }
    var right: ChannelStatus? { snapshot?.channels.first { $0.streamId == "RightAudio" } }
    var masterVolume: Int {
        guard let snapshot, !snapshot.channels.isEmpty else { return 0 }
        return snapshot.channels.reduce(0) { $0 + $1.volume } / snapshot.channels.count
    }
    var isSnapcast: Bool { snapshot?.mode == .snapcast }
    var healthy: Bool { snapshot?.health == .healthy }
    var canChangeMode: Bool { !isWorking && snapshot?.mode != .transitioning }
    var canRestartServices: Bool { !isWorking && snapshot?.mode == .snapcast }
    var showsTransition: Bool { isWorking || snapshot?.mode == .transitioning }
    var showsWarning: Bool {
        guard let snapshot else { return true }
        return snapshot.health == .degraded ||
            snapshot.health == .failed ||
            !snapshot.issues.isEmpty
    }
    var showsChannelControls: Bool { true }

    func hardwareVolume(side: String) -> HardwareVolumeStatus? {
        snapshot?.hardwareVolumes.first { $0.side == side }
    }

    func start() async {
        guard pollingTask == nil else { return }
        pollingTask = Task {
            while !Task.isCancelled {
                await refreshIfIdleForPolling()
                try? await Task.sleep(for: ConsolePollingPolicy.snapshotInterval(
                    consoleVisible: consoleVisible
                ))
            }
        }
    }

    func setConsoleVisible(_ visible: Bool) {
        let becameVisible = visible && !consoleVisible
        consoleVisible = visible
        if becameVisible {
            Task { await refresh() }
        }
    }

    func beginVolumeInteraction() {
        volumeInteractionCount += 1
        isVolumeInteractionActive = true
    }

    func endVolumeInteraction() {
        volumeInteractionCount = max(0, volumeInteractionCount - 1)
        isVolumeInteractionActive = volumeInteractionCount > 0
    }

    func refreshIfIdleForPolling() async {
        guard volumeInteractionCount == 0 else { return }
        await refresh()
    }

    func refresh() async {
        refreshGeneration &+= 1
        let generation = refreshGeneration
        do {
            let event = try await transport.request(.snapshot(requestId: UUID().uuidString))
            guard generation == refreshGeneration else { return }
            if case .snapshot(let value) = event {
                apply(snapshot: value)
                connectionState = .connected
                updateMenuBarStatus()
                message = nil
                messageLocalizationKey = nil
            }
        } catch {
            guard generation == refreshGeneration else { return }
            connectionState = .failed
            updateMenuBarStatus()
            message = error.localizedDescription
            messageLocalizationKey = nil
        }
    }

    func apply(snapshot value: RuntimeSnapshot) {
        liveChannels.update(channels: value.channels)

        if let current = snapshot {
            guard !Self.controlEquivalence(current, value) else { return }
        }
        snapshot = value
        updateMenuBarStatus()
    }

    func setMode(_ mode: AudioMode) async {
        guard canChangeMode else { return }
        isWorking = true
        updateMenuBarStatus()
        defer {
            isWorking = false
            updateMenuBarStatus()
        }
        var pendingMessage: String?
        var pendingKey: String?
        do {
            let event = try await transport.request(
                .setAudioMode(requestId: UUID().uuidString, audioMode: mode)
            )
            if case .error(_, let error) = event {
                pendingMessage = error
            } else if case .modeChanged(_, let result) = event {
                pendingMessage = result.remoteWarning
                pendingKey = Self.networkLocalizationKey(
                    for: result.networkOutcome
                )
            }
        } catch {
            pendingMessage = error.localizedDescription
        }
        await refresh()
        guard connectionState != .failed else {
            messageLocalizationKey = nil
            return
        }
        message = pendingMessage
        messageLocalizationKey = pendingKey
    }

    func restartServices() async {
        guard canRestartServices else { return }
        isWorking = true
        isRestartingServices = true
        message = nil
        updateMenuBarStatus()
        defer {
            isRestartingServices = false
            isWorking = false
            updateMenuBarStatus()
        }

        do {
            let event = try await transport.request(
                .restartPair(requestId: UUID().uuidString)
            )
            var agentError: String?
            var warning: String?
            switch event {
            case .modeChanged(_, let result):
                warning = result.remoteWarning
            case .error(_, let error):
                agentError = error
            default:
                agentError = "The Agent returned an unexpected restart response."
            }
            await refresh()
            if connectionState == .connected {
                message = agentError ?? warning
            }
        } catch {
            connectionState = .failed
            updateMenuBarStatus()
            message = error.localizedDescription
        }
    }

    func setVolume(_ side: ChannelStatus, percent: Int) async {
        do {
            _ = try await transport.request(.setClientVolume(
                requestId: UUID().uuidString,
                clientId: side.clientId,
                percent: percent
            ))
            await refresh()
        } catch {
            connectionState = .failed
            updateMenuBarStatus()
            message = error.localizedDescription
        }
    }

    func setMaster(_ percent: Int) async {
        let current = masterVolume
        let delta = percent - current
        let leftTarget = left.map { min(100, max(0, $0.volume + delta)) }
        let rightTarget = right.map { min(100, max(0, $0.volume + delta)) }
        do {
            if let left, let leftTarget {
                _ = try await transport.request(.setClientVolume(
                    requestId: UUID().uuidString,
                    clientId: left.clientId,
                    percent: leftTarget
                ))
            }
            if let right, let rightTarget {
                _ = try await transport.request(.setClientVolume(
                    requestId: UUID().uuidString,
                    clientId: right.clientId,
                    percent: rightTarget
                ))
            }
            await refresh()
        } catch {
            connectionState = .failed
            updateMenuBarStatus()
            message = error.localizedDescription
        }
    }

    func setLatency(_ side: ChannelStatus, milliseconds: Int) async {
        do {
            _ = try await transport.request(.setClientLatency(
                requestId: UUID().uuidString,
                clientId: side.clientId,
                milliseconds: min(500, max(0, milliseconds))
            ))
            await refresh()
        } catch {
            connectionState = .failed
            updateMenuBarStatus()
            message = error.localizedDescription
        }
    }

    func setMute(_ side: ChannelStatus, muted: Bool) async {
        do {
            _ = try await transport.request(.setClientMute(
                requestId: UUID().uuidString,
                clientId: side.clientId,
                muted: muted
            ))
            await refresh()
        } catch {
            connectionState = .failed
            updateMenuBarStatus()
            message = error.localizedDescription
        }
    }

    func refreshHardwareVolumes() async {
        guard !isRefreshingHardwareVolume else { return }
        isRefreshingHardwareVolume = true
        defer { isRefreshingHardwareVolume = false }
        do {
            let event = try await transport.request(
                .refreshHardwareVolume(requestId: UUID().uuidString)
            )
            if case .error(_, let error) = event {
                message = error
                return
            }
            await refresh()
        } catch {
            connectionState = .failed
            updateMenuBarStatus()
            message = error.localizedDescription
        }
    }

    func exportDiagnostics(redacted: Bool = true) async -> String? {
        do {
            let event = try await transport.request(.exportDiagnostics(
                requestId: UUID().uuidString,
                redacted: redacted
            ))
            switch event {
            case .diagnostics(_, let json):
                return json
            case .error(_, let message):
                self.message = message
            default:
                message = "The Agent returned an unexpected diagnostics response."
            }
        } catch {
            connectionState = .failed
            updateMenuBarStatus()
            message = error.localizedDescription
        }
        return nil
    }

    func restartService(id: String) async {
        do {
            let event = try await transport.request(.restartService(
                requestId: UUID().uuidString,
                serviceId: id
            ))
            if case .error(_, let message) = event {
                self.message = message
            } else {
                await refresh()
            }
        } catch {
            connectionState = .failed
            updateMenuBarStatus()
            message = error.localizedDescription
        }
    }

    func displayedMessage(language: AppLanguage) -> String? {
        if let message {
            return message
        }
        if let messageLocalizationKey {
            return language.text(messageLocalizationKey)
        }
        return nil
    }

    private static func networkLocalizationKey(
        for outcome: PairNetworkOutcome?
    ) -> String? {
        switch outcome {
        case .migrated:
            "network.migrated"
        case .sourceAddressChanged:
            "network.sourceAddressChanged"
        case .remoteAddressChanged:
            "network.remoteAddressChanged"
        case .remoteUnavailable:
            "network.remoteUnavailable"
        case .pairAuthenticationFailed:
            "network.authenticationFailed"
        case .hostKeyMismatch:
            "network.hostKeyMismatch"
        case .configurationError:
            "network.configurationError"
        case .networkPermissionDenied:
            "network.permissionDenied"
        case .unchanged, nil:
            nil
        }
    }

    private func updateMenuBarStatus() {
        menuBar.update(
            snapshot: snapshot,
            isWorking: isWorking,
            isConnected: connectionState == .connected
        )
    }

    private static func controlEquivalence(
        _ lhs: RuntimeSnapshot,
        _ rhs: RuntimeSnapshot
    ) -> Bool {
        var normalizedLHS = lhs
        var normalizedRHS = rhs
        normalizedLHS.updatedAt = .distantPast
        normalizedRHS.updatedAt = .distantPast
        for index in normalizedLHS.channels.indices {
            normalizedLHS.channels[index].peakDb = nil
            normalizedLHS.channels[index].rmsDb = nil
            normalizedLHS.channels[index].clipped = false
        }
        for index in normalizedRHS.channels.indices {
            normalizedRHS.channels[index].peakDb = nil
            normalizedRHS.channels[index].rmsDb = nil
            normalizedRHS.channels[index].clipped = false
        }
        return normalizedLHS == normalizedRHS
    }
}

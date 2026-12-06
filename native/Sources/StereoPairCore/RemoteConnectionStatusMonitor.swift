import Foundation

public enum RemoteConnectionPhase: Equatable, Sendable {
    case disconnected
    case connected
}

public final class RemoteConnectionStatusMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var currentPhase: RemoteConnectionPhase = .disconnected
    private var heartbeatAt: Date?

    public init() {}

    @discardableResult
    public func consume(_ datagram: Data, at: Date) -> Bool {
        switch datagram {
        case Data("DISCONNECTED\n".utf8):
            lock.lock()
            currentPhase = .disconnected
            heartbeatAt = nil
            lock.unlock()
            return true
        case Data("CONNECTED\n".utf8), Data("HEARTBEAT\n".utf8):
            lock.lock()
            currentPhase = .connected
            heartbeatAt = at
            lock.unlock()
            return true
        default:
            return false
        }
    }

    public func phase(at date: Date) -> RemoteConnectionPhase {
        lock.lock()
        defer { lock.unlock() }

        guard currentPhase == .connected,
              let heartbeatAt,
              date.timeIntervalSince(heartbeatAt) < 3 else {
            return .disconnected
        }
        return .connected
    }
}

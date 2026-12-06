import Darwin
import Foundation
import Security

public enum PairDiscoveryBroadcastError: Error, Equatable {
    case randomnessUnavailable
    case socketUnavailable
    case interfaceEnumerationFailed
}

public protocol PairDiscoveryBroadcasting: Sendable {
    func send(_ packet: Data) throws
}

public struct PairDiscoveryBroadcaster: PairDiscoveryBroadcasting {
    public static let port: UInt16 = 47824

    public init() {}

    public func send(_ packet: Data) throws {
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else {
            throw PairDiscoveryBroadcastError.socketUnavailable
        }
        defer { close(descriptor) }

        var enabled: Int32 = 1
        guard setsockopt(
            descriptor,
            SOL_SOCKET,
            SO_BROADCAST,
            &enabled,
            socklen_t(MemoryLayout.size(ofValue: enabled))
        ) == 0 else {
            throw PairDiscoveryBroadcastError.socketUnavailable
        }

        var firstError: Int32?
        var sentAnyPacket = false
        for destination in try broadcastDestinations() {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = Self.port.bigEndian
            address.sin_addr = in_addr(s_addr: destination.bigEndian)

            let result = packet.withUnsafeBytes { bytes in
                withUnsafePointer(to: &address) { addressPointer in
                    addressPointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                        sendto(
                            descriptor,
                            bytes.baseAddress,
                            bytes.count,
                            0,
                            socketAddress,
                            socklen_t(MemoryLayout<sockaddr_in>.size)
                        )
                    }
                }
            }

            if result >= 0 {
                sentAnyPacket = true
            } else if errno != ENETUNREACH {
                firstError = errno
            }
        }

        if !sentAnyPacket, firstError != nil {
            throw PairDiscoveryBroadcastError.socketUnavailable
        }
    }

    private func broadcastDestinations() throws -> [UInt32] {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0 else {
            throw PairDiscoveryBroadcastError.interfaceEnumerationFailed
        }
        defer { freeifaddrs(interfaces) }

        var destinations = Set<UInt32>()
        var current = interfaces
        while let interface = current {
            defer { current = interface.pointee.ifa_next }

            let flags = Int32(interface.pointee.ifa_flags)
            let requiredFlags = IFF_UP | IFF_BROADCAST
            guard flags & requiredFlags == requiredFlags,
                  flags & IFF_LOOPBACK == 0,
                  let address = interface.pointee.ifa_addr,
                  address.pointee.sa_family == sa_family_t(AF_INET),
                  let netmask = interface.pointee.ifa_netmask else {
                continue
            }

            let interfaceAddress = address.withMemoryRebound(
                to: sockaddr_in.self,
                capacity: 1
            ) { $0.pointee.sin_addr.s_addr }
            let interfaceNetmask = netmask.withMemoryRebound(
                to: sockaddr_in.self,
                capacity: 1
            ) { $0.pointee.sin_addr.s_addr }

            let hostAddress = UInt32(bigEndian: interfaceAddress)
            let hostNetmask = UInt32(bigEndian: interfaceNetmask)
            guard hostAddress != INADDR_ANY,
                  hostAddress & 0xffff_0000 != 0xa9fe_0000 else {
                continue
            }
            destinations.insert(hostAddress | ~hostNetmask)
        }
        destinations.insert(INADDR_BROADCAST)
        return Array(destinations)
    }
}

public actor RemoteDiscoveryEngine {
    private let credentials: PairDiscoveryCredentials
    private let monitor: RemoteConnectionStatusMonitor
    private let broadcaster: any PairDiscoveryBroadcasting
    private let now: @Sendable () -> Date
    private let disconnectDelay: TimeInterval
    private let interval: TimeInterval
    private let jitter: @Sendable () -> TimeInterval
    private let authenticator: PairDiscoveryAuthenticator

    private var disconnectedSince: Date?
    private var nextSendAt: Date?

    public init(
        credentials: PairDiscoveryCredentials,
        monitor: RemoteConnectionStatusMonitor,
        broadcaster: any PairDiscoveryBroadcasting,
        now: @escaping @Sendable () -> Date,
        disconnectDelay: TimeInterval = 1,
        interval: TimeInterval = 1,
        jitter: @escaping @Sendable () -> TimeInterval = {
            Double.random(in: 0...0.1)
        }
    ) {
        self.credentials = credentials
        self.monitor = monitor
        self.broadcaster = broadcaster
        self.now = now
        self.disconnectDelay = disconnectDelay
        self.interval = interval
        self.jitter = jitter
        authenticator = try! PairDiscoveryAuthenticator(secret: credentials.secret)
    }

    public func tick() throws -> Bool {
        let current = now()
        guard monitor.phase(at: current) == .disconnected else {
            disconnectedSince = nil
            nextSendAt = nil
            return false
        }

        if disconnectedSince == nil {
            disconnectedSince = current
        }
        guard let disconnectedSince,
              current.timeIntervalSince(disconnectedSince) >= disconnectDelay else {
            return false
        }
        if let nextSendAt, current < nextSendAt {
            return false
        }

        let timestamp = UInt64(max(
            0,
            (current.timeIntervalSince1970 * 1_000).rounded(.down)
        ))
        let packet = PairDiscoveryPacket(
            timestampMilliseconds: timestamp,
            nonce: try Self.randomNonce()
        )
        try broadcaster.send(
            authenticator.seal(pairID: credentials.pairID, packet: packet)
        )
        nextSendAt = current.addingTimeInterval(
            max(0, interval) + max(0, jitter())
        )
        return true
    }

    private static func randomNonce() throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw PairDiscoveryBroadcastError.randomnessUnavailable
        }
        return Data(bytes)
    }
}

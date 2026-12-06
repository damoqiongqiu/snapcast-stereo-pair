import Darwin
import Foundation

public struct PairDiscoveryAnnouncement: Sendable {
    public let sourceIPv4: String
    public let receivedAt: Date

    public init(sourceIPv4: String, receivedAt: Date) {
        self.sourceIPv4 = sourceIPv4
        self.receivedAt = receivedAt
    }
}

public typealias PairDiscoveryAnnouncementHandler =
    @Sendable (PairDiscoveryAnnouncement) async -> Void

public enum PairDiscoveryListenerError: Error, Equatable {
    case socketCreate(Int32)
    case socketConfiguration(Int32)
    case socketBind(Int32)
    case receiveFailed(Int32)
    case receiveTimedOut
}

public protocol PairDiscoverySocket: Sendable {
    func receive() throws -> (data: Data, sourceIPv4: String)
    func close()
}

public final class SystemPairDiscoverySocket: PairDiscoverySocket, @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32

    public init(port: UInt16) throws {
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else {
            throw PairDiscoveryListenerError.socketCreate(errno)
        }
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw PairDiscoveryListenerError.socketConfiguration(code)
        }

        var enabled: Int32 = 1
        guard setsockopt(
            descriptor,
            SOL_SOCKET,
            SO_REUSEADDR,
            &enabled,
            socklen_t(MemoryLayout.size(ofValue: enabled))
        ) == 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw PairDiscoveryListenerError.socketConfiguration(code)
        }

        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        guard setsockopt(
            descriptor,
            SOL_SOCKET,
            SO_RCVTIMEO,
            &timeout,
            socklen_t(MemoryLayout.size(ofValue: timeout))
        ) == 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw PairDiscoveryListenerError.socketConfiguration(code)
        }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: INADDR_ANY)
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw PairDiscoveryListenerError.socketBind(code)
        }
        self.descriptor = descriptor
    }

    public func receive() throws -> (data: Data, sourceIPv4: String) {
        lock.lock()
        let descriptor = descriptor
        lock.unlock()
        guard descriptor >= 0 else {
            throw PairDiscoveryListenerError.receiveFailed(EBADF)
        }

        while true {
            var buffer = [UInt8](repeating: 0, count: 2_048)
            var sender = sockaddr_in()
            var senderLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let received = withUnsafeMutablePointer(to: &sender) { senderPointer in
                senderPointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(
                        descriptor,
                        &buffer,
                        buffer.count,
                        0,
                        $0,
                        &senderLength
                    )
                }
            }

            if received >= 0 {
                var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                let rendered = text.withUnsafeMutableBufferPointer { output in
                    inet_ntop(
                        AF_INET,
                        &sender.sin_addr,
                        output.baseAddress,
                        socklen_t(output.count)
                    )
                }
                guard rendered != nil else {
                    throw PairDiscoveryListenerError.receiveFailed(EINVAL)
                }
                let source = String(
                    decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) },
                    as: UTF8.self
                )
                return (Data(buffer.prefix(received)), source)
            }

            switch errno {
            case EINTR:
                continue
            case EAGAIN, EWOULDBLOCK:
                throw PairDiscoveryListenerError.receiveTimedOut
            case let code:
                throw PairDiscoveryListenerError.receiveFailed(code)
            }
        }
    }

    public func close() {
        lock.lock()
        let descriptor = descriptor
        self.descriptor = -1
        lock.unlock()
        if descriptor >= 0 {
            Darwin.close(descriptor)
        }
    }
}

public actor PairDiscoveryListener {
    private let socket: any PairDiscoverySocket
    private let credentials: PairDiscoveryCredentials
    private let onAnnouncement: PairDiscoveryAnnouncementHandler
    private let now: @Sendable () -> Date
    private let authenticator: PairDiscoveryAuthenticator

    private var receiveTask: Task<Void, Never>?
    private var replayCache = PairDiscoveryReplayCache()

    public init(
        socket: any PairDiscoverySocket,
        credentials: PairDiscoveryCredentials,
        onAnnouncement: @escaping PairDiscoveryAnnouncementHandler,
        now: @escaping @Sendable () -> Date
    ) {
        self.socket = socket
        self.credentials = credentials
        self.onAnnouncement = onAnnouncement
        self.now = now
        authenticator = try! PairDiscoveryAuthenticator(secret: credentials.secret)
    }

    public func start() async throws {
        guard receiveTask == nil else {
            return
        }
        receiveTask = Task.detached(priority: .utility) { [weak self, socket] in
            guard let self else {
                return
            }
            while !Task.isCancelled {
                do {
                    let datagram = try socket.receive()
                    await self.handleForTesting(
                        datagram.data,
                        source: datagram.sourceIPv4
                    )
                } catch PairDiscoveryListenerError.receiveTimedOut {
                    continue
                } catch {
                    return
                }
            }
        }
    }

    public func stop() async {
        guard let receiveTask else {
            socket.close()
            return
        }
        receiveTask.cancel()
        await receiveTask.value
        self.receiveTask = nil
        socket.close()
    }

    func handleForTesting(_ data: Data, source: String) async {
        guard isUsableSourceIPv4(source) else {
            return
        }
        let receivedAt = now()
        let milliseconds = UInt64(max(
            0,
            (receivedAt.timeIntervalSince1970 * 1_000).rounded(.down)
        ))
        guard let packet = try? authenticator.open(
            data,
            pairID: credentials.pairID,
            nowMilliseconds: milliseconds
        ), replayCache.accept(nonce: packet.nonce, at: receivedAt) else {
            return
        }
        await onAnnouncement(
            PairDiscoveryAnnouncement(
                sourceIPv4: source,
                receivedAt: receivedAt
            )
        )
    }
}

func isUsableSourceIPv4(_ source: String) -> Bool {
    var address = in_addr()
    guard source.withCString({
        inet_pton(AF_INET, $0, &address)
    }) == 1 else {
        return false
    }

    let host = UInt32(bigEndian: address.s_addr)
    if host & 0xff00_0000 == 0 {
        return false
    }
    if host & 0xff00_0000 == 0x7f00_0000 {
        return false
    }
    if host & 0xf000_0000 == 0xe000_0000 {
        return false
    }
    if host & 0xffff_0000 == 0xa9fe_0000 {
        return false
    }
    if host & 0xf000_0000 == 0xf000_0000 {
        return false
    }
    return true
}

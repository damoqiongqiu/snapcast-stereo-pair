import Darwin
import Foundation
import StereoPairCore

private enum RemoteDiscoveryError: Error {
    case configuration
    case socket
    case statusQueryFailed
}

private let statusRequest = Data("STATUS\n".utf8)
private let connectedResponse = Data("CONNECTED\n".utf8)
private let disconnectedResponse = Data("DISCONNECTED\n".utf8)

private func unixAddress(path: String) throws -> sockaddr_un {
    var address = sockaddr_un()
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    address.sun_family = sa_family_t(AF_UNIX)
    guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else {
        throw RemoteDiscoveryError.configuration
    }
    path.withCString { source in
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            destination.copyMemory(from: UnsafeRawBufferPointer(
                start: source,
                count: path.utf8.count + 1
            ))
        }
    }
    return address
}

private func makeNonblockingUnixDatagramSocket() throws -> Int32 {
    let descriptor = socket(AF_UNIX, SOCK_DGRAM, 0)
    guard descriptor >= 0 else {
        throw RemoteDiscoveryError.socket
    }
    guard fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0,
          fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
        close(descriptor)
        throw RemoteDiscoveryError.socket
    }
    return descriptor
}

private func bindStatusSocket(at path: String) throws -> Int32 {
    let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
    try FileManager.default.createDirectory(
        at: parent,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
    )
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o700],
        ofItemAtPath: parent.path
    )

    var information = stat()
    if lstat(path, &information) == 0 {
        guard information.st_mode & mode_t(S_IFMT) == mode_t(S_IFSOCK) else {
            throw RemoteDiscoveryError.socket
        }
        guard unlink(path) == 0 else {
            throw RemoteDiscoveryError.socket
        }
    } else if errno != ENOENT {
        throw RemoteDiscoveryError.socket
    }

    let descriptor = try makeNonblockingUnixDatagramSocket()
    var address = try unixAddress(path: path)
    let result = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(
                descriptor,
                $0,
                socklen_t(MemoryLayout<sockaddr_un>.size)
            )
        }
    }
    guard result == 0, chmod(path, 0o600) == 0 else {
        close(descriptor)
        unlink(path)
        throw RemoteDiscoveryError.socket
    }
    return descriptor
}

private func makeStatusQueryDirectory() throws -> URL {
    var template = Array("/tmp/snapcast-discovery-status.XXXXXX".utf8CString)
    let path: String? = template.withUnsafeMutableBufferPointer { buffer in
        guard let created = mkdtemp(buffer.baseAddress) else {
            return nil
        }
        return String(cString: created)
    }
    guard let path else {
        throw RemoteDiscoveryError.statusQueryFailed
    }
    return URL(fileURLWithPath: path, isDirectory: true)
}

private func receiveAndRespond(
    socket descriptor: Int32,
    monitor: RemoteConnectionStatusMonitor,
    now: Date
) {
    var buffer = [UInt8](repeating: 0, count: 1_024)
    while true {
        var sender = sockaddr_un()
        var senderLength = socklen_t(MemoryLayout<sockaddr_un>.size)
        let received = withUnsafeMutablePointer(to: &sender) { senderPointer in
            senderPointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                recvfrom(
                    descriptor,
                    &buffer,
                    buffer.count,
                    0,
                    socketAddress,
                    &senderLength
                )
            }
        }
        if received < 0 {
            if errno == EAGAIN || errno == EWOULDBLOCK {
                return
            }
            if errno == EINTR {
                continue
            }
            return
        }

        let datagram = Data(buffer.prefix(received))
        if datagram == statusRequest {
            let response = monitor.phase(at: now) == .connected
                ? connectedResponse
                : disconnectedResponse
            _ = response.withUnsafeBytes { bytes in
                withUnsafePointer(to: &sender) { senderPointer in
                    senderPointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(
                            descriptor,
                            bytes.baseAddress,
                            bytes.count,
                            0,
                            $0,
                            senderLength
                        )
                    }
                }
            }
        } else {
            _ = monitor.consume(datagram, at: now)
        }
    }
}

private func runDaemon(
    stateDirectory: URL,
    statusSocketPath: String
) throws {
    let credentials = try PairDiscoveryCredentials.load(from: stateDirectory)
    let monitor = RemoteConnectionStatusMonitor()
    let engine = RemoteDiscoveryEngine(
        credentials: credentials,
        monitor: monitor,
        broadcaster: PairDiscoveryBroadcaster(),
        now: Date.init
    )
    let descriptor = try bindStatusSocket(at: statusSocketPath)

    signal(SIGTERM, SIG_IGN)
    let signalSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    signalSource.setEventHandler {
        close(descriptor)
        unlink(statusSocketPath)
        exit(0)
    }
    signalSource.resume()

    let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
    timer.schedule(
        deadline: .now(),
        repeating: .milliseconds(250),
        leeway: .milliseconds(50)
    )
    timer.setEventHandler {
        let now = Date()
        receiveAndRespond(socket: descriptor, monitor: monitor, now: now)
        Task {
            do {
                _ = try await engine.tick()
            } catch {
                FileHandle.standardError.write(Data("Discovery broadcast failed\n".utf8))
            }
        }
    }
    timer.resume()
    dispatchMain()
}

private func queryStatus(socketPath: String) throws {
    let temporaryDirectory = try makeStatusQueryDirectory()
    let temporaryPath = temporaryDirectory.appendingPathComponent("status.sock").path
    let descriptor = try makeNonblockingUnixDatagramSocket()
    defer {
        close(descriptor)
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    var localAddress = try unixAddress(path: temporaryPath)
    let bindResult = withUnsafePointer(to: &localAddress) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard bindResult == 0, chmod(temporaryPath, 0o600) == 0 else {
        throw RemoteDiscoveryError.statusQueryFailed
    }

    var remoteAddress = try unixAddress(path: socketPath)
    let sent = statusRequest.withUnsafeBytes { bytes in
        withUnsafePointer(to: &remoteAddress) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(
                    descriptor,
                    bytes.baseAddress,
                    bytes.count,
                    0,
                    $0,
                    socklen_t(MemoryLayout<sockaddr_un>.size)
                )
            }
        }
    }
    guard sent == statusRequest.count else {
        throw RemoteDiscoveryError.statusQueryFailed
    }

    var pollDescriptor = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
    guard poll(&pollDescriptor, 1, 2_000) == 1,
          pollDescriptor.revents & Int16(POLLIN) != 0 else {
        throw RemoteDiscoveryError.statusQueryFailed
    }

    var response = [UInt8](repeating: 0, count: 64)
    let received = recv(descriptor, &response, response.count, 0)
    guard received > 0 else {
        throw RemoteDiscoveryError.statusQueryFailed
    }
    switch Data(response.prefix(received)) {
    case connectedResponse:
        print("connected")
    case disconnectedResponse:
        print("disconnected")
    default:
        throw RemoteDiscoveryError.statusQueryFailed
    }
}

do {
    let arguments = CommandLine.arguments
    if arguments.count == 4,
       arguments[1] == "--status",
       arguments[2] == "--socket" {
        try queryStatus(socketPath: arguments[3])
        exit(0)
    }

    let environment = ProcessInfo.processInfo.environment
    guard let statePath = environment["SNAPCAST_STATE_DIR"],
          let statusSocketPath = environment["SNAPCAST_CONNECTION_STATUS_SOCKET"] else {
        throw RemoteDiscoveryError.configuration
    }
    try runDaemon(
        stateDirectory: URL(fileURLWithPath: statePath),
        statusSocketPath: statusSocketPath
    )
} catch {
    FileHandle.standardError.write(Data("Remote discovery failed\n".utf8))
    exit(1)
}

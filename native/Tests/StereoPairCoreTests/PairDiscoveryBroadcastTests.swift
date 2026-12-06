import Foundation
import XCTest
@testable import StereoPairCore

final class PairDiscoveryBroadcastTests: XCTestCase {
    func testPublishesOnlyWhenDisconnectedAndCadenceIsOneSecond() async throws {
        let recorder = RecordingBroadcaster()
        let clock = TestClock(start: 1_700_000_000)
        let monitor = RemoteConnectionStatusMonitor()
        let engine = RemoteDiscoveryEngine(
            credentials: try credentials,
            monitor: monitor,
            broadcaster: recorder,
            now: { clock.date },
            disconnectDelay: 1,
            interval: 1,
            jitter: { 0 }
        )

        _ = try await engine.tick()
        let countBeforeDisconnect = recorder.count()
        XCTAssertEqual(countBeforeDisconnect, 0)
        monitor.consume(Data("DISCONNECTED\n".utf8), at: clock.date)
        clock.advance(seconds: 1)
        _ = try await engine.tick()
        clock.advance(seconds: 1)
        _ = try await engine.tick()
        let countWhileDisconnected = recorder.count()
        XCTAssertEqual(countWhileDisconnected, 2)
        monitor.consume(Data("CONNECTED\n".utf8), at: clock.date)
        _ = try await engine.tick()
        clock.advance(seconds: 1)
        _ = try await engine.tick()
        let countAfterReconnect = recorder.count()
        XCTAssertEqual(countAfterReconnect, 2)
    }

    func testDisconnectDelayRestartsAfterReconnect() async throws {
        let recorder = RecordingBroadcaster()
        let clock = TestClock(start: 1_700_000_000)
        let monitor = RemoteConnectionStatusMonitor()
        let engine = RemoteDiscoveryEngine(
            credentials: try credentials,
            monitor: monitor,
            broadcaster: recorder,
            now: { clock.date },
            disconnectDelay: 1,
            interval: 1,
            jitter: { 0 }
        )

        _ = try await engine.tick()
        monitor.consume(Data("CONNECTED\n".utf8), at: clock.date)
        clock.advance(seconds: 0.5)
        _ = try await engine.tick()
        monitor.consume(Data("DISCONNECTED\n".utf8), at: clock.date)
        _ = try await engine.tick()
        let countBeforeDelayExpires = recorder.count()
        XCTAssertEqual(countBeforeDelayExpires, 0)
        clock.advance(seconds: 1)
        _ = try await engine.tick()
        let countAfterDelayExpires = recorder.count()
        XCTAssertEqual(countAfterDelayExpires, 1)
    }

    func testPacketsAuthenticateAndUseFreshNonces() async throws {
        let recorder = RecordingBroadcaster()
        let clock = TestClock(start: 1_700_000_000)
        let monitor = RemoteConnectionStatusMonitor()
        let engine = RemoteDiscoveryEngine(
            credentials: try credentials,
            monitor: monitor,
            broadcaster: recorder,
            now: { clock.date },
            disconnectDelay: 1,
            interval: 1,
            jitter: { 0 }
        )
        let authenticator = try PairDiscoveryAuthenticator(secret: credentials.secret)

        _ = try await engine.tick()
        clock.advance(seconds: 1)
        _ = try await engine.tick()
        clock.advance(seconds: 1)
        _ = try await engine.tick()

        let packets = recorder.packets()
        XCTAssertEqual(packets.count, 2)
        let opened = try packets.map {
            try authenticator.open(
                $0,
                pairID: credentials.pairID,
                nowMilliseconds: 1_700_000_001_000
            )
        }
        XCTAssertNotEqual(opened[0].nonce, opened[1].nonce)
        XCTAssertTrue(opened.allSatisfy { $0.nonce.count == 16 })
    }

    private var credentials: PairDiscoveryCredentials {
        get throws {
            try PairDiscoveryCredentials(
                pairID: Data(repeating: 9, count: 16),
                secret: Data(repeating: 7, count: 32)
            )
        }
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(start: TimeInterval) {
        current = Date(timeIntervalSince1970: start)
    }

    var date: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

private final class RecordingBroadcaster: PairDiscoveryBroadcasting, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedPackets: [Data] = []

    func send(_ packet: Data) throws {
        lock.lock()
        recordedPackets.append(packet)
        lock.unlock()
    }

    func count() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return recordedPackets.count
    }

    func packets() -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        return recordedPackets
    }
}

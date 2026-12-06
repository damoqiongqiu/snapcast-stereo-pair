import Darwin
import Foundation
import XCTest
@testable import StereoPairCore

final class PairDiscoveryListenerTests: XCTestCase {
    func testReplayCacheRejectsDuplicateAndExpiresAfterSixtySeconds() {
        var cache = PairDiscoveryReplayCache()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let nonce = Data(repeating: 1, count: 16)

        XCTAssertTrue(cache.accept(nonce: nonce, at: start))
        XCTAssertFalse(cache.accept(nonce: nonce, at: start))
        XCTAssertTrue(cache.accept(nonce: nonce, at: start.addingTimeInterval(60)))
    }

    func testReplayCacheIsBoundedAndFailsClosedWhenFull() {
        var cache = PairDiscoveryReplayCache()
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        for value in 0..<256 {
            var nonce = Data(repeating: 0, count: 16)
            nonce[0] = UInt8(value)
            XCTAssertTrue(cache.accept(nonce: nonce, at: now))
        }

        XCTAssertFalse(cache.accept(nonce: Data(repeating: 0xff, count: 16), at: now))
        XCTAssertTrue(
            cache.accept(
                nonce: Data(repeating: 0xff, count: 16),
                at: now.addingTimeInterval(60)
            )
        )
    }

    func testReplayInvokesTheAnnouncementHandlerOnce() async throws {
        let recorder = AnnouncementRecorder()
        let listener = try listenerFixture(recorder: recorder)
        let packet = announcementPacket()

        await listener.handleForTesting(packet, source: "192.0.2.11")
        await listener.handleForTesting(packet, source: "192.0.2.11")

        let count = await recorder.count()
        XCTAssertEqual(count, 1)
    }

    func testAcceptedPacketUsesKernelSourceAndCurrentTime() async throws {
        let recorder = AnnouncementRecorder()
        let listener = try listenerFixture(recorder: recorder)

        await listener.handleForTesting(announcementPacket(), source: "192.0.2.11")

        let announcements = await recorder.announcements
        XCTAssertEqual(announcements.count, 1)
        XCTAssertEqual(announcements.first?.sourceIPv4, "192.0.2.11")
        XCTAssertEqual(
            announcements.first?.receivedAt,
            Date(timeIntervalSince1970: 1_700_000_000)
        )
    }

    func testRejectsTamperedPacketAndUnusableSources() async throws {
        let recorder = AnnouncementRecorder()
        let listener = try listenerFixture(recorder: recorder)
        var tampered = announcementPacket()
        tampered[12] ^= 0x01

        await listener.handleForTesting(tampered, source: "192.0.2.11")
        for source in [
            "127.0.0.1",
            "224.0.0.1",
            "169.254.2.3",
            "0.0.0.0",
            "255.255.255.255",
            "not-an-address",
            "192.0.2"
        ] {
            await listener.handleForTesting(announcementPacket(), source: source)
        }

        let count = await recorder.count()
        XCTAssertEqual(count, 0)
    }

    func testLocalUDPTamperedPacketDoesNotInvokeHandler() async throws {
        let recorder = AnnouncementRecorder()
        let port = UInt16.random(in: 49_152...65_535)
        let socket = try SystemPairDiscoverySocket(port: port)
        let listener = PairDiscoveryListener(
            socket: socket,
            credentials: try credentials,
            onAnnouncement: { announcement in
                await recorder.record(announcement)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )

        try await listener.start()
        try sendDatagram(Data(repeating: 0x7f, count: 78), port: port)
        try await Task.sleep(for: .milliseconds(100))
        await listener.stop()

        let count = await recorder.count()
        XCTAssertEqual(count, 0)
    }

    private var credentials: PairDiscoveryCredentials {
        get throws {
            try PairDiscoveryCredentials(
                pairID: Data(repeating: 9, count: 16),
                secret: Data(repeating: 7, count: 32)
            )
        }
    }

    private func listenerFixture(
        recorder: AnnouncementRecorder
    ) throws -> PairDiscoveryListener {
        PairDiscoveryListener(
            socket: TestDiscoverySocket(),
            credentials: try credentials,
            onAnnouncement: { announcement in
                await recorder.record(announcement)
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
    }

    private func announcementPacket() -> Data {
        let authenticator = try! PairDiscoveryAuthenticator(
            secret: Data(repeating: 7, count: 32)
        )
        return try! authenticator.seal(
            pairID: Data(repeating: 9, count: 16),
            packet: PairDiscoveryPacket(
                timestampMilliseconds: 1_700_000_000_000,
                nonce: Data(repeating: 3, count: 16)
            )
        )
    }

    private func sendDatagram(_ data: Data, port: UInt16) throws {
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { close(descriptor) }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, "127.0.0.1", &address.sin_addr) == 1 else {
            throw CocoaError(.fileWriteUnknown)
        }
        let sent = data.withUnsafeBytes { bytes in
            withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(
                        descriptor,
                        bytes.baseAddress,
                        bytes.count,
                        0,
                        $0,
                        socklen_t(MemoryLayout<sockaddr_in>.size)
                    )
                }
            }
        }
        guard sent == data.count else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

private actor AnnouncementRecorder {
    private(set) var announcements: [PairDiscoveryAnnouncement] = []

    func record(_ announcement: PairDiscoveryAnnouncement) {
        announcements.append(announcement)
    }

    func count() -> Int {
        announcements.count
    }
}

private final class TestDiscoverySocket: PairDiscoverySocket, @unchecked Sendable {
    func receive() throws -> (data: Data, sourceIPv4: String) {
        throw CocoaError(.fileReadUnknown)
    }

    func close() {}
}

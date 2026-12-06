import Foundation
import XCTest
@testable import StereoPairCore

final class RemoteConnectionStatusMonitorTests: XCTestCase {
    func testConnectedHeartbeatExpiresAfterThreeSeconds() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let monitor = RemoteConnectionStatusMonitor()
        XCTAssertTrue(monitor.consume(Data("CONNECTED\n".utf8), at: start))
        XCTAssertEqual(monitor.phase(at: start.addingTimeInterval(2.999)), .connected)
        XCTAssertEqual(monitor.phase(at: start.addingTimeInterval(3.0)), .disconnected)
    }

    func testDisconnectedStateAndMalformedDatagrams() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let monitor = RemoteConnectionStatusMonitor()
        XCTAssertTrue(monitor.consume(Data("DISCONNECTED\n".utf8), at: start))
        XCTAssertEqual(monitor.phase(at: start), .disconnected)
        XCTAssertFalse(monitor.consume(Data("CONNECTED".utf8), at: start))
        XCTAssertFalse(monitor.consume(Data(repeating: 0, count: 1_000), at: start))
    }

    func testHeartbeatRehydratesStateAfterDaemonRestart() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let monitor = RemoteConnectionStatusMonitor()
        XCTAssertTrue(monitor.consume(Data("DISCONNECTED\n".utf8), at: start))
        XCTAssertTrue(monitor.consume(
            Data("HEARTBEAT\n".utf8),
            at: start.addingTimeInterval(1)
        ))
        XCTAssertEqual(
            monitor.phase(at: start.addingTimeInterval(1)),
            .connected
        )
    }

    func testHeartbeatRenewsConnectedExpiry() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let monitor = RemoteConnectionStatusMonitor()
        XCTAssertTrue(monitor.consume(Data("CONNECTED\n".utf8), at: start))
        XCTAssertTrue(monitor.consume(
            Data("HEARTBEAT\n".utf8),
            at: start.addingTimeInterval(2)
        ))
        XCTAssertEqual(monitor.phase(at: start.addingTimeInterval(4.999)), .connected)
        XCTAssertEqual(monitor.phase(at: start.addingTimeInterval(5)), .disconnected)
    }
}

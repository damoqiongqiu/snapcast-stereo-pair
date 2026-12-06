import XCTest
@testable import StereoPairCore

final class ControlProtocolTests: XCTestCase {
    func testDiagnosticsResponseRoundTripsThroughProtocol() throws {
        let event = ControlEvent.diagnostics(
            requestId: "diagnostics-1",
            json: #"{"health":"healthy","protocolVersion":1}"#
        )

        let data = try JSONEncoder().encode(event)
        let decoded = try JSONDecoder().decode(ControlEvent.self, from: data)

        XCTAssertEqual(decoded, event)
    }

    func testServiceRestartRequestRoundTripsThroughProtocol() throws {
        let request = ControlRequest.restartService(
            requestId: "restart-1",
            serviceId: "com.snapcast.splitter"
        )

        let data = try JSONEncoder().encode(request)
        let decoded = try JSONDecoder().decode(ControlRequest.self, from: data)

        XCTAssertEqual(decoded, request)
    }

    func testHardwareVolumeRefreshRequestRoundTripsThroughProtocol() throws {
        let request = ControlRequest.refreshHardwareVolume(requestId: "volume-1")

        let data = try JSONEncoder().encode(request)
        let decoded = try JSONDecoder().decode(ControlRequest.self, from: data)

        XCTAssertEqual(decoded, request)
    }

    func testClientTimesOutWhenServerDoesNotRespond() async throws {
        let directory = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("control-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let socketURL = directory.appendingPathComponent("slow.sock")
        let server = UnixControlServer(socketURL: socketURL) { _ in
            try? await Task.sleep(for: .seconds(2))
            return .success(requestId: "slow")
        }
        try server.start()
        defer { server.stop() }

        let started = Date()
        XCTAssertThrowsError(
            try UnixControlClient(socketURL: socketURL, timeout: 0.2)
                .send(.snapshot(requestId: "timeout"))
        ) { error in
            XCTAssertEqual(error as? UnixSocketError, .timedOut)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
    }

    func testUnixSocketReturnsSnapshotForRequest() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let socketURL = directory.appendingPathComponent("control.sock")
        let snapshot = RuntimeSnapshot(
            protocolVersion: controlProtocolVersion,
            mode: .snapcast,
            health: .healthy,
            services: [],
            channels: [],
            streams: [],
            issues: [],
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let server = UnixControlServer(socketURL: socketURL) { request in
            guard case .snapshot = request else {
                return .error(requestId: "unknown", message: "unexpected request")
            }
            return .snapshot(snapshot)
        }
        try server.start()
        defer { server.stop() }

        let event = try UnixControlClient(socketURL: socketURL)
            .send(.snapshot(requestId: "test-1"))

        guard case .snapshot(let received) = event else {
            return XCTFail("Expected snapshot event")
        }
        XCTAssertEqual(received.mode, .snapcast)
        XCTAssertEqual(received.protocolVersion, controlProtocolVersion)
    }

    func testLateResponseToClosedClientDoesNotTerminateTheAgent() async throws {
        let directory = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("control-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let socketURL = directory.appendingPathComponent("closed-client.sock")
        let server = UnixControlServer(socketURL: socketURL) { request in
            try? await Task.sleep(for: .milliseconds(300))
            return .success(requestId: request.requestId)
        }
        try server.start()
        defer { server.stop() }

        XCTAssertThrowsError(
            try UnixControlClient(socketURL: socketURL, timeout: 0.05)
                .send(.snapshot(requestId: "closed"))
        )
        try await Task.sleep(for: .milliseconds(500))

        let followUp = try UnixControlClient(socketURL: socketURL)
            .send(.snapshot(requestId: "follow-up"))
        guard case .success(let requestId) = followUp else {
            return XCTFail("The control server should remain available")
        }
        XCTAssertEqual(requestId, "follow-up")
    }
}

private extension ControlRequest {
    var requestId: String {
        switch self {
        case .snapshot(let requestId),
             .subscribe(let requestId),
             .setAudioMode(let requestId, _),
             .restartPair(let requestId),
             .setClientVolume(let requestId, _, _),
             .setClientMute(let requestId, _, _),
             .setClientLatency(let requestId, _, _),
             .refreshHardwareVolume(let requestId),
             .restartService(let requestId, _),
             .exportDiagnostics(let requestId, _):
            requestId
        }
    }
}

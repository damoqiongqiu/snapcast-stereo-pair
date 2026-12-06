# Authenticated Peer Discovery Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Let a disconnected remote Mac announce itself over the LAN with authenticated, rate-limited packets so the source Mac can repair stale endpoints and reconnect the stereo pair automatically.

**Architecture:** Snapclient reports connection state over a local Unix datagram socket. A remote LaunchAgent sends HMAC-SHA256 UDP broadcasts only while disconnected. `StereoPairAgent` validates those packets, rate-limits repair, and uses pinned SSH host identity to update a remote wrapper target before restarting the pair.

**Tech Stack:** C++17 with Boost.Asio and BSD sockets, Swift 6 with CryptoKit and Darwin BSD sockets, zsh, launchd, Swift Package Manager, CMake/Ninja, XCTest, shell integration tests.

**Spec:** `docs/designs/2026-12-06-lan-address-recovery-design.md`

## Global Constraints

- Minimum deployment target is macOS 13.0.
- The remote Mac runs audio services and discovery helpers only; it does not run the control App.
- Discovery traffic occurs only while Snapclient is disconnected.
- Normal broadcast interval is one second with small jitter; packets are under 128 bytes.
- The fixed UDP discovery port is `47824`; the fixed remote client port is `1704`.
- HMAC-SHA256 uses a 32-byte pairing secret and rejects timestamps older than 30 seconds or new packets whose 128-bit nonce was already accepted within 60 seconds.
- Reject packet timestamps more than five seconds in the future.
- Automatic SSH repair is limited to one attempt every five seconds per pair.
- SSH uses `BatchMode=yes`, `StrictHostKeyChecking=yes`, the dedicated `state/ssh_known_hosts`, and `HostKeyAlias=pair-remote`.
- The control socket remains owner-only and accepts only the existing fixed `ControlRequest` cases.
- Remote helpers accept only validated IPv4 addresses, schema-validated state, and fixed command names.
- Secrets, addresses, usernames, logs, and home-directory paths are never committed.
- Preserve left/right stream ordering, 48 kHz/24-bit audio, capture clock, volume application, and existing mode behavior.
- No address-range scanning, mDNS dependency, Gatekeeper/SIP change, resampling, encoding, or real-time audio callback I/O.
- Preserve the existing manual service-restart button changes in the working
  tree; implementation edits must extend them and must not revert or commit
  them by accident.
- Every task ends with targeted tests and a focused commit.

## Review Focus

- A spoofed or stale broadcast supplies an attacker-chosen IP: it must become only a rate-limited SSH candidate and the pinned host key must reject a different machine.
- Snapclient remains alive but stops sending connected heartbeats: the remote helper must classify it as disconnected after three seconds and begin announcing.
- Duplicate, replayed, or future-dated packets arrive: they must not trigger repeated SSH or file changes.
- SSH host identity changes or the remote helper is unavailable: existing endpoint state must remain intact and the console must report a security or connection failure.
- Broadcast is blocked by client isolation, VLAN, or VPN: no scan or guessing occurs; local audio remains usable and the UI reports that the remote is unavailable.

---

### Task 1: Pair Discovery Packet and Authentication

**Files:**
- Create: `native/Sources/StereoPairCore/PairDiscoveryProtocol.swift`
- Create: `native/Tests/StereoPairCoreTests/PairDiscoveryProtocolTests.swift`

**Interfaces:**
- Consumes: CryptoKit `HMAC<SHA256>` and Foundation `Data`.
- Produces:
  - `public enum PairDiscoveryPacketError: Error, Equatable`
  - `public struct PairDiscoveryPacket: Equatable, Sendable { public let timestampMilliseconds: UInt64; public let nonce: Data }`
  - `public struct PairDiscoveryAuthenticator: Sendable`
  - `init(secret: Data) throws`
  - `func seal(pairID: Data, packet: PairDiscoveryPacket) throws -> Data`
  - `func open(_ data: Data, pairID: Data, nowMilliseconds: UInt64, maximumAgeMilliseconds: UInt64 = 30_000) throws -> PairDiscoveryPacket`

- [ ] **Step 1: Write the failing authentication tests**

Add tests that pin the wire-size, authentication, timestamp, and nonce constraints:

```swift
import XCTest
@testable import StereoPairCore

final class PairDiscoveryProtocolTests: XCTestCase {
    func testRoundTripAndWireSize() throws {
        let authenticator = try PairDiscoveryAuthenticator(secret: Data(repeating: 7, count: 32))
        let pairID = Data(repeating: 9, count: 16)
        let packet = PairDiscoveryPacket(
            timestampMilliseconds: 1_700_000_000_000,
            nonce: Data(repeating: 3, count: 16)
        )

        let wire = try authenticator.seal(pairID: pairID, packet: packet)
        XCTAssertLessThan(wire.count, 128)
        XCTAssertEqual(
            try authenticator.open(
                wire,
                pairID: pairID,
                nowMilliseconds: packet.timestampMilliseconds
            ),
            packet
        )
    }

    func testRejectsTamperWrongPairAndStalePacket() throws {
        let authenticator = try PairDiscoveryAuthenticator(secret: Data(repeating: 7, count: 32))
        let pairID = Data(repeating: 9, count: 16)
        let packet = PairDiscoveryPacket(
            timestampMilliseconds: 1_700_000_000_000,
            nonce: Data(repeating: 3, count: 16)
        )
        var wire = try authenticator.seal(pairID: pairID, packet: packet)
        wire[12] ^= 0x01

        XCTAssertThrowsError(
            try authenticator.open(
                wire,
                pairID: pairID,
                nowMilliseconds: packet.timestampMilliseconds
            )
        )
        XCTAssertThrowsError(
            try authenticator.open(
                try authenticator.seal(pairID: pairID, packet: packet),
                pairID: Data(repeating: 8, count: 16),
                nowMilliseconds: packet.timestampMilliseconds
            )
        )
        XCTAssertThrowsError(
            try authenticator.open(
                try authenticator.seal(pairID: pairID, packet: packet),
                pairID: pairID,
                nowMilliseconds: packet.timestampMilliseconds + 30_001
            )
        )
    }

    func testRejectsWrongSecretAndMalformedSizes() throws {
        let secret = Data(repeating: 7, count: 32)
        let signer = try PairDiscoveryAuthenticator(secret: secret)
        let verifier = try PairDiscoveryAuthenticator(secret: Data(repeating: 6, count: 32))
        let pairID = Data(repeating: 9, count: 16)
        let wire = try signer.seal(
            pairID: pairID,
            packet: .init(
                timestampMilliseconds: 1_700_000_000_000,
                nonce: Data(repeating: 3, count: 16)
            )
        )

        XCTAssertThrowsError(
            try verifier.open(wire, pairID: pairID, nowMilliseconds: 1_700_000_000_000)
        )
        XCTAssertThrowsError(
            try signer.open(Data([0x4d, 0x53]), pairID: pairID, nowMilliseconds: 1)
        )
    }

    func testKnownAnswerAndFutureTimestamp() throws {
        let authenticator = try PairDiscoveryAuthenticator(secret: Data(repeating: 7, count: 32))
        let pairID = Data(repeating: 0, count: 16)
        let nonce = Data(repeating: 3, count: 16)
        let packet = PairDiscoveryPacket(
            timestampMilliseconds: 1_700_000_000_000,
            nonce: nonce
        )
        let wire = try authenticator.seal(pairID: pairID, packet: packet)

        XCTAssertEqual(
            wire.suffix(32).map { String(format: "%02x", $0) }.joined(),
            "12c86ec7a80b77463a59023e1e76f49ed6bc1762957c993ec8d60b0fb73c6090"
        )
        XCTAssertThrowsError(
            try authenticator.open(
                wire,
                pairID: pairID,
                nowMilliseconds: packet.timestampMilliseconds - 5_001
            )
        )
    }

    func testRejectsUnsupportedHeaderAndAcceptsFreshnessBoundary() throws {
        let authenticator = try PairDiscoveryAuthenticator(
            secret: Data(repeating: 7, count: 32)
        )
        let pairID = Data(repeating: 9, count: 16)
        let packet = PairDiscoveryPacket(
            timestampMilliseconds: 1_700_000_000_000,
            nonce: Data(repeating: 3, count: 16)
        )
        let wire = try authenticator.seal(pairID: pairID, packet: packet)

        XCTAssertEqual(
            try authenticator.open(
                wire,
                pairID: pairID,
                nowMilliseconds: packet.timestampMilliseconds + 30_000
            ),
            packet
        )
        for index in [0, 4, 5, 6] {
            var tampered = wire
            tampered[index] ^= 0x01
            XCTAssertThrowsError(
                try authenticator.open(
                    tampered,
                    pairID: pairID,
                    nowMilliseconds: packet.timestampMilliseconds
                )
            )
        }
    }
}
```

- [ ] **Step 2: Run the new tests to verify failure**

Run: `swift test --package-path native --filter PairDiscoveryProtocolTests`

Expected: compilation fails because `PairDiscoveryAuthenticator` does not exist.

- [ ] **Step 3: Implement the fixed packet format**

Use network byte order and this exact 78-byte layout:

```text
"MSPD" (4) | version=1 (1) | type=1 (1) | pairID (16) |
timestamp milliseconds (8) | nonce (16) | HMAC-SHA256 (32)
```

Use `HMAC<SHA256>.authenticationCode(for:using:)` for sealing. For opening, first check exact size, magic, version, type, pair ID, timestamp lower/upper bounds, then call `HMAC<SHA256>.isValidAuthenticationCode`. Reject a timestamp more than five seconds in the future as well as one older than `maximumAgeMilliseconds`.

The secret initializer accepts exactly 32 bytes. The pair ID must be exactly 16 bytes and the nonce exactly 16 bytes.

- [ ] **Step 4: Run the focused and full core tests**

Run: `swift test --package-path native --filter PairDiscoveryProtocolTests`

Expected: all tests pass.

Run: `swift test --package-path native`

Expected: all existing tests pass.

- [ ] **Step 5: Commit**

```bash
git add native/Sources/StereoPairCore/PairDiscoveryProtocol.swift \
  native/Tests/StereoPairCoreTests/PairDiscoveryProtocolTests.swift
git commit -m "feat: add authenticated discovery packets"
```

---

### Task 2: Snapclient Nonblocking Connection Reporter

**Files:**
- Create: `client/connection_reporter.hpp`
- Create: `client/connection_reporter.cpp`
- Modify: `client/CMakeLists.txt`
- Modify: `client/controller.hpp`
- Modify: `client/controller.cpp`
- Create: `integration/test/connection_reporter_harness.cpp`
- Create: `integration/test/test-connection-reporter.sh`

**Interfaces:**
- Consumes: environment variable `SNAPCAST_CONNECTION_STATUS_SOCKET`.
- Produces:
  - `enum class ConnectionState { disconnected, connected, heartbeat };`
  - `class ConnectionReporter`
  - `void configureFromEnvironment();`
  - `void report(ConnectionState state);`
  - `void report(ConnectionState state, std::chrono::steady_clock::time_point now);`
- Wire values are exactly `"DISCONNECTED\n"`, `"CONNECTED\n"`, and `"HEARTBEAT\n"`.

- [ ] **Step 1: Write the failing reporter harness**

The harness creates a Unix datagram socket, constructs `ConnectionReporter` with that path, sends all three states, and verifies exact datagrams and no blocking:

```cpp
ConnectionReporter reporter;
reporter.configure(path);
reporter.report(ConnectionState::disconnected);
reporter.report(ConnectionState::connected);
const auto start = std::chrono::steady_clock::now();
reporter.report(ConnectionState::heartbeat, start);
reporter.report(ConnectionState::heartbeat, start + 999ms);
reporter.report(ConnectionState::heartbeat, start + 1s);
expectDatagram("DISCONNECTED\n");
expectDatagram("CONNECTED\n");
expectDatagram("HEARTBEAT\n");
```

Add a shell test that compiles the harness and `connection_reporter.cpp`:

```zsh
clang++ -std=c++17 -Wall -Wextra -Werror \
  -I"$repo_root/client" \
  "$repo_root/client/connection_reporter.cpp" \
  "$repo_root/integration/test/connection_reporter_harness.cpp" \
  -o "$tmp_dir/connection-reporter-harness"
"$tmp_dir/connection-reporter-harness"
```

- [ ] **Step 2: Run the test to verify failure**

Run: `integration/test/test-connection-reporter.sh`

Expected: compilation fails because `connection_reporter.hpp` does not exist.

- [ ] **Step 3: Implement the reporter**

`ConnectionReporter` stores only the configured socket path. Each `report` call:

1. opens `AF_UNIX`, `SOCK_DGRAM`, `SOCK_NONBLOCK` with close-on-exec;
2. sends one fixed ASCII datagram with `sendto`;
3. closes the descriptor;
4. ignores `ENOENT`, `ECONNREFUSED`, `EAGAIN`, and `ENOBUFS`.

`disconnected` and `connected` are sent immediately. `heartbeat` is coalesced
to at most one datagram per second using `std::chrono::steady_clock`; the
one-argument overload calls the explicit-time overload with
`steady_clock::now()`. The first heartbeat after `connected` is sent
immediately, then subsequent heartbeats are suppressed until one second has
elapsed. This prevents the initial 50 quick time-sync responses from becoming
50 heartbeat datagrams.

Do not log connection reports. Do not perform file I/O in a player callback.

- [ ] **Step 4: Integrate the reporter at controller state boundaries**

Add `ConnectionReporter connection_reporter_;` to `Controller`.

- Call `configureFromEnvironment()` in the `Controller` constructor.
- Report `disconnected` at the start of `Controller::start()`, before any reconnect delay.
- Report `disconnected` at the beginning of `Controller::reconnect()`.
- Report `connected` only after the hello request returns valid `ServerSettings`.
- Call `report(heartbeat)` after every successful time-sync response; the
  reporter's one-second coalescing limits emitted heartbeats.
- Report `disconnected` when connect, hello, receive, time-sync, or client-info send fails before scheduling reconnect.

Avoid duplicate reports inside tight retry loops; the reporter itself remains idempotent.

- [ ] **Step 5: Update CMake and run tests**

Add `connection_reporter.cpp` to `CLIENT_SOURCES`.

Run: `integration/test/test-connection-reporter.sh`

Expected: PASS.

Run: `./integration/scripts/build-macos.sh`

Expected: build succeeds and `check-deployment-target.sh` passes.

- [ ] **Step 6: Commit**

```bash
git add client/connection_reporter.hpp client/connection_reporter.cpp \
  client/CMakeLists.txt client/controller.hpp client/controller.cpp \
  integration/test/connection_reporter_harness.cpp \
  integration/test/test-connection-reporter.sh
git commit -m "feat: report snapclient connection state"
```

---

### Task 3: Shared Discovery Credentials and Remote Status Monitor

**Files:**
- Create: `native/Sources/StereoPairCore/PairDiscoveryCredentials.swift`
- Create: `native/Sources/StereoPairCore/RemoteConnectionStatusMonitor.swift`
- Create: `native/Tests/StereoPairCoreTests/PairDiscoveryCredentialsTests.swift`
- Create: `native/Tests/StereoPairCoreTests/RemoteConnectionStatusMonitorTests.swift`

**Interfaces:**
- Consumes: `state/pair-discovery.json` and `state/pair-discovery-secret`.
- Produces:
  - `public struct PairDiscoveryCredentials: Sendable { public let pairID: Data; public let secret: Data }`
  - `public init(pairID: Data, secret: Data) throws`
  - `public static func load(from stateDirectory: URL) throws -> PairDiscoveryCredentials`
  - `public enum RemoteConnectionPhase: Equatable, Sendable { case disconnected, connected }`
  - `public final class RemoteConnectionStatusMonitor: @unchecked Sendable`
  - `public init()`
  - `func consume(_ datagram: Data, at: Date) -> Bool`
  - `func phase(at: Date) -> RemoteConnectionPhase`

- [ ] **Step 1: Write failing credential tests**

Pin schema, hex pair ID, 32-byte secret, and rejection of permissive input:

```swift
private extension Data {
    init(hex: String) {
        self.init(stride(from: 0, to: hex.count, by: 2).map { index in
            let start = hex.index(hex.startIndex, offsetBy: index)
            let end = hex.index(start, offsetBy: 2)
            return UInt8(hex[start..<end], radix: 16)!
        })
    }
}

func testLoadsCredentialFiles() throws {
    let root = temporaryDirectory(mode: 0o700)
    let metadata = root.appendingPathComponent("pair-discovery.json")
    let secret = root.appendingPathComponent("pair-discovery-secret")
    try Data(#"{"schemaVersion":1,"pairId":"00112233445566778899aabbccddeeff"}"#.utf8)
        .write(to: metadata)
    try Data(repeating: 5, count: 32).write(to: secret)
    for file in [metadata, secret] {
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: file.path
        )
    }

    let credentials = try PairDiscoveryCredentials.load(from: root)
    XCTAssertEqual(credentials.pairID, Data(hex: "00112233445566778899aabbccddeeff"))
    XCTAssertEqual(credentials.secret, Data(repeating: 5, count: 32))
}

func testRejectsWrongSecretLengthAndSchema() throws {
    XCTAssertThrowsError(try PairDiscoveryCredentials(
        pairID: Data(repeating: 1, count: 16),
        secret: Data(repeating: 2, count: 31)
    ))
}

func testRejectsReadableCredentialFiles() throws {
    let root = temporaryDirectory(mode: 0o700)
    try Data(#"{"schemaVersion":1,"pairId":"00112233445566778899aabbccddeeff"}"#.utf8)
        .write(to: root.appendingPathComponent("pair-discovery.json"))
    let secretURL = root.appendingPathComponent("pair-discovery-secret")
    try Data(repeating: 5, count: 32).write(to: secretURL)
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o644],
        ofItemAtPath: secretURL.path
    )
    XCTAssertThrowsError(try PairDiscoveryCredentials.load(from: root))
}
```

- [ ] **Step 2: Write failing status-monitor tests**

Use a fixed clock and verify the three-second stale boundary:

```swift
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
    XCTAssertFalse(monitor.consume(Data(repeating: 0, count: 1000), at: start))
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

```

- [ ] **Step 3: Run tests to verify failure**

Run: `swift test --package-path native --filter PairDiscoveryCredentialsTests`

Run: `swift test --package-path native --filter RemoteConnectionStatusMonitorTests`

Expected: compilation fails for missing types.

- [ ] **Step 4: Implement loaders and monitor**

`PairDiscoveryCredentials.load` reads `pair-discovery.json` with
`JSONDecoder`, requires schema version `1` and exactly 32 lowercase or
uppercase hex characters for `pairId`. It reads exactly 32 bytes from
`pair-discovery-secret`. It requires the state directory and both files to
have no group or other permission bits. Do not include secret bytes in error
descriptions.

`RemoteConnectionStatusMonitor` uses an `NSLock` because the daemon's socket
receive loop and the discovery engine both read its state.
Both `consume(CONNECTED\n)` and `consume(HEARTBEAT\n)` set the phase to
`.connected` and update the heartbeat time. Treating a heartbeat as connected
lets a restarted discovery daemon recover state while Snapclient remains alive;
Snapclient emits a heartbeat every second. `consume(DISCONNECTED\n)` changes
the phase immediately. `phase(at:)` returns `.connected` only when heartbeat
age is less than three seconds.

- [ ] **Step 5: Run focused and full tests**

Run:

```sh
swift test --package-path native --filter PairDiscoveryCredentialsTests
swift test --package-path native --filter RemoteConnectionStatusMonitorTests
swift test --package-path native
```

Expected: all pass.

- [ ] **Step 6: Commit**

```bash
git add native/Sources/StereoPairCore/PairDiscoveryCredentials.swift \
  native/Sources/StereoPairCore/RemoteConnectionStatusMonitor.swift \
  native/Tests/StereoPairCoreTests/PairDiscoveryCredentialsTests.swift \
  native/Tests/StereoPairCoreTests/RemoteConnectionStatusMonitorTests.swift
git commit -m "feat: add discovery credentials and status monitor"
```

---

### Task 4: Remote Discovery Daemon and IPv4 Broadcast Sender

**Files:**
- Modify: `native/Package.swift`
- Modify: `native/Packaging/build-native.sh`
- Create: `native/Sources/StereoPairCore/PairDiscoveryBroadcast.swift`
- Create: `native/Sources/SnapcastRemoteDiscovery/main.swift`
- Create: `native/Tests/StereoPairCoreTests/PairDiscoveryBroadcastTests.swift`
- Create: `integration/test/discovery_receiver.c`
- Create: `integration/test/test-remote-discovery.sh`

**Interfaces:**
- Consumes: `PairDiscoveryCredentials`, `PairDiscoveryAuthenticator`, `RemoteConnectionStatusMonitor`.
- Produces:
  - `public protocol PairDiscoveryBroadcasting: Sendable { func send(_ packet: Data) throws }`
  - `public struct PairDiscoveryBroadcaster: PairDiscoveryBroadcasting`
  - `public actor RemoteDiscoveryEngine`
  - `init(credentials:monitor:broadcaster:now:disconnectDelay:interval:jitter:)`
  - `func tick() throws -> Bool`, returning whether a packet was sent.
  - Executable `SnapcastRemoteDiscovery`.
  - Configuration environment:
    - `SNAPCAST_STATE_DIR`
    - `SNAPCAST_CONNECTION_STATUS_SOCKET`

- [ ] **Step 1: Write failing broadcast tests**

Use an injected recording broadcaster and deterministic clock:

```swift
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(start: TimeInterval) {
        current = Date(timeIntervalSince1970: start)
    }

    var date: Date {
        lock.withLock { current }
    }

    func advance(seconds: TimeInterval) {
        lock.withLock { current = current.addingTimeInterval(seconds) }
    }
}

actor RecordingBroadcaster: PairDiscoveryBroadcasting {
    private(set) var packets: [Data] = []
    func send(_ packet: Data) throws { packets.append(packet) }
    func count() -> Int { packets.count }
}

func testPublishesOnlyWhenDisconnectedAndCadenceIsOneSecond() async throws {
    let recorder = RecordingBroadcaster()
    let clock = TestClock(start: 1_700_000_000)
    let engine = RemoteDiscoveryEngine(
        credentials: credentials,
        monitor: monitor,
        broadcaster: recorder,
        now: { clock.date },
        disconnectDelay: 1,
        interval: 1,
        jitter: { 0 }
    )

    await engine.tick()
    XCTAssertEqual(await recorder.count(), 0)
    monitor.consume(Data("DISCONNECTED\n".utf8), at: clock.date)
    clock.advance(seconds: 1)
    await engine.tick()
    clock.advance(seconds: 1)
    await engine.tick()
    XCTAssertEqual(await recorder.count(), 2)
    monitor.consume(Data("CONNECTED\n".utf8), at: clock.date)
    await engine.tick()
    clock.advance(seconds: 1)
    await engine.tick()
    XCTAssertEqual(await recorder.count(), 2)
}
```

- [ ] **Step 2: Run the test to verify failure**

Run: `swift test --package-path native --filter PairDiscoveryBroadcastTests`

Expected: compilation fails because the broadcaster and engine do not exist.

- [ ] **Step 3: Implement the schedule engine and BSD broadcaster**

Add `RemoteDiscoveryEngine` in `PairDiscoveryBroadcast.swift`. Its `tick()`:

- returns without sending while `phase(at:) == .connected`;
- requires the disconnected state to remain stable for one second;
- sends when `now >= nextSendAt`;
- advances `nextSendAt` by one second plus 0...100 ms jitter;
- creates a fresh 16-byte nonce with `SecRandomCopyBytes` on every send;
- seals the packet using the pair credentials.

`PairDiscoveryBroadcaster` creates one `AF_INET`, `SOCK_DGRAM` socket with
`SO_BROADCAST`, enumerates `AF_INET` interfaces through `getifaddrs`, and sends
to each unique directed broadcast address computed from
`sin_addr.s_addr | ~sin_netmask.s_addr` plus `255.255.255.255`. Include only
interfaces with `IFF_UP` and `IFF_BROADCAST`, exclude loopback, link-local, and
unspecified addresses, and ignore duplicate destinations and `ENETUNREACH`.
Re-enumerate interfaces for each send so an address or active-interface change
does not require restarting the discovery service.

- [ ] **Step 4: Implement the executable**

Add a `SnapcastRemoteDiscovery` product and executable target depending on `StereoPairCore`.

The executable:

- resolves `SNAPCAST_STATE_DIR` and `SNAPCAST_CONNECTION_STATUS_SOCKET`;
- loads credentials;
- creates the parent directory with mode `0700`, refuses a non-socket file or
  symlink at the status path, unlinks a stale socket, and binds a Unix datagram
  socket with mode `0600`;
- receives reporter datagrams every 250 ms;
- answers the fixed `STATUS\n` request on the same owner-only Unix datagram
  socket by replying `CONNECTED\n` or `DISCONNECTED\n` to the request sender;
- runs `RemoteDiscoveryEngine.tick()`;
- handles SIGTERM with `DispatchSourceSignal`;
- logs only generic lifecycle and send failures.

Add a `--status --socket <path>` mode to the executable. It binds a temporary
owner-only Unix datagram address, sends exactly `STATUS\n`, waits up to two
seconds for one phase response, prints `connected` or `disconnected`, and
exits `0`; timeout or malformed responses exit `1`.

- [ ] **Step 5: Add a process-level shell test**

The test creates a temporary state directory and secret, starts the daemon, sends status datagrams through a tiny test helper, and captures UDP with `integration/test/discovery_receiver.c`. Assert:

- no packet after `CONNECTED`;
- a packet after stale/disconnected state;
- next packet no sooner than one second;
- packet length is less than 128 bytes;
- socket mode is `0600`.
- `SnapcastRemoteDiscovery --status` reports the in-memory phase without any
  periodic disk writes.

- [ ] **Step 6: Run tests and commit**

Run:

```sh
swift test --package-path native --filter PairDiscoveryBroadcastTests
integration/test/test-remote-discovery.sh
integration/scripts/check-deployment-target.sh
```

Expected: all pass.

```bash
git add native/Package.swift \
  native/Packaging/build-native.sh \
  native/Sources/StereoPairCore/PairDiscoveryBroadcast.swift \
  native/Sources/SnapcastRemoteDiscovery/main.swift \
  native/Tests/StereoPairCoreTests/PairDiscoveryBroadcastTests.swift \
  integration/test/discovery_receiver.c \
  integration/test/test-remote-discovery.sh
git commit -m "feat: add remote discovery broadcasts"
```

---

### Task 5: Source Discovery Listener and Replay Cache

**Files:**
- Create: `native/Sources/StereoPairCore/PairDiscoveryListener.swift`
- Create: `native/Sources/StereoPairCore/PairDiscoveryReplayCache.swift`
- Create: `native/Tests/StereoPairCoreTests/PairDiscoveryListenerTests.swift`

**Interfaces:**
- Consumes: authenticated packet data and kernel-reported UDP source IPv4.
- Produces:
  - `public struct PairDiscoveryAnnouncement: Sendable { public let sourceIPv4: String; public let receivedAt: Date }`
  - `public typealias PairDiscoveryAnnouncementHandler = @Sendable (PairDiscoveryAnnouncement) async -> Void`
  - `public protocol PairDiscoverySocket: Sendable { func receive() throws -> (data: Data, sourceIPv4: String); func close() }`
  - `public final class SystemPairDiscoverySocket: PairDiscoverySocket`
  - `init(port: UInt16) throws`
  - `public actor PairDiscoveryListener`
  - `init(socket: any PairDiscoverySocket, credentials: PairDiscoveryCredentials, onAnnouncement: @escaping PairDiscoveryAnnouncementHandler, now: @escaping @Sendable () -> Date)`
  - `func start() async throws`
  - `func stop() async`
- `PairDiscoveryReplayCache.accept(nonce: Data, at: Date) -> Bool`

- [ ] **Step 1: Write failing replay tests**

```swift
actor AnnouncementRecorder {
    private var announcements: [PairDiscoveryAnnouncement] = []

    func record(_ announcement: PairDiscoveryAnnouncement) async {
        announcements.append(announcement)
    }

    func count() -> Int { announcements.count }
}

final class TestDiscoverySocket: PairDiscoverySocket, @unchecked Sendable {
    func receive() throws -> (data: Data, sourceIPv4: String) {
        throw CocoaError(.fileReadUnknown)
    }

    func close() {}
}

func listenerFixture(
    recorder: AnnouncementRecorder
) throws -> PairDiscoveryListener {
    PairDiscoveryListener(
        socket: TestDiscoverySocket(),
        credentials: try PairDiscoveryCredentials(
            pairID: Data(repeating: 9, count: 16),
            secret: Data(repeating: 7, count: 32)
        ),
        onAnnouncement: { announcement in
            await recorder.record(announcement)
        },
        now: { Date(timeIntervalSince1970: 1_700_000_000) }
    )
}

func announcementPacket() -> Data {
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

func testReplayCacheRejectsDuplicateAndExpiresAfterSixtySeconds() {
    var cache = PairDiscoveryReplayCache()
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    XCTAssertTrue(cache.accept(nonce: Data(repeating: 1, count: 16), at: start))
    XCTAssertFalse(cache.accept(nonce: Data(repeating: 1, count: 16), at: start))
    XCTAssertTrue(cache.accept(
        nonce: Data(repeating: 1, count: 16),
        at: start.addingTimeInterval(60.001)
    ))
}

func testReplayInvokesTheAnnouncementHandlerOnce() async throws {
    let recorder = AnnouncementRecorder()
    let listener = try listenerFixture(recorder: recorder)
    let packet = announcementPacket()
    await listener.handleForTesting(packet, source: "192.0.2.11")
    await listener.handleForTesting(packet, source: "192.0.2.11")
    XCTAssertEqual(await recorder.count(), 1)
}
```

- [ ] **Step 2: Run tests to verify failure**

Run: `swift test --package-path native --filter PairDiscoveryListenerTests`

Expected: compilation fails for missing listener and replay cache.

- [ ] **Step 3: Implement validation and bounded caches**

`SystemPairDiscoverySocket` creates an `AF_INET`, `SOCK_DGRAM`,
close-on-exec socket, enables `SO_REUSEADDR`, binds `0.0.0.0:47824`, sets a
one-second receive timeout so `stop()` cannot hang, and returns one `recvfrom`
packet with its kernel-reported IPv4 source. `EAGAIN` becomes a
`receiveTimedOut` condition that the listener loop ignores.

The listener:

- binds `0.0.0.0:47824` with `SO_REUSEADDR`;
- reads one datagram with `recvfrom`;
- authenticates through `PairDiscoveryAuthenticator`;
- rejects loopback, multicast, link-local, unspecified, and malformed IPv4;
- accepts each nonce once in a bounded cache of at most 256 entries with a
  60-second expiry, pruning at the start of every `accept` call;
- invokes the announcement handler exactly once for each accepted packet;
- uses the socket `sourceIPv4`, never packet text, as the announcement address;
- never logs rejected source addresses;
- exposes a test-only packet-handling entry point without changing production acceptance rules.

Rate limiting belongs to the single `PairNetworkRecovery` actor in Task 8.
The listener must not attempt SSH and must not create a second limiter.
The interface is intentionally injectable so tests do not require the LAN.

- [ ] **Step 4: Run focused and integration tests**

Run: `swift test --package-path native --filter PairDiscoveryListenerTests`

Then run a local UDP smoke test that sends a tampered packet to port `47824` and verifies the listener reports no repair callback. Run it on loopback only; production loopback packets must still be rejected through `isUsableSource`.

Expected: tampered packets cause no callback and listener remains alive.

- [ ] **Step 5: Commit**

```bash
git add native/Sources/StereoPairCore/PairDiscoveryListener.swift \
  native/Sources/StereoPairCore/PairDiscoveryReplayCache.swift \
  native/Tests/StereoPairCoreTests/PairDiscoveryListenerTests.swift
git commit -m "feat: add source discovery listener"
```

---

### Task 6: Strict SSH Endpoint Repair and Network State

**Files:**
- Create: `native/Sources/StereoPairCore/PairNetworkState.swift`
- Create: `native/Sources/StereoPairCore/RemoteEndpointRepairer.swift`
- Create: `native/Sources/StereoPairCore/PinnedSSHArguments.swift`
- Create: `integration/scripts/update-pair-addresses.sh`
- Create: `native/Tests/StereoPairCoreTests/RemoteEndpointRepairerTests.swift`
- Create: `integration/test/test-remote-endpoint-repair.sh`

**Interfaces:**
- Consumes: `remote-control.json`, `state/ssh_known_hosts`, and a `PairDiscoveryAnnouncement`.
- Produces:
  - `public struct PairNetworkState: Codable, Equatable, Sendable`
  - `public var schemaVersion: Int`
  - `public var pairId: String`
  - `public var sourceAddress: String`
  - `public var remoteAddress: String`
  - `public var lastDiscoveredAt: Date`
  - `public var lastRepairedAt: Date`
  - `public enum PairNetworkOutcome: String, Codable, Sendable { case unchanged, migrated, sourceAddressChanged, remoteAddressChanged, remoteUnavailable, pairAuthenticationFailed, hostKeyMismatch, configurationError, networkPermissionDenied }`
  - `public struct LocalIPv4Resolver: Sendable`
  - `init(runner: any CommandRunning)`
  - `func address(routingTo candidateIPv4: String) async -> String?`
  - `public struct PinnedSSHArguments: Sendable`
  - `init(user: String, host: String, supportDirectory: URL)`
  - `func arguments(remoteCommand: [String]) -> [String]`
  - `public protocol RemoteEndpointRepairing: Sendable`
  - `func lastKnownAnnouncement(at: Date) async throws -> PairDiscoveryAnnouncement?`
  - `func repair(using announcement: PairDiscoveryAnnouncement) async throws -> PairNetworkOutcome`
  - `public actor RemoteEndpointRepairer: RemoteEndpointRepairing`
  - `init(runner: any CommandRunning, supportDirectory: URL, localAddress: @escaping @Sendable (String) async -> String?)`

- [ ] **Step 1: Write failing command-construction tests**

```swift
func testRepairUsesCandidateWithPinnedHostAndFixedHelper() async throws {
    let runner = RecordingRunner()
    let repairer = RemoteEndpointRepairer(
        runner: runner,
        supportDirectory: directory,
        localAddress: { _ in "192.0.2.10" }
    )

    let outcome = try await repairer.repair(
        using: .init(sourceIPv4: "192.0.2.11", receivedAt: Date())
    )

    XCTAssertEqual(outcome, .remoteAddressChanged)
    let call = await runner.lastCall()
    XCTAssertEqual(call.executable, "/usr/bin/ssh")
    XCTAssertTrue(call.arguments.contains("-o"))
    XCTAssertTrue(call.arguments.contains("StrictHostKeyChecking=yes"))
    XCTAssertTrue(call.arguments.contains("HostKeyAlias=pair-remote"))
    XCTAssertTrue(call.arguments.contains("GlobalKnownHostsFile=/dev/null"))
    XCTAssertTrue(call.arguments.contains("tester@192.0.2.11"))
    XCTAssertEqual(call.arguments.suffix(4), ["/bin/zsh", helperPath, "set-server", "192.0.2.10"])
}

func testLocalResolverUsesTheRouteToTheCandidate() async {
    let runner = ScriptedRunner(outputs: [
        "   interface: en0\n",
        "192.0.2.10\n"
    ])
    let resolver = LocalIPv4Resolver(runner: runner)
    XCTAssertEqual(await resolver.address(routingTo: "192.0.2.11"), "192.0.2.10")
    XCTAssertEqual(await runner.executables(), ["/sbin/route", "/usr/sbin/ipconfig"])
}

func testPinnedSSHArgumentsAreSharedByEveryMaintenancePath() {
    let arguments = PinnedSSHArguments(
        user: "tester",
        host: "192.0.2.11",
        supportDirectory: directory
    ).arguments(remoteCommand: ["/bin/zsh", helperPath, "status"])

    XCTAssertTrue(arguments.contains("StrictHostKeyChecking=yes"))
    XCTAssertTrue(arguments.contains("GlobalKnownHostsFile=/dev/null"))
    XCTAssertTrue(arguments.contains(
        "UserKnownHostsFile=\(directory.path)/state/ssh_known_hosts"
    ))
    XCTAssertTrue(arguments.contains("HostKeyAlias=pair-remote"))
    XCTAssertEqual(arguments.suffix(4), [
        "tester@192.0.2.11",
        "/bin/zsh",
        helperPath,
        "status"
    ])
}
```

- [ ] **Step 2: Write failing failure-preservation tests**

Cover:

- nonzero SSH exit leaves `pair-network.json` unchanged;
- missing helper path returns `configurationError`;
- host-key error returns `hostKeyMismatch`;
- invalid IPv4 never invokes the runner;
- a state-file pair ID that differs from the credential pair ID returns
  `configurationError` without invoking the runner;
- helper exit `3` returns `remoteUnavailable` and leaves all source state and
  `remote-control.json` unchanged because the remote client did not reconnect;
- successful repair writes `pair-network.json` and `remote-control.json` with
  mode `0600` atomically.

- [ ] **Step 3: Run tests to verify failure**

Run: `swift test --package-path native --filter RemoteEndpointRepairerTests`

Expected: compilation fails for missing types.

- [ ] **Step 4: Implement strict command construction**

Read `remote-control.json` with the existing optional fields. Require nonempty
`user`, `helperPath`, and a valid IPv4 `host`. `lastKnownAnnouncement(at:)`
returns `pair-network.json.remoteAddress` when that file exists and validates,
otherwise falls back to the validated `remote-control.json` host when the
state file is absent. A present but invalid state file is a configuration
error. It never trusts a hostname for an automatic repair candidate.

`PairNetworkState` requires schema version `1`, a 32-character lowercase hex
`pairId` matching `PairDiscoveryCredentials.pairID`, strict IPv4 source and
remote addresses, and ISO-8601 encoded timestamps. Reject a state file with
symlinks, mode wider than `0600`, or any mismatched pair ID.

`LocalIPv4Resolver` runs `/sbin/route -n get <candidateIPv4>`, extracts the
`interface:` value with an anchored line match, then runs
`/usr/sbin/ipconfig getifaddr <interface>`. It accepts only a strict
dotted-decimal IPv4 result and never invokes a shell. Using the route to the
candidate avoids advertising an unrelated VPN or default-route address when
the pair is connected through another active LAN interface.

The SSH argument sequence must be:

```text
-o BatchMode=yes
-o ConnectTimeout=3
-o ServerAliveInterval=2
-o ServerAliveCountMax=2
-o StrictHostKeyChecking=yes
-o GlobalKnownHostsFile=/dev/null
-o UserKnownHostsFile=<support>/state/ssh_known_hosts
-o HostKeyAlias=pair-remote
<user>@<candidate>
/bin/zsh <helperPath> set-server <sourceIPv4>
```

`PinnedSSHArguments` is the single builder for this sequence. The repairer,
`ModeCoordinator`, and `HardwareVolumeMonitor` must all use it after Task 8
updates the two existing maintenance paths. No Swift maintenance path may
fall back to the user's default `known_hosts`.

Run the command with a 15-second timeout. Classify stderr containing
`Host key verification failed` as `hostKeyMismatch`; helper exit `2` as
`configurationError`; and helper exit `3` or command timeout as
`remoteUnavailable`.
`.migrated` means `pair-network.json` did not exist before the command and the
repair succeeded. On later repairs return `.remoteAddressChanged` when the
candidate differs from the stored remote address; otherwise return
`.sourceAddressChanged` when the target source address differs. Never include
a candidate, username, or secret in an error shown to the UI.

After SSH exits zero, write `pair-network.json` and update the `host` field in
`remote-control.json` while preserving every other field. Use temporary files
in the same directory, mode `0600`, then `rename`.

Add `update-pair-addresses.sh`. It takes no arguments, reads the validated
`pair-network.json`, sources `pair-config.sh`, sets `REMOTE_HOST` and
`SOURCE_HOST` to the recorded addresses, and calls `save_pair_config`. It must
preserve every field handled by `save_pair_config`. Invoke it after the state
files are committed; a nonzero exit returns `.configurationError`. The script
runs in a subprocess, so it cannot alter already-exported environment overrides
in `StereoPairAgent`; those overrides remain authoritative.

- [ ] **Step 5: Add shell security tests**

Run with a fake `ssh` on `PATH` and assert:

- no `sh -c`, `eval`, or interpolated helper path;
- candidate and source are separate arguments;
- no address from packet text becomes the helper path;
- dedicated known-hosts, empty-global-known-hosts, and alias options are
  always present.

- [ ] **Step 6: Run tests and commit**

Run:

```sh
swift test --package-path native --filter RemoteEndpointRepairerTests
integration/test/test-remote-endpoint-repair.sh
```

Expected: all pass.

```bash
git add native/Sources/StereoPairCore/PairNetworkState.swift \
  native/Sources/StereoPairCore/RemoteEndpointRepairer.swift \
  native/Sources/StereoPairCore/PinnedSSHArguments.swift \
  integration/scripts/update-pair-addresses.sh \
  native/Tests/StereoPairCoreTests/RemoteEndpointRepairerTests.swift \
  integration/test/test-remote-endpoint-repair.sh
git commit -m "feat: repair remote endpoints over pinned SSH"
```

---

### Task 7: Remote Client Wrapper, Endpoint Helper, and Discovery Installer

**Files:**
- Create: `integration/scripts/remote-client-launch.sh`
- Create: `integration/scripts/remote-endpoint.sh`
- Create: `integration/scripts/pair-discovery.sh`
- Create: `integration/scripts/install-remote-discovery.sh`
- Create: `integration/scripts/pair-network-migration.sh`
- Modify: `integration/launchagents/remote-client.plist.in`
- Create: `integration/launchagents/remote-discovery.plist.in`
- Modify: `integration/scripts/install-remote.sh`
- Create: `integration/test/test-install-remote-discovery.sh`

**Interfaces:**
- Consumes: source pair credentials, remote-control JSON, stable remote public SSH host key.
- Produces:
  - Fixed wrapper target file `state/remote-server.json`.
  - Fixed remote helper commands `set-server IP` and `status`.
  - Fixed local migration command that accepts no caller-provided target.
  - LaunchAgent `com.snapcast.remote-discovery`.
  - Installed helper `SnapcastRemoteDiscovery`.
  - Installed status socket `state/connection-status.sock`.
  - Discovery state files `state/pair-discovery.json` and
    `state/pair-discovery-secret`.

- [ ] **Step 1: Write failing wrapper tests**

Use a fake Snapclient executable and a `write_target` fixture that writes the
same schema consumed by the wrapper. Assert the wrapper rejects invalid
targets and forwards the fixed client arguments:

```zsh
write_target 192.0.2.10
"$wrapper"
grep -Fq "tcp://192.0.2.10:1704" "$tmp_dir/snapclient-args"
grep -Fxq -- "--hostID" "$tmp_dir/snapclient-args"
grep -Fxq -- "stereo-remote" "$tmp_dir/snapclient-args"
! write_target '192.0.2.10; touch /tmp/pwned'
! write_target 999.1.1.1
```

Also assert the target file mode is `0600`, replacement is atomic,
`set-server` restarts `com.snapcast.remote-client` and
`com.snapcast.remote-wake-recovery` only after successful validation, and a
client that does not report `connected` within five seconds exits `3`.

- [ ] **Step 2: Write failing provisioning tests**

Use fake `ssh`, `scp`, `jq`, and `launchctl` executables. Assert:

- pair ID is 32 hex characters and secret is exactly 32 bytes;
- both are mode `0600`;
- remote install copies the same pair ID and secret;
- `remote-client.plist` calls the wrapper, not Snapclient directly;
- discovery plist has RunAtLoad and KeepAlive;
- a failed stage does not bootstrap either remote LaunchAgent;
- host key is written under alias `pair-remote`.
- a hostname-based legacy pair migrates to validated IPv4 addresses in both
  `remote-control.json` and `pair-network.json`.

- [ ] **Step 3: Run tests to verify failure**

Run: `integration/test/test-install-remote-discovery.sh`

Expected: missing scripts and templates fail the test.

- [ ] **Step 4: Implement the fixed wrapper**

`remote-client-launch.sh`:

- loads only `state/remote-server.json`;
- uses `/usr/bin/plutil -extract serverHost raw -o -`;
- requires `schemaVersion` exactly `1`, the target file mode `0600`, and an
  owner equal to the current user;
- validates strict dotted-decimal IPv4 and port exactly `1704`;
- exports `SNAPCAST_CONNECTION_STATUS_SOCKET`;
- never evaluates file contents.

Its final command is exactly:

```zsh
exec "$SUPPORT_DIR/bin/snapclient" "tcp://$host:$port" \
  --hostID "$REMOTE_CLIENT_ID" \
  --logsink "file:$LOG_DIR/client.log" \
  --logfilter '*:info'
```

The rendered wrapper defines `SUPPORT_DIR`, `LOG_DIR`, and
`REMOTE_CLIENT_ID` through `render_pair_template`. The replacement
`remote-client.plist.in` has one `ProgramArguments` element,
`@SUPPORT_DIR@/remote-client-launch.sh`, and sets
`SNAPCAST_CONNECTION_STATUS_SOCKET=@SUPPORT_DIR@/state/connection-status.sock`
alongside `PATH` and `SNAPCLIENT_COREAUDIO_DEVICE`.

`remote-endpoint.sh` accepts only:

```text
set-server <ipv4>
status
```

`set-server` writes the target atomically, verifies the wrapper can parse it,
then kickstarts `com.snapcast.remote-client` and
`com.snapcast.remote-wake-recovery`. It then polls
`SnapcastRemoteDiscovery --status --socket
"$SUPPORT_DIR/state/connection-status.sock"` every 500 ms for up to five
seconds. It exits `0` only after observing `connected`, otherwise exits `3`.
`status` invokes
`SnapcastRemoteDiscovery --status --socket
"$SUPPORT_DIR/state/connection-status.sock"` and passes through its
`connected` or `disconnected` result. It prints `unknown` and exits nonzero
when the query times out.

- [ ] **Step 5: Implement credential provisioning and remote install**

`pair-discovery.sh` provides:

- `pair_discovery_ensure_credentials <state-dir>`: writes
  `pair-discovery.json` with `openssl rand -hex 16` and
  `pair-discovery-secret` with `openssl rand 32`; if both already exist and
  validate, leave them untouched; if only one exists, fail rather than
  silently rotate;
- `pair_discovery_validate_credentials <state-dir>`: validates schema, exact
  lengths, no symlinks, and mode `0600` for files inside a mode `0700`
  directory;
- `pair_discovery_pin_remote_key <authenticated-ssh-target> <known-hosts>`:
  imports the remote public host key through the existing authenticated SSH
  connection and writes it under `pair-remote`.

The host-key function runs `ssh-keyscan -t ed25519,ecdsa,rsa 127.0.0.1`
inside the authenticated remote SSH session. It validates that every output
line starts with `127.0.0.1 `, rejects empty or malformed key lines, replaces
only the host field with `pair-remote`, and installs the result with mode
`0600`. This derives the trusted key from the existing authenticated session;
it does not trust a key fetched from the new candidate.

`install-remote-discovery.sh` installs `SnapcastRemoteDiscovery`, wrapper scripts, plists, credentials, remote target state, and the status socket directory. It starts discovery only after all files validate.

The installer stages files under the remote support directory's `state`
directory, validates executables with `/usr/bin/plutil`, `zsh -n`, credential
lengths, and modes, then moves files into place. It bootstraps the client and
discovery LaunchAgents only after staging succeeds. On failure it removes only
its own staging directory and does not bootstrap either service.

Modify `install-remote.sh` to invoke this installer after the Snapclient binary and audio helper have been copied. Replace the direct Snapclient target in `remote-client.plist.in` with `@SUPPORT_DIR@/remote-client-launch.sh`.

While the trust-establishing SSH session is still open, resolve the remote's
IPv4 address by running `/sbin/route -n get <current-source-ipv4>` and
`/usr/sbin/ipconfig getifaddr <interface>` on the remote, falling back to
`route -n get default` only when the source-specific route has no interface.
Validate strict dotted-decimal output and write that IPv4 as
`remote-control.json.host`. This is a one-time migration from a hostname or
stale address. Also write `pair-network.json` with the pair ID, the source
IPv4 used to reach the remote, the resolved remote IPv4, and both timestamps;
then call `update-pair-addresses.sh` so `pair.env` records the same last-known
IPv4 values. Subsequent repairs use only validated IPv4 candidates.

`pair-network-migration.sh` accepts no arguments. It loads the current
`pair.env` and `remote-control.json`, creates credentials when absent, pins the
current remote host key, invokes `install-remote-discovery.sh`, resolves and
records the remote's current IPv4 address through the same authenticated
session, and starts the services. It exits with status `2` and leaves files
unchanged when the last known remote is unreachable.

Stage local credential, known-host, network-state, and `remote-control.json`
replacements in the local state directory. Commit those replacements only
after the remote installer and IPv4 resolution succeed. Any earlier failure
removes the staging files and leaves the previous local configuration intact.

- [ ] **Step 6: Run shell checks and commit**

Run:

```sh
integration/test/test-install-remote-discovery.sh
zsh -n integration/scripts/remote-client-launch.sh \
  integration/scripts/remote-endpoint.sh \
  integration/scripts/pair-discovery.sh \
  integration/scripts/install-remote-discovery.sh \
  integration/scripts/pair-network-migration.sh
plutil -lint integration/launchagents/remote-client.plist.in \
  integration/launchagents/remote-discovery.plist.in
```

Expected: all pass.

```bash
git add integration/scripts/remote-client-launch.sh \
  integration/scripts/remote-endpoint.sh integration/scripts/pair-discovery.sh \
  integration/scripts/install-remote-discovery.sh \
  integration/scripts/pair-network-migration.sh \
  integration/scripts/install-remote.sh \
  integration/launchagents/remote-client.plist.in \
  integration/launchagents/remote-discovery.plist.in \
  integration/test/test-install-remote-discovery.sh
git commit -m "feat: install remote discovery services"
```

---

### Task 8: Agent Repair Outcomes and Console Presentation

**Files:**
- Modify: `native/Sources/StereoPairCore/ModeCoordinator.swift`
- Modify: `native/Sources/StereoPairCore/HardwareVolumeMonitor.swift`
- Modify: `native/Sources/StereoPairAgent/main.swift`
- Create: `native/Sources/StereoPairCore/PairNetworkRecovery.swift`
- Modify: `native/Sources/MacStereoPair/ConsoleViewModel.swift`
- Modify: `native/Sources/MacStereoPair/Resources/en.lproj/Localizable.strings`
- Modify: `native/Sources/MacStereoPair/Resources/zh-Hans.lproj/Localizable.strings`
- Modify: `native/Tests/StereoPairCoreTests/ModeCoordinatorTests.swift`
- Modify: `native/Tests/StereoPairCoreTests/HardwareVolumeMonitorTests.swift`
- Modify: `native/Tests/MacStereoPairTests/ConsoleViewModelTests.swift`

**Interfaces:**
- Consumes: `PairDiscoveryListener`, `RemoteEndpointRepairer`, `ModeCoordinator`.
- Produces:
  - `public struct PairNetworkPreparation: Sendable { public let outcome: PairNetworkOutcome }`
  - `public protocol PairNetworkPreparing: Sendable { func prepareForSnapcast(timeout: Duration) async -> PairNetworkPreparation }`
  - `public actor PairNetworkRecovery: PairNetworkPreparing`
  - `init(repairer: any RemoteEndpointRepairing, health: PairDiscoveryHealth, now: @escaping @Sendable () -> Date)`
  - `func receive(_ announcement: PairDiscoveryAnnouncement) async`
  - `public actor PairDiscoveryHealth`
  - `func record(_ issue: PairDiscoveryHealthIssue)`
  - `func clear(_ issue: PairDiscoveryHealthIssue)`
  - `func issues() -> [String]`
  - `public enum PairDiscoveryHealthIssue: String, Sendable`
  - `public enum PairDiscoverySnapshotPolicy { public static func apply(_ issues: [String], to snapshot: RuntimeSnapshot) -> RuntimeSnapshot }`
  - `ModeCoordinator.init(runner:supportDirectory:networkRecovery: (any PairNetworkPreparing)? = nil)`
  - Optional `networkOutcome: PairNetworkOutcome?` in `ModeTransitionResult`.
  - Agent starts the listener before accepting control requests.
  - Restart and snapcast-mode transitions call `prepareNetworkForSnapcast()`.
  - `ModeCoordinator` and `HardwareVolumeMonitor` build SSH calls through
    `PinnedSSHArguments`.

- [ ] **Step 1: Write failing mode-coordinator tests**

Add tests proving refresh happens before `set-mode.sh` and failure does not skip local restart:

```swift
func testSnapcastPreparesNetworkBeforeLocalModeChange() async throws {
    let recorder = RecordingNetworkRecovery(outcome: .sourceAddressChanged)
    let coordinator = ModeCoordinator(
        runner: runner,
        supportDirectory: temporaryDirectory(),
        networkRecovery: recorder
    )
    let result = try await coordinator.setMode(.snapcast)
    XCTAssertEqual(result.networkOutcome, .sourceAddressChanged)
    XCTAssertEqual(await recorder.calls(), ["prepare"])
    XCTAssertEqual(await runner.firstExecutable(), "/bin/zsh")
    let ssh = await runner.calls()[1]
    XCTAssertEqual(ssh.executable, "/usr/bin/ssh")
    XCTAssertTrue(ssh.arguments.contains("HostKeyAlias=pair-remote"))
    XCTAssertTrue(ssh.arguments.contains("GlobalKnownHostsFile=/dev/null"))
}

func testSystemModeSkipsNetworkRecovery() async throws {
    let recorder = RecordingNetworkRecovery(outcome: .unchanged)
    let coordinator = ModeCoordinator(
        runner: runner,
        supportDirectory: temporaryDirectory(),
        networkRecovery: recorder
    )
    _ = try await coordinator.setMode(.system)
    XCTAssertTrue(await recorder.calls().isEmpty)
}

func testNetworkFailureDoesNotSkipLocalRestart() async throws {
    let recorder = RecordingNetworkRecovery(outcome: .remoteUnavailable)
    let coordinator = ModeCoordinator(
        runner: runner,
        supportDirectory: temporaryDirectory(),
        networkRecovery: recorder
    )
    let result = try await coordinator.setMode(.snapcast)
    XCTAssertEqual(result.networkOutcome, .remoteUnavailable)
    XCTAssertEqual(await runner.calls().count, 1)
}

actor CountingRepairer: RemoteEndpointRepairing {
    private var repairs = 0
    private let known: PairDiscoveryAnnouncement?

    init(known: PairDiscoveryAnnouncement? = nil) {
        self.known = known
    }

    func lastKnownAnnouncement(at: Date) async throws -> PairDiscoveryAnnouncement? {
        known
    }

    func repair(using announcement: PairDiscoveryAnnouncement) async throws -> PairNetworkOutcome {
        repairs += 1
        return .remoteUnavailable
    }

    func count() -> Int { repairs }
}

func testBackgroundAndManualRepairsShareTheFiveSecondLimiter() async {
    let clock = TestClock(start: 1_700_000_000)
    let announcement = PairDiscoveryAnnouncement(
        sourceIPv4: "192.0.2.11",
        receivedAt: clock.date
    )
    let repairer = CountingRepairer(known: announcement)
    let recovery = PairNetworkRecovery(
        repairer: repairer,
        health: PairDiscoveryHealth(),
        now: { clock.date }
    )
    await recovery.receive(announcement)
    await recovery.receive(announcement)
    XCTAssertEqual(await repairer.count(), 1)
    _ = await recovery.prepareForSnapcast(timeout: .milliseconds(10))
    XCTAssertEqual(await repairer.count(), 1)
    clock.advance(seconds: 5)
    _ = await recovery.prepareForSnapcast(timeout: .seconds(1))
    XCTAssertEqual(await repairer.count(), 2)
}

func testDiscoveryIssuesDegradeActiveModeButNotSystemMode() {
    var active = RuntimeSnapshot.fixture(mode: .snapcast, health: .healthy, issues: [])
    active = PairDiscoverySnapshotPolicy.apply(
        ["Discovery socket is unavailable"],
        to: active
    )
    XCTAssertEqual(active.health, .degraded)
    XCTAssertEqual(active.issues, ["Discovery socket is unavailable"])

    var system = RuntimeSnapshot.fixture(mode: .system, health: .disabled, issues: [])
    system = PairDiscoverySnapshotPolicy.apply(
        ["Discovery socket is unavailable"],
        to: system
    )
    XCTAssertEqual(system.health, .disabled)
}

func testNoCandidateOrAnnouncementReturnsRemoteUnavailable() async {
    let repairer = CountingRepairer(known: nil)
    let recovery = PairNetworkRecovery(
        repairer: repairer,
        health: PairDiscoveryHealth(),
        now: Date.init
    )
    let result = await recovery.prepareForSnapcast(
        timeout: .milliseconds(20)
    )
    XCTAssertEqual(result.outcome, .remoteUnavailable)
    XCTAssertEqual(await repairer.count(), 0)
}
```

- [ ] **Step 2: Write failing console tests**

Cover:

- address changed displays the localized changed message;
- `.migrated` displays the same successful migration message as address
  changes;
- authentication failure displays the localized warning;
- host-key mismatch displays a security warning and remains actionable;
- broadcast-unavailable returns the localized unavailable message;
- unchanged restart clears the previous message;
- existing agent errors still take precedence after refresh.
- remote hardware-volume reads still use the pinned host even after the
  `remote-control.json` address changes.

- [ ] **Step 3: Run tests to verify failure**

Run:

```sh
swift test --package-path native --filter ModeCoordinatorTests
swift test --package-path native --filter ConsoleViewModelTests
```

Expected: compilation fails for the new recovery seam and result fields.

- [ ] **Step 4: Implement the Agent wiring**

Create one `RemoteEndpointRepairer`. Start `PairDiscoveryListener` with support-directory credentials. If credential files do not yet exist, keep the listener disabled and return `configurationError`.

Construct and start the listener before `UnixControlServer.start()`. A missing
or invalid credential file records the configuration issue and leaves the
listener disabled. A socket bind error records the socket issue and leaves the
listener disabled. In both cases the Agent still starts the control server and
manual recovery still tries the last known remote address. A successful
listener start clears the corresponding health issue.

Create one `PairNetworkRecovery` before the listener. Wire the listener's
announcement callback to that actor so a valid background announcement repairs
the remote endpoint even when the user has not pressed the restart button:

```swift
let health = PairDiscoveryHealth()
let credentials = try PairDiscoveryCredentials.load(
    from: supportDirectory.appendingPathComponent("state")
)
let repairer = RemoteEndpointRepairer(
    runner: commandRunner,
    supportDirectory: supportDirectory,
    localAddress: { candidate in
        await LocalIPv4Resolver(runner: commandRunner)
            .address(routingTo: candidate)
    }
)
let recovery = PairNetworkRecovery(
    repairer: repairer,
    health: health,
    now: Date.init
)
let listener = PairDiscoveryListener(
    socket: try SystemPairDiscoverySocket(port: 47824),
    credentials: credentials,
    onAnnouncement: { announcement in
        await recovery.receive(announcement)
    },
    now: Date.init
)
try await listener.start()
```

`PairNetworkRecovery.receive` is the only background repair entry point. The
manual `prepareForSnapcast(timeout:)` path calls the same actor and the same
five-second limiter; do not create a second SSH repair loop.
After a successful repair, remember the completion time and ignore queued
announcements whose `receivedAt` is at or before that time. This prevents a
burst that accumulated during the SSH call from immediately causing another
repair after the remote has reconnected.

Replace the hand-built SSH arrays in `ModeCoordinator` and
`HardwareVolumeMonitor` with `PinnedSSHArguments`. This ensures a repaired IPv4
address also works for later mode changes, remote audio-profile calls, and
hardware-volume reads. Initial remote setup in `native-setup-helper.sh` remains
the explicit trust-establishing SSH path; it pins the key before runtime
commands switch to the fixed alias.

Add `PairDiscoveryHealth` in `PairNetworkRecovery.swift`. It records only these
fixed issue codes:

```text
Discovery socket is unavailable
Discovery configuration is invalid
Remote discovery host key does not match
```

Use enum cases `discoverySocketUnavailable`,
`discoveryConfigurationInvalid`, and `hostKeyMismatch`. Store them in a
`Set`, return their raw values sorted, and never persist them. The Agent
appends `await health.issues()` to each runtime snapshot. Socket bind failures
record the first code; missing or invalid credentials record the second;
background or manual repair classified as `hostKeyMismatch` records the third.
A successful credential load clears the configuration issue and a successful
listener start clears the socket issue. A successful repair clears only
`hostKeyMismatch`. No address, hostname, username, packet, or secret may appear
in these strings.

When discovery issues are present and the snapshot mode is `.snapcast` or
`.transitioning`, promote a `.healthy` snapshot to `.degraded`. Do not promote
`.disabled` system-audio snapshots and do not downgrade `.failed`.
`updateSnapshot()` calls `PairDiscoverySnapshotPolicy.apply(await health.issues(), to: snapshot)`
before storing the value.

Add a `prepareNetworkForSnapcast()` method to `ModeCoordinator`:

1. Try the last known remote address through the same strict SSH helper.
2. If that is unavailable, wait for a validated announcement from the listener
   for the remaining timeout.
3. Repair at most once per five seconds through the shared recovery actor.
4. Never skip local mode restoration or full service restart because remote repair failed.

`PairNetworkRecovery.prepareForSnapcast(timeout:)` first attempts the last
known address from `RemoteEndpointRepairer.lastKnownAnnouncement(at:)`. A
successful attempt returns immediately. `hostKeyMismatch`, authentication
failure, and configuration failure also return immediately. `remoteUnavailable`
waits for the next announcement delivered by `receive`; an announcement that
arrives during the five-second cooldown waits until the cooldown expires. The
method uses `timeout` (the Agent passes 20 seconds), stores only
`PairNetworkPreparation(outcome:)`, and never throws through
`ModeCoordinator`; local restart behavior remains independent.

Implement the wait with one checked continuation stored in
`waitingPreparation`. `receive` performs its rate-limited repair before
resuming that continuation. `prepareForSnapcast` races the continuation against
`Task.sleep(for: timeout)` and clears the continuation on timeout or
cancellation. A second manual request while one is waiting returns
`.remoteUnavailable` instead of replacing or leaking the first continuation.

Keep `ControlRequest.restartPair` unchanged. Raise the
`UnixControlTransport` timeout for `.restartPair` and `.setAudioMode` to 60
seconds so the repair window cannot exceed the client deadline.

- [ ] **Step 5: Implement localized presentation**

Map each `PairNetworkOutcome` to one resource key:

```text
network.unchanged
network.migrated
network.sourceAddressChanged
network.remoteAddressChanged
network.remoteUnavailable
network.authenticationFailed
network.hostKeyMismatch
network.configurationError
network.permissionDenied
```

English and Simplified Chinese values must both exist. Do not display raw
packet data, addresses, usernames, or secret-related errors.

In `ConsoleViewModel.setMode`, refresh the snapshot first, then assign the
localized network message or Agent error. In `restartServices`, preserve the
existing rule that a real Agent error takes precedence, otherwise use the
network outcome message. Assigning a message before `refresh()` is forbidden
because the current refresh path clears it.

- [ ] **Step 6: Run tests and commit**

Run:

```sh
swift test --package-path native --filter ModeCoordinatorTests
swift test --package-path native --filter ConsoleViewModelTests
swift test --package-path native
```

Expected: all pass.

```bash
git add native/Sources/StereoPairCore/ModeCoordinator.swift \
  native/Sources/StereoPairCore/HardwareVolumeMonitor.swift \
  native/Sources/StereoPairAgent/main.swift \
  native/Sources/StereoPairCore/PairNetworkRecovery.swift \
  native/Sources/MacStereoPair/ConsoleViewModel.swift \
  native/Sources/MacStereoPair/Resources/en.lproj/Localizable.strings \
  native/Sources/MacStereoPair/Resources/zh-Hans.lproj/Localizable.strings \
  native/Tests/StereoPairCoreTests/ModeCoordinatorTests.swift \
  native/Tests/StereoPairCoreTests/HardwareVolumeMonitorTests.swift \
  native/Tests/MacStereoPairTests/ConsoleViewModelTests.swift
git commit -m "feat: recover disconnected pairs from discovery"
```

---

### Task 9: Install Lifecycle, Migration, and Required Assets

**Files:**
- Modify: `integration/scripts/install-local.sh`
- Modify: `integration/scripts/install-native.sh`
- Modify: `integration/scripts/install-lifecycle.sh`
- Modify: `integration/scripts/install-product.sh`
- Modify: `integration/scripts/uninstall-local.sh`
- Modify: `integration/scripts/uninstall-remote.sh`
- Modify: `integration/test/test-install-lifecycle.sh`
- Modify: `integration/test/test-control-agent-install.sh`
- Modify: `integration/test/test-native-app-packaging.sh`

**Interfaces:**
- Consumes: `SnapcastRemoteDiscovery`, `pair-discovery.sh`, and new remote scripts/templates.
- Produces:
  - Required-asset and digest coverage for every new installed file.
  - Backup/restore coverage for local discovery scripts and the
    `pair-discovery.json`, `pair-discovery-secret`, `pair-network.json`, and
    `ssh_known_hosts` state files.
  - Upgrade path that preserves pair and discovery configuration.
  - Uninstall path that removes local and remote discovery services.

- [ ] **Step 1: Write failing lifecycle tests**

Extend temporary install trees and assert:

- missing `SnapcastRemoteDiscovery` selects `repair`;
- missing remote wrapper/helper selects `repair`;
- same-version force reinstall preserves pair ID and discovery secret;
- upgrade does not regenerate credentials;
- local uninstall removes only local discovery files;
- remote uninstall removes the remote discovery LaunchAgent, wrapper, status
  socket, remote target state, and remote credential copies;
- existing IPv4 pair with reachable remote migrates and starts discovery;
- failed migration leaves previous files and services intact.

- [ ] **Step 2: Run tests to verify failure**

Run:

```sh
integration/test/test-install-lifecycle.sh
integration/test/test-control-agent-install.sh
integration/test/test-native-app-packaging.sh
```

Expected: tests fail because new assets are not installed or listed.

- [ ] **Step 3: Install local assets**

Install `SnapcastRemoteDiscovery` beside `StereoPairAgent`. Render/install
`pair-discovery.sh`, `pair-network-migration.sh`, and
`install-remote-discovery.sh`, and `update-pair-addresses.sh`. Add the
discovery executable and scripts to:

- `installation_required_assets_exist`;
- `installation_asset_digest`;
- `backup_installation_assets`;
- `restore_installation_assets`.

Ensure local installation creates source credentials only when a remote is configured.
Create the state directory with mode `0700`; create credential, network, and
known-host files with mode `0600`. Back up and restore these four files by
copy, not by regenerating them. Never include them in the installation
manifest digest or diagnostics.

- [ ] **Step 4: Implement legacy migration**

On local install with an existing remote configuration:

1. If credentials already exist, validate and preserve them.
2. If missing, run the fixed `pair-network-migration.sh` against the last
   known remote.
3. Require strict SSH and pinned host identity when the known-host entry already exists.
4. Install the remote discovery assets and credentials transactionally.
5. Start discovery only after the endpoint state and credentials validate.
6. If the old remote is unreachable, leave local files intact and report that remote setup must be rerun.

The operation must be idempotent and must never generate a new secret during a normal upgrade.

- [ ] **Step 5: Update uninstall and manifest behavior**

Uninstall:

- local uninstall boots out no remote service and deletes only local
  `SnapcastRemoteDiscovery`, discovery scripts, credential copies, endpoint
  state, status socket, and local known-hosts entry;
- remote uninstall boots out and removes `com.snapcast.remote-discovery`;
- remote uninstall removes status socket, target state, credentials, wrapper,
  and discovery executable;
- never deletes unrelated Snapcast binaries or audio state.

Force reinstall:

- replaces program and service files;
- preserves pair configuration, pair ID, secret, known host, and last endpoint;
- leaves remote credentials unchanged.

- [ ] **Step 6: Run lifecycle tests and commit**

Run:

```sh
integration/test/test-install-lifecycle.sh
integration/test/test-control-agent-install.sh
integration/test/test-native-app-packaging.sh
integration/test/test-public-tree-privacy.sh
```

Expected: all pass.

```bash
git add integration/scripts/install-local.sh \
  integration/scripts/install-native.sh \
  integration/scripts/install-lifecycle.sh \
  integration/scripts/install-product.sh \
  integration/scripts/uninstall-local.sh \
  integration/scripts/uninstall-remote.sh \
  integration/test/test-install-lifecycle.sh \
  integration/test/test-control-agent-install.sh \
  integration/test/test-native-app-packaging.sh
git commit -m "feat: install and migrate peer discovery"
```

---

### Task 10: Documentation, Full Checks, and Hardware Acceptance

**Files:**
- Modify: `docs/architecture.md`
- Modify: `docs/installation.md`
- Modify: `docs/native-console.md`
- Modify: `docs/troubleshooting.md`
- Modify: `docs/hardware-acceptance.md`
- Modify: `native/Packaging/MacStereoPair-Info.plist` only if the product version is intentionally bumped
- Modify: `AGENTS.md` only if a new required release check is added

**Interfaces:**
- Consumes: completed implementation from Tasks 1-9.
- Produces: operator documentation, diagnostic guidance, and repeatable two-Mac acceptance evidence.

- [ ] **Step 1: Update operational documentation**

Document:

- the discovery port and same-broadcast-domain requirement;
- why neither IP nor LocalHostName is a stable identity;
- when broadcasts occur and why they stop;
- permission/firewall behavior;
- how to rerun remote setup when migration was impossible;
- how to rotate discovery credentials by rerunning remote setup;
- that addresses and pair secrets are redacted from diagnostics.

- [ ] **Step 2: Add user-facing troubleshooting cases**

Add exact checks for:

```text
Remote channel offline and no discovery packet
Discovery packet rejected by authentication
SSH host-key mismatch
Broadcast blocked by VLAN, VPN, or client isolation
Remote discovery service not running
```

Commands must use fixed local LaunchAgent IDs and must not print credentials.

- [ ] **Step 3: Run all automated required checks**

Run the complete block from `AGENTS.md`:

```sh
./integration/scripts/build-macos.sh
swift test --package-path native
swift build --package-path native -c release
integration/test/test-pair-config.sh
integration/test/test-audio-levels.sh
integration/test/test-audio-profile.sh
integration/test/test-capture-ring.sh
integration/test/test-fifo-reader-resilience.sh
integration/test/test-fifo-resilience.sh
integration/test/test-coreaudio-capture.sh
integration/test/test-health-check.sh
integration/test/test-pair-routing.sh
integration/test/test-public-tree-privacy.sh
integration/test/test-watchdog-recovery.sh
integration/test/test-wake-recovery.sh
integration/test/test-control-plane.sh
integration/test/test-deployment-target.sh
integration/test/test-mode-transitions.sh
integration/test/test-install-lifecycle.sh
integration/test/test-control-agent-install.sh
integration/test/test-native-app-packaging.sh
integration/test/test-homebrew-formula.sh
integration/test/test-native-release.sh --automated-only
integration/scripts/check-deployment-target.sh
zsh -n integration/scripts/*.sh integration/test/*.sh
plutil -lint integration/launchagents/*.plist.in
./scripts/check-public-tree.sh
```

Also run each new focused test from Tasks 1-9.

- [ ] **Step 4: Run upstream tests**

Run:

```sh
cmake --build .build-tests -j "$(sysctl -n hw.logicalcpu)"
./bin/snapcast_test --reporter compact
```

Expected: all upstream tests pass.

- [ ] **Step 5: Perform two-Mac acceptance**

Run the hardware acceptance procedure in the design spec. Record:

- Mac models and CPU architectures;
- macOS versions;
- BlackHole versions;
- whether the network permits broadcasts;
- observed packet size and stop-on-reconnect behavior;
- source-only, remote-only, and simultaneous address changes;
- LocalHostName changes;
- unavailable-network behavior.

Do not record usernames, private addresses, hostnames, or secrets in the committed acceptance report.

- [ ] **Step 6: Commit**

```bash
git add docs/architecture.md docs/installation.md docs/native-console.md \
  docs/troubleshooting.md docs/hardware-acceptance.md \
  native/Packaging/MacStereoPair-Info.plist AGENTS.md
git commit -m "docs: document authenticated peer discovery"
```

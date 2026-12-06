# Authenticated LAN Peer Recovery Design

## Status

Approved for implementation planning.

## Problem

The stereo pair currently stores IPv4 addresses in three places:

- `pair.env` stores the remote SSH target and the source Snapserver target.
- `remote-control.json` stores the remote SSH target used by the control
  Agent.
- The remote Snapclient launchd plist stores the source Snapserver target.

DHCP can change either Mac's address. Restarting launchd services does not
repair those stale targets because every service is restarted with the same
old address. The top-right restart button therefore cannot recover a pair
after a common LAN address change.

Bonjour `.local` names improve the common case, but LocalHostName is also
user-editable and can change. The recovery mechanism must not depend on either
the current IPv4 address or a mutable hostname.

## Goals

- Let the remote Mac announce that it is disconnected and looking for its
  paired source Mac.
- Let the source Mac identify the exact remote pair from an authenticated
  LAN announcement and repair both endpoints automatically.
- Recover when either Mac changes IP address, hostname, or both.
- Keep all discovery packets small and send them only while disconnected.
- Limit automatic reconnect attempts and prevent replay or spoofing from
  causing uncontrolled SSH attempts.
- Keep the control protocol fixed-command and owner-only.
- Preserve strict SSH host-key verification while connecting to a new IP.
- Preserve macOS 13 compatibility and existing audio behavior.

## Non-Goals

- Discovering arbitrary Snapcast clients.
- Scanning address ranges or browsing unrelated services.
- Crossing VLAN boundaries, VPNs, or networks that block broadcast traffic.
- Recovering when both Macs have stale addresses and neither the source Agent
  nor the remote discovery service can exchange traffic.
- Replacing Snapcast synchronization, audio routing, volume handling, or
  real-time audio code.

## Architecture

The remote Mac becomes a bounded, authenticated caller. The source Agent is
the listener and repair coordinator:

```text
Remote Snapclient
    |
    | connection-state datagrams over a local Unix socket
    v
Remote discovery service
    |
    | disconnected: authenticated UDP broadcast every 1 second
    v
Source StereoPairAgent discovery listener
    |
    | validate shared secret, pair ID, freshness, and rate limit
    | packet source IP is only a candidate
    v
Strict SSH to candidate with pinned host key
    |
    | fixed remote endpoint helper
    v
Remote client target updated and relaunched
    |
    | successful connection state
    v
Remote discovery broadcasts stop
```

No hostname is trusted or required after initial pairing. Both address changes
converge through the same path:

- If the source IP changes, the remote client cannot reach the old target and
  starts broadcasting.
- If the remote IP changes, its broadcast arrives at the source from the new
  address and provides the repair candidate.
- If both addresses change at the same time, the remote broadcast still
  reaches the source on the shared broadcast domain and the source sends its
  current address during repair.

## Components

### Snapclient Connection Reporter

The patched remote Snapclient exposes an optional connection-state reporter,
enabled only through the remote LaunchAgent environment:

```text
SNAPCAST_CONNECTION_STATUS_SOCKET=/path/to/status.sock
```

The reporter sends fixed small datagrams to a local Unix datagram socket:

- `disconnected` when the process starts;
- `connected` after the Snapserver hello exchange and server settings are
  accepted;
- `disconnected` when `Controller::reconnect` begins;
- a one-second heartbeat while connected.

The send is non-blocking and occurs on the network/controller event path. It
must not execute from or block the real-time audio callback. Missing
heartbeats for three seconds are treated as disconnected.

The state socket is created by the remote discovery service in an owner-only
directory. The client ignores send failures so discovery cannot affect audio
playback.

### Remote Discovery Service

A new per-user LaunchAgent, `com.snapcast.remote-discovery`, runs on the remote
Mac. It:

- owns the local status socket;
- reads the pair ID and shared discovery secret from owner-only state;
- considers the client connected only while heartbeats remain fresh;
- sends no traffic while the client is connected;
- after a short disconnect delay, sends one authenticated UDP broadcast per
  second with slight jitter;
- stops broadcasting immediately when fresh connected heartbeats return;
- exits cleanly on SIGTERM and recreates its socket on restart.

Broadcasts are sent to the limited IPv4 broadcast address and to VLAN-local
directed broadcast addresses on active IPv4 interfaces. No unicast address
range is enumerated or scanned.

### Discovery Packet

The packet is a fixed binary format under 128 bytes:

```text
magic | version | message type | pair ID | UTC timestamp | nonce | HMAC
```

The HMAC covers every preceding field using a 32-byte shared secret generated
during pairing. The payload contains no username, password, hostname, server
endpoint, executable path, or command.

The timestamp must be within 30 seconds of the source clock. A 128-bit random
nonce is retained in a bounded 60-second cache, so a captured packet cannot be
replayed during its freshness window. Clock synchronization failures therefore
fail closed rather than weakening authentication.

The source accepts a packet only when:

- the magic, version, and message type are supported;
- the pair ID matches the configured pair;
- the HMAC verifies in constant time;
- the timestamp is fresh and the nonce has not already been accepted;
- the packet source address is a usable non-loopback IPv4 address.

HMAC details and secret creation use CryptoKit on macOS. Secret material is
never written to logs, metrics, diagnostics, or the repository.

### Source Discovery Listener

`StereoPairAgent` hosts a discovery listener bound to the fixed LAN discovery
UDP port on all IPv4 interfaces. The listener performs only parsing,
validation, rate limiting, and dispatch. It does not block the control socket
or snapshot refresh loop.

A valid announcement schedules one repair attempt at most every five seconds
per pair. Invalid packets and replay attempts are ignored without logging
private addresses. The listener reports socket or permission failures as a
degraded health issue.

### Repair Coordinator

The source uses the UDP packet's kernel-provided source IP only as a candidate.
It then:

1. Connects to that candidate through the fixed SSH maintenance path.
2. Uses `HostKeyAlias=pair-remote` so the pinned remote host key is independent
   of the candidate IP and any hostname.
3. Verifies the pinned remote SSH host key with `StrictHostKeyChecking=yes`.
4. Invokes the fixed remote endpoint helper.
5. Sends the source Mac's current non-loopback IPv4 address and port `1704`.
6. Updates the remote client target, restarts the remote client, and verifies
   that a connected heartbeat resumes.
7. Records the successful remote candidate and source address in
   `pair-network.json`.

A failed or spoofed candidate cannot redirect SSH because the host key is
pinned. The candidate cannot supply a command or path to execute.

### Remote Client Wrapper

The remote client LaunchAgent will call a fixed wrapper instead of embedding a
server address in the plist. The wrapper reads:

```text
~/Library/Application Support/Snapcast/state/remote-server.json
```

and builds the Snapclient argument list from schema-validated fields:

```json
{
  "schemaVersion": 1,
  "serverHost": "192.0.2.10",
  "serverPort": 1704
}
```

The remote endpoint helper accepts only a validated IPv4 address and fixed
port, writes this file atomically, validates the resulting plist and wrapper
state, then restarts the client and wake-recovery services.

## Pairing and Secrets

Initial or replacement pairing remains an explicit SSH-authorized operation.
The source:

- creates a random pair ID and 32-byte discovery secret;
- stores its copy with mode `0600`;
- installs the remote discovery service, client wrapper, and remote copy of
  the secret through the authenticated SSH session;
- records the remote public host key under the stable
  `HostKeyAlias=pair-remote`;
- starts the remote discovery service.

Re-running remote setup rotates both values and reinstalls the remote helper.
Uninstall removes both copies. The secret is excluded from redacted and
unredacted diagnostics.

## State and Configuration

`pair.env` keeps its existing public pairing fields. `REMOTE_HOST` and
`SOURCE_HOST` are treated as the last known addresses, not permanent
identities. Environment overrides remain authoritative through
`pair-config.sh`.

The source maintains:

```text
state/pair-discovery.json
state/pair-network.json
state/pair-discovery-secret
state/ssh_known_hosts
```

with owner-only permissions. Example network state:

```json
{
  "schemaVersion": 1,
  "pairId": "opaque-identifier",
  "sourceAddress": "192.0.2.10",
  "remoteAddress": "192.0.2.11",
  "lastDiscoveredAt": "2026-12-06T00:00:00Z",
  "lastRepairedAt": "2026-12-06T00:05:00Z"
}
```

`pair-discovery.json` contains only the schema version and 32-character hex
pair ID. The secret remains in the separate 32-byte
`pair-discovery-secret` file so credential loading can enforce permissions
without ever placing secret bytes in JSON, logs, or diagnostics.

The remote maintains the same pair ID and a separate copy of the discovery
secret. Address and secret files are written atomically and must never be
committed.

## Restart Button and Automatic Recovery

The fixed `.restartPair` request remains unchanged:

1. It asks the discovery listener to perform an immediate repair window.
2. It uses the last known remote address for a direct strict-SSH attempt.
3. If that fails, it waits briefly for an authenticated remote announcement.
4. It repairs the endpoint when a valid announcement arrives.
5. It performs the normal local and remote full-service restart.
6. It returns a typed network outcome to the console.

The background listener can also repair an announced address change without
the user pressing the button. The button remains a deterministic manual
recovery and restart action.

## Outcomes and Error Handling

Typed outcomes include:

- `unchanged`
- `migrated`
- `sourceAddressChanged`
- `remoteAddressChanged`
- `remoteUnavailable`
- `pairAuthenticationFailed`
- `hostKeyMismatch`
- `configurationError`
- `networkPermissionDenied`

Behavior:

- Invalid packets are ignored and do not alter files.
- Replayed packets are ignored.
- A host-key mismatch stops automatic repair and requires user action.
- SSH failure leaves the previous remote target intact.
- A remote endpoint write or restart failure reports a remote warning.
- A source socket bind or local-network permission failure appears as a health
  issue.
- Broadcast-blocked networks eventually return `remoteUnavailable`; they are
  not probed with an address scan.
- Existing local audio continues when remote discovery fails.

## Implementation Boundaries

- `client/controller.*`: optional non-real-time connection-state reporting.
- `client/`: a small Unix datagram reporter with no audio-path changes.
- New native remote discovery target: authenticated 1 Hz broadcasts,
  connection-state monitoring, and owner-only local socket.
- Isolated discovery listener module inside `StereoPairAgent`: packet
  validation, replay protection, rate limiting, and repair dispatch.
- `native/Sources/StereoPairCore/ModeCoordinator.swift`: immediate discovery
  window and typed repair outcomes.
- New remote endpoint helper and client wrapper scripts.
- Remote launchd templates and installation lifecycle for the wrapper and
  discovery service.
- `pair-config.sh` and pairing scripts: secret provisioning, pair ID, address
  state, and strict SSH options.
- Console resources: categorized localized messages for repair and failure.
- Architecture, installation, native-console, and troubleshooting docs.

## Security

- Discovery packets are authenticated with HMAC-SHA256 and reject replay.
- A broadcast address is never trusted as a command destination.
- SSH host identity remains pinned independently of IP and hostname.
- Every post-pairing source-to-remote SSH maintenance command uses the
  dedicated known-hosts file and `HostKeyAlias=pair-remote`, including mode
  changes and hardware-volume reads.
- Auto-repair attempts are rate-limited.
- The helper accepts one validated IPv4 address and a fixed port only.
- No LAN scan, arbitrary executable, shell fragment, or caller-provided path is
  introduced.
- Discovery secrets and endpoint files use mode `0600`.
- HTTP and TCP control remain bound to localhost; the existing UDP discovery
  port is documented as LAN-facing and protected by the shared secret.

## Testing

### Snapclient and discovery tests

- The reporter emits startup, connected, heartbeat, and disconnected events.
- Sends are non-blocking and failures do not affect client operation.
- Missing heartbeats mark the remote disconnected after three seconds.
- Broadcasts occur only while disconnected.
- Broadcast cadence is one second with jitter and no duplicate bursts.
- Packet size remains below the fixed limit.

### Protocol tests

- HMAC known-answer vectors pass.
- Modified fields, invalid magic, unsupported versions, and wrong pair IDs are
  rejected.
- Replayed counters or timestamps are rejected.
- Constant-time comparison is used.
- A valid packet produces only a candidate address.
- Repair attempts are limited to once per five seconds.

### Repair tests

- Source and remote address changes produce the correct typed outcomes.
- Legacy installations migrate when the old address is still reachable.
- Spoofed candidates fail pinned SSH without remote changes.
- Host-key mismatch stops repair.
- Remote target updates atomically and the wrapper validates the address.
- Failed SSH or remote writes leave the previous target intact.
- Local audio and control remain available when discovery fails.

### Repository checks

Run checks covering changed C++, Swift, shell, launchd, installation,
packaging, privacy, deployment target, and discovery socket permissions.
Before release, run the complete required check list in `AGENTS.md`.

### Hardware acceptance

On two Macs:

1. Complete normal pairing and confirm no discovery broadcasts while both
   channels are connected.
2. Change the source Mac's DHCP address and confirm the remote broadcasts,
   the source repairs the remote endpoint, and both channels reconnect.
3. Change the remote Mac's DHCP address and repeat.
4. Change both addresses together and repeat.
5. Change either Mac's LocalHostName and confirm recovery is unaffected.
6. Put the Macs on isolated clients or separate VLANs and confirm the console
   reports that discovery is unavailable without scanning.
7. Capture packet sizes and verify traffic stops after reconnection.

Record macOS, CPU architecture, BlackHole versions, and whether the network
allows broadcast traffic in the acceptance notes.

## Acceptance Criteria

- The pair no longer depends on saved IP addresses or LocalHostNames after
  initial pairing.
- A disconnected remote announces itself at most once per second with an
  authenticated packet under 128 bytes.
- The source can identify the exact paired remote and repair both endpoints
  without scanning.
- IPv4 and hostname changes on either Mac recover automatically.
- Invalid, replayed, and spoofed announcements cannot redirect SSH or modify
  configuration.
- Discovery traffic stops after both clients reconnect.
- Broadcast-restricted networks fail closed with clear status.
- Existing audio format, clock, synchronization, routing, and volume behavior
  remain unchanged.
- Required automated checks and two-Mac acceptance pass.

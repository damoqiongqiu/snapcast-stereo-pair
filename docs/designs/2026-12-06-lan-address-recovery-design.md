# LAN Address Recovery Design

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

The two Macs have stable Bonjour LocalHostNames, and the remote `.local` name
resolves from the source Mac. Using those stable names removes the recurring
address dependency while retaining an explicit migration path for existing
IPv4-based installations.

## Goals

- Make the top-right restart action detect LAN endpoint changes.
- Automatically migrate an existing pair from raw IPv4 targets to stable
  `.local` hostnames when both Macs are reachable.
- Keep the control protocol limited to fixed commands with no caller-supplied
  executable paths, hostnames, or shell fragments.
- Preserve environment overrides as the highest-priority pairing input.
- Repair source-address and remote-address changes without scanning the LAN.
- Preserve SSH host-key validation while changing from an IP target to a
  `.local` target.
- Return clear outcomes for unchanged, repaired, unreachable, unsafe, and
  failed states.
- Preserve macOS 13 compatibility.

## Non-Goals

- Discovering unknown Macs by scanning the LAN or browsing all Bonjour
  services.
- Replacing Snapcast synchronization, audio routing, volume handling, or
  real-time audio code.
- Supporting a pairing when both stored addresses are stale and neither
  stable hostname is available.
- Exposing network configuration controls in the native console.

## Architecture

The control App remains a control plane. The address repair logic belongs to
a fixed installed maintenance script, not to the UI or an arbitrary command
request:

```text
Native console
    |
    | fixed .restartPair request
    v
StereoPairAgent
    |
    +---- refresh-pair-addresses.sh
    |         |
    |         +---- current local IPv4
    |         +---- resolve source.local / remote.local
    |         +---- migrate legacy pair configuration
    |         +---- update pair-network.json
    |         +---- update dedicated SSH known_hosts
    |         +---- update remote launchd plist when needed
    |
    +---- set-mode.sh
    +---- fixed remote helper over SSH
```

Stable source and remote `.local` names become the canonical service
endpoints. Raw IPv4 remains useful only as the bootstrap target for a legacy
migration.

## Configuration and State

### Pair configuration

`pair.env` keeps its current schema and fields. After a successful migration:

- `REMOTE_HOST` is the remote Mac's `<LocalHostName>.local`.
- `SOURCE_HOST` is the source Mac's `<LocalHostName>.local`.

Environment variables continue to override file values through
`pair-config.sh`. A one-time explicit override can still pin an address for
diagnostics or automation, but normal saved configuration uses stable names.

### Network state

The source Mac maintains a private state file:

```text
~/Library/Application Support/Snapcast/state/pair-network.json
```

Its fixed schema is:

```json
{
  "schemaVersion": 1,
  "source": {
    "hostname": "source-mac.local",
    "addresses": ["192.0.2.10"]
  },
  "remote": {
    "hostname": "remote-mac.local",
    "addresses": ["192.0.2.11"]
  },
  "lastCheckedAt": "2026-12-06T00:00:00Z"
}
```

Address arrays contain only non-loopback IPv4 values observed through name
resolution or the active default route. The file is written atomically with
mode `0600`. It is local operational state and must never be committed.

### SSH trust

Automatic remote maintenance uses:

```text
~/Library/Application Support/Snapcast/state/ssh_known_hosts
```

The migration obtains the remote public host keys through the already trusted
SSH connection, adds them under the stable `.local` name, and uses
`StrictHostKeyChecking=yes` with this dedicated file afterward. Host-key
verification is never disabled.

## Restart Data Flow

The fixed `.restartPair` request remains unchanged. The Agent performs:

1. Run `refresh-pair-addresses.sh`.
2. Load and validate pair configuration through `pair-config.sh`.
3. Detect the source Mac's current non-loopback IPv4 address.
4. Resolve the configured source and remote `.local` names.
5. For an existing IPv4 installation, use the still-reachable IP once to
   obtain the remote LocalHostName and remote SSH public host keys.
6. Stage the stable `pair.env`, remote-control, known-hosts, and remote plist
   changes.
7. Validate every staged file and atomically install them.
8. Update `pair-network.json`.
9. Restart the local and remote runtime through the existing mode helpers.
10. Return a typed network outcome with the mode transition result.

Entering stereo-pair mode also runs the same refresh before restarting
services. The top-right button is therefore not the only recovery path, but
it remains the user-visible full-pair repair action.

## Detection Rules

- Local IPv4 detection uses `detect_source_host`, which follows the active
  default route.
- `.local` resolution uses macOS resolver tools available on macOS 13.
- Loopback and empty results are ignored.
- Addresses are normalized and deduplicated before comparison.
- A changed source or remote address with successful name resolution is
  repairable and does not require configuration rewriting once stable names
  are installed.
- A name-resolution failure is reported without scanning for another Mac.
- If the legacy IP no longer connects and no stable name was previously
  recorded, automatic repair stops with a reconfiguration warning.

## Error Handling

The maintenance script returns a fixed JSON result on stdout:

```json
{
  "outcome": "unchanged",
  "sourceAddressChanged": false,
  "remoteAddressChanged": false
}
```

Supported outcomes are:

- `unchanged`
- `migrated`
- `addressChanged`
- `remoteUnavailable`
- `hostKeyMismatch`
- `configurationError`

Failure behavior:

- Name resolution failure does not overwrite valid configuration.
- SSH failure does not partially migrate the remote launchd service.
- A host-key mismatch stops automatic modification.
- Configuration or state write failure preserves the previous files.
- A remote restart failure reports a remote warning after the local runtime
  has restarted.
- Technical details never contain passwords or private key material.

## Implementation Boundaries

- `integration/scripts/pair-config.sh`: stable-name validation, normalization,
  and network-state helpers.
- `integration/scripts/configure-pair.sh`: stable-name defaults and migration.
- `integration/scripts/install-remote.sh`: remote name discovery, dedicated
  known-hosts creation, and stable source target rendering.
- `integration/scripts/refresh-pair-addresses.sh`: fixed pre-restart repair
  operation.
- `integration/launchagents/remote-client.plist.in`: use the stable source
  hostname.
- `integration/scripts/install-lifecycle.sh` and `install-local.sh`: install,
  back up, restore, and verify the maintenance script.
- `native/Sources/StereoPairCore/ModeCoordinator.swift`: run refresh before
  entering stereo-pair mode and decode its fixed result.
- `native/Sources/StereoPairCore/Models.swift` or the mode result model:
  carry an optional typed network outcome.
- `native/Sources/MacStereoPair/ConsoleViewModel.swift` and localized
  resources: show repair progress and outcomes.
- `docs/installation.md`, `docs/architecture.md`,
  `docs/native-console.md`, and `docs/troubleshooting.md`: document stable
  hostnames, migration, and recovery behavior.

## Security

- The helper accepts no caller-provided arguments, paths, hosts, users, or
  shell fragments.
- All values are read through `pair-config.sh`.
- Hostnames are validated before use.
- SSH always uses `BatchMode=yes`, bounded timeouts, and strict host-key
  checking.
- Temporary files are created in owner-only directories and moved into place
  atomically.
- The implementation does not add LAN discovery permissions, disable
  Gatekeeper, alter SIP, or expose control sockets beyond localhost/owner-only
  access.

## Testing

### Shell tests

- Stable `.local` names normalize and validate correctly.
- Invalid, loopback, empty, and command-like names are rejected.
- Unchanged addresses produce `unchanged`.
- Local and remote address changes produce `addressChanged`.
- Legacy IPv4 configuration migrates both endpoints.
- Unresolvable names produce `remoteUnavailable` without rewriting files.
- SSH host-key mismatch produces `hostKeyMismatch`.
- Failed staging leaves every previous file unchanged.
- New files retain owner-only permissions.

### Swift tests

- `ModeCoordinator` runs address refresh before entering Snapcast mode.
- Successful migration and address changes are surfaced as typed outcomes.
- Unreachable and unsafe outcomes produce warnings without losing the local
  mode transition.
- Existing System/Snapcast behavior and remote helper invocation remain
  covered.
- Console restart tests verify changed, unchanged, warning, and error display.

### Repository checks

Run the checks covering changed Swift, shell, launchd, installation, packaging,
privacy, and macOS 13 deployment behavior. Before release, run the complete
required check list in `AGENTS.md`.

### Hardware acceptance

On two Macs:

1. Confirm the current pair starts from the previously tested version.
2. Press the restart button once to migrate both endpoints to `.local`.
3. Confirm both channels reconnect and the stereo image remains unchanged.
4. Change the source Mac's DHCP address, reconnect the network, and press the
   restart button.
5. Confirm both channels recover and the console reports the address repair.
6. Repeat with the remote Mac's DHCP address changed.
7. Make the remote Mac unreachable and confirm the console warns without
   scanning or corrupting configuration.

Record macOS, CPU architecture, and BlackHole versions in the acceptance
notes.

## Acceptance Criteria

- Both Macs stop depending on saved DHCP addresses during normal operation.
- A legacy IPv4 pair can migrate to stable `.local` endpoints from the restart
  action while both Macs are reachable.
- Source and remote address changes recover through the same restart action.
- Unreachable or unsafe endpoints produce explicit warnings and preserve
  configuration.
- The control protocol remains fixed-command and owner-only.
- Remote SSH host-key verification remains enabled.
- Existing audio format, clock, synchronization, routing, and volume behavior
  are unchanged.
- Required automated checks and two-Mac acceptance pass.

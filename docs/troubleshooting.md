# Troubleshooting

Start with:

```sh
./integration/scripts/check-health.sh
```

The native console and CLI share the same Agent snapshot. Use Advanced
Diagnostics for redacted export, service state, versions, and logs:

```sh
~/Library/Application\ Support/Snapcast/bin/mac-stereo-pairctl status
```

## 1. Permission and Privacy Checks

Before changing audio routing or reinstalling, verify the scoped macOS
permissions used by the runtime:

| Symptom | Permission or setting to check |
| --- | --- |
| Streams stay `idle`, channels are silent, or waveforms are flat | **System Settings → Privacy & Security → Microphone** on the source Mac; enable `snapcast-capture-blackhole` |
| Remote setup fails, remote volume is stale, or remote mode cannot change | **System Settings → General → Sharing → Remote Login** on the remote Mac; verify key-only SSH |
| Remote channel disconnects while both Macs are awake | **Local Network** and **Firewall**; allow the app and runtime on the trusted LAN or VPN and permit TCP `1704` |
| Service or channel failures occur without alerts | **System Settings → Notifications → MacBook Stereo Pair**; enable notifications |
| macOS blocks the app after install or update | **System Settings → Privacy & Security → Open Anyway** for the verified project build |

The microphone/audio-input permission is especially likely to need attention
after a force reinstall or an app update that changes the ad-hoc signature.
Open the pane directly with:

```sh
open "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
```

Enable the `snapcast-capture-blackhole` entry. If it is absent, use the add
button to select the installed executable:

```text
/opt/homebrew/bin/snapcast-capture-blackhole
/usr/local/bin/snapcast-capture-blackhole
```

Then resume the pair and restart the splitter:

```sh
launchctl kickstart -k "gui/$(id -u)/com.snapcast.splitter"
```

The native mode switcher also restarts the splitter once when returning from
Mac system audio. Normal silence while the pair remains active does not require
a restart.

While the stereo pair is actively capturing, macOS may show the orange
microphone indicator. BlackHole is exposed through a virtual audio-input path,
so this indicator does not mean the physical microphone is being recorded.

Do not enable Accessibility, Screen Recording, Full Disk Access, Input
Monitoring, or Developer Tools for this project; they are not required. Never
disable Gatekeeper or SIP to work around a permission problem.

## 2. Missing LeftAudio or RightAudio

Confirm the stream format:

The native console treats a client as offline when its Snapserver heartbeat is
older than six seconds. A red channel card and cleared waveform therefore mean
the remote Mac stopped reporting before the TCP connection necessarily closed.

```sh
curl -fsS http://127.0.0.1:1780/jsonrpc \
  -H 'Content-Type: application/json' \
  --data '{"id":1,"jsonrpc":"2.0","method":"Server.GetStatus"}' |
  jq '.result.server.streams[] | {id, sampleformat: .uri.query.sampleformat}'
```

Both streams must exist at `48000:24:1`. If the server is unavailable, inspect:

```text
~/Library/Logs/Snapcast/server.log
~/Library/Logs/Snapcast/splitter.stderr.log
```

Restart the server and splitter:

```sh
uid="$(id -u)"
launchctl kickstart -k "gui/$uid/com.snapcast.server"
launchctl kickstart -k "gui/$uid/com.snapcast.splitter"
```

## 3. FIFO Errors

Check the named pipes:

```sh
ls -l "$HOME/Library/Application Support/Snapcast/run"
```

Both `left.pcm` and `right.pcm` should be FIFOs owned by the current user. If
either is missing, rerun:

```sh
./integration/scripts/install-product.sh --force-reinstall
```

Do not replace a FIFO with a regular file. A leftover splitter process can also
hold a stale endpoint after server recovery; restart both services in the
order shown above.

## 4. Streams Are Reversed

Open:

```text
~/.config/snapcast-stereo-pair/pair.env
```

Set `LEFT_IS_REMOTE` to match physical placement:

- `true` means the remote Mac is on the left.
- `false` means the source Mac is on the left.

Then reinstall the local runtime so templates and routing use the new roles:

```sh
./integration/scripts/install-product.sh --force-reinstall
```

The native console derives the visible sides from `LeftAudio` and `RightAudio`, not
from client IDs.

If routing is correct but the center image remains offset, check the physical
layout described in
[Physical Placement](../README.md#32-physical-placement).

## 5. Local MacBook Is Silent

In snapcast mode, the system output is BlackHole and applications are suspended
from the speaker. The local Snapclient must select the built-in speaker
explicitly.

Verify:

```sh
SwitchAudioSource -c -t output
launchctl print "gui/$(id -u)/com.snapcast.local-client"
```

The current system output should be `BlackHole 2ch`, and the local client should
be running with `SNAPCLIENT_COREAUDIO_DEVICE` set. If the configured device UID
is wrong, run `SwitchAudioSource -a -t output`, update
`LOCAL_OUTPUT_DEVICE`, and reinstall.

## 6. One Side Is Much Quieter

Run:

```sh
./integration/scripts/check-health.sh
```

Both hardware volume lines must report `100.00%`. BlackHole and the built-in
speaker are separate CoreAudio devices: changing the macOS volume while
BlackHole is selected does not change the speaker's hardware level.

The volume helper writes both the virtual main volume (`vmvc`) and the physical
main volume scalar (`volm`). Health checks report the lower of the two supported
controls, because macOS can restore them independently after wake.

Reapply the normalization:

```sh
"$HOME/Library/Application Support/Snapcast/route-audio.sh"
```

The runtime also reapplies this calibration while routing is active. Use the
console's volume after the hardware stages are normalized.

The console volume is applied by CoreAudio after the 24-bit PCM chunks have
been decoded. The stream itself remains at full scale; lowering Snapcast volume
does not rewrite or truncate the integer audio buffers.

If both Snapcast and hardware levels match, compare speaker distance, nearby
walls, furniture, and Mac orientation before compensating with channel volume.

## 7. Crackling, Dropouts, or Low Volume After Wake

macOS can invalidate active CoreAudio queues during sleep and restore the
speaker's physical volume separately from its virtual main volume. Both Macs
therefore install a user wake-recovery service.

Verify that it is running:

```sh
launchctl print "gui/$(id -u)/com.snapcast.wake-recovery"
```

The service waits briefly for CoreAudio to settle, re-selects BlackHole on the
source Mac, writes both volume controls, and recreates the audio processes.
The remote installer installs the equivalent service as
`com.snapcast.remote-wake-recovery`.

If a failure still occurs, collect
`~/Library/Logs/Snapcast/wake-recovery.stderr.log` and any `snapclient` crash
report produced around the wake time.

## 8. Dropouts or Periodic Gaps

The validated 200 ms buffer covers normal Wi-Fi jitter. Symptoms include
`Not enough`, `age >`, `No chunk available`, or `onResync` in recent logs.

Check the pair before changing settings:

```sh
./integration/scripts/check-health.sh
```

Also check:

- Both Macs remain on a stable LAN or VPN.
- Only one Snapserver is running on the source Mac.
- The selected source address is reachable from the remote Mac.
- No duplicate Snapclient processes use the same role ID.
- The wake-recovery LaunchAgents are running on both Macs.

If the network genuinely needs a larger buffer, change `buffer` in
[`integration/config/snapserver.conf.in`](../integration/config/snapserver.conf.in)
and rerun the local installer. A smaller buffer increases underrun risk.

### Stutter after a long idle period

BlackHole may deliver no application audio for a long time. The splitter writes
digital silence continuously during that period, so the FIFOs stay connected and
Snapclients keep their timeline and buffer state. A splitter restart loop or a
FIFO reconnect during ordinary silence is a regression, not expected behavior.

Check:

```sh
launchctl print "gui/$(id -u)/com.snapcast.splitter"
tail -50 "$HOME/Library/Logs/Snapcast/splitter.stderr.log"
```

The PID should remain stable while idle. A message about CoreAudio callback
heartbeat recovery is a real device-path recovery; repeated `FIFO reader closed`
messages during idle indicate a problem with the capture writer or Snapserver.

## 9. Remote Channel Does Not Recover

Peer discovery runs only while the remote Snapclient is disconnected. It sends
authenticated UDP broadcasts on port `47824`, and the source Agent accepts them
only on the same broadcast domain. IP addresses and macOS LocalHostName values
are not stable identities.

### Remote channel offline and no discovery packet

On the source Mac:

```sh
~/Library/Application\ Support/Snapcast/bin/mac-stereo-pairctl status
launchctl print "gui/$(id -u)/com.snapcast.control-agent"
```

On the remote Mac, after its network is online:

```sh
launchctl print "gui/$(id -u)/com.snapcast.remote-client"
launchctl print "gui/$(id -u)/com.snapcast.remote-discovery"
tail -50 "$HOME/Library/Logs/Snapcast/remote-discovery.stderr.log"
tail -50 "$HOME/Library/Logs/Snapcast/client.stderr.log"
```

The client must report disconnected heartbeats before the discovery service
broadcasts. If either remote service is absent, rerun remote setup from the
source Mac:

```sh
./integration/scripts/install-remote.sh
```

### Discovery packet rejected by authentication

Packet validation fails closed and does not alter endpoint files. Verify that
both Macs have clock times within 30 seconds, then compare only the file hashes
of the two credential files on each Mac:

```sh
shasum -a 256 \
  "$HOME/Library/Application Support/Snapcast/state/pair-discovery.json" \
  "$HOME/Library/Application Support/Snapcast/state/pair-discovery-secret"
```

Do not print or paste the secret bytes. If the pair ID or secret hashes differ,
rerun remote setup. A partial credential file set is rejected rather than
silently replaced.

### SSH host-key mismatch

The console displays a localized identity warning when the candidate address
does not present the pinned `pair-remote` SSH host key. Do not delete the
known-hosts file to bypass the warning. Confirm the candidate is the intended
Mac, then rerun remote setup so the key can be replaced through the explicit
trust-establishing path:

```sh
./integration/scripts/install-remote.sh
```

### Broadcast blocked by VLAN, VPN, or client isolation

Both Macs must be on the same broadcast domain and allow UDP `47824`. TP-Link,
router, or access-point guest networks commonly enable client isolation; some
VPNs also route only unicast traffic. Firewall rules must allow the discovery
listener and TCP `1704` on the trusted LAN or VPN.

Do not work around this by scanning address ranges. If broadcast is unavailable,
update `REMOTE_HOST` to the remote's current address and rerun remote setup.

### Remote discovery service not running

On the remote Mac, restart the fixed LaunchAgent and inspect its log:

```sh
launchctl kickstart -k "gui/$(id -u)/com.snapcast.remote-discovery"
launchctl print "gui/$(id -u)/com.snapcast.remote-discovery"
tail -50 "$HOME/Library/Logs/Snapcast/remote-discovery.stderr.log"
```

If launchd reports a missing file or invalid configuration, rerun
`./integration/scripts/install-remote.sh` from the source Mac. The installer
validates the local and remote credential copies before starting discovery.

## 10. Audio/Video Offset

Snapcast synchronization aligns the two audio clients with each other. The
stream buffer adds intentional latency between the source application and both
speakers.

Keep both sides on the same runtime configuration and the same buffer. Changing
one client's latency can improve a specific room compromise but breaks the
left/right timing relationship.

## 11. Return to Native Audio

Choose **Mac system audio** in the native console or use the command below.
System mode intentionally stops the pair runtime.

Use the generated mode switcher:

```sh
~/Library/Application\ Support/Snapcast/set-mode.sh native
```

This stops and disables local services and restores the configured native output
UID. To resume the pair:

```sh
~/Library/Application\ Support/Snapcast/set-mode.sh snapcast
```

The local script does not modify the remote Mac's installed LaunchAgent. With
the server stopped, the remote client has no stream to play. The native Agent
attempts a bounded, key-only remote stop and reports a degraded warning when the
remote Mac is unavailable without rolling back the local switch.

Running `set-mode.sh` directly changes only the local Mac. Use the native console
or `mac-stereo-pairctl stop` when coordinated best-effort remote mode handling is
required.

Expected disabled services in system mode do not generate notifications. A
notification is sent once when Snapserver, a playback route, a client, or wake
recovery actually fails in Snapcast mode, then resets after recovery.

Each Mac stores its pre-Snapcast physical output and exact volume at:

```text
~/Library/Application Support/Snapcast/state/native-audio.json
```

Both Macs restore that volume before switching output back. If the remembered
device is unavailable, the fallback volume is 30%. Do not raise the saved
fallback to 100%; use the normal system volume after the transition.

## 12. Collect a Safe Bug Report

Include:

- Runtime and native console release tags.
- Mac model, CPU architecture, and macOS version.
- BlackHole version.
- Exact reproduction steps.
- Redacted logs from around the failure.

Do not post IP addresses, usernames, SSH details, credentials, `pair.env`, full
home paths, or unredacted logs in a public issue.


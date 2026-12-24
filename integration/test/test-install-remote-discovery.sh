#!/bin/zsh
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
tmp_dir="$(mktemp -d)"
fake_home="$tmp_dir/home"
support_dir="$fake_home/Library/Application Support/Snapcast"
state_dir="$support_dir/state"
log_dir="$fake_home/Library/Logs/Snapcast"
fake_bin="$tmp_dir/fake-bin"
remote_home="$tmp_dir/remote-home"
remote_support="$remote_home/Library/Application Support/Snapcast"
launch_dir="$fake_home/Library/LaunchAgents"

cleanup() {
  rm -rf "$tmp_dir"
}
trap cleanup EXIT

mkdir -p \
  "$support_dir/bin" \
  "$state_dir" \
  "$log_dir" \
  "$fake_bin" \
  "$remote_support/state" \
  "$launch_dir"
chmod 700 "$fake_home" "$support_dir" "$state_dir" "$remote_support" \
  "$remote_support/state"
export PATH="$fake_bin:$PATH"
export SNAPCAST_SUPPORT_DIR="$support_dir"
export SNAPCAST_REMOTE_HOME="$remote_home"
export FAKE_REMOTE_HOME="$remote_home"

source "$repo_root/integration/scripts/pair-config.sh"
CONFIG_SCHEMA=1
REMOTE_USER="tester"
REMOTE_HOST="legacy.remote"
SOURCE_HOST="192.0.2.10"
LEFT_IS_REMOTE=true
CAPTURE_DEVICE="BlackHole 2ch"
CAPTURE_DEVICE_UID="BlackHole2ch_UID"
LOCAL_OUTPUT_DEVICE="BuiltInSpeakerDevice"
NATIVE_OUTPUT_DEVICE_UID="BuiltInSpeakerDevice"
REMOTE_OUTPUT_DEVICE_UID="BuiltInSpeakerDevice"
LOCAL_CLIENT_ID="stereo-local"
REMOTE_CLIENT_ID="stereo-remote"
compute_pair_roles

cat > "$support_dir/bin/snapclient" <<'EOF'
#!/bin/zsh
printf '%s\n' "$@" > "${SNAPCLIENT_ARGS_LOG:?}"
EOF
chmod 755 "$support_dir/bin/snapclient"

cat > "$fake_bin/launchctl" <<'EOF'
#!/bin/zsh
print -r -- "$*" >> "${FAKE_LAUNCHCTL_LOG:?}"
if [[ -n "${FAKE_LAUNCHCTL_FAIL_ONCE_LABEL:-}" &&
  "$*" == *"bootstrap gui/"*"$FAKE_LAUNCHCTL_FAIL_ONCE_LABEL"* &&
  ! -e "${FAKE_LAUNCHCTL_FAIL_ONCE_STATE:?}" ]]; then
  : > "$FAKE_LAUNCHCTL_FAIL_ONCE_STATE"
  exit 5
fi
EOF
chmod 755 "$fake_bin/launchctl"

cat > "$fake_bin/SnapcastRemoteDiscovery" <<'EOF'
#!/bin/zsh
[[ "${1:-}" == "--status" ]]
print -r -- "${FAKE_DISCOVERY_RESULT:-connected}"
EOF
chmod 755 "$fake_bin/SnapcastRemoteDiscovery"

PAIR_RENDER_HOME="$fake_home" \
PAIR_RENDER_HOMEBREW_BIN="/opt/homebrew/bin" \
render_pair_template \
  "$repo_root/integration/scripts/remote-client-launch.sh" \
  "$support_dir/remote-client-launch.sh"
chmod 755 "$support_dir/remote-client-launch.sh"
PAIR_RENDER_HOME="$fake_home" \
PAIR_RENDER_HOMEBREW_BIN="/opt/homebrew/bin" \
render_pair_template \
  "$repo_root/integration/scripts/remote-endpoint.sh" \
  "$support_dir/remote-endpoint.sh"
chmod 755 "$support_dir/remote-endpoint.sh"

write_target() {
  local host="$1"
  local port="${2:-1704}"
  local schema="${3:-1}"
  jq -n \
    --argjson schemaVersion "$schema" \
    --arg serverHost "$host" \
    --argjson serverPort "$port" \
    '{
      schemaVersion: $schemaVersion,
      serverHost: $serverHost,
      serverPort: $serverPort
    }' > "$state_dir/remote-server.json"
  chmod 600 "$state_dir/remote-server.json"
}

export SNAPCLIENT_ARGS_LOG="$tmp_dir/snapclient-args"
write_target "192.0.2.10"
"$support_dir/remote-client-launch.sh"
print -r -- "tcp://192.0.2.10:1704" > "$tmp_dir/expected-snapclient-args"
print -r -- "--hostID" >> "$tmp_dir/expected-snapclient-args"
print -r -- "stereo-remote" >> "$tmp_dir/expected-snapclient-args"
print -r -- "--logsink" >> "$tmp_dir/expected-snapclient-args"
print -r -- "file:$log_dir/client.log" >> "$tmp_dir/expected-snapclient-args"
print -r -- "--logfilter" >> "$tmp_dir/expected-snapclient-args"
print -r -- "*:info" >> "$tmp_dir/expected-snapclient-args"
diff -u "$tmp_dir/expected-snapclient-args" "$SNAPCLIENT_ARGS_LOG"
[[ "$(stat -f '%Lp' "$state_dir/remote-server.json")" == "600" ]]

rm -f "$SNAPCLIENT_ARGS_LOG" "$tmp_dir/pwned"
write_target "192.0.2.10; touch $tmp_dir/pwned"
if "$support_dir/remote-client-launch.sh"; then
  print -u2 "Wrapper accepted an injected server host"
  exit 1
fi
[[ ! -e "$tmp_dir/pwned" && ! -e "$SNAPCLIENT_ARGS_LOG" ]]

write_target "999.1.1.1"
if "$support_dir/remote-client-launch.sh"; then
  print -u2 "Wrapper accepted an invalid IPv4 address"
  exit 1
fi

write_target "192.0.2.10" "1705"
if "$support_dir/remote-client-launch.sh"; then
  print -u2 "Wrapper accepted an invalid server port"
  exit 1
fi

write_target "192.0.2.10" "1704" "2"
if "$support_dir/remote-client-launch.sh"; then
  print -u2 "Wrapper accepted an unsupported schema"
  exit 1
fi

write_target "192.0.2.10"
chmod 644 "$state_dir/remote-server.json"
if "$support_dir/remote-client-launch.sh"; then
  print -u2 "Wrapper accepted an insecure target file"
  exit 1
fi

export FAKE_LAUNCHCTL_LOG="$tmp_dir/launchctl.log"
export LAUNCHCTL_BIN="$fake_bin/launchctl"
export SNAPCAST_DISCOVERY_BIN="$fake_bin/SnapcastRemoteDiscovery"
write_target "192.0.2.10"
"$support_dir/remote-endpoint.sh" set-server 192.0.2.11
jq -e '.serverHost == "192.0.2.11" and .serverPort == 1704' \
  "$state_dir/remote-server.json" >/dev/null
grep -Fq "com.snapcast.remote-client" "$FAKE_LAUNCHCTL_LOG"
grep -Fq "com.snapcast.remote-wake-recovery" "$FAKE_LAUNCHCTL_LOG"
[[ "$("$support_dir/remote-endpoint.sh" status)" == "connected" ]]

: > "$FAKE_LAUNCHCTL_LOG"
"$support_dir/remote-endpoint.sh" set-server 192.0.2.11
if [[ -s "$FAKE_LAUNCHCTL_LOG" ]]; then
  print -u2 "set-server restarted services for an unchanged address"
  exit 1
fi

cat > "$support_dir/remote-mode.sh" <<'EOF'
#!/bin/zsh
set -euo pipefail
print -r -- "$@" > "${REMOTE_MODE_ARGS_LOG:?}"
EOF
chmod 755 "$support_dir/remote-mode.sh"
export REMOTE_MODE_ARGS_LOG="$tmp_dir/remote-mode-args"
"$support_dir/remote-endpoint.sh" system
grep -Fqx "system" "$REMOTE_MODE_ARGS_LOG"
rm -f "$REMOTE_MODE_ARGS_LOG"
"$support_dir/remote-endpoint.sh" snapcast
grep -Fqx "snapcast" "$REMOTE_MODE_ARGS_LOG"
rm -f "$REMOTE_MODE_ARGS_LOG"
if "$support_dir/remote-endpoint.sh" unsafe-mode; then
  print -u2 "Endpoint accepted an invalid remote audio mode"
  exit 1
fi
[[ ! -e "$REMOTE_MODE_ARGS_LOG" ]]

: > "$FAKE_LAUNCHCTL_LOG"
write_target "192.0.2.10"
if "$support_dir/remote-endpoint.sh" set-server '192.0.2.11; touch /tmp/pwned'; then
  print -u2 "Endpoint accepted an injected address"
  exit 1
fi
[[ ! -s "$FAKE_LAUNCHCTL_LOG" ]]
jq -e '.serverHost == "192.0.2.10"' "$state_dir/remote-server.json" >/dev/null

silent_discovery="$tmp_dir/silent-discovery"
cat > "$silent_discovery" <<'EOF'
#!/bin/zsh
[[ "${1:-}" == "--status" ]]
print disconnected
EOF
chmod 755 "$silent_discovery"
set +e
SNAPCAST_DISCOVERY_BIN="$silent_discovery" \
  "$support_dir/remote-endpoint.sh" set-server 192.0.2.12 >/dev/null 2>&1
connect_status=$?
set -e
[[ "$connect_status" -eq 3 ]]

source "$repo_root/integration/scripts/pair-discovery.sh"
provision_state="$tmp_dir/provision-state"
mkdir -m 700 "$provision_state"
pair_discovery_ensure_credentials "$provision_state"
pair_discovery_validate_credentials "$provision_state"
pair_id="$(jq -er '.pairId' "$provision_state/pair-discovery.json")"
[[ "$pair_id" =~ '^[0-9a-f]{32}$' ]]
[[ "$(wc -c < "$provision_state/pair-discovery-secret" | tr -d ' ')" == "32" ]]
[[ "$(stat -f '%Lp' "$provision_state/pair-discovery.json")" == "600" ]]
[[ "$(stat -f '%Lp' "$provision_state/pair-discovery-secret")" == "600" ]]
credentials_before="$(shasum -a 256 \
  "$provision_state/pair-discovery.json" \
  "$provision_state/pair-discovery-secret")"
pair_discovery_ensure_credentials "$provision_state"
credentials_after="$(shasum -a 256 \
  "$provision_state/pair-discovery.json" \
  "$provision_state/pair-discovery-secret")"
[[ "$credentials_before" == "$credentials_after" ]]
rm "$provision_state/pair-discovery-secret"
if pair_discovery_ensure_credentials "$provision_state"; then
  print -u2 "Credential provisioning repaired a partial pair"
  exit 1
fi

cat > "$fake_bin/ssh" <<'EOF'
#!/bin/zsh
print -r -- "$*" >> "${FAKE_SSH_LOG:?}"
[[ "${FAKE_SSH_FAIL:-0}" == "0" ]] || exit 255
if [[ "$*" == *"ssh-keyscan"* ]]; then
  cat "${FAKE_REMOTE_KEYS:?}"
  exit 0
fi
if [[ "$*" == *"print -r --"*'$HOME'* ]]; then
  print -r -- "${FAKE_REMOTE_HOME:?}"
  exit 0
fi
if [[ "$*" == *"route -n get"* ]]; then
  print "   interface: en0"
  exit 0
fi
if [[ "$*" == *"ipconfig getifaddr en0"* ]]; then
  print "192.0.2.20"
  exit 0
fi
if [[ "$*" == *"install-remote-discovery.sh"* ]]; then
  staging=""
  for argument in "$@"; do
    if [[ "$argument" == SNAPCAST_STAGING_DIR=* ]]; then
      staging="${argument#SNAPCAST_STAGING_DIR=}"
    fi
  done
  [[ -n "$staging" ]]
  remote_prefix="${FAKE_REMOTE_HOME:?}/Library/Application Support/Snapcast/"
  local_stage="$remote_prefix${staging#"$remote_prefix"}"
  SNAPCAST_SUPPORT_DIR="$FAKE_REMOTE_HOME/Library/Application Support/Snapcast" \
  SNAPCAST_STAGING_DIR="$local_stage" \
  LAUNCHCTL_BIN="${LAUNCHCTL_BIN:-launchctl}" \
    /bin/zsh "$local_stage/install-remote-discovery.sh"
  exit $?
fi
exit 0
EOF
chmod 755 "$fake_bin/ssh"

cat > "$fake_bin/scp" <<'EOF'
#!/bin/zsh
set -euo pipefail
print -r -- "$*" >> "${FAKE_SCP_LOG:?}"
[[ "${FAKE_SSH_FAIL:-0}" == "0" ]] || exit 255
source_path="${@: -2:1}"
destination="${@: -1}"
[[ "$destination" == *:* ]]
relative="${destination#*:}"
local_destination="${FAKE_REMOTE_HOME:?}/$relative"
rm -rf "$local_destination"
mkdir -p "${local_destination:h}"
ditto "$source_path" "$local_destination"
EOF
chmod 755 "$fake_bin/scp"

cat > "$tmp_dir/remote-keys" <<'EOF'
# 127.0.0.1:22 SSH-2.0-OpenSSH_9.8
127.0.0.1 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeRemoteHostKeyMaterial123456
# 127.0.0.1:22 SSH-2.0-OpenSSH_9.8
127.0.0.1 ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIFakeRemoteKey
EOF
known_hosts="$tmp_dir/known_hosts"
export FAKE_REMOTE_KEYS="$tmp_dir/remote-keys"
export SNAPCAST_SSH_BIN="$fake_bin/ssh"
export FAKE_SSH_LOG="$tmp_dir/ssh.log"
pair_discovery_pin_remote_key "tester@legacy.remote" "$known_hosts"
[[ "$(stat -f '%Lp' "$known_hosts")" == "600" ]]
[[ "$(awk '$1 != "pair-remote" { bad=1 } END { print bad+0 }' "$known_hosts")" == "0" ]]
[[ "$(wc -l < "$known_hosts" | tr -d ' ')" == "2" ]]

stage_dir="$tmp_dir/install-stage"
mkdir -p "$stage_dir/bin"
chmod 700 "$stage_dir"
cp "$fake_bin/SnapcastRemoteDiscovery" "$stage_dir/bin/SnapcastRemoteDiscovery"
cp "$support_dir/bin/snapclient" "$stage_dir/bin/snapclient"
chmod 755 "$stage_dir/bin/SnapcastRemoteDiscovery" "$stage_dir/bin/snapclient"
PAIR_RENDER_HOME="$remote_home" \
PAIR_RENDER_HOMEBREW_BIN="/opt/homebrew/bin" \
render_pair_template \
  "$repo_root/integration/scripts/remote-client-launch.sh" \
  "$stage_dir/remote-client-launch.sh"
PAIR_RENDER_HOME="$remote_home" \
PAIR_RENDER_HOMEBREW_BIN="/opt/homebrew/bin" \
render_pair_template \
  "$repo_root/integration/scripts/remote-endpoint.sh" \
  "$stage_dir/remote-endpoint.sh"
chmod 755 "$stage_dir/remote-client-launch.sh" "$stage_dir/remote-endpoint.sh"
PAIR_RENDER_HOME="$remote_home" \
PAIR_RENDER_HOMEBREW_BIN="/opt/homebrew/bin" \
render_pair_template \
  "$repo_root/integration/launchagents/remote-client.plist.in" \
  "$stage_dir/remote-client.plist"
PAIR_RENDER_HOME="$remote_home" \
PAIR_RENDER_HOMEBREW_BIN="/opt/homebrew/bin" \
render_pair_template \
  "$repo_root/integration/launchagents/remote-discovery.plist.in" \
  "$stage_dir/remote-discovery.plist"
pair_discovery_ensure_credentials "$stage_dir"
write_target "192.0.2.10"
install -m 600 "$state_dir/remote-server.json" "$stage_dir/remote-server.json"
cp "$repo_root/integration/scripts/install-remote-discovery.sh" \
  "$stage_dir/install-remote-discovery.sh"
chmod 755 "$stage_dir/install-remote-discovery.sh"
mkdir -p "$remote_support/bin"
print -r -- stale > "$remote_support/bin/snapclient"
export FAKE_LAUNCHCTL_FAIL_ONCE_LABEL="com.snapcast.remote-client"
export FAKE_LAUNCHCTL_FAIL_ONCE_STATE="$tmp_dir/launchctl-bootstrap-retried"
REMOTE_CLIENT_ID="stereo-remote" \
SNAPCAST_SUPPORT_DIR="$remote_support" \
SNAPCAST_STAGING_DIR="$stage_dir" \
LAUNCHCTL_BIN="$fake_bin/launchctl" \
  "$stage_dir/install-remote-discovery.sh"
[[ -e "$FAKE_LAUNCHCTL_FAIL_ONCE_STATE" ]]
[[ "$(grep -c "bootstrap gui/.*com.snapcast.remote-client" "$FAKE_LAUNCHCTL_LOG")" -ge 2 ]]
unset FAKE_LAUNCHCTL_FAIL_ONCE_LABEL FAKE_LAUNCHCTL_FAIL_ONCE_STATE
[[ -x "$remote_support/bin/SnapcastRemoteDiscovery" ]]
[[ -x "$remote_support/bin/snapclient" ]]
diff -q "$stage_dir/bin/snapclient" "$remote_support/bin/snapclient"
[[ -x "$remote_support/remote-client-launch.sh" ]]
[[ -x "$remote_support/remote-endpoint.sh" ]]
[[ "$(stat -f '%Lp' "$remote_support/state/pair-discovery.json")" == "600" ]]
diff -q "$stage_dir/pair-discovery.json" \
  "$remote_support/state/pair-discovery.json"
diff -q "$stage_dir/pair-discovery-secret" \
  "$remote_support/state/pair-discovery-secret"
plutil -extract ProgramArguments.0 raw -o - \
  "$remote_home/Library/LaunchAgents/com.snapcast.remote-client.plist" |
  grep -Fqx "$remote_support/remote-client-launch.sh"
plutil -extract RunAtLoad raw -o - \
  "$remote_home/Library/LaunchAgents/com.snapcast.remote-discovery.plist" |
  grep -Fqx true
plutil -extract KeepAlive raw -o - \
  "$remote_home/Library/LaunchAgents/com.snapcast.remote-discovery.plist" |
  grep -Fqx true
grep -Fq "com.snapcast.remote-client" "$FAKE_LAUNCHCTL_LOG"
grep -Fq "com.snapcast.remote-discovery" "$FAKE_LAUNCHCTL_LOG"

uninstall_home="$tmp_dir/uninstall-home"
uninstall_support="$uninstall_home/Library/Application Support/Snapcast"
uninstall_launch="$uninstall_home/Library/LaunchAgents"
mkdir -p "$uninstall_support" "$uninstall_launch"
chmod 700 "$uninstall_home" "$uninstall_support"
cp -R "$remote_support"/. "$uninstall_support"/
cp "$remote_home/Library/LaunchAgents/com.snapcast.remote-client.plist" \
  "$uninstall_launch/"
cp "$remote_home/Library/LaunchAgents/com.snapcast.remote-discovery.plist" \
  "$uninstall_launch/"
print -r -- preserve > "$uninstall_support/bin/snapclient"
print -r -- preserve > "$uninstall_support/state/audio-devices.json"
mkdir -p "$uninstall_support/state"
print -r -- preserve > "$uninstall_support/state/audio-devices.json"
print -r -- status > "$uninstall_support/state/connection-status.sock"
: > "$FAKE_LAUNCHCTL_LOG"
SNAPCAST_SUPPORT_DIR="$uninstall_support" \
SNAPCAST_REMOTE_HOME="$uninstall_home" \
LAUNCHCTL_BIN="$fake_bin/launchctl" \
  "$repo_root/integration/scripts/install-remote-discovery.sh" --uninstall
grep -Fq "com.snapcast.remote-client" "$FAKE_LAUNCHCTL_LOG"
grep -Fq "com.snapcast.remote-discovery" "$FAKE_LAUNCHCTL_LOG"
[[ ! -e "$uninstall_support/bin/SnapcastRemoteDiscovery" ]]
[[ ! -e "$uninstall_support/remote-client-launch.sh" ]]
[[ ! -e "$uninstall_support/remote-endpoint.sh" ]]
[[ ! -e "$uninstall_support/state/pair-discovery.json" ]]
[[ ! -e "$uninstall_support/state/pair-discovery-secret" ]]
[[ ! -e "$uninstall_support/state/remote-server.json" ]]
[[ ! -e "$uninstall_support/state/connection-status.sock" ]]
[[ ! -e "$uninstall_launch/com.snapcast.remote-client.plist" ]]
[[ ! -e "$uninstall_launch/com.snapcast.remote-discovery.plist" ]]
grep -qx "preserve" "$uninstall_support/bin/snapclient"
grep -qx "preserve" "$uninstall_support/state/audio-devices.json"

failed_support="$tmp_dir/failed-support"
failed_stage="$tmp_dir/failed-stage"
mkdir -p "$failed_support/state" "$failed_stage/bin"
chmod 700 "$failed_support" "$failed_support/state" "$failed_stage"
print -r -- "preserve" > "$failed_support/remote-endpoint.sh"
cp -R "$stage_dir"/. "$failed_stage"/
print -r -- "not a plist" > "$failed_stage/remote-discovery.plist"
: > "$FAKE_LAUNCHCTL_LOG"
if REMOTE_CLIENT_ID="stereo-remote" \
  SNAPCAST_SUPPORT_DIR="$failed_support" \
  SNAPCAST_STAGING_DIR="$failed_stage" \
  LAUNCHCTL_BIN="$fake_bin/launchctl" \
    "$repo_root/integration/scripts/install-remote-discovery.sh"; then
  print -u2 "Remote discovery installer accepted an invalid plist"
  exit 1
fi
grep -Fqx "preserve" "$failed_support/remote-endpoint.sh"
[[ ! -s "$FAKE_LAUNCHCTL_LOG" ]]

failed_stage_missing_wrapper="$tmp_dir/failed-stage-missing-wrapper"
cp -R "$stage_dir" "$failed_stage_missing_wrapper"
rm "$failed_stage_missing_wrapper/remote-client-launch.sh"
: > "$FAKE_LAUNCHCTL_LOG"
if REMOTE_CLIENT_ID="stereo-remote" \
  SNAPCAST_SUPPORT_DIR="$failed_support" \
  SNAPCAST_STAGING_DIR="$failed_stage_missing_wrapper" \
  LAUNCHCTL_BIN="$fake_bin/launchctl" \
    "$repo_root/integration/scripts/install-remote-discovery.sh"; then
  print -u2 "Remote discovery installer accepted a missing wrapper"
  exit 1
fi
grep -Fqx "preserve" "$failed_support/remote-endpoint.sh"
[[ ! -s "$FAKE_LAUNCHCTL_LOG" ]]

export PAIR_CONFIG_FILE="$tmp_dir/pair.env"
cat > "$PAIR_CONFIG_FILE" <<'EOF'
CONFIG_SCHEMA="1"
REMOTE_USER="tester"
REMOTE_HOST="legacy.remote"
SOURCE_HOST="192.0.2.10"
LEFT_IS_REMOTE="true"
CAPTURE_DEVICE="BlackHole 2ch"
CAPTURE_DEVICE_UID="BlackHole2ch_UID"
LOCAL_OUTPUT_DEVICE="BuiltInSpeakerDevice"
NATIVE_OUTPUT_DEVICE_UID="BuiltInSpeakerDevice"
REMOTE_OUTPUT_DEVICE_UID="BuiltInSpeakerDevice"
LOCAL_CLIENT_ID="stereo-local"
REMOTE_CLIENT_ID="stereo-remote"
EOF
chmod 600 "$PAIR_CONFIG_FILE"
mkdir -p "$remote_support/state"
jq -n \
  --arg user "tester" \
  --arg host "legacy.remote" \
  --arg helperPath "$remote_home/.snapcast-remote-mode" \
  --arg volumeReaderPath "$remote_home/.snapcast-volume" \
  '{user:$user,host:$host,helperPath:$helperPath,volumeReaderPath:$volumeReaderPath}' \
  > "$state_dir/remote-control.json"
chmod 600 "$state_dir/remote-control.json"
install -m 755 "$repo_root/integration/scripts/update-pair-addresses.sh" \
  "$support_dir/update-pair-addresses.sh"
install -m 644 "$repo_root/integration/scripts/pair-config.sh" \
  "$support_dir/pair-config.sh"
export FAKE_SCP_LOG="$tmp_dir/scp.log"
export SNAPCAST_SCP_BIN="$fake_bin/scp"
export SNAPCAST_DISCOVERY_BIN="$fake_bin/SnapcastRemoteDiscovery"
"$repo_root/integration/scripts/pair-network-migration.sh"
jq -e '.host == "192.0.2.20" and .user == "tester"' \
  "$state_dir/remote-control.json" >/dev/null
jq -e --arg helperPath \
  "$remote_home/Library/Application Support/Snapcast/remote-endpoint.sh" \
  '.helperPath == $helperPath' \
  "$state_dir/remote-control.json" >/dev/null
jq -e --arg pairId "$(jq -r '.pairId' "$state_dir/pair-discovery.json")" \
  '.schemaVersion == 1
    and .pairId == $pairId
    and .sourceAddress == "192.0.2.10"
    and .remoteAddress == "192.0.2.20"' \
  "$state_dir/pair-network.json" >/dev/null
grep -qx 'REMOTE_HOST="192.0.2.20"' "$PAIR_CONFIG_FILE"
grep -qx 'SOURCE_HOST="192.0.2.10"' "$PAIR_CONFIG_FILE"
diff -q "$state_dir/pair-discovery.json" \
  "$remote_support/state/pair-discovery.json"
diff -q "$state_dir/pair-discovery-secret" \
  "$remote_support/state/pair-discovery-secret"
[[ -s "$FAKE_SCP_LOG" ]]
[[ -s "$FAKE_SSH_LOG" ]]

local_before="$tmp_dir/local-before"
mkdir "$local_before"
install -m 600 "$state_dir/remote-control.json" "$local_before/remote-control.json"
install -m 600 "$state_dir/pair-network.json" "$local_before/pair-network.json"
set +e
FAKE_SSH_FAIL=1 "$repo_root/integration/scripts/pair-network-migration.sh" \
  >/dev/null 2>&1
migration_status=$?
set -e
[[ "$migration_status" -eq 2 ]]
diff -q "$state_dir/remote-control.json" "$local_before/remote-control.json"
diff -q "$state_dir/pair-network.json" "$local_before/pair-network.json"

set +e
"$repo_root/integration/scripts/pair-network-migration.sh" unexpected \
  >/dev/null 2>&1
argument_status=$?
set -e
[[ "$argument_status" -eq 2 ]]

print "Remote discovery installation tests passed"

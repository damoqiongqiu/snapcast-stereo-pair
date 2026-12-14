#!/bin/zsh
set -euo pipefail

support_dir="${SNAPCAST_SUPPORT_DIR:-$HOME/Library/Application Support/Snapcast}"
stage_dir="${SNAPCAST_STAGING_DIR:-}"
launchctl_bin="${LAUNCHCTL_BIN:-/bin/launchctl}"
uid="$(id -u)"
created_stage=false
temporary_client=""

state_dir="$support_dir/state"
bin_dir="$support_dir/bin"
remote_home="${support_dir%/Library/Application Support/Snapcast}"
if [[ "$remote_home" == "$support_dir" ]]; then
  remote_home="${SNAPCAST_REMOTE_HOME:-$HOME}"
fi
launch_dir="${SNAPCAST_LAUNCH_DIR:-$remote_home/Library/LaunchAgents}"

cleanup() {
  if [[ -n "$temporary_client" ]]; then
    rm -f "$temporary_client"
  fi
  if [[ "$created_stage" == "true" ]]; then
    rm -rf "$stage_dir"
  fi
}
fail() {
  print -u2 "$1"
  cleanup
  exit 1
}
trap cleanup EXIT

is_ipv4() {
  [[ "$1" =~ '^((25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\.){3}(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])$' ]]
}

require_owned_directory() {
  local directory="$1"
  local mode
  [[ -d "$directory" && ! -L "$directory" ]] ||
    fail "Remote discovery directory is unavailable: $directory"
  [[ "$(stat -f '%u' "$directory")" == "$uid" ]] ||
    fail "Remote discovery directory has an invalid owner: $directory"
  mode="$(stat -f '%Lp' "$directory")"
  (( (8#$mode & 8#022) == 0 )) ||
    fail "Remote discovery directory is writable by another user: $directory"
}

require_staged_file() {
  local file="$1"
  [[ -f "$file" && ! -L "$file" ]] ||
    fail "Remote discovery staging file is unavailable: ${file:t}"
  [[ "$(stat -f '%u' "$file")" == "$uid" ]] ||
    fail "Remote discovery staging file has an invalid owner: ${file:t}"
}

require_private_file() {
  local file="$1"
  require_staged_file "$file"
  [[ "$(stat -f '%Lp' "$file")" == "600" ]] ||
    fail "Remote discovery staging file permissions are too broad: ${file:t}"
}

bootstrap_agent() {
  local label="$1"
  local plist="$2"
  local attempt

  for attempt in 1 2 3; do
    if "$launchctl_bin" bootstrap "gui/$uid" "$plist"; then
      return 0
    fi
    (( attempt == 3 )) || sleep 0.5
  done
  return 1
}

if (( $# > 0 )); then
  if (( $# != 1 )) || [[ "$1" != "--uninstall" ]]; then
    fail "Usage: $0 [--uninstall]"
  fi
  require_owned_directory "$support_dir"
  for label in com.snapcast.remote-client com.snapcast.remote-discovery; do
    "$launchctl_bin" bootout "gui/$uid/$label" 2>/dev/null || true
  done
  rm -f \
    "$launch_dir/com.snapcast.remote-client.plist" \
    "$launch_dir/com.snapcast.remote-discovery.plist" \
    "$support_dir/remote-client-launch.sh" \
    "$support_dir/remote-endpoint.sh" \
    "$bin_dir/SnapcastRemoteDiscovery" \
    "$state_dir/pair-discovery.json" \
    "$state_dir/pair-discovery-secret" \
    "$state_dir/remote-server.json" \
    "$state_dir/connection-status.sock"
  print "Removed the remote Snapcast discovery and client services."
  exit 0
fi

require_owned_directory "$support_dir"
if [[ -z "$stage_dir" ]]; then
  mkdir -p "$state_dir"
  chmod 700 "$state_dir"
  stage_dir="$(mktemp -d "$state_dir/.discovery-stage.XXXXXX")"
  created_stage=true
fi
require_owned_directory "$stage_dir"

discovery_source="$stage_dir/bin/SnapcastRemoteDiscovery"
client_source="$stage_dir/bin/snapclient"
wrapper_source="$stage_dir/remote-client-launch.sh"
endpoint_source="$stage_dir/remote-endpoint.sh"
client_plist_source="$stage_dir/remote-client.plist"
discovery_plist_source="$stage_dir/remote-discovery.plist"
metadata_source="$stage_dir/pair-discovery.json"
secret_source="$stage_dir/pair-discovery-secret"
target_source="$stage_dir/remote-server.json"

for file in \
  "$discovery_source" \
  "$client_source" \
  "$wrapper_source" \
  "$endpoint_source" \
  "$client_plist_source" \
  "$discovery_plist_source"; do
  require_staged_file "$file"
done
[[ -x "$discovery_source" && -x "$client_source" &&
  -x "$wrapper_source" && -x "$endpoint_source" ]] ||
  fail "Remote discovery executables are not executable."

/bin/zsh -n "$wrapper_source" ||
  fail "Remote client wrapper failed shell validation."
/bin/zsh -n "$endpoint_source" ||
  fail "Remote endpoint helper failed shell validation."
/usr/bin/plutil -lint "$client_plist_source" >/dev/null ||
  fail "Remote client LaunchAgent is invalid."
/usr/bin/plutil -lint "$discovery_plist_source" >/dev/null ||
  fail "Remote discovery LaunchAgent is invalid."

[[ "$(/usr/bin/plutil -extract Label raw -o - "$client_plist_source")" == \
  "com.snapcast.remote-client" ]] ||
  fail "Remote client LaunchAgent has the wrong label."
[[ "$(/usr/bin/plutil -extract ProgramArguments.0 raw -o - "$client_plist_source")" == \
  "$support_dir/remote-client-launch.sh" ]] ||
  fail "Remote client LaunchAgent does not use the fixed wrapper."
[[ "$(/usr/bin/plutil -extract Label raw -o - "$discovery_plist_source")" == \
  "com.snapcast.remote-discovery" ]] ||
  fail "Remote discovery LaunchAgent has the wrong label."
[[ "$(/usr/bin/plutil -extract RunAtLoad raw -o - "$discovery_plist_source")" == \
  "true" ]] ||
  fail "Remote discovery LaunchAgent must run at load."
[[ "$(/usr/bin/plutil -extract KeepAlive raw -o - "$discovery_plist_source")" == \
  "true" ]] ||
  fail "Remote discovery LaunchAgent must be kept alive."

require_private_file "$metadata_source"
require_private_file "$secret_source"
require_private_file "$target_source"
/usr/bin/jq -e '
  keys == ["pairId", "schemaVersion"]
  and .schemaVersion == 1
  and (.pairId | type == "string" and test("^[0-9a-f]{32}$"))
' "$metadata_source" >/dev/null 2>&1 ||
  fail "Remote discovery credential metadata is invalid."
[[ "$(wc -c < "$secret_source" | tr -d ' ')" == "32" ]] ||
  fail "Remote discovery credential secret must be exactly 32 bytes."

schema_version="$(/usr/bin/plutil -extract schemaVersion raw -o - "$target_source" \
  2>/dev/null)" || fail "Remote client target is invalid."
server_host="$(/usr/bin/plutil -extract serverHost raw -o - "$target_source" \
  2>/dev/null)" || fail "Remote client target is invalid."
server_port="$(/usr/bin/plutil -extract serverPort raw -o - "$target_source" \
  2>/dev/null)" || fail "Remote client target is invalid."
[[ "$schema_version" == "1" ]] ||
  fail "Remote client target schema is unsupported."
is_ipv4 "$server_host" ||
  fail "Remote client target address is invalid."
[[ "$server_port" == "1704" ]] ||
  fail "Remote client target port is invalid."

mkdir -p "$bin_dir" "$state_dir" "$launch_dir"
chmod 700 "$state_dir"
chmod 755 "$bin_dir"

install -m 755 "$discovery_source" "$bin_dir/SnapcastRemoteDiscovery"
temporary_client="$bin_dir/.snapclient.$$"
install -m 755 "$client_source" "$temporary_client"
mv -f "$temporary_client" "$bin_dir/snapclient"
temporary_client=""
install -m 755 "$wrapper_source" "$support_dir/remote-client-launch.sh"
install -m 755 "$endpoint_source" "$support_dir/remote-endpoint.sh"
install -m 600 "$metadata_source" "$state_dir/pair-discovery.json"
install -m 600 "$secret_source" "$state_dir/pair-discovery-secret"
install -m 600 "$target_source" "$state_dir/remote-server.json"
install -m 644 "$client_plist_source" \
  "$launch_dir/com.snapcast.remote-client.plist"
install -m 644 "$discovery_plist_source" \
  "$launch_dir/com.snapcast.remote-discovery.plist"

for label in com.snapcast.remote-client com.snapcast.remote-discovery; do
  "$launchctl_bin" bootout "gui/$uid/$label" 2>/dev/null || true
done
rm -f "$state_dir/connection-status.sock"
bootstrap_agent \
  "com.snapcast.remote-discovery" \
  "$launch_dir/com.snapcast.remote-discovery.plist"
bootstrap_agent \
  "com.snapcast.remote-client" \
  "$launch_dir/com.snapcast.remote-client.plist"

cleanup
trap - EXIT

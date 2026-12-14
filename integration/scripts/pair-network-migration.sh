#!/bin/zsh
set -euo pipefail

if (( $# != 0 )); then
  print -u2 "Usage: $0"
  exit 2
fi

script_dir="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$script_dir/../.." && pwd)"
support_dir="${SNAPCAST_SUPPORT_DIR:-$HOME/Library/Application Support/Snapcast}"
state_dir="$support_dir/state"
remote_control="$state_dir/remote-control.json"
network_state="$state_dir/pair-network.json"
ssh_bin="${SNAPCAST_SSH_BIN:-/usr/bin/ssh}"
scp_bin="${SNAPCAST_SCP_BIN:-/usr/bin/scp}"

source "$script_dir/pair-config.sh"
source "$script_dir/pair-discovery.sh"

is_ipv4() {
  [[ "$1" =~ '^((25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\.){3}(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])$' ]]
}

require_directory() {
  local directory="$1"
  local require_private="$2"
  local mode
  [[ -d "$directory" && ! -L "$directory" ]] || {
    print -u2 "Pair migration directory is unavailable: $directory"
    exit 1
  }
  [[ "$(stat -f '%u' "$directory")" == "$(id -u)" ]] || {
    print -u2 "Pair migration directory has an invalid owner: $directory"
    exit 1
  }
  mode="$(stat -f '%Lp' "$directory")"
  if [[ "$require_private" == "true" ]]; then
    (( (8#$mode & 8#077) == 0 )) || {
      print -u2 "Pair migration state directory permissions are too broad."
      exit 1
    }
  else
    (( (8#$mode & 8#022) == 0 )) || {
      print -u2 "Pair support directory is writable by another user."
      exit 1
    }
  fi
}

require_remote_control() {
  [[ -f "$remote_control" && ! -L "$remote_control" ]] || {
    print -u2 "Remote control configuration is unavailable."
    exit 1
  }
  [[ "$(stat -f '%u' "$remote_control")" == "$(id -u)" ]] || {
    print -u2 "Remote control configuration has an invalid owner."
    exit 1
  }
  [[ "$(stat -f '%Lp' "$remote_control")" == "600" ]] || {
    print -u2 "Remote control configuration permissions are too broad."
    exit 1
  }
  /usr/bin/jq -e '
    type == "object"
    and (.user | type == "string" and length > 0)
    and (.host | type == "string" and length > 0)
    and (.helperPath | type == "string" and startswith("/"))
    and (.volumeReaderPath | type == "string" and startswith("/"))
  ' "$remote_control" >/dev/null 2>&1 || {
    print -u2 "Remote control configuration is invalid."
    exit 1
  }
}

resolve_remote_ipv4() {
  local source_address="$1"
  local route_output interface remote_address

  route_output="$("$ssh_bin" "$remote" \
    "/sbin/route -n get ${(q)source_address}" 2>/dev/null)" || return 1
  interface="$(print -r -- "$route_output" |
    awk '$1 == "interface:" { print $2; exit }')"
  if [[ -z "$interface" ]]; then
    route_output="$("$ssh_bin" "$remote" \
      "/sbin/route -n get default" 2>/dev/null)" || return 1
    interface="$(print -r -- "$route_output" |
      awk '$1 == "interface:" { print $2; exit }')"
  fi
  [[ "$interface" =~ '^[A-Za-z0-9._-]+$' ]] || return 1
  remote_address="$("$ssh_bin" "$remote" \
    "/usr/sbin/ipconfig getifaddr ${(q)interface}" 2>/dev/null)" || return 1
  is_ipv4 "$remote_address" || return 1
  print -r -- "$remote_address"
}

load_pair_config
require_pair_config
compute_pair_roles
require_directory "$support_dir" false
require_directory "$state_dir" true
require_remote_control

[[ "$REMOTE_USER" =~ '^[A-Za-z0-9._-]+$' ]] || {
  print -u2 "Remote user is invalid."
  exit 1
}
[[ "$REMOTE_HOST" =~ '^[A-Za-z0-9._-]+$' ]] || {
  print -u2 "Remote host is invalid."
  exit 1
}
is_ipv4 "$SOURCE_HOST" || {
  print -u2 "Source address is not a validated IPv4 address."
  exit 1
}
remote="$REMOTE_USER@$REMOTE_HOST"

local_stage="$(mktemp -d "$state_dir/.network-migration.XXXXXX")"
chmod 700 "$local_stage"
cleanup_local_stage() {
  rm -rf "$local_stage"
}
trap cleanup_local_stage EXIT

if [[ -e "$state_dir/pair-discovery.json" ||
  -L "$state_dir/pair-discovery.json" ||
  -e "$state_dir/pair-discovery-secret" ||
  -L "$state_dir/pair-discovery-secret" ]]; then
  pair_discovery_validate_credentials "$state_dir" || exit 1
  install -m 600 "$state_dir/pair-discovery.json" \
    "$local_stage/pair-discovery.json"
  install -m 600 "$state_dir/pair-discovery-secret" \
    "$local_stage/pair-discovery-secret"
else
  pair_discovery_ensure_credentials "$local_stage" || exit 1
fi

if ! pair_discovery_pin_remote_key "$remote" \
  "$local_stage/ssh_known_hosts"; then
  exit 2
fi

remote_home="$("$ssh_bin" "$remote" 'print -r -- "$HOME"' 2>/dev/null)" || exit 2
[[ "$remote_home" == /* && "$remote_home" != *$'\n'* && "$remote_home" != *$'\r'* ]] || {
  print -u2 "Remote home directory is invalid."
  exit 1
}
remote_support="$remote_home/Library/Application Support/Snapcast"
remote_state="$remote_support/state"
remote_stage="$remote_state/.discovery-stage-$$"
remote_stage_relative="${remote_stage#"$remote_home/"}"

remote_brew_bin="$("$ssh_bin" "$remote" '
  if [[ -x /opt/homebrew/bin/brew ]]; then
    /opt/homebrew/bin/brew --prefix
  elif [[ -x /usr/local/bin/brew ]]; then
    /usr/local/bin/brew --prefix
  fi
' 2>/dev/null || true)"
[[ "$remote_brew_bin" == /* ]] || remote_brew_bin="/opt/homebrew"
remote_brew_bin="$remote_brew_bin/bin"

upload_dir="$local_stage/upload"
mkdir -p "$upload_dir/bin"
chmod 700 "$upload_dir"

discovery_source="${SNAPCAST_DISCOVERY_SOURCE:-}"
if [[ -z "$discovery_source" &&
  -x "$support_dir/bin/SnapcastRemoteDiscovery" ]]; then
  discovery_source="$support_dir/bin/SnapcastRemoteDiscovery"
fi
if [[ -z "$discovery_source" &&
  -x "$repo_root/native/.build/release/SnapcastRemoteDiscovery" ]]; then
  discovery_source="$repo_root/native/.build/release/SnapcastRemoteDiscovery"
fi
if [[ -z "$discovery_source" ]]; then
  swift build --package-path "$repo_root/native" -c release \
    --product SnapcastRemoteDiscovery >/dev/null || exit 1
  discovery_source="$repo_root/native/.build/release/SnapcastRemoteDiscovery"
fi
[[ -x "$discovery_source" && ! -L "$discovery_source" ]] || {
  print -u2 "SnapcastRemoteDiscovery executable is unavailable."
  exit 1
}
install -m 755 "$discovery_source" "$upload_dir/bin/SnapcastRemoteDiscovery"

client_source="${SNAPCAST_CLIENT_SOURCE:-}"
if [[ -z "$client_source" &&
  -x "$support_dir/bin/snapclient" ]]; then
  client_source="$support_dir/bin/snapclient"
fi
if [[ -z "$client_source" &&
  -x "$repo_root/.build/bin/snapclient" ]]; then
  client_source="$repo_root/.build/bin/snapclient"
fi
[[ -n "$client_source" && -x "$client_source" && ! -L "$client_source" ]] || {
  print -u2 "Snapclient executable is unavailable."
  exit 1
}
install -m 755 "$client_source" "$upload_dir/bin/snapclient"

PAIR_RENDER_HOME="$remote_home" \
PAIR_RENDER_HOMEBREW_BIN="$remote_brew_bin" \
render_pair_template \
  "$script_dir/remote-client-launch.sh" \
  "$upload_dir/remote-client-launch.sh"
PAIR_RENDER_HOME="$remote_home" \
PAIR_RENDER_HOMEBREW_BIN="$remote_brew_bin" \
render_pair_template \
  "$script_dir/remote-endpoint.sh" \
  "$upload_dir/remote-endpoint.sh"
PAIR_RENDER_HOME="$remote_home" \
PAIR_RENDER_HOMEBREW_BIN="$remote_brew_bin" \
render_pair_template \
  "$repo_root/integration/launchagents/remote-client.plist.in" \
  "$upload_dir/remote-client.plist"
PAIR_RENDER_HOME="$remote_home" \
PAIR_RENDER_HOMEBREW_BIN="$remote_brew_bin" \
render_pair_template \
  "$repo_root/integration/launchagents/remote-discovery.plist.in" \
  "$upload_dir/remote-discovery.plist"

chmod 755 "$upload_dir/remote-client-launch.sh" \
  "$upload_dir/remote-endpoint.sh"
install -m 755 "$script_dir/install-remote-discovery.sh" \
  "$upload_dir/install-remote-discovery.sh"
install -m 600 "$local_stage/pair-discovery.json" \
  "$upload_dir/pair-discovery.json"
install -m 600 "$local_stage/pair-discovery-secret" \
  "$upload_dir/pair-discovery-secret"
/usr/bin/jq -n \
  --arg serverHost "$SOURCE_HOST" \
  '{schemaVersion: 1, serverHost: $serverHost, serverPort: 1704}' \
  > "$upload_dir/remote-server.json"
chmod 600 "$upload_dir/remote-server.json"

"$ssh_bin" "$remote" "mkdir -p -- ${(q)remote_state}" || exit 2
"$scp_bin" -r "$upload_dir" "$remote:$remote_stage_relative" >/dev/null || exit 2
if ! "$ssh_bin" "$remote" \
  "cd ${(q)remote_support}" \
  "&&" \
  "SNAPCAST_STAGING_DIR=state/${remote_stage:t}" \
  "/bin/zsh ${(q)remote_stage}/install-remote-discovery.sh"; then
  "$ssh_bin" "$remote" "rm -rf -- ${(q)remote_stage}" 2>/dev/null || true
  exit 1
fi
"$ssh_bin" "$remote" "rm -rf -- ${(q)remote_stage}" 2>/dev/null || true

if ! remote_address="$(resolve_remote_ipv4 "$SOURCE_HOST")"; then
  print -u2 "Could not resolve the remote IPv4 address."
  exit 2
fi

timestamp="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
/usr/bin/jq \
  --arg host "$remote_address" \
  --arg helperPath "$remote_support/remote-endpoint.sh" \
  '.host = $host | .helperPath = $helperPath' \
  "$remote_control" > "$local_stage/remote-control.json"
pair_id="$(/usr/bin/jq -er '.pairId' "$local_stage/pair-discovery.json")"
/usr/bin/jq -n \
  --arg pairId "$pair_id" \
  --arg sourceAddress "$SOURCE_HOST" \
  --arg remoteAddress "$remote_address" \
  --arg timestamp "$timestamp" \
  '{
    schemaVersion: 1,
    pairId: $pairId,
    sourceAddress: $sourceAddress,
    remoteAddress: $remoteAddress,
    lastDiscoveredAt: $timestamp,
    lastRepairedAt: $timestamp
  }' > "$local_stage/pair-network.json"
chmod 600 "$local_stage/remote-control.json" \
  "$local_stage/pair-network.json"

mv "$local_stage/pair-discovery-secret" \
  "$state_dir/pair-discovery-secret"
mv "$local_stage/pair-discovery.json" \
  "$state_dir/pair-discovery.json"
mv "$local_stage/ssh_known_hosts" \
  "$state_dir/ssh_known_hosts"
mv "$local_stage/remote-control.json" \
  "$remote_control"
mv "$local_stage/pair-network.json" \
  "$network_state"

update_addresses="$support_dir/update-pair-addresses.sh"
if [[ ! -f "$update_addresses" ]]; then
  update_addresses="$script_dir/update-pair-addresses.sh"
fi
SNAPCAST_SUPPORT_DIR="$support_dir" \
  /bin/zsh "$update_addresses" >/dev/null || exit 1

cleanup_local_stage
trap - EXIT

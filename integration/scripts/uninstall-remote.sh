#!/bin/zsh
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
source "$script_dir/pair-config.sh"
load_pair_config
require_pair_config

support_dir="${SNAPCAST_SUPPORT_DIR:-$HOME/Library/Application Support/Snapcast}"
known_hosts="$support_dir/state/ssh_known_hosts"
ssh_bin="${SNAPCAST_SSH_BIN:-/usr/bin/ssh}"

[[ "$REMOTE_USER" =~ '^[A-Za-z0-9._-]{1,64}$' ]] || {
  print -u2 "Remote user is invalid."
  exit 1
}
[[ "$REMOTE_HOST" =~ '^([A-Za-z0-9][A-Za-z0-9.-]{0,251}|\[[0-9A-Fa-f:]+\])$' ]] || {
  print -u2 "Remote host is invalid."
  exit 1
}
[[ -f "$known_hosts" && ! -L "$known_hosts" ]] || {
  print -u2 "The pinned remote host identity is unavailable. Run remote setup again."
  exit 1
}
[[ "$(stat -f '%u' "$known_hosts")" == "$(id -u)" ]] || {
  print -u2 "The pinned remote host identity has an invalid owner."
  exit 1
}

"$ssh_bin" \
  -o BatchMode=yes \
  -o ConnectTimeout=3 \
  -o ServerAliveInterval=2 \
  -o ServerAliveCountMax=2 \
  -o StrictHostKeyChecking=yes \
  -o GlobalKnownHostsFile=/dev/null \
  -o "UserKnownHostsFile=\"$known_hosts\"" \
  -o HostKeyAlias=pair-remote \
  "$REMOTE_USER@$REMOTE_HOST" \
  '/bin/zsh -s' <<'REMOTE_UNINSTALL'
set -euo pipefail

uid="$(id -u)"
support_dir="$HOME/Library/Application Support/Snapcast"
launch_dir="$HOME/Library/LaunchAgents"
launchctl_bin="${LAUNCHCTL_BIN:-/bin/launchctl}"

for label in com.snapcast.remote-client com.snapcast.remote-discovery; do
  "$launchctl_bin" bootout "gui/$uid/$label" 2>/dev/null || true
done

rm -f \
  "$launch_dir/com.snapcast.remote-client.plist" \
  "$launch_dir/com.snapcast.remote-discovery.plist" \
  "$support_dir/remote-client-launch.sh" \
  "$support_dir/remote-endpoint.sh" \
  "$support_dir/bin/SnapcastRemoteDiscovery" \
  "$support_dir/state/pair-discovery.json" \
  "$support_dir/state/pair-discovery-secret" \
  "$support_dir/state/remote-server.json" \
  "$support_dir/state/connection-status.sock"

print "Removed the remote Snapcast discovery and client services."
REMOTE_UNINSTALL

print "Remote discovery and client services were removed."

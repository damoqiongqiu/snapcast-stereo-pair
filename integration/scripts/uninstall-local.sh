#!/bin/zsh
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
source "$repo_root/integration/scripts/pair-config.sh"
load_pair_config

uid="$(id -u)"
support_dir="${SNAPCAST_SUPPORT_DIR:-$HOME/Library/Application Support/Snapcast}"

for label in com.snapcast.local-client com.snapcast.capture com.snapcast.server com.snapcast.route com.snapcast.splitter com.snapcast.pairing com.snapcast.wake-recovery com.snapcast.control-agent; do
  launchctl bootout "gui/$uid/$label" 2>/dev/null || true
done

SwitchAudioSource -u "$NATIVE_OUTPUT_DEVICE_UID" -t output || true

rm -f \
  "$support_dir/bin/SnapcastRemoteDiscovery" \
  "$support_dir/pair-discovery.sh" \
  "$support_dir/pair-network-migration.sh" \
  "$support_dir/install-remote-discovery.sh" \
  "$support_dir/update-pair-addresses.sh" \
  "$support_dir/uninstall-remote.sh" \
  "$support_dir/state/pair-discovery.json" \
  "$support_dir/state/pair-discovery-secret" \
  "$support_dir/state/pair-network.json" \
  "$support_dir/state/ssh_known_hosts"

print "Snapcast services stopped and local speaker restored."
print "Local peer-discovery files were removed; audio and pairing configuration was preserved."

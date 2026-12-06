#!/bin/zsh
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
source "$repo_root/integration/scripts/install-lifecycle.sh"

[[ "$(installation_lifecycle_action "" "" 0.2.0 digest yes false)" == "fresh" ]]
[[ "$(installation_lifecycle_action 0.2.0 digest 0.2.0 digest yes false)" == "up-to-date" ]]
[[ "$(installation_lifecycle_action 0.2.0 digest 0.2.0 digest no false)" == "repair" ]]
[[ "$(installation_lifecycle_action 0.2.0 old-digest 0.2.0 new-digest yes false)" == "repair" ]]
[[ "$(installation_lifecycle_action 0.2.0 digest 0.3.0 digest yes false)" == "upgrade" ]]
[[ "$(installation_lifecycle_action 0.3.0 digest 0.2.0 digest yes false)" == "downgrade" ]]
[[ "$(installation_lifecycle_action 0.2.0 digest 0.2.0 digest yes true)" == "force" ]]

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
export SNAPCAST_SUPPORT_DIR="$tmp_dir/support"
export SNAPCAST_APP_PATH="$tmp_dir/app/MacBook Stereo Pair.app"
export SNAPCAST_LAUNCH_DIR="$tmp_dir/launch"
mkdir -p \
  "$SNAPCAST_SUPPORT_DIR/bin" \
  "$SNAPCAST_SUPPORT_DIR/setup" \
  "$SNAPCAST_SUPPORT_DIR/state" \
  "$SNAPCAST_APP_PATH/Contents/MacOS" \
  "$SNAPCAST_LAUNCH_DIR"

for file in \
  "$SNAPCAST_APP_PATH/Contents/MacOS/MacStereoPair" \
  "$SNAPCAST_SUPPORT_DIR/bin/StereoPairAgent" \
  "$SNAPCAST_SUPPORT_DIR/bin/SnapcastRemoteDiscovery" \
  "$SNAPCAST_SUPPORT_DIR/bin/mac-stereo-pairctl" \
  "$SNAPCAST_SUPPORT_DIR/bin/snapserver" \
  "$SNAPCAST_SUPPORT_DIR/bin/snapclient" \
  "$SNAPCAST_SUPPORT_DIR/bin/set-audio-volume" \
  "$SNAPCAST_SUPPORT_DIR/bin/wake-recovery-listener" \
  "$SNAPCAST_SUPPORT_DIR/setup/native-setup-helper.sh" \
  "$SNAPCAST_SUPPORT_DIR/setup/source-root" \
  "$SNAPCAST_SUPPORT_DIR/state/audio-devices.json" \
  "$SNAPCAST_SUPPORT_DIR/set-mode.sh" \
  "$SNAPCAST_SUPPORT_DIR/ensure-pair-routing.sh" \
  "$SNAPCAST_SUPPORT_DIR/audio-levels.sh" \
  "$SNAPCAST_SUPPORT_DIR/route-audio.sh" \
  "$SNAPCAST_SUPPORT_DIR/wake-recovery-local.sh" \
  "$SNAPCAST_SUPPORT_DIR/health-marker.sh" \
  "$SNAPCAST_SUPPORT_DIR/audio-profile.sh" \
  "$SNAPCAST_SUPPORT_DIR/pair-config.sh" \
  "$SNAPCAST_SUPPORT_DIR/pair-discovery.sh" \
  "$SNAPCAST_SUPPORT_DIR/pair-network-migration.sh" \
  "$SNAPCAST_SUPPORT_DIR/install-remote-discovery.sh" \
  "$SNAPCAST_SUPPORT_DIR/update-pair-addresses.sh" \
  "$SNAPCAST_SUPPORT_DIR/uninstall-remote.sh" \
  "$SNAPCAST_LAUNCH_DIR/com.snapcast.server.plist" \
  "$SNAPCAST_LAUNCH_DIR/com.snapcast.local-client.plist" \
  "$SNAPCAST_LAUNCH_DIR/com.snapcast.route.plist" \
  "$SNAPCAST_LAUNCH_DIR/com.snapcast.splitter.plist" \
  "$SNAPCAST_LAUNCH_DIR/com.snapcast.pairing.plist" \
  "$SNAPCAST_LAUNCH_DIR/com.snapcast.wake-recovery.plist" \
  "$SNAPCAST_LAUNCH_DIR/com.snapcast.control-agent.plist"; do
  print -r -- "$file" > "$file"
done

export PAIR_CONFIG_FILE="$tmp_dir/pair.env"
cat > "$PAIR_CONFIG_FILE" <<'EOF'
CONFIG_SCHEMA="1"
REMOTE_USER="tester"
REMOTE_HOST="remote.test"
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
print -r -- '{"schemaVersion":1,"pairId":"00112233445566778899aabbccddeeff"}' \
  > "$SNAPCAST_SUPPORT_DIR/state/pair-discovery.json"
printf '0123456789abcdef0123456789abcdef' \
  > "$SNAPCAST_SUPPORT_DIR/state/pair-discovery-secret"
print -r -- '{
  "schemaVersion": 1,
  "pairId": "00112233445566778899aabbccddeeff",
  "sourceAddress": "192.0.2.10",
  "remoteAddress": "192.0.2.20",
  "lastDiscoveredAt": "2026-12-06T00:00:00Z",
  "lastRepairedAt": "2026-12-06T00:00:00Z"
}' > "$SNAPCAST_SUPPORT_DIR/state/pair-network.json"
print -r -- 'pair-remote ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITest' \
  > "$SNAPCAST_SUPPORT_DIR/state/ssh_known_hosts"
chmod 600 \
  "$SNAPCAST_SUPPORT_DIR/state/pair-discovery.json" \
  "$SNAPCAST_SUPPORT_DIR/state/pair-discovery-secret" \
  "$SNAPCAST_SUPPORT_DIR/state/pair-network.json" \
  "$SNAPCAST_SUPPORT_DIR/state/ssh_known_hosts"
digest="$(installation_asset_digest)"
write_installation_manifest 0.2.0 1 source "$digest"
[[ "$("$repo_root/integration/scripts/install-product.sh" --dry-run | awk -F= '$1=="action"{print $2}')" == "up-to-date" ]]
print -r -- '{"user":"tester","host":"remote.test","helperPath":"/tmp/mode"}' \
  > "$SNAPCAST_SUPPORT_DIR/state/remote-control.json"
refresh_installation_manifest_digest
[[ "$("$repo_root/integration/scripts/install-product.sh" --dry-run | awk -F= '$1=="action"{print $2}')" == "up-to-date" ]]
for missing_asset in \
  "$SNAPCAST_SUPPORT_DIR/bin/SnapcastRemoteDiscovery" \
  "$SNAPCAST_SUPPORT_DIR/pair-discovery.sh" \
  "$SNAPCAST_SUPPORT_DIR/pair-network-migration.sh" \
  "$SNAPCAST_SUPPORT_DIR/install-remote-discovery.sh" \
  "$SNAPCAST_SUPPORT_DIR/update-pair-addresses.sh"; do
  mv "$missing_asset" "$missing_asset.missing"
  [[ "$("$repo_root/integration/scripts/install-product.sh" --dry-run |
    awk -F= '$1=="action"{print $2}')" == "repair" ]]
  mv "$missing_asset.missing" "$missing_asset"
done
mv "$SNAPCAST_SUPPORT_DIR/state/pair-discovery-secret" \
  "$SNAPCAST_SUPPORT_DIR/state/pair-discovery-secret.missing"
[[ "$("$repo_root/integration/scripts/install-product.sh" --dry-run |
  awk -F= '$1=="action"{print $2}')" == "repair" ]]
mv "$SNAPCAST_SUPPORT_DIR/state/pair-discovery-secret.missing" \
  "$SNAPCAST_SUPPORT_DIR/state/pair-discovery-secret"
refresh_installation_manifest_digest
[[ "$("$repo_root/integration/scripts/install-product.sh" --force-reinstall --dry-run | awk -F= '$1=="action"{print $2}')" == "force" ]]
print -r -- 'LEFT_IS_REMOTE="false"' > "$PAIR_CONFIG_FILE"
[[ "$("$repo_root/integration/scripts/install-product.sh" --dry-run | awk -F= '$1=="action"{print $2}')" == "repair" ]]
cat > "$PAIR_CONFIG_FILE" <<'EOF'
CONFIG_SCHEMA="1"
REMOTE_USER="tester"
REMOTE_HOST="remote.test"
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
write_installation_manifest 0.1.0 1 source "$digest"
[[ "$("$repo_root/integration/scripts/install-product.sh" --dry-run | awk -F= '$1=="action"{print $2}')" == "upgrade" ]]
write_installation_manifest 0.3.0 1 source "$digest"
[[ "$("$repo_root/integration/scripts/install-product.sh" --dry-run | awk -F= '$1=="action"{print $2}')" == "downgrade" ]]

backup_dir="$tmp_dir/backup"
backup_installation_assets "$backup_dir"
credentials_before="$(shasum -a 256 \
  "$SNAPCAST_SUPPORT_DIR/state/pair-discovery.json" \
  "$SNAPCAST_SUPPORT_DIR/state/pair-discovery-secret" \
  "$SNAPCAST_SUPPORT_DIR/state/pair-network.json" \
  "$SNAPCAST_SUPPORT_DIR/state/ssh_known_hosts")"
print -r -- "changed" > "$SNAPCAST_SUPPORT_DIR/bin/StereoPairAgent"
print -r -- "changed" > "$SNAPCAST_APP_PATH/Contents/MacOS/MacStereoPair"
print -r -- "changed" > "$SNAPCAST_SUPPORT_DIR/state/audio-devices.json"
print -r -- "changed" > "$SNAPCAST_SUPPORT_DIR/state/pair-discovery.json"
print -r -- "changed" > "$SNAPCAST_SUPPORT_DIR/state/pair-discovery-secret"
print -r -- "changed" > "$SNAPCAST_SUPPORT_DIR/state/pair-network.json"
print -r -- "changed" > "$SNAPCAST_SUPPORT_DIR/state/ssh_known_hosts"
restore_installation_assets "$backup_dir"
grep -q "StereoPairAgent" "$SNAPCAST_SUPPORT_DIR/bin/StereoPairAgent"
grep -q "MacStereoPair" "$SNAPCAST_APP_PATH/Contents/MacOS/MacStereoPair"
grep -q "audio-devices" "$SNAPCAST_SUPPORT_DIR/state/audio-devices.json"
credentials_after="$(shasum -a 256 \
  "$SNAPCAST_SUPPORT_DIR/state/pair-discovery.json" \
  "$SNAPCAST_SUPPORT_DIR/state/pair-discovery-secret" \
  "$SNAPCAST_SUPPORT_DIR/state/pair-network.json" \
  "$SNAPCAST_SUPPORT_DIR/state/ssh_known_hosts")"
[[ "$credentials_before" == "$credentials_after" ]]

mkdir -p "$tmp_dir/bin"
cat > "$tmp_dir/bin/launchctl" <<'EOF'
#!/bin/zsh
exit 0
EOF
cat > "$tmp_dir/fake-native-install.sh" <<EOF
#!/bin/zsh
print -r -- changed > "$SNAPCAST_SUPPORT_DIR/bin/StereoPairAgent"
print -r -- changed > "$SNAPCAST_APP_PATH/Contents/MacOS/MacStereoPair"
EOF
cat > "$tmp_dir/fake-local-install.sh" <<'EOF'
#!/bin/zsh
exit 1
EOF
cat > "$tmp_dir/fake-migration.sh" <<EOF
#!/bin/zsh
print -r -- called >> "$tmp_dir/migration.log"
exit 0
EOF
cat > "$SNAPCAST_SUPPORT_DIR/set-mode.sh" <<'EOF'
#!/bin/zsh
exit 0
EOF
chmod 755 "$tmp_dir/bin/launchctl" "$tmp_dir/fake-native-install.sh" \
  "$tmp_dir/fake-local-install.sh" "$tmp_dir/fake-migration.sh" \
  "$SNAPCAST_SUPPORT_DIR/set-mode.sh"
write_installation_manifest 0.1.0 1 source "$digest"
set +e
PATH="$tmp_dir/bin:$PATH" \
SNAPCAST_INSTALL_NATIVE_SCRIPT="$tmp_dir/fake-native-install.sh" \
SNAPCAST_INSTALL_LOCAL_SCRIPT="$tmp_dir/fake-local-install.sh" \
SNAPCAST_PAIR_MIGRATION_SCRIPT="$tmp_dir/fake-migration.sh" \
  "$repo_root/integration/scripts/install-product.sh" >/dev/null 2>&1
install_status=$?
set -e
[[ "$install_status" -ne 0 ]]
grep -q "StereoPairAgent" "$SNAPCAST_SUPPORT_DIR/bin/StereoPairAgent"
grep -q "MacStereoPair" "$SNAPCAST_APP_PATH/Contents/MacOS/MacStereoPair"

cat > "$tmp_dir/fake-native-install.sh" <<EOF
#!/bin/zsh
print -r -- changed > "$SNAPCAST_SUPPORT_DIR/bin/StereoPairAgent"
print -r -- changed > "$SNAPCAST_APP_PATH/Contents/MacOS/MacStereoPair"
EOF
cat > "$tmp_dir/fake-local-install.sh" <<'EOF'
#!/bin/zsh
exit 0
EOF
cat > "$SNAPCAST_SUPPORT_DIR/set-mode.sh" <<'EOF'
#!/bin/zsh
print -r -- "$*" >> "$INSTALL_MODE_LOG"
EOF
chmod 755 "$tmp_dir/fake-native-install.sh" \
  "$tmp_dir/fake-local-install.sh" "$SNAPCAST_SUPPORT_DIR/set-mode.sh"
chmod +x "$SNAPCAST_SUPPORT_DIR/bin/StereoPairAgent" \
  "$SNAPCAST_SUPPORT_DIR/bin/mac-stereo-pairctl"
export INSTALL_MODE_LOG="$tmp_dir/install-mode.log"
print -r -- '{"mode":"system"}' > "$SNAPCAST_SUPPORT_DIR/state/audio-mode.json"
pair_credentials_before_force="$(shasum -a 256 \
  "$SNAPCAST_SUPPORT_DIR/state/pair-discovery.json" \
  "$SNAPCAST_SUPPORT_DIR/state/pair-discovery-secret")"

PATH="$tmp_dir/bin:$PATH" \
SNAPCAST_INSTALL_NATIVE_SCRIPT="$tmp_dir/fake-native-install.sh" \
SNAPCAST_INSTALL_LOCAL_SCRIPT="$tmp_dir/fake-local-install.sh" \
SNAPCAST_PAIR_MIGRATION_SCRIPT="$tmp_dir/fake-migration.sh" \
  "$repo_root/integration/scripts/install-product.sh" --force-reinstall >/dev/null
grep -qx "native" "$INSTALL_MODE_LOG"
grep -qx "called" "$tmp_dir/migration.log"
pair_credentials_after_force="$(shasum -a 256 \
  "$SNAPCAST_SUPPORT_DIR/state/pair-discovery.json" \
  "$SNAPCAST_SUPPORT_DIR/state/pair-discovery-secret")"
[[ "$pair_credentials_after_force" == "$pair_credentials_before_force" ]]

cat > "$tmp_dir/fake-migration-failure.sh" <<'EOF'
#!/bin/zsh
exit 2
EOF
chmod 755 "$tmp_dir/fake-migration-failure.sh"
PATH="$tmp_dir/bin:$PATH" \
SNAPCAST_INSTALL_NATIVE_SCRIPT="$tmp_dir/fake-native-install.sh" \
SNAPCAST_INSTALL_LOCAL_SCRIPT="$tmp_dir/fake-local-install.sh" \
SNAPCAST_PAIR_MIGRATION_SCRIPT="$tmp_dir/fake-migration-failure.sh" \
  "$repo_root/integration/scripts/install-product.sh" --force-reinstall >/dev/null
pair_credentials_after_failure="$(shasum -a 256 \
  "$SNAPCAST_SUPPORT_DIR/state/pair-discovery.json" \
  "$SNAPCAST_SUPPORT_DIR/state/pair-discovery-secret")"
[[ "$pair_credentials_after_failure" == "$pair_credentials_after_force" ]]

cat > "$tmp_dir/bin/SwitchAudioSource" <<'EOF'
#!/bin/zsh
exit 0
EOF
chmod 755 "$tmp_dir/bin/SwitchAudioSource"
remote_uninstall_home="$tmp_dir/remote-uninstall-home"
remote_uninstall_support="$remote_uninstall_home/Library/Application Support/Snapcast"
remote_uninstall_launch="$remote_uninstall_home/Library/LaunchAgents"
mkdir -p "$remote_uninstall_support/bin" "$remote_uninstall_support/state" \
  "$remote_uninstall_launch"
chmod 700 "$remote_uninstall_home" "$remote_uninstall_support"
print -r -- preserve > "$remote_uninstall_support/bin/snapclient"
print -r -- preserve > "$remote_uninstall_support/state/audio-devices.json"
for file in \
  "$remote_uninstall_support/bin/SnapcastRemoteDiscovery" \
  "$remote_uninstall_support/remote-client-launch.sh" \
  "$remote_uninstall_support/remote-endpoint.sh" \
  "$remote_uninstall_support/state/pair-discovery.json" \
  "$remote_uninstall_support/state/pair-discovery-secret" \
  "$remote_uninstall_support/state/remote-server.json" \
  "$remote_uninstall_support/state/connection-status.sock" \
  "$remote_uninstall_launch/com.snapcast.remote-client.plist" \
  "$remote_uninstall_launch/com.snapcast.remote-discovery.plist"; do
  print -r -- remove > "$file"
done
cat > "$tmp_dir/bin/fake-ssh" <<'EOF'
#!/bin/zsh
print -r -- "$*" >> "$FAKE_SSH_LOG"
print -r -- "${(j: :)@}" >> "$FAKE_SSH_ARGUMENTS_LOG"
export HOME="$FAKE_REMOTE_HOME"
export LAUNCHCTL_BIN="$FAKE_LAUNCHCTL"
exec /bin/zsh -s
EOF
chmod 755 "$tmp_dir/bin/fake-ssh"
install -m 644 "$repo_root/integration/scripts/pair-config.sh" \
  "$SNAPCAST_SUPPORT_DIR/pair-config.sh"
install -m 755 "$repo_root/integration/scripts/uninstall-remote.sh" \
  "$SNAPCAST_SUPPORT_DIR/uninstall-remote.sh"
export FAKE_SSH_LOG="$tmp_dir/remote-uninstall-ssh.log"
export FAKE_SSH_ARGUMENTS_LOG="$tmp_dir/remote-uninstall-ssh-arguments.log"
export FAKE_REMOTE_HOME="$remote_uninstall_home"
export FAKE_LAUNCHCTL="$tmp_dir/bin/launchctl"
PATH="$tmp_dir/bin:$PATH" \
SNAPCAST_SUPPORT_DIR="$SNAPCAST_SUPPORT_DIR" \
SNAPCAST_SSH_BIN="$tmp_dir/bin/fake-ssh" \
PAIR_CONFIG_FILE="$PAIR_CONFIG_FILE" \
  "$SNAPCAST_SUPPORT_DIR/uninstall-remote.sh" >/dev/null
grep -Fq "StrictHostKeyChecking=yes" "$FAKE_SSH_LOG"
grep -Fq "HostKeyAlias=pair-remote" "$FAKE_SSH_LOG"
grep -Fq 'UserKnownHostsFile="' "$FAKE_SSH_ARGUMENTS_LOG"
[[ ! -e "$remote_uninstall_support/bin/SnapcastRemoteDiscovery" ]]
[[ ! -e "$remote_uninstall_support/remote-client-launch.sh" ]]
[[ ! -e "$remote_uninstall_support/remote-endpoint.sh" ]]
[[ ! -e "$remote_uninstall_support/state/pair-discovery.json" ]]
[[ ! -e "$remote_uninstall_support/state/pair-discovery-secret" ]]
[[ ! -e "$remote_uninstall_support/state/remote-server.json" ]]
[[ ! -e "$remote_uninstall_support/state/connection-status.sock" ]]
grep -qx "preserve" "$remote_uninstall_support/bin/snapclient"
grep -qx "preserve" "$remote_uninstall_support/state/audio-devices.json"
print -r -- preserve > "$SNAPCAST_SUPPORT_DIR/bin/snapclient"
print -r -- preserve > "$SNAPCAST_SUPPORT_DIR/state/remote-control.json"
PATH="$tmp_dir/bin:$PATH" \
SNAPCAST_SUPPORT_DIR="$SNAPCAST_SUPPORT_DIR" \
PAIR_CONFIG_FILE="$PAIR_CONFIG_FILE" \
  "$repo_root/integration/scripts/uninstall-local.sh" >/dev/null
[[ ! -e "$SNAPCAST_SUPPORT_DIR/bin/SnapcastRemoteDiscovery" ]]
[[ ! -e "$SNAPCAST_SUPPORT_DIR/pair-discovery.sh" ]]
[[ ! -e "$SNAPCAST_SUPPORT_DIR/state/pair-discovery.json" ]]
[[ ! -e "$SNAPCAST_SUPPORT_DIR/state/pair-discovery-secret" ]]
[[ ! -e "$SNAPCAST_SUPPORT_DIR/state/pair-network.json" ]]
[[ ! -e "$SNAPCAST_SUPPORT_DIR/state/ssh_known_hosts" ]]
[[ -f "$SNAPCAST_SUPPORT_DIR/pair-config.sh" ]]
grep -qx "preserve" "$SNAPCAST_SUPPORT_DIR/bin/snapclient"
grep -qx "preserve" "$SNAPCAST_SUPPORT_DIR/state/remote-control.json"

print "Install lifecycle tests passed"

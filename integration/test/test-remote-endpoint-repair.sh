#!/bin/zsh
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
tmp_dir="$(mktemp -d)"
support_dir="$tmp_dir/support"
pair_config="$tmp_dir/pair.env"
network_state="$support_dir/state/pair-network.json"
pair_id="00112233445566778899aabbccddeeff"

cleanup() {
  rm -rf "$tmp_dir"
}
trap cleanup EXIT

export PAIR_CONFIG_FILE="$pair_config"
mkdir -p "$support_dir/state"
chmod 700 "$support_dir" "$support_dir/state"
install -m 755 "$repo_root/integration/scripts/update-pair-addresses.sh" \
  "$support_dir/update-pair-addresses.sh"
install -m 644 "$repo_root/integration/scripts/pair-config.sh" \
  "$support_dir/pair-config.sh"

write_pair_config() {
  cat > "$pair_config" <<'EOF'
CONFIG_SCHEMA="1"
REMOTE_USER="tester"
REMOTE_HOST="old.remote"
SOURCE_HOST="192.0.2.1"
LEFT_IS_REMOTE="false"
CAPTURE_DEVICE="Capture Device"
CAPTURE_DEVICE_UID="capture-uid"
LOCAL_OUTPUT_DEVICE="local-output"
NATIVE_OUTPUT_DEVICE_UID="native-output"
REMOTE_OUTPUT_DEVICE_UID="remote-output"
LOCAL_CLIENT_ID="local-client"
REMOTE_CLIENT_ID="remote-client"
EOF
  chmod 600 "$pair_config"
}

write_network_state() {
  local pair="$1"
  local source_address="$2"
  local remote_address="$3"
  rm -f "$network_state"
  jq -n \
    --arg pairId "$pair" \
    --arg sourceAddress "$source_address" \
    --arg remoteAddress "$remote_address" \
    '{
      schemaVersion: 1,
      pairId: $pairId,
      sourceAddress: $sourceAddress,
      remoteAddress: $remoteAddress,
      lastDiscoveredAt: "2026-12-06T04:00:00Z",
      lastRepairedAt: "2026-12-06T04:00:01Z"
    }' > "$network_state"
  chmod 600 "$network_state"
}

assert_rejected_without_config_change() {
  local label="$1"
  local before
  before="$(cat "$pair_config")"
  if "$support_dir/update-pair-addresses.sh" >"$tmp_dir/$label.out" 2>"$tmp_dir/$label.err"; then
    print -u2 "Expected update-pair-addresses.sh to reject $label"
    exit 1
  fi
  [[ "$(cat "$pair_config")" == "$before" ]]
}

write_pair_config
write_network_state "$pair_id" "192.0.2.10" "192.0.2.11"

export REMOTE_HOST="environment-override.invalid"
"$support_dir/update-pair-addresses.sh"
[[ "$REMOTE_HOST" == "environment-override.invalid" ]]
unset REMOTE_HOST

[[ "$(stat -f '%Lp' "$pair_config")" == "600" ]]
(
  source "$repo_root/integration/scripts/pair-config.sh"
  load_pair_config
  [[ "$REMOTE_HOST" == "192.0.2.11" ]]
  [[ "$SOURCE_HOST" == "192.0.2.10" ]]
  [[ "$REMOTE_USER" == "tester" ]]
  [[ "$LEFT_IS_REMOTE" == "false" ]]
  [[ "$CAPTURE_DEVICE" == "Capture Device" ]]
  [[ "$CAPTURE_DEVICE_UID" == "capture-uid" ]]
  [[ "$LOCAL_OUTPUT_DEVICE" == "local-output" ]]
  [[ "$NATIVE_OUTPUT_DEVICE_UID" == "native-output" ]]
  [[ "$REMOTE_OUTPUT_DEVICE_UID" == "remote-output" ]]
  [[ "$LOCAL_CLIENT_ID" == "local-client" ]]
  [[ "$REMOTE_CLIENT_ID" == "remote-client" ]]
)

write_pair_config
write_network_state "$pair_id" "not-an-address" "192.0.2.11"
assert_rejected_without_config_change "invalid-source-address"

write_pair_config
write_network_state "$pair_id" "192.0.2.10" "192.0.2.999"
assert_rejected_without_config_change "invalid-remote-address"

write_pair_config
write_network_state "ABCDEFABCDEFABCDEFABCDEFABCDEFAB" "192.0.2.10" "192.0.2.11"
assert_rejected_without_config_change "invalid-pair-id"

write_pair_config
write_network_state "$pair_id" "192.0.2.10" "192.0.2.11"
chmod 640 "$network_state"
assert_rejected_without_config_change "insecure-state-mode"

write_pair_config
write_network_state "$pair_id" "192.0.2.10" "192.0.2.11"
jq '.schemaVersion = 2' "$network_state" > "$tmp_dir/schema.json"
install -m 600 "$tmp_dir/schema.json" "$network_state"
assert_rejected_without_config_change "unsupported-schema"

write_pair_config
write_network_state "$pair_id" "192.0.2.10" "192.0.2.11"
mv "$network_state" "$tmp_dir/network.json"
ln -s "$tmp_dir/network.json" "$network_state"
assert_rejected_without_config_change "symlink-state"

write_pair_config
write_network_state "$pair_id" "192.0.2.10" "192.0.2.11"
chmod 770 "$support_dir/state"
assert_rejected_without_config_change "group-writable-state-directory"
chmod 700 "$support_dir/state"

write_pair_config
write_network_state "$pair_id" "192.0.2.10" "192.0.2.11"
chmod 770 "$support_dir"
assert_rejected_without_config_change "group-writable-support-directory"
chmod 700 "$support_dir"

write_pair_config
write_network_state "$pair_id" "192.0.2.10" "192.0.2.11"
set +e
"$support_dir/update-pair-addresses.sh" unexpected >/dev/null 2>&1
argument_status=$?
set -e
[[ "$argument_status" -eq 2 ]]

swift test --package-path "$repo_root/native" \
  --filter RemoteEndpointRepairerTests >/dev/null

print "Remote endpoint repair tests passed"

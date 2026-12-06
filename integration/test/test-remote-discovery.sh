#!/bin/zsh
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
tmp_dir="$(mktemp -d)"
receiver_pid=""
daemon_pid=""

cleanup() {
  if [[ -n "$daemon_pid" ]]; then
    kill "$daemon_pid" 2>/dev/null || true
    wait "$daemon_pid" 2>/dev/null || true
  fi
  if [[ -n "$receiver_pid" ]]; then
    kill "$receiver_pid" 2>/dev/null || true
    wait "$receiver_pid" 2>/dev/null || true
  fi
  rm -rf "$tmp_dir"
}
trap cleanup EXIT

swift build --package-path "$repo_root/native" --product SnapcastRemoteDiscovery
swift_bin="$(swift build --package-path "$repo_root/native" --show-bin-path)"
discovery_bin="$swift_bin/SnapcastRemoteDiscovery"
clang -std=c11 -Wall -Wextra -Werror \
  "$repo_root/integration/test/discovery_receiver.c" \
  -o "$tmp_dir/discovery_receiver"

state_dir="$tmp_dir/state"
socket_path="$state_dir/connection-status.sock"
received="$tmp_dir/received.txt"
mkdir -m 700 "$state_dir"
print -rn -- '{"schemaVersion":1,"pairId":"00112233445566778899aabbccddeeff"}' \
  > "$state_dir/pair-discovery.json"
dd if=/dev/zero of="$state_dir/pair-discovery-secret" bs=32 count=1 2>/dev/null
chmod 600 "$state_dir/pair-discovery.json" "$state_dir/pair-discovery-secret"
credentials_before="$(shasum -a 256 "$state_dir/pair-discovery.json" "$state_dir/pair-discovery-secret")"

"$tmp_dir/discovery_receiver" --receive 47824 "$received" &
receiver_pid=$!
SNAPCAST_STATE_DIR="$state_dir" \
  SNAPCAST_CONNECTION_STATUS_SOCKET="$socket_path" \
  "$discovery_bin" > "$tmp_dir/discovery.log" 2>&1 &
daemon_pid=$!

for _ in {1..40}; do
  [[ -S "$socket_path" ]] && break
  sleep 0.05
done
[[ -S "$socket_path" ]]
[[ "$(stat -f '%Lp' "$socket_path")" == "600" ]]

"$tmp_dir/discovery_receiver" --send "$socket_path" CONNECTED
[[ "$("$discovery_bin" --status --socket "$socket_path")" == "connected" ]]

sleep 2
[[ ! -s "$received" ]]

"$tmp_dir/discovery_receiver" --send "$socket_path" DISCONNECTED
[[ "$("$discovery_bin" --status --socket "$socket_path")" == "disconnected" ]]
sleep 2.5

line_count="$(wc -l < "$received" | tr -d ' ')"
[[ "$line_count" -ge 2 ]]
awk -v limit=128 'NF != 2 || $2 <= 0 || $2 >= limit { exit 1 }' "$received"
awk 'NR > 1 && $1 - previous < 900000000 { exit 1 } { previous = $1 }' "$received"

"$tmp_dir/discovery_receiver" --send "$socket_path" CONNECTED
[[ "$("$discovery_bin" --status --socket "$socket_path")" == "connected" ]]
sleep 0.5
connected_count="$(wc -l < "$received" | tr -d ' ')"
sleep 1.5
[[ "$(wc -l < "$received" | tr -d ' ')" == "$connected_count" ]]

credentials_after="$(shasum -a 256 "$state_dir/pair-discovery.json" "$state_dir/pair-discovery-secret")"
[[ "$credentials_before" == "$credentials_after" ]]

print "Remote discovery tests passed"

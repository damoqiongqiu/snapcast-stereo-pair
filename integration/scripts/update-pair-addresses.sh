#!/bin/zsh
set -euo pipefail

if (( $# != 0 )); then
  print -u2 "Usage: $0"
  exit 2
fi

script_dir="$(cd "$(dirname "$0")" && pwd)"
support_dir="${SNAPCAST_SUPPORT_DIR:-$script_dir}"
network_state="$support_dir/state/pair-network.json"
pair_config_library="$support_dir/pair-config.sh"

require_directory() {
  local directory="$1"
  local private="$2"
  local mode
  [[ -d "$directory" && ! -L "$directory" ]] || {
    print -u2 "Pair support directory is unavailable."
    exit 1
  }
  [[ "$(stat -f '%u' "$directory")" == "$(id -u)" ]] || {
    print -u2 "Pair support directory has an invalid owner."
    exit 1
  }
  mode="$(stat -f '%Lp' "$directory")"
  if [[ "$private" == "true" ]]; then
    (( (8#$mode & 8#077) == 0 )) || {
      print -u2 "Pair state directory permissions are too broad."
      exit 1
    }
  else
    (( (8#$mode & 8#022) == 0 )) || {
      print -u2 "Pair support directory is writable by another user."
      exit 1
    }
  fi
}

require_directory "$support_dir" false
require_directory "$support_dir/state" true

[[ -f "$pair_config_library" && ! -L "$pair_config_library" ]] || {
  print -u2 "Pair configuration library is unavailable."
  exit 1
}
[[ "$(stat -f '%u' "$pair_config_library")" == "$(id -u)" ]] || {
  print -u2 "Pair configuration library has an invalid owner."
  exit 1
}
library_mode="$(stat -f '%Lp' "$pair_config_library")"
(( (8#$library_mode & 8#022) == 0 )) || {
  print -u2 "Pair configuration library is writable by another user."
  exit 1
}

[[ -f "$network_state" && ! -L "$network_state" ]] || {
  print -u2 "Pair network state is unavailable."
  exit 1
}
[[ "$(stat -f '%u' "$network_state")" == "$(id -u)" ]] || {
  print -u2 "Pair network state has an invalid owner."
  exit 1
}
state_mode="$(stat -f '%Lp' "$network_state")"
(( (8#$state_mode & 8#077) == 0 )) || {
  print -u2 "Pair network state permissions are too broad."
  exit 1
}

jq -e '
  def ipv4:
    test("^((25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\\.){3}(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])$");
  def timestamp:
    type == "string" and (try fromdateiso8601 catch null) != null;
  .schemaVersion == 1
  and (.pairId | type == "string" and test("^[0-9a-f]{32}$"))
  and (.sourceAddress | type == "string" and ipv4)
  and (.remoteAddress | type == "string" and ipv4)
  and (.lastDiscoveredAt | timestamp)
  and (.lastRepairedAt | timestamp)
' "$network_state" >/dev/null 2>&1 || {
  print -u2 "Pair network state is invalid."
  exit 1
}

source_address="$(jq -er '.sourceAddress' "$network_state")" || exit 1
remote_address="$(jq -er '.remoteAddress' "$network_state")" || exit 1

source "$pair_config_library"
load_pair_config
validate_pair_config_schema || {
  print -u2 "Pair configuration schema is unsupported."
  exit 1
}

REMOTE_HOST="$remote_address"
SOURCE_HOST="$source_address"
save_pair_config

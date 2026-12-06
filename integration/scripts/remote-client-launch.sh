#!/bin/zsh
set -euo pipefail

support_dir="@SUPPORT_DIR@"
state_dir="$support_dir/state"
target="$state_dir/remote-server.json"

is_ipv4() {
  [[ "$1" =~ '^((25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\.){3}(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])$' ]]
}

if (( $# > 0 )) && [[ "$1" != "--validate" ]]; then
  print -u2 "remote-client-launch.sh accepts no arguments"
  exit 2
fi
if (( $# > 1 )); then
  print -u2 "remote-client-launch.sh accepts no arguments"
  exit 2
fi

[[ -f "$target" && ! -L "$target" ]] || {
  print -u2 "Remote client target is unavailable."
  exit 1
}
[[ "$(stat -f '%u' "$target")" == "$(id -u)" ]] || {
  print -u2 "Remote client target has an invalid owner."
  exit 1
}
[[ "$(stat -f '%Lp' "$target")" == "600" ]] || {
  print -u2 "Remote client target permissions are too broad."
  exit 1
}

schema_version="$(/usr/bin/plutil -extract schemaVersion raw -o - "$target" 2>/dev/null)" || exit 1
host="$(/usr/bin/plutil -extract serverHost raw -o - "$target" 2>/dev/null)" || exit 1
port="$(/usr/bin/plutil -extract serverPort raw -o - "$target" 2>/dev/null)" || exit 1

[[ "$schema_version" == "1" ]] || {
  print -u2 "Remote client target schema is unsupported."
  exit 1
}
is_ipv4 "$host" || {
  print -u2 "Remote client target address is invalid."
  exit 1
}
[[ "$port" == "1704" ]] || {
  print -u2 "Remote client target port is invalid."
  exit 1
}

export SNAPCAST_CONNECTION_STATUS_SOCKET="$state_dir/connection-status.sock"

if [[ "${1:-}" == "--validate" ]]; then
  exit 0
fi

exec "$support_dir/bin/snapclient" "tcp://$host:$port" \
  --hostID "@REMOTE_CLIENT_ID@" \
  --logsink "file:@LOG_DIR@/client.log" \
  --logfilter '*:info'

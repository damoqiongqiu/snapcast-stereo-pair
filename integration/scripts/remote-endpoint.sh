#!/bin/zsh
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
support_dir="${SNAPCAST_SUPPORT_DIR:-@SUPPORT_DIR@}"
state_dir="$support_dir/state"
target="$state_dir/remote-server.json"
wrapper="$support_dir/remote-client-launch.sh"
remote_mode="$support_dir/remote-mode.sh"
discovery_bin="${SNAPCAST_DISCOVERY_BIN:-$support_dir/bin/SnapcastRemoteDiscovery}"
launchctl_bin="${LAUNCHCTL_BIN:-/bin/launchctl}"
launchd_uid="${SNAPCAST_LAUNCHD_UID:-$(id -u)}"

is_ipv4() {
  [[ "$1" =~ '^((25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\.){3}(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])$' ]]
}

require_state() {
  [[ -d "$state_dir" && ! -L "$state_dir" ]] || {
    print -u2 "Remote endpoint state directory is unavailable."
    exit 1
  }
  [[ "$(stat -f '%u' "$state_dir")" == "$(id -u)" ]] || {
    print -u2 "Remote endpoint state directory has an invalid owner."
    exit 1
  }
  (( (8#$(stat -f '%Lp' "$state_dir") & 8#077) == 0 )) || {
    print -u2 "Remote endpoint state directory permissions are too broad."
    exit 1
  }
}

set_mode() {
  local mode="$1"
  case "$mode" in
    system|snapcast)
      ;;
    *)
      print -u2 "Remote audio mode is invalid."
      return 2
      ;;
  esac
  [[ -f "$remote_mode" && ! -L "$remote_mode" && -x "$remote_mode" ]] || {
    print -u2 "Remote mode helper is unavailable."
    return 1
  }
  [[ "$(stat -f '%u' "$remote_mode")" == "$(id -u)" ]] || {
    print -u2 "Remote mode helper has an invalid owner."
    return 1
  }
  (( (8#$(stat -f '%Lp' "$remote_mode") & 8#022) == 0 )) || {
    print -u2 "Remote mode helper is writable by another user."
    return 1
  }
  exec /bin/zsh "$remote_mode" "$mode"
}

set_server() {
  local host="$1"
  local temporary
  local target_changed=true
  is_ipv4 "$host" || {
    print -u2 "Remote server address is invalid."
    return 1
  }
  require_state
  if [[ -f "$target" && ! -L "$target" ]] &&
    "$wrapper" --validate >/dev/null 2>&1; then
    local existing_host
    existing_host="$(
      /usr/bin/plutil -extract serverHost raw -o - "$target" 2>/dev/null
    )" || existing_host=""
    [[ "$existing_host" == "$host" ]] && target_changed=false
  fi

  if [[ "$target_changed" == "true" ]]; then
    temporary="$(mktemp "$state_dir/.remote-server.XXXXXX")"
    if ! printf '{\n  "schemaVersion" : 1,\n  "serverHost" : "%s",\n  "serverPort" : 1704\n}\n' \
      "$host" > "$temporary"; then
      rm -f "$temporary"
      return 1
    fi
    if ! chmod 600 "$temporary"; then
      rm -f "$temporary"
      return 1
    fi
    if ! mv "$temporary" "$target"; then
      rm -f "$temporary"
      return 1
    fi

    "$wrapper" --validate
    "$launchctl_bin" kickstart -k "gui/$launchd_uid/com.snapcast.remote-client"
    "$launchctl_bin" kickstart -k "gui/$launchd_uid/com.snapcast.remote-wake-recovery"
  fi

  local attempt connection_status
  for attempt in {1..10}; do
    if connection_status="$("$discovery_bin" --status \
      --socket "$state_dir/connection-status.sock" 2>/dev/null)"; then
      case "$connection_status" in
        connected)
          return 0
          ;;
        disconnected)
          ;;
        *)
          ;;
      esac
    fi
    /bin/sleep 0.5
  done
  return 3
}

query_status() {
  "$discovery_bin" --status \
    --socket "$state_dir/connection-status.sock"
}

case "${1:-}" in
  system|snapcast)
    (( $# == 1 )) || {
      print -u2 "Usage: $0 {system|snapcast}"
      exit 2
    }
    set_mode "$1"
    ;;
  set-server)
    (( $# == 2 )) || {
      print -u2 "Usage: $0 set-server <ipv4>"
      exit 2
    }
    set_server "$2"
    ;;
  status)
    (( $# == 1 )) || {
      print -u2 "Usage: $0 status"
      exit 2
    }
    if ! query_status; then
      print "unknown"
      exit 1
    fi
    ;;
  *)
    print -u2 "Usage: $0 {set-server <ipv4>|status|system|snapcast}"
    exit 2
    ;;
esac

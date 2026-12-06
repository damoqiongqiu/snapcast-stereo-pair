#!/bin/zsh

pair_discovery_state_directory_is_secure() {
  local state_dir="$1"
  local mode

  [[ -d "$state_dir" && ! -L "$state_dir" ]] || {
    print -u2 "Pair discovery state directory is unavailable."
    return 1
  }
  [[ "$(stat -f '%u' "$state_dir")" == "$(id -u)" ]] || {
    print -u2 "Pair discovery state directory has an invalid owner."
    return 1
  }
  mode="$(stat -f '%Lp' "$state_dir")"
  (( (8#$mode & 8#077) == 0 )) || {
    print -u2 "Pair discovery state directory permissions are too broad."
    return 1
  }
}

pair_discovery_credentials_file_is_secure() {
  local file="$1"

  [[ -f "$file" && ! -L "$file" ]] || {
    print -u2 "Pair discovery credential file is unavailable."
    return 1
  }
  [[ "$(stat -f '%u' "$file")" == "$(id -u)" ]] || {
    print -u2 "Pair discovery credential file has an invalid owner."
    return 1
  }
  [[ "$(stat -f '%Lp' "$file")" == "600" ]] || {
    print -u2 "Pair discovery credential permissions are too broad."
    return 1
  }
}

pair_discovery_validate_credentials() {
  local state_dir="$1"
  local metadata="$state_dir/pair-discovery.json"
  local secret="$state_dir/pair-discovery-secret"
  local secret_size

  pair_discovery_state_directory_is_secure "$state_dir" || return 1
  pair_discovery_credentials_file_is_secure "$metadata" || return 1
  pair_discovery_credentials_file_is_secure "$secret" || return 1

  /usr/bin/jq -e '
    keys == ["pairId", "schemaVersion"]
    and .schemaVersion == 1
    and (.pairId | type == "string" and test("^[0-9a-f]{32}$"))
  ' "$metadata" >/dev/null 2>&1 || {
    print -u2 "Pair discovery metadata is invalid."
    return 1
  }
  secret_size="$(wc -c < "$secret" | tr -d ' ')"
  [[ "$secret_size" == "32" ]] || {
    print -u2 "Pair discovery secret must be exactly 32 bytes."
    return 1
  }
}

pair_discovery_ensure_credentials() {
  local state_dir="$1"
  local metadata="$state_dir/pair-discovery.json"
  local secret="$state_dir/pair-discovery-secret"
  local metadata_tmp
  local secret_tmp
  local pair_id

  (( $# == 1 )) || {
    print -u2 "Usage: pair_discovery_ensure_credentials <state-dir>"
    return 2
  }
  pair_discovery_state_directory_is_secure "$state_dir" || return 1

  if [[ -e "$metadata" || -L "$metadata" ||
    -e "$secret" || -L "$secret" ]]; then
    if [[ ! -e "$metadata" || -L "$metadata" ||
      ! -e "$secret" || -L "$secret" ]]; then
      print -u2 "Pair discovery credentials are incomplete; refusing to rotate them."
      return 1
    fi
    pair_discovery_validate_credentials "$state_dir"
    return
  fi

  metadata_tmp="$(mktemp "$state_dir/.pair-discovery.XXXXXX")" || return 1
  secret_tmp="$(mktemp "$state_dir/.pair-discovery-secret.XXXXXX")" || {
    rm -f "$metadata_tmp"
    return 1
  }
  pair_id="$(/usr/bin/openssl rand -hex 16)" || {
    rm -f "$metadata_tmp" "$secret_tmp"
    return 1
  }
  if ! /usr/bin/jq -n --arg pairId "$pair_id" \
    '{schemaVersion: 1, pairId: $pairId}' > "$metadata_tmp" ||
    ! /usr/bin/openssl rand 32 > "$secret_tmp" ||
    ! chmod 600 "$metadata_tmp" "$secret_tmp"; then
    rm -f "$metadata_tmp" "$secret_tmp"
    return 1
  fi

  if ! mv "$secret_tmp" "$secret"; then
    rm -f "$metadata_tmp" "$secret_tmp"
    return 1
  fi
  if ! mv "$metadata_tmp" "$metadata"; then
    rm -f "$metadata_tmp" "$secret"
    return 1
  fi
  pair_discovery_validate_credentials "$state_dir"
}

pair_discovery_pin_remote_key() {
  local ssh_target="$1"
  local known_hosts="$2"
  local ssh_bin="${SNAPCAST_SSH_BIN:-/usr/bin/ssh}"
  local remote_keys
  local normalized
  local parent_dir="${known_hosts:h}"
  local temporary

  (( $# == 2 )) || {
    print -u2 "Usage: pair_discovery_pin_remote_key <ssh-target> <known-hosts>"
    return 2
  }
  [[ -d "$parent_dir" && ! -L "$parent_dir" ]] || {
    print -u2 "Known-hosts directory is unavailable."
    return 1
  }
  [[ ! -L "$known_hosts" ]] || {
    print -u2 "Known-hosts file must not be a symbolic link."
    return 1
  }

  if ! remote_keys="$("$ssh_bin" "$ssh_target" \
    'ssh-keyscan -t ed25519,ecdsa,rsa 127.0.0.1' 2>/dev/null)"; then
    print -u2 "Could not read the remote SSH host keys."
    return 1
  fi
  [[ -n "$remote_keys" ]] || {
    print -u2 "Remote SSH host-key output was empty."
    return 1
  }

  if ! normalized="$(print -r -- "$remote_keys" | awk '
    /^#/ { next }
    NF == 0 { bad = 1; next }
    NF != 3 { bad = 1; next }
    $1 != "127.0.0.1" { bad = 1; next }
    $2 !~ /^[A-Za-z0-9@._-]+$/ { bad = 1; next }
    $3 !~ /^[A-Za-z0-9+\/=]+$/ { bad = 1; next }
    { print "pair-remote", $2, $3 }
    END { if (bad) exit 1 }
  ')"; then
    print -u2 "Remote SSH host-key output was malformed."
    return 1
  fi
  [[ -n "$normalized" ]] || {
    print -u2 "Remote SSH host-key output was empty."
    return 1
  }

  temporary="$(mktemp "$parent_dir/.ssh-known-hosts.XXXXXX")" || return 1
  if ! print -r -- "$normalized" > "$temporary" ||
    ! chmod 600 "$temporary" ||
    ! mv "$temporary" "$known_hosts"; then
    rm -f "$temporary"
    return 1
  fi
}

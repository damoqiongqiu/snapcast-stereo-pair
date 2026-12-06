#!/bin/zsh
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

clang++ -std=c++17 -Wall -Wextra -Werror \
  -I"$repo_root/client" \
  "$repo_root/client/connection_reporter.cpp" \
  "$repo_root/integration/test/connection_reporter_harness.cpp" \
  -o "$tmp_dir/connection-reporter-harness"

"$tmp_dir/connection-reporter-harness"

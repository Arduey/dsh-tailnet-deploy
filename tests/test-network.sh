#!/usr/bin/env bash
# Network reachability probe for download sources.
# Informational for Docker Hub, failing only if GitHub itself is unreachable.
# Set SKIP_NETWORK=1 in offline CI environments.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$SCRIPT_DIR/lib.sh"

skip_all_unless curl

if [[ "${SKIP_NETWORK:-0}" == "1" ]]; then
  printf 'SKIP: SKIP_NETWORK=1\n'
  exit 0
fi

probe() {
  local name="$1" url="$2" code
  code="$(curl -4 -sS -o /dev/null -w '%{http_code}' --connect-timeout 8 --max-time 15 "$url" 2>/dev/null || echo 000)"
  printf '  %-22s %s %s\n' "$name" "$code" "$url"
  printf '%s' "$code"
}

t_begin "network reachability (IPv4)"
gh="$(probe github https://github.com | tail -n1)"
ghcr="$(probe ghcr https://ghcr.io/v2/ | tail -n1)"
hub="$(probe dockerhub https://registry-1.docker.io/v2/ | tail -n1)"

if [[ "$gh" =~ ^(2|3) ]]; then
  t_ok "github.com reachable"
else
  t_fail "github.com unreachable (HTTP $gh)"
fi
if [[ "$ghcr" != "000" ]]; then
  t_ok "ghcr.io reachable (HTTP $ghcr)"
else
  t_skip "ghcr.io unreachable from this runner"
fi
if [[ "$hub" != "000" ]]; then
  t_ok "registry-1.docker.io reachable (HTTP $hub)"
else
  t_skip "registry-1.docker.io unreachable (expected on the reference host; GHCR is used)"
fi

t_end

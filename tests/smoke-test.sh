#!/usr/bin/env bash
# Live smoke test for an installed DSH Easy Deploy instance.
# Runs only when an installation exists at $DSH_BASE_DIR (default
# /opt/dsh-tailnet-deploy); otherwise it skips cleanly.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$SCRIPT_DIR/lib.sh"

BASE="${DSH_BASE_DIR:-/opt/dsh-tailnet-deploy}"
if [[ ! -f "$BASE/config/compose.env" ]]; then
  printf 'SKIP: no installation at %s\n' "$BASE"
  exit 0
fi

skip_all_unless docker
skip_all_unless jq

export DSH_BASE_DIR="$BASE"

t_begin "dshctl verify"
if bash "$PROJECT_DIR/dshctl" verify >/dev/null 2>&1; then
  t_ok "dshctl verify passes"
else
  t_fail "dshctl verify failed"
fi

t_begin "dshctl status"
out="$(bash "$PROJECT_DIR/dshctl" status 2>&1 || true)"
assert_contains "$out" "Public URL" "status prints public URL"
assert_contains "$out" "https://" "status includes https URL"

t_begin "dshctl url"
url="$(bash "$PROJECT_DIR/dshctl" url 2>/dev/null | head -n1)"
assert_contains "$url" "https://" "url command prints https URL"

t_end

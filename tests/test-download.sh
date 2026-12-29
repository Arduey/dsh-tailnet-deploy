#!/usr/bin/env bash
# Tests for scripts/download.sh: manual source extraction, pinned commit
# markers, upstream invariant validation, and drift refusal.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$SCRIPT_DIR/lib.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

t_begin "valid manual source archive is accepted"
make_upstream_tarball "$WORK/valid.tar.gz" valid
export DSH_BASE_DIR="$WORK/base-ok"
if bash "$PROJECT_DIR/scripts/download.sh" source --source-tarball "$WORK/valid.tar.gz" >"$WORK/dl.log" 2>&1; then
  t_ok "download.sh source exits 0"
else
  t_fail "download.sh source failed: $(cat "$WORK/dl.log")"
fi
assert_eq "$(cat "$DSH_BASE_DIR/upstream/compose.yaml" 2>/dev/null | head -n1)" "# Snapshot of upstream runzhliu/deepseek-harness-docker compose.yaml" "compose.yaml copied to upstream dir"
assert_eq "$(tr -d '[:space:]' < "$DSH_BASE_DIR/config/source-commit.txt")" "f805de1c63f9f605726b66bb142f5e2a35a6f014" "source-commit.txt records pinned commit"
assert_eq "$(tr -d '[:space:]' < "$DSH_BASE_DIR/config/source-method.txt")" "manual" "source-method.txt records manual"
assert_not_contains "$(cat "$WORK/dl.log")" "git fetch" "explicit --source-tarball skips git attempt"

t_begin "broken upstream source is rejected"
make_upstream_tarball "$WORK/broken.tar.gz" broken
export DSH_BASE_DIR="$WORK/base-broken"
if bash "$PROJECT_DIR/scripts/download.sh" source --source-tarball "$WORK/broken.tar.gz" >"$WORK/broken.log" 2>&1; then
  t_fail "broken source should have been rejected"
else
  t_ok "download.sh rejects upstream compose that breaks safety invariants"
fi
if [[ ! -f "$DSH_BASE_DIR/upstream/compose.yaml" ]]; then
  t_ok "rejected source is not installed into upstream dir"
else
  t_fail "broken compose.yaml leaked into upstream dir"
fi

t_begin "drift override is explicit"
export DSH_BASE_DIR="$WORK/base-drift" DSH_ALLOW_SOURCE_DRIFT=1
if bash "$PROJECT_DIR/scripts/download.sh" source --source-tarball "$WORK/broken.tar.gz" >"$WORK/drift.log" 2>&1; then
  t_ok "DSH_ALLOW_SOURCE_DRIFT=1 allows the override"
else
  t_fail "drift override did not work: $(cat "$WORK/drift.log")"
fi
unset DSH_ALLOW_SOURCE_DRIFT

t_begin "validate subcommand"
assert_success "validate accepts repo template compose.yaml" bash "$PROJECT_DIR/scripts/download.sh" validate "$PROJECT_DIR/templates/compose"
mkdir -p "$WORK/empty-src"
assert_failure "validate rejects directory without compose.yaml" bash "$PROJECT_DIR/scripts/download.sh" validate "$WORK/empty-src"

t_begin "extract rejects non-tar input"
printf 'not a tar' > "$WORK/junk.tar.gz"
export DSH_BASE_DIR="$WORK/base-junk"
if DSH_SOURCE_TARBALL="$WORK/junk.tar.gz" DSH_ALLOW_SOURCE_DRIFT=1 \
   timeout 30 bash "$PROJECT_DIR/scripts/download.sh" source --source-tarball "$WORK/junk.tar.gz" >"$WORK/junk.log" 2>&1; then
  t_fail "junk archive should not succeed (unless git/codeload network fallbacks succeeded)"
else
  t_ok "junk archive does not produce a source tree"
fi

t_end

#!/usr/bin/env bash
# shellcheck shell=bash
# Minimal test harness for dsh-tailnet-deploy (sourced by tests/test-*.sh).

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$TESTS_DIR/.." && pwd)"

PASS=0
FAIL=0
SKIP=0

t_begin() { printf '\n--- %s ---\n' "$*"; }
t_ok()   { PASS=$((PASS + 1)); printf '  ok   %s\n' "$*"; }
t_fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$*" >&2; }
t_skip() { SKIP=$((SKIP + 1)); printf '  skip %s\n' "$*"; }

assert_eq() {
  local got="$1" want="$2" msg="${3:-values equal}"
  if [[ "$got" == "$want" ]]; then t_ok "$msg"; else t_fail "$msg (got '$got', want '$want')"; fi
}

assert_ne() {
  local got="$1" unwanted="$2" msg="${3:-values differ}"
  if [[ "$got" != "$unwanted" ]]; then t_ok "$msg"; else t_fail "$msg (both '$got')"; fi
}

assert_contains() {
  local hay="$1" needle="$2" msg="${3:-contains expected text}"
  if [[ "$hay" == *"$needle"* ]]; then t_ok "$msg"; else t_fail "$msg (missing '$needle')"; fi
}

assert_not_contains() {
  local hay="$1" needle="$2" msg="${3:-does not contain forbidden text}"
  if [[ "$hay" != *"$needle"* ]]; then t_ok "$msg"; else t_fail "$msg (unexpectedly found '$needle')"; fi
}

assert_success() {
  local msg="$1"; shift
  if "$@" >/dev/null 2>&1; then t_ok "$msg"; else t_fail "$msg (command failed: $*)"; fi
}

assert_failure() {
  local msg="$1"; shift
  if "$@" >/dev/null 2>&1; then t_fail "$msg (expected failure: $*)"; else t_ok "$msg"; fi
}

skip_all_unless() {
  local tool="$1" name="${2:-$1}"
  if ! command -v "$tool" >/dev/null 2>&1; then
    printf 'SKIP: %s is not installed (%s)\n' "$name" "$tool"
    exit 0
  fi
}

t_end() {
  printf '\n%d passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIP"
  [[ "$FAIL" -eq 0 ]]
}

# Build a synthetic upstream source tarball with a configurable compose.yaml.
# Usage: make_upstream_tarball <out.tar.gz> <valid|broken>
make_upstream_tarball() {
  local out="$1" mode="${2:-valid}" work top
  work="$(mktemp -d)"
  top="$work/upstream-fake"
  mkdir -p "$top"
  if [[ "$mode" == "valid" ]]; then
    cp "$PROJECT_DIR/templates/compose/compose.yaml" "$top/compose.yaml"
  else
    printf 'services:\n  deepseek-harness:\n    image: example:latest\n    ports:\n      - "3080:3080"\n' > "$top/compose.yaml"
  fi
  printf 'fixture README\n' > "$top/README.md"
  tar -C "$work" -czf "$out" "upstream-fake"
  rm -rf "$work"
}

# Build a synthetic backup/migration bundle directory (jq required).
# Usage: make_synthetic_bundle <dest-dir> [migration|backup]
make_synthetic_bundle() {
  local dest="$1" kind="${2:-migration}"
  mkdir -p "$dest/volumes"
  cp "$PROJECT_DIR/templates/compose/compose.yaml" "$dest/compose.yaml"
  cp "$PROJECT_DIR/templates/compose/compose.vpn.yaml" "$dest/compose.vpn.yaml"
  cp "$PROJECT_DIR/config/Caddyfile" "$dest/Caddyfile"
  printf "DSH_PUBLIC_HOST='old.tailnet.ts.net'\nDSH_PROJECT_NAME='dsh'\n" > "$dest/compose.env"
  printf "DSH_STATE='installed'\n" > "$dest/state.env"
  printf 'dummy home data\n' > "$dest/.ws.txt"
  tar -C "$dest" -czf "$dest/volumes/vol_dsh-home.tar.gz" .ws.txt
  rm -f "$dest/.ws.txt"
  jq -n --arg kind "$kind" '{
    schema: 1,
    kind: $kind,
    arch: "x86_64",
    project_name: "dsh",
    source_commit: "f805de1c63f9f605726b66bb142f5e2a35a6f014",
    dsh_version: "0.4.0-rc.1",
    image_version: "0.4.0-rc.1-r2",
    data_mode: "volume",
    local_workspace: null,
    images_included: false,
    volumes: [{key: "dsh-home", actual_name: "dsh_dsh-home", file: "vol_dsh-home.tar.gz"}]
  }' > "$dest/manifest.json"
}

# Write checksums for a bundle dir (jq NOT needed).
write_bundle_checksums() {
  bash "$PROJECT_DIR/scripts/backup.sh" write-checksums "$1" >/dev/null
}

# Package a prepared bundle dir into <out.tar.gz> with a top-level dir name and
# write <out.tar.gz>.sha256.
# Usage: package_fixture_bundle <bundle-dir> <top-name> <out.tar.gz>
package_fixture_bundle() {
  local bundle="$1" top_name="$2" out="$3" work
  work="$(mktemp -d)"
  mkdir -p "$work/$top_name"
  cp -a "$bundle/." "$work/$top_name/"
  mkdir -p "$(dirname "$out")"
  tar -C "$work" -czf "$out" "$top_name"
  rm -rf "$work"
  ( cd "$(dirname "$out")" && sha256sum "$(basename "$out")" > "$(basename "$out").sha256" )
}

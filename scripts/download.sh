#!/usr/bin/env bash
# Fetch the pinned upstream source (runzhliu/deepseek-harness-docker) into
# $DSH_SOURCE_DIR using an ordered fallback chain:
#   1. git fetch of the exact commit
#   2. GitHub Codeload TAR
#   3. GitHub API TAR
#   4. manually supplied tarball (--source-tarball PATH or interactive prompt)
# Never disables TLS verification. Never clones a moving branch: every method
# targets the same pinned commit.
#
# Usage: scripts/download.sh source [--source-tarball PATH]
#        scripts/download.sh validate
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

load_defaults
init_paths

SOURCE_TARBALL="${DSH_SOURCE_TARBALL:-}"

validate_upstream_source() {
  local dir="$1" drift=0
  if [[ ! -f "$dir/compose.yaml" ]]; then
    err "upstream source at $dir has no compose.yaml"
    return 1
  fi
  grep -q 'dsh-home:/home/node/.dsh' "$dir/compose.yaml" || { err "compose.yaml: missing dsh-home mount"; drift=1; }
  # shellcheck disable=SC2016 # literal compose template text
  grep -q '127.0.0.1:${DSH_PORT:-3080}:3080' "$dir/compose.yaml" || { err "compose.yaml: web port is not loopback-bound"; drift=1; }
  # shellcheck disable=SC2016
  grep -q '127.0.0.1:${DSH_DESKTOP_PORT:-6080}:6080' "$dir/compose.yaml" || { err "compose.yaml: noVNC port is not loopback-bound"; drift=1; }
  grep -q 'read_only: true' "$dir/compose.yaml" || { err "compose.yaml: missing read_only rootfs hardening"; drift=1; }
  if [[ "$drift" -eq 0 ]]; then
    return 0
  fi
  if [[ "${DSH_ALLOW_SOURCE_DRIFT:-0}" == "1" ]]; then
    warn "upstream source failed invariant checks, continuing because DSH_ALLOW_SOURCE_DRIFT=1"
    return 0
  fi
  err "upstream source failed invariant checks for commit ${DSH_SOURCE_COMMIT}; refusing to deploy unreviewed configuration"
  return 1
}

extract_tarball() {
  local archive="$1" dest="$2" top
  tar -tzf "$archive" >/dev/null 2>&1 || { err "not a valid gzip tar archive: $archive"; return 1; }
  mkdir -p "$dest"
  top="$(tar -tzf "$archive" | head -n1 | cut -d/ -f1)"
  if [[ -n "$top" && "$top" != "." && "$top" != ".." ]]; then
    tar -xzf "$archive" -C "$dest" --strip-components=1 --no-same-owner
  else
    tar -xzf "$archive" -C "$dest" --no-same-owner
  fi
}

fetch_source_git() {
  local dest="$1" tmp
  have_cmd git || { err "git not installed"; return 1; }
  tmp="$(mktemp -d)"
  if (
    export GIT_TERMINAL_PROMPT=0
    git -C "$tmp" init -q
    git -C "$tmp" remote add origin "https://github.com/${DSH_SOURCE_REPO}.git"
    # HTTP/1.1 avoids GnuTLS recv errors seen with some HTTP/2 endpoints.
    git -C "$tmp" -c http.version=HTTP/1.1 fetch --depth 1 origin "$DSH_SOURCE_COMMIT" >&2
    git -C "$tmp" -c advice.detachedHead=false checkout -q FETCH_HEAD
    test "$(git -C "$tmp" rev-parse HEAD)" = "$DSH_SOURCE_COMMIT"
  ); then
    mkdir -p "$dest"
    (cd "$tmp" && tar --exclude=.git -cf - .) | tar -C "$dest" -xf -
    rm -rf "$tmp"
    return 0
  fi
  rm -rf "$tmp"
  return 1
}

fetch_source_url() {
  local url="$1" dest="$2" tmpdir archive
  tmpdir="$(mktemp -d)"
  archive="$tmpdir/source.tar.gz"
  if curl -4 -fsSL --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 600 \
      -o "$archive" "$url"; then
    if extract_tarball "$archive" "$dest"; then
      rm -rf "$tmpdir"
      return 0
    fi
  fi
  rm -rf "$tmpdir"
  return 1
}

fetch_source_codeload() {
  fetch_source_url "https://codeload.github.com/${DSH_SOURCE_REPO}/tar.gz/${DSH_SOURCE_COMMIT}" "$1"
}

fetch_source_api() {
  fetch_source_url "https://api.github.com/repos/${DSH_SOURCE_REPO}/tarball/${DSH_SOURCE_COMMIT}" "$1"
}

fetch_source_manual() {
  local dest="$1" path="$SOURCE_TARBALL"
  if [[ -z "$path" ]]; then
    if have_tty; then
      path="$(prompt_value 'Path to manually downloaded upstream source .tar.gz (empty to skip)')"
    fi
  fi
  [[ -n "$path" ]] || return 1
  [[ -f "$path" ]] || { err "manual source archive not found: $path"; return 1; }
  log "extracting manual source archive: $path"
  extract_tarball "$path" "$dest"
}

fetch_source() {
  local tmp method=""
  mkdir -p "$DSH_SOURCE_DIR" "$DSH_CONFIG_DIR" "$DSH_LOG_DIR"
  tmp="$(mktemp -d)"

  if [[ -n "$SOURCE_TARBALL" ]]; then
    log "using explicitly provided source archive: $SOURCE_TARBALL"
    if ! fetch_source_manual "$tmp"; then
      rm -rf "$tmp"
      err "the explicitly provided source archive is invalid; not falling back to network downloads"
      return 1
    fi
    method="manual"
  fi

  if [[ -z "$method" ]]; then
    log "[1/3] trying git fetch of ${DSH_SOURCE_COMMIT}"
    if fetch_source_git "$tmp"; then method="git"; fi
  fi
  if [[ -z "$method" ]]; then
    log "[2/3] trying GitHub Codeload TAR"
    if fetch_source_codeload "$tmp"; then method="codeload"; fi
  fi
  if [[ -z "$method" ]]; then
    log "[3/3] trying GitHub API TAR"
    if fetch_source_api "$tmp"; then method="api"; fi
  fi
  if [[ -z "$method" ]]; then
    log "falling back to manually provided source archive"
    if fetch_source_manual "$tmp"; then method="manual"; fi
  fi

  if [[ -z "$method" ]]; then
    rm -rf "$tmp"
    err "all source download methods failed. Download commit ${DSH_SOURCE_COMMIT} from https://github.com/${DSH_SOURCE_REPO} on another machine and pass --source-tarball /path/to/source.tar.gz"
    return 1
  fi

  validate_upstream_source "$tmp" || { rm -rf "$tmp"; return 1; }

  rm -rf "$DSH_SOURCE_DIR"
  mkdir -p "$DSH_SOURCE_DIR"
  cp -a "$tmp/." "$DSH_SOURCE_DIR/"
  rm -rf "$tmp"

  printf '%s\n' "$DSH_SOURCE_COMMIT" > "$DSH_CONFIG_DIR/source-commit.txt"
  printf '%s\n' "$method" > "$DSH_CONFIG_DIR/source-method.txt"
  chmod 644 "$DSH_CONFIG_DIR/source-commit.txt" "$DSH_CONFIG_DIR/source-method.txt"
  ok "upstream source ready: ${DSH_SOURCE_REPO}@${DSH_SOURCE_COMMIT} (method: ${method})"
}

usage() {
  cat <<'EOF'
Usage:
  scripts/download.sh source [--source-tarball PATH]
  scripts/download.sh validate [DIR]

Environment:
  DSH_SOURCE_TARBALL       same as --source-tarball
  DSH_ALLOW_SOURCE_DRIFT=1 override upstream invariant checks (not recommended)
EOF
}

main() {
  local cmd="${1:-}"; shift || true
  case "$cmd" in
    source)
      while [[ $# -gt 0 ]]; do
        case "$1" in
          --source-tarball) SOURCE_TARBALL="${2:?missing value}"; shift 2 ;;
          --source-tarball=*) SOURCE_TARBALL="${1#*=}"; shift ;;
          *) die "unknown argument: $1" ;;
        esac
      done
      fetch_source
      ;;
    validate)
      validate_upstream_source "${1:-$DSH_SOURCE_DIR}"
      ;;
    -h|--help|help|"") usage ;;
    *) usage >&2; exit 2 ;;
  esac
}

main "$@"

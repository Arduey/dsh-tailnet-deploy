#!/usr/bin/env bash
# Integrity verification for migration/backup packages and the live instance.
#
# Usage:
#   scripts/verify-migration.sh verify-package <package.tar.gz> [--encrypted]
#   scripts/verify-migration.sh verify-current
#
# verify-package does not modify anything: it verifies outer .sha256 (when
# present), safe paths, inner checksums.sha256, manifest fields, and that
# every referenced volume archive exists. Encrypted packages are checked for
# their outer checksum only (decryption requires src/restore.sh).
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

load_defaults
init_paths

verify_package() {
  local pkg="$1" tmpdir root kind arch source_commit missing=0
  [[ -f "$pkg" ]] || die "package not found: $pkg"

  if [[ "$pkg" == *.enc ]]; then
    if [[ -f "${pkg}.sha256" ]]; then
      local expected actual
      expected="$(awk 'NF>=1 {print $1; exit}' "${pkg}.sha256")"
      actual="$(sha256sum "$pkg" | awk '{print $1}')"
      [[ "$expected" == "$actual" ]] || die "encrypted package SHA256 mismatch"
      ok "encrypted package outer SHA256 verified: $(basename "$pkg")"
    else
      warn "encrypted package has no .sha256 sidecar"
    fi
    log "encrypted package: inner checksums require restore (with passphrase)"
    return 0
  fi

  if [[ -f "${pkg}.sha256" ]]; then
    local expected actual
    expected="$(awk 'NF>=1 {print $1; exit}' "${pkg}.sha256")"
    actual="$(sha256sum "$pkg" | awk '{print $1}')"
    [[ "$expected" == "$actual" ]] || die "outer SHA256 mismatch for $pkg"
    ok "outer SHA256 verified"
  else
    warn "no .sha256 sidecar next to package"
  fi

  local listing
  listing="$(tar -tzf "$pkg" 2>/dev/null)" || die "package is not a valid gzip tar archive"
  if grep -Eq '(^|/)\.\.(/|$)|^/' <<<"$listing"; then
    die "package contains unsafe paths"
  fi

  tmpdir="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmpdir'" RETURN
  tar -xzf "$pkg" -C "$tmpdir" --no-same-owner

  root=""
  local candidate
  for candidate in "$tmpdir/migration" "$tmpdir/backup" "$tmpdir"; do
    if [[ -f "$candidate/manifest.json" ]]; then root="$candidate"; break; fi
  done
  [[ -n "$root" ]] || die "manifest.json not found in package"

  ( cd "$root" && sha256sum -c checksums.sha256 >/dev/null 2>&1 ) || die "inner checksums.sha256 verification failed"
  ok "inner checksums verified"

  kind="$(jq -r '.kind // empty' "$root/manifest.json")"
  arch="$(jq -r '.arch // empty' "$root/manifest.json")"
  source_commit="$(jq -r '.source_commit // empty' "$root/manifest.json")"
  [[ -n "$kind" ]] || die "manifest missing kind"
  [[ "$arch" == "x86_64" || "$arch" == "amd64" ]] || die "package arch '$arch' is not amd64"
  [[ -f "$root/compose.yaml" ]] || { err "missing compose.yaml"; missing=1; }
  [[ -f "$root/compose.env" ]] || { err "missing compose.env"; missing=1; }
  [[ -f "$root/Caddyfile" ]] || { err "missing Caddyfile"; missing=1; }

  # Strip any CR that Windows jq builds may emit in text output.
  while IFS= read -r file; do
    file="${file%$'\r'}"
    [[ -n "$file" ]] || continue
    [[ -f "$root/volumes/$file" ]] || { err "missing volume archive: volumes/$file"; missing=1; }
  done < <(jq -r '.volumes[]?.file' "$root/manifest.json")

  local lw
  lw="$(jq -r '.local_workspace.file // empty' "$root/manifest.json")"
  if [[ -n "$lw" ]]; then
    [[ -f "$root/volumes/$lw" ]] || { err "missing local workspace archive: volumes/$lw"; missing=1; }
  fi
  if [[ "$(jq -r '.images_included // false' "$root/manifest.json")" == "true" ]]; then
    [[ -f "$root/images.tar" ]] || { err "manifest says images_included but images.tar is missing"; missing=1; }
    [[ -f "$root/image-digests.txt" ]] || { err "missing image-digests.txt"; missing=1; }
  fi

  [[ "$missing" -eq 0 ]] || die "package verification failed"
  ok "package verified: kind=${kind}, arch=${arch}, source_commit=${source_commit:-unknown}"
  jq -r '"  volumes: " + ((.volumes // []) | map(.key) | join(", "))' "$root/manifest.json"
  jq -r '"  images_included: " + ((.images_included // false) | tostring)' "$root/manifest.json"
}

verify_current() {
  local rc=0
  [[ -f "$DSH_COMPOSE_ENV" ]] || die "not installed: missing $DSH_COMPOSE_ENV"
  load_deploy_env

  if [[ -f "$DSH_CONFIG_DIR/source-commit.txt" ]]; then
    local recorded
    recorded="$(tr -d '[:space:]' < "$DSH_CONFIG_DIR/source-commit.txt")"
    if [[ "$recorded" == "$DSH_SOURCE_COMMIT" ]]; then
      ok "source commit matches pin: $recorded"
    else
      warn "source commit recorded ($recorded) differs from defaults pin ($DSH_SOURCE_COMMIT)"
    fi
  else
    warn "source-commit.txt missing"
  fi

  if dsh_compose config -q >/dev/null 2>&1; then
    ok "merged compose configuration is valid"
  else
    err "merged compose configuration is invalid"
    rc=1
  fi

  # Manifest resources that still exist.
  local name
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    docker inspect "$name" >/dev/null 2>&1 || { err "manifest container missing: $name"; rc=1; }
  done < <(manifest_list_resources containers)
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    docker volume inspect "$name" >/dev/null 2>&1 || { err "manifest volume missing: $name"; rc=1; }
  done < <(manifest_list_resources volumes)

  bash "$SCRIPT_DIR/healthcheck.sh" verify || rc=1
  return "$rc"
}

usage() {
  cat <<'EOF'
Usage:
  scripts/verify-migration.sh verify-package <package.tar.gz|package.tar.gz.enc>
  scripts/verify-migration.sh verify-current
EOF
}

main() {
  case "${1:-}" in
    verify-package)
      [[ -n "${2:-}" ]] || die "usage: verify-migration.sh verify-package <package>"
      verify_package "$2"
      ;;
    verify-current) verify_current ;;
    -h|--help|help|"") usage ;;
    *) usage >&2; exit 2 ;;
  esac
}

main "$@"

#!/usr/bin/env bash
# Restore a DSH backup or migration package onto this server.
#
# Usage:
#   scripts/restore.sh restore --package /path/dsh-migration-YYYYMMDD.tar.gz
#
# Restore order (transactional, mirrors install.sh):
#   1. verify outer SHA256 (if sidecar present) and decrypt if .enc
#   2. extract safely, verify inner checksums.sha256
#   3. verify architecture + preflight (Debian 13, docker, compose, tailscale)
#   4. detect this server's Tailscale MagicDNS name (new device identity)
#   5. load images.tar (verify digest when RepoDigests are present), or pull
#   6. create project-prefixed volumes with managed labels and extract data
#   7. restore compose/env/Caddyfile/state, rewrite machine-specific values
#   8. deploy, run health & security checks
#   9. commit manifest and install dshctl
#
# Tailscale device keys are never in the package; this server has its own.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

load_defaults
init_paths

PACKAGE=""
ROLLBACK_ARMED=0
TMP_DIR=""

on_exit() {
  local rc=$?
  trap - EXIT INT TERM
  if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
    rm -rf "$TMP_DIR"
  fi
  if [[ "$rc" -ne 0 && "$ROLLBACK_ARMED" == "1" ]]; then
    err "restore failed (exit $rc); rolling back resources created by this restore"
    if ! bash "$SCRIPT_DIR/cleanup.sh" rollback-install; then
      err "automatic rollback reported errors; inspect logs in $DSH_LOG_DIR"
    fi
  fi
  exit "$rc"
}

verify_outer_checksum() {
  local pkg="$1" sidecar="${1}.sha256" expected actual
  if [[ -f "$sidecar" ]]; then
    expected="$(awk 'NF>=1 {print $1; exit}' "$sidecar")"
    actual="$(sha256sum "$pkg" | awk '{print $1}')"
    if [[ "$expected" != "$actual" ]]; then
      die "outer SHA256 mismatch for $pkg (expected $expected, got $actual)"
    fi
    ok "outer SHA256 verified: $(basename "$pkg")"
    return 0
  fi
  warn "no sidecar ${pkg}.sha256 found; outer integrity is not independently verified"
  if [[ "${DSH_ASSUME_YES:-0}" != "1" ]] && have_tty; then
    confirm "Continue restore without an outer checksum?" n || die "restore cancelled"
  fi
}

decrypt_if_needed() {
  local pkg="$1" out pass
  if [[ "$pkg" != *.enc ]]; then
    printf '%s' "$pkg"
    return 0
  fi
  need_cmd openssl
  pass="${DSH_RESTORE_PASSPHRASE:-}"
  if [[ -z "$pass" ]]; then
    if ! have_tty; then
      die "package is encrypted but DSH_RESTORE_PASSPHRASE is not set and no terminal is available"
    fi
    pass="$(tty_prompt_secret 'Decryption passphrase: ')"
  fi
  out="$TMP_DIR/package.tar.gz"
  if ! printf '%s\n' "$pass" | openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -pass stdin -in "$pkg" -out "$out" 2>/dev/null; then
    rm -f "$out"
    die "decryption failed (wrong passphrase or damaged package)"
  fi
  printf '%s' "$out"
}

extract_safely() {
  local archive="$1" dest="$2" listing
  listing="$(tar -tzf "$archive" 2>/dev/null)" || die "package is not a valid gzip tar archive"
  if grep -Eq '(^|/)\.\.(/|$)|^/' <<<"$listing"; then
    die "package contains unsafe paths (absolute or ..); refusing to extract"
  fi
  mkdir -p "$dest"
  tar -xzf "$archive" -C "$dest" --no-same-owner
}

locate_bundle_root() {
  local dir="$1" candidate
  for candidate in "$dir/migration" "$dir/backup" "$dir"; do
    if [[ -f "$candidate/manifest.json" ]]; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

verify_inner_checksums() {
  local root="$1"
  [[ -f "$root/checksums.sha256" ]] || die "package has no checksums.sha256"
  if ! ( cd "$root" && sha256sum -c checksums.sha256 >/dev/null 2>&1 ); then
    err "inner checksum verification failed; the package is damaged or was modified"
    ( cd "$root" && sha256sum -c checksums.sha256 2>&1 | grep -v ': OK$' | head -20 >&2 ) || true
    return 1
  fi
  ok "inner checksums verified"
}

verify_image_digests_after_load() {
  local digests_file="$1" line ref want repo tag current
  [[ -f "$digests_file" ]] || return 0
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    ref="${line%@*}"
    want="${line##*@}"
    if [[ "$want" == "unknown" || -z "$want" ]]; then
      continue
    fi
    if ! docker image inspect "$ref" >/dev/null 2>&1; then
      err "image from package is missing after docker load: $ref"
      return 1
    fi
    repo="${ref%:*}"
    tag="${ref##*:}"
    current="$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$repo:$tag" 2>/dev/null | awk -F@ 'NF==2 {print $2}' || true)"
    if [[ -z "$current" ]]; then
      warn "loaded image $ref has no RepoDigest (docker load does not always restore digests); integrity relies on the package checksum"
    elif ! grep -Fxq -- "$want" <<<"$current"; then
      err "image digest mismatch for $ref: loaded '${current//$'\n'/,}', expected $want"
      return 1
    else
      ok "image digest verified: $ref@$want"
    fi
  done < "$digests_file"
}

restore_package() {
  local pkg="$PACKAGE" outer_tar=""
  local root kind arch ts_host pub
  local d key old_name file new_name
  local dsh_ref caddy_ref arch_check

  [[ -f "$pkg" ]] || die "package not found: $pkg"

  # 1. Outer integrity + decrypt + safe extract + inner checksums.
  verify_outer_checksum "$pkg"
  TMP_DIR="$(mktemp -d)"
  # Clean the temporary extraction directory even if we fail before the
  # transactional on_exit trap is armed.
  trap 'rc=$?; [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]] && rm -rf "$TMP_DIR"; exit $rc' EXIT
  outer_tar="$(decrypt_if_needed "$pkg")"
  extract_safely "$outer_tar" "$TMP_DIR/extract"
  root="$(locate_bundle_root "$TMP_DIR/extract")" || die "no manifest.json found in package"
  verify_inner_checksums "$root"

  kind="$(jq -r '.kind // empty' "$root/manifest.json")"
  arch="$(jq -r '.arch // empty' "$root/manifest.json")"
  if [[ "$arch" != "x86_64" && "$arch" != "amd64" ]]; then
    die "package was created on architecture '${arch:-unknown}'; this release restores onto amd64 only"
  fi
  [[ "$kind" == "migration" || "$kind" == "backup" ]] || die "unsupported package kind: ${kind:-unknown}"
  if [[ "$kind" == "backup" ]]; then
    warn "this is a local backup, not a full migration package; images will be pulled from registries if missing"
  fi

  # 2. Preflight on the destination server.
  step "[restore 1/7] Preflight checks"
  bash "$SCRIPT_DIR/preflight.sh" tools || die "required tools check failed"
  bash "$SCRIPT_DIR/preflight.sh" os || die "OS check failed"
  bash "$SCRIPT_DIR/preflight.sh" arch || die "architecture check failed"
  bash "$SCRIPT_DIR/preflight.sh" docker || die "Docker check failed"
  bash "$SCRIPT_DIR/preflight.sh" compose || die "Docker Compose check failed"
  bash "$SCRIPT_DIR/preflight.sh" tailscale || die "Tailscale check failed (required for private HTTPS access)"

  if [[ -f "$DSH_COMPOSE_ENV" && "$(manifest_state 2>/dev/null || true)" == "installed" ]]; then
    die "an installation already exists at $DSH_BASE_DIR; remove it first (dshctl uninstall) or restore on a fresh server"
  fi
  if [[ -n "$(docker ps -aq --filter "label=com.docker.compose.project=${DSH_PROJECT_NAME}" 2>/dev/null)" ]]; then
    die "Docker Compose project '${DSH_PROJECT_NAME}' already has containers; refusing to restore over them"
  fi

  # 3. New Tailscale identity determines the new public hostname.
  step "[restore 2/7] Tailscale identity and restore plan"
  ts_host="$(tailscale status --json 2>/dev/null | jq -r '.Self.DNSName // empty' | sed 's/\.$//')"
  [[ -n "$ts_host" ]] || die "cannot determine this server's Tailscale MagicDNS name"
  pub="${DSH_RESTORE_PUBLIC_HOST:-$ts_host}"
  if [[ "$pub" != "$ts_host" ]]; then
    die "requested public host '${pub}' does not match this server's Tailscale MagicDNS name '${ts_host}'"
  fi
  log "package: kind=${kind}, arch=${arch}, source commit=$(jq -r '.source_commit // "unknown"' "$root/manifest.json")"
  log "this server will be reachable at https://${pub}/ (old server's Tailscale name is replaced)"

  # 4. Manifest, directories and copied configuration.
  manifest_init "restoring"
  ROLLBACK_ARMED=1
  trap on_exit EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  for d in "$DSH_CONFIG_DIR" "$DSH_SOURCE_DIR" "$DSH_BACKUP_DIR"; do
    if [[ ! -d "$d" ]]; then
      mkdir -p "$d"
      manifest_add_path "$d"
    fi
  done
  manifest_snapshot_pre_existing
  mkdir -p "$DSH_LOG_DIR"
  install_runtime_copy "$DSH_APP_DIR"

  cp -f "$root/compose.yaml" "$DSH_SOURCE_DIR/compose.yaml" || die "package is missing compose.yaml"
  cp -f "$root/Caddyfile" "$DSH_CADDYFILE" || die "package is missing Caddyfile"
  cp -f "$root/compose.env" "$DSH_COMPOSE_ENV" || die "package is missing compose.env"
  if [[ -f "$root/state.env" ]]; then
    cp -f "$root/state.env" "$DSH_STATE_ENV"
  else
    : > "$DSH_STATE_ENV"
  fi
  chmod 600 "$DSH_COMPOSE_ENV" "$DSH_STATE_ENV"

  file_env_set "$DSH_COMPOSE_ENV" DSH_PROJECT_NAME "$DSH_PROJECT_NAME"
  file_env_set "$DSH_COMPOSE_ENV" DSH_PUBLIC_HOST "$pub"
  file_env_set "$DSH_COMPOSE_ENV" DSH_CADDYFILE "$DSH_CADDYFILE"
  jq -r '.source_commit // empty' "$root/manifest.json" > "$DSH_CONFIG_DIR/source-commit.txt"
  file_env_set "$DSH_STATE_ENV" DSH_STATE "restoring"
  file_env_set "$DSH_STATE_ENV" DSH_INSTALLED_AT ""

  load_deploy_env

  # 5. Images: prefer the archive carried by a migration package.
  step "[restore 3/7] Images"
  if [[ -f "$root/images.tar" ]]; then
    log "loading images from package: images.tar"
    docker load -i "$root/images.tar" >/dev/null || die "docker load failed"
    verify_image_digests_after_load "$root/image-digests.txt" || die "image digest verification failed"
  fi
  dsh_ref="${DSH_IMAGE_REPOSITORY}:${DSH_IMAGE_VERSION}"
  caddy_ref="${DSH_CADDY_IMAGE}"
  if ! docker image inspect "$dsh_ref" >/dev/null 2>&1; then
    log "DSH image not in package; pulling $dsh_ref"
    docker pull "$dsh_ref" || die "failed to pull DSH image $dsh_ref"
  fi
  if ! docker image inspect "$caddy_ref" >/dev/null 2>&1; then
    log "Caddy image not in package; pulling $caddy_ref"
    docker pull "$caddy_ref" || die "failed to pull Caddy image $caddy_ref"
  fi
  for ref in "$dsh_ref" "$caddy_ref"; do
    arch_check="$(docker image inspect --format '{{.Architecture}}' "$ref" 2>/dev/null || true)"
    [[ "$arch_check" == "amd64" ]] || die "image $ref has architecture '${arch_check:-missing}', expected amd64"
  done
  ok "images available: $dsh_ref, $caddy_ref"

  # 6. Volumes (project-prefixed, labelled, restored with numeric ownership).
  step "[restore 4/7] Data volumes"
  while IFS=$'\t' read -r key old_name file; do
    key="${key%$'\r'}"; old_name="${old_name%$'\r'}"; file="${file%$'\r'}"
    [[ -n "$key" && -n "$file" ]] || continue
    [[ -f "$root/volumes/$file" ]] || die "package is missing volume archive volumes/$file"
    new_name="${DSH_PROJECT_NAME}_${key}"
    if docker volume inspect "$new_name" >/dev/null 2>&1; then
      if ! volume_has_managed_label "$new_name"; then
        die "volume $new_name already exists without the managed label; refusing to touch it"
      fi
      if ! volume_is_empty "$new_name"; then
        die "volume $new_name already exists and is not empty; refusing to overwrite restored data"
      fi
      log "reusing empty managed volume $new_name"
    else
      docker volume create \
        --label "${DSH_MANAGED_LABEL}=${DSH_MANAGED_VALUE}" \
        --label "com.docker.compose.project=${DSH_PROJECT_NAME}" \
        "$new_name" >/dev/null
      manifest_add_resource volumes "$new_name" "$new_name"
    fi
    log "restoring volume ${key} -> ${new_name} (from ${file}, original name ${old_name})"
    restore_volume_archive "$new_name" "$root/volumes/$file" || die "failed to restore volume archive $file"
  done < <(jq -r '.volumes[]? | [.key, .actual_name, .file] | @tsv' "$root/manifest.json")

  local lw_file wsdir
  lw_file="$(jq -r '.local_workspace.file // empty' "$root/manifest.json")"
  if [[ -n "$lw_file" ]]; then
    wsdir="${DSH_RESTORE_WORKSPACE_DIR:-$DSH_BASE_DIR/data/workspace}"
    [[ -f "$root/volumes/$lw_file" ]] || die "package is missing local workspace archive volumes/$lw_file"
    mkdir -p "$wsdir"
    if [[ -n "$(find "$wsdir" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
      die "restore target workspace directory is not empty: $wsdir (set DSH_RESTORE_WORKSPACE_DIR to an empty directory)"
    fi
    tar -C "$wsdir" --numeric-owner -xzf "$root/volumes/$lw_file" || die "failed to restore local workspace archive"
    chown 1000:1000 "$wsdir"
    file_env_set "$DSH_COMPOSE_ENV" DSH_DATA_MODE "local"
    file_env_set "$DSH_COMPOSE_ENV" DSH_DATA_DIR "$wsdir"
    file_env_set "$DSH_COMPOSE_ENV" DSH_WORKSPACE "$wsdir"
    ok "local workspace restored to $wsdir"
  else
    file_env_set "$DSH_COMPOSE_ENV" DSH_DATA_MODE "volume"
    file_env_set "$DSH_COMPOSE_ENV" DSH_DATA_DIR ""
    file_env_set "$DSH_COMPOSE_ENV" DSH_WORKSPACE "dsh-workspace"
  fi

  # Optional gateway password reset on the new server.
  if [[ -n "${DSH_RESTORE_GATEWAY_PASSWORD:-}" ]]; then
    local hash
    hash="$(bash "$SCRIPT_DIR/image-pull.sh" hash "$DSH_RESTORE_GATEWAY_PASSWORD")" || die "failed to hash new gateway password"
    file_env_set "$DSH_COMPOSE_ENV" DSH_GATEWAY_PASSWORD_HASH "$hash"
    log "gateway password reset for this server"
  fi

  # 7. Deploy and verify.
  step "[restore 5/7] Deploy"
  bash "$SCRIPT_DIR/deploy.sh" up || die "deployment after restore failed"

  step "[restore 6/7] Health and security verification"
  bash "$SCRIPT_DIR/healthcheck.sh" all || die "health check after restore failed"

  step "[restore 7/7] Commit restore"
  file_env_set "$DSH_STATE_ENV" DSH_STATE "installed"
  file_env_set "$DSH_STATE_ENV" DSH_INSTALLED_AT "$(now_iso)"
  file_env_set "$DSH_STATE_ENV" DSH_RESTORED_FROM "$(basename "$pkg")"
  manifest_set_state "installed"
  ROLLBACK_ARMED=0
  install_dshctl_symlink

  # Refresh env for the summary.
  load_deploy_env
  printf '\n'
  printf '%s================ DSH Easy Deploy restored ================%s\n' "$_C_GREEN" "$_C_RESET"
  printf '  %-16s %s\n' "URL:" "https://${DSH_PUBLIC_HOST}/"
  printf '  %-16s %s\n' "Gateway user:" "${DSH_GATEWAY_USERNAME}"
  printf '  %-16s %s\n' "Gateway pass:" "$([[ -n "${DSH_RESTORE_GATEWAY_PASSWORD:-}" ]] && printf 'reset to the password you supplied' || printf '(unchanged from the source server)')"
  printf '  %-16s %s\n' "Restored from:" "$(basename "$pkg")"
  # shellcheck disable=SC2016 # backticks are literal text in this hint
  printf '\n  Next: open the URL, sign in, then get the DSH token with `dshctl url --token`.\n\n'
}

usage() {
  cat <<'EOF'
Usage: scripts/restore.sh restore --package PATH

Environment:
  DSH_RESTORE_PASSPHRASE        passphrase for .enc packages
  DSH_RESTORE_PUBLIC_HOST       override expected Tailscale MagicDNS name (must match this server)
  DSH_RESTORE_GATEWAY_PASSWORD  reset the gateway Basic Auth password
  DSH_RESTORE_WORKSPACE_DIR     target directory for a restored local workspace
  DSH_ASSUME_YES=1              non-interactive
EOF
}

main() {
  local cmd="${1:-}"; shift || true
  case "$cmd" in
    restore)
      while [[ $# -gt 0 ]]; do
        case "$1" in
          --package) PACKAGE="${2:?--package requires a path}"; shift 2 ;;
          --package=*) PACKAGE="${1#*=}"; shift ;;
          -y|--yes) export DSH_ASSUME_YES=1; shift ;;
          *) die "unknown argument: $1" ;;
        esac
      done
      [[ -n "$PACKAGE" ]] || die "usage: restore.sh restore --package PATH"
      require_root
      restore_package
      ;;
    -h|--help|help|"") usage ;;
    *) usage >&2; exit 2 ;;
  esac
}

main "$@"

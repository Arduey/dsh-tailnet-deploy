#!/usr/bin/env bash
# Local backup and bundle builder for DSH Easy Deploy.
#
# Usage:
#   scripts/backup.sh create-backup [--output-dir DIR]
#   scripts/backup.sh build-bundle <dest-dir> [backup|migration]
#   scripts/backup.sh write-checksums <dir>
#
# A backup stops the DSH stack first so writers are quiesced, archives every
# named volume declared by the merged Compose config (resolved dynamically),
# archives the local workspace directory when local storage was chosen, then
# restarts the stack if it was running before.
#
# The Tailscale device state (/var/lib/tailscale) is never included.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

load_defaults
init_paths

OUTPUT_DIR=""
BACKUP_WAS_RUNNING=0

quiesce_begin() {
  local cid
  BACKUP_WAS_RUNNING=0
  cid="$(compose_container_id deepseek-harness || true)"
  if [[ -n "$cid" ]] && [[ "$(docker inspect -f '{{.State.Running}}' "$cid" 2>/dev/null || echo false)" == "true" ]]; then
    BACKUP_WAS_RUNNING=1
    log "stopping DSH stack to quiesce writers for a consistent snapshot"
    dsh_compose stop -t 60 >/dev/null || warn "docker compose stop returned non-zero"
  fi
}

quiesce_end() {
  if [[ "$BACKUP_WAS_RUNNING" == "1" ]]; then
    log "restarting DSH stack"
    if ! dsh_compose up -d --no-build >/dev/null; then
      warn "failed to restart the DSH stack automatically; run 'dshctl start'"
    fi
  fi
}

write_checksums() {
  local dest="$1"
  local old_pwd
  old_pwd="$(pwd)"
  cd "$dest"
  find . -type f ! -name 'checksums.sha256' -print0 \
    | LC_ALL=C sort -z \
    | xargs -0 -r sha256sum > checksums.sha256
  cd "$old_pwd"
  ok "checksums written: $dest/checksums.sha256"
}

build_manifest_json() {
  local dest="$1" kind="$2" manifest="$1/manifest.json"
  local digest caddy_digest docker_version
  digest="$(file_env_get "$DSH_STATE_ENV" DSH_IMAGE_DIGEST_RESOLVED || true)"
  if [[ -z "$digest" ]]; then
    digest="$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' \
      "$(helper_image)" 2>/dev/null | awk -F@ 'NF==2 {print $2; exit}' || true)"
  fi
  caddy_digest="$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' \
    "${DSH_CADDY_IMAGE:-}" 2>/dev/null | awk -F@ 'NF==2 {print $2; exit}' || true)"
  docker_version="$(docker version --format '{{.Server.Version}}' 2>/dev/null || echo unknown)"
  local lw_file="" lw_dir=""
  if [[ "${DSH_DATA_MODE:-volume}" == "local" && -n "${DSH_DATA_DIR:-}" && -d "$DSH_DATA_DIR" ]]; then
    lw_file="workspace-local.tar.gz"
    lw_dir="$DSH_DATA_DIR"
  fi

  local vol_tsv="$dest/.volume-map.tsv"
  [[ -f "$vol_tsv" ]] || : > "$vol_tsv"
  jq -Rn \
    --arg kind "$kind" \
    --arg created_at "$(now_iso)" \
    --arg arch "$(uname -m)" \
    --arg project "${DSH_PROJECT_NAME:-dsh}" \
    --arg dsh_version "$DSH_VERSION" \
    --arg image_version "$DSH_IMAGE_VERSION" \
    --arg source_commit "$DSH_SOURCE_COMMIT" \
    --arg image_repository "${DSH_IMAGE_REPOSITORY:-}" \
    --arg image_digest "$digest" \
    --arg caddy_image "${DSH_CADDY_IMAGE:-}" \
    --arg caddy_digest "$caddy_digest" \
    --arg data_mode "${DSH_DATA_MODE:-volume}" \
    --arg lw_file "$lw_file" \
    --arg lw_dir "$lw_dir" \
    --arg docker_version "$docker_version" '
      [inputs | split("\t") | select(length >= 3)
        | {key: .[0], actual_name: .[1], file: .[2]}] as $vols |
      {
        schema: 1,
        kind: $kind,
        created_at: $created_at,
        arch: $arch,
        project_name: $project,
        dsh_version: $dsh_version,
        image_version: $image_version,
        source_commit: $source_commit,
        image_repository: $image_repository,
        image_digest: $image_digest,
        caddy_image: $caddy_image,
        caddy_digest: $caddy_digest,
        docker_version: $docker_version,
        data_mode: $data_mode,
        local_workspace: (if $lw_file != "" then {dir: $lw_dir, file: $lw_file} else null end),
        images_included: false,
        volumes: $vols
      }
    ' < "$vol_tsv" > "$manifest"
  rm -f "$vol_tsv"
}

# Build the bundle payload into <dest> (e.g. staging/backup). Does not stop or
# start services; callers handle quiescing.
build_bundle() {
  local dest="$1" kind="${2:-backup}"
  [[ -f "$DSH_COMPOSE_ENV" ]] || die "not installed: missing $DSH_COMPOSE_ENV"
  load_deploy_env
  mkdir -p "$dest/volumes"

  cp -f "$DSH_SOURCE_DIR/compose.yaml" "$dest/compose.yaml" \
    || die "missing upstream compose.yaml at $DSH_SOURCE_DIR/compose.yaml"
  cp -f "$DSH_APP_DIR/templates/compose/compose.vpn.yaml" "$dest/compose.vpn.yaml"
  cp -f "$DSH_CADDYFILE" "$dest/Caddyfile" || die "missing Caddyfile at $DSH_CADDYFILE"
  cp -f "$DSH_COMPOSE_ENV" "$dest/compose.env"
  cp -f "$DSH_STATE_ENV" "$dest/state.env"
  if [[ -f "$DSH_CONFIG_DIR/source-commit.txt" ]]; then
    cp -f "$DSH_CONFIG_DIR/source-commit.txt" "$dest/source-commit.txt"
  fi
  if [[ -f "$DSH_MANIFEST" ]]; then
    cp -f "$DSH_MANIFEST" "$dest/install-manifest.json"
  fi
  chmod 600 "$dest/compose.env" "$dest/state.env"

  local key name file safe_key
  : > "$dest/.volume-map.tsv"
  while IFS=$'\t' read -r key name; do
    [[ -n "$key" && -n "$name" ]] || continue
    docker volume inspect "$name" >/dev/null 2>&1 || continue
    safe_key="$(printf '%s' "$key" | tr -c 'A-Za-z0-9_.-' '_')"
    file="vol_${safe_key}.tar.gz"
    log "archiving volume ${name} (key: ${key})"
    archive_volume "$name" "$dest/volumes/$file"
    printf '%s\t%s\t%s\n' "$key" "$name" "$file" >> "$dest/.volume-map.tsv"
  done < <(compose_volume_pairs)

  if [[ "${DSH_DATA_MODE:-volume}" == "local" && -n "${DSH_DATA_DIR:-}" && -d "$DSH_DATA_DIR" ]]; then
    log "archiving local workspace directory: $DSH_DATA_DIR"
    tar -C "$DSH_DATA_DIR" --numeric-owner -czf "$dest/volumes/workspace-local.tar.gz" .
  fi

  build_manifest_json "$dest" "$kind"
  write_checksums "$dest"
}

# Package <staging>/<name> into <outfile>, using a top-level directory named
# after the bundle kind (backup/ or migration/).
package_bundle() {
  local staging_root="$1" name="$2" outfile="$3"
  mkdir -p "$(dirname "$outfile")"
  tar -C "$staging_root" -czf "$outfile" "$name" || return 1
  local dir base
  dir="$(dirname "$outfile")"; base="$(basename "$outfile")"
  ( cd "$dir" && sha256sum "$base" > "${base}.sha256" )
  ok "package created: $outfile"
  ok "checksum: ${outfile}.sha256"
}

create_backup() {
  local outdir="${OUTPUT_DIR:-$DSH_BACKUP_DIR}" outfile staging rc=0
  load_deploy_env
  mkdir -p "$outdir"
  local need_mb="${DSH_BACKUP_MIN_FREE_MB:-4096}"
  local avail
  avail="$(df -Pm "$outdir" | awk 'NR==2 {print $4}')"
  if [[ -n "$avail" && "$avail" -lt "$need_mb" ]]; then
    warn "low disk space for backup destination $outdir: ${avail} MiB free"
  fi
  outfile="$outdir/dsh-backup-$(timestamp).tar.gz"
  staging="$(mktemp -d)"

  quiesce_begin
  if build_bundle "$staging/backup" "backup" && package_bundle "$staging" "backup" "$outfile"; then
    rc=0
  else
    rc=1
  fi
  quiesce_end
  rm -rf "$staging"
  [[ "$rc" -eq 0 ]] || die "backup failed"
}

usage() {
  cat <<'EOF'
Usage:
  scripts/backup.sh create-backup [--output-dir DIR]
  scripts/backup.sh build-bundle <dest-dir> [backup|migration]
  scripts/backup.sh write-checksums <dir>
EOF
}

main() {
  local cmd="${1:-}"; shift || true
  case "$cmd" in
    create-backup)
      while [[ $# -gt 0 ]]; do
        case "$1" in
          --output-dir) OUTPUT_DIR="${2:?missing value}"; shift 2 ;;
          --output-dir=*) OUTPUT_DIR="${1#*=}"; shift ;;
          *) die "unknown argument: $1" ;;
        esac
      done
      create_backup
      ;;
    build-bundle)
      [[ $# -ge 1 ]] || die "usage: backup.sh build-bundle <dest-dir> [backup|migration]"
      build_bundle "$1" "${2:-backup}"
      ;;
    write-checksums)
      [[ $# -eq 1 ]] || die "usage: backup.sh write-checksums <dir>"
      write_checksums "$1"
      ;;
    -h|--help|help|"") usage ;;
    *) usage >&2; exit 2 ;;
  esac
}

main "$@"

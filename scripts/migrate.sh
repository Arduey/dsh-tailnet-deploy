#!/usr/bin/env bash
# Full migration package: quiesced volumes + configs + original images +
# digests + compose files, checksummed and optionally encrypted.
#
# Usage:
#   scripts/migrate.sh create-migration [--output-dir DIR] [--encrypt] [--no-images]
#
# Output (default $DSH_BACKUP_DIR):
#   dsh-migration-YYYYMMDD.tar.gz
#   dsh-migration-YYYYMMDD.tar.gz.sha256
# With --encrypt the package is openssl AES-256-CBC (PBKDF2) encrypted:
#   dsh-migration-YYYYMMDD.tar.gz.enc (+ .sha256)
#
# Tailscale identity (/var/lib/tailscale) is never included; the destination
# server authenticates to the tailnet with its own device key.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

load_defaults
init_paths

OUTPUT_DIR=""
ENCRYPT=0
WITH_IMAGES=1
WAS_RUNNING=0

quiesce_begin() {
  local cid
  WAS_RUNNING=0
  cid="$(compose_container_id deepseek-harness || true)"
  if [[ -n "$cid" ]] && [[ "$(docker inspect -f '{{.State.Running}}' "$cid" 2>/dev/null || echo false)" == "true" ]]; then
    WAS_RUNNING=1
    log "停止 DSH 服务以静止写入，保证迁移导出一致"
    dsh_compose stop -t 60 >/dev/null || warn "docker compose stop 返回非零"
  fi
}

quiesce_end() {
  if [[ "$WAS_RUNNING" == "1" ]]; then
    log "重新启动 DSH 服务"
    dsh_compose up -d --no-build >/dev/null || warn "自动重启 DSH 服务失败；请运行 'dshctl start'"
  fi
}

get_passphrase() {
  local pass="${DSH_BACKUP_PASSPHRASE:-}"
  if [[ -z "$pass" ]]; then
    if ! have_tty; then
      die "已请求加密，但未设置 DSH_BACKUP_PASSPHRASE 且没有可用终端"
    fi
    pass="$(tty_prompt_secret 'Encryption passphrase (min 8 chars): ')"
    [[ "${#pass}" -ge 8 ]] || die "口令至少需要 8 位"
  fi
  printf '%s' "$pass"
}

encrypt_package() {
  local plain="$1" out="${1}.enc" pass
  need_cmd openssl
  pass="$(get_passphrase)"
  printf '%s\n' "$pass" | openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -salt -pass stdin -in "$plain" -out "$out" \
    || { rm -f "$out"; die "加密失败"; }
  rm -f "$plain"
  local dir base
  dir="$(dirname "$out")"; base="$(basename "$out")"
  ( cd "$dir" && sha256sum "$base" > "${base}.sha256" )
  ok "加密迁移包：$out"
}

create_migration() {
  local outdir="${OUTPUT_DIR:-$DSH_BACKUP_DIR}" outfile staging rc=0
  load_deploy_env
  mkdir -p "$outdir"

  local need_mb="${DSH_BACKUP_MIN_FREE_MB:-4096}"
  local avail
  avail="$(df -Pm "$outdir" | awk 'NR==2 {print $4}')"
  if [[ -n "$avail" && "$avail" -lt "$need_mb" ]]; then
    warn "迁移包目标目录 $outdir 磁盘空间不足：剩余 ${avail} MiB（镜像可能较大）"
  fi

  outfile="$outdir/dsh-migration-$(date +%Y%m%d).tar.gz"
  if [[ -e "$outfile" ]]; then
    outfile="$outdir/dsh-migration-$(date +%Y%m%d-%H%M%S).tar.gz"
  fi
  staging="$(mktemp -d)"

  quiesce_begin
  if build_bundle_from_backup "$staging"; then
    rc=0
  else
    rc=1
  fi
  quiesce_end
  rm -rf "$staging"
  [[ "$rc" -eq 0 ]] || die "迁移包创建失败"

  if [[ "$ENCRYPT" == "1" ]]; then
    encrypt_package "$outfile"
  fi
}

build_bundle_from_backup() {
  local staging="$1"
  local dest="$staging/migration" dsh_img caddy_img
  dsh_img="${DSH_IMAGE_REPOSITORY}:${DSH_IMAGE_VERSION}"
  caddy_img="${DSH_CADDY_IMAGE}"

  # 1. Bundle volumes + configs via backup.sh (same safety rules).
  bash "$SCRIPT_DIR/backup.sh" build-bundle "$dest" "migration" || return 1

  # 2. Save images so the new server does not depend on any registry.
  if [[ "$WITH_IMAGES" == "1" ]]; then
    need_cmd docker
    if ! docker image inspect "$dsh_img" >/dev/null 2>&1; then
      err "本地不存在 DSH 镜像：$dsh_img"
      return 1
    fi
    if ! docker image inspect "$caddy_img" >/dev/null 2>&1; then
      err "本地不存在 Caddy 镜像：$caddy_img"
      return 1
    fi
    log "保存镜像到 images.tar：$dsh_img、$caddy_img"
    docker save -o "$dest/images.tar" "$dsh_img" "$caddy_img" || { err "docker save 失败"; return 1; }
    local d_digest c_digest
    d_digest="$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$dsh_img" | awk -F@ 'NF==2 {print $2; exit}')"
    c_digest="$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$caddy_img" | awk -F@ 'NF==2 {print $2; exit}')"
    {
      printf '%s@%s\n' "$dsh_img" "${d_digest:-unknown}"
      printf '%s@%s\n' "$caddy_img" "${c_digest:-unknown}"
    } > "$dest/image-digests.txt"
  fi

  # 3. Mark the manifest as a migration with images metadata.
  local tmp
  tmp="$(mktemp)"
  jq --argjson inc "$([[ "$WITH_IMAGES" == "1" ]] && echo true || echo false)" \
     --arg dsh_img "$dsh_img" --arg caddy_img "$caddy_img" '
       .kind = "migration"
       | .images_included = $inc
       | .image_refs = {dsh: $dsh_img, caddy: $caddy_img}
     ' "$dest/manifest.json" > "$tmp" && mv "$tmp" "$dest/manifest.json"
  chmod 600 "$dest/manifest.json"

  # 4. Recompute inner checksums after adding images/manifest changes.
  bash "$SCRIPT_DIR/backup.sh" write-checksums "$dest" >/dev/null || return 1

  # 5. Package and write outer sha256.
  package_bundle "$staging" "migration" "$outfile"
}

usage() {
  cat <<'EOF'
Usage: scripts/migrate.sh create-migration [--output-dir DIR] [--encrypt] [--no-images]

Environment:
  DSH_BACKUP_PASSPHRASE   passphrase for --encrypt (else prompted)
EOF
}

main() {
  local cmd="${1:-}"; shift || true
  case "$cmd" in
    create-migration)
      while [[ $# -gt 0 ]]; do
        case "$1" in
          --output-dir) OUTPUT_DIR="${2:?missing value}"; shift 2 ;;
          --output-dir=*) OUTPUT_DIR="${1#*=}"; shift ;;
          --encrypt) ENCRYPT=1; shift ;;
          --no-images) WITH_IMAGES=0; shift ;;
          -y|--yes) export DSH_ASSUME_YES=1; shift ;;
          *) die "未知参数：$1" ;;
        esac
      done
      create_migration
      ;;
    -h|--help|help|"") usage ;;
    *) usage >&2; exit 2 ;;
  esac
}

main "$@"

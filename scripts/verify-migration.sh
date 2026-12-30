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
  [[ -f "$pkg" ]] || die "找不到迁移包：$pkg"

  if [[ "$pkg" == *.enc ]]; then
    if [[ -f "${pkg}.sha256" ]]; then
      local expected actual
      expected="$(awk 'NF>=1 {print $1; exit}' "${pkg}.sha256")"
      actual="$(sha256sum "$pkg" | awk '{print $1}')"
      [[ "$expected" == "$actual" ]] || die "加密迁移包 SHA256 不匹配"
      ok "加密迁移包外层 SHA256 已校验：$(basename "$pkg")"
    else
      warn "加密迁移包没有 .sha256 校验文件"
    fi
    log "加密迁移包：内部校验需在 restore 时（输入口令）完成"
    return 0
  fi

  if [[ -f "${pkg}.sha256" ]]; then
    local expected actual
    expected="$(awk 'NF>=1 {print $1; exit}' "${pkg}.sha256")"
    actual="$(sha256sum "$pkg" | awk '{print $1}')"
    [[ "$expected" == "$actual" ]] || die "$pkg 外层 SHA256 不匹配"
    ok "外层 SHA256 已校验"
  else
    warn "迁移包旁没有 .sha256 校验文件"
  fi

  local listing
  listing="$(tar -tzf "$pkg" 2>/dev/null)" || die "迁移包不是有效的 gzip tar 归档"
  if grep -Eq '(^|/)\.\.(/|$)|^/' <<<"$listing"; then
    die "迁移包包含不安全的路径"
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
  [[ -n "$root" ]] || die "迁移包中找不到 manifest.json"

  ( cd "$root" && sha256sum -c checksums.sha256 >/dev/null 2>&1 ) || die "内部 checksums.sha256 校验失败"
  ok "内部校验已通过"

  kind="$(jq -r '.kind // empty' "$root/manifest.json")"
  arch="$(jq -r '.arch // empty' "$root/manifest.json")"
  source_commit="$(jq -r '.source_commit // empty' "$root/manifest.json")"
  [[ -n "$kind" ]] || die "manifest 缺少 kind"
  [[ "$arch" == "x86_64" || "$arch" == "amd64" ]] || die "迁移包架构 '$arch' 不是 amd64"
  [[ -f "$root/compose.yaml" ]] || { err "缺少 compose.yaml"; missing=1; }
  [[ -f "$root/compose.env" ]] || { err "缺少 compose.env"; missing=1; }
  [[ -f "$root/Caddyfile" ]] || { err "缺少 Caddyfile"; missing=1; }

  # Strip any CR that Windows jq builds may emit in text output.
  while IFS= read -r file; do
    file="${file%$'\r'}"
    [[ -n "$file" ]] || continue
    [[ -f "$root/volumes/$file" ]] || { err "缺少数据卷归档：volumes/$file"; missing=1; }
  done < <(jq -r '.volumes[]?.file' "$root/manifest.json")

  local lw
  lw="$(jq -r '.local_workspace.file // empty' "$root/manifest.json")"
  if [[ -n "$lw" ]]; then
    [[ -f "$root/volumes/$lw" ]] || { err "缺少本地 workspace 归档：volumes/$lw"; missing=1; }
  fi
  if [[ "$(jq -r '.images_included // false' "$root/manifest.json")" == "true" ]]; then
    [[ -f "$root/images.tar" ]] || { err "manifest 标明 images_included，但缺少 images.tar"; missing=1; }
    [[ -f "$root/image-digests.txt" ]] || { err "缺少 image-digests.txt"; missing=1; }
  fi

  [[ "$missing" -eq 0 ]] || die "迁移包校验失败"
  ok "迁移包已校验：kind=${kind}，arch=${arch}，source_commit=${source_commit:-unknown}"
  jq -r '"  volumes: " + ((.volumes // []) | map(.key) | join(", "))' "$root/manifest.json"
  jq -r '"  images_included: " + ((.images_included // false) | tostring)' "$root/manifest.json"
}

verify_current() {
  local rc=0
  [[ -f "$DSH_COMPOSE_ENV" ]] || die "尚未安装：缺少 $DSH_COMPOSE_ENV"
  load_deploy_env

  if [[ -f "$DSH_CONFIG_DIR/source-commit.txt" ]]; then
    local recorded
    recorded="$(tr -d '[:space:]' < "$DSH_CONFIG_DIR/source-commit.txt")"
    if [[ "$recorded" == "$DSH_SOURCE_COMMIT" ]]; then
      ok "源码 commit 与固定值一致：$recorded"
    else
      warn "记录的源码 commit（$recorded）与默认固定值（$DSH_SOURCE_COMMIT）不同"
    fi
  else
    warn "缺少 source-commit.txt"
  fi

  if dsh_compose config -q >/dev/null 2>&1; then
    ok "合并后的 Compose 配置有效"
  else
    err "合并后的 Compose 配置无效"
    rc=1
  fi

  # Manifest resources that still exist.
  local name
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    docker inspect "$name" >/dev/null 2>&1 || { err "manifest 记录的容器缺失：$name"; rc=1; }
  done < <(manifest_list_resources containers)
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    docker volume inspect "$name" >/dev/null 2>&1 || { err "manifest 记录的数据卷缺失：$name"; rc=1; }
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
      [[ -n "${2:-}" ]] || die "用法：verify-migration.sh verify-package <package>"
      verify_package "$2"
      ;;
    verify-current) verify_current ;;
    -h|--help|help|"") usage ;;
    *) usage >&2; exit 2 ;;
  esac
}

main "$@"

#!/usr/bin/env bash
# Pull and verify container images, with registry fallback:
#   DSH:    GHCR -> Docker Hub -> manual OCI/Docker archive
#   Caddy:  Docker Hub -> local image -> GitHub Release archive -> manual archive
# Verification is never tag-only: architecture, image labels, image digest,
# and (for Caddy) the binary version are checked. The installer refuses to
# proceed with an unverified image.
#
# Usage:
#   scripts/image-pull.sh dsh [--archive PATH]
#   scripts/image-pull.sh caddy [--archive PATH]
#   scripts/image-pull.sh hash <plaintext-password>
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

load_defaults
init_paths

MANUAL_ARCHIVE=""

archive_path() {
  local path=$1
  [[ -n "$path" ]] || return 1
  [[ -f "$path" ]] || die "找不到镜像归档：$path"
  printf '%s' "$path"
}

image_arch() {
  docker image inspect --format '{{.Architecture}}' "$1" 2>/dev/null
}

require_amd64_image() {
  local img="$1" arch
  arch="$(image_arch "$img")"
  [[ -n "$arch" ]] || { err "本地不存在镜像：$img"; return 1; }
  if [[ "$arch" != "amd64" ]]; then
    err "镜像 $img 的架构为 '${arch}'，本版本要求 amd64"
    return 1
  fi
}

image_label() {
  docker image inspect --format "{{index .Config.Labels \"$2\"}}" "$1" 2>/dev/null || true
}

image_digests() {
  docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$1" 2>/dev/null | sed '/^$/d'
}

# Print the sha256 digest of an image's RepoDigests, or empty if none.
image_digest_sha256() {
  local img="$1"
  image_digests "$img" | awk -F@ 'NF==2 {print $2; exit}'
}

# Keep Docker attached to the user's terminal when one is available so its
# per-layer progress bars remain live even though install.sh tees its log.
# In non-interactive runs, keep Docker's plain progress output on stdout.
pull_image_with_progress() {
  local img="$1"
  log "正在拉取镜像层（实时显示各层进度）：$img"
  if have_tty; then
    docker pull "$img" >"$DSH_TTY_DEVICE" 2>&1
  else
    docker pull "$img"
  fi
}

verify_pinned_digest() {
  local img="$1" pin="$2" digest
  digest="$(image_digest_sha256 "$img")"
  if [[ -z "$pin" ]]; then
    if [[ -n "$digest" ]]; then
      warn "尚未配置 digest pin：$img 解析为 $digest（验证后请填入 config/defaults.env）"
    else
      warn "未配置 digest pin 且镜像没有 RepoDigest（镜像来自归档？）"
    fi
    return 0
  fi
  if [[ -z "$digest" ]]; then
    err "已配置 digest pin（$pin）但 $img 没有 RepoDigest（本地归档？），拒绝继续。"
    return 1
  fi
  if [[ "$digest" != "$pin" ]]; then
    err "$img 的镜像 digest 不匹配：实际 $digest，固定 $pin"
    return 1
  fi
  ok "镜像 digest 已校验：$img@$digest"
}

verify_dsh_image() {
  local img="$1" label_ver npm_label digest
  require_amd64_image "$img" || return 1
  label_ver="$(image_label "$img" 'org.opencontainers.image.version')"
  if [[ "$label_ver" != "$DSH_IMAGE_VERSION" ]]; then
    err "$img 的镜像版本 label 不匹配：label='${label_ver}'，期望 '${DSH_IMAGE_VERSION}'"
    return 1
  fi
  npm_label="$(image_label "$img" 'io.github.runzhliu.deepseek-harness.upstream.npm')"
  if [[ -n "$npm_label" && "$npm_label" != *"@deepseek-ai/dsh@${DSH_VERSION}"* ]]; then
    err "$img 的 DSH 版本 label 不匹配：${npm_label} 不包含 @deepseek-ai/dsh@${DSH_VERSION}"
    return 1
  fi
  digest="$(image_digest_sha256 "$img")"
  verify_pinned_digest "$img" "${DSH_IMAGE_DIGEST_AMD64:-}" || return 1
  ok "DSH 镜像已校验：$img（amd64，DSH ${DSH_VERSION}，镜像 ${DSH_IMAGE_VERSION}${digest:+, digest $digest}）"
}

load_image_archive() {
  local archive="$1" out ref
  archive="$(archive_path "$archive")" || return 1
  out="$(docker load -i "$archive" 2>&1)" || { err "docker load 失败：$archive：$out"; return 1; }
  ref="$(printf '%s\n' "$out" | sed -n 's/^Loaded image: //p' | tail -n1)"
  if [[ -n "$ref" ]]; then
    printf '%s' "$ref"
    return 0
  fi
  # Only an image ID was printed; tag it with the canonical DSH name so the
  # rest of the pipeline has a stable reference.
  local id
  id="$(printf '%s\n' "$out" | sed -n 's/^Loaded image ID: //p' | tail -n1)"
  if [[ -n "$id" ]]; then
    docker tag "$id" "${DSH_IMAGE_REPOSITORY_GHCR}:${DSH_IMAGE_VERSION}"
    printf '%s' "${DSH_IMAGE_REPOSITORY_GHCR}:${DSH_IMAGE_VERSION}"
    return 0
  fi
  err "无法从 docker load 输出中确定镜像引用"
  return 1
}

pull_dsh_image() {
  local candidates=("${DSH_IMAGE_REPOSITORY_GHCR}" "${DSH_IMAGE_REPOSITORY_DOCKERHUB}")
  local repo img loaded="" tried=()

  # Explicit manual archive wins when provided (offline installs).
  if [[ -n "$MANUAL_ARCHIVE" ]]; then
    log "加载手动 DSH 镜像归档：$MANUAL_ARCHIVE"
    loaded="$(load_image_archive "$MANUAL_ARCHIVE")" || return 1
    if verify_dsh_image "$loaded"; then
      file_env_set "$DSH_COMPOSE_ENV" DSH_IMAGE_REPOSITORY "${loaded%:*}"
      file_env_set "$DSH_STATE_ENV" DSH_IMAGE_DIGEST_RESOLVED "$(image_digest_sha256 "$loaded")"
      file_env_set "$DSH_STATE_ENV" DSH_IMAGE_ARCHIVE_SOURCE "$MANUAL_ARCHIVE"
      return 0
    fi
    return 1
  fi

  for repo in "${candidates[@]}"; do
    [[ -n "$repo" ]] || continue
    img="${repo}:${DSH_IMAGE_VERSION}"
    tried+=("$img")
    log "拉取 DSH 镜像：$img"
    if pull_image_with_progress "$img"; then
      log "镜像下载完成，正在校验架构、版本标签和固定 digest：$img"
      if verify_dsh_image "$img"; then
        file_env_set "$DSH_COMPOSE_ENV" DSH_IMAGE_REPOSITORY "$repo"
        file_env_set "$DSH_STATE_ENV" DSH_IMAGE_DIGEST_RESOLVED "$(image_digest_sha256 "$img")"
        return 0
      fi
      err "拉取的镜像未通过校验：$img"
      return 1
    fi
    warn "拉取失败：$img"
  done

  # Registries exhausted; look for a local archive the user may have placed.
  if have_tty; then
    local path
    path="$(prompt_value 'All registry pulls failed. Path to DSH image archive (docker save .tar), empty to abort')"
    if [[ -n "$path" ]]; then
      loaded="$(load_image_archive "$path")" || return 1
      if verify_dsh_image "$loaded"; then
        file_env_set "$DSH_COMPOSE_ENV" DSH_IMAGE_REPOSITORY "${loaded%:*}"
        file_env_set "$DSH_STATE_ENV" DSH_IMAGE_DIGEST_RESOLVED "$(image_digest_sha256 "$loaded")"
        file_env_set "$DSH_STATE_ENV" DSH_IMAGE_ARCHIVE_SOURCE "$path"
        return 0
      fi
      return 1
    fi
  fi

  err "无法获取 DSH 镜像。已尝试：${tried[*]}。请用 --archive PATH 提供 OCI/Docker 归档。"
  return 1
}

verify_caddy_image() {
  local img="$1" local_build="${2:-0}" ver
  require_amd64_image "$img" || return 1
  ver="$(docker run --rm --network none --entrypoint caddy "$img" version 2>/dev/null | tail -n1 || true)"
  if [[ "$ver" != *"v${DSH_CADDY_IMAGE_TAG%-alpine}"* && "$ver" != *"v${DSH_CADDY_IMAGE_TAG}"* ]]; then
    err "$img 的 caddy 版本异常：'${ver:-<none>}'（期望 v${DSH_CADDY_IMAGE_TAG%-alpine}）"
    return 1
  fi
  if [[ "$local_build" == "1" ]]; then
    # Locally built FROM-scratch image: its integrity is the SHA512-pinned
    # official binary tarball, not a registry RepoDigest.
    ok "Caddy 镜像已校验（由 SHA512 固定的官方二进制本地构建）：$img（$ver，amd64）"
    return 0
  fi
  verify_pinned_digest "$img" "${DSH_CADDY_DIGEST_AMD64:-}" || return 1
  ok "Caddy 镜像已校验：$img（$ver，amd64）"
}

# Build a FROM-scratch Caddy image from the official GitHub release binary.
# Works even when Docker Hub is unreachable because no base image is pulled.
# Sets LOCAL_CADDY_IMAGE on success.
LOCAL_CADDY_IMAGE=""
build_caddy_from_official_binary() {
  local work archive url pin ver actual arch caddy_bin img
  LOCAL_CADDY_IMAGE=""
  need_cmd sha512sum
  ver="${CADDY_BINARY_VERSION:?missing CADDY_BINARY_VERSION}"
  pin="${CADDY_BINARY_TARBALL_SHA512_AMD64:-}"
  arch="$(uname -m)"
  if [[ "$arch" != "x86_64" ]]; then
    err "本地 Caddy 二进制构建仅支持 amd64（当前主机架构：$arch）"
    return 1
  fi
  if [[ -z "$pin" ]]; then
    err "CADDY_BINARY_TARBALL_SHA512_AMD64 为空，拒绝构建未校验的二进制"
    return 1
  fi
  url="${CADDY_BINARY_URL_TEMPLATE//\{arch\}/amd64}"
  work="$(mktemp -d)"
  archive="$work/caddy.tar.gz"
  log "从 GitHub Releases 下载官方 Caddy ${ver} 二进制"
  if ! curl -4 -fSL --progress-bar --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 300 -o "$archive" "$url"; then
    err "下载失败：$url"
    rm -rf "$work"
    return 1
  fi
  actual="$(sha512sum "$archive" | awk '{print $1}')"
  if [[ "$actual" != "$pin" ]]; then
    err "Caddy 二进制包 SHA512 不匹配：实际 $actual，固定 $pin"
    rm -rf "$work"
    return 1
  fi
  ok "Caddy 二进制包 SHA512 已校验"

  mkdir -p "$work/ctx"
  if ! tar -xzf "$archive" -C "$work/ctx" --no-same-owner; then
    err "解压 Caddy 二进制包失败"
    rm -rf "$work"
    return 1
  fi
  if [[ ! -f "$work/ctx/caddy" ]]; then
    caddy_bin="$(find "$work/ctx" -maxdepth 3 -type f -name caddy | head -n1 || true)"
    if [[ -n "$caddy_bin" ]]; then
      mv "$caddy_bin" "$work/ctx/caddy"
    fi
  fi
  if [[ ! -f "$work/ctx/caddy" ]]; then
    err "官方压缩包中未找到 caddy 二进制"
    rm -rf "$work"
    return 1
  fi
  chmod 0755 "$work/ctx/caddy"
  if [[ -f /etc/ssl/certs/ca-certificates.crt ]]; then
    cp /etc/ssl/certs/ca-certificates.crt "$work/ctx/ca-certificates.crt"
  else
    : > "$work/ctx/ca-certificates.crt"
  fi
  printf 'root:x:0:0:root:/root:/bin/sh\n' > "$work/ctx/passwd"
  printf 'root:x:0:\n' > "$work/ctx/group"
  cat > "$work/ctx/Dockerfile" <<'DOCKERFILE'
FROM scratch
COPY caddy /usr/bin/caddy
COPY ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY passwd /etc/passwd
COPY group /etc/group
ENV XDG_DATA_HOME=/data \
    XDG_CONFIG_HOME=/config \
    HOME=/config
EXPOSE 8080 2019
ENTRYPOINT ["/usr/bin/caddy"]
CMD ["run", "--config", "/etc/caddy/Caddyfile", "--adapter", "caddyfile"]
DOCKERFILE

  img="${CADDY_BINARY_LOCAL_IMAGE:-dsh-tailnet-deploy/caddy:${ver}}"
  log "使用已校验的官方二进制本地构建 Caddy 镜像 ${img}（FROM scratch）"
  if ! docker build -t "$img" -f "$work/ctx/Dockerfile" "$work/ctx"; then
    warn "默认 docker build 失败，改用旧版构建器重试"
    if ! DOCKER_BUILDKIT=0 docker build -t "$img" -f "$work/ctx/Dockerfile" "$work/ctx"; then
      err "本地 Caddy 镜像构建失败"
      rm -rf "$work"
      return 1
    fi
  fi
  rm -rf "$work"
  LOCAL_CADDY_IMAGE="$img"
  return 0
}

pull_caddy_image() {
  local img="${DSH_CADDY_IMAGE_DOCKERHUB}" loaded="" url=""

  if [[ -n "$MANUAL_ARCHIVE" ]]; then
    log "加载手动 Caddy 镜像归档：$MANUAL_ARCHIVE"
    loaded="$(load_image_archive "$MANUAL_ARCHIVE")" || return 1
    if verify_caddy_image "$loaded"; then
      file_env_set "$DSH_COMPOSE_ENV" DSH_CADDY_IMAGE "$loaded"
      return 0
    fi
    return 1
  fi

  if docker image inspect "$img" >/dev/null 2>&1; then
    log "使用已存在的 Caddy 镜像：$img"
    if verify_caddy_image "$img"; then
      file_env_set "$DSH_COMPOSE_ENV" DSH_CADDY_IMAGE "$img"
      return 0
    fi
    return 1
  fi

  log "从 Docker Hub 拉取 Caddy 镜像：$img"
  if pull_image_with_progress "$img"; then
    log "镜像下载完成，正在校验架构、Caddy 版本和固定 digest：$img"
    if verify_caddy_image "$img"; then
      file_env_set "$DSH_COMPOSE_ENV" DSH_CADDY_IMAGE "$img"
      file_env_set "$DSH_STATE_ENV" DSH_CADDY_SOURCE "dockerhub"
      return 0
    fi
  fi
  warn "Caddy 从 Docker Hub 拉取失败，尝试 GitHub Release 归档"

  local release_template="${DSH_CADDY_RELEASE_URL_TEMPLATE:-}"
  if [[ "$release_template" == *"OWNER"* && -n "${DSH_DEPLOY_REPO:-}" && "$DSH_DEPLOY_REPO" != *"OWNER"* ]]; then
    release_template="https://github.com/${DSH_DEPLOY_REPO}/releases/latest/download/caddy-${DSH_CADDY_IMAGE_TAG}-{arch}.tar.gz"
  fi
  if [[ "$release_template" == *"OWNER"* || -z "$release_template" ]]; then
    log "尚未配置已发布的 Caddy Release 归档，跳过该路线"
  else
    url="${release_template//\{arch\}/amd64}"
    local tmpdir
    tmpdir="$(mktemp -d)"
    if curl -4 -fSL --progress-bar --retry 3 --connect-timeout 10 --max-time 600 -o "$tmpdir/caddy.tar.gz" "$url"; then
      if loaded="$(load_image_archive "$tmpdir/caddy.tar.gz")" && verify_caddy_image "$loaded"; then
        rm -rf "$tmpdir"
        file_env_set "$DSH_COMPOSE_ENV" DSH_CADDY_IMAGE "$loaded"
        file_env_set "$DSH_STATE_ENV" DSH_CADDY_SOURCE "github-release-archive"
        return 0
      fi
    fi
    rm -rf "$tmpdir"
  fi

  # Fully automatic route: official Caddy binary (SHA512-pinned) built into a
  # FROM-scratch image locally. Requires only GitHub reachability.
  warn "尝试用官方 Caddy ${CADDY_BINARY_VERSION:-?} 二进制本地构建"
  if build_caddy_from_official_binary && verify_caddy_image "$LOCAL_CADDY_IMAGE" 1; then
    file_env_set "$DSH_COMPOSE_ENV" DSH_CADDY_IMAGE "$LOCAL_CADDY_IMAGE"
    file_env_set "$DSH_STATE_ENV" DSH_CADDY_SOURCE "official-binary-local-build"
    return 0
  fi
  warn "本地 Caddy 二进制构建失败"

  if have_tty; then
    local path
    path="$(prompt_value 'Docker Hub is unreachable. Path to Caddy image archive (docker save .tar), empty to abort')"
    if [[ -n "$path" ]]; then
      loaded="$(load_image_archive "$path")" || return 1
      if verify_caddy_image "$loaded"; then
        file_env_set "$DSH_COMPOSE_ENV" DSH_CADDY_IMAGE "$loaded"
        file_env_set "$DSH_STATE_ENV" DSH_CADDY_SOURCE "manual-archive"
        return 0
      fi
      return 1
    fi
  fi

  err "所有路线均无法获取 Caddy 镜像（Docker Hub、Release 归档、官方二进制构建、手动归档）。"
  return 1
}

# Validate a bcrypt hash produced by any strategy below.
_is_bcrypt_hash() {
  [[ "$1" =~ ^\$2[aby]\$[0-9]{2}\$.{53}$ ]]
}

# Extract the first valid bcrypt hash line from arbitrary command output.
_extract_bcrypt_hash() {
  local out="$1" line
  while IFS= read -r line; do
    line="${line%$'\r'}"
    if _is_bcrypt_hash "$line"; then
      printf '%s' "$line"
      return 0
    fi
  done <<<"$out"
  return 1
}

# Password-hash generation strategies, in order:
#   1. htpasswd -nbBC 14  (apache2-utils, Debian/Ubuntu and most distros)
#   2. python3 with the bcrypt module
#   3. python3 + libcrypt crypt(3) (removed in Python 3.13; kept as a fallback)
#   4. caddy hash-password inside the Caddy image (older Caddy releases; not
#      present in Caddy 2.11.x, so it is last and informational only)
caddy_hash_password() {
  local plaintext="$1" img="${DSH_CADDY_IMAGE:-$DSH_CADDY_IMAGE_DOCKERHUB}" out hash

  [[ -n "$plaintext" ]] || { err "密码为空"; return 1; }

  # 1. htpasswd
  if have_cmd htpasswd; then
    out="$(htpasswd -nbBC 14 dsh "$plaintext" 2>/dev/null)" || true
    hash="${out#*:}"
    if _is_bcrypt_hash "$hash"; then
      printf '%s' "$hash"; return 0
    fi
  fi

  # 2. python3 + bcrypt module
  if have_cmd python3 && python3 -c 'import bcrypt' >/dev/null 2>&1; then
    out="$(python3 - "$plaintext" <<'PY' 2>/dev/null
import sys
try:
    import bcrypt
    print(bcrypt.hashpw(sys.argv[1].encode(), bcrypt.gensalt(rounds=14)).decode())
except Exception:
    sys.exit(1)
PY
)" || true
    hash="$(_extract_bcrypt_hash "$out" || true)"
    if _is_bcrypt_hash "$hash"; then
      printf '%s' "$hash"; return 0
    fi
  fi

  # 3. python3 crypt(3) with blowfish (older Python only)
  if have_cmd python3; then
    out="$(python3 - "$plaintext" <<'PY' 2>/dev/null
import sys
try:
    import crypt
    print(crypt.crypt(sys.argv[1], crypt.mksalt(crypt.METHOD_BLOWFISH)))
except Exception:
    sys.exit(1)
PY
)" || true
    hash="$(_extract_bcrypt_hash "$out" || true)"
    if _is_bcrypt_hash "$hash"; then
      printf '%s' "$hash"; return 0
    fi
  fi

  # 4. Legacy Caddy image (only when the caddy CLI still ships the command)
  if have_cmd docker; then
    out="$(docker run --rm --network none "$img" hash-password --plaintext "$plaintext" 2>/dev/null)" || true
    hash="$(_extract_bcrypt_hash "$out" || true)"
    if _is_bcrypt_hash "$hash"; then
      printf '%s' "$hash"; return 0
    fi
  fi

  err "无法生成 bcrypt 哈希：请安装 apache2-utils（提供 htpasswd）或 python3-bcrypt，然后重试"
  return 1
}

usage() {
  cat <<'EOF'
Usage:
  scripts/image-pull.sh dsh [--archive PATH]
  scripts/image-pull.sh caddy [--archive PATH]
  scripts/image-pull.sh hash <plaintext-password>
EOF
}

main() {
  local cmd="${1:-}"; shift || true
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --archive) MANUAL_ARCHIVE="${2:?missing value}"; shift 2 ;;
      --archive=*) MANUAL_ARCHIVE="${1#*=}"; shift ;;
      *) break ;;
    esac
  done
  case "$cmd" in
    dsh) pull_dsh_image ;;
    caddy) pull_caddy_image ;;
    hash)
      [[ $# -ge 1 ]] || die "usage: image-pull.sh hash <plaintext-password>"
      # Prefer the Caddy image recorded during the install (may be a fallback
      # archive reference), falling back to the pinned Docker Hub image.
      if [[ -f "$DSH_COMPOSE_ENV" ]]; then
        loaded_caddy="$(file_env_get "$DSH_COMPOSE_ENV" DSH_CADDY_IMAGE)"
        if [[ -n "$loaded_caddy" ]]; then
          DSH_CADDY_IMAGE="$loaded_caddy"
        fi
      fi
      caddy_hash_password "$1"
      ;;
    -h|--help|help|"") usage ;;
    *) usage >&2; exit 2 ;;
  esac
}

main "$@"

#!/usr/bin/env bash
# Preflight checks for DSH Easy Deploy.
#
# Usage:
#   scripts/preflight.sh all
#   scripts/preflight.sh os|arch|docker|compose|disk|network|tailscale
#
# Every check prints a single status line and returns 0 (pass) / 1 (fail).
# This script NEVER changes the host: it does not install, uninstall or prune
# Docker, and it never edits DNS, hosts files or TLS settings.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

load_defaults
init_paths

check_os() {  local id="" version_id="" codename=""
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    id="${ID:-}"; version_id="${VERSION_ID:-}"; codename="${VERSION_CODENAME:-}"
  fi
  if [[ "$id" != "debian" || "$version_id" != "13" ]]; then
    if [[ "${DSH_ALLOW_UNSUPPORTED_OS:-0}" == "1" ]]; then
      warn "不支持的操作系统（${id:-unknown} ${version_id:-unknown}），因 DSH_ALLOW_UNSUPPORTED_OS=1 继续"
      return 0
    fi
    err "不支持的操作系统：${id:-unknown} ${version_id:-unknown}（目标为 Debian 13 / trixie）。测试时可设 DSH_ALLOW_UNSUPPORTED_OS=1 覆盖。"
    return 1
  fi
  ok "操作系统：Debian ${version_id}（${codename:-trixie}）"
}

check_arch() {
  local machine
  machine="$(uname -m)"
  if [[ "$machine" != "x86_64" ]]; then
    err "不支持的架构：$machine（目标为 x86_64 / amd64）"
    return 1
  fi
  ok "架构：$machine"
}

check_docker() {
  if ! have_cmd docker; then
    err "未找到 docker。请先按 https://docs.docker.com/engine/install/debian/ 安装 Docker Engine 后重试；本安装器不会卸载或重装 Docker。"
    return 1
  fi
  if ! docker info >/dev/null 2>&1; then
    err "无法连接 Docker 守护进程（服务是否在运行？是否以 root 执行？）"
    return 1
  fi
  local version arch
  version="$(docker version --format '{{.Server.Version}}' 2>/dev/null || echo unknown)"
  arch="$(docker info --format '{{.Architecture}}' 2>/dev/null || echo unknown)"
  if [[ "$arch" != "x86_64" && "$arch" != "amd64" ]]; then
    err "Docker 服务端架构为 $arch；本版本仅支持 amd64"
    return 1
  fi
  ok "Docker Engine：${version}（${arch}）"
}

check_compose() {
  if ! have_cmd docker; then
    err "未找到 docker，无法检查 Docker Compose"
    return 1
  fi
  local version
  if ! version="$(docker compose version --short 2>/dev/null)"; then
    err "缺少 Docker Compose 插件。在 Debian 13 上请添加 Docker 官方 APT 源（https://download.docker.com/linux/debian trixie）并安装 docker-compose-plugin；不要使用 Debian 基础源里的包。"
    return 1
  fi
  # The Compose v2 plugin line moved to 5.x release versioning upstream
  # (v5.8.1 is the current stable at the time of writing). Any semantic
  # version returned by `docker compose version --short` is acceptable; only
  # the legacy python `docker-compose` v1 binary is rejected (it has no
  # `version --short` subcommand at all, so it fails above).
  if [[ "$version" =~ ^v?[0-9]+\.[0-9]+ ]]; then
    ok "Docker Compose：${version}（插件）"
  else
    err "无法识别的 Docker Compose 版本：'${version}'"
    return 1
  fi
}

check_disk() {
  local target="${DSH_DISK_CHECK_PATH:-$DSH_BASE_DIR}"
  # Find the nearest existing parent directory.
  while [[ ! -d "$target" && "$target" != "/" ]]; do
    target="$(dirname "$target")"
  done
  local avail
  avail="$(df -Pm "$target" | awk 'NR==2 {print $4}')"
  local need="${DSH_MIN_DISK_FREE_MB:-10240}"
  if [[ -z "$avail" || "$avail" -lt "$need" ]]; then
    err "$target 磁盘可用空间不足：剩余 ${avail:-unknown} MiB，需要 ${need} MiB"
    return 1
  fi
  ok "磁盘：$target 剩余 ${avail} MiB（需要 ${need} MiB）"
}

check_network() {
  local github ghcr dockerhub failed=0
  github="$(curl -4 -sS -o /dev/null -w '%{http_code}' --connect-timeout 8 --max-time 15 https://github.com 2>/dev/null || echo 000)"
  ghcr="$(curl -4 -sS -o /dev/null -w '%{http_code}' --connect-timeout 8 --max-time 15 https://ghcr.io/v2/ 2>/dev/null || echo 000)"
  dockerhub="$(curl -4 -sS -o /dev/null -w '%{http_code}' --connect-timeout 8 --max-time 15 https://registry-1.docker.io/v2/ 2>/dev/null || echo 000)"

  if [[ "$github" =~ ^(2|3) ]]; then
    ok "网络：github.com 可达（HTTP $github）"
  else
    err "网络：github.com 不可达（HTTP $github）。Codeload/API 源码回退同样需要 GitHub 连通。"
    failed=1
  fi
  if [[ "$ghcr" != "000" ]]; then
    ok "网络：ghcr.io 可达（HTTP $ghcr）"
  else
    err "网络：ghcr.io 不可达（HTTP $ghcr）—— 从 GHCR 拉取 DSH 镜像会失败"
    failed=1
  fi
  if [[ "$dockerhub" != "000" ]]; then
    ok "网络：registry-1.docker.io 可达（HTTP $dockerhub）"
  else
    warn "网络：registry-1.docker.io 不可达（HTTP $dockerhub）。部分主机属正常现象：DSH 走 GHCR；Caddy 镜像会回退到 GitHub Release 归档或官方二进制本地构建。"
  fi
  return "$failed"
}

check_tailscale() {
  if ! have_cmd tailscale; then
    err "未找到 tailscale。请按 https://tailscale.com/download/linux 安装并执行 'tailscale up' 后重试。"
    return 1
  fi
  local version state host
  version="$(tailscale version 2>/dev/null | head -n1 || echo unknown)"
  state="$(tailscale status --json 2>/dev/null | jq -r '.BackendState // empty' 2>/dev/null || true)"
  if [[ "$state" != "Running" ]]; then
    err "Tailscale 未连接（BackendState=${state:-unknown}）。请执行 'tailscale up' 授权本设备后重试。"
    return 1
  fi
  host="$(tailscale status --json 2>/dev/null | jq -r '.Self.DNSName // empty' | sed 's/\.$//')"
  if [[ -z "$host" ]]; then
    warn "Tailscale 已运行但未获取到 MagicDNS 名称；Tailscale Serve 需要 tailnet 启用 MagicDNS + HTTPS。"
  fi
  if ! tailscale serve status >/dev/null 2>&1; then
    err "当前 Tailscale 版本不支持 serve。请升级 Tailscale 后重试。"
    return 1
  fi
  ok "Tailscale：${version}（已连接${host:+, MagicDNS $host}）"
}

usage() {
  cat <<'EOF'
Usage: preflight.sh <all|tools|os|arch|docker|compose|disk|network|tailscale>

Read-only checks. Exit code 0 only if every requested check passed.
EOF
}

check_tools() {
  local missing=0 t
  for t in curl tar jq sha256sum ss; do
    if ! have_cmd "$t"; then
      err "缺少必需命令：$t"
      missing=1
    fi
  done
  if ! have_cmd openssl; then
    warn "未找到 openssl；加密备份/迁移（--encrypt）将不可用"
  fi
  if ! have_cmd git; then
    warn "未找到 git；源码下载会跳过 git 方式，改用 Codeload/API TAR"
  fi
  if ! have_cmd htpasswd; then
    warn "未找到 htpasswd（apache2-utils）；生成网关密码哈希时会尝试 python3 或 Caddy 镜像"
  fi
  if [[ "$missing" -eq 0 ]]; then
    ok "基础工具齐全：curl tar jq sha256sum ss"
  fi
  return "$missing"
}

main() {
  local target="${1:-all}" rc=0
  case "$target" in
    all)
      check_tools || rc=1
      check_os || rc=1
      check_arch || rc=1
      check_docker || rc=1
      check_compose || rc=1
      check_disk || rc=1
      check_network || rc=1
      check_tailscale || rc=1
      ;;
    tools) check_tools ;;
    os) check_os ;;
    arch) check_arch ;;
    docker) check_docker ;;
    compose) check_compose ;;
    disk) check_disk ;;
    network) check_network ;;
    tailscale) check_tailscale ;;
    -h|--help|help) usage; return 0 ;;
    *) usage >&2; return 2 ;;
  esac
  return "$rc"
}

main "$@"

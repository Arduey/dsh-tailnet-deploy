#!/usr/bin/env bash
# Automatic environment preparation for DSH Easy Deploy (Debian 13 amd64).
#
# What it does (only what is missing — never removes, never reinstalls):
#   * Installs missing base tools with apt: curl tar gzip jq coreutils
#     iproute2 openssl git ca-certificates.
#   * Adds Docker's official APT source (suite = Debian codename, e.g. trixie)
#     when needed. Debian's own repository does not ship
#     docker-compose-plugin, which was a known pitfall.
#   * Docker missing entirely  -> installs docker-ce + docker-compose-plugin
#     (first-time install, not a reinstall).
#     Docker present, daemon stopped -> starts it.
#     Docker present, Compose plugin missing -> installs ONLY
#     docker-compose-plugin; existing Docker Engine is never removed/replaced.
#   * Installs Tailscale from its official APT source when missing, starts
#     tailscaled, and connects the device: with DSH_TAILSCALE_AUTHKEY/TS_AUTHKEY
#     non-interactively, or by running `tailscale up` for browser login.
#
# Usage:
#   scripts/bootstrap.sh plan               # dry-run: print what would be done
#   scripts/bootstrap.sh deps [--yes] [--no-auto-install]
#
# Environment:
#   DSH_ASSUME_YES=1             accept the plan without prompting
#   DSH_AUTO_INSTALL=0           do not modify the system (fail if missing)
#   DSH_BOOTSTRAP_DRY_RUN=1      alias for `plan`
#   DSH_BOOTSTRAP_OS_RELEASE_FILE override /etc/os-release (tests)
#   DSH_TAILSCALE_AUTHKEY / TS_AUTHKEY  Tailscale auth key for unattended join
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

DRY_RUN="${DSH_BOOTSTRAP_DRY_RUN:-0}"
OS_RELEASE_FILE="${DSH_BOOTSTRAP_OS_RELEASE_FILE:-/etc/os-release}"
AUTO_INSTALL="${DSH_AUTO_INSTALL:-1}"

OS_ID=""
OS_VERSION_ID=""
OS_CODENAME=""
APT_UPDATED=0
declare -a PLAN_ACTIONS=()
declare -a MISSING_PACKAGES=()
NEED_DOCKER=0
NEED_COMPOSE=0
NEED_DOCKER_START=0
NEED_TAILSCALE=0
NEED_TAILSCALE_CONNECT=0

detect_os() {
  local ID="" VERSION_ID="" VERSION_CODENAME=""
  if [[ ! -r "$OS_RELEASE_FILE" ]]; then
    err "无法读取 $OS_RELEASE_FILE；本安装器仅支持 Debian 13（trixie）"
    return 1
  fi
  # shellcheck disable=SC1090
  . "$OS_RELEASE_FILE"
  OS_ID="${ID:-}"
  OS_VERSION_ID="${VERSION_ID:-}"
  OS_CODENAME="${VERSION_CODENAME:-}"
  if [[ -z "$OS_CODENAME" && "$OS_ID" == "debian" && "$OS_VERSION_ID" == "13" ]]; then
    OS_CODENAME="trixie"
  fi
  if [[ "$OS_ID" != "debian" || "$OS_VERSION_ID" != "13" ]]; then
    if [[ "${DSH_ALLOW_UNSUPPORTED_OS:-0}" == "1" ]]; then
      warn "不支持的操作系统（${OS_ID:-unknown} ${OS_VERSION_ID:-unknown}），因 DSH_ALLOW_UNSUPPORTED_OS=1 继续"
    else
      err "不支持的操作系统：${OS_ID:-unknown} ${OS_VERSION_ID:-unknown}；目标为 Debian 13（trixie）。测试时可设 DSH_ALLOW_UNSUPPORTED_OS=1 覆盖。"
      return 1
    fi
  fi
  ok "操作系统：${OS_ID} ${OS_VERSION_ID}（${OS_CODENAME:-unknown}）"
}

add_package_if_missing() {
  local pkg="$1" p
  for p in "${MISSING_PACKAGES[@]:-}"; do
    [[ "$p" == "$pkg" ]] && return 0
  done
  MISSING_PACKAGES+=("$pkg")
}

build_plan() {
  MISSING_PACKAGES=()
  PLAN_ACTIONS=()
  NEED_DOCKER=0 NEED_COMPOSE=0 NEED_DOCKER_START=0 NEED_TAILSCALE=0 NEED_TAILSCALE_CONNECT=0

  have_cmd curl || add_package_if_missing curl
  have_cmd tar || add_package_if_missing tar
  have_cmd gzip || add_package_if_missing gzip
  have_cmd jq || add_package_if_missing jq
  have_cmd sha256sum || add_package_if_missing coreutils
  have_cmd base64 || add_package_if_missing coreutils
  have_cmd ss || add_package_if_missing iproute2
  have_cmd openssl || add_package_if_missing openssl
  have_cmd git || add_package_if_missing git
  # bcrypt hash for the gateway Basic Auth password: htpasswd comes from
  # apache2-utils; it is the most reliable generator on Debian 13.
  have_cmd htpasswd || add_package_if_missing apache2-utils
  [[ -f /etc/ssl/certs/ca-certificates.crt ]] || add_package_if_missing ca-certificates
  if [[ "${#MISSING_PACKAGES[@]}" -gt 0 ]]; then
    PLAN_ACTIONS+=("通过 apt 安装缺失的基础软件包：${MISSING_PACKAGES[*]}")
  fi

  if ! have_cmd docker; then
    NEED_DOCKER=1
    PLAN_ACTIONS+=("从 Docker 官方 APT 源安装 Docker Engine + Compose 插件（Debian ${OS_CODENAME}）")
  else
    if ! docker info >/dev/null 2>&1; then
      NEED_DOCKER_START=1
      PLAN_ACTIONS+=("启动已有的 Docker 守护进程（绝不重装或卸载 Docker）")
    fi
    if ! docker compose version >/dev/null 2>&1; then
      NEED_COMPOSE=1
      PLAN_ACTIONS+=("从 Docker 官方 APT 源仅安装 docker-compose-plugin（已有 Docker Engine 保持不动）")
    fi
  fi

  if ! have_cmd tailscale; then
    NEED_TAILSCALE=1
    PLAN_ACTIONS+=("从 Tailscale 官方 APT 源安装 Tailscale（Debian ${OS_CODENAME}）并启动 tailscaled")
  fi
  if have_cmd tailscale || [[ "$NEED_TAILSCALE" == "1" ]]; then
    if ! grep -Eq '"BackendState"[[:space:]]*:[[:space:]]*"Running"' <<<"$(tailscale status --json 2>/dev/null || true)"; then
      NEED_TAILSCALE_CONNECT=1
      if [[ -n "${DSH_TAILSCALE_AUTHKEY:-${TS_AUTHKEY:-}}" ]]; then
        PLAN_ACTIONS+=("使用提供的 auth key 连接 Tailscale")
      else
        PLAN_ACTIONS+=("执行 'tailscale up' 连接 Tailscale（需要浏览器授权）")
      fi
    fi
  fi
}

print_plan() {
  if [[ "${#PLAN_ACTIONS[@]}" -eq 0 ]]; then
    ok "环境已完整，无需改动"
    return 0
  fi
  printf '\n安装器将自动准备运行环境：\n'
  local a
  for a in "${PLAN_ACTIONS[@]}"; do
    printf '  - %s\n' "$a"
  done
  printf '\n安全说明：不会卸载或重装已有 Docker，也不会执行任何 docker prune。\n\n'
}

apt_update_once() {
  if [[ "$APT_UPDATED" == "1" ]]; then
    return 0
  fi
  DEBIAN_FRONTEND=noninteractive apt-get update -y || return 1
  APT_UPDATED=1
}

apt_install() {
  apt_update_once || return 1
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    -o Dpkg::Options::=--force-confdef \
    -o Dpkg::Options::=--force-confold "$@" || return 1
}

ensure_docker_apt_source() {
  if grep -qs 'download\.docker\.com/linux/debian' \
      /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources 2>/dev/null; then
    log "Docker 官方 APT 源已配置"
    return 0
  fi
  log "添加 Docker 官方 APT 源（suite: ${OS_CODENAME}）"
  install -m 0755 -d /etc/apt/keyrings
  curl -fSL --progress-bar --retry 3 --connect-timeout 10 --max-time 60 \
    https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc || {
      err "下载 Docker APT 签名密钥失败"
      return 1
    }
  chmod a+r /etc/apt/keyrings/docker.asc
  printf 'deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian %s stable\n' \
    "$OS_CODENAME" > /etc/apt/sources.list.d/dsh-docker.list
  chmod 644 /etc/apt/sources.list.d/dsh-docker.list
  APT_UPDATED=0
}

ensure_tailscale_apt_source() {
  if grep -qs 'pkgs\.tailscale\.com' \
      /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources 2>/dev/null; then
    log "Tailscale 官方 APT 源已配置"
    return 0
  fi
  log "添加 Tailscale 官方 APT 源（suite: ${OS_CODENAME}）"
  install -m 0755 -d /usr/share/keyrings
  curl -fSL --progress-bar --retry 3 --connect-timeout 10 --max-time 60 \
    "https://pkgs.tailscale.com/stable/debian/${OS_CODENAME}.noarmor.gpg" \
    -o /usr/share/keyrings/tailscale-archive-keyring.gpg || {
      err "下载 Tailscale APT 签名密钥失败"
      return 1
    }
  chmod 644 /usr/share/keyrings/tailscale-archive-keyring.gpg
  printf 'deb [signed-by=/usr/share/keyrings/tailscale-archive-keyring.gpg] https://pkgs.tailscale.com/stable/debian %s main\n' \
    "$OS_CODENAME" > /etc/apt/sources.list.d/dsh-tailscale.list
  chmod 644 /etc/apt/sources.list.d/dsh-tailscale.list
  APT_UPDATED=0
}

start_service() {
  local unit="$1"
  if ! have_cmd systemctl; then
    err "未找到 systemctl；请手动启动 $unit 服务"
    return 1
  fi
  systemctl enable --now "$unit" >/dev/null 2>&1 || systemctl start "$unit" >/dev/null 2>&1 || {
    err "启动服务失败：$unit"
    return 1
  }
}

wait_docker_ready() {
  local i
  for i in $(seq 1 15); do
    if docker info >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  return 1
}

tailscale_backend_state() {
  if have_cmd jq; then
    tailscale status --json 2>/dev/null | jq -r '.BackendState // empty' 2>/dev/null || true
  else
    tailscale status --json 2>/dev/null | sed -n 's/.*"BackendState"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1 || true
  fi
}

configure_tailscale() {
  local state key host i
  if ! have_cmd tailscale; then
    err "安装后仍找不到 tailscale 命令"
    return 1
  fi
  if have_cmd systemctl; then
    systemctl enable --now tailscaled >/dev/null 2>&1 || systemctl start tailscaled >/dev/null 2>&1 || true
  fi
  state="$(tailscale_backend_state)"
  if [[ "$state" != "Running" ]]; then
    key="${DSH_TAILSCALE_AUTHKEY:-${TS_AUTHKEY:-}}"
    if [[ -n "$key" ]]; then
      log "使用提供的 auth key 连接 Tailscale"
      if ! tailscale up --authkey "$key" --accept-dns >/dev/null; then
        err "使用提供的 auth key 执行 tailscale up 失败"
        return 1
      fi
    elif have_tty; then
      log "Tailscale 尚未连接。正在执行 'tailscale up' —— 请在浏览器打开输出的链接授权本设备。"
      if ! tailscale up --accept-dns < "$DSH_TTY_DEVICE"; then
        err "tailscale up 失败；请授权设备后重新运行安装器"
        return 1
      fi
    else
      err "Tailscale 未连接且没有可用终端。请执行 'tailscale up'，或传入 DSH_TAILSCALE_AUTHKEY=tskey-auth-... 后重试。"
      return 1
    fi
    for i in $(seq 1 15); do
      state="$(tailscale_backend_state)"
      [[ "$state" == "Running" ]] && break
      sleep 2
    done
    if [[ "$state" != "Running" ]]; then
      err "Tailscale 未进入 Running 状态（最后状态：${state:-unknown}）"
      return 1
    fi
  fi
  ok "Tailscale 已连接"
  host="$(tailscale status --json 2>/dev/null | jq -r '.Self.DNSName // empty' 2>/dev/null | sed 's/\.$//' || true)"
  if [[ -n "$host" ]]; then
    ok "Tailscale MagicDNS 名称：$host"
  else
    warn "MagicDNS 名称为空。请在 Tailscale 管理后台启用 MagicDNS 和 HTTPS 后重试。"
  fi
}

apply_plan() {
  if [[ "${#MISSING_PACKAGES[@]}" -gt 0 ]]; then
    log "安装缺失的基础软件包：${MISSING_PACKAGES[*]}"
    apt_install "${MISSING_PACKAGES[@]}" || die "基础软件包 apt-get install 失败"
  fi

  if [[ "$NEED_DOCKER" == "1" ]]; then
    ensure_docker_apt_source || die "配置 Docker APT 源失败"
    log "安装 Docker Engine 与 Compose 插件（Docker 官方源，suite ${OS_CODENAME}）"
    apt_install docker-ce docker-ce-cli containerd.io docker-compose-plugin || die "Docker 安装失败"
    start_service docker || die "无法启动 Docker 守护进程"
    wait_docker_ready || die "安装后 Docker 守护进程未就绪"
    ok "Docker 已安装并运行"
  elif [[ "$NEED_DOCKER_START" == "1" ]]; then
    log "启动已有的 Docker 守护进程（不会重装）"
    start_service docker || die "无法启动 Docker"
    wait_docker_ready || die "Docker 守护进程未就绪"
  fi

  if [[ "$NEED_DOCKER" == "0" && "$NEED_COMPOSE" == "1" ]]; then
    ensure_docker_apt_source || die "配置 Docker APT 源失败"
    log "仅安装 docker-compose-plugin（已有的 Docker Engine 保持不动）"
    apt_install docker-compose-plugin || die "docker-compose-plugin 安装失败"
  fi

  if [[ "$NEED_TAILSCALE" == "1" ]]; then
    ensure_tailscale_apt_source || die "配置 Tailscale APT 源失败"
    log "安装 Tailscale（官方源，suite ${OS_CODENAME}）"
    apt_install tailscale || die "Tailscale 安装失败"
    ok "Tailscale 已安装"
  fi

  # Recompute connectivity now that tools/Tailscale are present.
  if have_cmd tailscale; then
    if [[ "$(tailscale_backend_state)" != "Running" ]]; then
      configure_tailscale || return 1
    fi
  fi
  return 0
}

bootstrap_deps() {
  detect_os || return 1
  build_plan
  print_plan

  if [[ "$DRY_RUN" == "1" ]]; then
    log "dry-run：未做任何改动"
    return 0
  fi
  if [[ "${#PLAN_ACTIONS[@]}" -eq 0 ]]; then
    return 0
  fi
  if [[ "$AUTO_INSTALL" != "1" ]]; then
    die "环境缺少依赖且已禁用自动安装（--no-auto-install）。请手动安装后重试。"
  fi
  if ! have_cmd apt-get; then
    die "未找到 apt-get；本安装器可自动准备 Debian 环境，但没有 apt 无法安装软件包"
  fi
  require_root
  if ! confirm "是否自动执行以上环境准备计划？" y; then
    die "已拒绝自动环境准备；请手动补齐缺失项后重试"
  fi
  apply_plan
  ok "环境准备完成"
}

usage() {
  cat <<'EOF'
Usage:
  scripts/bootstrap.sh plan                 Print the environment plan (dry-run)
  scripts/bootstrap.sh deps [--yes] [--no-auto-install]

Installs missing base tools, Docker/Compose (official APT repo, never
uninstalls/reinstalls existing Docker), and Tailscale (official APT repo,
browser login or DSH_TAILSCALE_AUTHKEY). Never runs docker prune.
EOF
}

main() {
  local cmd="${1:-deps}"; shift || true
  case "$cmd" in
    plan) DRY_RUN=1 ;;
    deps) ;;
    -h|--help|help) usage; return 0 ;;
    *) usage >&2; exit 2 ;;
  esac
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --yes|-y) export DSH_ASSUME_YES=1; shift ;;
      --no-auto-install) AUTO_INSTALL=0; shift ;;
      --dry-run) DRY_RUN=1; shift ;;
      *) usage >&2; die "未知参数：$1" ;;
    esac
  done
  bootstrap_deps
}

main "$@"

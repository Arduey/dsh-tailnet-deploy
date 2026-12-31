#!/usr/bin/env bash
# DSH Easy Deploy — interactive installer for Debian 13 (amd64).
#
# Usage:
#   bash install.sh
#   bash install.sh --restore /root/dsh-migration-YYYYMMDD.tar.gz
#
# The installer is transactional: everything it creates is recorded in
# install-manifest.json, and a failed install rolls back only those resources.
# It never uninstalls or reinstalls Docker, never runs a global prune, and
# never starts a half-deployed stack.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/scripts/common.sh"

# ---------------------------------------------------------------------------
# Options
# ---------------------------------------------------------------------------
RESTORE_PACKAGE=""
SOURCE_TARBALL="${DSH_SOURCE_TARBALL:-}"
IMAGE_ARCHIVE=""
CADDY_ARCHIVE=""
OPT_PROJECT_NAME=""
OPT_PUBLIC_HOST=""
OPT_GATEWAY_USER=""
OPT_GATEWAY_PASSWORD=""
OPT_DATA_MODE=""
OPT_DATA_DIR=""
OPT_BASE_DIR=""
OPT_NO_AUTO_INSTALL=0
ASSUME_YES=0

ROLLBACK_ARMED=0
GATEWAY_PASSWORD=""
GATEWAY_PASSWORD_GENERATED=0
INSTALL_TOKEN_URL=""

usage() {
  cat <<'EOF'
DSH Easy Deploy — interactive installer for Debian 13 (amd64)

Usage:
  bash install.sh [options]
  bash install.sh --restore <migration.tar.gz> [options]

Options:
  --restore PATH            Restore a DSH migration package onto this server
  --source-tarball PATH     Use a manually downloaded upstream source .tar.gz
  --image-archive PATH      Use a manually saved DSH image archive (docker save)
  --caddy-archive PATH      Use a manually saved Caddy image archive
  --base-dir DIR            Install base directory (default: /opt/dsh-tailnet-deploy)
  --project-name NAME       Compose project name (default: dsh)
  --public-host HOST        Tailscale MagicDNS name (default: auto-detected)
  --gateway-user USER       Caddy Basic Auth username (default: dsh)
  --gateway-password PASS   Caddy Basic Auth password (else prompt/generate)
  --data-mode volume|local  Workspace storage mode (default: volume)
  --data-dir DIR            Host workspace directory when --data-mode local
  --no-auto-install         Do not auto-install missing tools/Docker/Tailscale
  --yes, --non-interactive  Accept defaults without prompting
  -h, --help                Show this help
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --restore) RESTORE_PACKAGE="${2:?--restore requires a package path}"; shift 2 ;;
      --restore=*) RESTORE_PACKAGE="${1#*=}"; shift ;;
      --source-tarball) SOURCE_TARBALL="${2:?--source-tarball requires a path}"; shift 2 ;;
      --source-tarball=*) SOURCE_TARBALL="${1#*=}"; shift ;;
      --image-archive) IMAGE_ARCHIVE="${2:?--image-archive requires a path}"; shift 2 ;;
      --image-archive=*) IMAGE_ARCHIVE="${1#*=}"; shift ;;
      --caddy-archive) CADDY_ARCHIVE="${2:?--caddy-archive requires a path}"; shift 2 ;;
      --caddy-archive=*) CADDY_ARCHIVE="${1#*=}"; shift ;;
      --base-dir) OPT_BASE_DIR="${2:?--base-dir requires a value}"; shift 2 ;;
      --base-dir=*) OPT_BASE_DIR="${1#*=}"; shift ;;
      --project-name) OPT_PROJECT_NAME="${2:?--project-name requires a value}"; shift 2 ;;
      --project-name=*) OPT_PROJECT_NAME="${1#*=}"; shift ;;
      --public-host) OPT_PUBLIC_HOST="${2:?--public-host requires a value}"; shift 2 ;;
      --public-host=*) OPT_PUBLIC_HOST="${1#*=}"; shift ;;
      --gateway-user) OPT_GATEWAY_USER="${2:?--gateway-user requires a value}"; shift 2 ;;
      --gateway-user=*) OPT_GATEWAY_USER="${1#*=}"; shift ;;
      --gateway-password) OPT_GATEWAY_PASSWORD="${2:?--gateway-password requires a value}"; shift 2 ;;
      --gateway-password=*) OPT_GATEWAY_PASSWORD="${1#*=}"; shift ;;
      --data-mode) OPT_DATA_MODE="${2:?--data-mode requires a value}"; shift 2 ;;
      --data-mode=*) OPT_DATA_MODE="${1#*=}"; shift ;;
      --data-dir) OPT_DATA_DIR="${2:?--data-dir requires a value}"; shift 2 ;;
      --data-dir=*) OPT_DATA_DIR="${1#*=}"; shift ;;
      --no-auto-install) OPT_NO_AUTO_INSTALL=1; shift ;;
      -y|--yes|--non-interactive) ASSUME_YES=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *) usage >&2; die "未知参数：$1" ;;
    esac
  done
}

random_password() {
  if have_cmd openssl; then
    openssl rand -hex 12
  else
    head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n'
  fi
}

on_exit() {
  local rc=$?
  trap - EXIT INT TERM
  if [[ "$rc" -ne 0 && "$ROLLBACK_ARMED" == "1" ]]; then
    err "安装失败（退出码 $rc），正在回滚本次安装创建的资源"
    if ! bash "$SCRIPT_DIR/scripts/cleanup.sh" rollback-install; then
      err "自动回滚报告了错误，请查看日志 $DSH_LOG_DIR 和清单 $DSH_MANIFEST"
    fi
  fi
  exit "$rc"
}

# ---------------------------------------------------------------------------
# Restore mode
# ---------------------------------------------------------------------------
run_restore_mode() {
  [[ -f "$RESTORE_PACKAGE" ]] || die "找不到迁移包：$RESTORE_PACKAGE"
  log "恢复模式：$RESTORE_PACKAGE"
  mkdir -p "$DSH_BASE_DIR"
  install_runtime_copy "$DSH_APP_DIR"
  export DSH_BASE_DIR DSH_PROJECT_NAME
  if [[ -n "$OPT_GATEWAY_PASSWORD" ]]; then
    export DSH_RESTORE_GATEWAY_PASSWORD="$OPT_GATEWAY_PASSWORD"
  fi
  if [[ -n "$OPT_PUBLIC_HOST" ]]; then
    export DSH_RESTORE_PUBLIC_HOST="$OPT_PUBLIC_HOST"
  fi
  export DSH_BASE_DIR DSH_PROJECT_NAME
  exec bash "$DSH_BASE_DIR/app/scripts/restore.sh" restore --package "$RESTORE_PACKAGE"
}

# ---------------------------------------------------------------------------
# Interactive collection
# ---------------------------------------------------------------------------
collect_options() {
  local detected_host

  step "[7/14] DSH 固定版本"
  printf '  DSH 软件版本   : %s\n' "$DSH_VERSION"
  printf '  镜像修订版本   : %s\n' "$DSH_IMAGE_VERSION"
  printf '  上游固定 commit: %s\n' "$DSH_SOURCE_COMMIT"
  printf '  上游仓库       : %s\n' "$DSH_SOURCE_REPO"
  confirm "是否继续使用以上固定版本？" y || die "本版本只支持上述固定版本"

  step "[8/14] 数据存储方式"
  if [[ -z "$OPT_DATA_MODE" ]]; then
    if [[ -n "$OPT_DATA_DIR" ]]; then
      DSH_DATA_MODE="local"
    elif [[ "${DSH_ASSUME_YES:-0}" == "1" ]] || ! have_tty; then
      DSH_DATA_MODE="volume"
    else
      printf '  1) Docker 数据卷（推荐）\n  2) 本地目录\n'
      case "$(prompt_value '请选择 workspace 存储方式' '1')" in
        2) DSH_DATA_MODE="local" ;;
        *) DSH_DATA_MODE="volume" ;;
      esac
    fi
  else
    DSH_DATA_MODE="$OPT_DATA_MODE"
  fi
  case "$DSH_DATA_MODE" in
    volume|local) ;;
    *) die "无效的 --data-mode：$DSH_DATA_MODE（可选 volume 或 local）" ;;
  esac
  DSH_DATA_DIR=""
  if [[ "$DSH_DATA_MODE" == "local" ]]; then
    DSH_DATA_DIR="$OPT_DATA_DIR"
    if [[ -z "$DSH_DATA_DIR" ]]; then
      DSH_DATA_DIR="$(prompt_value '宿主机 workspace 目录' "$DSH_BASE_DIR/data/workspace")"
    fi
    [[ "$DSH_DATA_DIR" == /* ]] || die "workspace 目录必须是绝对路径"
    if [[ ! -d "$DSH_DATA_DIR" ]]; then
      mkdir -p "$DSH_DATA_DIR"
      chown 1000:1000 "$DSH_DATA_DIR"
      ok "已创建 workspace 目录：$DSH_DATA_DIR（uid/gid 1000）"
    else
      local owner
      owner="$(stat -c '%u' "$DSH_DATA_DIR")"
      if [[ "$owner" != "1000" ]]; then
        warn "现有 workspace 目录 $DSH_DATA_DIR 的属主是 uid $owner，容器以 node（1000）运行"
        if confirm "是否将 $DSH_DATA_DIR 的属主改为 1000:1000？" n; then
          chown 1000:1000 "$DSH_DATA_DIR"
        else
          warn "未修改属主，DSH 可能无法写入该 workspace"
        fi
      fi
    fi
    ok "存储方式：本地目录（$DSH_DATA_DIR）"
  else
    ok "存储方式：Docker 数据卷（按项目名前缀）"
  fi

  step "[9/14] 访问方式 —— Tailscale VPN 私有 HTTPS"
  if [[ -z "${DSH_PUBLIC_HOST:-}" ]]; then
    detected_host="$(tailscale status --json 2>/dev/null | jq -r '.Self.DNSName // empty' | sed 's/\.$//')"
    if [[ -n "$OPT_PUBLIC_HOST" ]]; then
      DSH_PUBLIC_HOST="$OPT_PUBLIC_HOST"
    else
      DSH_PUBLIC_HOST="$detected_host"
      if [[ -z "$DSH_PUBLIC_HOST" ]]; then
        have_tty || die "未检测到 Tailscale MagicDNS 名称；请在 Tailscale 启用 MagicDNS + HTTPS，或传入 --public-host"
        DSH_PUBLIC_HOST="$(prompt_value 'Tailscale MagicDNS 名称（例如 host.tailnet.ts.net）')"
      fi
    fi
  fi
  [[ -n "$DSH_PUBLIC_HOST" ]] || die "无法确定 Tailscale MagicDNS 名称，请传入 --public-host"
  if [[ "$DSH_PUBLIC_HOST" == *"://"* || "$DSH_PUBLIC_HOST" == */* || "$DSH_PUBLIC_HOST" == *:* ]]; then
    die "公网主机名必须是纯主机名（不要带协议、路径或端口）：$DSH_PUBLIC_HOST"
  fi
  if [[ -z "$OPT_PUBLIC_HOST" ]] && have_tty && ! confirm "是否通过 https://${DSH_PUBLIC_HOST}/ 暴露（Tailscale Serve）？" y; then
    DSH_PUBLIC_HOST="$(prompt_value 'Tailscale MagicDNS 名称' "$DSH_PUBLIC_HOST")"
  fi
  ok "访问地址：https://${DSH_PUBLIC_HOST}/"

  step "[10/14] 网关认证（Caddy Basic Auth）"
  if [[ -z "$OPT_GATEWAY_USER" && "${DSH_ASSUME_YES:-0}" != "1" ]] && have_tty; then
    DSH_GATEWAY_USERNAME="$(prompt_value '网关用户名' "${DSH_GATEWAY_USERNAME_DEFAULT:-dsh}")"
  else
    DSH_GATEWAY_USERNAME="${OPT_GATEWAY_USER:-${DSH_GATEWAY_USERNAME_DEFAULT:-dsh}}"
  fi
  GATEWAY_PASSWORD="${OPT_GATEWAY_PASSWORD:-${DSH_GATEWAY_PASSWORD:-}}"
  GATEWAY_PASSWORD_GENERATED=0
  if [[ -z "$GATEWAY_PASSWORD" ]]; then
    if [[ "${DSH_ASSUME_YES:-0}" == "1" ]] || ! have_tty; then
      GATEWAY_PASSWORD="$(random_password)"
      GATEWAY_PASSWORD_GENERATED=1
    else
      local first second
      while true; do
        first="$(tty_prompt_secret '网关密码（至少 8 位，留空则自动生成）：')"
        if [[ -z "$first" ]]; then
          GATEWAY_PASSWORD="$(random_password)"
          GATEWAY_PASSWORD_GENERATED=1
          break
        fi
        if [[ "${#first}" -lt 8 ]]; then
          warn "密码至少需要 8 位"
          continue
        fi
        second="$(tty_prompt_secret '请再次输入网关密码：')"
        if [[ "$first" == "$second" ]]; then
          GATEWAY_PASSWORD="$first"
          break
        fi
        warn "两次输入的密码不一致"
      done
    fi
  fi
  [[ "${#GATEWAY_PASSWORD}" -ge 8 ]] || die "网关密码至少需要 8 位"
  ok "网关用户名：${DSH_GATEWAY_USERNAME}"

  if have_tty; then
    confirm "现在开始安装？" y || die "已取消安装"
  fi
}

# ---------------------------------------------------------------------------
# Config writers
# ---------------------------------------------------------------------------
write_initial_config() {
  local workspace value
  : > "$DSH_COMPOSE_ENV"
  chmod 600 "$DSH_COMPOSE_ENV"
  if [[ "$DSH_DATA_MODE" == "local" ]]; then
    workspace="$DSH_DATA_DIR"
  else
    workspace="dsh-workspace"
  fi

  file_env_set "$DSH_COMPOSE_ENV" DSH_PROJECT_NAME "${DSH_PROJECT_NAME:-dsh}"
  file_env_set "$DSH_COMPOSE_ENV" DSH_SOURCE_REPO "$DSH_SOURCE_REPO"
  file_env_set "$DSH_COMPOSE_ENV" DSH_SOURCE_COMMIT "$DSH_SOURCE_COMMIT"
  file_env_set "$DSH_COMPOSE_ENV" DSH_VERSION "$DSH_VERSION"
  file_env_set "$DSH_COMPOSE_ENV" DSH_IMAGE_VERSION "$DSH_IMAGE_VERSION"
  file_env_set "$DSH_COMPOSE_ENV" DSH_IMAGE_REPOSITORY "$DSH_IMAGE_REPOSITORY_GHCR"
  file_env_set "$DSH_COMPOSE_ENV" DSH_CADDY_IMAGE "$DSH_CADDY_IMAGE_DOCKERHUB"
  file_env_set "$DSH_COMPOSE_ENV" DSH_WORKSPACE "$workspace"
  file_env_set "$DSH_COMPOSE_ENV" DSH_PORT "${DSH_WEB_PORT:-3080}"
  file_env_set "$DSH_COMPOSE_ENV" DSH_DESKTOP_PORT "${DSH_DESKTOP_PORT:-6080}"
  file_env_set "$DSH_COMPOSE_ENV" DSH_WEB_PORT "${DSH_WEB_PORT:-3080}"
  file_env_set "$DSH_COMPOSE_ENV" DSH_GATEWAY_PORT "${DSH_GATEWAY_PORT:-8080}"
  file_env_set "$DSH_COMPOSE_ENV" DSH_PUBLIC_HOST "$DSH_PUBLIC_HOST"
  file_env_set "$DSH_COMPOSE_ENV" DSH_PUBLIC_HTTPS_PORT "${DSH_PUBLIC_HTTPS_PORT:-443}"
  file_env_set "$DSH_COMPOSE_ENV" DSH_GATEWAY_USERNAME "$DSH_GATEWAY_USERNAME"
  file_env_set "$DSH_COMPOSE_ENV" DSH_CADDYFILE "$DSH_CADDYFILE"
  file_env_set "$DSH_COMPOSE_ENV" DSH_DATA_MODE "$DSH_DATA_MODE"
  file_env_set "$DSH_COMPOSE_ENV" DSH_DATA_DIR "$DSH_DATA_DIR"
  file_env_set "$DSH_COMPOSE_ENV" DSH_BROWSER_USE_ENABLED "1"
  file_env_set "$DSH_COMPOSE_ENV" DSH_ALWAYS_ON "0"
  file_env_set "$DSH_COMPOSE_ENV" DSH_ALWAYS_ON_CDN "1"
  file_env_set "$DSH_COMPOSE_ENV" DSH_WEB_RELAY_INTERFACE ""

  : > "$DSH_STATE_ENV"
  chmod 600 "$DSH_STATE_ENV"
  file_env_set "$DSH_STATE_ENV" DSH_STATE "installing"
  file_env_set "$DSH_STATE_ENV" DSH_SOURCE_COMMIT "$DSH_SOURCE_COMMIT"
  file_env_set "$DSH_STATE_ENV" DSH_INSTALLED_AT ""
  ok "初始配置已写入：$DSH_COMPOSE_ENV"
}

print_summary() {
  printf '\n'
  line() { printf '  %-14s %s\n' "$1" "$2"; }
  printf '%s================ DSH Easy Deploy 安装完成 ================%s\n' "$_C_GREEN" "$_C_RESET"
  line "访问地址：" "https://${DSH_PUBLIC_HOST}/"
  if [[ -n "${INSTALL_TOKEN_URL:-}" ]]; then
    line "登录链接：" "${INSTALL_TOKEN_URL}"
  else
    line "登录链接：" "https://${DSH_PUBLIC_HOST}/?token=<请运行: dshctl url --token>"
  fi
  line "网关用户名：" "${DSH_GATEWAY_USERNAME}"
  if [[ "$GATEWAY_PASSWORD_GENERATED" == "1" ]]; then
    line "网关密码：" "${GATEWAY_PASSWORD}   （仅显示一次，只保存 bcrypt 哈希）"
  else
    line "网关密码：" "（你刚才输入的密码）"
  fi
  line "工作区：" "$([[ "$DSH_DATA_MODE" == "local" ]] && printf '%s' "$DSH_DATA_DIR" || printf 'Docker 数据卷 %s_dsh-workspace' "$DSH_PROJECT_NAME")"
  line "安装目录：" "$DSH_BASE_DIR"
  line "备份目录：" "$DSH_BACKUP_DIR"
  printf '\n'
  printf '  后续步骤：\n'
  printf '    1. 打开上面的登录链接（浏览器会先要求输入网关用户名和密码）。\n'
  # shellcheck disable=SC2016 # backticks are literal text in this hint
  printf '    2. 如果没有显示登录链接，运行 `dshctl url --token` 获取 DSH 启动 Token。\n'
  # shellcheck disable=SC2016
  printf '    3. 用 `dshctl`（交互菜单）或 `dshctl status` 管理整个实例。\n'
  # shellcheck disable=SC2016
  printf '    4. 用 `dshctl backup` 创建本地备份，用 `dshctl migrate` 创建迁移包\n'
  # shellcheck disable=SC2016
  printf '       用于迁移到新服务器。\n\n'
}

# ---------------------------------------------------------------------------
# Install flow
# ---------------------------------------------------------------------------
run_install() {
  local preflight_ok=1

  mkdir -p "$DSH_BASE_DIR" "$DSH_LOG_DIR"
  LOG_FILE="$DSH_LOG_DIR/install-$(timestamp).log"
  exec > >(tee -a "$LOG_FILE") 2>&1
  trap on_exit EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  if [[ -f "$DSH_COMPOSE_ENV" && "$(manifest_state 2>/dev/null || true)" == "installed" ]]; then
    die "$DSH_BASE_DIR 已存在安装实例。请用 dshctl 管理，或先卸载。"
  fi

  # --- Automatic environment preparation -----------------------------------
  # Detects the real environment and only fills in what is missing. Existing
  # Docker is never removed/reinstalled; no prune is ever run.
  step "环境检查与自动准备"
  AUTOMATIC_INSTALL_FLAG=()
  if [[ "$OPT_NO_AUTO_INSTALL" == "1" ]]; then
    AUTOMATIC_INSTALL_FLAG=(--no-auto-install)
  fi
  bash "$SCRIPT_DIR/scripts/bootstrap.sh" deps "${AUTOMATIC_INSTALL_FLAG[@]}" || die "环境准备失败"

  # --- Steps 1-6: preflight (read-only) ------------------------------------
  step "[1/14] 系统检查"
  bash "$SCRIPT_DIR/scripts/preflight.sh" tools || preflight_ok=0
  bash "$SCRIPT_DIR/scripts/preflight.sh" os || preflight_ok=0
  bash "$SCRIPT_DIR/scripts/preflight.sh" arch || preflight_ok=0
  [[ "$preflight_ok" == "1" ]] || die "系统检查未通过"

  step "[2/14] Docker Engine 检查"
  bash "$SCRIPT_DIR/scripts/preflight.sh" docker || die "Docker 检查未通过（安装器不会安装或重装 Docker）"

  step "[3/14] Docker Compose 检查"
  bash "$SCRIPT_DIR/scripts/preflight.sh" compose || die "Docker Compose 检查未通过"
  # Refuse an existing project before network checks and interactive questions.
  # The project name is already known from defaults or --project-name.
  assert_compose_project_available "$DSH_PROJECT_NAME"

  step "[4/14] 磁盘空间检查"
  bash "$SCRIPT_DIR/scripts/preflight.sh" disk || die "磁盘可用空间不足"

  step "[5/14] 网络与下载源检查"
  if ! bash "$SCRIPT_DIR/scripts/preflight.sh" network; then
    warn "部分网络探测未通过"
    confirm "仍然继续？（需要手动准备源码包和镜像归档）" n || die "网络检查未通过"
  fi

  step "[6/14] Tailscale 检查"
  bash "$SCRIPT_DIR/scripts/preflight.sh" tailscale || die "Tailscale 检查未通过（私有 HTTPS 访问需要 Tailscale）"

  # --- Steps 7-10: interactive choices -------------------------------------
  collect_options

  # Repeat immediately before setup to catch containers created during the
  # remaining preflight and interactive prompts.
  assert_compose_project_available "$DSH_PROJECT_NAME"

  # --- Prepare install directories and manifest ----------------------------
  manifest_init "installing"
  ROLLBACK_ARMED=1

  local d
  for d in "$DSH_CONFIG_DIR" "$DSH_SOURCE_DIR" "$DSH_BACKUP_DIR"; do
    if [[ ! -d "$d" ]]; then
      mkdir -p "$d"
      manifest_add_path "$d"
    fi
  done
  # Snapshot pre-existing Docker resources before anything is created.
  manifest_snapshot_pre_existing
  mkdir -p "$DSH_LOG_DIR"
  install_runtime_copy "$DSH_APP_DIR"
  write_initial_config
  export DSH_PROJECT_NAME DSH_BASE_DIR DSH_CONFIG_DIR DSH_SOURCE_DIR DSH_LOG_DIR DSH_BACKUP_DIR

  # --- Download pinned upstream source -------------------------------------
  log "下载固定上游源码：${DSH_SOURCE_REPO}@${DSH_SOURCE_COMMIT}"
  if [[ -n "$SOURCE_TARBALL" ]]; then
    bash "$SCRIPT_DIR/scripts/download.sh" source --source-tarball "$SOURCE_TARBALL" || die "源码下载失败"
  else
    bash "$SCRIPT_DIR/scripts/download.sh" source || die "源码下载失败"
  fi
  file_env_set "$DSH_STATE_ENV" DSH_SOURCE_METHOD "$(cat "$DSH_CONFIG_DIR/source-method.txt" 2>/dev/null || echo unknown)"

  # --- Step 11: images ------------------------------------------------------
  step "[11/14] 拉取并校验镜像"
  if [[ -n "$IMAGE_ARCHIVE" ]]; then
    bash "$SCRIPT_DIR/scripts/image-pull.sh" dsh --archive "$IMAGE_ARCHIVE" || die "DSH 镜像准备失败"
  else
    bash "$SCRIPT_DIR/scripts/image-pull.sh" dsh || die "DSH 镜像准备失败"
  fi
  if [[ -n "$CADDY_ARCHIVE" ]]; then
    bash "$SCRIPT_DIR/scripts/image-pull.sh" caddy --archive "$CADDY_ARCHIVE" || die "Caddy 镜像准备失败"
  else
    bash "$SCRIPT_DIR/scripts/image-pull.sh" caddy || die "Caddy 镜像准备失败"
  fi

  local gateway_hash
  gateway_hash="$(bash "$SCRIPT_DIR/scripts/image-pull.sh" hash "$GATEWAY_PASSWORD")" || die "生成网关密码哈希失败"
  [[ "$gateway_hash" == \$2* ]] || die "密码哈希输出异常"
  file_env_set "$DSH_COMPOSE_ENV" DSH_GATEWAY_PASSWORD_HASH "$gateway_hash"

  # --- Step 12: deploy ------------------------------------------------------
  step "[12/14] 部署 DSH 服务"
  bash "$SCRIPT_DIR/scripts/deploy.sh" up || die "部署失败"

  # --- Step 13: healthcheck -------------------------------------------------
  step "[13/14] 健康与安全校验"
  bash "$SCRIPT_DIR/scripts/healthcheck.sh" all || die "健康检查未通过"

  # --- Step 14: commit and install management tool --------------------------
  step "[14/14] 安装管理工具"
  file_env_set "$DSH_STATE_ENV" DSH_STATE "installed"
  file_env_set "$DSH_STATE_ENV" DSH_INSTALLED_AT "$(now_iso)"
  manifest_set_state "installed"
  ROLLBACK_ARMED=0
  install_dshctl_symlink
  ok "已安装管理命令：/usr/local/bin/dshctl"

  # Try to surface the complete login URL (public URL + current DSH token)
  # so the first login is a single click after the browser Basic Auth prompt.
  INSTALL_TOKEN_URL="$(bash "$DSH_APP_DIR/dshctl" url --token 2>/dev/null | head -n1 || true)"

  print_summary
}

main() {
  parse_args "$@"
  if [[ "$ASSUME_YES" == "1" ]]; then
    export DSH_ASSUME_YES=1
  fi
  if [[ "$OPT_NO_AUTO_INSTALL" == "1" ]]; then
    export DSH_AUTO_INSTALL=0
  fi
  require_root
  load_defaults
  if [[ -n "$OPT_BASE_DIR" ]]; then
    DSH_BASE_DIR="$OPT_BASE_DIR"
  fi
  if [[ -n "$OPT_PROJECT_NAME" ]]; then
    DSH_PROJECT_NAME="$OPT_PROJECT_NAME"
  fi
  init_paths
  export DSH_BASE_DIR DSH_PROJECT_NAME

  if [[ -n "$RESTORE_PACKAGE" ]]; then
    run_restore_mode
    return 0
  fi
  run_install
}

main "$@"

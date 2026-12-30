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
      *) usage >&2; die "unknown argument: $1" ;;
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
    err "installation failed (exit $rc); rolling back resources created by this run"
    if ! bash "$SCRIPT_DIR/scripts/cleanup.sh" rollback-install; then
      err "automatic rollback reported errors; inspect logs in $DSH_LOG_DIR and manifest $DSH_MANIFEST"
    fi
  fi
  exit "$rc"
}

# ---------------------------------------------------------------------------
# Restore mode
# ---------------------------------------------------------------------------
run_restore_mode() {
  [[ -f "$RESTORE_PACKAGE" ]] || die "migration package not found: $RESTORE_PACKAGE"
  log "restore mode: $RESTORE_PACKAGE"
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

  step "[7/14] DSH pinned version"
  printf '  DSH software version : %s\n' "$DSH_VERSION"
  printf '  Image revision       : %s\n' "$DSH_IMAGE_VERSION"
  printf '  Upstream commit      : %s\n' "$DSH_SOURCE_COMMIT"
  printf '  Source repository    : %s\n' "$DSH_SOURCE_REPO"
  confirm "Continue with these pinned versions?" y || die "only the pinned version is supported by this release"

  step "[8/14] Data storage"
  if [[ -z "$OPT_DATA_MODE" ]]; then
    if [[ -n "$OPT_DATA_DIR" ]]; then
      DSH_DATA_MODE="local"
    elif [[ "${DSH_ASSUME_YES:-0}" == "1" ]] || ! have_tty; then
      DSH_DATA_MODE="volume"
    else
      printf '  1) Docker Volume (recommended)\n  2) Local directory\n'
      case "$(prompt_value 'Choose workspace storage' '1')" in
        2) DSH_DATA_MODE="local" ;;
        *) DSH_DATA_MODE="volume" ;;
      esac
    fi
  else
    DSH_DATA_MODE="$OPT_DATA_MODE"
  fi
  case "$DSH_DATA_MODE" in
    volume|local) ;;
    *) die "invalid --data-mode: $DSH_DATA_MODE (use volume or local)" ;;
  esac
  DSH_DATA_DIR=""
  if [[ "$DSH_DATA_MODE" == "local" ]]; then
    DSH_DATA_DIR="$OPT_DATA_DIR"
    if [[ -z "$DSH_DATA_DIR" ]]; then
      DSH_DATA_DIR="$(prompt_value 'Host workspace directory' "$DSH_BASE_DIR/data/workspace")"
    fi
    [[ "$DSH_DATA_DIR" == /* ]] || die "workspace directory must be an absolute path"
    if [[ ! -d "$DSH_DATA_DIR" ]]; then
      mkdir -p "$DSH_DATA_DIR"
      chown 1000:1000 "$DSH_DATA_DIR"
      ok "created workspace directory: $DSH_DATA_DIR (uid/gid 1000)"
    else
      local owner
      owner="$(stat -c '%u' "$DSH_DATA_DIR")"
      if [[ "$owner" != "1000" ]]; then
        warn "existing workspace directory $DSH_DATA_DIR is owned by uid $owner; the container runs as node (1000)"
        if confirm "chown $DSH_DATA_DIR to 1000:1000?" n; then
          chown 1000:1000 "$DSH_DATA_DIR"
        else
          warn "continuing without chown; DSH may not be able to write to the workspace"
        fi
      fi
    fi
    ok "workspace mode: local directory ($DSH_DATA_DIR)"
  else
    ok "workspace mode: Docker Volume (project-prefixed)"
  fi

  step "[9/14] Access method — Tailscale VPN (private HTTPS)"
  if [[ -z "${DSH_PUBLIC_HOST:-}" ]]; then
    detected_host="$(tailscale status --json 2>/dev/null | jq -r '.Self.DNSName // empty' | sed 's/\.$//')"
    if [[ -n "$OPT_PUBLIC_HOST" ]]; then
      DSH_PUBLIC_HOST="$OPT_PUBLIC_HOST"
    else
      DSH_PUBLIC_HOST="$detected_host"
      if [[ -z "$DSH_PUBLIC_HOST" ]]; then
        have_tty || die "no Tailscale MagicDNS name detected; enable MagicDNS + HTTPS in Tailscale or pass --public-host"
        DSH_PUBLIC_HOST="$(prompt_value 'Tailscale MagicDNS name (e.g. host.tailnet.ts.net)')"
      fi
    fi
  fi
  [[ -n "$DSH_PUBLIC_HOST" ]] || die "cannot determine Tailscale MagicDNS name; pass --public-host"
  if [[ "$DSH_PUBLIC_HOST" == *"://"* || "$DSH_PUBLIC_HOST" == */* || "$DSH_PUBLIC_HOST" == *:* ]]; then
    die "public host must be a bare hostname (no scheme, path or port): $DSH_PUBLIC_HOST"
  fi
  if [[ -z "$OPT_PUBLIC_HOST" ]] && have_tty && ! confirm "Expose via https://${DSH_PUBLIC_HOST}/ (Tailscale Serve)?" y; then
    DSH_PUBLIC_HOST="$(prompt_value 'Tailscale MagicDNS name' "$DSH_PUBLIC_HOST")"
  fi
  ok "public host: https://${DSH_PUBLIC_HOST}/"

  step "[10/14] Gateway authentication (Caddy Basic Auth)"
  if [[ -z "$OPT_GATEWAY_USER" && "${DSH_ASSUME_YES:-0}" != "1" ]] && have_tty; then
    DSH_GATEWAY_USERNAME="$(prompt_value 'Gateway username' "${DSH_GATEWAY_USERNAME_DEFAULT:-dsh}")"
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
        first="$(tty_prompt_secret 'Gateway password (min 8 chars, empty to generate): ')"
        if [[ -z "$first" ]]; then
          GATEWAY_PASSWORD="$(random_password)"
          GATEWAY_PASSWORD_GENERATED=1
          break
        fi
        if [[ "${#first}" -lt 8 ]]; then
          warn "password must be at least 8 characters"
          continue
        fi
        second="$(tty_prompt_secret 'Repeat gateway password: ')"
        if [[ "$first" == "$second" ]]; then
          GATEWAY_PASSWORD="$first"
          break
        fi
        warn "passwords did not match"
      done
    fi
  fi
  [[ "${#GATEWAY_PASSWORD}" -ge 8 ]] || die "gateway password must be at least 8 characters"
  ok "gateway username: ${DSH_GATEWAY_USERNAME}"

  if have_tty; then
    confirm "Start installation now?" y || die "installation cancelled"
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
  ok "initial configuration written: $DSH_COMPOSE_ENV"
}

print_summary() {
  printf '\n'
  line() { printf '  %-16s %s\n' "$1" "$2"; }
  printf '%s================ DSH Easy Deploy installed ================%s\n' "$_C_GREEN" "$_C_RESET"
  line "URL:" "https://${DSH_PUBLIC_HOST}/"
  if [[ -n "${INSTALL_TOKEN_URL:-}" ]]; then
    line "Login URL:" "${INSTALL_TOKEN_URL}"
  else
    line "Login URL:" "https://${DSH_PUBLIC_HOST}/?token=<run: dshctl url --token>"
  fi
  line "Gateway user:" "${DSH_GATEWAY_USERNAME}"
  if [[ "$GATEWAY_PASSWORD_GENERATED" == "1" ]]; then
    line "Gateway pass:" "${GATEWAY_PASSWORD}   (shown once; only the bcrypt hash is stored)"
  else
    line "Gateway pass:" "(the password you entered)"
  fi
  line "Workspace:" "$([[ "$DSH_DATA_MODE" == "local" ]] && printf '%s' "$DSH_DATA_DIR" || printf 'Docker volume %s_dsh-workspace' "$DSH_PROJECT_NAME")"
  line "Base dir:" "$DSH_BASE_DIR"
  line "Backups:" "$DSH_BACKUP_DIR"
  printf '\n'
  printf '  Next steps:\n'
  printf '    1. Open the Login URL above (browser asks for the gateway credentials first).\n'
  # shellcheck disable=SC2016 # backticks are literal text in this hint
  printf '    2. If no token link was shown, run `dshctl url --token` for the DSH launch token.\n'
  # shellcheck disable=SC2016
  printf '    3. Manage everything with `dshctl` (menu) or `dshctl status`.\n'
  # shellcheck disable=SC2016
  printf '    4. Create a local backup with `dshctl backup`, a migration package\n'
  # shellcheck disable=SC2016
  printf '       with `dshctl migrate`.\n\n'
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
    die "an installation already exists at $DSH_BASE_DIR. Use dshctl to manage it, or uninstall first."
  fi

  # --- Automatic environment preparation -----------------------------------
  # Detects the real environment and only fills in what is missing. Existing
  # Docker is never removed/reinstalled; no prune is ever run.
  step "Environment check and automatic preparation"
  AUTOMATIC_INSTALL_FLAG=()
  if [[ "$OPT_NO_AUTO_INSTALL" == "1" ]]; then
    AUTOMATIC_INSTALL_FLAG=(--no-auto-install)
  fi
  bash "$SCRIPT_DIR/scripts/bootstrap.sh" deps "${AUTOMATIC_INSTALL_FLAG[@]}" || die "environment preparation failed"

  # --- Steps 1-6: preflight (read-only) ------------------------------------
  step "[1/14] System check"
  bash "$SCRIPT_DIR/scripts/preflight.sh" tools || preflight_ok=0
  bash "$SCRIPT_DIR/scripts/preflight.sh" os || preflight_ok=0
  bash "$SCRIPT_DIR/scripts/preflight.sh" arch || preflight_ok=0
  [[ "$preflight_ok" == "1" ]] || die "system check failed"

  step "[2/14] Docker Engine check"
  bash "$SCRIPT_DIR/scripts/preflight.sh" docker || die "Docker check failed (the installer never installs or reinstalls Docker)"

  step "[3/14] Docker Compose check"
  bash "$SCRIPT_DIR/scripts/preflight.sh" compose || die "Docker Compose V2 check failed"

  step "[4/14] Disk space check"
  bash "$SCRIPT_DIR/scripts/preflight.sh" disk || die "not enough free disk space"

  step "[5/14] Network and download source check"
  if ! bash "$SCRIPT_DIR/scripts/preflight.sh" network; then
    warn "one or more network probes failed"
    confirm "Continue anyway (requires manual source and image archives)?" n || die "network check failed"
  fi

  step "[6/14] Tailscale check"
  bash "$SCRIPT_DIR/scripts/preflight.sh" tailscale || die "Tailscale check failed (required for private HTTPS access)"

  # --- Steps 7-10: interactive choices -------------------------------------
  collect_options

  # --- Prepare install directories and manifest ----------------------------
  if [[ -n "$(docker ps -aq --filter "label=com.docker.compose.project=${DSH_PROJECT_NAME}" 2>/dev/null)" ]]; then
    die "Docker Compose project '${DSH_PROJECT_NAME}' already has containers. Choose a different --project-name or remove that project manually; this installer will not touch it."
  fi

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
  log "downloading pinned upstream source: ${DSH_SOURCE_REPO}@${DSH_SOURCE_COMMIT}"
  if [[ -n "$SOURCE_TARBALL" ]]; then
    bash "$SCRIPT_DIR/scripts/download.sh" source --source-tarball "$SOURCE_TARBALL" || die "source download failed"
  else
    bash "$SCRIPT_DIR/scripts/download.sh" source || die "source download failed"
  fi
  file_env_set "$DSH_STATE_ENV" DSH_SOURCE_METHOD "$(cat "$DSH_CONFIG_DIR/source-method.txt" 2>/dev/null || echo unknown)"

  # --- Step 11: images ------------------------------------------------------
  step "[11/14] Pull and verify images"
  if [[ -n "$IMAGE_ARCHIVE" ]]; then
    bash "$SCRIPT_DIR/scripts/image-pull.sh" dsh --archive "$IMAGE_ARCHIVE" || die "DSH image setup failed"
  else
    bash "$SCRIPT_DIR/scripts/image-pull.sh" dsh || die "DSH image setup failed"
  fi
  if [[ -n "$CADDY_ARCHIVE" ]]; then
    bash "$SCRIPT_DIR/scripts/image-pull.sh" caddy --archive "$CADDY_ARCHIVE" || die "Caddy image setup failed"
  else
    bash "$SCRIPT_DIR/scripts/image-pull.sh" caddy || die "Caddy image setup failed"
  fi

  local gateway_hash
  gateway_hash="$(bash "$SCRIPT_DIR/scripts/image-pull.sh" hash "$GATEWAY_PASSWORD")" || die "failed to hash gateway password"
  [[ "$gateway_hash" == \$2* ]] || die "unexpected password hash output"
  file_env_set "$DSH_COMPOSE_ENV" DSH_GATEWAY_PASSWORD_HASH "$gateway_hash"

  # --- Step 12: deploy ------------------------------------------------------
  step "[12/14] Deploy DSH stack"
  bash "$SCRIPT_DIR/scripts/deploy.sh" up || die "deployment failed"

  # --- Step 13: healthcheck -------------------------------------------------
  step "[13/14] Health and security verification"
  bash "$SCRIPT_DIR/scripts/healthcheck.sh" all || die "health check failed"

  # --- Step 14: commit and install management tool --------------------------
  step "[14/14] Install management tool"
  file_env_set "$DSH_STATE_ENV" DSH_STATE "installed"
  file_env_set "$DSH_STATE_ENV" DSH_INSTALLED_AT "$(now_iso)"
  manifest_set_state "installed"
  ROLLBACK_ARMED=0
  install_dshctl_symlink
  ok "dshctl installed at /usr/local/bin/dshctl"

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

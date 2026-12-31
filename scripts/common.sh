#!/usr/bin/env bash
# shellcheck shell=bash
# Shared library for dsh-tailnet-deploy. Source this file; do not execute it.

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  echo "scripts/common.sh is a library and must be sourced" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# Paths and constants
# ---------------------------------------------------------------------------
DSH_APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
: "${DSH_DEFAULTS_FILE:=$DSH_APP_DIR/config/defaults.env}"
DSH_MANAGED_LABEL="com.example.dsh.managed"
DSH_MANAGED_VALUE="true"

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  _C_RESET=$'\033[0m'; _C_DIM=$'\033[2m'; _C_GREEN=$'\033[32m'
  _C_YELLOW=$'\033[33m'; _C_RED=$'\033[31m'; _C_BLUE=$'\033[34m'
else
  _C_RESET=""; _C_DIM=""; _C_GREEN=""; _C_YELLOW=""; _C_RED=""; _C_BLUE=""
fi

log()  { printf '%s[%s]%s %s\n' "$_C_DIM" "$(date +%H:%M:%S)" "$_C_RESET" "$*"; }
ok()   { printf '%s[ OK ]%s %s\n' "$_C_GREEN" "$_C_RESET" "$*"; }
warn() { printf '%s[WARN]%s %s\n' "$_C_YELLOW" "$_C_RESET" "$*" >&2; }
err()  { printf '%s[FAIL]%s %s\n' "$_C_RED" "$_C_RESET" "$*" >&2; }
die()  { err "$*"; exit 1; }
step() { printf '\n%s==> %s%s\n' "$_C_BLUE" "$*" "$_C_RESET"; }

# ---------------------------------------------------------------------------
# Generic helpers
# ---------------------------------------------------------------------------
now_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }
timestamp() { date +%Y%m%d-%H%M%S; }

have_cmd() { command -v "$1" >/dev/null 2>&1; }
need_cmd() { have_cmd "$1" || die "缺少必需命令：$1"; }

assert_compose_project_available() {
  local project="$1" containers
  if ! containers="$(docker ps -aq --filter "label=com.docker.compose.project=${project}" 2>/dev/null)"; then
    die "无法检查 Docker Compose 项目 '${project}' 是否已有容器；为避免覆盖，安装已停止。"
  fi
  if [[ -n "$containers" ]]; then
    die "Docker Compose 项目 '${project}' 已存在容器。请换一个 --project-name，或手动清理该项目；本安装器不会触碰它。"
  fi
}

require_root() {
  [[ "${EUID:-$(id -u)}" -eq 0 ]] || die "该命令必须以 root 身份运行"
}

DSH_TTY_DEVICE="${DSH_TTY_DEVICE:-/dev/tty}"

# True when the controlling terminal can be opened for prompts. Needed
# because `curl ... | bash` (self-extracting installer) consumes stdin for the
# script itself, so interactive questions must come from /dev/tty.
have_tty() {
  ( : < "$DSH_TTY_DEVICE" ) 2>/dev/null
}

# Strip carriage returns and surrounding whitespace from an answer. Terminals
# (and Windows/CRLF SSH clients) may deliver "y\r" or "\r" for Enter, which
# would otherwise fail a ^[Yy]$ match while still counting as non-empty.
_clean_answer() {
  local a="$1"
  a="${a//$'\r'/}"
  a="${a#"${a%%[![:space:]]*}"}"
  a="${a%"${a##*[![:space:]]}"}"
  printf '%s' "$a"
}

# Read one visible answer from the controlling terminal.
tty_prompt() {
  local prompt="$1" answer=""
  read -r -p "$prompt" answer < "$DSH_TTY_DEVICE" || true
  _clean_answer "$answer"
}

# Read one hidden answer (no echo) from the controlling terminal.
tty_prompt_secret() {
  local prompt="$1" answer=""
  read -r -s -p "$prompt" answer < "$DSH_TTY_DEVICE" || true
  printf '\n' >&2
  _clean_answer "$answer"
}

confirm() {
  local prompt="$1" default="${2:-n}" answer
  if [[ "${DSH_ASSUME_YES:-0}" == "1" ]]; then
    return 0
  fi
  if ! have_tty; then
    warn "$prompt（没有可用终端，按否处理）"
    return 1
  fi
  if [[ "$default" == "y" ]]; then
    answer="$(tty_prompt "$prompt [Y/n]: ")"
    answer="${answer:-y}"
  else
    answer="$(tty_prompt "$prompt [y/N]: ")"
    answer="${answer:-n}"
  fi
  [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]
}

prompt_value() {
  local prompt="$1" default="${2:-}" answer
  if [[ -n "$default" ]]; then
    answer="$(tty_prompt "$prompt [$default]: ")"
    printf '%s' "${answer:-$default}"
  else
    printf '%s' "$(tty_prompt "$prompt: ")"
  fi
}

prompt_secret() {
  local prompt="$1" first second
  while true; do
    first="$(tty_prompt_secret "$prompt: ")"
    [[ -n "$first" ]] || { warn "输入值不能为空"; continue; }
    second="$(tty_prompt_secret "$prompt (again): ")"
    if [[ "$first" == "$second" ]]; then
      printf '%s' "$first"
      return 0
    fi
    warn "两次输入不一致，请重试"
  done
}

# ---------------------------------------------------------------------------
# Configuration loading and runtime paths
# ---------------------------------------------------------------------------
load_defaults() {
  [[ -f "$DSH_DEFAULTS_FILE" ]] || die "缺少默认配置文件：$DSH_DEFAULTS_FILE"
  set -a
  # shellcheck disable=SC1090
  source "$DSH_DEFAULTS_FILE"
  set +a
}

init_paths() {
  # When dshctl runs from an installed copy (<base>/app/dshctl) without an
  # explicit DSH_BASE_DIR, derive the base directory from the app location.
  if [[ -z "${DSH_BASE_DIR:-}" && "$DSH_APP_DIR" == */app ]]; then
    local candidate
    candidate="$(dirname "$DSH_APP_DIR")"
    if [[ -f "$candidate/config/compose.env" || -f "$candidate/install-manifest.json" ]]; then
      DSH_BASE_DIR="$candidate"
    fi
  fi
  DSH_BASE_DIR="${DSH_BASE_DIR:-${DSH_BASE_DIR_DEFAULT:-/opt/dsh-tailnet-deploy}}"
  export DSH_BASE_DIR
  DSH_CONFIG_DIR="$DSH_BASE_DIR/config"
  DSH_SOURCE_DIR="$DSH_BASE_DIR/upstream"
  DSH_LOG_DIR="$DSH_BASE_DIR/logs"
  DSH_BACKUP_DIR="$DSH_BASE_DIR/backups"
  DSH_COMPOSE_ENV="$DSH_CONFIG_DIR/compose.env"
  DSH_STATE_ENV="$DSH_CONFIG_DIR/state.env"
  DSH_CADDYFILE="$DSH_CONFIG_DIR/Caddyfile"
  DSH_MANIFEST="$DSH_BASE_DIR/install-manifest.json"
  DSH_PRE_SNAPSHOT="$DSH_CONFIG_DIR/pre-install-snapshot.json"
  export DSH_CONFIG_DIR DSH_SOURCE_DIR DSH_LOG_DIR DSH_BACKUP_DIR
  export DSH_COMPOSE_ENV DSH_STATE_ENV DSH_CADDYFILE DSH_MANIFEST
}

# Load the deployed instance configuration into the environment.
load_deploy_env() {
  [[ -f "$DSH_COMPOSE_ENV" ]] || die "尚未安装：缺少 $DSH_COMPOSE_ENV"
  set -a
  # shellcheck disable=SC1090
  source "$DSH_COMPOSE_ENV"
  if [[ -f "$DSH_STATE_ENV" ]]; then
    # shellcheck disable=SC1090
    source "$DSH_STATE_ENV"
  fi
  set +a
}

# Write or replace KEY='value' in an env file. Values are stored single-quoted,
# which keeps bcrypt `$` characters literal for both bash and Compose .env.
file_env_set() {
  local file="$1" key="$2" value="$3" tmp
  [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || die "非法的环境变量名：$key"
  if [[ "$value" == *"'"* || "$value" == *$'\n'* ]]; then
    die "$key 的值包含不支持的引号或换行"
  fi
  mkdir -p "$(dirname "$file")"
  [[ -f "$file" ]] || : > "$file"
  tmp="$(mktemp)"
  awk -v k="$key" 'index($0, k"=") != 1' "$file" > "$tmp"
  printf "%s='%s'\n" "$key" "$value" >> "$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$file"
}

file_env_get() {
  local file="$1" key="$2"
  [[ -f "$file" ]] || return 0
  (
    set +eu
    # shellcheck disable=SC1090
    source "$file" >/dev/null 2>&1 || exit 0
    printf '%s' "${!key-}"
  )
}

# Copy a key from a source env file into a destination env file.
file_env_copy_key() {
  local src="$1" dst="$2" key="$3" val
  val="$(file_env_get "$src" "$key")"
  [[ -n "$val" ]] || return 0
  file_env_set "$dst" "$key" "$val"
}

# ---------------------------------------------------------------------------
# Compose wrapper
# ---------------------------------------------------------------------------
dsh_compose() {
  docker compose \
    --project-name "${DSH_PROJECT_NAME:-dsh}" \
    --project-directory "$DSH_SOURCE_DIR" \
    --env-file "$DSH_COMPOSE_ENV" \
    -f "$DSH_SOURCE_DIR/compose.yaml" \
    -f "$DSH_APP_DIR/templates/compose/compose.vpn.yaml" \
    "$@"
}

# Actual Docker volume names (project-prefixed) referenced by the merged config.
compose_volume_names() {
  local project="${DSH_PROJECT_NAME:-dsh}"
  dsh_compose config --format json 2>/dev/null \
    | jq -r --arg p "$project" '
        (.volumes // {}) | to_entries[] | (.value.name // ($p + "_" + .key))
      ' | sort -u
}

compose_container_id() {
  dsh_compose ps -q "$1" 2>/dev/null | head -n1
}

# ---------------------------------------------------------------------------
# Host port helpers
# ---------------------------------------------------------------------------
# Validate a decimal TCP port before using it in arithmetic or a socket probe.
valid_host_port() {
  local port="${1:-}"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] || return 1
  (( 10#$port >= 1 && 10#$port <= 65535 ))
}

# True when something is already bound to <port> on the host. Prefers ss
# (Linux); falls back to a TCP connect probe via bash /dev/tcp so it still
# works on systems without ss (and matches what Docker's port binding sees).
port_in_use() {
  local port="$1" listeners
  if have_cmd ss; then
    listeners="$(ss -ltnH 2>/dev/null | awk '{print $4}' | grep -E "[:.]${port}$" || true)"
    [[ -n "$listeners" ]]
    return
  fi
  (exec 3<>"/dev/tcp/127.0.0.1/${port}") 2>/dev/null && { exec 3>&- 2>/dev/null || true; return 0; }
  return 1
}

port_is_reserved() {
  local wanted="$1" candidate
  shift
  for candidate in "$@"; do
    [[ "$candidate" == "$wanted" ]] && return 0
  done
  return 1
}

# True when a running, managed container in this Compose project owns <port>.
# During updates, its existing host binding is expected and must not trigger a
# new port selection. Unmanaged containers never receive this exception.
dsh_owns_host_port() {
  local port="$1" svc cid bindings
  have_cmd docker && have_cmd jq || return 1
  for svc in deepseek-harness vpn-gateway; do
    cid="$(compose_container_id "$svc" || true)"
    [[ -n "$cid" ]] || continue
    container_is_managed "$cid" || continue
    bindings="$(docker inspect --format '{{json .HostConfig.PortBindings}}' "$cid" 2>/dev/null)" || continue
    if jq -e --arg p "$port" '[.[]? | .[]? | .HostPort] | index($p) != null' <<<"$bindings" >/dev/null 2>&1; then
      return 0
    fi
  done
  return 1
}

port_is_in_use_by_other() {
  local port="$1"
  port_in_use "$port" || return 1
  dsh_owns_host_port "$port" && return 1
  return 0
}

# Find the first free loopback port starting at <start>, skipping <used...>.
find_free_port() {
  local start="${1:-}" p used candidate limit
  shift || true
  valid_host_port "$start" || return 1
  p="$((10#$start))"
  limit=$((p + 200))
  (( limit <= 65535 )) || limit=65535
  while (( p <= limit )); do
    used=0
    for candidate in "$@"; do
      [[ "$p" == "$candidate" ]] && used=1
    done
    if [[ "$used" == "0" ]] && ! port_in_use "$p"; then
      printf '%s' "$p"
      return 0
    fi
    p=$((p + 1))
  done
  return 1
}

# If a host port needed by the stack is already occupied (by another service
# or another DSH endpoint), pick the next free loopback port and persist it
# into compose.env. DSH_PORT is canonical because the upstream Compose file
# uses it for the Web mapping; DSH_WEB_PORT remains a synchronized alias for
# healthchecks and older configs. Set DSH_PORT_AUTO=0 to disable avoidance.
ensure_free_ports() {
  local web desktop gateway new old_web_port old_web_alias old_desktop old_gateway port
  local -a reserved=()

  web="${DSH_PORT:-${DSH_WEB_PORT:-3080}}"
  desktop="${DSH_DESKTOP_PORT:-6080}"
  gateway="${DSH_GATEWAY_PORT:-8080}"
  for port in "$web" "$desktop" "$gateway"; do
    valid_host_port "$port" || die "无效的宿主机端口：$port（必须是 1–65535 的整数）"
  done
  web="$((10#$web))"
  desktop="$((10#$desktop))"
  gateway="$((10#$gateway))"

  if [[ "${DSH_PORT_AUTO:-1}" != "1" ]]; then
    return 0
  fi

  old_web_port="${DSH_PORT:-}"
  old_web_alias="${DSH_WEB_PORT:-}"
  old_desktop="${DSH_DESKTOP_PORT:-}"
  old_gateway="${DSH_GATEWAY_PORT:-}"

  if port_is_in_use_by_other "$web" || port_is_reserved "$web" "${reserved[@]}"; then
    (( web < 65535 )) || die "找不到可用的 Web 端口（端口范围已到 65535）"
    new="$(find_free_port "$((web + 1))" "${reserved[@]}")" || die "找不到可用的 Web 端口（尝试过 $web+）"
    warn "端口 $web 已被占用，DSH Web 改用 $new"
    web="$new"
  fi
  reserved+=("$web")

  if port_is_in_use_by_other "$desktop" || port_is_reserved "$desktop" "${reserved[@]}"; then
    (( desktop < 65535 )) || die "找不到可用的 noVNC 端口（端口范围已到 65535）"
    new="$(find_free_port "$((desktop + 1))" "${reserved[@]}")" || die "找不到可用的 noVNC 端口（尝试过 $desktop+）"
    warn "端口 $desktop 已被占用，noVNC 改用 $new"
    desktop="$new"
  fi
  reserved+=("$desktop")

  if port_is_in_use_by_other "$gateway" || port_is_reserved "$gateway" "${reserved[@]}"; then
    (( gateway < 65535 )) || die "找不到可用的网关端口（端口范围已到 65535）"
    new="$(find_free_port "$((gateway + 1))" "${reserved[@]}")" || die "找不到可用的网关端口（尝试过 $gateway+）"
    warn "端口 $gateway 已被占用，Caddy 网关改用 $new"
    gateway="$new"
  fi

  DSH_PORT="$web"
  DSH_WEB_PORT="$web"
  DSH_DESKTOP_PORT="$desktop"
  DSH_GATEWAY_PORT="$gateway"
  [[ "$old_web_port" == "$web" ]] || file_env_set "$DSH_COMPOSE_ENV" DSH_PORT "$web"
  [[ "$old_web_alias" == "$web" ]] || file_env_set "$DSH_COMPOSE_ENV" DSH_WEB_PORT "$web"
  [[ "$old_desktop" == "$desktop" ]] || file_env_set "$DSH_COMPOSE_ENV" DSH_DESKTOP_PORT "$desktop"
  [[ "$old_gateway" == "$gateway" ]] || file_env_set "$DSH_COMPOSE_ENV" DSH_GATEWAY_PORT "$gateway"
}

# Emit "logical_key<TAB>actual_volume_name" for every named volume in the
# merged Compose configuration (resolved dynamically, never hard-coded).
compose_volume_pairs() {
  local project="${DSH_PROJECT_NAME:-dsh}"
  dsh_compose config --format json 2>/dev/null \
    | jq -r --arg p "$project" '
        (.volumes // {}) | to_entries[]
        | [.key, (.value.name // ($p + "_" + .key))] | @tsv
      '
}

# ---------------------------------------------------------------------------
# Docker resource helpers
# ---------------------------------------------------------------------------
docker_ok() { have_cmd docker && docker info >/dev/null 2>&1; }

helper_image() {
  printf '%s:%s' "${DSH_IMAGE_REPOSITORY:-docker.io/runzhliu/deepseek-harness}" \
    "${DSH_IMAGE_VERSION:-0.4.0-rc.1-r2}"
}

# Archive a named volume to <outfile> using the already-present DSH image.
# Runs as root with --numeric-owner so UID/GID 1000, ACLs and xattrs that tar
# supports are preserved; no extra image needs to be pulled.
archive_volume() {
  local vol="$1" out="$2" dir base
  dir="$(dirname "$out")"; base="$(basename "$out")"
  mkdir -p "$dir"
  docker run --rm --network none --user 0:0 --entrypoint tar \
    -v "$vol:/src:ro" -v "$dir:/out" \
    "$(helper_image)" -C /src --numeric-owner -czf "/out/$base" .
}

restore_volume_archive() {
  local vol="$1" tarfile="$2" dir base
  dir="$(dirname "$tarfile")"; base="$(basename "$tarfile")"
  docker run --rm --network none --user 0:0 --entrypoint tar \
    -v "$vol:/dst" -v "$dir:/in:ro" \
    "$(helper_image)" -C /dst --numeric-owner -xzf "/in/$base"
}

volume_is_empty() {
  local mp
  mp="$(docker volume inspect --format '{{.Mountpoint}}' "$1" 2>/dev/null)" || return 1
  [[ -d "$mp" ]] || return 1
  [[ -z "$(find "$mp" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]
}

volume_has_managed_label() {
  local val
  val="$(docker volume inspect --format "{{index .Labels \"$DSH_MANAGED_LABEL\"}}" "$1" 2>/dev/null | tr -d '\r')" || return 1
  [[ "$val" == "$DSH_MANAGED_VALUE" ]]
}

container_is_managed() {
  local val
  val="$(docker inspect --format "{{index .Config.Labels \"$DSH_MANAGED_LABEL\"}}" "$1" 2>/dev/null | tr -d '\r')" || return 1
  [[ "$val" == "$DSH_MANAGED_VALUE" ]]
}

# ---------------------------------------------------------------------------
# Install manifest — the precise list of resources this installer created.
# Nothing outside this file's `created` section is ever deleted by our tools.
# ---------------------------------------------------------------------------
manifest_exists() { [[ -f "$DSH_MANIFEST" ]]; }

manifest_update() {
  local filter="$1"; shift
  local tmp
  tmp="$(mktemp)"
  if jq "$@" "$filter" "$DSH_MANIFEST" > "$tmp"; then
    chmod 600 "$tmp"
    mv "$tmp" "$DSH_MANIFEST"
  else
    rm -f "$tmp"
    err "更新 manifest 失败：$DSH_MANIFEST"
    return 1
  fi
}

manifest_init() {
  local state="${1:-installing}" project="${DSH_PROJECT_NAME:-dsh}" install_id
  install_id="$(cat /proc/sys/kernel/random/uuid 2>/dev/null || date +%s%N)"
  mkdir -p "$(dirname "$DSH_MANIFEST")"
  jq -n --arg id "$install_id" --arg project "$project" --arg state "$state" \
        --arg created_at "$(now_iso)" '{
      schema: 1,
      install_id: $id,
      project_name: $project,
      state: $state,
      created_at: $created_at,
      created: {containers: [], networks: [], volumes: [], paths: []},
      pre_existing: {containers: [], networks: [], volumes: [], project_resources: false}
    }' > "$DSH_MANIFEST"
  chmod 600 "$DSH_MANIFEST"
}

manifest_state() { jq -r '.state // empty' "$DSH_MANIFEST" 2>/dev/null; }
# shellcheck disable=SC2016 # jq expressions use $vars intentionally
manifest_set_state() { manifest_update '.state = $v' --arg v "$1"; }

manifest_add_resource() { # kind name [id]
  local kind="$1" name="$2" id="${3:-}"
  # shellcheck disable=SC2016 # jq filter, not shell expansion
  manifest_update '
    .created[$k] = ((.created[$k] // []) | map(select(.name != $n)) + [{"name": $n, "id": $i}])
  ' --arg k "$kind" --arg n "$name" --arg i "$id"
}

manifest_has_resource() { # kind name
  local n
  n="$(jq -r --arg k "$1" --arg n "$2" \
    '(.created[$k] // []) | map(select(.name == $n)) | length' "$DSH_MANIFEST" 2>/dev/null || echo 0)"
  [[ "$n" != "0" ]]
}

manifest_list_resources() { # kind
  jq -r --arg k "$1" '(.created[$k] // []) | .[].name' "$DSH_MANIFEST" 2>/dev/null | tr -d '\r'
}

manifest_add_path() { # path
  # shellcheck disable=SC2016 # jq filter, not shell expansion
  manifest_update '.created.paths = (((.created.paths // []) + [$p]) | unique)' --arg p "$1"
}

manifest_pre_existed() { # kind name
  jq -e --arg k "$1" --arg n "$2" \
    '((.pre_existing[$k] // []) | map(select(.name == $n)) | length) > 0' \
    "$DSH_MANIFEST" >/dev/null 2>&1
}

# Copy this project into $DSH_BASE_DIR/app so dshctl keeps working after the
# installer checkout is removed or moved. No-op when already running in place.
install_runtime_copy() {
  local src="${1:-$DSH_APP_DIR}" dst existed=0
  dst="$(realpath -m "$DSH_BASE_DIR/app")"
  if [[ "$(realpath -m "$src")" == "$dst" ]]; then
    return 0
  fi
  [[ -d "$dst" ]] && existed=1
  mkdir -p "$dst"
  cp -a "$src/install.sh" "$src/uninstall.sh" "$src/dshctl" "$src/scripts" "$src/templates" "$src/config" "$dst/"
  chmod +x "$dst/install.sh" "$dst/uninstall.sh" "$dst/dshctl" "$dst/scripts/"*.sh
  if [[ "$existed" == "0" && -f "${DSH_MANIFEST:-}" ]]; then
    manifest_add_path "$dst" || true
  fi
}

install_dshctl_symlink() {
  chmod +x "$DSH_BASE_DIR/app/dshctl"
  ln -sfn "$DSH_BASE_DIR/app/dshctl" /usr/local/bin/dshctl
}

# Snapshot everything Docker knows before we create anything.
manifest_snapshot_pre_existing() {
  local containers networks volumes project="${DSH_PROJECT_NAME:-dsh}" project_res=false
  containers="$(docker ps -a --no-trunc --format '{"id":"{{.ID}}","name":"{{.Names}}"}' | jq -s '.' 2>/dev/null || echo '[]')"
  networks="$(docker network ls --no-trunc --format '{"id":"{{.ID}}","name":"{{.Name}}"}' | jq -s '.' 2>/dev/null || echo '[]')"
  volumes="$(docker volume ls --format '{"id":"","name":"{{.Name}}"}' | jq -s '.' 2>/dev/null || echo '[]')"
  if docker ps -aq --filter "label=com.docker.compose.project=${project}" 2>/dev/null | grep -q .; then
    project_res=true
  fi
  # shellcheck disable=SC2016 # jq filter, not shell expansion
  manifest_update '.pre_existing = {containers: $c, networks: $n, volumes: $v, project_resources: $pr}' \
    --argjson c "$containers" --argjson n "$networks" --argjson v "$volumes" --argjson pr "$project_res"
  jq -n --argjson c "$containers" --argjson n "$networks" --argjson v "$volumes" \
    --arg at "$(now_iso)" '{captured_at: $at, containers: $c, networks: $n, volumes: $v}' \
    > "$DSH_PRE_SNAPSHOT" 2>/dev/null || true
}

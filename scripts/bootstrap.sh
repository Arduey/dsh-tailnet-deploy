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
    err "cannot read $OS_RELEASE_FILE; this installer supports Debian 13 (trixie) only"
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
      warn "unsupported OS (${OS_ID:-unknown} ${OS_VERSION_ID:-unknown}); continuing because DSH_ALLOW_UNSUPPORTED_OS=1"
    else
      err "unsupported OS: ${OS_ID:-unknown} ${OS_VERSION_ID:-unknown}; target is Debian 13 (trixie). Set DSH_ALLOW_UNSUPPORTED_OS=1 to override for testing."
      return 1
    fi
  fi
  ok "OS: ${OS_ID} ${OS_VERSION_ID} (${OS_CODENAME:-unknown})"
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
  [[ -f /etc/ssl/certs/ca-certificates.crt ]] || add_package_if_missing ca-certificates
  if [[ "${#MISSING_PACKAGES[@]}" -gt 0 ]]; then
    PLAN_ACTIONS+=("Install missing base packages via apt: ${MISSING_PACKAGES[*]}")
  fi

  if ! have_cmd docker; then
    NEED_DOCKER=1
    PLAN_ACTIONS+=("Install Docker Engine + Compose plugin from Docker's official APT source (Debian ${OS_CODENAME})")
  else
    if ! docker info >/dev/null 2>&1; then
      NEED_DOCKER_START=1
      PLAN_ACTIONS+=("Start the existing Docker daemon (never reinstall or remove Docker)")
    fi
    if ! docker compose version >/dev/null 2>&1; then
      NEED_COMPOSE=1
      PLAN_ACTIONS+=("Install docker-compose-plugin from Docker's official APT source (existing Docker Engine stays untouched)")
    fi
  fi

  if ! have_cmd tailscale; then
    NEED_TAILSCALE=1
    PLAN_ACTIONS+=("Install Tailscale from its official APT source (Debian ${OS_CODENAME}) and start tailscaled")
  fi
  if have_cmd tailscale || [[ "$NEED_TAILSCALE" == "1" ]]; then
    if ! grep -Eq '"BackendState"[[:space:]]*:[[:space:]]*"Running"' <<<"$(tailscale status --json 2>/dev/null || true)"; then
      NEED_TAILSCALE_CONNECT=1
      if [[ -n "${DSH_TAILSCALE_AUTHKEY:-${TS_AUTHKEY:-}}" ]]; then
        PLAN_ACTIONS+=("Connect Tailscale with the provided auth key")
      else
        PLAN_ACTIONS+=("Connect Tailscale via 'tailscale up' (browser authorization required)")
      fi
    fi
  fi
}

print_plan() {
  if [[ "${#PLAN_ACTIONS[@]}" -eq 0 ]]; then
    ok "environment already complete — no changes needed"
    return 0
  fi
  printf '\nThe installer will prepare the environment automatically:\n'
  local a
  for a in "${PLAN_ACTIONS[@]}"; do
    printf '  - %s\n' "$a"
  done
  printf '\nSafety: existing Docker is never uninstalled or reinstalled; no docker prune is ever run.\n\n'
}

apt_update_once() {
  if [[ "$APT_UPDATED" == "1" ]]; then
    return 0
  fi
  DEBIAN_FRONTEND=noninteractive apt-get update -y -q || return 1
  APT_UPDATED=1
}

apt_install() {
  apt_update_once || return 1
  DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends \
    -o Dpkg::Options::=--force-confdef \
    -o Dpkg::Options::=--force-confold "$@" || return 1
}

ensure_docker_apt_source() {
  if grep -qs 'download\.docker\.com/linux/debian' \
      /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources 2>/dev/null; then
    log "Docker official APT source already configured"
    return 0
  fi
  log "adding Docker official APT source (suite: ${OS_CODENAME})"
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL --retry 3 --connect-timeout 10 --max-time 60 \
    https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc || {
      err "failed to download the Docker APT signing key"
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
    log "Tailscale official APT source already configured"
    return 0
  fi
  log "adding Tailscale official APT source (suite: ${OS_CODENAME})"
  install -m 0755 -d /usr/share/keyrings
  curl -fsSL --retry 3 --connect-timeout 10 --max-time 60 \
    "https://pkgs.tailscale.com/stable/debian/${OS_CODENAME}.noarmor.gpg" \
    -o /usr/share/keyrings/tailscale-archive-keyring.gpg || {
      err "failed to download the Tailscale APT signing key"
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
    err "systemctl not found; start the $unit service manually"
    return 1
  fi
  systemctl enable --now "$unit" >/dev/null 2>&1 || systemctl start "$unit" >/dev/null 2>&1 || {
    err "failed to start service: $unit"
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
    err "tailscale CLI still missing after installation"
    return 1
  fi
  if have_cmd systemctl; then
    systemctl enable --now tailscaled >/dev/null 2>&1 || systemctl start tailscaled >/dev/null 2>&1 || true
  fi
  state="$(tailscale_backend_state)"
  if [[ "$state" != "Running" ]]; then
    key="${DSH_TAILSCALE_AUTHKEY:-${TS_AUTHKEY:-}}"
    if [[ -n "$key" ]]; then
      log "connecting Tailscale with the provided auth key"
      if ! tailscale up --authkey "$key" --accept-dns >/dev/null; then
        err "tailscale up with the provided auth key failed"
        return 1
      fi
    elif have_tty; then
      log "Tailscale is not connected. Running 'tailscale up' — open the printed URL in a browser to authorize this device."
      if ! tailscale up --accept-dns < "$DSH_TTY_DEVICE"; then
        err "tailscale up failed; authorize the device and re-run the installer"
        return 1
      fi
    else
      err "Tailscale is not connected and no terminal is available. Run 'tailscale up' or pass DSH_TAILSCALE_AUTHKEY=tskey-auth-... and re-run."
      return 1
    fi
    for i in $(seq 1 15); do
      state="$(tailscale_backend_state)"
      [[ "$state" == "Running" ]] && break
      sleep 2
    done
    if [[ "$state" != "Running" ]]; then
      err "Tailscale did not reach Running state (last state: ${state:-unknown})"
      return 1
    fi
  fi
  ok "Tailscale connected"
  host="$(tailscale status --json 2>/dev/null | jq -r '.Self.DNSName // empty' 2>/dev/null | sed 's/\.$//' || true)"
  if [[ -n "$host" ]]; then
    ok "Tailscale MagicDNS name: $host"
  else
    warn "MagicDNS name is empty. Enable MagicDNS and HTTPS in the Tailscale admin console, then re-run."
  fi
}

apply_plan() {
  if [[ "${#MISSING_PACKAGES[@]}" -gt 0 ]]; then
    log "installing missing base packages: ${MISSING_PACKAGES[*]}"
    apt_install "${MISSING_PACKAGES[@]}" || die "apt-get install failed for base packages"
  fi

  if [[ "$NEED_DOCKER" == "1" ]]; then
    ensure_docker_apt_source || die "could not configure the Docker APT source"
    log "installing Docker Engine and Compose plugin (Docker official repo, suite ${OS_CODENAME})"
    apt_install docker-ce docker-ce-cli containerd.io docker-compose-plugin || die "Docker installation failed"
    start_service docker || die "could not start the Docker daemon"
    wait_docker_ready || die "Docker daemon is not ready after installation"
    ok "Docker installed and running"
  elif [[ "$NEED_DOCKER_START" == "1" ]]; then
    log "starting the existing Docker daemon (not reinstalling)"
    start_service docker || die "could not start Docker"
    wait_docker_ready || die "Docker daemon did not become ready"
  fi

  if [[ "$NEED_DOCKER" == "0" && "$NEED_COMPOSE" == "1" ]]; then
    ensure_docker_apt_source || die "could not configure the Docker APT source"
    log "installing docker-compose-plugin only (existing Docker Engine is left untouched)"
    apt_install docker-compose-plugin || die "docker-compose-plugin installation failed"
  fi

  if [[ "$NEED_TAILSCALE" == "1" ]]; then
    ensure_tailscale_apt_source || die "could not configure the Tailscale APT source"
    log "installing Tailscale (official repo, suite ${OS_CODENAME})"
    apt_install tailscale || die "Tailscale installation failed"
    ok "Tailscale installed"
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
    log "dry-run: no changes were made"
    return 0
  fi
  if [[ "${#PLAN_ACTIONS[@]}" -eq 0 ]]; then
    return 0
  fi
  if [[ "$AUTO_INSTALL" != "1" ]]; then
    die "environment is missing dependencies and automatic installation is disabled (--no-auto-install). Install them manually and re-run."
  fi
  if ! have_cmd apt-get; then
    die "apt-get not found; this installer prepares Debian environments automatically but cannot install packages without apt"
  fi
  require_root
  if ! confirm "Apply the environment plan above automatically?" y; then
    die "automatic environment setup declined; install the missing pieces manually and re-run"
  fi
  apply_plan
  ok "environment prepared"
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
      *) usage >&2; die "unknown argument: $1" ;;
    esac
  done
  bootstrap_deps
}

main "$@"

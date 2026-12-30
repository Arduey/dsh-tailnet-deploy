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
      warn "unsupported OS (${id:-unknown} ${version_id:-unknown}); continuing because DSH_ALLOW_UNSUPPORTED_OS=1"
      return 0
    fi
    err "unsupported OS: ${id:-unknown} ${version_id:-unknown} (target is Debian 13 / trixie). Set DSH_ALLOW_UNSUPPORTED_OS=1 to override for testing."
    return 1
  fi
  ok "OS: Debian ${version_id} (${codename:-trixie})"
}

check_arch() {
  local machine
  machine="$(uname -m)"
  if [[ "$machine" != "x86_64" ]]; then
    err "unsupported architecture: $machine (target is x86_64 / amd64)"
    return 1
  fi
  ok "Architecture: $machine"
}

check_docker() {
  if ! have_cmd docker; then
    err "docker not found. Install Docker Engine from https://docs.docker.com/engine/install/debian/ and re-run; this installer never installs or reinstalls Docker."
    return 1
  fi
  if ! docker info >/dev/null 2>&1; then
    err "Docker daemon is not reachable (is the service running and are you root?)"
    return 1
  fi
  local version arch
  version="$(docker version --format '{{.Server.Version}}' 2>/dev/null || echo unknown)"
  arch="$(docker info --format '{{.Architecture}}' 2>/dev/null || echo unknown)"
  if [[ "$arch" != "x86_64" && "$arch" != "amd64" ]]; then
    err "Docker server architecture is $arch; this release supports amd64 only"
    return 1
  fi
  ok "Docker Engine: ${version} (${arch})"
}

check_compose() {
  if ! have_cmd docker; then
    err "docker not found; cannot check Docker Compose"
    return 1
  fi
  local version
  if ! version="$(docker compose version --short 2>/dev/null)"; then
    err "Docker Compose plugin is missing. On Debian 13 add Docker's official APT source (https://download.docker.com/linux/debian trixie) and install docker-compose-plugin; do not install from the Debian base repo."
    return 1
  fi
  # The Compose v2 plugin line moved to 5.x release versioning upstream
  # (v5.8.1 is the current stable at the time of writing). Any semantic
  # version returned by `docker compose version --short` is acceptable; only
  # the legacy python `docker-compose` v1 binary is rejected (it has no
  # `version --short` subcommand at all, so it fails above).
  if [[ "$version" =~ ^v?[0-9]+\.[0-9]+ ]]; then
    ok "Docker Compose: ${version} (plugin)"
  else
    err "unrecognised Docker Compose version: '${version}'"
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
    err "insufficient free disk on $target: ${avail:-unknown} MiB available, ${need} MiB required"
    return 1
  fi
  ok "Disk: ${avail} MiB free on $target (need ${need} MiB)"
}

check_network() {
  local github ghcr dockerhub failed=0
  github="$(curl -4 -sS -o /dev/null -w '%{http_code}' --connect-timeout 8 --max-time 15 https://github.com 2>/dev/null || echo 000)"
  ghcr="$(curl -4 -sS -o /dev/null -w '%{http_code}' --connect-timeout 8 --max-time 15 https://ghcr.io/v2/ 2>/dev/null || echo 000)"
  dockerhub="$(curl -4 -sS -o /dev/null -w '%{http_code}' --connect-timeout 8 --max-time 15 https://registry-1.docker.io/v2/ 2>/dev/null || echo 000)"

  if [[ "$github" =~ ^(2|3) ]]; then
    ok "Network: github.com reachable (HTTP $github)"
  else
    err "Network: github.com unreachable (HTTP $github). Source download fallbacks to Codeload/API also require GitHub connectivity."
    failed=1
  fi
  if [[ "$ghcr" != "000" ]]; then
    ok "Network: ghcr.io reachable (HTTP $ghcr)"
  else
    err "Network: ghcr.io unreachable (HTTP $ghcr) — DSH image pull from GHCR will fail"
    failed=1
  fi
  if [[ "$dockerhub" != "000" ]]; then
    ok "Network: registry-1.docker.io reachable (HTTP $dockerhub)"
  else
    warn "Network: registry-1.docker.io unreachable (HTTP $dockerhub). This is expected on some hosts: DSH will use GHCR; the Caddy image needs the GitHub Release archive fallback or a manual archive."
  fi
  return "$failed"
}

check_tailscale() {
  if ! have_cmd tailscale; then
    err "tailscale not found. Install it from https://tailscale.com/download/linux and run 'tailscale up', then re-run."
    return 1
  fi
  local version state host
  version="$(tailscale version 2>/dev/null | head -n1 || echo unknown)"
  state="$(tailscale status --json 2>/dev/null | jq -r '.BackendState // empty' 2>/dev/null || true)"
  if [[ "$state" != "Running" ]]; then
    err "tailscale is not connected (BackendState=${state:-unknown}). Run 'tailscale up' and authorize this device, then re-run."
    return 1
  fi
  host="$(tailscale status --json 2>/dev/null | jq -r '.Self.DNSName // empty' | sed 's/\.$//')"
  if [[ -z "$host" ]]; then
    warn "Tailscale is running but no MagicDNS name was reported; HTTPS via Tailscale Serve requires MagicDNS + HTTPS enabled for the tailnet."
  fi
  if ! tailscale serve status >/dev/null 2>&1; then
    err "tailscale serve is unavailable on this version. Upgrade Tailscale and re-run."
    return 1
  fi
  ok "Tailscale: ${version} (connected${host:+, MagicDNS $host})"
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
      err "required command not found: $t"
      missing=1
    fi
  done
  if ! have_cmd openssl; then
    warn "openssl not found; encrypted backup/migration (--encrypt) will be unavailable"
  fi
  if ! have_cmd git; then
    warn "git not found; source download will skip the git method and use Codeload/API TAR"
  fi
  if [[ "$missing" -eq 0 ]]; then
    ok "core tools present: curl tar jq sha256sum ss"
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

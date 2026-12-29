#!/usr/bin/env bash
# Build a single-file, self-extracting installer for GitHub Releases.
#
# Usage:
#   scripts/build-installer.sh --version 0.1.0-beta.1 \
#     --repo owner/dsh-tailnet-deploy --out dist/dsh-tailnet-deploy-installer.sh
#
# The generated script embeds the project (with the repository reference
# replaced by the real repository) as a base64 tar.gz payload and runs
# install.sh. End users need nothing but bash + base64 + tar:
#
#   curl -fsSL https://github.com/owner/dsh-tailnet-deploy/releases/latest/download/dsh-tailnet-deploy-installer.sh | sudo bash
#
# Interactive prompts work even through the pipe because install.sh reads
# answers from /dev/tty.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

VERSION=""
REPO=""
OUT=""
SOURCE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

usage() {
  cat <<'EOF'
Usage: scripts/build-installer.sh --version <ver> --repo <owner/repo> [--out <file>] [--source-dir <dir>]

Outputs a self-extracting dsh-tailnet-deploy-installer.sh and its .sha256 sidecar.
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --version) VERSION="${2:?missing value}"; shift 2 ;;
      --version=*) VERSION="${1#*=}"; shift ;;
      --repo) REPO="${2:?missing value}"; shift 2 ;;
      --repo=*) REPO="${1#*=}"; shift ;;
      --out) OUT="${2:?missing value}"; shift 2 ;;
      --out=*) OUT="${1#*=}"; shift ;;
      --source-dir) SOURCE_DIR="${2:?missing value}"; shift 2 ;;
      --source-dir=*) SOURCE_DIR="${1#*=}"; shift ;;
      -h|--help|help) usage; exit 0 ;;
      *) usage >&2; die "unknown argument: $1" ;;
    esac
  done
  [[ -n "$VERSION" ]] || die "--version is required"
  [[ -n "$REPO" ]] || die "--repo is required (e.g. owner/dsh-tailnet-deploy)"
  if [[ ! "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    die "--repo must look like owner/repo (got: $REPO)"
  fi
  [[ -n "$OUT" ]] || OUT="dist/dsh-tailnet-deploy-installer.sh"
}

main() {
  parse_args "$@"
  need_cmd tar
  need_cmd gzip
  need_cmd base64
  need_cmd sha256sum
  [[ -f "$SOURCE_DIR/install.sh" ]] || die "source dir has no install.sh: $SOURCE_DIR"

  local work stage payload outdir outbase out
  out="$OUT"
  work="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -rf '$work'" EXIT
  stage="$work/stage"
  mkdir -p "$stage/dsh-tailnet-deploy"

  local f
  for f in install.sh uninstall.sh dshctl README.md README.zh-CN.md LICENSE SECURITY.md CONTRIBUTING.md CHANGELOG.md; do
    [[ -f "$SOURCE_DIR/$f" ]] && cp -a "$SOURCE_DIR/$f" "$stage/dsh-tailnet-deploy/"
  done
  cp -a "$SOURCE_DIR/scripts" "$SOURCE_DIR/templates" "$SOURCE_DIR/config" "$stage/dsh-tailnet-deploy/"
  chmod +x "$stage/dsh-tailnet-deploy/install.sh" "$stage/dsh-tailnet-deploy/uninstall.sh" \
           "$stage/dsh-tailnet-deploy/dshctl" "$stage/dsh-tailnet-deploy/scripts/"*.sh

  # Bake the real repository into the payload so release-based fallbacks
  # (Caddy image archive URL) work without any manual edit.
  sed -i "s|OWNER/dsh-tailnet-deploy|${REPO}|g; s|Arduey/dsh-tailnet-deploy|${REPO}|g" \
    "$stage/dsh-tailnet-deploy/config/defaults.env"

  payload="$work/payload.tar.gz"
  tar -C "$stage" -czf "$payload" dsh-tailnet-deploy

  outdir="$(dirname "$OUT")"
  mkdir -p "$outdir"
  outbase="$(basename "$OUT")"

  cat > "$out" <<HEADER
#!/usr/bin/env bash
# dsh-tailnet-deploy self-extracting installer ${VERSION}
# Repository: https://github.com/${REPO}
#
# Usage:
#   curl -fsSL https://github.com/${REPO}/releases/latest/download/dsh-tailnet-deploy-installer.sh | sudo bash
#   sudo bash ${outbase} [install.sh options...]
#
# One command prepares the environment automatically (missing tools, Docker,
# Compose, Tailscale), chooses the best working download/image route, deploys
# DSH behind Tailscale Serve + Caddy, and verifies health.
set -Eeuo pipefail

DSH_INSTALLER_VERSION="${VERSION}"
DSH_INSTALLER_REPO="${REPO}"
TMP_DIR="\$(mktemp -d)"
cleanup() { rm -rf "\$TMP_DIR"; }
trap cleanup EXIT

if ! command -v base64 >/dev/null 2>&1 || ! command -v tar >/dev/null 2>&1; then
  echo "dsh-tailnet-deploy installer: need base64 and tar (install coreutils + tar first)" >&2
  exit 1
fi

base64 -d <<'__DSH_TAILNET_DEPLOY_PAYLOAD__' | tar -xzf - -C "\$TMP_DIR"
HEADER

  base64 "$payload" >> "$out"

  cat >> "$out" <<FOOTER
__DSH_TAILNET_DEPLOY_PAYLOAD__

if [[ ! -f "\$TMP_DIR/dsh-tailnet-deploy/install.sh" ]]; then
  echo "dsh-tailnet-deploy installer: payload extraction failed" >&2
  exit 1
fi
export DSH_DEPLOY_REPO="\${DSH_DEPLOY_REPO:-${REPO}}"
rc=0
bash "\$TMP_DIR/dsh-tailnet-deploy/install.sh" "\$@" || rc=\$?
exit "\$rc"
FOOTER

  chmod +x "$out"
  ( cd "$outdir" && sha256sum "$outbase" > "${outbase}.sha256" )
  ok "single-file installer: $out"
  ok "checksum: ${out}.sha256"
}

main "$@"

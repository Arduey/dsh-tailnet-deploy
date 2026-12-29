#!/usr/bin/env bash
# Uninstall DSH Easy Deploy.
#
# Usage:
#   bash uninstall.sh [--dry-run]           Remove service containers/network
#                                           (data volumes, config, backups kept)
#   bash uninstall.sh --purge [--dry-run]   Also delete manifest-recorded data
#                                           volumes and the install base dir;
#                                           requires two confirmations.
#
# This script delegates to scripts/cleanup.sh, which only removes resources
# recorded in install-manifest.json and never runs a global Docker prune.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/scripts/common.sh"

load_defaults
init_paths

PURGE=0
DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --purge) PURGE=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -y|--yes) export DSH_ASSUME_YES=1; shift ;;
    -h|--help)
      grep -E '^#( |$)' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) die "unknown argument: $1" ;;
  esac
done

require_root

if [[ "$PURGE" == "0" ]]; then
  log "uninstall (service only): containers and network are removed; volumes, config and backups are kept"
  if [[ "$DRY_RUN" == "1" ]]; then
    bash "$SCRIPT_DIR/scripts/cleanup.sh" service --dry-run
  else
    bash "$SCRIPT_DIR/scripts/cleanup.sh" service
  fi
  exit 0
fi

if [[ "$DRY_RUN" == "1" ]]; then
  bash "$SCRIPT_DIR/scripts/cleanup.sh" purge --dry-run --force
  exit 0
fi

warn "PURGE permanently deletes DSH data volumes (home, workspace, caddy data/config), configuration and backups."
if [[ "${DSH_ASSUME_YES:-0}" != "1" ]]; then
  if ! confirm "Delete all DSH data? This cannot be undone" n; then
    die "purge cancelled; nothing deleted"
  fi
fi
# Second confirmation is implemented in cleanup.sh purge (type the project name).
if [[ "${DSH_ASSUME_YES:-0}" == "1" ]]; then
  bash "$SCRIPT_DIR/scripts/cleanup.sh" purge --force
else
  bash "$SCRIPT_DIR/scripts/cleanup.sh" purge
fi

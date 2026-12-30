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
    *) die "未知参数：$1" ;;
  esac
done

require_root

if [[ "$PURGE" == "0" ]]; then
  log "卸载（仅服务）：删除容器和网络；数据卷、配置与备份会保留"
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

warn "彻底删除（--purge）将永久删除 DSH 数据卷（home、workspace、caddy data/config）、配置和备份。"
if [[ "${DSH_ASSUME_YES:-0}" != "1" ]]; then
  if ! confirm "是否删除全部 DSH 数据？此操作不可恢复" n; then
    die "已取消彻底删除；未删除任何内容"
  fi
fi
# Second confirmation is implemented in cleanup.sh purge (type the project name).
if [[ "${DSH_ASSUME_YES:-0}" == "1" ]]; then
  bash "$SCRIPT_DIR/scripts/cleanup.sh" purge --force
else
  bash "$SCRIPT_DIR/scripts/cleanup.sh" purge
fi

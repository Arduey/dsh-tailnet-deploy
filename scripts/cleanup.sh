#!/usr/bin/env bash
# Scoped cleanup helpers. Nothing here can run a global prune or delete a
# resource that was not created by this installer and recorded in the manifest.
#
# Usage:
#   scripts/cleanup.sh rollback-install [--dry-run]
#       Rollback a failed install: remove containers, networks, and only
#       volumes that are empty + labelled as ours; remove installer-created
#       config/source/app paths; keep logs and backups.
#   scripts/cleanup.sh service [--dry-run]
#       Remove the running containers and project network, keep data volumes.
#   scripts/cleanup.sh purge [--force] [--dry-run]
#       Remove service resources AND manifest-recorded data volumes.
#       Requires typing the project name unless --force is given.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

load_defaults
init_paths

DRY_RUN=0
FORCE=0

run() {
  if [[ "$DRY_RUN" == "1" ]]; then
    printf '[dry-run] %s\n' "$*"
    return 0
  fi
  "$@"
}

# --- containers -------------------------------------------------------------
remove_created_containers() {
  local name id actual_name label
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    if docker inspect "$name" >/dev/null 2>&1; then
      label="$(docker inspect --format "{{index .Config.Labels \"$DSH_MANAGED_LABEL\"}}" "$name" 2>/dev/null | tr -d '\r' || true)"
      if [[ "$label" != "$DSH_MANAGED_VALUE" ]]; then
        warn "container $name lacks managed label; refusing to delete"
        continue
      fi
      log "removing container: $name"
      if [[ "$DRY_RUN" == "1" ]]; then run echo "docker rm -f $name"; else docker rm -f "$name" >/dev/null || warn "failed to remove $name"; fi
    fi
  done < <(manifest_list_resources containers)
}

# --- networks ---------------------------------------------------------------
remove_created_networks() {
  local name project_label
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    if docker network inspect "$name" >/dev/null 2>&1; then
      project_label="$(docker network inspect --format '{{index .Labels "com.docker.compose.project"}}' "$name" 2>/dev/null | tr -d '\r' || true)"
      if [[ "$project_label" != "${DSH_PROJECT_NAME:-dsh}" ]]; then
        warn "network $name does not belong to compose project ${DSH_PROJECT_NAME:-dsh}; refusing to delete"
        continue
      fi
      log "removing network: $name"
      if [[ "$DRY_RUN" == "1" ]]; then run echo "docker network rm $name"; else docker network rm "$name" >/dev/null || warn "failed to remove network $name (it may still have endpoints)"; fi
    fi
  done < <(manifest_list_resources networks)
}

# --- volumes ----------------------------------------------------------------
# rollback removes a created volume only when it is empty and labelled as ours.
remove_created_volumes() {
  local mode="$1" name   # mode: empty-only | all
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    if ! docker volume inspect "$name" >/dev/null 2>&1; then
      continue
    fi
    if ! volume_has_managed_label "$name"; then
      warn "volume $name lacks managed label; refusing to delete"
      continue
    fi
    if [[ "$mode" == "empty-only" ]] && ! volume_is_empty "$name"; then
      warn "volume $name is not empty; keeping it (inspect with: docker volume inspect $name)"
      continue
    fi
    log "removing volume: $name"
    if [[ "$DRY_RUN" == "1" ]]; then run echo "docker volume rm $name"; else docker volume rm "$name" >/dev/null || warn "failed to remove volume $name"; fi
  done < <(manifest_list_resources volumes)
}

# --- filesystem paths created by the installer ------------------------------
# Normalise a path to the host's canonical form for comparison. On Linux this
# is just realpath; on MSYS/Cygwin it also converts Windows drive paths.
canonical_path() {
  local p="$1"
  if have_cmd cygpath; then
    p="$(cygpath -u "$p" 2>/dev/null || printf '%s' "$p")"
  fi
  realpath -m "$p"
}

remove_created_paths() {
  local base_abs path abs
  base_abs="$(canonical_path "$DSH_BASE_DIR")"
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    abs="$(canonical_path "$path")"
    # Safety: never delete anything outside the install base directory.
    if [[ "$abs" != "$base_abs"/* ]]; then
      warn "refusing to remove path outside ${base_abs}: $path"
      continue
    fi
    if [[ "$abs" == "$base_abs/logs"* || "$abs" == "$base_abs/backups"* ]]; then
      continue
    fi
    if [[ -e "$abs" ]]; then
      log "removing installer-created path: $abs"
      run rm -rf -- "$abs"
    fi
  done < <(jq -r '(.created.paths // [])[]' "$DSH_MANIFEST" 2>/dev/null | tr -d '\r' || true)
}

rollback_install() {
  [[ -f "$DSH_MANIFEST" ]] || { log "no manifest; nothing to roll back"; return 0; }
  local state
  state="$(manifest_state)"
  if [[ "$state" == "installed" ]]; then
    warn "manifest state is 'installed'; refusing automatic rollback (use dshctl/uninstall.sh instead)"
    return 1
  fi
  step "Rolling back failed installation (project ${DSH_PROJECT_NAME:-dsh})"
  remove_created_containers
  remove_created_networks
  remove_created_volumes "empty-only"
  remove_created_paths
  if [[ "$DRY_RUN" != "1" ]]; then
    manifest_set_state "failed" || true
  fi
  ok "rollback complete; logs are kept under $DSH_LOG_DIR"
}

# Remove containers/network belonging to our compose project even if the
# manifest does not list them (e.g. recreated by compose after a restart).
remove_project_containers() {
  local id name label
  while read -r id name; do
    [[ -n "$id" ]] || continue
    label="$(docker inspect --format "{{index .Config.Labels \"$DSH_MANAGED_LABEL\"}}" "$id" 2>/dev/null | tr -d '\r' || true)"
    if [[ "$label" != "$DSH_MANAGED_VALUE" ]]; then
      warn "container $name in project ${DSH_PROJECT_NAME} lacks managed label; leaving it"
      continue
    fi
    log "removing container: $name"
    if [[ "$DRY_RUN" == "1" ]]; then echo "[dry-run] docker rm -f $name"; else docker rm -f "$id" >/dev/null || warn "failed to remove $name"; fi
  done < <(docker ps -a --filter "label=com.docker.compose.project=${DSH_PROJECT_NAME}" --format '{{.ID}} {{.Names}}' 2>/dev/null || true)
}

remove_project_networks() {
  local id name
  while read -r id name; do
    [[ -n "$id" ]] || continue
    log "removing network: $name"
    if [[ "$DRY_RUN" == "1" ]]; then echo "[dry-run] docker network rm $name"; else docker network rm "$id" >/dev/null || warn "failed to remove network $name"; fi
  done < <(docker network ls --filter "label=com.docker.compose.project=${DSH_PROJECT_NAME}" --format '{{.ID}} {{.Name}}' 2>/dev/null || true)
}

remove_service_resources() {
  step "Removing DSH service containers and network (project ${DSH_PROJECT_NAME:-dsh})"
  remove_project_containers
  remove_created_containers
  remove_project_networks
  remove_created_networks
  if have_cmd tailscale && [[ -f "$DSH_COMPOSE_ENV" ]]; then
    # shellcheck disable=SC1090
    ( set -a; source "$DSH_COMPOSE_ENV"; set +a; "$SCRIPT_DIR/deploy.sh" remove-tailscale-serve ) || warn "could not remove Tailscale Serve mapping automatically"
  fi
  if [[ -f "$DSH_MANIFEST" && "$DRY_RUN" != "1" ]]; then
    manifest_set_state "uninstalled" || true
  fi
  ok "service resources removed; data volumes and backups were kept"
}

purge_all() {
  local project="${DSH_PROJECT_NAME:-dsh}"
  if [[ "$FORCE" != "1" ]]; then
    if ! have_tty; then
      die "purge requires interactive confirmation or --force"
    fi
    printf 'This permanently deletes DSH containers, network, data volumes and %s.\n' "$DSH_BASE_DIR"
    local answer
    answer="$(tty_prompt "Type the project name (${project}) to confirm: ")"
    [[ "$answer" == "$project" ]] || die "confirmation did not match; nothing deleted"
  fi
  remove_service_resources
  step "Removing DSH data volumes (manifest-recorded, managed label required)"
  remove_created_volumes "all"
  step "Removing DSH configuration and backups"
  if [[ "$DRY_RUN" != "1" ]]; then
    rm -f -- /usr/local/bin/dshctl 2>/dev/null || true
    rm -rf -- "$DSH_BASE_DIR"
  else
    echo "[dry-run] rm -rf $DSH_BASE_DIR"
  fi
  ok "purge complete"
}

usage() {
  cat <<'EOF'
Usage:
  scripts/cleanup.sh rollback-install [--dry-run]
  scripts/cleanup.sh service [--dry-run]
  scripts/cleanup.sh purge [--force] [--dry-run]

This tool never runs `docker system prune`, `docker volume prune`, or deletes
resources without a managed label or manifest record.
EOF
}

main() {
  local cmd="${1:-}"; shift || true
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dry-run) DRY_RUN=1; shift ;;
      --force) FORCE=1; shift ;;
      *) die "unknown argument: $1" ;;
    esac
  done
  case "$cmd" in
    rollback-install) rollback_install ;;
    service) remove_service_resources ;;
    purge) purge_all ;;
    -h|--help|help|"") usage ;;
    *) usage >&2; exit 2 ;;
  esac
}

main "$@"

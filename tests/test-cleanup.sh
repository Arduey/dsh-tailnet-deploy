#!/usr/bin/env bash
# Tests for scripts/cleanup.sh: rollback only removes manifest-recorded,
# managed, empty resources; pre-existing/foreign resources are never touched;
# no global prune is ever issued.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$SCRIPT_DIR/lib.sh"

skip_all_unless jq
skip_all_unless tar

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# --- fake docker -----------------------------------------------------------
mkdir -p "$WORK/bin" "$WORK/vols/dsh_dsh-home" "$WORK/vols/dsh_dsh-workspace"
printf 'some data' > "$WORK/vols/dsh_dsh-home/file.txt"

cat > "$WORK/bin/docker" <<'FAKE'
#!/usr/bin/env bash
printf 'docker %s\n' "$*" >> "${FAKE_DOCKER_LOG:?}"
cmd="${1:-}"; shift || true
parse_fmt_name() {
  FMT=""; NAME=""
  while (($#)); do
    case "$1" in
      --format|-f) FMT="${2:-}"; shift 2 ;;
      -*) shift ;;
      *) NAME="$1"; shift ;;
    esac
  done
}
in_list() {
  local item
  for item in ${!1:-}; do
    item="${item%$'\r'}"
    [[ "$item" == "$2" ]] && return 0
  done
  return 1
}
case "$cmd" in
  inspect)
    parse_fmt_name "$@"
    in_list FAKE_CONTAINERS "$NAME" || exit 1
    if [[ "$FMT" == *"com.example.dsh.managed"* ]]; then
      case "$NAME" in dsh-*) echo true ;; *) echo false ;; esac
    fi
    ;;
  network)
    sub="${1:-}"; shift || true
    case "$sub" in
      inspect)
        parse_fmt_name "$@"
        in_list FAKE_NETWORKS "$NAME" || exit 1
        if [[ "$FMT" == *"com.docker.compose.project"* ]]; then echo dsh; fi
        ;;
      *) exit 0 ;;
    esac
    ;;
  volume)
    sub="${1:-}"; shift || true
    case "$sub" in
      inspect)
        parse_fmt_name "$@"
        in_list FAKE_VOLUMES "$NAME" || exit 1
        if [[ "$FMT" == *"Mountpoint"* ]]; then
          printf '%s/%s\n' "${FAKE_VOL_ROOT:?}" "$NAME"
        elif [[ "$FMT" == *"com.example.dsh.managed"* ]]; then
          echo true
        fi
        ;;
      *) exit 0 ;;
    esac
    ;;
  *) exit 0 ;;
esac
FAKE
chmod +x "$WORK/bin/docker"

export PATH="$WORK/bin:$PATH"
export FAKE_DOCKER_LOG="$WORK/docker.log"
export FAKE_VOL_ROOT="$WORK/vols"
export FAKE_CONTAINERS="dsh-deepseek-harness-1 foreign-container"
export FAKE_NETWORKS="dsh_default foreign_network"
export FAKE_VOLUMES="dsh_dsh-home dsh_dsh-workspace"
: > "$FAKE_DOCKER_LOG"

export DSH_BASE_DIR="$WORK/base"
mkdir -p "$DSH_BASE_DIR/config" "$DSH_BASE_DIR/logs" "$WORK/outside"
printf 'precious\n' > "$WORK/outside/keep.txt"
printf 'install log line\n' > "$DSH_BASE_DIR/logs/install-test.log"

# Build a manifest that includes one managed container + one foreign container
# (must be refused by label check), one non-empty + one empty volume, paths
# inside and outside the base directory.
bash -c '
  set -Eeuo pipefail
  source "'"$PROJECT_DIR"'/scripts/common.sh"
  load_defaults
  init_paths
  manifest_init installing
  manifest_add_resource containers dsh-deepseek-harness-1 cid-dsh
  manifest_add_resource containers foreign-container cid-foreign
  manifest_add_resource networks dsh_default net-dsh
  manifest_add_resource volumes dsh_dsh-home vol-home
  manifest_add_resource volumes dsh_dsh-workspace vol-ws
  manifest_add_path "'"$DSH_BASE_DIR"'/config"
  manifest_add_path "'"$WORK"'/outside"
'

t_begin "rollback-install removes only managed, manifest-recorded resources"
out="$(bash "$PROJECT_DIR/scripts/cleanup.sh" rollback-install 2>&1 || true)"
log="$(cat "$FAKE_DOCKER_LOG")"
assert_contains "$log" "rm -f dsh-deepseek-harness-1" "managed container is removed"
assert_not_contains "$log" "rm -f foreign-container" "unmanaged container is never removed"
assert_contains "$log" "network rm dsh_default" "managed project network is removed"
assert_contains "$log" "volume rm dsh_dsh-workspace" "empty managed volume is removed"
assert_not_contains "$log" "volume rm dsh_dsh-home" "non-empty volume is kept"
assert_not_contains "$log" "prune" "no prune command is ever issued"
assert_contains "$out" "refusing to remove path outside" "path outside base dir is refused"
if [[ -f "$WORK/outside/keep.txt" ]]; then t_ok "outside file untouched"; else t_fail "outside file was deleted"; fi
if [[ ! -d "$DSH_BASE_DIR/config" ]]; then t_ok "installer-created config dir removed"; else t_fail "installer-created config dir kept"; fi
if [[ -f "$DSH_BASE_DIR/logs/install-test.log" ]]; then t_ok "logs directory and files are kept"; else t_fail "logs directory or log file was removed"; fi
assert_eq "$(bash -c 'source "'"$PROJECT_DIR"'/scripts/common.sh"; source "'"$PROJECT_DIR"'/config/defaults.env"; DSH_BASE_DIR="'"$DSH_BASE_DIR"'"; init_paths; manifest_state')" "failed" "manifest state becomes failed"

t_begin "rollback refuses when the manifest says installed"
: > "$FAKE_DOCKER_LOG"
bash -c '
  source "'"$PROJECT_DIR"'/scripts/common.sh"
  load_defaults; init_paths
  manifest_set_state installed
'
if bash "$PROJECT_DIR/scripts/cleanup.sh" rollback-install >/dev/null 2>&1; then
  t_fail "rollback should refuse an installed deployment"
else
  t_ok "rollback refuses an installed deployment"
fi
assert_not_contains "$(cat "$FAKE_DOCKER_LOG")" "rm " "no mutation commands after refused rollback"

t_begin "service uninstall keeps data volumes"
: > "$FAKE_DOCKER_LOG"
export FAKE_CONTAINERS="dsh-deepseek-harness-1 dsh-vpn-gateway-1"
# Restore a fresh installed manifest for the service test.
bash -c '
  source "'"$PROJECT_DIR"'/scripts/common.sh"
  load_defaults; init_paths
  manifest_init installed
  manifest_add_resource containers dsh-deepseek-harness-1 cid-dsh
  manifest_add_resource containers dsh-vpn-gateway-1 cid-gw
  manifest_add_resource volumes dsh_dsh-home vol-home
'
bash "$PROJECT_DIR/scripts/cleanup.sh" service >/dev/null 2>&1 || true
log="$(cat "$FAKE_DOCKER_LOG")"
assert_contains "$log" "rm -f dsh-deepseek-harness-1" "service containers removed"
assert_not_contains "$log" "volume rm" "service uninstall does not remove volumes"
assert_not_contains "$log" "prune" "service uninstall never prunes"

t_end

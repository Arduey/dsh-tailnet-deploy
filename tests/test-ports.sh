#!/usr/bin/env bash
# Tests for the host port helpers and the automatic port-avoidance logic in
# scripts/common.sh and scripts/deploy.sh.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$SCRIPT_DIR/lib.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

t_begin "port_in_use detects a listening socket"
# Start a background listener on an ephemeral port with python3.
PORT_FILE="$WORK/port.txt"
WINTMP="$(cygpath -w "$WORK" 2>/dev/null || printf '%s' "$WORK")"
python -c "
import socket, time
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.bind(('127.0.0.1', 0))
s.listen(1)
open(r'$WINTMP\\port.txt','w').write(str(s.getsockname()[1]))
time.sleep(30)
" &
LISTEN_PID=$!
# shellcheck disable=SC2064
trap "kill $LISTEN_PID 2>/dev/null || true; rm -rf '$WORK'" EXIT
for _ in $(seq 1 50); do [[ -s "$PORT_FILE" ]] && break; sleep 0.1; done
PORT="$(cat "$PORT_FILE" 2>/dev/null || true)"
if [[ -n "$PORT" ]] && ( source "$PROJECT_DIR/scripts/common.sh"; port_in_use "$PORT" ); then
  t_ok "port_in_use returns true for a bound port ($PORT)"
else
  t_fail "port_in_use did not detect the listening port ($PORT)"
fi
if ( source "$PROJECT_DIR/scripts/common.sh"; port_in_use 1 ); then
  t_fail "port_in_use falsely reported port 1 in use"
else
  t_ok "port_in_use returns false for a free port"
fi

t_begin "find_free_port skips used ports"
free="$(source "$PROJECT_DIR/scripts/common.sh"; find_free_port "$((PORT + 1))" "$PORT")"
if [[ -n "$free" && "$free" != "$PORT" ]]; then
  t_ok "find_free_port returned a different free port ($free)"
else
  t_fail "find_free_port did not avoid the used port ($free)"
fi

t_begin "ensure_free_ports loads canonical Web port and persists all conflicts"
port_state="$(bash -c '
  set -Eeuo pipefail
  source "'"$PROJECT_DIR"'/scripts/common.sh"
  load_defaults; init_paths
  DSH_COMPOSE_ENV="'"$WORK"'/compose.env"
  DSH_STATE_ENV="'"$WORK"'/state.env"
  cat > "$DSH_COMPOSE_ENV" <<EOF
DSH_PORT=52000
DSH_WEB_PORT=52010
DSH_DESKTOP_PORT=52100
DSH_GATEWAY_PORT=52200
EOF
  load_deploy_env
  port_in_use() { [[ "$1" == 52000 || "$1" == 52100 || "$1" == 52200 ]]; }
  ensure_free_ports 2>/dev/null
  printf "%s %s %s %s\\n" "$DSH_PORT" "$DSH_WEB_PORT" "$DSH_DESKTOP_PORT" "$DSH_GATEWAY_PORT"
  printf "%s %s %s %s\\n" "$(file_env_get "$DSH_COMPOSE_ENV" DSH_PORT)" \
    "$(file_env_get "$DSH_COMPOSE_ENV" DSH_WEB_PORT)" \
    "$(file_env_get "$DSH_COMPOSE_ENV" DSH_DESKTOP_PORT)" \
    "$(file_env_get "$DSH_COMPOSE_ENV" DSH_GATEWAY_PORT)"
' )"
expected_runtime="$((52000 + 1)) $((52000 + 1)) $((52100 + 1)) $((52200 + 1))"
assert_eq "$(printf '%s\n' "$port_state" | head -n1)" "$expected_runtime" "runtime ports are distinct and Web aliases stay in sync"
assert_eq "$(printf '%s\n' "$port_state" | tail -n1)" "$expected_runtime" "all selected ports are persisted in compose.env"

t_begin "ensure_free_ports preserves an existing managed container binding"
managed_port="$(bash -c '
  set -Eeuo pipefail
  source "'"$PROJECT_DIR"'/scripts/common.sh"
  load_defaults; init_paths
  DSH_COMPOSE_ENV="'"$WORK"'/managed.env"
  DSH_STATE_ENV="'"$WORK"'/managed-state.env"
  cat > "$DSH_COMPOSE_ENV" <<EOF
DSH_PORT=53000
DSH_WEB_PORT=53000
DSH_DESKTOP_PORT=53100
DSH_GATEWAY_PORT=53200
EOF
  load_deploy_env
  have_cmd() { [[ "$1" == docker || "$1" == jq ]]; }
  compose_container_id() { [[ "$1" == deepseek-harness ]] && printf managed-cid; }
  container_is_managed() { [[ "$1" == managed-cid ]]; }
  docker() { printf "{\\"3080/tcp\\":[{\\"HostIp\\":\\"127.0.0.1\\",\\"HostPort\\":\\"53000\\"}]}"; }
  jq() { [[ "${4:-}" == 53000 ]]; }
  port_in_use() { [[ "$1" == 53000 ]]; }
  ensure_free_ports 2>/dev/null
  printf "%s %s %s %s\\n" "$DSH_PORT" "$DSH_WEB_PORT" "$DSH_DESKTOP_PORT" "$DSH_GATEWAY_PORT"
' )"
assert_eq "$managed_port" "53000 53000 53100 53200" "updates retain ports already bound by this managed DSH instance"

# deploy.sh must reload the saved env before checking ports, including update,
# rollback and restore paths that invoke this script in a fresh process.
deploy_order="$(awk 'index($0, "    up)") == 1 { in_up=1 } in_up && index($0, "load_deploy_env") { load=NR } in_up && index($0, "ensure_free_ports") { ports=NR; exit } END { if (load && ports) print load, ports }' "$PROJECT_DIR/scripts/deploy.sh")"
if [[ -n "$deploy_order" ]]; then
  read -r load_line ports_line <<<"$deploy_order"
else
  load_line=""; ports_line=""
fi
if [[ -n "$load_line" && -n "$ports_line" && "$load_line" -lt "$ports_line" ]]; then
  t_ok "deploy.sh loads persisted ports before automatic avoidance"
else
  t_fail "deploy.sh must load persisted ports before automatic avoidance"
fi

t_begin "DSH_PORT_AUTO=0 disables port avoidance"
untouched="$(bash -c '
  set -Eeuo pipefail
  source "'"$PROJECT_DIR"'/scripts/common.sh"
  load_defaults; init_paths
  DSH_PORT=52000; DSH_WEB_PORT=52000; DSH_DESKTOP_PORT=52100; DSH_GATEWAY_PORT=52200
  DSH_PORT_AUTO=0
  DSH_COMPOSE_ENV="'"$WORK"'/compose2.env"; : > "$DSH_COMPOSE_ENV"
  port_in_use() { return 0; }
  ensure_free_ports 2>/dev/null
  wc -c < "$DSH_COMPOSE_ENV"
' )"
assert_eq "$untouched" "0" "compose.env is untouched when DSH_PORT_AUTO=0"

assert_failure "invalid host port is rejected before arithmetic" bash -c '
  set -Eeuo pipefail
  source "'"$PROJECT_DIR"'/scripts/common.sh"
  load_defaults; init_paths
  DSH_COMPOSE_ENV="'"$WORK"'/invalid.env"; : > "$DSH_COMPOSE_ENV"
  DSH_PORT=70000; DSH_DESKTOP_PORT=6080; DSH_GATEWAY_PORT=8080
  ensure_free_ports
'

t_end

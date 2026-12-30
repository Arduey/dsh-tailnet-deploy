#!/usr/bin/env bash
# Health and security-boundary verification for a running DSH instance.
#
# Usage:
#   scripts/healthcheck.sh wait      # wait for both containers to be healthy
#   scripts/healthcheck.sh verify    # assert loopback-only ports, auth, noVNC
#   scripts/healthcheck.sh all
#
# Every assertion here is read-only and uses local endpoints. The public
# tailnet HTTPS check requires MagicDNS to resolve the instance from this host.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

load_defaults
init_paths

http_code() {
  local url="$1"; shift
  curl -sS -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 15 "$@" "$url" 2>/dev/null || echo 000
}

wait_healthy() {
  local timeout="${DSH_HEALTH_TIMEOUT:-240}" deadline now cid status svc
  deadline=$(( $(date +%s) + timeout ))
  for svc in deepseek-harness vpn-gateway; do
    while :; do
      cid="$(compose_container_id "$svc" || true)"
      status=""
      if [[ -n "$cid" ]]; then
        status="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$cid" 2>/dev/null || true)"
      fi
      case "$status" in
        healthy|running)
          # healthy: container defines a healthcheck and passed it.
          # running: no in-container healthcheck (gateway); readiness is
          # asserted below by healthcheck.sh verify (HTTP 401/421 checks).
          ok "$svc is ready (${status})"
          break
          ;;
        unhealthy|exited|dead)
          err "$svc is $status"
          if [[ -n "$cid" ]]; then docker logs --tail 80 "$cid" >&2 || true; fi
          return 1
          ;;
      esac
      now="$(date +%s)"
      if [[ "$now" -ge "$deadline" ]]; then
        err "timed out after ${timeout}s waiting for $svc (last status: ${status:-missing})"
        if [[ -n "$cid" ]]; then docker logs --tail 80 "$cid" >&2 || true; fi
        return 1
      fi
      sleep 3
    done
  done
}

# Assert a host port is published on loopback only.
assert_loopback_port() {
  local port="$1" listeners
  listeners="$(ss -ltnH 2>/dev/null | awk '{print $4}' | grep -E "[:.]${port}$" || true)"
  if [[ -z "$listeners" ]]; then
    err "nothing is listening on port ${port}"
    return 1
  fi
  local bad
  bad="$(printf '%s\n' "$listeners" | grep -vE '^(127\.0\.0\.1|\[::1\]):' || true)"
  if [[ -n "$bad" ]]; then
    err "port ${port} is exposed beyond loopback: $(printf '%s' "$bad" | tr '\n' ' ')"
    return 1
  fi
  ok "port ${port} is loopback-only"
}

wait_public_endpoint() {
  local timeout="${DSH_PUBLIC_CHECK_TIMEOUT:-90}" deadline code url ts_ip
  local resolve_args=()
  url="https://${DSH_PUBLIC_HOST}/"
  # Prefer normal DNS (validates MagicDNS). If local DNS cannot resolve the
  # tailnet name, pin it to this node's tailnet IPv4 while still validating
  # the HTTPS certificate for DSH_PUBLIC_HOST.
  ts_ip="$(tailscale ip -4 2>/dev/null | head -n1 || true)"
  if [[ -n "$ts_ip" ]]; then
    resolve_args=(--resolve "${DSH_PUBLIC_HOST}:${DSH_PUBLIC_HTTPS_PORT:-443}:${ts_ip}")
  fi
  deadline=$(( $(date +%s) + timeout ))
  while :; do
    code="$(http_code "$url")"
    if [[ "$code" == "000" && ${#resolve_args[@]} -gt 0 ]]; then
      code="$(http_code "$url" "${resolve_args[@]}")"
    fi
    # Caddy Basic Auth challenge should yield 401 without credentials.
    if [[ "$code" == "401" ]]; then
      ok "public endpoint reachable over HTTPS: ${url} (HTTP 401 without credentials, as expected)"
      return 0
    fi
    if [[ "$(date +%s)" -ge "$deadline" ]]; then
      err "public HTTPS check failed for ${url}: last HTTP ${code} (expected 401 from Basic Auth). Check MagicDNS, Tailscale HTTPS, and 'tailscale serve status'."
      return 1
    fi
    sleep 3
  done
}

verify_runtime() {
  local rc=0 code gateway rev cid

  # 1. Containers present and running.
  for svc in deepseek-harness vpn-gateway; do
    if [[ -z "$(compose_container_id "$svc" || true)" ]]; then
      err "container for service $svc not found"
      rc=1
    fi
  done

  # 2. Host ports must never be published beyond loopback.
  assert_loopback_port "${DSH_WEB_PORT:-3080}" || rc=1
  assert_loopback_port "${DSH_DESKTOP_PORT:-6080}" || rc=1
  assert_loopback_port "${DSH_GATEWAY_PORT:-8080}" || rc=1

  # 3. DSH web requires its own auth even on loopback.
  code="$(http_code "http://127.0.0.1:${DSH_WEB_PORT:-3080}/")"
  if [[ "$code" == "401" ]]; then
    ok "DSH web loopback endpoint: HTTP 401 without token"
  else
    err "DSH web loopback endpoint returned HTTP ${code}, expected 401"
    rc=1
  fi

  # 4. noVNC direct loopback (the gateway is the only authenticated path).
  cid="$(compose_container_id deepseek-harness || true)"
  rev=""
  if [[ -n "$cid" ]]; then
    rev="$(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$cid" | sed -n 's/^DSH_NOVNC_ASSET_REVISION=//p' | head -n1)"
  fi
  code="$(http_code "http://127.0.0.1:${DSH_DESKTOP_PORT:-6080}/vnc.html")"
  if [[ "$code" == "200" ]]; then
    ok "noVNC loopback endpoint: HTTP 200"
  else
    err "noVNC loopback endpoint returned HTTP ${code}, expected 200"
    rc=1
  fi
  if [[ -n "$rev" ]]; then
    code="$(http_code "http://127.0.0.1:${DSH_DESKTOP_PORT:-6080}/novnc-${rev}/vnc.html")"
    if [[ "$code" == "200" ]]; then
      ok "versioned noVNC asset path available: /novnc-${rev}/vnc.html"
    else
      err "versioned noVNC path /novnc-${rev}/vnc.html returned HTTP ${code}"
      rc=1
    fi
  fi

  # 5. Gateway must reject unauthenticated requests (Basic Auth challenge).
  gateway="$(http_code "http://127.0.0.1:${DSH_GATEWAY_PORT:-8080}/" -H "Host: ${DSH_PUBLIC_HOST}")"
  if [[ "$gateway" == "401" ]]; then
    ok "gateway returns HTTP 401 without Basic Auth"
  else
    err "gateway returned HTTP ${gateway}, expected 401"
    rc=1
  fi

  # 6. Wrong Host must be rejected by the gateway BEFORE Basic Auth.
  # Caddyfile wraps everything in `route` so the guard runs first: a wrong
  # Host must yield 421 even without credentials.
  code="$(http_code "http://127.0.0.1:${DSH_GATEWAY_PORT:-8080}/" -H "Host: wrong.invalid")"
  if [[ "$code" == "421" ]]; then
    ok "gateway rejects unexpected Host header (HTTP 421)"
  else
    err "gateway returned HTTP ${code} for an unexpected Host header, expected 421"
    rc=1
  fi
  code="$(http_code "http://127.0.0.1:${DSH_GATEWAY_PORT:-8080}/" -H "Host: ${DSH_PUBLIC_HOST}")"
  if [[ "$code" == "401" ]]; then
    ok "gateway accepts the declared Host and enforces Basic Auth (HTTP 401)"
  else
    err "gateway returned HTTP ${code} for the declared Host without credentials, expected 401"
    rc=1
  fi

  # 7. Public HTTPS entry through Tailscale Serve.
  wait_public_endpoint || rc=1

  return "$rc"
}

usage() {
  cat <<'EOF'
Usage: scripts/healthcheck.sh <wait|verify|all>
EOF
}

main() {
  local cmd="${1:-all}" rc=0
  case "$cmd" in
    -h|--help|help) usage; return 0 ;;
    wait|verify|all) load_deploy_env ;;
    *) usage >&2; exit 2 ;;
  esac
  case "$cmd" in
    wait) wait_healthy ;;
    verify) verify_runtime ;;
    all) wait_healthy; verify_runtime || rc=1 ;;
  esac
  return "$rc"
}

main "$@"

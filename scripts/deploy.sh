#!/usr/bin/env bash
# Deploy helpers: render config, apply Tailscale Serve, start Compose stack and
# record exactly which Docker resources belong to this installation.
#
# Usage:
#   scripts/deploy.sh render-config
#   scripts/deploy.sh tailscale-serve
#   scripts/deploy.sh up
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

load_defaults
init_paths

render_caddyfile() {
  [[ -f "$DSH_APP_DIR/config/Caddyfile" ]] || die "Caddyfile template missing"
  mkdir -p "$DSH_CONFIG_DIR"
  install -m 0644 "$DSH_APP_DIR/config/Caddyfile" "$DSH_CADDYFILE"
  ok "Caddyfile rendered: $DSH_CADDYFILE"
}

tailscale_dns_name() {
  tailscale status --json 2>/dev/null | jq -r '.Self.DNSName // empty' | sed 's/\.$//'
}

# Refuse to write over a Serve mapping that belongs to anything else.
ensure_serve_slot_free() {
  local host="$1" port="$2" target="$3" json existing funnel
  json="$(tailscale serve status --json 2>/dev/null || true)"
  if [[ -n "$json" ]] && ! printf '%s' "$json" | jq -e . >/dev/null 2>&1; then
    die "cannot parse 'tailscale serve status --json'; refusing to modify Serve configuration blindly"
  fi
  existing="$(printf '%s' "$json" | jq -r --arg k "${host}:${port}" '.Web[$k].Handlers["/"].Proxy // empty' 2>/dev/null || true)"
  if [[ -n "$existing" && "$existing" != "$target" ]]; then
    die "Tailscale Serve already maps ${host}:${port} / -> '${existing}' (not $target). Refusing to overwrite; inspect 'tailscale serve status' and free the port manually."
  fi
  funnel="$(printf '%s' "$json" | jq -r --arg k "${host}:${port}" '(.AllowFunnel // {})[$k] // false' 2>/dev/null || echo false)"
  if [[ "$funnel" == "true" ]]; then
    die "Tailscale Funnel is enabled for ${host}:${port}. Refusing to continue: DSH must never be exposed publicly. Disable Funnel first."
  fi
  printf '%s' "$existing"
}

apply_tailscale_serve() {
  local host port target existing
  need_cmd tailscale
  host="$(tailscale_dns_name)"
  [[ -n "$host" ]] || die "cannot determine Tailscale MagicDNS name; is MagicDNS enabled?"
  if [[ "$host" != "$DSH_PUBLIC_HOST" ]]; then
    die "Tailscale MagicDNS name is '${host}' but DSH_PUBLIC_HOST is '${DSH_PUBLIC_HOST}'. Update compose.env or reinstall with the correct host."
  fi
  port="${DSH_PUBLIC_HTTPS_PORT:-443}"
  target="http://127.0.0.1:${DSH_GATEWAY_PORT:-8080}"
  existing="$(ensure_serve_slot_free "$host" "$port" "$target")"
  if [[ "$existing" == "$target" ]]; then
    ok "Tailscale Serve already configured: https://${host}/ -> ${target}"
    return 0
  fi
  log "configuring Tailscale Serve: https://${host}:${port}/ -> ${target}"
  if grep -q -- '--https' <<<"$(tailscale serve --help 2>&1)"; then
    tailscale serve --bg --https="$port" "$target" || die "tailscale serve failed"
  else
    tailscale serve --bg "$target" || die "tailscale serve failed"
  fi
  if grep -qF -- "$target" <<<"$(tailscale serve status 2>/dev/null)"; then
    ok "Tailscale Serve configured: https://${host}/ -> ${target}"
  else
    warn "tailscale serve returned success but 'tailscale serve status' does not show $target; verify manually"
  fi
}

remove_tailscale_serve() {
  local host port target json current
  have_cmd tailscale || return 0
  host="$(tailscale_dns_name)"
  port="${DSH_PUBLIC_HTTPS_PORT:-443}"
  target="http://127.0.0.1:${DSH_GATEWAY_PORT:-8080}"
  json="$(tailscale serve status --json 2>/dev/null || true)"
  current="$(printf '%s' "$json" | jq -r --arg k "${host}:${port}" '.Web[$k].Handlers["/"].Proxy // empty' 2>/dev/null || true)"
  if [[ "$current" != "$target" ]]; then
    log "Tailscale Serve root for ${host}:${port} is not ours ('${current:-empty}'); leaving it untouched"
    return 0
  fi
  if grep -q -- '--https' <<<"$(tailscale serve --help 2>&1)"; then
    tailscale serve --https="$port" off 2>/dev/null || warn "could not remove Tailscale Serve mapping automatically; run: tailscale serve status"
  else
    warn "older tailscale serve CLI: remove the mapping manually if needed (tailscale serve status)"
  fi
}

compose_up() {
  dsh_compose config -q || die "merged compose configuration is invalid"
  log "starting DSH stack (project: ${DSH_PROJECT_NAME:-dsh})"
  dsh_compose up -d --no-build --remove-orphans || die "docker compose up failed"
}

record_runtime_resources() {
  local svc cid name id vol
  for svc in deepseek-harness vpn-gateway; do
    cid="$(compose_container_id "$svc" || true)"
    if [[ -n "$cid" ]]; then
      name="$(docker inspect -f '{{.Name}}' "$cid" | sed 's|^/||')"
      manifest_add_resource containers "$name" "$cid"
    fi
  done
  while read -r id name; do
    [[ -n "$name" ]] || continue
    manifest_add_resource networks "$name" "$id"
  done < <(docker network ls --filter "label=com.docker.compose.project=${DSH_PROJECT_NAME}" --format '{{.ID}} {{.Name}}')
  while read -r vol; do
    [[ -n "$vol" ]] || continue
    docker volume inspect "$vol" >/dev/null 2>&1 || continue
    if manifest_pre_existed volumes "$vol"; then
      continue
    fi
    if ! manifest_has_resource volumes "$vol"; then
      if volume_has_managed_label "$vol"; then
        manifest_add_resource volumes "$vol" "$vol"
      else
        warn "volume $vol was created but lacks ${DSH_MANAGED_LABEL}=${DSH_MANAGED_VALUE}; it will NOT be removed on rollback"
      fi
    fi
  done < <(compose_volume_names)
}

usage() {
  cat <<'EOF'
Usage:
  scripts/deploy.sh render-config
  scripts/deploy.sh tailscale-serve
  scripts/deploy.sh remove-tailscale-serve
  scripts/deploy.sh up
EOF
}

main() {
  case "${1:-}" in
    render-config) render_caddyfile ;;
    tailscale-serve) apply_tailscale_serve ;;
    remove-tailscale-serve) remove_tailscale_serve ;;
    up)
      render_caddyfile
      compose_up
      record_runtime_resources
      apply_tailscale_serve
      ;;
    -h|--help|help|"") usage ;;
    *) usage >&2; exit 2 ;;
  esac
}

main "$@"

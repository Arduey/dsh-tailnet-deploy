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
  [[ -f "$DSH_APP_DIR/config/Caddyfile" ]] || die "缺少 Caddyfile 模板"
  mkdir -p "$DSH_CONFIG_DIR"
  install -m 0644 "$DSH_APP_DIR/config/Caddyfile" "$DSH_CADDYFILE"
  ok "Caddyfile 已生成：$DSH_CADDYFILE"
}

tailscale_dns_name() {
  tailscale status --json 2>/dev/null | jq -r '.Self.DNSName // empty' | sed 's/\.$//'
}

# Refuse to write over a Serve mapping that belongs to anything else.
ensure_serve_slot_free() {
  local host="$1" port="$2" target="$3" json existing funnel
  json="$(tailscale serve status --json 2>/dev/null || true)"
  if [[ -n "$json" ]] && ! printf '%s' "$json" | jq -e . >/dev/null 2>&1; then
    die "无法解析 'tailscale serve status --json'，拒绝盲目修改 Serve 配置"
  fi
  existing="$(printf '%s' "$json" | jq -r --arg k "${host}:${port}" '.Web[$k].Handlers["/"].Proxy // empty' 2>/dev/null || true)"
  if [[ -n "$existing" && "$existing" != "$target" ]]; then
    die "Tailscale Serve 已将 ${host}:${port} / 映射到 '${existing}'（不是 $target）。拒绝覆盖；请用 'tailscale serve status' 检查并手动释放端口。"
  fi
  funnel="$(printf '%s' "$json" | jq -r --arg k "${host}:${port}" '(.AllowFunnel // {})[$k] // false' 2>/dev/null || echo false)"
  if [[ "$funnel" == "true" ]]; then
    die "Tailscale Funnel 已对 ${host}:${port} 启用。拒绝继续：DSH 绝不暴露到公网。请先关闭 Funnel。"
  fi
  printf '%s' "$existing"
}

apply_tailscale_serve() {
  local host port target existing
  need_cmd tailscale
  host="$(tailscale_dns_name)"
  [[ -n "$host" ]] || die "无法确定 Tailscale MagicDNS 名称，是否已启用 MagicDNS？"
  if [[ "$host" != "$DSH_PUBLIC_HOST" ]]; then
    die "Tailscale MagicDNS 名称为 '${host}'，但 DSH_PUBLIC_HOST 为 '${DSH_PUBLIC_HOST}'。请修改 compose.env 或用正确主机名重装。"
  fi
  port="${DSH_PUBLIC_HTTPS_PORT:-443}"
  target="http://127.0.0.1:${DSH_GATEWAY_PORT:-8080}"
  existing="$(ensure_serve_slot_free "$host" "$port" "$target")"
  if [[ "$existing" == "$target" ]]; then
    ok "Tailscale Serve 已配置：https://${host}/ -> ${target}"
    return 0
  fi
  log "配置 Tailscale Serve：https://${host}:${port}/ -> ${target}"
  if grep -q -- '--https' <<<"$(tailscale serve --help 2>&1)"; then
    tailscale serve --bg --https="$port" "$target" || die "tailscale serve 执行失败"
  else
    tailscale serve --bg "$target" || die "tailscale serve 执行失败"
  fi
  if grep -qF -- "$target" <<<"$(tailscale serve status 2>/dev/null)"; then
    ok "Tailscale Serve 已配置：https://${host}/ -> ${target}"
  else
    warn "tailscale serve 返回成功但 'tailscale serve status' 未显示 $target；请手动确认"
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
    log "Tailscale Serve 中 ${host}:${port} 的根映射不属于本实例（'${current:-空}'），保持不动"
    return 0
  fi
  if grep -q -- '--https' <<<"$(tailscale serve --help 2>&1)"; then
    tailscale serve --https="$port" off 2>/dev/null || warn "未能自动移除 Tailscale Serve 映射；请运行 tailscale serve status 检查"
  else
    warn "旧版 tailscale serve CLI：如需要请手动移除映射（tailscale serve status）"
  fi
}

compose_up() {
  dsh_compose config -q || die "合并后的 Compose 配置无效"
  log "启动 DSH 服务栈（项目：${DSH_PROJECT_NAME:-dsh}）"
  dsh_compose up -d --no-build --remove-orphans || die "docker compose up 失败"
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
        warn "数据卷 $vol 已创建但缺少 ${DSH_MANAGED_LABEL}=${DSH_MANAGED_VALUE}，回滚时不会被删除"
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
      load_deploy_env
      render_caddyfile
      ensure_free_ports
      compose_up
      record_runtime_resources
      apply_tailscale_serve
      ;;
    -h|--help|help|"") usage ;;
    *) usage >&2; exit 2 ;;
  esac
}

main "$@"

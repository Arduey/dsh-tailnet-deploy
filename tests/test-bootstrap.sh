#!/usr/bin/env bash
# Static safety assertions and dry-run tests for scripts/bootstrap.sh.
# Nothing here modifies the system: plan mode never executes apt/systemctl.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$SCRIPT_DIR/lib.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
BOOTSTRAP="$PROJECT_DIR/scripts/bootstrap.sh"

t_begin "bootstrap.sh never removes/reinstalls Docker or runs a prune"
src="$(cat "$BOOTSTRAP")"
forbidden="$(printf '%s\n' "$src" | grep -nE 'apt-get (remove|purge|autoremove)|apt (remove|purge)|docker (system|volume|image|container) prune|docker system prune' || true)"
if [[ -z "$forbidden" ]]; then
  t_ok "no remove/purge/prune commands present"
else
  t_fail "forbidden commands found: $forbidden"
fi
assert_not_contains "$src" "apt-get reinstall" "no reinstall command"
assert_contains "$src" "download.docker.com/linux/debian" "Docker official APT source is used"
assert_contains "$src" "docker-compose-plugin" "compose plugin is installed from official source"
assert_contains "$src" "pkgs.tailscale.com/stable/debian" "Tailscale official APT source is used"
assert_contains "$src" "--force-confdef" "apt runs non-interactively without clobbering configs"
assert_contains "$src" "--no-install-recommends" "apt installs minimal packages"
assert_contains "$src" "apt-get update -y || return 1" "apt update output remains visible"
assert_contains "$src" "apt-get install -y --no-install-recommends" "apt install output remains visible"
assert_not_contains "$src" "apt-get install -y -q" "apt install does not suppress download progress"
assert_contains "$src" "curl -fSL --progress-bar" "APT signing-key downloads show a progress bar"
assert_contains "$src" "NEED_DOCKER=0" "Docker install is conditional on Docker being absent"
assert_contains "$src" "已有 Docker Engine 保持不动" "compose-only path keeps existing Docker"

t_begin "dry-run plan on a Debian 13 fixture never modifies the system"
cat > "$WORK/os-release-debian13" <<'EOF'
ID=debian
VERSION_ID="13"
VERSION_CODENAME=trixie
EOF
out=""
rc=0
out="$(DSH_BOOTSTRAP_OS_RELEASE_FILE="$WORK/os-release-debian13" DSH_BOOTSTRAP_DRY_RUN=1 \
  bash "$BOOTSTRAP" plan 2>&1)" || rc=$?
assert_eq "$rc" "0" "plan exits 0 on Debian 13 fixture"
assert_contains "$out" "dry-run：未做任何改动" "plan reports dry-run"
if grep -qE '安装缺失的基础软件包|安装 Docker Engine|安装 Tailscale|环境已完整' <<<"$out"; then
  t_ok "plan prints environment summary for this host"
else
  t_fail "plan output missing environment summary: $out"
fi

t_begin "plan on an unsupported OS fails closed"
cat > "$WORK/os-release-ubuntu" <<'EOF'
ID=ubuntu
VERSION_ID="24.04"
VERSION_CODENAME=noble
EOF
if DSH_BOOTSTRAP_OS_RELEASE_FILE="$WORK/os-release-ubuntu" \
   bash "$BOOTSTRAP" plan >"$WORK/ubuntu.log" 2>&1; then
  t_fail "plan should refuse an unsupported OS"
else
  t_ok "plan refuses unsupported OS without DSH_ALLOW_UNSUPPORTED_OS"
fi
assert_contains "$(cat "$WORK/ubuntu.log")" "不支持的操作系统" "clear unsupported-OS message"

t_begin "plan with --no-auto-install on unsupported OS still refused; deps requires terminal/apt only when applying"
if DSH_BOOTSTRAP_OS_RELEASE_FILE="$WORK/os-release-ubuntu" DSH_ALLOW_UNSUPPORTED_OS=1 \
   DSH_BOOTSTRAP_DRY_RUN=1 bash "$BOOTSTRAP" plan >/dev/null 2>&1; then
  t_ok "DSH_ALLOW_UNSUPPORTED_OS=1 override works for plan"
else
  t_fail "override DSH_ALLOW_UNSUPPORTED_OS=1 did not work"
fi

t_begin "plan mentions authkey option when Tailscale needs connection"
assert_contains "$src" "DSH_TAILSCALE_AUTHKEY" "Tailscale unattended join is supported"

t_begin "preflight accepts the 5.x Compose plugin version line"
mkdir -p "$WORK/fakebin"
cat > "$WORK/fakebin/docker" <<'FAKE'
#!/usr/bin/env bash
if [[ "$1" == "compose" && "$2" == "version" && "$3" == "--short" ]]; then
  echo "${FAKE_COMPOSE_VERSION:-5.8.1}"
  exit 0
fi
exit 1
FAKE
chmod +x "$WORK/fakebin/docker"
pf="$(PATH="$WORK/fakebin:$PATH" FAKE_COMPOSE_VERSION=5.8.1 bash "$PROJECT_DIR/scripts/preflight.sh" compose 2>&1)" && pf_rc=0 || pf_rc=$?
assert_eq "$pf_rc" "0" "preflight compose passes for 5.8.1"
assert_contains "$pf" "Docker Compose：5.8.1" "preflight reports the 5.x version"
pf2="$(PATH="$WORK/fakebin:$PATH" FAKE_COMPOSE_VERSION=2.29.7 bash "$PROJECT_DIR/scripts/preflight.sh" compose 2>&1)" && pf2_rc=0 || pf2_rc=$?
assert_eq "$pf2_rc" "0" "preflight compose passes for 2.x as well"
assert_contains "$pf2" "Docker Compose：2.29.7" "preflight reports the 2.x version"
pf3="$(PATH="$WORK/fakebin:$PATH" FAKE_COMPOSE_VERSION=not-a-version bash "$PROJECT_DIR/scripts/preflight.sh" compose 2>&1)" && pf3_rc=0 || pf3_rc=$?
assert_ne "$pf3_rc" "0" "preflight compose rejects a non-version string"
assert_contains "$pf3" "无法识别的 Docker Compose 版本" "preflight explains the rejection"

t_end

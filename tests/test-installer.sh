#!/usr/bin/env bash
# Tests for scripts/build-installer.sh: single-file self-extracting installer
# generation, repository baking, checksum, `--help` execution and bad input.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$SCRIPT_DIR/lib.sh"

skip_all_unless tar
skip_all_unless base64
skip_all_unless sha256sum

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
BUILDER="$PROJECT_DIR/scripts/build-installer.sh"

t_begin "build a single-file installer"
out="$WORK/dist/installer.sh"
rc=0
build_log="$(bash "$BUILDER" --version 0.1.0-ci --repo ci-owner/dsh-tailnet-deploy --out "$out" 2>&1)" || rc=$?
assert_eq "$rc" "0" "build-installer exits 0"
if [[ -x "$out" ]]; then t_ok "installer file created and executable"; else t_fail "installer missing: $out"; fi
if [[ -n "$build_log" ]]; then :; fi
if [[ -f "${out}.sha256" ]]; then
  if ( cd "$WORK/dist" && sha256sum -c installer.sh.sha256 >/dev/null 2>&1 ); then
    t_ok "sha256 sidecar verifies"
  else
    t_fail "sha256 sidecar verification failed"
  fi
else
  t_fail "sha256 sidecar missing"
fi

t_begin "generated installer is valid bash and embeds the project"
assert_success "bash -n accepts the generated installer" bash -n "$out"
payload_defaults="$(awk '/^__DSH_TAILNET_DEPLOY_PAYLOAD__$/{exit} f{print} /^base64 -d /{f=1}' "$out" \
  | base64 -d | tar -xzf - -O dsh-tailnet-deploy/config/defaults.env)"
assert_contains "$payload_defaults" "DSH_DEPLOY_REPO=ci-owner/dsh-tailnet-deploy" "repo baked into DSH_DEPLOY_REPO"
assert_contains "$payload_defaults" "https://github.com/ci-owner/dsh-tailnet-deploy/releases/latest/download/" "release URL template baked with real repo"
assert_not_contains "$payload_defaults" "OWNER/dsh-tailnet-deploy" "no repository placeholder remains in payload"
assert_not_contains "$payload_defaults" "Arduey/dsh-tailnet-deploy" "existing repository reference is replaced in rebuilt installer"
list="$(awk '/^__DSH_TAILNET_DEPLOY_PAYLOAD__$/{exit} f{print} /^base64 -d /{f=1}' "$out" | base64 -d | tar -tzf -)"
assert_contains "$list" "dsh-tailnet-deploy/install.sh" "payload contains install.sh"
assert_contains "$list" "dsh-tailnet-deploy/scripts/bootstrap.sh" "payload contains bootstrap.sh"
assert_contains "$list" "dsh-tailnet-deploy/scripts/image-pull.sh" "payload contains image-pull.sh"

t_begin "extracted installer supports --help without touching the system"
help_out="$(bash "$out" --help 2>&1)" || true
assert_contains "$help_out" "DSH Easy Deploy" "installer --help shows install.sh usage"
assert_contains "$help_out" "--restore PATH" "installer forwards install.sh options"

t_begin "invalid repository argument is rejected"
assert_failure "repo without owner is rejected" bash "$BUILDER" --version 0.1.0 --repo "noslash" --out "$WORK/bad1.sh"
assert_failure "repo with spaces is rejected" bash "$BUILDER" --version 0.1.0 --repo "bad owner/repo" --out "$WORK/bad2.sh"
if [[ ! -e "$WORK/bad1.sh" && ! -e "$WORK/bad2.sh" ]]; then
  t_ok "rejected builds leave no output file"
else
  t_fail "rejected builds produced output"
fi

t_begin "tailscale/deb bootstrap config is referenced in installer payload"
assert_contains "$list" "dsh-tailnet-deploy/config/tailscale-serve.conf" "payload contains tailscale-serve.conf"
assert_contains "$list" "dsh-tailnet-deploy/config/Caddyfile" "payload contains Caddyfile"

t_begin "Caddyfile orders the Host guard before basic_auth inside route"
caddy="$(cat "$PROJECT_DIR/config/Caddyfile")"
assert_contains "$caddy" "route {" "Caddyfile uses a route block to fix directive order"
guard_line="$(grep -n 'not host' "$PROJECT_DIR/config/Caddyfile" | head -n1 | cut -d: -f1)"
auth_line="$(grep -n 'basic_auth' "$PROJECT_DIR/config/Caddyfile" | grep -v '^[0-9]*:[[:space:]]*#' | head -n1 | cut -d: -f1)"
if [[ -n "$guard_line" && -n "$auth_line" && "$guard_line" -lt "$auth_line" ]]; then
  t_ok "Host guard appears before basic_auth (guard line $guard_line < auth line $auth_line)"
else
  t_fail "Host guard must appear before basic_auth (guard=${guard_line:-missing} auth=${auth_line:-missing})"
fi
assert_contains "$caddy" "respond @wrong_host 421" "wrong Host responds 421"

t_begin "healthcheck asserts 421 for wrong Host without credentials"
hc="$(cat "$PROJECT_DIR/scripts/healthcheck.sh")"
assert_contains "$hc" 'Host: wrong.invalid' "healthcheck sends a wrong Host"
assert_contains "$hc" '网关拒绝异常 Host 头（HTTP 421）' "healthcheck expects 421 for wrong Host"
assert_not_contains "$hc" '-u "probe:wrong"' "healthcheck no longer relies on throwaway credentials"

t_begin "bcrypt hash generation no longer depends on caddy hash-password"
ip="$(cat "$PROJECT_DIR/scripts/image-pull.sh")"
assert_contains "$ip" "htpasswd -nbBC 14" "htpasswd is the first bcrypt strategy"
assert_contains "$ip" "python3 with the bcrypt module" "python3 bcrypt fallback documented"
assert_contains "$ip" "older Caddy releases; not" "caddy hash-password is documented as legacy-only"
# The generator must try htpasswd before docker, and must validate the hash.
ht_line=$(grep -n 'htpasswd -nbBC 14' "$PROJECT_DIR/scripts/image-pull.sh" | head -n1 | cut -d: -f1)
docker_line=$(grep -n 'hash-password --plaintext' "$PROJECT_DIR/scripts/image-pull.sh" | head -n1 | cut -d: -f1)
if [[ -n "$ht_line" && -n "$docker_line" && "$ht_line" -lt "$docker_line" ]]; then
  t_ok "htpasswd strategy is tried before the legacy caddy image path"
else
  t_fail "htpasswd must be tried before caddy hash-password (ht=$ht_line docker=$docker_line)"
fi
assert_contains "$ip" "_is_bcrypt_hash" "generated hash is validated"

t_end

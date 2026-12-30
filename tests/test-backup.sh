#!/usr/bin/env bash
# Tests for env-file helpers, checksum generation and a synthetic backup bundle
# passing verify-migration.sh verify-package.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$SCRIPT_DIR/lib.sh"

skip_all_unless jq

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export DSH_BASE_DIR="$WORK/base"

t_begin "file_env_set/file_env_get preserve bcrypt-style values"
(
  source "$PROJECT_DIR/scripts/common.sh"
  load_defaults; init_paths
  f="$DSH_BASE_DIR/config/test.env"
  # shellcheck disable=SC2016 # literal bcrypt value
  file_env_set "$f" DSH_GATEWAY_PASSWORD_HASH '$2a$14$abc/def.ghiJKL0123456789'
  file_env_set "$f" DSH_PUBLIC_HOST 'dsh.example.ts.net'
  file_env_set "$f" DSH_PUBLIC_HOST 'new.example.ts.net'
  got="$(file_env_get "$f" DSH_GATEWAY_PASSWORD_HASH)"
  # shellcheck disable=SC2016 # literal bcrypt value, not shell expansion
  [[ "$got" == '$2a$14$abc/def.ghiJKL0123456789' ]] || { echo "hash mismatch: $got" >&2; exit 1; }
  got_host="$(file_env_get "$f" DSH_PUBLIC_HOST)"
  # shellcheck disable=SC2016
  [[ "$got_host" == 'new.example.ts.net' ]] || { echo "host mismatch: $got_host" >&2; exit 1; }
  count="$(grep -c '^DSH_PUBLIC_HOST=' "$f")"
  [[ "$count" == "1" ]] || { echo "duplicate keys: $count" >&2; exit 1; }
)
assert_eq "$?" "0" "env helpers preserve values and replace existing keys"

t_begin "bcrypt value survives bash sourcing without expansion"
val="$(bash -c '
  set -Eeuo pipefail
  source "'"$PROJECT_DIR"'/scripts/common.sh"
  file_env_get "'"$DSH_BASE_DIR"'/config/test.env" DSH_GATEWAY_PASSWORD_HASH
')"
# shellcheck disable=SC2016 # expected bcrypt literal
assert_eq "$val" '$2a$14$abc/def.ghiJKL0123456789' "sourced bcrypt hash is literal"

t_begin "write-checksums detects modification"
mkdir -p "$WORK/bundle/volumes"
printf 'alpha\n' > "$WORK/bundle/compose.yaml"
printf 'beta\n' > "$WORK/bundle/volumes/vol_dsh-home.tar.gz"
bash "$PROJECT_DIR/scripts/backup.sh" write-checksums "$WORK/bundle" >/dev/null
if ( cd "$WORK/bundle" && sha256sum -c checksums.sha256 >/dev/null 2>&1 ); then
  t_ok "fresh checksums verify"
else
  t_fail "fresh checksums failed"
fi
printf 'tampered\n' >> "$WORK/bundle/compose.yaml"
if ( cd "$WORK/bundle" && sha256sum -c checksums.sha256 >/dev/null 2>&1 ); then
  t_fail "tampered file still passed checksums"
else
  t_ok "modified file fails checksum verification"
fi

t_begin "synthetic backup bundle passes verify-package"
bundle="$WORK/pkgdir/backup"
make_synthetic_bundle "$bundle" backup
write_bundle_checksums "$bundle"
package_fixture_bundle "$bundle" backup "$WORK/out/dsh-backup-test.tar.gz"
assert_success "verify-package accepts a valid backup bundle" \
  bash "$PROJECT_DIR/scripts/verify-migration.sh" verify-package "$WORK/out/dsh-backup-test.tar.gz"

t_begin "synthetic migration bundle with image metadata passes verify-package"
bundle2="$WORK/pkgdir2/migration"
make_synthetic_bundle "$bundle2" migration
jq '.images_included = true' "$bundle2/manifest.json" > "$bundle2/manifest.json.tmp" && mv "$bundle2/manifest.json.tmp" "$bundle2/manifest.json"
printf 'not-a-real-image-tar' > "$bundle2/images.tar"
printf 'ghcr.io/runzhliu/deepseek-harness:0.4.0-rc.1-r2@sha256:%064d\n' 0 > "$bundle2/image-digests.txt"
write_bundle_checksums "$bundle2"
package_fixture_bundle "$bundle2" migration "$WORK/out/dsh-migration-test.tar.gz"
assert_success "verify-package accepts a valid migration bundle" \
  bash "$PROJECT_DIR/scripts/verify-migration.sh" verify-package "$WORK/out/dsh-migration-test.tar.gz"

t_end

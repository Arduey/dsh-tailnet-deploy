#!/usr/bin/env bash
# Negative tests for package verification / restore safety:
# tampering, outer checksum mismatch, missing volumes, unsafe paths, encrypted
# package outer checksum handling.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib.sh
source "$SCRIPT_DIR/lib.sh"

skip_all_unless jq

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export DSH_BASE_DIR="$WORK/base"

build_valid_package() {
  local bundle="$WORK/src/migration" out="$1"
  rm -rf "$WORK/src"
  make_synthetic_bundle "$bundle" migration
  write_bundle_checksums "$bundle"
  package_fixture_bundle "$bundle" migration "$out"
}

t_begin "outer SHA256 mismatch is rejected"
build_valid_package "$WORK/ok.tar.gz"
cp "$WORK/ok.tar.gz" "$WORK/tampered.tar.gz"
printf 'x' >> "$WORK/tampered.tar.gz"
cp "$WORK/ok.tar.gz.sha256" "$WORK/tampered.tar.gz.sha256"
assert_failure "tampered outer archive fails verify-package" \
  bash "$PROJECT_DIR/scripts/verify-migration.sh" verify-package "$WORK/tampered.tar.gz"

t_begin "missing outer checksum sidecar is allowed with warning only"
cp "$WORK/ok.tar.gz" "$WORK/nosidecar.tar.gz"
out="$(bash "$PROJECT_DIR/scripts/verify-migration.sh" verify-package "$WORK/nosidecar.tar.gz" 2>&1 || true)"
assert_contains "$out" "no .sha256 sidecar" "warning emitted when sidecar missing"
assert_contains "$out" "package verified" "inner checks still pass"

t_begin "inner tampering with regenerated outer checksum is rejected"
bundle="$WORK/src/migration"
printf '\n# injected\n' >> "$bundle/compose.yaml"
package_fixture_bundle "$bundle" migration "$WORK/inner-tampered.tar.gz"
assert_failure "inner tamper fails verify-package even with fresh outer sha256" \
  bash "$PROJECT_DIR/scripts/verify-migration.sh" verify-package "$WORK/inner-tampered.tar.gz"

t_begin "missing volume archive is rejected"
build_valid_package "$WORK/ok2.tar.gz"
rm -f "$WORK/src/migration/volumes/vol_dsh-home.tar.gz"
write_bundle_checksums "$WORK/src/migration"
package_fixture_bundle "$WORK/src/migration" migration "$WORK/missing-vol.tar.gz"
assert_failure "missing volume archive fails verification" \
  bash "$PROJECT_DIR/scripts/verify-migration.sh" verify-package "$WORK/missing-vol.tar.gz"

t_begin "unsafe paths in package are rejected"
mkdir -p "$WORK/evil/root"
printf 'escape\n' > "$WORK/evil/root/file"
tar -C "$WORK/evil" -czf "$WORK/unsafe.tar.gz" -P ../evil/root/file 2>/dev/null || {
  # fall back to a tarball with a .. component built via transform
  tar -C "$WORK/evil/root" -czf "$WORK/unsafe.tar.gz" --transform='s|file|../file|' file
}
if grep -q '\.\.' <<<"$(tar -tzf "$WORK/unsafe.tar.gz" 2>/dev/null)"; then
  assert_failure "package containing .. paths fails verification" \
    bash "$PROJECT_DIR/scripts/verify-migration.sh" verify-package "$WORK/unsafe.tar.gz"
else
  t_skip "could not construct an unsafe tar on this platform"
fi

t_begin "encrypted package: outer checksum only"
printf 'encrypted-bytes' > "$WORK/pkg.tar.gz.enc"
( cd "$WORK" && sha256sum pkg.tar.gz.enc > pkg.tar.gz.enc.sha256 )
assert_success "encrypted package with valid sidecar passes" \
  bash "$PROJECT_DIR/scripts/verify-migration.sh" verify-package "$WORK/pkg.tar.gz.enc"
printf 'tamper' >> "$WORK/pkg.tar.gz.enc"
assert_failure "modified encrypted package fails" \
  bash "$PROJECT_DIR/scripts/verify-migration.sh" verify-package "$WORK/pkg.tar.gz.enc"

t_begin "missing manifest is rejected"
mkdir -p "$WORK/nomani/migration"
printf 'x\n' > "$WORK/nomani/migration/compose.yaml"
tar -C "$WORK/nomani" -czf "$WORK/nomanifest.tar.gz" migration
assert_failure "package without manifest.json fails" \
  bash "$PROJECT_DIR/scripts/verify-migration.sh" verify-package "$WORK/nomanifest.tar.gz"

t_end

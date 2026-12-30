#!/usr/bin/env bash
# Pull and verify container images, with registry fallback:
#   DSH:    GHCR -> Docker Hub -> manual OCI/Docker archive
#   Caddy:  Docker Hub -> local image -> GitHub Release archive -> manual archive
# Verification is never tag-only: architecture, image labels, image digest,
# and (for Caddy) the binary version are checked. The installer refuses to
# proceed with an unverified image.
#
# Usage:
#   scripts/image-pull.sh dsh [--archive PATH]
#   scripts/image-pull.sh caddy [--archive PATH]
#   scripts/image-pull.sh hash <plaintext-password>
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

load_defaults
init_paths

MANUAL_ARCHIVE=""

archive_path() {
  local path=$1
  [[ -n "$path" ]] || return 1
  [[ -f "$path" ]] || die "image archive not found: $path"
  printf '%s' "$path"
}

image_arch() {
  docker image inspect --format '{{.Architecture}}' "$1" 2>/dev/null
}

require_amd64_image() {
  local img="$1" arch
  arch="$(image_arch "$img")"
  [[ -n "$arch" ]] || { err "image not present locally: $img"; return 1; }
  if [[ "$arch" != "amd64" ]]; then
    err "image $img has architecture '${arch}', this release requires amd64"
    return 1
  fi
}

image_label() {
  docker image inspect --format "{{index .Config.Labels \"$2\"}}" "$1" 2>/dev/null || true
}

image_digests() {
  docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$1" 2>/dev/null | sed '/^$/d'
}

# Print the sha256 digest of an image's RepoDigests, or empty if none.
image_digest_sha256() {
  local img="$1"
  image_digests "$img" | awk -F@ 'NF==2 {print $2; exit}'
}

verify_pinned_digest() {
  local img="$1" pin="$2" digest
  digest="$(image_digest_sha256 "$img")"
  if [[ -z "$pin" ]]; then
    if [[ -n "$digest" ]]; then
      warn "no digest pin configured yet: $img resolves to $digest (fill the pin in config/defaults.env after verification)"
    else
      warn "no digest pin configured and no RepoDigest present (image loaded from an archive?)"
    fi
    return 0
  fi
  if [[ -z "$digest" ]]; then
    err "digest pin is set ($pin) but $img has no RepoDigest (local archive?). Refusing to proceed."
    return 1
  fi
  if [[ "$digest" != "$pin" ]]; then
    err "image digest mismatch for $img: got $digest, pinned $pin"
    return 1
  fi
  ok "image digest verified: $img@$digest"
}

verify_dsh_image() {
  local img="$1" label_ver npm_label digest
  require_amd64_image "$img" || return 1
  label_ver="$(image_label "$img" 'org.opencontainers.image.version')"
  if [[ "$label_ver" != "$DSH_IMAGE_VERSION" ]]; then
    err "image version label mismatch for $img: label='${label_ver}', expected '${DSH_IMAGE_VERSION}'"
    return 1
  fi
  npm_label="$(image_label "$img" 'io.github.runzhliu.deepseek-harness.upstream.npm')"
  if [[ -n "$npm_label" && "$npm_label" != *"@deepseek-ai/dsh@${DSH_VERSION}"* ]]; then
    err "image DSH version label mismatch for $img: ${npm_label} does not contain @deepseek-ai/dsh@${DSH_VERSION}"
    return 1
  fi
  digest="$(image_digest_sha256 "$img")"
  verify_pinned_digest "$img" "${DSH_IMAGE_DIGEST_AMD64:-}" || return 1
  ok "DSH image verified: $img (amd64, DSH ${DSH_VERSION}, image ${DSH_IMAGE_VERSION}${digest:+, digest $digest})"
}

load_image_archive() {
  local archive="$1" out ref
  archive="$(archive_path "$archive")" || return 1
  out="$(docker load -i "$archive" 2>&1)" || { err "docker load failed for $archive: $out"; return 1; }
  ref="$(printf '%s\n' "$out" | sed -n 's/^Loaded image: //p' | tail -n1)"
  if [[ -n "$ref" ]]; then
    printf '%s' "$ref"
    return 0
  fi
  # Only an image ID was printed; tag it with the canonical DSH name so the
  # rest of the pipeline has a stable reference.
  local id
  id="$(printf '%s\n' "$out" | sed -n 's/^Loaded image ID: //p' | tail -n1)"
  if [[ -n "$id" ]]; then
    docker tag "$id" "${DSH_IMAGE_REPOSITORY_GHCR}:${DSH_IMAGE_VERSION}"
    printf '%s' "${DSH_IMAGE_REPOSITORY_GHCR}:${DSH_IMAGE_VERSION}"
    return 0
  fi
  err "could not determine loaded image reference from docker load output"
  return 1
}

pull_dsh_image() {
  local candidates=("${DSH_IMAGE_REPOSITORY_GHCR}" "${DSH_IMAGE_REPOSITORY_DOCKERHUB}")
  local repo img loaded="" tried=()

  # Explicit manual archive wins when provided (offline installs).
  if [[ -n "$MANUAL_ARCHIVE" ]]; then
    log "loading manual DSH image archive: $MANUAL_ARCHIVE"
    loaded="$(load_image_archive "$MANUAL_ARCHIVE")" || return 1
    if verify_dsh_image "$loaded"; then
      file_env_set "$DSH_COMPOSE_ENV" DSH_IMAGE_REPOSITORY "${loaded%:*}"
      file_env_set "$DSH_STATE_ENV" DSH_IMAGE_DIGEST_RESOLVED "$(image_digest_sha256 "$loaded")"
      file_env_set "$DSH_STATE_ENV" DSH_IMAGE_ARCHIVE_SOURCE "$MANUAL_ARCHIVE"
      return 0
    fi
    return 1
  fi

  for repo in "${candidates[@]}"; do
    [[ -n "$repo" ]] || continue
    img="${repo}:${DSH_IMAGE_VERSION}"
    tried+=("$img")
    log "pulling DSH image: $img"
    if docker pull "$img" >/dev/null 2>&1; then
      if verify_dsh_image "$img"; then
        file_env_set "$DSH_COMPOSE_ENV" DSH_IMAGE_REPOSITORY "$repo"
        file_env_set "$DSH_STATE_ENV" DSH_IMAGE_DIGEST_RESOLVED "$(image_digest_sha256 "$img")"
        return 0
      fi
      err "pulled image failed verification: $img"
      return 1
    fi
    warn "pull failed: $img"
  done

  # Registries exhausted; look for a local archive the user may have placed.
  if have_tty; then
    local path
    path="$(prompt_value 'All registry pulls failed. Path to DSH image archive (docker save .tar), empty to abort')"
    if [[ -n "$path" ]]; then
      loaded="$(load_image_archive "$path")" || return 1
      if verify_dsh_image "$loaded"; then
        file_env_set "$DSH_COMPOSE_ENV" DSH_IMAGE_REPOSITORY "${loaded%:*}"
        file_env_set "$DSH_STATE_ENV" DSH_IMAGE_DIGEST_RESOLVED "$(image_digest_sha256 "$loaded")"
        file_env_set "$DSH_STATE_ENV" DSH_IMAGE_ARCHIVE_SOURCE "$path"
        return 0
      fi
      return 1
    fi
  fi

  err "could not obtain DSH image. Tried: ${tried[*]}. Provide an OCI/Docker archive with --archive PATH."
  return 1
}

verify_caddy_image() {
  local img="$1" local_build="${2:-0}" ver
  require_amd64_image "$img" || return 1
  ver="$(docker run --rm --network none --entrypoint caddy "$img" version 2>/dev/null | tail -n1 || true)"
  if [[ "$ver" != *"v${DSH_CADDY_IMAGE_TAG%-alpine}"* && "$ver" != *"v${DSH_CADDY_IMAGE_TAG}"* ]]; then
    err "unexpected caddy version for $img: '${ver:-<none>}' (expected v${DSH_CADDY_IMAGE_TAG%-alpine})"
    return 1
  fi
  if [[ "$local_build" == "1" ]]; then
    # Locally built FROM-scratch image: its integrity is the SHA512-pinned
    # official binary tarball, not a registry RepoDigest.
    ok "Caddy image verified (local build from SHA512-pinned official binary): $img ($ver, amd64)"
    return 0
  fi
  verify_pinned_digest "$img" "${DSH_CADDY_DIGEST_AMD64:-}" || return 1
  ok "Caddy image verified: $img ($ver, amd64)"
}

# Build a FROM-scratch Caddy image from the official GitHub release binary.
# Works even when Docker Hub is unreachable because no base image is pulled.
# Sets LOCAL_CADDY_IMAGE on success.
LOCAL_CADDY_IMAGE=""
build_caddy_from_official_binary() {
  local work archive url pin ver actual arch caddy_bin img
  LOCAL_CADDY_IMAGE=""
  need_cmd sha512sum
  ver="${CADDY_BINARY_VERSION:?missing CADDY_BINARY_VERSION}"
  pin="${CADDY_BINARY_TARBALL_SHA512_AMD64:-}"
  arch="$(uname -m)"
  if [[ "$arch" != "x86_64" ]]; then
    err "local Caddy binary build supports amd64 only (host arch: $arch)"
    return 1
  fi
  if [[ -z "$pin" ]]; then
    err "CADDY_BINARY_TARBALL_SHA512_AMD64 is empty; refusing to build an unverified binary"
    return 1
  fi
  url="${CADDY_BINARY_URL_TEMPLATE//\{arch\}/amd64}"
  work="$(mktemp -d)"
  archive="$work/caddy.tar.gz"
  log "downloading official Caddy ${ver} binary from GitHub Releases"
  if ! curl -4 -fsSL --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 300 -o "$archive" "$url"; then
    err "failed to download $url"
    rm -rf "$work"
    return 1
  fi
  actual="$(sha512sum "$archive" | awk '{print $1}')"
  if [[ "$actual" != "$pin" ]]; then
    err "Caddy binary tarball SHA512 mismatch: got $actual, pinned $pin"
    rm -rf "$work"
    return 1
  fi
  ok "Caddy binary tarball SHA512 verified"

  mkdir -p "$work/ctx"
  if ! tar -xzf "$archive" -C "$work/ctx" --no-same-owner; then
    err "failed to extract Caddy binary tarball"
    rm -rf "$work"
    return 1
  fi
  if [[ ! -f "$work/ctx/caddy" ]]; then
    caddy_bin="$(find "$work/ctx" -maxdepth 3 -type f -name caddy | head -n1 || true)"
    if [[ -n "$caddy_bin" ]]; then
      mv "$caddy_bin" "$work/ctx/caddy"
    fi
  fi
  if [[ ! -f "$work/ctx/caddy" ]]; then
    err "caddy binary not found in the official tarball"
    rm -rf "$work"
    return 1
  fi
  chmod 0755 "$work/ctx/caddy"
  if [[ -f /etc/ssl/certs/ca-certificates.crt ]]; then
    cp /etc/ssl/certs/ca-certificates.crt "$work/ctx/ca-certificates.crt"
  else
    : > "$work/ctx/ca-certificates.crt"
  fi
  printf 'root:x:0:0:root:/root:/bin/sh\n' > "$work/ctx/passwd"
  printf 'root:x:0:\n' > "$work/ctx/group"
  cat > "$work/ctx/Dockerfile" <<'DOCKERFILE'
FROM scratch
COPY caddy /usr/bin/caddy
COPY ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY passwd /etc/passwd
COPY group /etc/group
ENV XDG_DATA_HOME=/data \
    XDG_CONFIG_HOME=/config \
    HOME=/config
EXPOSE 8080 2019
ENTRYPOINT ["/usr/bin/caddy"]
CMD ["run", "--config", "/etc/caddy/Caddyfile", "--adapter", "caddyfile"]
DOCKERFILE

  img="${CADDY_BINARY_LOCAL_IMAGE:-dsh-tailnet-deploy/caddy:${ver}}"
  log "building local Caddy image ${img} from the verified official binary (FROM scratch)"
  if ! docker build -t "$img" -f "$work/ctx/Dockerfile" "$work/ctx"; then
    warn "default docker build failed; retrying with the legacy builder"
    if ! DOCKER_BUILDKIT=0 docker build -t "$img" -f "$work/ctx/Dockerfile" "$work/ctx"; then
      err "failed to build the local Caddy image"
      rm -rf "$work"
      return 1
    fi
  fi
  rm -rf "$work"
  LOCAL_CADDY_IMAGE="$img"
  return 0
}

pull_caddy_image() {
  local img="${DSH_CADDY_IMAGE_DOCKERHUB}" loaded="" url=""

  if [[ -n "$MANUAL_ARCHIVE" ]]; then
    log "loading manual Caddy image archive: $MANUAL_ARCHIVE"
    loaded="$(load_image_archive "$MANUAL_ARCHIVE")" || return 1
    if verify_caddy_image "$loaded"; then
      file_env_set "$DSH_COMPOSE_ENV" DSH_CADDY_IMAGE "$loaded"
      return 0
    fi
    return 1
  fi

  if docker image inspect "$img" >/dev/null 2>&1; then
    log "using already-present Caddy image: $img"
    if verify_caddy_image "$img"; then
      file_env_set "$DSH_COMPOSE_ENV" DSH_CADDY_IMAGE "$img"
      return 0
    fi
    return 1
  fi

  log "pulling Caddy image from Docker Hub: $img"
  if docker pull "$img" >/dev/null 2>&1 && verify_caddy_image "$img"; then
    file_env_set "$DSH_COMPOSE_ENV" DSH_CADDY_IMAGE "$img"
    file_env_set "$DSH_STATE_ENV" DSH_CADDY_SOURCE "dockerhub"
    return 0
  fi
  warn "Docker Hub pull failed for Caddy; trying GitHub Release archive"

  local release_template="${DSH_CADDY_RELEASE_URL_TEMPLATE:-}"
  if [[ "$release_template" == *"OWNER"* && -n "${DSH_DEPLOY_REPO:-}" && "$DSH_DEPLOY_REPO" != *"OWNER"* ]]; then
    release_template="https://github.com/${DSH_DEPLOY_REPO}/releases/latest/download/caddy-${DSH_CADDY_IMAGE_TAG}-{arch}.tar.gz"
  fi
  if [[ "$release_template" == *"OWNER"* || -z "$release_template" ]]; then
    log "no published Caddy release archive configured yet; skipping that route"
  else
    url="${release_template//\{arch\}/amd64}"
    local tmpdir
    tmpdir="$(mktemp -d)"
    if curl -4 -fsSL --retry 3 --connect-timeout 10 --max-time 600 -o "$tmpdir/caddy.tar.gz" "$url"; then
      if loaded="$(load_image_archive "$tmpdir/caddy.tar.gz")" && verify_caddy_image "$loaded"; then
        rm -rf "$tmpdir"
        file_env_set "$DSH_COMPOSE_ENV" DSH_CADDY_IMAGE "$loaded"
        file_env_set "$DSH_STATE_ENV" DSH_CADDY_SOURCE "github-release-archive"
        return 0
      fi
    fi
    rm -rf "$tmpdir"
  fi

  # Fully automatic route: official Caddy binary (SHA512-pinned) built into a
  # FROM-scratch image locally. Requires only GitHub reachability.
  warn "trying local build from the official Caddy ${CADDY_BINARY_VERSION:-?} binary"
  if build_caddy_from_official_binary && verify_caddy_image "$LOCAL_CADDY_IMAGE" 1; then
    file_env_set "$DSH_COMPOSE_ENV" DSH_CADDY_IMAGE "$LOCAL_CADDY_IMAGE"
    file_env_set "$DSH_STATE_ENV" DSH_CADDY_SOURCE "official-binary-local-build"
    return 0
  fi
  warn "local Caddy binary build failed"

  if have_tty; then
    local path
    path="$(prompt_value 'Docker Hub is unreachable. Path to Caddy image archive (docker save .tar), empty to abort')"
    if [[ -n "$path" ]]; then
      loaded="$(load_image_archive "$path")" || return 1
      if verify_caddy_image "$loaded"; then
        file_env_set "$DSH_COMPOSE_ENV" DSH_CADDY_IMAGE "$loaded"
        file_env_set "$DSH_STATE_ENV" DSH_CADDY_SOURCE "manual-archive"
        return 0
      fi
      return 1
    fi
  fi

  err "could not obtain Caddy image by any route (Docker Hub, release archive, official binary build, manual archive)."
  return 1
}

caddy_hash_password() {
  local plaintext="$1" img="${DSH_CADDY_IMAGE:-$DSH_CADDY_IMAGE_DOCKERHUB}" out hash
  [[ -n "$plaintext" ]] || { err "empty password"; return 1; }
  out="$(docker run --rm --network none "$img" hash-password --plaintext "$plaintext" 2>/dev/null)" || {
    err "failed to generate bcrypt hash with $img"
    return 1
  }
  # shellcheck disable=SC2016 # regex literal, not shell expansion
  hash="$(printf '%s\n' "$out" | grep -E '^\$2[aby]\$' | tail -n1)"
  [[ -n "$hash" ]] || hash="$(printf '%s\n' "$out" | tail -n1)"
  [[ "$hash" == \$2* ]] || { err "unexpected hash-password output"; return 1; }
  printf '%s' "$hash"
}

usage() {
  cat <<'EOF'
Usage:
  scripts/image-pull.sh dsh [--archive PATH]
  scripts/image-pull.sh caddy [--archive PATH]
  scripts/image-pull.sh hash <plaintext-password>
EOF
}

main() {
  local cmd="${1:-}"; shift || true
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --archive) MANUAL_ARCHIVE="${2:?missing value}"; shift 2 ;;
      --archive=*) MANUAL_ARCHIVE="${1#*=}"; shift ;;
      *) break ;;
    esac
  done
  case "$cmd" in
    dsh) pull_dsh_image ;;
    caddy) pull_caddy_image ;;
    hash)
      [[ $# -ge 1 ]] || die "usage: image-pull.sh hash <plaintext-password>"
      # Prefer the Caddy image recorded during the install (may be a fallback
      # archive reference), falling back to the pinned Docker Hub image.
      if [[ -f "$DSH_COMPOSE_ENV" ]]; then
        loaded_caddy="$(file_env_get "$DSH_COMPOSE_ENV" DSH_CADDY_IMAGE)"
        if [[ -n "$loaded_caddy" ]]; then
          DSH_CADDY_IMAGE="$loaded_caddy"
        fi
      fi
      caddy_hash_password "$1"
      ;;
    -h|--help|help|"") usage ;;
    *) usage >&2; exit 2 ;;
  esac
}

main "$@"

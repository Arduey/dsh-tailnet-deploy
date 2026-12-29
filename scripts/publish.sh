#!/usr/bin/env bash
# Publish this project to GitHub and trigger the release workflow.
#
# Requires: git, gh (GitHub CLI), `gh auth login` already completed.
#
# Usage:
#   scripts/publish.sh --repo owner/dsh-tailnet-deploy [--tag v0.1.0-beta.1] [--yes]
#
# What it does:
#   1. Replaces the OWNER/dsh-tailnet-deploy (or Arduey/dsh-tailnet-deploy)
#      repository reference in config/defaults.env and both READMEs with the
#      real repository.
#   2. Initialises git, commits everything, creates the public GitHub repo (if
#      it does not exist) and pushes the branch.
#   3. Creates and pushes an annotated tag; .github/workflows/release.yml then
#      builds and attaches the release assets:
#        - dsh-tailnet-deploy-<ver>.tar.gz (+ .sha256)
#        - dsh-tailnet-deploy-installer.sh   (+ .sha256)  <- one-line install
#        - caddy-2.11.4-alpine-amd64.tar.gz (+ .sha256) <- Docker Hub fallback
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

REPO=""
TAG=""
YES=0

usage() {
  cat <<'EOF'
Usage: scripts/publish.sh --repo <owner/name> [--tag v0.1.0-beta.1] [--yes]

Environment:
  DSH_PUBLISH_BRANCH   branch to push (default: main)
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --repo) REPO="${2:?missing value}"; shift 2 ;;
      --repo=*) REPO="${1#*=}"; shift ;;
      --tag) TAG="${2:?missing value}"; shift 2 ;;
      --tag=*) TAG="${1#*=}"; shift ;;
      --yes|-y) YES=1; shift ;;
      -h|--help|help) usage; exit 0 ;;
      *) usage >&2; die "unknown argument: $1" ;;
    esac
  done
  [[ -n "$REPO" ]] || die "--repo owner/name is required"
  [[ "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "--repo must look like owner/name (got: $REPO)"
}

main() {
  parse_args "$@"
  local branch="${DSH_PUBLISH_BRANCH:-main}"

  need_cmd git
  need_cmd gh
  if ! gh auth status >/dev/null 2>&1; then
    die "gh is not logged in. Run 'gh auth login' first, then re-run publish.sh"
  fi

  cd "$PROJECT_DIR"
  if [[ ! -d .git ]]; then
    log "initialising git repository"
    git init -q -b "$branch"
  fi

  # Bake the repository into the source tree so a plain `git clone` install
  # also has working release-based fallbacks.
  if grep -rqsE 'OWNER/dsh-tailnet-deploy|Arduey/dsh-tailnet-deploy' config/defaults.env README.md README.zh-CN.md; then
    log "replacing repository reference with ${REPO} in config and READMEs"
    sed -i "s|OWNER/dsh-tailnet-deploy|${REPO}|g; s|Arduey/dsh-tailnet-deploy|${REPO}|g" \
      config/defaults.env README.md README.zh-CN.md
  fi

  git add -A
  if ! git diff --cached --quiet; then
    if git rev-parse --verify HEAD >/dev/null 2>&1; then
      if [[ "$YES" == "1" ]] || confirm "Commit project changes before publishing?" y; then
        git commit -q -m "Prepare release${TAG:+ $TAG}"
        ok "committed project changes"
      fi
    else
      git commit -q -m "Initial commit: dsh-tailnet-deploy${TAG:+ $TAG}"
      ok "created initial commit"
    fi
  else
    log "working tree is clean"
  fi

  if gh repo view "$REPO" >/dev/null 2>&1; then
    log "GitHub repository already exists: $REPO"
    if ! git remote get-url origin >/dev/null 2>&1; then
      git remote add origin "https://github.com/${REPO}.git"
    fi
    if [[ "$YES" == "1" ]] || confirm "Push branch '${branch}' to https://github.com/${REPO}?" y; then
      git push -u origin "$branch"
    fi
  else
    if [[ "$YES" == "1" ]] || confirm "Create public GitHub repository ${REPO} and push '${branch}'?" y; then
      gh repo create "$REPO" --public --source . --remote origin --push
      ok "repository created: https://github.com/${REPO}"
    else
      die "publish cancelled"
    fi
  fi

  if [[ -n "$TAG" ]]; then
    if git rev-parse -q --verify "refs/tags/${TAG}" >/dev/null 2>&1; then
      log "tag ${TAG} already exists locally; pushing it"
    else
      git tag -a "$TAG" -m "dsh-tailnet-deploy ${TAG}"
    fi
    git push origin "$TAG"
    ok "tag ${TAG} pushed — GitHub Actions release workflow will build the assets"
  else
    warn "no --tag given; the release workflow (and one-line installer asset) is only triggered by a v* tag"
  fi

  printf '\nNext steps:\n'
  printf '  1. Watch the Release workflow: https://github.com/%s/actions\n' "$REPO"
  printf '  2. One-line install once the release is published:\n'
  printf '     curl -fsSL https://github.com/%s/releases/latest/download/dsh-tailnet-deploy-installer.sh | sudo bash\n' "$REPO"
  printf '  3. GitHub topics: deepseek dsh docker docker-compose debian tailscale self-hosted backup migration caddy\n\n'
}

main "$@"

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
      *) usage >&2; die "未知参数：$1" ;;
    esac
  done
  [[ -n "$REPO" ]] || die "必须提供 --repo owner/name"
  [[ "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "--repo 格式必须为 owner/name（实际：$REPO）"
}

main() {
  parse_args "$@"
  local branch="${DSH_PUBLISH_BRANCH:-main}"

  need_cmd git
  need_cmd gh
  if ! gh auth status >/dev/null 2>&1; then
    die "gh 尚未登录。请先执行 'gh auth login' 后重新运行 publish.sh"
  fi

  cd "$PROJECT_DIR"
  if [[ ! -d .git ]]; then
    log "初始化 git 仓库"
    git init -q -b "$branch"
  fi

  # Bake the repository into the source tree so a plain `git clone` install
  # also has working release-based fallbacks.
  if grep -rqsE 'OWNER/dsh-tailnet-deploy|Arduey/dsh-tailnet-deploy' config/defaults.env README.md README.zh-CN.md; then
    log "将配置与 README 中的仓库引用替换为 ${REPO}"
    sed -i "s|OWNER/dsh-tailnet-deploy|${REPO}|g; s|Arduey/dsh-tailnet-deploy|${REPO}|g" \
      config/defaults.env README.md README.zh-CN.md
  fi

  git add -A
  if ! git diff --cached --quiet; then
    if git rev-parse --verify HEAD >/dev/null 2>&1; then
      if [[ "$YES" == "1" ]] || confirm "发布前是否提交项目改动？" y; then
        git commit -q -m "Prepare release${TAG:+ $TAG}"
        ok "已提交项目改动"
      fi
    else
      git commit -q -m "Initial commit: dsh-tailnet-deploy${TAG:+ $TAG}"
      ok "已创建初始提交"
    fi
  else
    log "工作区干净"
  fi

  if gh repo view "$REPO" >/dev/null 2>&1; then
    log "GitHub 仓库已存在：$REPO"
    if ! git remote get-url origin >/dev/null 2>&1; then
      git remote add origin "https://github.com/${REPO}.git"
    fi
    if [[ "$YES" == "1" ]] || confirm "是否推送分支 '${branch}' 到 https://github.com/${REPO}？" y; then
      git push -u origin "$branch"
    fi
  else
    if [[ "$YES" == "1" ]] || confirm "是否创建公开 GitHub 仓库 ${REPO} 并推送 '${branch}'？" y; then
      gh repo create "$REPO" --public --source . --remote origin --push
      ok "仓库已创建：https://github.com/${REPO}"
    else
      die "已取消发布"
    fi
  fi

  if [[ -n "$TAG" ]]; then
    if git rev-parse -q --verify "refs/tags/${TAG}" >/dev/null 2>&1; then
      log "本地已存在 tag ${TAG}，正在推送"
    else
      git tag -a "$TAG" -m "dsh-tailnet-deploy ${TAG}"
    fi
    git push origin "$TAG"
    ok "tag ${TAG} 已推送 —— GitHub Actions 发布工作流将构建资产"
  else
    warn "未提供 --tag；发布工作流（以及一键安装器资产）只有推送 v* tag 才会触发"
  fi

  printf '\n后续步骤：\n'
  printf '  1. 查看 Release 工作流：https://github.com/%s/actions\n' "$REPO"
  printf '  2. One-line install once the release is published:\n'
  printf '     curl -fsSL https://github.com/%s/releases/latest/download/dsh-tailnet-deploy-installer.sh | sudo bash\n' "$REPO"
  printf '  3. GitHub topics: deepseek dsh docker docker-compose debian tailscale self-hosted backup migration caddy\n\n'
}

main "$@"

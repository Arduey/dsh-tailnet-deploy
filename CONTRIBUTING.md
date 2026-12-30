# Contributing to dsh-tailnet-deploy

Thanks for helping make DSH deployment boring and safe.

## Ground rules

1. **Never run or suggest global Docker cleanup.** No `docker system prune`,
   `docker volume prune`, or deleting resources that are not recorded in
   `install-manifest.json` and labelled `com.example.dsh.managed=true`.
2. **Never hard-code volume, container or network names.** Resolve them from
   the merged Compose configuration (`docker compose config --format json`) and
   the manifest.
3. **Never disable TLS verification** and never work around a broken download
   path by editing `/etc/hosts` or weakening curl/git flags. Add a fallback in
   the ordered chain instead.
4. **Keep upstream security boundaries**: loopback-only ports, no Funnel, no
   privileged containers, no Docker socket mount, no multi-tenant claims.
5. **Do not claim a capability is verified until it has been tested on a real
   Debian 13 amd64 host.** Update the verification checklist in READMEs when
   a new check passes, and state what was actually tested in the PR.

## Changing pinned versions

Pins live in `config/defaults.env`:

- `DSH_SOURCE_COMMIT`, `DSH_VERSION`, `DSH_IMAGE_VERSION`
- `DSH_IMAGE_DIGEST_AMD64`, `DSH_CADDY_DIGEST_AMD64`
- `DSH_CADDY_IMAGE_DOCKERHUB`, `DSH_CADDY_RELEASE_URL_TEMPLATE`

When bumping:

1. Read the upstream README/SECURITY/changelog at the new commit.
2. Pull the new image on Debian 13 amd64 and verify architecture, labels
   (`org.opencontainers.image.version`, `io.github.runzhliu.deepseek-harness.upstream.npm`),
   and `RepoDigests`; fill the digest pin.
3. Update `templates/compose/compose.yaml` only if upstream changed it, and
   document the difference in the snapshot header comment.
4. Run the tests and the Compose validation workflow.

## Development checks

```bash
for f in install.sh uninstall.sh dshctl scripts/*.sh tests/*.sh; do bash -n "$f"; done

command -v shellcheck >/dev/null && \
  shellcheck -x --severity=warning --exclude=SC1091,SC2155 \
    install.sh uninstall.sh dshctl scripts/*.sh tests/*.sh

for t in tests/test-download.sh tests/test-bootstrap.sh tests/test-cleanup.sh \
         tests/test-backup.sh tests/test-restore.sh tests/test-installer.sh \
         tests/test-interactive.sh; do
  bash "$t"
done

SKIP_NETWORK=1 bash tests/test-network.sh
```

Real-host changes should also run `bash tests/smoke-test.sh` on a deployed
instance.

## Pull requests

- Keep changes focused; one logical change per PR.
- Explain which resources a new code path creates and how rollback removes
  them.
- Add or update tests for parsing, manifest, backup and restore behaviour.
- Do not add dependencies on tools not already listed in the README
  (`bash`, `jq`, `curl`, `tar`, `sha256sum`, `docker`, `tailscale`, `openssl`).
- Note anything still unverified in the PR description.

## Publishing a release

`scripts/publish.sh --repo <owner>/dsh-tailnet-deploy --tag vX.Y.Z` (requires
`git` and an authenticated `gh` CLI) replaces the `OWNER/dsh-tailnet-deploy`
placeholder, pushes the repository and tag. The Release workflow runs the tests,
then publishes:

- `dsh-tailnet-deploy-installer.sh` — single-file self-extracting installer
- `dsh-tailnet-deploy-<ver>.tar.gz` — project tarball
- `caddy-2.11.4-alpine-amd64.tar.gz` — pre-saved Caddy image for hosts that
  cannot reach Docker Hub

All assets get `.sha256` sidecars. Verify the installer end to end on a clean
Debian 13 host before announcing a stable release.

## Commit messages

Short imperative subject (e.g. `Add codeload fallback for source download`),
with a body explaining motive and any server verification performed.

# Changelog

All notable changes to this project are documented here.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/)
and the project uses semantic versioning with pre-release tags.

## [Unreleased]

### Fixed

- Download progress is visible for DSH/Caddy image pulls, source and Caddy
  archives, the official Caddy binary, and bootstrap package/key downloads.
  Docker image pulls stay attached to the controlling terminal for live layer
  progress even while the installer writes its log; image verification is
  announced separately after download completes.
- **Gateway password hashing on Caddy 2.11.x**: the Caddy CLI no longer ships
  `hash-password`, so `docker run … caddy hash-password` always failed with
  `生成 bcrypt 哈希失败`. Hashing now happens locally with ordered strategies:
  `htpasswd -nbBC 14` (apache2-utils), Python `bcrypt`, Python `crypt(3)`
  blowfish, and only then the legacy Caddy image. `apache2-utils` is added to
  the auto-installed base packages, and generated hashes are validated
  (`$2a$/$2b$/$2y$`, cost prefix + 53 chars) before use.
- Compose preflight now accepts the 5.x plugin version line.
- Gateway Host guard runs before Basic Auth (Caddyfile `route` block).
- Interactive answers strip CR/CRLF and surrounding whitespace before
  `confirm` defaults are applied.
- Installer prompts and error messages localized to Chinese.

### Added

- One-command automated install (no manual pre-checks required):
  - `scripts/bootstrap.sh`: detects and installs only what is missing — base
    tools via apt, Docker Engine/Compose from Docker's official APT repo
    (existing Docker is never removed or reinstalled), and Tailscale from its
    official APT repo; connects Tailscale interactively or with
    `DSH_TAILSCALE_AUTHKEY`; supports `plan` dry-run.
  - `install.sh` runs environment preparation automatically, adds
    `--no-auto-install`, prints the complete login URL with the DSH token when
    available, and all prompts read from `/dev/tty` so `curl | sudo bash`
    remains interactive.
  - Caddy image route adds a fully automatic fallback: downloads the official
    Caddy 2.11.4 linux amd64 release binary from GitHub, verifies its SHA512
    pin, and builds a FROM-scratch image locally when Docker Hub is unreachable.
  - Gateway readiness moved from an in-container healthcheck (wget) to external
    HTTP assertions, so the scratch image and official image behave identically.
  - `scripts/build-installer.sh`: generates a single-file self-extracting
    installer with the real repository baked in.
  - `scripts/publish.sh`: replaces the repo placeholder, creates/pushes the
    GitHub repository and a release tag; the release workflow uploads the
    one-line installer, project tarball and a pre-saved Caddy image archive.
  - New tests: `tests/test-bootstrap.sh`, `tests/test-installer.sh`.
- Project skeleton for Debian 13 (amd64):
  - `install.sh` interactive installer (14 steps) with transactional rollback,
    `--restore <package>`, and explicit pinned-version confirmation.
  - `scripts/common.sh` shared library: logging, env-file read/write
    (bcrypt-safe single quoting), Compose wrapper, manifest management,
    dynamic volume resolution and root-`tar` volume archiving.
  - `scripts/preflight.sh`: OS, architecture, Docker, Compose, disk, network
    and Tailscale checks (read-only; never installs/reinstalls Docker).
  - `scripts/download.sh`: pinned-commit source download with ordered fallback
    (`git` → Codeload TAR → API TAR → manual archive) and upstream invariant
    validation.
  - `scripts/image-pull.sh`: GHCR → Docker Hub → manual archive for DSH,
    Docker Hub → release archive → manual archive for Caddy; verifies
    architecture, image labels, digest pins and Caddy version.
  - `scripts/deploy.sh`: Caddyfile rendering, Tailscale Serve apply/remove with
    conflict and Funnel guards, Compose up, resource recording.
  - `scripts/healthcheck.sh`: container health wait plus loopback-only ports,
    401/200 endpoint assertions, wrong-Host 421, and public HTTPS 401 check.
  - `scripts/cleanup.sh`: manifest + managed-label scoped rollback, service
    removal and purge; never invokes global prune.
  - `scripts/backup.sh`, `scripts/migrate.sh`, `scripts/restore.sh`,
    `scripts/verify-migration.sh`: quiesced volume/config/image backup,
    optional OpenSSL encryption, inner/outer SHA256 verification, safe
    extraction, image loading, volume restore with numeric ownership,
    machine-specific config rewrite on a new Tailscale identity.
  - `dshctl`: interactive menu and subcommands (start, stop, restart, status,
    logs, url, backup, migrate, restore, verify, update, rollback, doctor,
    uninstall).
  - `uninstall.sh`: service-only or two-step-confirmed purge.
  - Pinned upstream: `runzhliu/deepseek-harness-docker@f805de1c` (DSH
    `0.4.0-rc.1`, image `0.4.0-rc.1-r2`), Caddy `2.11.4-alpine`.
  - Compose overlay `templates/compose/compose.vpn.yaml` and Caddyfile for the
    Tailscale Serve → loopback Caddy → DSH topology.
  - Tests (`tests/`) and CI workflows (`shellcheck`, `validate-compose`,
    `release`).

### Known limitations / pending verification

- The DSH image was pulled, its `linux/amd64` RepoDigest pinned, and its OCI
  version and npm labels checked on a real Debian 13 amd64 host. Remaining host
  validation items are listed in both READMEs under "Verification status".
- The Caddy `2.11.4-alpine` image was pulled from Docker Hub and verified as
  `linux/amd64` on the reference host; `caddy version` reported `v2.11.4`. Its
  matching RepoDigest `sha256:6aeddd44c3078b0f9a35206472a11420648a79c184603ef95957d0a20044cb2b`
  is pinned in `DSH_CADDY_DIGEST_AMD64`. The GitHub Release archive also passed
  its SHA-256 check and loaded with the same platform, version, and RepoDigest.
  The SHA512-pinned official Caddy binary was also verified by building and
  running a FROM-scratch test image on Debian 13 amd64; it reported `v2.11.4`
  without libc. The project Caddyfile passed `caddy validate` on the pinned
  image; its formatting warning was non-blocking. `OWNER/dsh-tailnet-deploy` is
  replaced by `scripts/publish.sh` and by the release workflow when packaging.
- Lossless migration will only be claimed after a restore test on a second
  clean server.

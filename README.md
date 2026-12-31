# DSH Easy Deploy

One-click Docker Compose deployment, private Tailscale access, automated backup
and lossless migration for **DeepSeek Harness (DSH)** on **Debian 13 (amd64)**.

> **Status: pre-release (v0.1.0-dev).** The repository contains a complete,
> linted project skeleton built from the pinned upstream configuration. It has
> **not yet been validated end-to-end on a real Debian 13 server**. See
> [Verification status](#verification-status) for the exact list of checks
> that must pass before any `v1.0.0` or "lossless migration" claim is made.

English | [简体中文](README.zh-CN.md)

---

## What it does

- **Interactive installer** (`install.sh`) with 14 explicit steps: system,
  Docker, Compose, disk, network, Tailscale, pinned version, data directory,
  access mode, gateway auth, image pull, deploy, health check, management tool.
- **Pinned upstream**: deploys `runzhliu/deepseek-harness-docker` at commit
  `f805de1c63f9f605726b66bb142f5e2a35a6f014`
  (DSH `0.4.0-rc.1`, image revision `0.4.0-rc.1-r2`). Software version and
  image revision are tracked separately and never conflated.
- **Network fallbacks**:
  - Source: `git` fetch of the exact commit → GitHub Codeload TAR → GitHub API
    TAR → manually supplied `.tar.gz`.
  - DSH image: GHCR → Docker Hub → manually supplied `docker save` archive.
  - Caddy image: Docker Hub → GitHub Release archive → manual archive.
  - Never disables TLS verification.
- **Transactional install**: every created resource is recorded in
  `install-manifest.json`; a failure rolls back only those resources (empty,
  labelled volumes only) and keeps logs. Foreign containers/volumes/networks
  are never touched. No global `docker prune` is ever run.
- **Private HTTPS access**: Tailscale Serve (TLS on the tailnet) → Caddy
  gateway bound to `127.0.0.1` only (Basic Auth, Host guard, same-origin noVNC
  proxy, HSTS, Secure cookie) → DSH `3080/6080` on the internal Compose
  network. Ports `3080/6080/8080` are never published beyond loopback.
- **Backup and migration**: quiesced volume archives for every named volume
  declared by the merged Compose config (resolved dynamically), plus the local
  workspace directory if local storage was chosen, compose files, secrets-free
  state, original images (`images.tar`), digests and checksums. Optional
  OpenSSL AES-256-CBC encryption. Tailscale device keys are never included.
- **One management command**: `dshctl` (interactive menu + subcommands).

## Architecture

```text
Computer / phone
  └─ Tailscale client (tailnet)
       └─ Tailscale Serve — HTTPS on <host>.ts.net:443 (no Funnel)
            └─ Caddy gateway — 127.0.0.1:8080
                 │  Basic Auth, Host guard (421), HSTS, Secure cookie,
                 │  /novnc-* → same-origin proxy, strips Authorization
                 └─ Compose network (project: dsh)
                      ├─ deepseek-harness — 3080 web / 6080 noVNC (loopback on host)
                      └─ volumes: dsh-home, dsh-workspace, dsh-vpn-caddy-*
```

Design note: upstream's `compose.lan.yaml` binds Caddy to a LAN IP and uses
`tls internal`. That is not usable for Tailscale Serve directly, so this
project ships `templates/compose/compose.vpn.yaml`: Caddy listens on plain
HTTP inside the Compose network and is published only on `127.0.0.1:8080`;
Tailscale Serve terminates TLS with a trusted tailnet certificate. This
topology is **designed but not yet verified on a real host** (see below).

## Requirements

| Item | Requirement |
|------|-------------|
| OS | Debian GNU/Linux 13 (trixie) |
| Architecture | x86_64 / amd64 |
| Access | root (the installer prepares the system with apt) |
| Docker | Auto-installed from Docker's official APT repo if missing. Existing Docker is **never** removed, reinstalled or pruned |
| Compose | Auto-installed (`docker-compose-plugin`) from Docker's official APT repo if missing |
| Network | GitHub reachable; GHCR reachable (Docker Hub optional — automatic fallbacks exist) |
| VPN | Tailscale auto-installed if missing; device authorization is interactive (browser) or via `DSH_TAILSCALE_AUTHKEY=tskey-auth-...`; MagicDNS + HTTPS enabled on the tailnet |
| Other tools | `curl`, `tar`, `gzip`, `jq`, `coreutils`, `iproute2`, `openssl`, `git`, `apache2-utils` (`htpasswd`), `ca-certificates` — auto-installed if missing |
| Disk | ≥ 10 GiB free recommended |

### Automatic environment preparation

Before any other step, `scripts/bootstrap.sh` inspects the machine and prints a
plan of only the missing pieces, then applies it (one confirmation; skipped by
`--yes`; `--no-auto-install` disables all system changes):

- missing base tools via apt;
- Docker Engine + Compose plugin from `download.docker.com` when Docker is
  absent; if Docker exists only the missing pieces are touched (start the
  daemon and/or install `docker-compose-plugin` from the official repo for the
  Debian codename, e.g. `trixie`);
- Tailscale from `pkgs.tailscale.com` when absent, then `tailscale up`
  (interactive browser login, or `DSH_TAILSCALE_AUTHKEY`, or `TS_AUTHKEY`).

Downloads show live progress: Docker image pulls display per-layer progress,
then print a separate image verification stage; source, Caddy release/binary,
APT package and signing-key downloads also show progress. The installer still
records its regular step output in the log.

Safety rules enforced by the scripts: no `apt remove/purge` of Docker, no
reinstall of an existing Docker Engine, no `docker system prune` /
`docker volume prune`, no changes to other Docker projects.

### Automatic route switching

| Asset | Routes tried in order |
|-------|-----------------------|
| Upstream source | `git` fetch of pinned commit → GitHub Codeload TAR → GitHub API TAR → manual tarball |
| DSH image | GHCR → Docker Hub → manual `docker save` archive (architecture, labels and digest checked) |
| Caddy image | local image → Docker Hub → GitHub Release archive → **official Caddy binary (SHA512 pin) built into a FROM-scratch image locally** → manual archive |

The official-binary route only needs GitHub connectivity, so a host that cannot
reach Docker Hub still gets a verified gateway automatically. Interactive
prompts read from `/dev/tty`, so `curl ... | sudo bash` stays interactive.

## Quick start

**One command (after the project is published to GitHub):**

```bash
curl -fsSL https://github.com/Arduey/dsh-tailnet-deploy/releases/latest/download/dsh-tailnet-deploy-installer.sh | sudo bash
```

The single-file installer self-extracts and runs `install.sh`. At the end it
prints the gateway credentials (generated once if you don't supply them) and
the complete Login URL including the DSH launch token.

**Or from a checkout:**

```bash
# On the Debian 13 server (as root)
git clone https://github.com/Arduey/dsh-tailnet-deploy.git
cd dsh-tailnet-deploy

# Interactive install (automatically prepares the environment first)
sudo bash install.sh

# Or non-interactive with explicit values
sudo bash install.sh --yes --public-host myserver.tailnet.ts.net

# After install
dshctl                 # interactive menu
dshctl status
dshctl url --token     # public URL with the current DSH launch token
```

Migration flow:

```bash
# Old server — stops writers, archives volumes + configs + images
dshctl migrate                 # → /opt/dsh-tailnet-deploy/backups/dsh-migration-YYYYMMDD.tar.gz (+ .sha256)
dshctl migrate --encrypt       # encrypted .enc package (passphrase prompted)

# New server — fresh Debian 13 with Tailscale connected
bash install.sh --restore /root/dsh-migration-YYYYMMDD.tar.gz
# The new server joins the tailnet with its own identity; the public host is
# rewritten to its own MagicDNS name.
```

## Commands (`dshctl`)

| Command | Purpose |
|---------|---------|
| `dshctl` | Interactive menu |
| `dshctl start` / `stop` / `restart` | Service lifecycle (keeps data) |
| `dshctl status` | Containers, config summary, Serve status |
| `dshctl logs [--follow]` | Container logs |
| `dshctl url [--token]` | Public URL (optionally with DSH launch token) |
| `dshctl backup` | Local backup (quiesced) |
| `dshctl migrate [--encrypt] [--no-images]` | Full migration package |
| `dshctl restore <package>` | Restore a backup or migration package |
| `dshctl verify [package <p>]` | Verify the live instance or a package |
| `dshctl update --dsh-version V --image-version I` | Pull/verify a pinned image, safety backup, switch, auto-rollback on failure |
| `dshctl rollback` | Switch back to the previous recorded image |
| `dshctl doctor` | Preflight + instance + Serve diagnostics |
| `dshctl uninstall [--purge]` | Remove service (default keeps data); `--purge` needs two confirmations |

Uninstall behaviour:

- `dshctl uninstall` removes DSH containers, project network and the Serve
  mapping; **data volumes, configuration and backups are kept**.
- `dshctl uninstall --purge` additionally deletes manifest-recorded data
  volumes (managed label + project required) and the install base directory,
  after typing the project name to confirm.

## Configuration and layout

```
/opt/dsh-tailnet-deploy/
├── app/                  installed copy of this project (dshctl runs from here)
├── upstream/             pinned upstream source (compose.yaml …)
├── config/
│   ├── compose.env       deployment config (0600; bcrypt hash, no plaintext password)
│   ├── state.env         install state, digests, previous version for rollback
│   ├── Caddyfile         gateway config
│   ├── source-commit.txt
│   └── pre-install-snapshot.json
├── install-manifest.json exact list of resources created by this installer
├── backups/              backups and migration packages
└── logs/                 install logs
```

Pinned values live in `config/defaults.env`:

- `DSH_SOURCE_COMMIT=f805de1c63f9f605726b66bb142f5e2a35a6f014`
- `DSH_VERSION=0.4.0-rc.1`, `DSH_IMAGE_VERSION=0.4.0-rc.1-r2`
- `DSH_IMAGE_DIGEST_AMD64=sha256:73a7494cbafb5fb97101a110b96f9e104f0b69fc17e48793a6cd3f72b5768cf9` (pulled and verified as `linux/amd64` on Debian 13)
- `DSH_CADDY_IMAGE_DOCKERHUB=docker.io/library/caddy:2.11.4-alpine`
- `DSH_CADDY_DIGEST_AMD64=sha256:6aeddd44c3078b0f9a35206472a11420648a79c184603ef95957d0a20044cb2b` (verified as `linux/amd64`; Caddy reports `v2.11.4`)
- `DSH_CADDY_RELEASE_URL_TEMPLATE` (placeholder `OWNER` until the first release)

## Security model

DSH is a single-user, code-execution-capable agent environment; the gateway
does **not** make it multi-tenant. This project keeps upstream's security
boundaries:

- No public exposure of `3080` / `6080`; the gateway binds `127.0.0.1` only.
- No Tailscale Funnel (the scripts refuse to operate if Funnel is enabled).
- No `privileged: true`, no Docker socket mount, no host root mount.
- Upstream hardening flags are preserved (`read_only`, `cap_drop: ALL`,
  `no-new-privileges`, `pids_limit`, `shm_size`).
- `Authorization` is stripped before forwarding to DSH/noVNC.
- Gateway Basic Auth is stored only as a bcrypt hash; generated passwords are
  shown once at install time and never written to disk in plaintext.
- Backups/migration packages contain credentials, API keys and browser
  profiles: use `--encrypt`, store them securely, and verify SHA256 before
  restoring. Tailscale device state is never included.
- Every cleanup path requires both a manifest record and the
  `com.example.dsh.managed=true` label (networks: Compose project label).

## Verification status

Completed checks:

- [x] All shell scripts pass `bash -n` and ShellCheck 0.12 (`--severity=warning`).
- [x] Pure-logic tests (`tests/test-download.sh`, test-cleanup with a stub
      Docker, test-backup, test-restore, bootstrap plan/dry-run, single-file
      installer generation + `--help`) are written and run in CI.
- [x] Compose validation workflow renders the merged config and asserts
      loopback-only ports, hardening flags and forbidden-practice absence.
- [x] Caddy v2.11.4 linux amd64 release tarball URL and its SHA512 exist and
      were checked against the project's official `caddy_2.11.4_checksums.txt`.
- [x] Tailscale APT source files for Debian `trixie` and `bookworm` exist.
- [x] On a Debian 13 amd64 host, the GHCR DSH image pull succeeded and the
      image was confirmed as `linux/amd64`; its RepoDigest is pinned below.
- [x] Inspected the pulled DSH image labels on the reference host: OCI version
      is `0.4.0-rc.1-r2` and npm label is `@deepseek-ai/dsh@0.4.0-rc.1`.

- [x] On the reference host, pulled the Caddy image from Docker Hub, confirmed
      `linux/amd64`, verified Caddy reports `v2.11.4`, and pinned its matching
      RepoDigest in `DSH_CADDY_DIGEST_AMD64`.
- [x] Verified the Caddy GitHub Release archive: its SHA-256 check passed and
      the image loaded successfully; confirmed `amd64`, matching pinned
      RepoDigest, and Caddy version `v2.11.4`.

**Still to verify on a real Debian 13 amd64 host before v1.0.0:**

- [x] Verified the official Caddy binary SHA512 and built and ran a FROM-scratch
      test image on Debian 13 amd64; confirmed `amd64` and Caddy `v2.11.4`. The
      binary ran without libc.
- [ ] `scripts/bootstrap.sh` on a clean Debian 13 host: fresh Docker install,
      compose-plugin-only install, fresh Tailscale install and `tailscale up`.
- [ ] The single-file installer end to end over `curl | sudo bash`
      (interactive `/dev/tty` prompts).
- [ ] Tailscale Serve → loopback Caddy → DSH chain: HTTPS, Host forwarding,
      Basic Auth, DSH token/cookie exchange, Secure cookie, noVNC WebSocket,
      wrong-Host 421, Funnel refusal, public port boundary.
- [x] Validated the Caddyfile with `caddy:2.11.4-alpine` using `caddy validate`; Caddy reported `Valid configuration`. The formatting warning was non-blocking.
- [ ] Fresh install, upgrade (`dshctl update`), rollback (`dshctl rollback`).
- [ ] Backup verification and restore on a second, clean Debian 13 server;
      confirm DSH sessions, plugins, credentials and workspace survive.
- [ ] Failure-rollback test confirming other Docker projects are unaffected.

## Troubleshooting

**The installer log says `生成 bcrypt 哈希失败` / `hash-password 输出异常`.**
The Caddy 2.11.x CLI no longer ships a `hash-password` subcommand (the upstream
README's `caddy hash-password` is an older instruction). The installer now
generates the bcrypt hash locally: `htpasswd -nbBC 14` (from `apache2-utils`)
first, then Python's `bcrypt` module, and only finally the legacy Caddy image.
`apache2-utils` is installed automatically by the environment preparation step;
you can also run `apt-get install -y apache2-utils` and re-run the installer.

**Git clone fails with `GnuTLS recv error (-110)` while `curl` to GitHub works.**
The installer already retries with the Codeload TAR and GitHub API TAR for the
same pinned commit, and uses HTTP/1.1 for git. You can also download the commit
tarball on another machine and run `bash install.sh --source-tarball ./src.tar.gz`.
Never disable TLS verification.

**Docker Hub times out (`curl: (28)` on `registry-1.docker.io`).**
DSH is pulled from GHCR first. For Caddy the installer tries, in order: local
image, Docker Hub, the GitHub Release archive, then the SHA512-pinned official
Caddy binary built into a FROM-scratch image locally. A manual
`--caddy-archive ./caddy.tar.gz` (from `docker save caddy:2.11.4-alpine`)
remains available.

**`E: Unable to locate package docker-compose-plugin` on Debian 13.**
Add Docker's official APT repository for suite `trixie`
(`https://download.docker.com/linux/debian`) and install
`docker-compose-plugin`. Never use a third-party cleanup script and never
uninstall Docker.

**Install failed — did it delete anything else?**
No. Rollback reads `install-manifest.json` and removes only containers,
networks, empty labelled volumes and files that this installer created. It
never runs `docker system prune` or `docker volume prune`. Logs remain under
`/opt/dsh-tailnet-deploy/logs/`.

**Tailscale Serve says the port is already in use.**
The scripts refuse to overwrite a Serve mapping they do not own. Inspect
`tailscale serve status` and free port 443 manually.

## Development

```bash
# syntax
for f in install.sh uninstall.sh dshctl scripts/*.sh tests/*.sh; do bash -n "$f"; done

# unit tests (no Docker daemon needed; tests requiring jq skip when missing)
for t in tests/test-download.sh tests/test-bootstrap.sh tests/test-cleanup.sh \
         tests/test-backup.sh tests/test-restore.sh tests/test-installer.sh \
         tests/test-interactive.sh; do
  bash "$t"
done

# live smoke test (only runs when an installation exists)
bash tests/smoke-test.sh
```

CI workflows: `.github/workflows/shellcheck.yml`,
`validate-compose.yml`, `release.yml`.

## Publishing this project to GitHub

With `git` and the GitHub CLI (`gh auth login`) ready:

```bash
scripts/publish.sh --repo <owner>/dsh-tailnet-deploy --tag v0.1.0-beta.1
```

The script replaces the `Arduey/dsh-tailnet-deploy` repository reference in config and
READMEs, initialises git if needed, creates/pushes the public repository, and
pushes the tag. The Release workflow then attaches:

- `dsh-tailnet-deploy-installer.sh` (+ `.sha256`) — one-line self-extracting installer
- `dsh-tailnet-deploy-<ver>.tar.gz` (+ `.sha256`) — project tarball
- `caddy-2.11.4-alpine-amd64.tar.gz` (+ `.sha256`) — Caddy image fallback for hosts without Docker Hub

Others can then deploy with a single command:

```bash
curl -fsSL https://github.com/<owner>/dsh-tailnet-deploy/releases/latest/download/dsh-tailnet-deploy-installer.sh | sudo bash
```

## Attribution and license

This project is an independent deployment manager. It does not copy or modify
the DSH image or Dockerfile. It consumes the pinned upstream repository
[`runzhliu/deepseek-harness-docker`](https://github.com/runzhliu/deepseek-harness-docker)
(see its README and SECURITY.md) and the upstream
[DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness) release.

License: MIT — see [LICENSE](LICENSE).

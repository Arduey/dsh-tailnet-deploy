# Security Policy

## Supported deployment model

DSH Easy Deploy targets a **single-user, self-hosted** DeepSeek Harness
instance on Debian 13 (amd64), reachable only through a Tailscale tailnet via
Tailscale Serve and a loopback-bound Caddy gateway.

`dsh-tailnet-deploy` does not make DeepSeek Harness multi-tenant. All
authenticated users share the same DSH settings, credentials, sessions,
workspace and Agent code-execution authority. Mutually untrusted users require
separate instances and separate data volumes.

Anything outside this model is unsupported, including:

- Publishing `3080`, `6080` or the gateway port on a public interface.
- Tailscale Funnel or any public ingress/reverse proxy in front of DSH.
- `privileged: true`, Docker socket mounts, host root mounts or host networking.
- Sharing one instance between mutually untrusted users.
- Removing Basic Auth or the gateway's Host guard.
- Disabling TLS verification in any download or registry step.

The scripts enforce several of these (loopback-only port assertions, Funnel
refusal, Host guard, health checks), but enforcement is not a substitute for
reviewing your own deployment.

## Secrets and backups

- Gateway credentials are stored only as a Caddy bcrypt hash in
  `/opt/dsh-tailnet-deploy/config/compose.env` (mode 0600). A generated password
  is printed once during install and never written in plaintext.
- Backup and migration packages contain DSH credentials, API keys, sessions
  and browser profiles. Encrypt them (`dshctl migrate --encrypt`), restrict
  permissions, and verify their SHA256 before restoring.
- Tailscale device state (`/var/lib/tailscale`) is never included in backups
  or migration packages. Each server has its own tailnet identity.
- `install-manifest.json` records only resource names/IDs, never secrets.

## Reporting vulnerabilities

Do not publish credentials, session content, private workspace paths or
exploitable deployment details in a public issue. Report vulnerabilities in
this project privately through GitHub Security Advisories.

Report vulnerabilities in DeepSeek Harness itself through the upstream
project's security channel; report issues in the container packaging to
`runzhliu/deepseek-harness-docker`.

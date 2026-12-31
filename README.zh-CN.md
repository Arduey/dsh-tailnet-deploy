# DSH Easy Deploy

Debian 13（amd64）上的 **DeepSeek Harness（DSH）Docker Compose 一键部署、Tailscale 私有 HTTPS 访问、自动备份与无损迁移** 工具。

> **状态：预发布（v0.1.0-dev）。** 仓库已包含完整的项目骨架，基于上游固定 commit 的真实配置编写并通过语法与纯逻辑测试，但**尚未在真实 Debian 13 服务器上完成端到端验证**。在完成[验证清单](#验证状态)中的全部项目之前，不会宣称 `v1.0.0` 或"无损迁移"。

[English](README.md) | 简体中文

---

## 功能概览

- **交互式安装**（`install.sh`）共 14 步：系统、Docker、Compose、磁盘、网络、Tailscale、固定版本、数据目录、访问方式、网关认证、拉取镜像、部署、健康检查、管理工具。
- **固定上游**：部署 `runzhliu/deepseek-harness-docker` 的
  `f805de1c63f9f605726b66bb142f5e2a35a6f014`
  （DSH 软件版本 `0.4.0-rc.1`，镜像修订 `0.4.0-rc.1-r2`）。软件版本与镜像修订严格区分。
- **网络下载自动回退**：
  - 源码：`git` 拉取固定 commit → GitHub Codeload TAR → GitHub API TAR → 手动提供的 `.tar.gz`。
  - DSH 镜像：GHCR → Docker Hub → 手动 `docker save` 归档。
  - Caddy 镜像：Docker Hub → GitHub Release 归档 → 手动归档。
  - 任何情况下都不关闭 TLS 证书校验。
- **事务式安装**：所有创建的资源都记录在 `install-manifest.json`；失败时只回滚本次创建的资源（仅删除空的、带 managed 标签的数据卷），并保留日志。绝不动其他项目的容器、网络和数据卷，绝不执行全局 `docker prune`。
- **私有 HTTPS 访问**：Tailscale Serve（tailnet 内 HTTPS）→ Caddy 网关（仅绑定 `127.0.0.1`，Basic Auth、Host 校验、noVNC 同源代理、HSTS、Secure Cookie）→ DSH `3080/6080`（Compose 内部网络）。`3080/6080/8080` 不对外暴露。
- **备份与迁移**：先停止写入，再按合并后的 Compose 配置动态解析并归档全部命名卷；若选择了本地目录存储，则一并归档 workspace 目录。迁移包额外包含 `images.tar`、镜像 Digest、compose 文件、checksums，支持 OpenSSL AES-256-CBC 加密。**绝不包含 Tailscale 设备密钥**。
- **一个管理命令**：`dshctl`（交互式菜单 + 子命令）。

## 目标架构

```text
电脑 / 手机
  └─ Tailscale 客户端（tailnet）
       └─ Tailscale Serve — https://<host>.ts.net:443（禁用 Funnel）
            └─ Caddy 安全网关 — 127.0.0.1:8080
                 │  Basic Auth、Host 校验（错误 Host 返回 421）、HSTS、
                 │  Secure Cookie、/novnc-* 同源代理、剥离 Authorization
                 └─ Compose 网络（project: dsh）
                      ├─ deepseek-harness — 3080 Web / 6080 noVNC（宿主机仅回环）
                      └─ 卷：dsh-home、dsh-workspace、dsh-vpn-caddy-data/config
```

设计说明：上游 `compose.lan.yaml` 把 Caddy 绑定到指定 LAN IP 并使用
`tls internal`，不能直接用于 Tailscale Serve。因此本项目通过
`templates/compose/compose.vpn.yaml` 覆盖：Caddy 在容器内听 HTTP，宿主机仅发布到
`127.0.0.1:8080`，由 Tailscale Serve 使用可信的 tailnet 证书终止 TLS。
**该拓扑尚未在真实主机上验证**（见下方清单）。

## 环境要求

| 项目 | 要求 |
|------|------|
| 操作系统 | Debian GNU/Linux 13（trixie） |
| 架构 | x86_64 / amd64 |
| 权限 | root（安装器会用 apt 准备环境） |
| Docker | 缺失时自动从 Docker 官方 APT 源安装；**绝不**卸载、重装或清理已有 Docker |
| Compose | 缺失时自动从 Docker 官方 APT 源安装 `docker-compose-plugin` |
| 网络 | GitHub 可达；GHCR 可达（Docker Hub 可选，有多级自动回退） |
| VPN | Tailscale 缺失时自动安装；设备授权为浏览器交互登录或 `DSH_TAILSCALE_AUTHKEY=tskey-auth-...`；tailnet 需启用 MagicDNS 与 HTTPS |
| 其他命令 | `curl`、`tar`、`gzip`、`jq`、`coreutils`、`iproute2`、`openssl`、`git`、`apache2-utils`（`htpasswd`）、`ca-certificates`，缺失时自动安装 |
| 磁盘 | 建议至少 10 GiB 可用空间 |

### 自动环境准备

正式安装之前，`scripts/bootstrap.sh` 会检查机器并只列出缺失项，然后自动补齐（确认一次；`--yes` 跳过；`--no-auto-install` 禁止任何系统修改）：

- 缺失的基础工具通过 apt 安装；
- Docker 不存在时从 `download.docker.com` 安装 Docker Engine + Compose 插件；Docker 已存在时只处理缺失部分（启动 daemon，或仅从 Docker 官方源安装 `docker-compose-plugin`，suite 取 Debian codename，如 `trixie`）；
- Tailscale 不存在时从 `pkgs.tailscale.com` 安装，然后执行 `tailscale up`（浏览器交互登录，或 `DSH_TAILSCALE_AUTHKEY` / `TS_AUTHKEY` 免交互）。

脚本强制遵守的安全规则：不对 Docker 执行 `apt remove/purge`，不重装已有 Docker Engine，不执行 `docker system prune` / `docker volume prune`，不修改其他 Docker 项目。

### 自动路线切换

| 资源 | 依次尝试的路线 |
|------|----------------|
| 上游源码 | `git` 拉取固定 commit → GitHub Codeload TAR → GitHub API TAR → 手动源码包 |
| DSH 镜像 | GHCR → Docker Hub → 手动 `docker save` 归档（校验架构、label、digest） |
| Caddy 镜像 | 本地已有 → Docker Hub → GitHub Release 归档 → **官方 Caddy 二进制（SHA512 pin）+ 本机 FROM scratch 构建镜像** → 手动归档 |

下载阶段会显示实时进度：镜像拉取显示 Docker 各层进度，下载完成后会单独提示架构、版本标签与固定 digest 校验；源码、Caddy 发布归档、官方二进制、APT 软件包及签名密钥下载也会显示进度。安装日志仍会记录常规步骤信息。

官方二进制路线只需要 GitHub 可达，因此无法访问 Docker Hub 的主机也能自动获得经过校验的网关。交互提示从 `/dev/tty` 读取，`curl ... | sudo bash` 仍可交互。

## 快速开始

**一键命令（项目发布到 GitHub 后）：**

```bash
curl -fsSL https://github.com/Arduey/dsh-tailnet-deploy/releases/latest/download/dsh-tailnet-deploy-installer.sh | sudo bash
```

单文件安装器会自解压并执行 `install.sh`，结束时打印网关凭据（未指定时自动生成一次）以及带 DSH 启动 Token 的完整登录链接。

**或者使用仓库源码：**

```bash
# 在 Debian 13 服务器上（root）
git clone https://github.com/Arduey/dsh-tailnet-deploy.git
cd dsh-tailnet-deploy

# 交互式安装（会先自动准备环境）
sudo bash install.sh

# 或非交互指定关键参数
sudo bash install.sh --yes --public-host myserver.tailnet.ts.net

# 安装完成后
dshctl                 # 交互菜单
dshctl status
dshctl url --token     # 带当前 DSH 启动 Token 的访问地址
```

迁移流程：

```bash
# 旧服务器：停止写入后归档卷 + 配置 + 镜像
dshctl migrate                 # → /opt/dsh-tailnet-deploy/backups/dsh-migration-YYYYMMDD.tar.gz（+ .sha256）
dshctl migrate --encrypt       # 生成 .enc 加密包（交互输入口令）

# 新服务器：全新 Debian 13，Tailscale 已连接
bash install.sh --restore /root/dsh-migration-YYYYMMDD.tar.gz
# 新服务器使用自己的 Tailscale 身份加入 tailnet，公网主机名自动改写为本机 MagicDNS 名
```

## 管理命令（`dshctl`）

| 命令 | 功能 |
|------|------|
| `dshctl` | 交互式菜单 |
| `dshctl start` / `stop` / `restart` | 启动 / 停止 / 重启（保留数据） |
| `dshctl status` | 容器、配置概要与 Serve 状态 |
| `dshctl logs [--follow]` | 查看日志 |
| `dshctl url [--token]` | 输出访问地址（可选附带 DSH 启动 Token） |
| `dshctl backup` | 本地备份（先停写） |
| `dshctl migrate [--encrypt] [--no-images]` | 创建完整迁移包 |
| `dshctl restore <package>` | 恢复备份或迁移包 |
| `dshctl verify [package <p>]` | 校验当前实例或包完整性 |
| `dshctl update --dsh-version V --image-version I` | 拉取并校验固定镜像 → 自动先备份 → 切换 → 失败自动回滚 |
| `dshctl rollback` | 回滚到记录的上一个镜像版本 |
| `dshctl doctor` | 系统 + 实例 + Serve 诊断 |
| `dshctl uninstall [--purge]` | 卸载服务（默认保留数据）；`--purge` 需二次确认 |

卸载行为：

- `dshctl uninstall`：删除 DSH 容器、项目网络和 Serve 映射；**保留数据卷、配置和备份**。
- `dshctl uninstall --purge`：额外删除 manifest 记录的 DSH 数据卷（要求 managed 标签与项目匹配）和安装目录，需输入项目名二次确认。

## 配置与目录

```
/opt/dsh-tailnet-deploy/
├── app/                  本项目安装副本（dshctl 从这里运行）
├── upstream/             固定 commit 的上游源码（compose.yaml 等）
├── config/
│   ├── compose.env       部署配置（0600；只存 bcrypt 哈希，不存明文密码）
│   ├── state.env         安装状态、镜像 Digest、上一版本（用于回滚）
│   ├── Caddyfile         网关配置
│   ├── source-commit.txt
│   └── pre-install-snapshot.json
├── install-manifest.json 本安装器创建资源的精确清单
├── backups/              本地备份与迁移包
└── logs/                 安装日志
```

固定值在 `config/defaults.env`：

- `DSH_SOURCE_COMMIT=f805de1c63f9f605726b66bb142f5e2a35a6f014`
- `DSH_VERSION=0.4.0-rc.1`、`DSH_IMAGE_VERSION=0.4.0-rc.1-r2`
- `DSH_IMAGE_DIGEST_AMD64=sha256:73a7494cbafb5fb97101a110b96f9e104f0b69fc17e48793a6cd3f72b5768cf9`（已在 Debian 13 amd64 拉取并确认 `linux/amd64`）
- `DSH_CADDY_IMAGE_DOCKERHUB=docker.io/library/caddy:2.11.4-alpine`
- `DSH_CADDY_DIGEST_AMD64=sha256:6aeddd44c3078b0f9a35206472a11420648a79c184603ef95957d0a20044cb2b`（已确认 `linux/amd64`，镜像内 Caddy 报告 `v2.11.4`）
- `DSH_CADDY_RELEASE_URL_TEMPLATE`（首次发布前为 `OWNER` 占位）

## 安全模型

DSH 是单用户、可执行代码的 Agent 环境，网关**不会**让它变成多租户系统。本项目保留上游安全边界：

- 不公网暴露 `3080` / `6080`；网关只绑定 `127.0.0.1`。
- 不使用 Tailscale Funnel（检测到 Funnel 启用时脚本会拒绝操作）。
- 不使用 `privileged: true`、不挂载 Docker Socket、不挂载宿主机根目录。
- 保留上游加固项（`read_only`、`cap_drop: ALL`、`no-new-privileges`、`pids_limit`、`shm_size`）。
- 转发到 DSH/noVNC 前剥离 `Authorization`。
- 网关密码只保存 bcrypt 哈希；自动生成的密码只在安装结束时显示一次，明文不落盘。
- 备份/迁移包包含 API Key、凭据、浏览器 Profile：请使用 `--encrypt`、妥善保管，并在恢复前校验 SHA256。Tailscale 设备状态永不打包。
- 任何清理路径都必须同时满足：在 manifest 中有记录 + 带 `com.example.dsh.managed=true` 标签（网络则校验 Compose 项目标签）。

## 验证状态

已完成：

- [x] 全部 shell 脚本通过 `bash -n` 与 ShellCheck 0.12（`--severity=warning`）。
- [x] 编写纯逻辑测试（test-download、带 stub Docker 的 test-cleanup、test-backup、test-restore、bootstrap 计划 dry-run、单文件安装器生成 + `--help`），由 CI 执行。
- [x] Compose 校验 workflow 渲染合并配置，并断言端口仅绑定回环、加固项存在、无禁止用法。
- [x] 已对照官方 `caddy_2.11.4_checksums.txt` 核实 Caddy v2.11.4 linux amd64 发布包地址与 SHA512。
- [x] 已确认 Tailscale 的 Debian `trixie` / `bookworm` APT 源文件可用。
- [x] 已在 Debian 13 amd64 主机成功拉取 GHCR DSH 镜像并确认架构为 `linux/amd64`；RepoDigest 已写入默认配置。
- [x] 已检查 DSH 镜像标签：OCI version 为 `0.4.0-rc.1-r2`，npm label 为 `@deepseek-ai/dsh@0.4.0-rc.1`。

- [x] 已在参考主机从 Docker Hub 拉取 Caddy 镜像，确认平台为 `linux/amd64`、镜像内版本为 `v2.11.4`，并将匹配的 RepoDigest 固定到 `DSH_CADDY_DIGEST_AMD64`。
- [x] 已验证 Caddy GitHub Release 归档：SHA-256 校验通过，镜像成功加载；确认平台为 `amd64`、RepoDigest 与固定值一致，Caddy 报告 `v2.11.4`。

**发布 v1.0.0 前仍需在真实 Debian 13 amd64 主机验证：**

- [x] 已校验官方 Caddy 二进制 SHA512，并在 Debian 13 amd64 上构建、运行 FROM scratch 测试镜像；确认架构为 `amd64`，版本报告 `v2.11.4`。
- [ ] 在干净的 Debian 13 主机验证 `scripts/bootstrap.sh`：全新安装 Docker、仅装 compose 插件、全新安装 Tailscale 与 `tailscale up`。
- [ ] 单文件安装器通过 `curl | sudo bash` 的完整端到端安装（`/dev/tty` 交互）。
- [ ] Tailscale Serve → 回环 Caddy → DSH 全链路：HTTPS、Host 透传、Basic Auth、DSH Token/Cookie 交换、Secure Cookie、noVNC WebSocket、错误 Host 返回 421、拒绝 Funnel、公网端口边界。
- [x] 已在参考主机用 `caddy:2.11.4-alpine` 执行 `caddy validate`，Caddyfile 校验通过（`Valid configuration`）；格式提醒不影响校验结果。
- [ ] 全新安装、`dshctl update` 升级、`dshctl rollback` 回滚。
- [ ] 备份校验，以及第二台全新 Debian 13 服务器恢复测试；确认 DSH 会话、插件、凭据、Workspace 保留。
- [ ] 失败回滚测试，确认不影响其他 Docker 项目。

## 故障排查

**日志出现 `生成 bcrypt 哈希失败` / `hash-password 输出异常`。**
Caddy 2.11.x 的 CLI 已不再提供 `hash-password` 子命令（上游 README 里的 `caddy hash-password` 是旧写法）。安装器现在改为本机生成 bcrypt 哈希：优先 `htpasswd -nbBC 14`（`apache2-utils`），其次 `python3` 的 `bcrypt` 模块，最后才回退到旧版 Caddy 镜像。缺少工具时安装器的环境准备会自动安装 `apache2-utils`；也可以手动 `apt-get install -y apache2-utils` 后重新运行安装。

**`git clone` 出现 `GnuTLS recv error (-110)`，但 `curl` 能访问 GitHub。**
安装器已按固定 commit 自动回退到 Codeload TAR 与 GitHub API TAR，并对 git 使用 HTTP/1.1。也可以在另一台机器下载该 commit 的 tar 包后执行
`bash install.sh --source-tarball ./src.tar.gz`。禁止关闭 TLS 校验。

**Docker Hub 超时（`registry-1.docker.io` 返回 `curl: (28)`）。**
DSH 优先从 GHCR 拉取；Caddy 会依次尝试：本地已有镜像、Docker Hub、GitHub Release 归档、SHA512 pin 的官方 Caddy 二进制本机构建 FROM scratch 镜像；仍可传入 `--caddy-archive ./caddy.tar.gz`（来自 `docker save caddy:2.11.4-alpine`）。

**Debian 13 报 `E: 无法定位软件包 docker-compose-plugin`。**
添加 Docker 官方 APT 源（`https://download.docker.com/linux/debian`，Suite `trixie`）后安装 `docker-compose-plugin`。不要使用来历不明的清理脚本，不要卸载 Docker。

**安装失败会不会误删别的东西？**
不会。回滚只读取 `install-manifest.json`，删除本次安装创建的容器、网络、带标签的空卷和文件；绝不执行 `docker system prune` 或 `docker volume prune`。日志保留在 `/opt/dsh-tailnet-deploy/logs/`。

**Tailscale Serve 提示端口已被占用。**
脚本不会覆盖不属于本次安装的 Serve 映射。请用 `tailscale serve status` 查看并手动释放 443 端口。

## 开发与测试

```bash
# 语法检查
for f in install.sh uninstall.sh dshctl scripts/*.sh tests/*.sh; do bash -n "$f"; done

# 单元测试（无需 Docker；缺少 jq 时自动跳过相关用例）
for t in tests/test-download.sh tests/test-bootstrap.sh tests/test-cleanup.sh \
         tests/test-backup.sh tests/test-restore.sh tests/test-installer.sh \
         tests/test-interactive.sh; do
  bash "$t"
done

# 真实实例冒烟测试（仅当存在安装实例时运行）
bash tests/smoke-test.sh
```

CI 工作流：`.github/workflows/shellcheck.yml`、`validate-compose.yml`、`release.yml`。

## 发布到 GitHub

准备好 `git` 与 GitHub CLI（已执行 `gh auth login`）后：

```bash
scripts/publish.sh --repo <owner>/dsh-tailnet-deploy --tag v0.1.0-beta.1
```

脚本会把配置与 README 中的 `Arduey/dsh-tailnet-deploy` 仓库引用替换为真实仓库、按需初始化 git、创建并推送公开仓库与 tag。Release workflow 随后会上传：

- `dsh-tailnet-deploy-installer.sh`（+ `.sha256`）—— 单文件一键安装器
- `dsh-tailnet-deploy-<ver>.tar.gz`（+ `.sha256`）—— 项目源码包
- `caddy-2.11.4-alpine-amd64.tar.gz`（+ `.sha256`）—— Docker Hub 不可达时的 Caddy 镜像回退

其他人之后只需一条命令即可部署：

```bash
curl -fsSL https://github.com/<owner>/dsh-tailnet-deploy/releases/latest/download/dsh-tailnet-deploy-installer.sh | sudo bash
```

## 致谢与许可

本项目是独立的部署管理器，不复制、不修改 DSH 镜像或 Dockerfile。它基于固定 commit 的上游仓库
[`runzhliu/deepseek-harness-docker`](https://github.com/runzhliu/deepseek-harness-docker)（请同时阅读其 README 与 SECURITY.md）以及上游
[DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness) 发行版。

许可：MIT，见 [LICENSE](LICENSE)。

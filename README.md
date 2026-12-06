# dsh-superagent 部署仓库

这个仓库负责 **安装、运行、升级** `dsh-superagent`。
bundle 源码是独立的 git 仓库，以 submodule 形式挂在 `.submodule/dsh-superagent-prototype`。

## 两条命令线

| 命令 | 面向 | 运行时根 |
|---|---|---|
| `bin/dshsactl` / `dist/dshsactl` | 使用者：安装、启动、升级、排障 | `~/.dshsa`（`DSH_SUPERAGENT_HOME` 可覆盖） |
| `make <target>` | 开发者：构建、发布、链接源码、同步上游 | `<repo>/.sa` |

代码按运行时/开发物理分开：

- `lib/superagent.sh`：运行时公共实现，会被打进 `dist/dshsactl`
- `lib/dev.sh`：开发命令（release/link/build/test/tools），只在仓库里由 Makefile source
- `bin/dshsactl`：仓库内的运行时入口（source 上面的库）
- `dist/dshsactl`：`make cli` 生成的 **单文件自包含 CLI**，安装后不依赖仓库，也不含开发命令

Makefile 负责开发目标，并把运行时根固定在仓库内 `.sa`。

## 布局

```
.
├── bin/dshsactl               # 仓库内运行时入口
├── Makefile                   # 开发命令
├── lib/superagent.sh          # 运行时实现（进入 dist）
├── lib/dev.sh                 # 开发命令实现（不进 dist）
├── scripts/build-cli.sh       # 生成单文件 dshsactl
├── scripts/wsl-bootstrap.sh   # Windows/WSL2 引导（装依赖 + 调 install.sh）
├── install.sh                 # 远程安装器（curl | bash）
├── install.ps1                # Windows 安装器（PowerShell → WSL2）
├── Dockerfile                 # 预安装镜像（构建期 init）
├── docker/                    # 容器入口 / 健康检查
├── .github/workflows/release.yml  # tag 触发：构建并上传 Releases
├── dist/dshsactl              # make cli 产物，安装用
├── docs/                      # 文档索引见 docs/README.md
├── tools/                     # cnb-api / gh-agent 包装
├── .submodule/dsh-superagent-prototype/   # 源码 submodule（独立仓库）
└── .sa/                       # 开发时的运行时根，git 忽略
```

- **源码**：`.submodule/dsh-superagent-prototype`，有自己的分支、远端和 tag。
- **运行时**：`dshsactl` 默认用 `~/.dshsa`，`make` 用仓库内 `.sa`。
  两边都有 `dsh-home/`、`versions/`、`releases/`、`artifacts/`、`toolchain/`。

## 支持的系统

| 系统 | 方式 | 说明 |
|---|---|---|
| macOS | 原生 | 需要 bash、tmux、python3、Node 22.19+/24+、pnpm |
| Ubuntu 22.04+ / Debian 12+ | 原生 | 同上，另需 `procps`（`ps`）；`dshsactl doctor` 会逐项检查 |
| Windows 10 2004+ / 11 | WSL2 | 用 [install.ps1](install.ps1) 自动准备依赖，见 [Windows 文档](docs/ops/windows.md) |
| 服务器 / 容器 | Docker | 见 [Docker 部署](docs/ops/docker.md) |

Ubuntu / Debian 的系统依赖：

```sh
sudo apt-get update
sudo apt-get install -y curl git tmux procps python3 xz-utils
corepack enable        # 提供 pnpm；也可以 npm install -g pnpm
```

## 远程安装（使用者）

```sh
curl -fsSL --http1.1 --retry 5 --retry-all-errors https://github.com/insky2005/dsh-superagent-ctl/releases/latest/download/install.sh | bash
```

> `raw.githubusercontent.com` 偶尔较慢；`install.sh` 支持 `DSH_SUPERAGENT_BASE` / `DSH_SUPERAGENT_FALLBACK_BASE` 指向镜像。

安装器默认从 **GitHub Releases** 下载预构建的 `dshsactl`，不下载源码、不需要 Node/pnpm；
只有 `--source`/`--archive` 或预构建下载失败时才回退源码归档并现场拼装。
发布件不由 git 保存，而是 `release.yml` 在打 tag 时构建并上传到 GitHub Releases。

可选：同时安装发布件：

```sh
curl -fsSL --http1.1 --retry 5 --retry-all-errors https://github.com/insky2005/dsh-superagent-ctl/releases/latest/download/install.sh | bash -s -- --release https://example.com/dsh-superagent-0.1.0.tgz
```

装完 CLI 后：

```sh
dshsactl init          # 默认拉取 GitHub Releases 里的最新发布件
dshsactl start
```

## Windows（WSL2）

Windows 没有 bash / tmux，运行时完整跑在 **WSL2（Ubuntu）** 里。在 PowerShell 里一条命令装好
系统依赖（Node、pnpm、tmux、python3）+ `dshsactl`，并在 Windows 侧生成 `dshsactl` 垫片：

```powershell
$installer = Join-Path $env:TEMP 'install-dshsa.ps1'
irm https://github.com/insky2005/dsh-superagent-ctl/releases/latest/download/install.ps1 -OutFile $installer
powershell -NoProfile -ExecutionPolicy Bypass -File $installer -Start
```

- 不带 `-Start` 时只装 CLI，之后再 `dshsactl init` / `start`
- 面板地址：Windows 浏览器开 `http://localhost:3082`，`dshsactl open` 会自动带 token
- 前置条件、参数、开机自启与排障见 [Windows（WSL2）安装与运行](docs/ops/windows.md)
- 原生 Windows（cmd / Git Bash）不支持；容器方式见 [Docker 部署](docs/ops/docker.md)

## 自定义安装位置

安装器只装运行时 CLI（默认 `~/.local/bin/dshsactl`），不会装开发命令；
运行时根默认 `~/.dshsa`。自定义位置：

```sh
curl ... | bash -s -- --prefix /opt/dshsa
```

## 快速开始（使用者，从源码）

```sh
git clone --recurse-submodules <本仓库>
cd dsh-superagent

make cli                                   # 生成自包含 dist/dshsactl
make install-cli PREFIX=$HOME/.local       # 安装到 ~/.local/bin/dshsactl

dshsactl doctor
dshsactl init                           # 默认拉取最新发布件
dshsactl start
dshsactl status
dshsactl open
```

也可以直接用仓库内的 `./bin/dshsactl`，它和 `dist/dshsactl` 是同一套运行时命令。

运行时根默认 `~/.dshsa`，换位置：

```sh
DSH_SUPERAGENT_HOME=/opt/dsh-superagent ./bin/dshsactl init
```

## 快速开始（开发者）

```sh
make doctor
make init        # 默认开发模式：link .submodule/... 源码
make start
make status
make lint
```

Makefile 的目标默认把运行时根指向仓库内 `.sa`，不会动 `~/.dshsa`。

开发构建命令和安装后的执行命令**不是同一组**：

| 命令 | 实现 | 安装后是否存在 |
|---|---|---|
| install/start/stop/status/logs/open/env/creds/upgrade/rollback | `lib/superagent.sh` | 是 |
| release/link/build/test/lint/sync/setup/tools/cnb-config | `lib/dev.sh` | 否 |

`make release`、`make test` 这类命令只在源码仓库里可用；安装后的 `dshsactl` 里没有这些函数。

## Docker

镜像在构建阶段完成预安装（系统依赖、`dshsactl`、dsh CLI、bundle、profile、全部来源 CLI），
启动时入口用 `dshsactl initialized` 判断 `/data/.init-done` 与 profile/来源，
匹配就跳过 init（端口/监听地址只走 `prepare` 刷新），只在不匹配或空卷时补做一次。

```sh
docker build -t dsh-superagent:local .
docker run -d --name dsh-superagent --restart unless-stopped \
  -p 3082:3082 -v dshsa-data:/data \
  -e DEEPSEEK_API_KEY='换成你的API Key' \
  -e DSH_SUPERAGENT_ACCESS_PASSWORD='换成访问密码' \
  dsh-superagent:local
```

设置访问密码后，使用者直接打开 `http://<服务器>:3082/`，输入一次密码即可，
不需要看日志或抄 token。可信内网可改用 `-e DSH_SUPERAGENT_AUTO_LOGIN=1` 免密码。
不设密码时仍可沿用 token 模式：`make docker-token`。

init 相关 ENV：`DSH_SUPERAGENT_SOURCES`、`SA_PORT`、`SA_HOST`、`DSH_SUPERAGENT_RELEASE`、
`DSH_SUPERAGENT_NPM_REGISTRY`；`DSH_SUPERAGENT_FORCE_INIT=1` 可强制重跑 init。
完整参数、数据卷和升级说明见 [Docker 部署](docs/ops/docker.md)。

## 初始化 / 升级

`.sa/versions/<ver>/`（或 `~/.dshsa/versions/<ver>/`）存放版本化安装，
`current` 指向当前版本：

首次 `dshsactl init` 会询问启用哪些来源：GitHub（当前启动必需）、钉钉、CNB、飞书；
非交互环境默认只启用 `github`。

`init` 会按选择准备来源工具：

| 来源 | 自动准备 | 还需要用户完成 |
|---|---|---|
| GitHub | 自动下载安装 `gh` + `gh-agent` 包装 | `gh-agent auth login` |
| CNB | `cnb-cli`、`cnb-api` | 写入 CNB 令牌 `~/.dshsa/cnb.token` |
| 钉钉 | 自动安装 `dws`（npm `dingtalk-workspace-cli`） | `dws auth login` 或面板扫码 |
| 飞书 | 自动安装 `lark-cli`（npm `@larksuite/cli`） | 配置 bot 身份 |

```sh
make release                              # 测试 + 构建 + 打包到 .sa/releases/
./bin/dshsactl init                    # 交互选择来源，默认拉取 GitHub Releases 里的最新版
./bin/dshsactl init --release <url|tgz|版本>   # 指定版本/离线
./bin/dshsactl upgrade                    # 默认升级到最新，保留旧版本
./bin/dshsactl rollback                   # 回到上一个版本
./bin/dshsactl versions                   # 已安装版本与当前模式
make link                       # 开发模式：切回 link 当前源码
```

npm 源默认用国内镜像 `https://registry.npmmirror.com/`（`@deepseek-ai/dsh`、`zod` 等已确认可拉取）。
海外或 CI 环境可以切回官方：

```sh
export DSH_SUPERAGENT_NPM_REGISTRY=https://registry.npmjs.org/
```

升级只替换 bundle，`dsh-home/` 里的数据库和状态不动。数据库迁移不可逆，
升级前请按 [006 部署](.submodule/dsh-superagent-prototype/docs/006-deployment.md) 备份 `stateDir`。

## 源码与上游同步

`origin` 是你的 fork，`upstream` 是官方仓库：

```sh
git -C .submodule/dsh-superagent-prototype fetch upstream
git -C .submodule/dsh-superagent-prototype rebase upstream/main feat/cnb-source
git -C .submodule/dsh-superagent-prototype push origin feat/cnb-source
git add .submodule/dsh-superagent-prototype && git commit -m "chore: bump bundle"
```

源码 submodule 指向你的 fork：`git@github.com:insky2005/dsh-superagent-prototype.git`。

- `origin` = 你的 fork（可写）
- `upstream` = 官方 `deepseek-ai/dsh-superagent-prototype`（只读同步）
- `backup` = 本机裸仓库 `backups/remotes/dsh-superagent.git`（临时备份，可删）

首次拉取或换机器：

```sh
git submodule update --init --recursive
```

## 文档

- [文档索引](docs/README.md)
- [本地运行与隔离](docs/ops/quickstart.md)
- [CNB Source 配置](docs/guides/cnb-setup.md)
- [钉钉 Source 快速开始](docs/guides/dingtalk-quickstart.md)

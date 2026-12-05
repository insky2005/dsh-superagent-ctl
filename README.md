# dsh-superagent 部署仓库

这个仓库负责 **安装、运行、升级** `dsh-superagent`。
bundle 源码是独立的 git 仓库，以 submodule 形式挂在 `.submodule/dsh-superagent-prototype`。

## 两条命令线

| 命令 | 面向 | 运行时根 |
|---|---|---|
| `bin/dshsactl` | 使用者：安装、启动、升级、排障 | `~/.local/share/dsh-superagent`（`DSH_SUPERAGENT_HOME` 可覆盖） |
| `make <target>` | 开发者：构建、发布、链接源码、同步上游 | `<repo>/.sa` |

两者共享 `lib/superagent.sh`。`dshsactl` 不暴露开发命令，避免使用者误操作源码；
Makefile 负责开发目标，并把运行时根固定在仓库内 `.sa`。

## 布局

```
.
├── bin/dshsactl               # 运行时命令
├── Makefile                   # 开发命令
├── lib/superagent.sh          # 公共实现
├── docs/                      # 文档索引见 docs/README.md
├── tools/                     # cnb-api / gh-agent 包装
├── .submodule/dsh-superagent-prototype/   # 源码 submodule（独立仓库）
└── .sa/                       # 开发时的运行时根，git 忽略
```

- **源码**：`.submodule/dsh-superagent-prototype`，有自己的分支、远端和 tag。
- **运行时**：`dshsactl` 默认用 `~/.local/share/dsh-superagent`，`make` 用仓库内 `.sa`。
  两边都有 `dsh-home/`、`versions/`、`releases/`、`artifacts/`、`toolchain/`。

## 快速开始（使用者）

```sh
git clone --recurse-submodules <本仓库>
cd dsh-superagent

./bin/dshsactl doctor
./bin/dshsactl install --release <tgz|版本号>   # 发布件由维护者构建
./bin/dshsactl start
./bin/dshsactl status
./bin/dshsactl open
```

运行时根默认 `~/.local/share/dsh-superagent`，换位置：

```sh
DSH_SUPERAGENT_HOME=/opt/dsh-superagent ./bin/dshsactl install --release <tgz>
```

## 快速开始（开发者）

```sh
make doctor
make install        # 默认开发模式：link .submodule/... 源码
make start
make status
make lint
```

Makefile 的目标默认把运行时根指向仓库内 `.sa`，不会动 `~/.local/share/dsh-superagent`。

## 安装 / 升级

`.sa/versions/<ver>/`（或 `~/.local/share/dsh-superagent/versions/<ver>/`）存放版本化安装，
`current` 指向当前版本：

```sh
make release                    # 测试 + 构建 + 打包到 .sa/releases/
./bin/dshsactl install --release <tgz>    # 安装指定版本（不需要源码）
./bin/dshsactl upgrade --release <tgz>    # 升级并保留旧版本，可回滚
./bin/dshsactl rollback                   # 回到上一个版本
./bin/dshsactl versions                   # 已安装版本与当前模式
make link                       # 开发模式：切回 link 当前源码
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

# dsh-superagent 部署仓库

这个仓库只做三件事：**安装、运行、升级** `dsh-superagent`。
bundle 源码是独立的 git 仓库，以 submodule 形式挂在 `.submodule/dsh-superagent-prototype`。

## 布局

```
.
├── sa                         # 安装器 + 启动器（单入口）
├── docs/                      # 文档索引见 docs/README.md
├── tools/                     # cnb-api / gh-agent 包装
├── .submodule/dsh-superagent-prototype/        # 源码 submodule（独立仓库）
└── .sa/                       # 纯运行时，git 忽略，可整体删除重建
```

- **源码**：`.submodule/dsh-superagent-prototype`，有自己的分支、远端和 tag。
- **运行时**：`.sa/`，包含隔离的 `DSH_HOME`、dsh CLI、安装的版本、日志与密钥。
  `.sa` 里没有任何源码；`rm -rf .sa` 只删除运行状态和已安装版本，不会丢代码。

## 快速开始

```sh
git clone --recurse-submodules <本仓库>   # 首次
./sa doctor                               # 环境体检
./sa install                              # 安装（开发模式：link 源码）
./sa start                                # 后台启动
./sa status                               # 健康状态：0/1/2/3
./sa open                                 # 打开面板（自动带 token）
```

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

## 安装 / 升级

`.sa/versions/<ver>/` 存放版本化安装，`.sa/current` 指向当前版本：

```sh
./sa release                      # 测试 + 构建 + 打包到 .sa/releases/
./sa install --release <tgz>      # 安装指定版本（不改源码）
./sa upgrade --release <tgz>      # 升级并保留旧版本，可回滚
./sa rollback                     # 回到上一个版本
./sa versions                     # 列出已安装版本
./sa link                         # 切回开发模式：link 当前源码
```

升级只替换 bundle，`.sa/dsh-home` 里的数据库和状态不动。数据库迁移不可逆，
升级前请按 [006 部署](../.submodule/dsh-superagent-prototype/docs/006-deployment.md) 备份 `stateDir`。

## 文档

- [文档索引](docs/README.md)
- [本地运行与隔离](docs/ops/quickstart.md)
- [CNB Source 配置](docs/guides/cnb-setup.md)
- [钉钉 Source 快速开始](docs/guides/dingtalk-quickstart.md)

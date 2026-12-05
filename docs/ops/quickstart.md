# dsh-superagent 本地运行与隔离（dsadev / dsactl）

隔离 `DSH_HOME`、独立端口，**不动** `~/.dsh`（oh-my-dsh 应用）和 3080/3081。

- 开发机：`./bin/dsadev ...`，运行时根是仓库内 `.sa`
- 其他人员：`./bin/dsactl ...`，运行时根是 `~/.dsh-superagent`

下面以开发命令 `dsadev` 为例；`dsactl` 的安装/启动/升级命令相同，只是不带开发子命令。

## 快速开始

```sh
cd /Users/loie/c/work.ai/dsh-superagent
./bin/dsadev doctor      # 1. 体检（全绿再往下）
./bin/dsadev install     # 2. 一次性安装（幂等，可重复跑）
./bin/dsadev start       # 3. 启动
./bin/dsadev status      # 4. 看状态
./bin/dsadev open        # 5. 打开面板（自动带 token）
```

> `install` 已在本机实测跑通（dsh CLI 0.2.1-rc.3 + bundle 构建 + profile + 挂载 + 配置）。
> `release` / `install --release` / `upgrade` / `rollback` 也已实测。
> `start` 依赖 tmux/ps，必须在你自己的终端里跑。
>
> 直接敲 `./bin/dsadev` 会打印用法 + 当前状态；`./bin/dsadev help <命令>` 看细节。
> 运行时命令也可以直接用 `./bin/dsactl`，它不暴露 release/link/lint 等开发命令。

## 命令

| 命令 | 作用 |
|---|---|
| `./bin/dsadev doctor` | 体检：node / pnpm / git / python3 / tmux / gh / dsh / 端口 / 是否已初始化 |
| `./bin/dsadev install` | 装 dsh CLI（本地）→ 初始化源码 submodule → 构建 → 建 profile → 挂载 link → 写机器配置。**不复制任何凭据** |
| `./bin/dsactl install --release <tgz>` | 安装发布件：解包到 `<运行时根>/versions/<ver>`，以 `file:` 装进 profile |
| `./bin/dsadev release` | 测试 + 构建 + 打包到 `.sa/releases/` |
| `./bin/dsactl upgrade --release <tgz>` | 升级到发布件，保留旧版本 |
| `./bin/dsactl rollback` | 回到上一个版本 |
| `./bin/dsactl versions` | 列出已安装版本、当前模式与回滚目标 |
| `./bin/dsadev link` | 从发布模式切回开发模式（link 源码） |
| `./bin/dsadev start` | 在专用 tmux server 里后台启动 |
| `./bin/dsadev stop` | 优雅停止（等 Executor 收尾，最多 5 分钟） |
| `./bin/dsadev restart` | 重启 |
| `./bin/dsadev status` | 健康状态，退出码：`0` 正常 / `1` 没跑·重复·无响应 / `2` 部件报错 / `3` 等配置 |
| `./bin/dsadev logs [-f]` | 最新启动日志（`-f` 跟随） |
| `./bin/dsadev open` | 打开面板，自动从日志里取 `?token=` |
| `./bin/dsadev env` | 打印隔离环境变量，可 `source` |
| `./bin/dsadev creds` | 看凭据文件状态 / 怎么单独配 |
| `./bin/dsadev tmux [..]` | 连到专用 tmux server |
| `./bin/dsadev uninstall` | 卸载说明 |
| `./bin/dsadev help [命令]` | 单个命令的细节，例：`./bin/dsadev help status`；直接敲 `./bin/dsadev` 也行 |
| `./bin/dsadev qoder install` | 把 Qoder CN 模型接进来（社区插件 + 宿主包链接） |
| `./bin/dsadev qoder pat` | 交互式写入 Qoder CN PAT（不回显，存 `.sa/secrets.env` 600） |
| `./bin/dsadev qoder status` | 插件 / 宿主链接 / PAT / 配置树 四项状态 |
| `./bin/dsadev lint` | 自检：语法 + 中文 locale 隐患（改过脚本后跑一下） |

## 目录（源码与运行时分离）

```
dsh-superagent/                # 部署仓库根（本仓库）
├── bin/dsactl                 # 运行时命令（安装/启停/升级）
├── bin/dsadev                 # 开发命令（构建/发布/链接源码）
├── lib/superagent.sh          # 公共实现
├── docs/                      # 文档（guides / design / ops）
├── tools/                     # cnb-api、gh-agent 包装
└── .submodule/dsh-superagent-prototype/        # 源码 submodule（独立的 git 仓库）

.sa/                           # 纯运行时，git 忽略，可整体删除重建
├── dsh-home/                  # 隔离的 DSH_HOME（相当于临时的 ~/.dsh）
│   ├── profiles/superagent/
│   │   └── cordis.patch.yml   # 面板端口 3082 + stateDir
│   ├── state/superagent/      # 数据库、锁、git 配置、Ticket 工作目录
│   └── .credentials.yaml      # 只有你在面板里填过 API key 才会有
├── versions/<ver>/            # 版本化安装的 bundle（发布模式）
├── artifacts/                 # 启动日志、control 文件
├── toolchain/                 # 本地安装的 dsh CLI（不进全局 npm）
├── bin/tmux                   # 指向专用 socket 的 tmux shim
└── port                       # 实际使用的面板端口
```

源码同步：

```sh
git -C .submodule/dsh-superagent-prototype fetch upstream
git -C .submodule/dsh-superagent-prototype rebase upstream/main
git add .submodule/dsh-superagent-prototype && git commit -m "chore: bump bundle"
```

## 隔离设计（为什么不会打架）

| | 你的应用 | 本脚本 |
|---|---|---|
| DSH_HOME | `~/.dsh`（dsh 0.2.0-rc.2） | `.sa/dsh-home`（dsh 0.2.1-rc.3） |
| 面板端口 | 3080 / 3081 | 3082 起，自动挑空闲 |
| tmux | 你的默认 server | 专用 socket `dsh-superagent` |
| dsh CLI | App 内置 | `.sa/toolchain`（不 `npm i -g`） |

两套 DSH 版本不同、数据库各存一份，**不会触发不可回滚的 schema 迁移**。

## 第一次启动会看到什么

- `./bin/dsadev status` 返回 **3**、setup 里写 `repositoryUnset` —— **正常**。它在等你去面板里填 GitHub 仓库。
- 面板直接访问 `http://127.0.0.1:3082` 会 **401**，必须带 token；`./bin/dsadev open` 会从日志自动取。
- 想手动看：`./bin/dsadev logs | grep token=`，把整条 URL 复制到浏览器。

## 模型凭据：脚本一个字节都不复制

**不管你的机器上有没有 `~/.dsh`，`sa` 都不读、不写、不复制它。** 隔离环境用自己的
`.sa/dsh-home/.credentials.yaml`，初始不存在，由你自己填写。

dsh 解析 API key 的优先级（源码 `dsh-credentials-local`）：

```
$DSH_HOME/.credentials.yaml   ← 面板里存的那份（最高优先级）
> 进程环境变量                 ← 如 DEEPSEEK_API_KEY
> <启动 cwd>/.env
> $DSH_HOME/.env
```

| 方式 | 操作 | 说明 |
|---|---|---|
| 面板填写（推荐） | `./bin/dsadev open` → Models 页填 API key | 只写进隔离环境 |
| 环境变量 | `export DEEPSEEK_API_KEY=sk-…` 后 `./bin/dsadev start` | 文件不存在或没有该条目时才生效 |
| 指定独立文件 | `cordis.patch.yml` 里给 `credentials` 插件加 `path: /path/to/creds.yaml` | 想放到别处时用 |

注意：

- 文件优先级高于环境变量：想让 `DEEPSEEK_API_KEY` 生效，先 `rm -f .sa/dsh-home/.credentials.yaml`。
- 面板里改 key **只写隔离环境**；反过来 `~/.dsh` 也不会被这个实例读到。
- `./bin/dsadev creds` 随时看当前文件是否存在、有没有盖掉环境变量。

## Qoder CN（可选，社区插件）

把 Qoder CN 的订阅额度接进来当模型用，全程在 `.sa` 内，不动 `~/.zshrc`：

```sh
./bin/dsadev qoder install     # 装 @yeeeck/dsh-connect-qoder + 链接宿主包
./bin/dsadev qoder pat         # 粘贴 pt- 开头的 PAT（不回显）
./bin/dsadev qoder status      # 四项检查
./bin/dsadev restart           # 生效
```

**三个关键事实**

1. **PAT 不走面板、不进 `.credentials.yaml`**，只认环境变量。脚本把它写进 `.sa/secrets.env`（600），
   在 `start/restart` 时注入，并由 tmux shim 推进专用 socket 的全局环境——所以 pane 一定拿得到。
2. **插件声明的 peer 依赖不会被 pnpm 装上**。必须在 profile 里把宿主的
   `@deepseek-ai` / `@earendil-works` **符号链接**过去，否则 `import` 报
   `ERR_MODULE_NOT_FOUND`，而且**运行日志一个字都不报**，表现就是"模型没出现"。
   `./bin/dsadev qoder install` 已经帮你做这件事（`./bin/dsadev qoder status` 可复查）。
3. **macOS 读不到 Qoder 桌面端登录态**（那条解密链是 PowerShell + DPAPI，仅 Windows）。
   在 Mac 上只有两条路：插件的浏览器设备登录，或环境变量 PAT。用 PAT 最确定。

PAT 获取：<https://qoder.cn> → 设置 → 个人访问令牌 → 创建（`pt-` 前缀，只显示一次）。

改完 PAT 必须 `./bin/dsadev restart`——tmux 里那个 dsh 进程要重新继承环境。

## 装完之后还要做的（只能人工）

1. **模型 provider**：面板 Models 页填 API key（第一次必须填，脚本不复制任何凭据）。
2. **agent 的 GitHub 小号**：建号 → 给目标仓库写权限 → 接受邀请。
3. **`gh-agent` wrapper + 登录**：

   ```sh
   mkdir -p ~/.local/bin
   cat > ~/.local/bin/gh-agent <<'EOF'
   #!/bin/sh
   GH_CONFIG_DIR="$HOME/.config/gh-agent" exec gh "$@"
   EOF
   chmod +x ~/.local/bin/gh-agent
   gh-agent auth login          # 用 agent 账号登录
   gh-agent api user --jq .login
   ```

4. **面板配置**：Sources 填 `owner/name` + agent CLI 绝对路径；Policy 填允许派活的 GitHub 登录名（先只放你自己）；Execution 填 checkout 来源与 commit 身份。
5. 试跑：用允许名单里的账号，在仓库 issue 里评论 `@<agent login> <需求>`，约一分钟出现 Ticket。

## 常用覆盖项

```sh
SA_PORT=3090 ./bin/dsadev install      # 指定端口（写进 cordis.patch.yml）
SA_FORCE_PATCH=1 ./bin/dsadev install  # 重建 cordis.patch.yml（覆盖手改）
SA_DSH_HOME=~/somewhere ./bin/dsadev install   # 换 DSH_HOME 位置
SA_PROFILE=sa2 ./bin/dsadev install    # 换 profile 名（可并存多套）
```

## 排错

| 现象 | 处理 |
|---|---|
| `status` 返回 3 | 面板里还有必填项没配，按提示补 |
| `status` 返回 1 | `./bin/dsadev logs`；常见是端口被占或 dsh 版本不匹配 |
| 面板 401 | 用 `./bin/dsadev open`（带 token），别直接敲 URL —— 401 是正常现象，不是挂了 |
| `start` 卡住没反应 | 旧版 tmux shim 会 exec 自己形成死循环；现已修，重跑任意 `./bin/dsadev` 命令会重生成 `.sa/bin/tmux`。检查：`cat .sa/bin/tmux` 里必须是真实路径（如 `/opt/homebrew/bin/tmux`） |
| `start` 说在后台运行但打不开 | 正常：它跑在 tmux 里，终端立刻返回；用 `./bin/dsadev open` |
| 改了端口没生效 | `SA_FORCE_PATCH=1 ./bin/dsadev install && ./bin/dsadev restart` |
| 切了 nvm 版本后起不来 | 脚本会自动找 22.19+ 的版本；仍失败则 `nvm use 22.23.2` |
| 想干掉 tmux 里的实例 | `./bin/dsadev stop`，或 `./bin/dsadev tmux kill-session -t dsh-superagent` |
| npm 报 EPERM | `sudo chown -R $(id -u):$(id -g) ~/.npm` |

## 工具目录布局（toolchain 下按子目录存放）

所有本地工具都在 `.sa/toolchain` 里，每个工具一个子目录、各自的 `package.json`，
互相升级不会牵连：

```text
.sa/
├── toolchain/
│   ├── dsh/          dsh CLI（版本钉死 0.2.1-rc.3，不放 caret）
│   │   └── node_modules/@deepseek-ai   ← 宿主包的唯一来源
│   └── cnb-cli/      官方 @cnbcool/cnb-cli（独立，不与 dsh 共用 node_modules）
├── bin/              cnb-api（适配脚本）、gh-agent、tmux shim
├── cnb.token         CNB PAT（600）
├── gh/               gh-agent 的 GH_CONFIG_DIR
├── .npm-cache        npm 缓存（避免写 ~/.npm 时 EPERM）
├── .pnpm-store       pnpm store
├── .submodule/dsh-superagent-prototype  bundle 的 checkout（node_modules/@deepseek-ai → toolchain/dsh/...）
└── dsh-home/         隔离的 DSH_HOME（profile、state、sessions）
```

两条软链是**强制**的，都指向 `toolchain/dsh/node_modules/@deepseek-ai`：

| 位置 | 为什么 |
|---|---|
| `.submodule/dsh-superagent-prototype/node_modules/@deepseek-ai` | bundle 自带的是 alpha.2，与运行时 rc.3 不是同一代；两份会让 dsh-tools 的 Symbol 分裂，agent 派发工具时报 `reading 'prepare'` |
| `dsh-home/profiles/<profile>/node_modules/@deepseek-ai` | 插件声明的 peer 依赖要指到宿主同一份物理文件，否则 `ERR_MODULE_NOT_FOUND` |

`./bin/dsadev install` 与 `./bin/dsadev tools install` 都会自动建立这两条链接，不用手改。

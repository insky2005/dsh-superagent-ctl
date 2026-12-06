# Windows（WSL2）安装与运行

本项目运行时依赖 **bash / tmux / python3 / 符号链接**，这些在原生 Windows（cmd、PowerShell、Git Bash）上都没有，
所以 Windows 侧的官方支持方式是 **WSL2（Ubuntu）**：运行时完整跑在 Linux 子系统里，
Windows 只负责打开浏览器和敲命令。

> 需要在原生 Windows 上跑：不支持。需要容器方式：见 [Docker 部署](docker.md)。

## 一、前置条件

| 项 | 要求 |
|---|---|
| Windows | Windows 10 2004+（build 19041+）或 Windows 11 |
| 虚拟化 | BIOS/系统里开启（WSL2 必需） |
| WSL | WSL2 + 一个 Debian/Ubuntu 系发行版（推荐 Ubuntu 22.04/24.04） |
| 网络 | 能访问 GitHub Releases 与 npm 源（默认 npmmirror，可改） |

还没有 WSL 的机器，用**管理员 PowerShell**：

```powershell
wsl --install -d Ubuntu
```

重启 Windows，首次进入 Ubuntu 时建好**普通用户**（不要用 root），再继续。

确认版本：

```powershell
wsl -l -v          # VERSION 必须是 2
wsl --update       # 版本太老时先升级
```

## 二、一键安装

在 PowerShell（普通权限即可）里下载并运行安装器：

```powershell
$installer = Join-Path $env:TEMP 'install-dshsa.ps1'
irm https://github.com/insky2005/dsh-superagent-ctl/releases/latest/download/install.ps1 -OutFile $installer
powershell -NoProfile -ExecutionPolicy Bypass -File $installer
```

装完直接初始化并启动、自动打开面板：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File $installer -Start
```

安装器做四件事：

1. 检查 Windows 版本、`wsl.exe`、WSL2 发行版（默认挑名字以 `Ubuntu` 开头的那个）
2. 以 root 在该发行版里装系统依赖：`curl` / `git` / `tmux` / `procps`（`ps`）/ `python3` / Node.js 22+ / pnpm
3. 以普通用户跑仓库的 `install.sh`，把 `dshsactl` 装到 `~/.local/bin`
4. 在 `%USERPROFILE%\.local\bin\dshsactl.cmd` 生成垫片并加入**用户 PATH**，
   这样 PowerShell 里可以直接敲 `dshsactl`（命令会被转发进 WSL）

### 参数

| 参数 | 说明 |
|---|---|
| `-Distro Ubuntu-24.04` | 指定发行版；默认按名字挑 Ubuntu |
| `-WslUser me` | 用哪个 Linux 用户；发行版默认用户是 root 时必填 |
| `-Prefix /home/me/.local` | CLI 安装目录（WSL 内的绝对路径，默认 `~/.local`） |
| `-Start` | 安装完成后执行 `dshsactl init` + `start` 并打开面板 |
| `-NoShim` | 不生成 `dshsactl.cmd` 垫片、不改 PATH |
| `-InstallWsl` | 自动执行 `wsl --install`（需要管理员，通常要重启） |
| `-Base <url>` | 发布件根地址；镜像/内网离线时用 |
| `-BootstrapPath .\scripts\wsl-bootstrap.sh` | 用仓库里的引导脚本，不下载（离线/开发用） |

> 首次 `init` 在交互终端里会询问启用哪些来源（GitHub / 钉钉 / CNB / 飞书）；
> 非交互场景默认只启用 `github`。想多选就在 WSL 终端里手动跑一次 `dshsactl init`。

## 三、日常使用

PowerShell 里（垫片已就绪）：

```powershell
dshsactl version   # 确认垫片通到 WSL（应打印 CLI 与运行时版本）
dshsactl doctor    # 体检：Node / pnpm / tmux / 端口 / 初始化状态
dshsactl init      # 首次初始化：拉发布件、建 profile、准备来源工具
dshsactl start     # 后台启动（专用 tmux server）
dshsactl status    # 0 正常 / 1 没跑 / 2 部件报错 / 3 等配置
dshsactl open      # 用 Windows 默认浏览器打开面板（自动带 token）
dshsactl logs -f   # 跟踪日志
dshsactl upgrade   # 升级到最新发布件
dshsactl rollback  # 回滚上一个版本
```

等价地在 WSL 终端里用：

```powershell
wsl -d Ubuntu
dshsactl status
```

### 面板地址

- WSL2 默认开启 `localhostForwarding`，Windows 浏览器直接开 **http://localhost:3082** 即可
- 端口由 `dshsactl` 在 3082–3099 里挑，实际端口看 `dshsactl status`
- 面板需要 `?token=`：用 `dshsactl open` 会自动从日志里取
- 想固定端口：`$env:SA_PORT=3083` 之后 `dshsactl restart`（在 WSL 里则 `export SA_PORT=3083`）

### 数据与备份

运行时根默认 `~/.dshsa`（即 `DSH_SUPERAGENT_HOME`），在 Windows 里可以这样看：

```
\\wsl$\Ubuntu\home\<用户名>\.dshsa
```

- 数据库、凭据、版本、日志都在里面
- 升级只换 bundle，不动 `dsh-home/`；但数据库迁移不可逆，升级前建议复制一份
- **不要把运行时根放到 `/mnt/c`**：跨文件系统 IO 慢，且 pnpm 符号链接容易出问题
- 卸载：`dshsactl uninstall --yes`（会二次确认），再删垫片与 PATH 条目（见下）

## 四、开机自启（可选）

WSL 不会随 Windows 登录自动拉起服务，用任务计划程序在登录时执行一次 `start`（幂等）：

```powershell
schtasks /create /tn dsh-superagent /sc onlogon /f /tr "wsl.exe -d Ubuntu -- /home/<用户名>/.local/bin/dshsactl start"
```

- 删除：`schtasks /delete /tn dsh-superagent /f`
- `wsl --shutdown`、重启、系统睡眠深恢复后 tmux 会话会消失，重跑 `dshsactl start` 即可
- 机器长期无人值守的生产部署，建议用 Linux 服务器 + [Docker](docker.md)，不要依赖桌面会话

## 五、卸载

```powershell
dshsactl stop
dshsactl uninstall --yes            # 删 ~/.dshsa（加 --all 连 CLI 一起删）

# 再清掉 Windows 侧垫片
Remove-Item "$env:USERPROFILE\.local\bin\dshsactl.cmd" -ErrorAction SilentlyContinue
# PATH 里的 %USERPROFILE%\.local\bin 可在「环境变量」里手动删
```

彻底不要 WSL 的话，在「设置 → 应用」里卸载 Ubuntu，或 `wsl --unregister Ubuntu`（会删除该发行版全部数据）。

## 六、排障

| 现象 | 处理 |
|---|---|
| `wsl -l -v` 显示 VERSION=1 | `wsl --shutdown` 后 `wsl --set-version <发行版> 2` |
| 安装器报「没有发行版」 | 管理员 PowerShell：`wsl --install -d Ubuntu`，重启后先建普通用户 |
| `dshsactl init` 报缺 tmux / python3 / ps | `wsl -d Ubuntu -u root -- bash -lc "apt-get update && apt-get install -y tmux python3 procps"` |
| Node 版本不够 | `wsl` 里 `node -v`；用 `DSH_SUPERAGENT_NODE_MIRROR` 换镜像后重跑安装器 |
| npm/pnpm 下载慢 | `export DSH_SUPERAGENT_NPM_REGISTRY=https://registry.npmjs.org/`（或保持 npmmirror） |
| WSL 里访问不了 GitHub | 在 WSL 里配代理：`export all_proxy=http://<Windows 主机IP>:7890`；Windows 的系统代理不会被 WSL2 自动继承 |
| apt 太慢 | 换成国内 Ubuntu 镜像源后再重跑安装器 |
| PowerShell 里 `dshsactl` 找不到 | 新开一个终端（PATH 变更只对新会话生效），或直接用 `wsl -d Ubuntu -- bash -lc "dshsactl status"` |
| 面板打不开 | `dshsactl status`；`dshsactl logs` 看启动日志；确认没被安全软件拦 localhost |
| 中文输出乱码 | Windows Terminal 里 `chcp 65001`，安装器已设置 UTF-8 输出 |
| 服务「自己停了」 | 多半是 `wsl --shutdown` 或重启；`dshsactl start` 重新拉起 |

体检：

```powershell
dshsactl doctor
```

诊断信息里「运行环境」一栏应显示 `WSL2`。

## 七、开发（在 WSL 里改这个仓库）

```bash
git clone --recurse-submodules <本仓库>
cd dsh-superagent
make cli
make lint        # 改过脚本后跑一次
./bin/dshsactl init
```

注意：仓库放在 WSL 家目录（`~/dsh-superagent`），不要放在 `/mnt/c/...`。

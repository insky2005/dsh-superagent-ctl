# Docker 部署

镜像把 **系统依赖 + dshsactl + dsh CLI + dsh-superagent bundle + profile 配置** 都在构建阶段装好，
运行时入口只判断一次是否需要 `init`，避免每次重启重复下载/安装。

- 构建阶段：`dshsactl init` 写入镜像内的 `/data`，并生成 `/data/.init-done`
- 启动阶段：入口读 `/data/.init-done`，校验 profile、bundle、来源是否仍然匹配
  - 匹配 → 跳过 `init`，只执行 `dshsactl prepare` 刷新监听地址/端口
  - 文件被空卷覆盖，或来源变化 → 再执行一次 `dshsactl init`
- 专门处理监听地址：dsh-superagent 的 orchestrator 要求 Web 服务只监听 loopback，
  所以容器内 `SA_HOST=127.0.0.1`；入口启动一个访问代理监听容器 eth0:`SA_PORT`，
  转发到 `127.0.0.1:<SA_PORT>`，Docker 的 `-p` 映射到这个 eth0 端口
- 面向使用者：设置 `DSH_SUPERAGENT_ACCESS_PASSWORD` 后，用户访问干净 URL 输入一次密码，
  代理自动完成 dsh token 交换；不设置密码时退回 token 模式
- 容器主进程：`dshsactl run`，即 `dsh --profile <profile> --no-open` 前台运行
  （不用 tmux，Docker 能正确接管 PID 1 和停止信号）

## 构建

```sh
docker build -t dsh-superagent:local .

# 或用 Makefile 传构建参数
make docker-build DOCKER_BUILD_ARGS='--build-arg APT_MIRROR=mirrors.aliyun.com'
```

> dsh CLI 和来源 CLI 在独立缓存层（由 `DSH_VERSION` / `DSH_SUPERAGENT_INSTALL_SOURCES` /
> `docker/preinstall.cjs` 决定）。之后只改 `lib/superagent.sh` 或入口脚本，不会重新下载
> dsh CLI / 钉钉 CLI，构建只会重跑较快的 profile + bundle 安装。

常用构建参数：

| 参数 | 默认 | 说明 |
|---|---|---|
| `DSH_SUPERAGENT_INSTALL_SOURCES` | `github,dingtalk,cnb,feishu` | **构建期预装**哪些来源工具；默认全部装好，运行时不再下载 |
| `DSH_VERSION` | `0.2.1-rc.3` | 预装的 dsh CLI 版本；与 `lib/superagent.sh` 默认值保持一致 |
| `DSH_SUPERAGENT_SOURCES` | `github` | 运行时**启用**哪些来源；只改 `cordis.patch.yml` 的 disabled 开关 |
| `SA_PORT` | `3082` | 预装时写入面板配置的端口 |
| `SA_HOST` | `127.0.0.1` | dsh 监听地址，必须是 loopback；外部访问由容器内访问代理转发 |
| `DSH_SUPERAGENT_RELEASE` | 空 | 指定发布件（URL/tgz/版本号）；空则拉最新版 |
| `DSH_SUPERAGENT_RELEASES_BASE` | GitHub Releases | 发布件下载根，可指向内网镜像 |
| `APT_MIRROR` | `mirrors.aliyun.com` | Debian apt 镜像；设为空使用官方源，可换清华/腾讯等 |
| `NPM_REGISTRY` | `https://registry.npmmirror.com/` | npm 源，同时写入运行时 `.npmrc` |
| `GH_VERSION` | `2.106.1` | 预装的 GitHub CLI 版本 |
| `NODE_IMAGE` | `node:22-bookworm-slim` | 基础镜像 |

```sh
# 例：换 apt / npm 镜像 + 预装钉钉来源 + 固定发布件
docker build -t dsh-superagent:local \
  --build-arg APT_MIRROR=mirrors.tuna.tsinghua.edu.cn \
  --build-arg NPM_REGISTRY=https://registry.npmmirror.com/ \
  --build-arg DSH_SUPERAGENT_INSTALL_SOURCES=github,dingtalk \
  --build-arg DSH_SUPERAGENT_RELEASE=https://example.com/dsh-superagent-0.1.0.tgz .

# 回退官方 Debian 源
docker build -t dsh-superagent:local --build-arg APT_MIRROR= .
```

## 启动

```sh
docker run -d --name dsh-superagent \
  --restart unless-stopped \
  -p 3082:3082 \
  -v dshsa-data:/data \
  -e DEEPSEEK_API_KEY='换成你的API Key' \
  -e DSH_SUPERAGENT_ACCESS_PASSWORD='换成你的访问密码' \
  dsh-superagent:local
```

需要启用钉钉/CNB/飞书时，再加：

```sh
-e DSH_SUPERAGENT_SOURCES=github,dingtalk,cnb,feishu
```

> 镜像默认在构建期装好全部来源工具；运行时改 `DSH_SUPERAGENT_SOURCES` 只切换启用状态，
> 不会重新下载。只有用 `DSH_SUPERAGENT_INSTALL_SOURCES` 构建了精简镜像，或挂载了空
> bind mount 时，才可能现场安装（钉钉包约 145MB）。

设置 `DSH_SUPERAGENT_ACCESS_PASSWORD` 后，使用者只需要打开：

```text
http://<服务器地址>:3082/
```

输入一次访问密码即可，**不需要看日志、不需要抄 token**。密码登录态 cookie 30 天，
容器重启/重建后仍然有效（同一 `/data` 卷）。

如果完全在可信内网，也可以不设密码，改用免密码自动登录：

```sh
-e DSH_SUPERAGENT_AUTO_LOGIN=1
```

不设密码且不开自动登录时，行为与之前一致：需要 token。

取 token（仅 token 模式需要）：

```sh
docker logs dsh-superagent 2>&1 | grep -m1 'token='
# 或
make docker-token
# 远程访问把日志里的 127.0.0.1 换成服务器地址/域名
```

### 三种访问模式

| 模式 | 配置 | 使用者体验 |
|---|---|---|
| 访问密码（推荐） | `DSH_SUPERAGENT_ACCESS_PASSWORD=...` | 打开 URL，输入一次密码，30 天免登录 |
| 免密码自动登录 | `DSH_SUPERAGENT_AUTO_LOGIN=1` | 打开 URL 直接进；**仅限可信内网** |
| token（默认） | 不配置上面两项 | 需要从日志复制带 `?token=` 的 URL |

密码模式的实际流程：

1. 用户访问 `http://<host>:<port>/`
2. 代理返回登录页，输入 `DSH_SUPERAGENT_ACCESS_PASSWORD`
3. 代理设置 `dshsa_access` cookie（30 天），并自动用当前 dsh token 换取
   `dsh-auth-*` cookie
4. 之后直接访问干净 URL 即可；容器重启/重建后 cookie 仍有效

也可以把密码放进文件，避免出现在 `docker inspect` 里：

```sh
-e DSH_SUPERAGENT_ACCESS_PASSWORD_FILE=/run/secrets/dshsa_password
```

> 访问密码和 dsh cookie 都通过 HTTP 明文传输；公网部署请在前面加 HTTPS 反向代理，
> 并确保代理转发 WebSocket Upgrade。多人共用时使用同一个访问密码即可，
> 修改密码会让所有已登录浏览器的 `dshsa_access` cookie 失效。

token 模式的细节：

- dsh 的 launch token 每次进程启动都会变，只在日志里出现。
- token 换来的 `dsh-auth-*` cookie 有效期 30 天，签名 key 在 `/data` 里，
  所以容器重启/重建后旧 cookie 仍有效（已实测）。
- 不要把带 token 的 URL 当书签；登录后用不带 token 的地址。
- token 等同于登录凭据，日志和 `make docker-token` 的输出不要公开。

健康检查：`docker ps` 里的 STATUS 会显示 `healthy`。面板要求 token 时返回 401，
健康检查把 401/403 视为存活，不算失败。

## 运行时 ENV

以下变量都可以在 `docker run -e ...` 覆盖。来源变化会让入口重新执行一次 `init`；
端口/监听地址变化只走 `prepare` 刷新配置，不重装。

| 变量 | 默认 | 说明 |
|---|---|---|
| `DSH_SUPERAGENT_HOME` | `/data` | 运行时根，建议挂载持久卷 |
| `SA_DOCUMENTS_DIR` / `DSH_SUPERAGENT_DOCUMENTS_DIR` | `/data/workspaces` | 默认工作区父目录；容器里没有 xdg-user-dir，必须显式指定 |
| `DSH_SUPERAGENT_PROFILE` | `superagent` | dsh profile 名 |
| `DSH_SUPERAGENT_SOURCES` | `github` | 启用来源，逗号分隔 |
| `SA_PORT` / `DSH_SUPERAGENT_PORT` | `3082` | 面板端口 |
| `SA_HOST` / `DSH_SUPERAGENT_HOST` | `127.0.0.1` | dsh 监听地址，保持 loopback |
| `SA_PROXY_HOST` | `auto` | 访问代理监听地址；`auto` 解析容器 eth0 IPv4 |
| `DSH_SUPERAGENT_ACCESS_PASSWORD` | 空 | 访问密码；设置后启用登录页 + 自动 token 登录 |
| `DSH_SUPERAGENT_ACCESS_PASSWORD_FILE` | 空 | 从文件读访问密码，优先级高于上面的 ENV |
| `DSH_SUPERAGENT_AUTO_LOGIN` | `0` | `1` 时免密码自动登录；仅限可信网络 |
| `DSH_SUPERAGENT_RELEASE` | 空 | 需要 init 时传给 `init --release` |
| `DSH_SUPERAGENT_RELEASES_BASE` | GitHub Releases | 发布件下载根 |
| `DSH_SUPERAGENT_NPM_REGISTRY` | npmmirror | npm 源 |
| `SA_PNPM_STORE_DIR` / `DSH_SUPERAGENT_PNPM_STORE_DIR` | `/data/.pnpm-store` | pnpm store 固定在数据卷内，避免镜像层与卷不一致 |
| `DSH_SUPERAGENT_AUTO_INIT` | `1` | 未初始化时是否自动 init；`0` 则直接报错退出 |
| `DSH_SUPERAGENT_FORCE_INIT` | `0` | 强制重跑 init（升级/修配置时用） |
| `DEEPSEEK_API_KEY` | 空 | 没有 `.credentials.yaml` 时生效 |

```sh
# 换端口：入口只刷新配置（prepare），不重跑 init
docker run -d --name dsh-superagent -p 3090:3090 \
  -e SA_PORT=3090 -v dshsa-data:/data dsh-superagent:local
```

## 数据卷与持久化

- **命名卷（推荐）**：`-v dshsa-data:/data`。Docker 首次创建空卷时会把镜像里的
  `/data`（profile、bundle、workspaces 等）复制进卷；CLI 在 `/opt/dshsa`，不参与卷复制。
  > 注意：命名卷由 Docker 管理，**不会在当前目录生成 `dshsa-data/` 文件夹**。
  > macOS/Windows 的 Docker Desktop 里它位于虚拟机内部，宿主机文件管理器看不到；
  > 用 `docker volume inspect dshsa-data` 或 `docker exec dsh-superagent ls -la /data` 查看。
- **bind mount**：`-v "$PWD/dshsa-data:/data"` 会盖住镜像里的 /data；如果目录是空的，
  入口检测不到 `.init-done`，会自动跑一次完整 init（需要网络）。
- 不要多个容器同时挂同一个卷：dsh 的 stateDir、数据库和端口文件会互相冲突。
- **预装 CLI 不在卷里**：dsh CLI 和来源 CLI 安装在镜像的 `/opt/dshsa`，卷里只放
  `dsh-home/`、`workspaces/`、数据库和凭据等可变数据。所以换镜像时工具自动跟着镜像走，
  不会被已有命名卷盖住，也不会因为挂载卷而重装。
- 旧版本镜像创建的卷里可能还留有 `/data/toolchain`、`/data/bin`，新镜像不会再用它们；
  不需要手动删除，也不影响启动。

## 升级

新镜像重建容器时，旧命名卷里的 `.init-done` 仍然存在，入口默认不会覆盖用户数据。
需要显式重跑 init 来安装新发布件：

```sh
docker rm -f dsh-superagent
docker run -d --name dsh-superagent --restart unless-stopped \
  -p 3082:3082 -v dshsa-data:/data \
  -e DSH_SUPERAGENT_FORCE_INIT=1 \
  dsh-superagent:latest
```

之后正常启动不需要再带 `DSH_SUPERAGENT_FORCE_INIT`。升级前建议备份 `/data`：

```sh
docker run --rm -v dshsa-data:/data -v "$PWD":/backup alpine \
  tar -czf /backup/dshsa-backup.tgz -C /data .
```

## 依赖登录 / 凭据

- 模型 key：推荐面板 Models 页填写；或 `-e DEEPSEEK_API_KEY=...`。
  面板写出的 `/data/dsh-home/.credentials.yaml` 优先级更高，会盖住环境变量。
- GitHub：`docker exec -it dsh-superagent /opt/dshsa/bin/gh-agent auth login`；
  也可以直接给容器 `GH_TOKEN`。
- 钉钉：`docker exec -it dsh-superagent /opt/dshsa/bin/dws auth login`，或在面板扫码。
- 其他来源工具都在 `/opt/dshsa/bin` 或 `/opt/dshsa/toolchain` 下。

## 排障

| 现象 | 处理 |
|---|---|
| 启动日志说未初始化 | 检查 `/data` 是否被空 bind mount 覆盖；或设 `DSH_SUPERAGENT_AUTO_INIT=1` |
| 启动停在 CNB/钉钉 CLI，像卡住 | 仅在使用精简 `DSH_SUPERAGENT_INSTALL_SOURCES` 或空卷时会现场安装 `dingtalk-workspace-cli`（约 145MB）；默认镜像已预装。看 `docker logs` 的“安装钉钉 CLI”行 |
| 每次启动都跑 init | 只有 profile/当前版本/来源工具缺失或空卷才重跑；来源启用/禁用和端口/地址变化只走 `prepare`，看 `docker logs` 的 `initialized` 判断 |
| 面板打不开 | 保持 `SA_HOST=127.0.0.1`；确认 `docker logs` 里有 `dsh-proxy listening` 和 `-p` 映射 |
| 面板 401 | 正常，用日志里带 `?token=` 的地址 |
| 忘记访问密码 | 换一个 `DSH_SUPERAGENT_ACCESS_PASSWORD` 重启；旧登录 cookie 自动失效 |
| 想重装但保留数据 | `-e DSH_SUPERAGENT_FORCE_INIT=1` |
| 启动报 `Lock file is already being held` | 入口会自动清理上次强制退出留下的锁；自定义 `SA_DSH_HOME` 时手动删 `<state>/<profile>.lock` |
| 面板提示“无法创建默认工作区” | 容器内没有 `xdg-user-dir`；镜像默认设了 `DSH_SUPERAGENT_DOCUMENTS_DIR=/data/workspaces`。旧版卷可显式加该 ENV 后重启 |
| 完全重置 | `docker rm -f dsh-superagent && docker volume rm dshsa-data` |

## 已知限制

- 镜像默认以 root 运行，方便直接写 `/data`；生产环境建议配合只读 rootfs、受限网络和卷权限另行加固。
- 容器内只跑一个 profile；多实例请起多个容器并各用独立卷/端口。
- 访问代理是单密码模式，没有多用户账号/审计；需要这些能力时在前面接 OIDC/SSO 反向代理。
- 容器主进程由 `dshsactl run` 前台承载，日常排障优先用 `docker logs`、
  `docker exec ... dshsactl env` 和健康检查；`start/stop/logs` 依赖 tmux/日志文件，
  不保证在容器里可用（官方路径是 Docker 的 stop/restart 和 `docker logs`）。

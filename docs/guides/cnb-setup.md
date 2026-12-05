# CNB Source 安装与配置

> 面向：想在自己的 dsh-superagent 实例上接入 CNB（cnb.cool）仓库的操作者。
> 状态：**可用**——Issue 评论 @、新 Issue、新合并请求、Issue 与合并请求评论都能建票，
> 回话发在原处，worker 能推送分支并开 PR。准入规则（谁能派活、哪些消息能成为候选）见 §6。
> 接口结论全部来自对 `api.cnb.cool` 的实测（2026-11-28）。

## 0. 前置条件

| 项 | 要求 |
|---|---|
| Node.js | 22.19+ 或 24+（dsh-superagent 要求） |
| dsh-superagent | 本仓库（含 `src/sources/cnb.ts`） |
| DSH | 版本在 `package.json` 的 `engines.dsh` 范围内 |
| CNB | 一个仓库 + 一个访问令牌；仓库私有/公开都可以 |
| 网络 | 能直连 `api.cnb.cool`（国内网络通常直连即可） |

## 1. 创建 CNB 访问令牌

在 CNB 控制台创建「访问令牌」（个人访问令牌，**以 `pt-` 开头，只显示一次**）。

按需勾选 scope。最小可用集合：

| scope | 用途 | 必须 |
|---|---|---|
| `repo-basic-info:r` | 读仓库信息（健康检查用） | ✅ |
| `repo-issue:r` | 读 Issue 与活动流 | ✅ |
| `repo-notes:r` | 读评论 | ✅ |
| `repo-notes:rw` | 回评论（Channel） | 要回话就要 |
| `repo-pr:r` | 读 PR / CI 状态 | 二期 |
| `repo-pr:rw` | 开 PR / 评审 / 合并 | 二期 |
| `repo-code:r` / `:rw` | clone（r）/ push 分支（rw） | 要让 worker 改代码就要 |

⚠️ 注意两点：

1. **CNB 没有 webhook**（`GET /events/{repo}/-/{date}` 在私库恒 404），所以 Source 只能轮询；
2. 令牌是**人**的身份——用它发的评论会挂在这个人名下。想让它显示为机器人，需要 CNB 的
   `RobotUser`（助手用户）账号类型；入口在组织设置里，具体规则以 CNB 侧为准。

验证令牌（不需要任何 scope 的自省接口）：

```sh
TOKEN='pt-...'
curl -sS -H "Authorization: Bearer $TOKEN" https://api.cnb.cool/user/token/introspect
# → {"token_type":"personal","scopes":[...],"resource":{...}}
```

## 2. 安装 CLI 包装

Source 的 `cli` 字段需要一个程序，契约是：

```
<command> <METHOD> <path> [json body]     # 打印 JSON，失败时非 0 退出
```

用本仓库自带的安装脚本（幂等，可重复跑）：

```sh
cd /path/to/dsh-superagent
bash .sa/install-cnb-agent.sh
```

它会做四件事：建 ```/.local/bin` 与 ```/.config/cnb-agent`（700）、安装 `cnb-agent`（700）、
把令牌放到 ```/.config/cnb-agent/token`（600，若已有则保留，`--force` 覆盖）、最后做权限与连通性自检。

### 手动安装（等价）

```sh
mkdir -p ~/.local/bin ~/.config/cnb-agent && chmod 700 ~/.config/cnb-agent
install -m 700 tools/cnb-agent ~/.local/bin/cnb-agent
```

脚本内容（本仓库 `tools/cnb-agent`）：

```sh
#!/bin/sh
set -eu
TOKEN_FILE="${CNB_TOKEN_FILE:-$HOME/.config/cnb-agent/token}"
API_BASE="${CNB_API_BASE:-https://api.cnb.cool}"
[ -r "$TOKEN_FILE" ] || exit 1
TOKEN=$(cat "$TOKEN_FILE")
METHOD="${1:?用法: cnb-agent <METHOD> <path> [json body]}"
TARGET="${2:?缺少 path}"
BODY="${3:-}"
if [ -n "$BODY" ]; then
  exec curl -sS --fail-with-body -X "$METHOD" \
    -H "Authorization: Bearer $TOKEN" -H 'Accept: application/json' \
    -H 'Content-Type: application/json' -d "$BODY" "$API_BASE$TARGET"
fi
exec curl -sS --fail-with-body -X "$METHOD" \
  -H "Authorization: Bearer $TOKEN" -H 'Accept: application/json' "$API_BASE$TARGET"
```

## 3. 放置令牌

```sh
printf '%s' 'pt-你的令牌' > ~/.config/cnb-agent/token
chmod 600 ~/.config/cnb-agent/token
```

**不要**把令牌放进：环境变量（DSH 会剥离名字含 TOKEN/SECRET/KEY/PASSWORD 的变量）、
`.credentials.yaml`（那是模型凭据）、提示词、git remote URL。

自检：

```sh
cnb-agent GET /group/sub/repo | head -c 120
```

## 4. 启用插件

bundle 里默认 `disabled: true`。在**profile** 的 `cordis.patch.yml` 里打开：

```yaml
- id: dsh-superagent-cnb
  disabled: false
```

然后重启实例（例如 `./bin/dsadev restart`）。健康里应出现 `cnb` 一项，初始状态 `paused`。

## 5. 面板配置

Superagent → **Sources** → CNB 卡片：

| 字段 | 值 |
|---|---|
| 监听的仓库 | `group/sub/repo`，即 CNB 网页地址里主机之后那一段 |
| 智能体的 CNB CLI | `/Users/你的用户名/.local/bin/cnb-agent` |
| 智能体的用户名 | 令牌所属账号的 CNB 用户名（评论里写 `@用户名(显示名)`）；同时作为 `DSH_SUPERAGENT_CNB_ACCOUNT` 交给 worker，提交署名用它 |
| 接收仓库里的新 Issue | 默认关。打开后，没 @ 智能体的新 Issue 也会收到（§6） |
| 接收仓库里的新合并请求 | 默认关。打开后，别人开的合并请求及其评论也会收到（§6） |
| 接收仓库里的评论 | 默认关。打开后，Issue / 合并请求上没 @ 的评论也会收到（§6） |
| 轮询间隔 / 秒 | 默认 60（最小 30） |
| 每页数量 | 默认 100 |

保存后等一个轮询周期，健康应变为：

```
cnb: ready — reads <仓库名> every 60s
```

## 6. 配置 Policy

Eval → **On each Source** → CNB 分两块：**谁能派活**（名单）和**哪些消息能成为候选**（准入表）。

### 6.1 名单

- **能发起工作的 CNB 用户**：填能 @ 智能体派活的人的用户名（例如 `hongqing.liu`）。
  列表为空时，任何请求都不会被接单。
- **消息可以成为候选的机器人**：可选，填 `author.is_npc` 为真的机器人用户名。
  名单里的机器人发的评论最多只是「推断的候选」，永远不构成明确请求，也不能停止工单。

### 6.2 准入表

**明确请求不需要配置**：名单内的用户在 Issue 或合并请求里 @ 智能体，一律 `explicit`。

准入表决定**其余消息**的命运，每个格子三选一：

| 值 | 含义 |
|---|---|
| `explicit` | 明确请求，直接接单 |
| `inferred` | 推断的候选，交给评估；`eval.mode = observe` 时只记录，`auto` 时才会接单 |
| `ignore` | 忽略 |

行是接收范围，三列是「谁发的 × 是否 @ 智能体」：

| 行 | 单元格 | 含义 | 什么时候可配 |
|---|---|---|---|
| 新 Issue | `unlistedAddressed` | 名单外的人 @ 了智能体 | 总是 |
| 新 Issue | `listedUnaddressed` | 名单内的人没 @ | `接收仓库里的新 Issue` 打开时 |
| 新 Issue | `unlistedUnaddressed` | 名单外的人没 @ | `接收仓库里的新 Issue` 打开时 |
| 新合并请求 | 同上三格 | | `接收仓库里的新合并请求` 打开时 |
| Issue 评论 | 同上三格 | | `接收仓库里的评论` 打开时 |
| 合并请求评论 | 同上三格 | | `接收仓库里的评论` 打开时 |

表里显示 `—` 的格子表示这个来源**根本不会收到**这类消息，所以不给配置；打开对应的开关后才会出现下拉框。

默认值（面板里没动过时）：

| 单元格 | 默认 |
|---|---|
| `listedUnaddressed` | `inferred` |
| `unlistedAddressed` | `ignore` |
| `unlistedUnaddressed` | `ignore` |

⚠️ `unlistedAddressed` 默认是 `ignore`：名单外的人即使 @ 了智能体也不会被接单。要让「任何人在 Issue 里 @ 都能派活」，把它改成 `explicit`。

### 6.3 常用配置

| 想要 | 怎么做 |
|---|---|
| 只有名单内的人 @ 才能派活 | 默认即可 |
| 任何人在 Issue / 合并请求里 @ 都能派活 | `unlistedAddressed` → `explicit` |
| 新 Issue 不 @ 也先评估一下 | 打开 `接收仓库里的新 Issue`；`listedUnaddressed` 保持 `inferred` 只收名单内的人，要让名单外的也进评估就把它和 `unlistedUnaddressed` 都设成 `inferred` |
| 仓库里所有评论都过一遍评估 | 打开 `接收仓库里的评论`，按需设置 `unlistedUnaddressed` |
| 别人开的合并请求也要看 | 打开 `接收仓库里的新合并请求` |
| 机器人开的 Issue / 评论也进评估 | 打开对应开关，并把机器人加进「消息可以成为候选的机器人」 |

改动即时生效，不需要重启；已接的票在重新校验时按新表判断（例如把某人的准入从 `explicit` 降到 `ignore`，他的开放工单会失去授权）。

## 7. 验证清单

```sh
# 1) 令牌与 scope
curl -sS -H "Authorization: Bearer $(cat ~/.config/cnb-agent/token)" \
  https://api.cnb.cool/user/token/introspect

# 2) CLI 契约
cnb-agent GET /group/sub/repo | head -c 80

# 3) 读 Issue 与活动
cnb-agent GET '/group/sub/repo/-/issues?state=open&page_size=3' | head -c 120
cnb-agent GET '/group/sub/repo/-/issues/1/activities?page_size=2' | head -c 160

# 4) 实例健康（把端口换成你的）
curl -sS -H 'x-orchestrator-request: 1' http://127.0.0.1:3082/orchestrator/api/state \
  | grep -o '"cnb":{[^}]*}'
```

## 8. 排错

| 现象 | 原因与处理 |
|---|---|
| `406 仅支持返回 application/json` | 少了 `Accept: application/json`；`cnb-agent` 已默认带上 |
| `401 TOKEN_EXPIRE / token is not active` | 令牌失效、被撤销，或不是 api.cnb.cool 这套接口的令牌 |
| `404 资源不存在`（`/events/...`） | CNB 没有可用的仓库动态接口，属预期；不要据此判断鉴权失败 |
| `健康 ready 但读不到仓库` | 检查 `repository` 是否漏了 group 前缀 |
| 健康一直 `paused` | 三个字段没填全；`repository` 与 `cli` 都必须非空 |
| `cnb-agent: 读不到令牌文件` | 令牌不在默认位置；设 `CNB_TOKEN_FILE` 指向绝对路径 |
| 面板 Policy 里看不到 CNB 分区 | CNB 插件未启用，或尚未保存过 policy；保存一次即可写入 |

## 9. 安全

- 令牌文件必须 `600`，目录 `700`；`cnb-agent` 是 `700`。
- 轮换：在 CNB 控制台撤销旧令牌 → 写新值到同一文件 → **无需重启**（脚本每次调用现读）。
- 不要把 ```/.config/cnb-agent/token` 提交到任何仓库；也不要在 Issue 里贴。
- `cnb-agent` 只是"让令牌不进环境变量"的边界，**不是权限边界**：拿到这个文件的人就拿到了令牌。

## 10. 文件清单

| 路径 | 归属 | 作用 |
|---|---|---|
| `tools/cnb-agent` | 本仓库 | 包装脚本模板（安装源） |
| `.sa/install-cnb-agent.sh` | 本仓库工作区 | 一次性安装/迁移脚本 |
| `src/sources/cnb.ts` | 本仓库 | SourceKind + 插件入口 |
| `src/sources/cnb-read.ts` | 本仓库 | 轮询骨架 + `cnbRequest` |
| ```/.local/bin/cnb-agent` | 用户 home | 安装后的包装脚本（700） |
| ```/.config/cnb-agent/token` | 用户 home | 令牌（600） |

## 11. 合并与关闭：工单什么时候结束

CNB 的列表接口只返回**打开的**合并请求，所以「合并了 / 关掉了」这件事靠**上一轮还开着、这一轮不见了**来发现，
再去读这条合并请求本身（`GET /pulls/<n>`），才能区分是合并还是关闭、并且拿到发生的时间。

| 事实 | 怎么读到 | 结果 |
|---|---|---|
| 合并 | `is_merged = true`（`state` 仍是 `closed`），时间取 `closed_at` | 工单以 `merged` 结束 |
| 未合并就关闭 | `state = closed` 且 `is_merged = false` | 工单以 `closed` 结束 |
| 又打开了 | 读回来仍是 open | 什么都不发生，继续跟踪 |

**绑定规则**：智能体开的合并请求（分支 `agent/<工单名>`）会绑定到**唯一**一个分支名相同的开放工单，
绑定之后这个工单**等合并请求结束才结束**，而不是等 worker 的报告——这一点和 GitHub 一致。
所以看到工单停在「进行中」而 PR 已经开出来，是设计如此：合并或关闭 PR，工单就会收尾。

配套的 KV 记录：`cnb-open-pulls`（上一轮结束时仍打开的、由本部署开的合并请求编号）。
首轮没有这条记录，所以安装之前就已经合并的老 PR 不会被当成「刚刚结束」。

## 12. 已知限制

| 限制 | 影响 | 计划 |
|---|---|---|
| 没有 webhook | 延迟 ≥ `pollSeconds`（默认 60s） | 维持轮询；CNB 侧若开放推送再改 |
| 没有通知流 | 只能按仓库扫 Issue 与合并请求 | 用 `order_by=-last_acted_at` + 活动增量原语 |
| 只有 `open` / `closed` 两个列表 | 每轮多一次请求：关闭的 Issue 按 `updated_time_begin` 开窗读回；合并请求的结束仍按「上一轮还开着」推断 | 已处理；超大仓库可考虑按需读取 |
| 活动流只映射 `opened` 与 `commented` | 改标签、改指派、Issue 被关闭都不会有回应（Issue 关闭不结束工单，与 GitHub 一致：工单结束看它自己的合并请求） | 需要时补 `closed` / `labels` 等活动 |
| CI 没有事件，只能轮询 | 每轮多两次请求（读分支头、读其提交状态）；只有失败集合变化才投递 | 已实现；CNB 若开放流水线事件再改 |
| 个人令牌身份 | 评论挂人名下；智能体与操作者是同一个账号时，只能靠回复里的 `dsh-superagent:` 标记区分自己 | 换 `RobotUser` 账号 |
| 一轮最多读 10 页 | 极端情况下（一页 100 条、10 页都还新于水位）会剩下一些留给下一轮 | 够用；下一轮会接着读 |
| 首次读到的 Issue 只看最近 10 条活动 | 装好之前就在讨论的老 Issue，第一次读到只回最近 10 条里新于水位的那几条 | 够用；要更久的历史得手工追前面几页 |

### 一条读失败不会拖住整轮

轮询里的每个对象（一个 Issue、一个合并请求、默认分支的 CI）都单独兜错：

| 情况 | 结果 |
|---|---|
| 某个 Issue 的活动读失败 | 其他 Issue、合并请求、CI 照常投递，游标照常前进；健康信息里出现 `1 read failure(s): #12 …` |
| 同一条连续失败 5 轮 | 不再把 Source 标成 `error`，改为健康信息里的一句 `item(s) unreadable for 5 rounds`，并且一直重试 |
| 列表本身读失败（`state=open` 那一页） | 这一轮整体失败：没有列表就没法判断"谁变了"，水位不前进，下一轮重来 |
| 连续失败 | 等待时间按 `pollSeconds × 2^失败轮数` 退避，最长 1 小时；连续失败 `failuresBeforeError`（默认 3）次才报 `error` |

翻页也是这个逻辑的一部分：列表按页读，直到某一页不满、或这一页最老的一条早于水位，最多 10 页——
否则一页装不下的仓库会一直漏掉最旧的那几条。

### 关闭的 Issue 也会读

`state=open` 的列表里没有已关闭的 Issue，所以关闭之后有人再评论，只读 open 列表就永远发现不了。
现在每轮会多读一次 `state=closed`（按 `updated_time_begin` 开窗，再用 `last_acted_at` 精确过滤），
关闭 Issue 里的新评论照样成为 Trigger。

**首次读到的 Issue**（例如安装之前就存在、或刚被关闭才进入视野的）会先取最近一条活动作为基线，
避免把历史对话当成新请求；但**水位之后发生的活动照常投递**，判定规则：

| 活动 | 用哪个时间判断「新不新」 |
|---|---|
| `opened` | Issue 自己的 `created_at`（CNB 在这个活动上写的是零时间 `0001-01-01`） |
| `commented` / 其他 | 活动自己的 `submitted_at` |

### 默认分支的 CI（对应 GitHub 的「接收默认分支的 CI」）

CNB 没有 webhook，但**提交状态可以查**：

```sh
# 先找分支头
cnb git get-branch --repo <仓库> --branch main
# 再读这个提交的状态检查
cnb git get-commit-statuses --repo <仓库> --commitish <sha>
```

打开 Sources 卡片的 **接收默认分支的 CI** 后，每轮读一次分支头与它的提交状态：

| 事实 | 结果 |
|---|---|
| 第一次读（刚打开开关） | 只记基线，不报历史 |
| 失败集合变了 | 投递一个 Trigger（行 `ci`），内容如 `CI failed 1/3 on main at 3851ef4: build` |
| 失败集合没变 | 什么都不报（同一轮读多少次都一样） |
| 还在跑 | 保留上一次的失败集合，等全部检查结束再报「恢复」 |
| 分支换了 / 改配置 | 重新记基线，不报 |

准入：CI 没有发送者，所以准入表里这一行只有 `unlistedUnaddressed` 一格可配（另一个单元格是空的），
默认 `ignore`——**打开开关只是"收得到"，要它真的进评估还得把这一格设成 `inferred`**。

字段 **默认分支** 要手填（通常是 `main`）：CNB 的仓库信息接口不回报默认分支（`default_branch` 是空的），
所以插件不去猜。

### 工单自己的合并请求的 CI

本部署开的每条合并请求（分支 `agent/<工单名>`）每轮都会读一次它的提交状态——**不受上面那个开关控制**，
因为那是智能体自己的活：

| 事实 | 结果 |
|---|---|
| 第一次读到这条合并请求 | 只记基线（`cnb-pull-ci:<n>`），不报 |
| 失败集合变了 | 在**这条合并请求**里投递一个 Trigger，摘要如 `CI failed 1/2 on MR #9 at a28b048: build` |
| 同一集合再读 | 什么都不报 |
| 检查还在跑 | 摘要写 `CI running`，它就是一次变化，照报 |

这类 Trigger **不进准入表**，和 GitHub 一致（那边有测试写着 never a PR is CI）：它只顺着订阅送到
**跟着这条合并请求**的工单，作为那条工单的输入；不会另开一张候选票。回复发在这条合并请求的评论里。

## 13. prepare 命令（CNB 版）

Execution → **准备命令**。CNB 只用一个仓库，所以不需要按来源分支：

```sh
git -c credential.helper='!f() { echo username=oauth2; echo "password=$(cat "$HOME/.config/cnb-agent/token")"; }; f' \
  clone --depth 1 "https://cnb.cool/$DSH_SUPERAGENT_CNB_REPO.git" "$DSH_SUPERAGENT_DIR" &&
git -C "$DSH_SUPERAGENT_DIR" checkout -b "agent/$DSH_SUPERAGENT_NAME"
```

三个设计要点：

1. **令牌用 `-c credential.helper` 临时传入**，只在这一次调用里生效，不写进 `.git/config`；
2. `--depth 1` 让私有大库也快，票只需要一个基线；
3. 建完就切到 `agent/<票名>` 分支，后面 worker 提交、PR 归属都靠这个名字。

### 不要这样写

```sh
# ❌ 令牌明文进 .git/config，worker 能读到，也可能进 diff/日志
git clone "https://oauth2:$TOKEN@cnb.cool/group/repo.git" "$DSH_SUPERAGENT_DIR"
```

### 实测记录（2026-11-28）

在私有仓库上跑通：clone 成功（证明 credential helper 生效）、分支切到 `agent/cnbtest1`、
`.git/config` 里 **0 处** 令牌痕迹。

⚠️ 若仓库是**空的**（没有任何提交），git 会提示 `warning: You appear to have cloned an empty repository`，
`git log` 也是空的——票没有代码基线。先推一个 README 或首个提交再开始。

## 14. worker 的 push 凭据

CNB 的票在 worker 里提交并推送。推送凭据**不再依赖 macOS 钥匙串**：Source 配置里的 `tokenFile` 指向一个
只含 PAT 的文件，插件会把它写进 worker 的 gitconfig：

```ini
[credential "https://cnb.cool"]
	helper = "!f() { echo username=oauth2; printf 'password=%s\n' \"$(cat '/Users/you/.config/cnb-agent/token')\"; }; f"
```

配置方式（面板 → 来源 → CNB）：

| 字段 | 值 |
|---|---|
| repository | `supwisdom.com/pingtai/zhongtai/liuhongqing/dsh-superagent` |
| cli | `/Users/you/.local/bin/cnb-agent` |
| agentUsername | `hongqing.liu` |
| **tokenFile** | `/Users/you/.config/cnb-agent/token` |

留空则沿用原来的行为（交给操作者自己的 git 配置，比如 macOS 钥匙串）。

### 为什么需要它

之前 push 之所以能成功，是因为 Xcode 自带的系统级 gitconfig 里带了 `credential.helper = osxkeychain`，
而钥匙串里恰好存着 cnb.cool 的凭据。这在换机器、容器、CI 里都不成立；现在由插件自己回答凭据，
用的是与 CLI 相同的那份 PAT 文件（权限 0600）。

### 边界

- helper 只对 `https://cnb.cool` 生效，不影响其他主机；
- worker 的 gitconfig 仍会清空全局 helper，操作者的钥匙串不会被动用；
- 票目录里仍然禁止出现 `credential.*` / `http.*extraheader`（`verifyDirectory` 会拒绝）。

## 15. 换成官方 CLI（@cnbcool/cnb-cli）

来源对 CLI 的契约只有一条：`<cli> METHOD PATH [JSON_BODY]`，输出 JSON。官方 CLI 是
**生成式工具**（`cnb issues list-issues --repo …`），没有裸 REST 入口，所以中间放一个 60 行的
适配脚本 `tools/cnb-api`：把每个端点映射到对应工具，加 `-v` 取回完整响应，再把
`{status, header, data}` 里的 `data` 打出来。

### 安装

```sh
cd .sa/toolchain            # 只装在实例里，不动全局
echo "registry=https://registry.npmjs.org/" > .npmrc   # 内部 nexus 没有这个包
pnpm add @cnbcool/cnb-cli
```

### 配置

| 字段 | 值 |
|---|---|
| cli | `/Users/<you>/…/tools/cnb-api` |
| tokenFile | `/Users/<you>/.config/cnb-agent/token` |

`cnb-api` 的认证顺序：`CNB_TOKEN` 环境变量 → `.config/cnb-agent/token` 文件；
CLI 可执行文件按 `CNB_CLI_BIN` → 仓库内 `.sa/toolchain/node_modules/.bin/cnb` → PATH 查找。

### 覆盖的端点（13 个）

| 请求 | 官方工具 |
|---|---|
| `GET /<repo>/-/issues` | `issues list-issues` |
| `GET /<repo>/-/issues/<n>` | `issues get-issue` |
| `GET /<repo>/-/issues/<n>/activities` | `issues list-issue-activities` |
| `GET /<repo>/-/issues/<n>/activities/latest/<id>` | `issues list-issue-activities-latest` |
| `GET /<repo>/-/issues/<n>/comments` | `issues list-issue-comments` |
| `POST /<repo>/-/issues/<n>/comments` | `issues post-issue-comment` |
| `GET /<repo>/-/pulls` | `pulls list-pulls` |
| `GET /<repo>/-/pulls/<n>` | `pulls get-pull` |
| `GET /<repo>/-/pulls/<n>/comments` | `pulls list-pull-comments` |
| `POST /<repo>/-/pulls/<n>/comments` | `pulls post-pull-comment` |
| `GET /<repo>/-/branches/<name>` | `git get-branch` |
| `GET /<repo>/-/commits/<sha>/statuses` | `git get-commit-statuses` |
| `GET /<repo>/-/pulls/<n>/commit-statuses` | `pulls list-pull-commit-statuses` |

### 取舍

- **好处**：认证、分页、错误分类都由官方 CLI 负责，不用自己维护 curl 包装；
  `cnb login` / `cnb git-credential` 也能直接给 git 用。
- **代价**：多一层适配脚本；官方 CLI 升级若改了工具名，映射表要跟着改。
  未支持的端点会以 `cnb-api: unsupported request` 退出码 2 报出来，不会静默走错。

### 安装位置（重要）

官方 CLI 必须装在**独立目录**，不能装进 `.sa/toolchain`：

```sh
cd .sa/cnb-cli && pnpm add @cnbcool/cnb-cli
```

原因：`.sa/toolchain` 里 `@deepseek-ai/dsh` 用的是 caret 版本（`^0.2.1-rc.3`），任何一次
`pnpm add` 都可能把它解析到更新的 `rc.5`，而 profile 里的插件全部钉在 `rc.3`，
结果是一启动就"required plugin did not activate"。已经踩过一次，现在 toolchain 钉死为
`0.2.1-rc.3`（无 caret）。

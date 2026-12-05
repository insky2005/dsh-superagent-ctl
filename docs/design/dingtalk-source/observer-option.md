# 用 `dws event consume` 补上"群里的全部消息"（observer 方案）

> 触发材料：
> - 群聊感知 Agent：https://open.dingtalk.com/document/development/ai-digital-twin-group-chat
> - 钉钉 CLI 事件订阅（产品级介绍）：https://open.dingtalk.com/document/development/dingtalk-cli-event-subscription
> 能力依据：`dws event`（`dingtalk-event` skill）与上面两份文档，核对 2026-11-30。
> 结论：**可以，但只能作为 opt-in 的旁路观察通道**；不能替代 bot Stream，也不能单独成为 Source。

## 1. 那份文档到底在做什么

标题是"构建群聊感知 Agent"，链路是：

```text
钉钉群消息 → dws event consume → Python 聚合 → Agent 总结 → 终端输出
```

它是一篇**摘要/数字分身教程**，不是工单系统：没有授权、没有工单、没有回写、没有并发控制。但它暴露了一个关键能力：

```bash
dws event consume user_im_message_receive_group \
  --group <openConversationId> --max-events 3 --format ndjson
```

**不需要创建机器人，也不需要公网服务**，用当前登录用户的身份，就能持续收到指定群的新消息。

> 小提醒：文档里的 Python 示例 `summarize()` 缩进有误（`result = subprocess.run` 比上一行多缩进），直接抄会 `IndentationError`；命令和字段是对的，脚本要自己整理。

## 2. `dws event` 实际能给我们的（比文档多）

这两份文档合起来，能用的远不止"指定群消息"一个 EventKey：

| 能力 | EventKey / 参数 |
|---|---|
| 指定群的全部新消息 | `user_im_message_receive_group --group <cid>` |
| 全部群 / 全部单聊 | `user_im_message_receive_group_all` / `_o2o_all` |
| 只监听 @ 我的 | `user_im_message_receive_at` |
| 指定人发的消息 | `user_im_message_receive_user` |
| 已读 / 撤回 / reaction | `--events message,reaction,read,recall` |
| 群改名 / 成员进退 / 解散 | `user_im_group_updated` / `_member_added` / `_member_exited` / `_disbanded` |
| 有界运行 | `--max-events N` / `--duration 10m` |
| 生命周期 | `connected bus pid=…` / `[event] ready event_key=…`；`event status`、`event stop` |
| IM 意图快捷入口 | `dws event +listen-im --kind at-me\|all-direct\|all-group\|sender\|group` |
| 订阅管理 | `--subscribe-id` 复用、`--ttl 24h`（`0` 不过期）、`--ephemeral` 退出即取消 |
| 服务端过滤/路由 | `--query`、`--filter-json`、`--output-dir` / `--route` |
| 其它领域 | OA 审批 6 个、听记 2 个、日历 1 个 EventKey |
| 输出格式 | `ndjson`（默认）/ `json` / `raw` / `compact` |
| 轻量安装 | `install-event.sh` 可只装事件能力 |
| 身份 | 当前用户 OAuth；normal 模式不需要 AppSecret（定制版除外） |

`--flatten -f ndjson` 之后，一条消息事件至少有：

```text
type, event_id, timestamp, subscribe_id,
message_id, conversation_id,
sender, sender_open_dingtalk_id,
content, create_time, event_time,
quoted_message?, forward_messages?
```

**限制**（这几条决定了它只能当补充）：

1. 只监听"当前登录用户**可见**"的群——操作者不在的群收不到。
2. **组织绑定**：群事件和 @ 事件都绑定登录身份所属组织；群属于另一个组织时订阅失败或收不到。`--profile` 只切组织，不跨组织读群。
3. **只有实时**，没有历史；「先触发、后建连」不会补发，进程停掉期间的缺口也补不回来。
4. 进程必须一直开着；token 是个人 OAuth（30 天刷新、单设备），订阅本身还有 TTL。
5. 回复接口是 `--as user`（以你本人身份发消息）——**我们不会用**，回话仍然走 bot。

## 3. 它能补上哪两个洞

| 能力 | bot Stream | observer | 结论 |
|---|---|---|---|
| 群里 @ 机器人 | ✅ | ✅（会重复） | bot 为准 |
| 群里**没 @** 的消息 | ❌ | ✅ | **补上** |
| 单聊 | ✅ | ✅ | 不需要 observer |
| 引用 / 合并转发 | ❌ | ✅ `quoted_message` / `forward_messages` | **补上** |
| 已读 / 撤回 / reaction | ❌ | ✅ | 二期可选 |
| 群成员进退 / 改名 | ❌ | ✅ | 可做 roster sync |
| 历史消息 | ❌ | ❌ | 仍无解 |
| 发送人 ID | `senderStaffId` | `sender_open_dingtalk_id` | **两套身份** |
| 回话身份 | bot | user（不用） | 仍走 bot |
| 可用性 | 进程在线 | 用户登录 + 在线 + **同组织** | 多一个依赖 |

对应到飞书：这正好补上 `listen: all` 和 `observed: true`，以及 `parent`（引用）的一部分。

## 4. 架构：双入口，一个 Source

```text
群消息 ──bot Stream──────► Trigger(addressed: mention) ─┐
      └─dws event consume─► Trigger(observed, 无 addressed) ─┴─► Engine（按 id 去重）
                                                                  → Policy 准入
                                                                  → Ticket
回复：只走 bot 的 groupMessages/send
```

- **bot 仍然是权威入口**：@ 消息、单聊、图片、回话。
- **observer 只做加法**：配置了的群、没 @ 的消息、引用关系。
- **observer 的消息永远不能是 explicit**：它没点名 agent，最多成为 inferred 候选。
- **Thread 不变**：同一个 `conversationId` 一条 Thread；observer 只是把更多消息写进同一条 Thread。
- **不新增回复通道**：observer 收到的事件只用于触发和上下文，回复仍由 bot 发出。

## 5. 必须先解决的问题

### 5.1 去重（最要命）

同一条 @ 消息会走两条路：

- bot 回调：`msgId`，带 `isInAtList=true`；
- observer：`message_id`，没有 @ 标记。

⚠️ 两者是否是同一个 ID **未验证**。如果是，Engine 的 Trigger id 去重直接生效；如果不是，需要：

1. Trigger id 仍取 `key('dingtalk', <id>)`；
2. 在 observer 入口加一层内容指纹去重：`conversation_id + create_time + sender_open_dingtalk_id + content`；
3. 同一 Thread 上优先保留 bot 版本（explicit 不能被 observer 的 inferred 覆盖）。

另外，**bot 消息会被投递**：文档 FAQ 建议"验证订阅请用另一个账号或机器人触发"，说明自环过滤只作用于当前用户，不作用于机器人。我们自己的 bot 回复也会回到 observer，必须按 bot 的 `sender_open_dingtalk_id` 丢弃（或按已发消息 id 白名单过滤），否则 agent 会被自己的回复唤醒。

### 5.2 身份（第二套 ID）

- bot：`senderStaffId`（企业 userId，名单现在用它）。
- observer：`sender_open_dingtalk_id`（开放 ID，稳定但和 staffId 不同）。

三个选项：

| 方案 | 做法 | 代价 |
|---|---|---|
| A | `allowed` 增加可选 `openId`；命中任一即算名单内 | 面板两列；需要同步/手工填 |
| B | observer 消息一律按 `unlisted` 处理，由准入表的 `unlistedUnaddressed` 决定 | 失去按人控制，但实现最简单 |
| C | 用 `dws contact` 把 openDingTalkId 映射成 staffId | 依赖额外接口与权限；可能拿不到 |

建议：**先 B 后 A**。M2 先让 `unlistedUnaddressed` 可配（默认 ignore），把"能不能接住"跑通；M3 再补 `openId` 映射，做按人控制。

### 5.3 隐私与可用性

- observer 以**操作者本人**的身份读群消息。操作者必须在该群，且组织允许个人订阅事件。
- 只保存进入 Trigger 的消息（已经被配置的群 + 准入范围过滤），不落整群流水。
- token：30 天刷新、单设备；换机器/退出登录会让 observer 静默停摆。健康必须显式报"observer 掉线"。
- 没有历史：重启期间的消息永久丢失，和 bot 路径一样。
- 建议用一个**同组织的专用观察账号**（而不是操作者本人），把 token 轮换、离群、离职的影响隔离开；代价是该账号必须被拉进每个要观察的群。

### 5.4 订阅生命周期（产品级文档新增的硬约束）

- **组织绑定**：群事件和 @ 事件都绑定 `dws` 登录身份所属组织；群属于另一个组织时订阅失败。`--profile` 只解决多组织切换，不解决跨组织读群。
- **TTL**：`--ttl 24h`（`0` 不过期）。默认值文档没写死；observer 要么显式 `--ttl 0`，要么在到期前续订，否则会在一天后静默失聪。
- **`--ephemeral`**：退出即取消订阅，避免残留；异常退出（SIGKILL）仍可能留下订阅，用 `event status --event <key>` 查、`event stop <subscribe_id>` 清，**不要用 `--all`**（会删掉同身份下别的订阅）。
- **`--subscribe-id`**：重连时复用同一订阅，减少重复订阅与抖动。
- **就绪信号**：`connected bus pid=…` 或 `[event] ready event_key=… bus_pid=… subscribe_id=…`；健康只认这两种，不用 sleep 猜。
- **重试语义**：`retryable=true` 最多再 2 次并遵守 `retry_after_seconds`；`retryable=false` 立即停；`in_flight` / `cooldown` / `terminal_hold` 时不要并行拉起。

## 6. 配置 / 模块 / 健康

配置（在现有 `DingtalkConfigSchema` 上追加）：

```ts
observe: z.boolean().default(false),                    // 旁路观察总开关
observeGroups: z.array(z.object({
  conversationId: z.string().regex(/^cid[A-Za-z0-9+/=_-]+$/),
  name: z.string().trim().max(60).optional(),
}).strict()).default([]),
observerCli: z.string().trim().default('dws'),          // 或绝对路径
observerProfile: z.string().trim().default(''),         // 多组织时指定 dws profile
```

模块与健康：

| 文件 | 职责 | 估算 |
|---|---|---|
| `src/sources/dingtalk-observer.ts` | 每个群一个 `dws event consume` 子进程（或一个 `_all` + 本地过滤）、解析 ready/NDJSON、归一化、指纹去重、退出退避、SIGTERM | ~200 |
| 健康 | 新增 `observer` 条目：`ready` / `observerOff` / `observerDown` / `retryBudget` | — |

生命周期细节（照 skill 的契约）：

- 等 `connected bus pid=…` / `[event] ready event_key=…` 再置 ready，不用 sleep 猜。
- 启动参数固定 `--flatten -f ndjson --ttl 0`（或按天续订）；停止用 SIGTERM，**不要 kill -9**；有界验证用 `--max-events` / `--duration`。
- 退出尽量用 `--ephemeral`；若是 SIGTERM 退出，再 `event status --event <key>` 确认没有残留订阅。
- 重连优先复用 `--subscribe-id`；订阅有 0/2/1 的重试预算和本地保护，不要换 `subscribe_id` 绕过。
- 多组织用 `--profile`，不要把 ID 跨组织搬；组织不一致时直接报错，不要重试。

## 7. 什么时候值得开

**值得**：值班群、客户群、项目群——"没 @ 但需要接住"的结论/任务；需要引用上下文；需要成员进退做名单同步。

**不值得**：群很多但操作者不在；组织禁止个人监听；只需要 @；没有 bot（因为回复仍要 bot）。

**不建议**：用 `_all` 图省事。它会把操作者可见的所有群都送进来，隐私面最大；按群订阅更可控，进程数用配置上限约束。

另一个值得单独评估的入口：`user_oa_approval_instance_started` / `_finished`。审批单天然是结构化请求（谁、什么、事由/金额），比群消息更适合直接开工单；它和群观察可以共用同一条 `dws event` 底座，但字段映射、授权和去重都要另做。

## 8. 备选与取舍

| 方案 | 效果 | 代价 |
|---|---|---|
| 只做 bot | 简单、纯应用身份 | 只能 @，没有上下文 |
| bot + observer（推荐） | 补全未 @ 消息与引用 | 多一个进程、个人身份、去重与隐私 |
| 让 bot 进所有群 | 仍然只有 @ | 无 |
| 用 AI 表格/待办当需求池 | 绕过授权模型 | 不推荐 |

## 9. 结论

**可以作为补充，而且正好补在飞书对齐最痛的地方：`observed: true` 和引用上下文。** 但它不是一个"再开一个监听"那么简单：

1. 它是**个人身份**的旁路，必须 opt-in、按群白名单、明确隐私提示；
2. 它**不能授权**，observer 消息只能是 inferred；
3. 它带来**第二套发送人 ID** 和**双份投递**，去重和名单要先设计好；
4. 它仍然**没有历史**，停机即丢。

建议排期：M2 做 `observe`（默认关）+ `unlistedUnaddressed` 可配；M3 再做 `openId` 名单映射和 member 事件同步。

## 10. 待确认

1. bot 的 `msgId` 与事件的 `message_id` 是否同一个值（决定去重成本）。
2. ~~observer 是否投递 bot 消息~~ 已确认会（FAQ 建议用机器人触发验证）；还缺"怎么拿到我们 bot 的 `sender_open_dingtalk_id` 用于过滤"。
3. `sender_open_dingtalk_id` 能否稳定映射到 `senderStaffId`（`dws contact` / 通讯录接口）。
4. 组织是否允许个人事件订阅；操作者换人/换机后如何交接。
5. 每群一个进程 vs 一个 `_all` 进程，订阅数量与配额上限。
6. `--ttl` 的默认值是多少；`event status` 能否提前发现订阅即将过期。
7. EventKey 的口径：文档说 22 个，正文列了 25+，skill 说 33 个——以 `dws event list` 为准。

## 11. 依据

- 群聊感知 Agent 文档：https://open.dingtalk.com/document/development/ai-digital-twin-group-chat（Markdown：同 URL + `.md`）
- `dws event` 能力：本地 skill `dingtalk-event` 的 `references/event-im-keys.md`、`references/event-im-output.md`
- 钉钉接收消息协议：https://help.dingtalk.io/zh/open/development/receive-message
- 钉钉 CLI 事件订阅（产品级介绍）：https://open.dingtalk.com/document/development/dingtalk-cli-event-subscription（Markdown：同 URL + `.md`）

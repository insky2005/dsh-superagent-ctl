# 钉钉 Source 方案（dsh-superagent）

> 状态：方案稿，待评审。核对日期 2026-11-30。
> 依据：钉钉开放平台《接收消息》《消息发送与接收类型》《服务端 Stream 模式》《机器人发送群聊消息》《批量发送人与机器人会话中机器人消息》，以及官方 Node SDK 与社区实现里的协议细节。
> 标记：✅ 文档明确 · ⚠️ 未实测/官方未写明 · ❌ 不可用
> 修订（2026-11-30）：核对钉钉已有的 DSH 连接器 `@dingtalk-real-ai/dsh-dingtalk` 后，修正了 ACK/重投、传输实现、`robotCode` 与 `sessionWebhook` 的细节；逐项对照见 [DINGTALK-CONNECTOR-analysis.md](DINGTALK-CONNECTOR-analysis.md)。

## 0. 结论

**能对齐，但不是"照抄飞书"。** 域模型、准入表、Channel、环境变量、插件形态可以一一对应；有三处必须改模型：

| # | 差异 | 影响 | 处理 |
|---|---|---|---|
| 1 | 钉钉**没有**机器人可读的历史消息接口 | 飞书的 `history` 补收、`/around`、轮询订阅话题全部没有对应物 | 上下文改读**本地 Trigger 存储**（权威记录），不做补收 |
| 2 | 群聊**只推送 @ 机器人**的消息 | 群没有"全部消息"这个档位，`observe` 只能在单聊成立 | 默认群"仅 @"；要补全就开 **observer**（`dws event consume`，见 §4.6），默认关 |
| 3 | 发送接口**没有幂等键** | Outbox 重试在极端情况下可能重复发一条 | 只在明确失败时重试；超时记 `dropped`，不自动重发 |

传输层选 **Stream 模式**（客户端出站 WebSocket，不需要公网），与飞书 `lark-cli event consume` 同构；用 MIT 的 `dingtalk-stream` SDK 做连接与 ACK，Source 内自管心跳/重连（钉钉官方的 DSH 连接器已把这条路跑通）。**`dws` v1.0.4 只有出站和管理能力（发消息、群成员、机器人搜索），没有 Stream、也没有收消息**，运行时不能依赖它；它只适合配置期探路（找群、看成员）。

## 1. 飞书能力 → 钉钉对照

| 能力 | 飞书（现状） | 钉钉 | 结论 |
|---|---|---|---|
| 事件入口 | `lark-cli event consume` 长连接，stdout NDJSON | Stream 模式 WebSocket，SDK `dingtalk-stream`，topic `/v1.0/im/bot/messages/get` | ✅ 同构；用 SDK，不手写协议 |
| 身份 | 只允许 bot 的 `lark-cli`（strict mode bot） | 企业内部应用 AppKey/AppSecret（应用身份） | ✅ 天然只有应用身份 |
| 读历史 | `im/v1/messages` 按 chat/thread 分页 | ❌ 开放接口只有"已读状态"，没有消息内容 | 改为本地读，见 §4 |
| 话题 | `root_id / parent_id / thread_id` | ❌ 群聊无话题；observer 可给 `quoted_message` | Thread = 会话；引用关系靠 observer 补 |
| @ 识别 | `mentions[]` + `key` 替换 | `isInAtList` + `atUsers`；正文里的 @ 已被去掉 | ✅ |
| 群消息范围 | `mentions` / `all` 可配（需权限） | bot 只推 @；`dws event consume` 可旁路收全部 | bot 为准，observer 可选补全 |
| 私聊 | `chat_type=p2p` | `conversationType="1"` | ✅ |
| 回话 | `+messages-reply` + 幂等键 + 回复进话题 | `sessionWebhook`（临时，约 90 分钟 ⚠️）或 `groupMessages/send` / `oToMessages/batchSend` | ⚠️ 无幂等、不能"回复某条" |
| 图片 | `img_` key + `resources-download` | `downloadCode` + `/v1.0/robot/messageFiles/download` | ✅ 但正文不带 key |
| 机器人识别 | `sender_type=bot` | ❌ 回调没有 bot 标记 | 见 §2，`human` 恒 true |
| 群名/成员 | chat-list / chat-members-list | 回调带 `conversationTitle`；成员列表端点 ⚠️（`dws chat group members list` 可用） | 标签取自事件；同步二期 |
| 消息链接 | `message_app_link` | ❌ 没有消息级 URL | `link()` 只给标签，不给 url |
| 健康条目 | `feishu` + `history` | 只有 `dingtalk`（无补收循环） | 少一个 |

## 2. 域模型映射

| 概念 | 钉钉 |
|---|---|
| Source 实例 | 一个企业内部应用 + 一组会话（群 + 是否收单聊） |
| Trigger | 一条机器人回调 |
| Trigger id | `key('dingtalk', msgId)`（`msgId` 稳定，天然去重） |
| Thread | 群：`dingtalk:group:<conversationId>`；单聊：`dingtalk:direct:<conversationId>` |
| Actor | `senderStaffId`（企业内 userId）；没有时退回 `senderId`（加密 ID） |
| `human` | 恒 `true`：回调没有机器人标记；自己的消息按 `senderId === chatbotUserId` 丢弃 |
| `addressed` | 群 `mention`（能收到就说明 @ 了）；单聊 `direct` |
| Channel address | `{ conversationId, messageId, direct?, userId? }`（`userId` 是单聊回话的收件人） |
| 接收范围 | 每个配置的群一行、`other`、`direct` |
| 执行变量 | `DSH_SUPERAGENT_DINGTALK_BOT`、`DSH_SUPERAGENT_DINGTALK_CONVERSATION` |
| 健康 | `dingtalk` |

**文本归一化**：`text.content` 去掉 @ 机器人后可能带前导空白和 `U+2005`，统一 `trim()` + 四分之一空格换普通空格；`richText` 按片段顺序拼文本；`picture` 没有文本，用图片占位（§7）。

**Thread 的关键后果**：群里所有话题共享一条 Thread，多个需求会挤在同一个 Thread 上竞争订阅/工单；飞书靠话题天然隔离。这一点要在 UI 文案和 `005-panel` 里说清楚，不要把钉钉群当成"多个话题"。

## 3. 事件获取：Stream 模式

```
1. POST https://api.dingtalk.com/v1.0/gateway/connections/open
   { clientId, clientSecret, subscriptions: [{ type: "CALLBACK", topic: "/v1.0/im/bot/messages/get" }], ua }
   → { endpoint, ticket }           # ticket 90 秒、只能建一条连接，重连必须重新注册
2. 连接 {endpoint}?ticket=<urlencoded>
3. 服务端帧：{ specVersion, type: SYSTEM|EVENT|CALLBACK, headers: { messageId, topic, time }, data: "<JSON 字符串>" }
4. 客户端 ACK：{ code: 200, message: "OK", headers: { messageId, contentType: "application/json" }, data: "{\"response\":null}" }
```

- **处理完再 ACK，并去重**。网关对未 ACK 的消息约 2–3 分钟重投一次，重投还可能换 delivery id；ACK 之后崩溃才会真正丢。所以按“处理完再 ACK + `msgId`/内容指纹去重”实现（钉钉官方的 DSH 连接器就是这么做的，去重状态落盘、TTL 30 分钟）。
- `SYSTEM/ping`：原样回显 `data`（含 `opaque`）；`SYSTEM/disconnect`：立即关 socket 走重连。
- 保活：空闲连接可能 5 分钟没有任何帧，不能靠"多久没帧"判死；客户端每 10 秒发协议层 ping，20 秒没有 pong 就当半开连接，摘下重连（连接器的取法）。
- 重连退避：`1s × 2^(n-1)` 加随机抖动，上限 60 秒，不设次数上限；握手成功后清零；重连后有 15 秒宽限再做存活判断。
- **用 SDK**：`dingtalk-stream`（MIT，依赖 `ws/axios/debug`）负责 `connections/open`、ticket、帧和 ACK；把它的 keepAlive/autoReconnect 换成自管心跳，避免 SDK 与我们的重连策略打架。
- 为什么不用 HTTP 回调：要公网 HTTPS、验签、加解密，和飞书的"零公网"目标相反。为什么不用轮询：钉钉没有可轮询的消息接口。

⚠️ **一个应用最多 50 条连接，多连接时服务端随机挑一条投递**。所以一个应用只给一个实例用；开发和生产要建两个应用，否则消息会随机分叉。

## 4. 读取与上下文（核心差异）

飞书的 `threadContext` 走远端：读话题、读 root/parent、按时间读聊天前后。钉钉没有这些接口，必须换来源。

**方案 A（推荐）：读本地 Trigger 存储。**
- `src/app/store-read.ts` 已有 `threadTriggers(thread, limit, before)`、`threadPage`、`neighbours`；Trigger 表就是权威记录，包含被过滤的消息，和面板看到的一致。
- 小改核心（约 30 行 + 测试）：
  - `SourceContext.triggers` 增加 `thread(key, limit, before)`；
  - `ThreadContext` 增加可选 `local?(trigger, part, cursor, config, history): Promise<ContextPart>`；
  - `SourceRegistry` 构造时接收 store 提供的 `history`，`TriggerContext.read` 优先用 `local`。
- 钉钉实现：`message` = 本条；`root` = 会话第一条；`thread` = 以本条为锚向前翻页；`parent` 恒 `no_parent`（钉钉不暴露"引用了哪条"）。
- 优点：不重复存数据，和 Trigger 去重/过滤完全一致；缺点：动了核心接口，`tests/registry.spec.ts` 要补。

**方案 B（零核心改动）：CLI 滚动日志。**
- `event consume` 把每条消息追加到 `<stateDir>/dingtalk/<hash(cid)>.jsonl`（滚动上限），CLI 再加 `thread` 子命令按锚点读回。
- 优点：Source 只和 CLI 打交道，跟飞书"所有读取走 CLI"的形态完全一致；缺点：数据存两份，Trigger 文本若被截断会和日志不一致。

**方案 C：不做上下文。** 评估只能看触发消息本身，"改上面那个"就没法判断。不推荐。

**建议**：M1 直接做 A。改动小，而且越晚做，评估质量的问题越难补。

**补收**：飞书有 `history` 循环，钉钉没有。停机期间的消息永久丢失，只能在健康里说明"从当前时刻开始接收"。首次启动也不需要基线游标——Stream 只推新的。

### 4.6 旁路观察（observer）：用 `dws event consume` 补全群消息

bot 的 Stream 只听得到 @ 机器人的消息。`dws event consume`（当前登录用户身份）可以监听指定群的全部新消息，作为**可选旁路**：

- 命令：`dws event consume user_im_message_receive_group --group <cid> --flatten -f ndjson`；要全部群用 `_group_all`，但隐私面更大，不建议。
- 产出：`message_id / conversation_id / sender / sender_open_dingtalk_id / content / create_time / quoted_message? / forward_messages?`。
- 只做加法：observer 的 Trigger **永远没有 `addressed`**，最多 inferred；回复仍走 bot。
- 代价：个人 OAuth、操作者必须在群且**与群同组织**、只有实时没有历史、与 bot 路径**双份投递**需要去重、发送人是第二套 ID（`sender_open_dingtalk_id`）。
- 生命周期：`--ttl 0`（或到期前续订）、`--ephemeral`、`--subscribe-id` 复用；就绪看 `connected bus pid=…` / `[event] ready`。
- 准入门槛：`observe` 打开后，群的 `listedUnaddressed` / `unlistedUnaddressed` 才可配；默认 `unlistedUnaddressed: ignore`，避免"没 @ 的闲聊"直接开工单。

完整分析、身份映射与排期见 [DINGTALK-OBSERVER-option.md](DINGTALK-OBSERVER-option.md)。

## 5. 授权

```ts
policy.sources.dingtalk = {
  allowed: [{ id: "manager1234", name: "张三" }],   // senderStaffId；旁路消息用 sender_open_dingtalk_id，见 §4.6
  syncChat: "cidXXXX==",                            // 可选：从群成员同步（端点待确认）
}
```

- **没有 `bots` 名单**：bot 回调没有机器人标记；开了 observer 后，其他机器人（甚至我们自己的 bot）的消息可能出现在旁路里，一律按"未点名"处理，绝不 explicit。
- **`explicit`**：名单内的人 @ 机器人或私聊机器人，总是明确请求。
- **准入行**：

| 行 | 标签 | 说明 | listedUnaddressed | unlistedAddressed | unlistedUnaddressed |
|---|---|---|---|---|---|
| `<conversationId>` | 群名 | 仅 @ | false | true | false |
| `other` | 其他群 | 仅 @ / 不接收 | false | `otherChats==='mentions'` | false |
| `direct` | 私聊 | 接收 / 不接收 | false | `directMessages` | false |

- 复用现有的 `chat_not_allowed` / `direct_messages_not_allowed` 过滤原因，不新增 reason。
- 开了 `observe` 后，群里未 @ 的消息也会进来，群行的 `listedUnaddressed` 才可配；默认 `unlistedUnaddressed: ignore`。

**硬前提 ⚠️**：`senderStaffId` 只在机器人**发布线上版本后**才返回。没发布时只有加密的 `senderId`，既不可读也不适合做名单。所以名单功能要求应用已发布。

## 6. Channel

地址：`{ conversationId, messageId, direct?, userId? }`。

**发送顺序**（对齐飞书的"回复原消息"体验，但钉钉只能发新消息）：

1. **sessionWebhook**（收到回调时缓存，按 `conversationId` 存 KV，带 `sessionWebhookExpiredTime`）：URL 本身即凭证，不占 OpenAPI 配额，群聊也能用；请求带上 `x-acs-dingtalk-access-token` 更稳（连接器如此），过期前 30 秒内不再使用。
2. 回退 **群聊** `POST /v1.0/robot/groupMessages/send` `{ robotCode, openConversationId, msgKey: "sampleMarkdown", msgParam }`。
3. 回退 **单聊** `POST /v1.0/robot/oToMessages/batchSend` `{ robotCode, userIds: [userId], msgKey, msgParam }`。

企业内部应用的 `robotCode` 就是 AppKey（连接器直接 `robotCode: clientId`），不必从回调里回读。

- `msgParam` 是 **JSON 字符串**；上限 15000 字节，正文按 UTF-8 截到 12000 字节。
- **幂等**：两个发送接口都没有客户端幂等键。连接器的取舍是“结果未知就不重试”，superagent 的 Outbox 默认会重试，必须先定策略：
  - 明确失败（4xx/5xx 有响应）→ 抛出，交给 Outbox 退避；
  - 超时/连接中断（不知道发没发出去）→ 记 `dropped` 并在健康与面板可见，不自动重试，宁可少一条也不要重复；
  - 账本仍保留（`KV.dingtalk.sent(message.id)` → `processQueryKey`），用于人工重放与排查。
- **gone 判定**：`invalid.openConversationId`、`staffId.notExisted`、机器人已被移出群、会话不存在 → `gone`；429/`send.too.fast`/流控 → 抛出由 Outbox 退避；401/403 → 抛出，连续失败进健康。
- **link**：钉钉没有消息级 URL，返回 `{ url: "", label: "钉钉群 <名>" , triggerId }`；面板退化为只显示来源，点不开原消息。
- **不能"回复某条"**：DingTalk 机器人消息是平的。要做引用感，只能在正文里带上"回复 <昵称>："，不建议伪造。

## 7. 图片与附件

- 入站：`picture`、`richText` 里的 `{ type: "picture", downloadCode }`。
- 下载：`POST /v1.0/robot/messageFiles/download` `{ downloadCode, robotCode }` → 临时 `downloadUrl`。
- 与飞书的 `img_` 对齐：把 `downloadCode` 存进 `Trigger.meta.images`，并在本地上下文读取时把 `[图片 <code>]` 放进消息文本，`threadContext.images(text)` 据此提取；`image()` 先校验 code 属于该消息，再下载、校验大小/类型、`attachments.saveImage`。
- **保序**：`richText` 要按 `contentParts` 的原始顺序拼文本与图片，不能先拼文本再单独挂图；否则“图里的报错 + 下面一句说明”会错位。
- **能力门**：图片模式只决定“收不收”，能不能理解还取决于模型/网关的 `inputModalities`；连接器的 `auto` 就是读这个字段，我们照做，不要用 `always` 硬闯。
- 群聊里收不到语音/视频/文件（官方限制），单聊可以；M2 先只做图片。

## 8. 执行环境

```ts
environment: {
  variables: [
    { key: 'DSH_SUPERAGENT_DINGTALK_BOT', description: { zh: '钉钉机器人；CLI 以它行事', en: 'The DingTalk robot; the CLI acts as it' } },
    { key: 'DSH_SUPERAGENT_DINGTALK_CONVERSATION', description: { zh: '接下工单的钉钉会话；工单不是从钉钉来的时为空', en: 'The DingTalk conversation that started the ticket; empty when the ticket did not start on DingTalk' } },
  ],
  values: ({ deployment, trigger }) => ({
    DSH_SUPERAGENT_DINGTALK_BOT: deployment.dingtalk?.name || deployment.dingtalk?.robotCode || '',
    DSH_SUPERAGENT_DINGTALK_CONVERSATION: trigger?.source === 'dingtalk' ? String(trigger.meta.conversationId ?? '') : '',
  }),
}
```

不把 AppSecret、token 放进环境变量（和飞书/CNB 一致）。

## 9. 代码结构

| 文件 | 导出 | 职责 | 估算 |
|---|---|---|---|
| `src/sources/dingtalk.ts` | `dingtalkKind`, `SOURCE`, `apply` | schema/fields/scope/channel/policy/environment + 插件入口 | ~200 |
| `src/sources/dingtalk-trigger.ts` | `dingtalkTrigger`, `dingtalkThreadId` | 回调 → Trigger、文本归一化、地址 | ~120 |
| `src/sources/dingtalk-read.ts` | `dingtalkThreadContext` | 本地上下文（§4 方案 A）、图片引用 | ~180 |
| `src/sources/dingtalk-channel.ts` | `sendDingtalk`, `dingtalkLink` | sessionWebhook → OpenAPI 回退、幂等账本、gone 判定 | ~150 |
| `src/sources/dingtalk-loops.ts` | `runDingtalk` | 插件循环：等 setup、跟随开关、健康上报、失败退避 | ~120 |
| `src/sources/dingtalk-image.ts` | `readDingtalkImage` | downloadCode → 附件 | ~60 |
| `src/sources/dingtalk-observer.ts` | `runObserver` | `dws event consume` 子进程、ready/NDJSON、引用关系、指纹去重、退出退避 | ~200 |
| `src/sources/dingtalk-stream.ts` | `startDingtalkStream` | `dingtalk-stream` SDK 封装：注册、心跳、重连、ACK、去重 | ~150 |
| `tools/dingtalk-cli`（可选） | — | 需要进程隔离时的薄 CLI：NDJSON 输出，形态对齐 `lark-cli` | ~200 |
| `tests/dingtalk.spec.ts` | — | 归一化、准入、回退、幂等、插件 | ~250 |
| `skills/dsh-superagent-dingtalk/SKILL.md` | — | 读本地上下文的说明（M2） | ~15 |

**登记点**（照 008-cookbook 第 10 步，一个都不能漏）：

1. `tsdown.config.ts` entry：`'dingtalk-watch': 'src/sources/dingtalk.ts'`。
2. `package.json` exports：`"./dingtalk-watch": "./lib/dingtalk-watch.js"`。
3. `cordis.patch.yml` insert：`id: dsh-superagent-dingtalk`、`name: dsh-superagent/dingtalk-watch`、`disabled: true`。
4. `src/deployment.ts`：`DingtalkAppSchema`、`SETUP_FIELDS.dingtalk`、`Deployment.dingtalk`、`resolveDingtalkBot`（读凭据文件、换一次 accessToken 验证；AppKey 即 robotCode，机器人名可留空用 AppKey 显示）。
5. `src/setup.ts` + `src/client/locales.ts`：新增 setup 错误码与文案；`source.dingtalk`、`health.dingtalk`、`deploymentDingtalk` 等键。
6. `docs/006-deployment.md`：创建企业内部应用、开机器人、选 Stream 模式、发布、写凭据文件（600）；故障排查三行。
7. `docs/007-architecture.md`：模块表、测试表、Source 入口说明。
8. `docs/001-domain.md` / `002-authorization.md`：新增 Source 的域与准入示例。
9. `src/app/skill-files.ts` + `src/app/prompts.ts`（M2 加 skill 时）。
10. `tests/docs.spec.ts` 会自动要求上面两张表完整。

## 10. 配置草案

```ts
const DingtalkConfigSchema = z.object({
  credentials: z.string().trim().default(''),              // 600 文件：{ clientId, clientSecret }（等同 AppKey/AppSecret）
  chats: z.array(z.object({
    conversationId: z.string().regex(/^cid[A-Za-z0-9+/=_-]+$/),
    name: z.string().trim().max(60).optional(),             // 留空则用回调里的 conversationTitle
  }).strict()).default([]),
  otherChats: z.enum(['none', 'mentions']).default('none'),
  directMessages: z.boolean().default(true),
  observe: z.boolean().default(false),                    // 旁路观察总开关
  observeGroups: z.array(z.object({
    conversationId: z.string().regex(/^cid[A-Za-z0-9+/=_-]+$/),
    name: z.string().trim().max(60).optional(),
  }).strict()).default([]),
  observerCli: z.string().trim().default('dws'),          // 或绝对路径
  observerProfile: z.string().trim().default(''),         // 多组织时指定 dws profile
  readPageSize: z.number().int().min(1).max(50).default(20), // 本地上下文每页
  linkTimeoutMs: z.number().int().min(1).max(90000).default(5000),
}).strict()
```

面板字段：`credentials`（text，凭据文件路径）、`chats`（rows：conversationId + name）、`otherChats`（select）、`directMessages`（switch）、`observe`（switch）、`observeGroups`（rows）、`observerCli`/`observerProfile`（advanced）、`readPageSize`/`linkTimeoutMs`（advanced）。若选可选的 CLI 路线，凭据字段改为 `cli`（命令路径），其余不变。

## 11. 接入层契约（SDK 优先，CLI 可选）

推荐在 Source 进程内直接用 `dingtalk-stream`：少一个进程、少一层 NDJSON 协议。若坚持“所有外部 I/O 都走 CLI”的进程隔离，再把同样的逻辑包成下面的 CLI。

```
dingtalk-cli auth status --json
  → { ok, appKey, robotCode, robotName, chatbotUserId }

dingtalk-cli event consume
  stdout: 每条回调一行 NDJSON（原始 data，与官方接收消息同构）
  stderr: "[event] ready"（健康据此置 ready）及诊断

dingtalk-cli send --conversation <cid> [--user <staffId>] --title <t> --markdown <text>
  → { ok, processQueryKey }   /  非 0 退出 + { error: { code, message } }

dingtalk-cli download --code <downloadCode> --robot <robotCode> --output <dir>/image
  → { saved_path }

dingtalk-cli members --conversation <cid> --json
  → { users: [{ id, name }] }
```

凭证放一个 600 文件（`~/.config/dingtalk-cli/config.json` 或 `$DSH_HOME/.credentials.yaml` 同款结构），Source 配置里只写路径；Secret 不进环境变量、不进模型上下文。

## 12. 坑与边界

| 项 | 事实 | 处理 |
|---|---|---|
| 无历史接口 | 官方 API 目录里消息只有"已读状态" | 上下文本地读；不做补收 |
| 群只推 @ | 官方原文 | 默认"仅 @"；要全部消息就开 observer（个人身份、默认关） |
| 双份投递 | @ 消息同时来自 bot 与 observer | id + 内容指纹去重；同 Thread 优先保留 bot 版本 |
| 旁路身份 | observer 用个人 OAuth，操作者必须在群 | 默认关；按群白名单；健康单独报 observer |
| 组织绑定 | 群事件绑定 dws 登录身份的组织，跨组织订阅失败 | 观察账号必须与群同组织；`--profile` 只切组织 |
| 订阅 TTL | 默认值未写明；过期后静默失聪 | 显式 `--ttl 0` 或到期前续订；`event status` 巡检 |
| 无幂等键 | 两个发送接口都没有 | 明确失败才重试；超时记 dropped，不自动重发（见 §6） |
| 重投 | 未 ACK 约 2–3 分钟重投，可能换 delivery id | `msgId` + 内容指纹去重，ACK 放处理之后 |
| 无消息链接 | 没有消息级 URL | `link()` 退化 |
| 无引用关系 | 回调不带 parent | `parent` 恒 `no_parent` |
| 机器人标记缺失 | 回调无 `sender_type` | `human` 恒 true |
| `senderStaffId` 需发布 | 官方说明 | 名单功能的前提 |
| 多连接随机投递 | 每应用 50 条连接 | 一应用一实例 |
| 免费版配额 | Webhook+Stream 推送合计 5000 次/月 ⚠️ | M0 实测；超限只报 20001 空内容 |
| 消息大小 | `msgParam` 15000 字节 | 截 12000 |
| `conversationId` 与 `openConversationId` | 群聊时相同 ⚠️ | M0 用真回调确认 |

## 13. 里程碑

**M0 · 可行性 spike（0.5–1 天）**
建企业内部应用 → 加机器人 → 选 Stream 模式 → 发布；用 `dingtalk-stream` 收到一条群 @ 消息；用 `groupMessages/send` 回一条。验收：真群真回，且**断开网络 2 分钟再恢复，重投的消息不产生第二个工单**。要顺手确认：配额、`senderStaffId`、`conversationId == openConversationId`、sessionWebhook 有效期。

**M1 · 最小闭环（2–3 天）**
kind/trigger/channel/scope/policy + Stream 循环 + 本地上下文（§4 方案 A）+ 测试。验收：允许名单的人在群里 @ 机器人提需求 → 出工单 → worker 干活 → 群里回结果；私聊同样。

**M2 · 上下文与附件（2–3 天）**
图片（downloadCode → 附件）、`find`、标签（conversationTitle）、setup 探针与部署文档、skill、`orchestrator_read` 资源对齐。

**M3 · 收敛与硬化（1–2 天）**
重连/退避/半开检测、幂等账本、健康、member sync、**observer 旁路（默认关，含引用关系与双份去重）**、文档两张表、完整准入测试。

合计 **5–8 个工作日**（不含评审）。

## 14. 测试策略

- 归一化：群/单聊、@ 判定、`U+2005`、richText、机器人自己的消息 → 无 Trigger、`msgId` 去重。
- 准入：群未列、`otherChats`、私聊开关、名单内外 × 是否 @，与准入表逐格对齐。
- 发送：sessionWebhook 成功；过期/非 0 → 回退 OpenAPI；群/单聊两种 body；428/429 抛出；gone 的几类错误码。
- 幂等/超时：明确失败才重试；超时记 `dropped`；账本命中时人工重放不再发第二次。
- Stream：帧解析（SYSTEM ping/disconnect、CALLBACK、EVENT）、ACK 格式、断线重连、失败进健康。
- 上下文：`message/root/thread/parent` 四种，翻页到头的 `next`。
- 插件：`apply` 注册/注销、setupPending、循环异常的兜底。

## 15. 风险与备选

| 风险 | 影响 | 应对 |
|---|---|---|
| 无补收 | 停机期消息丢失 | 文档写明；健康显示"从启动时刻起" |
| 无幂等 | 极端情况重复一条 | 账本 + 文案说明 |
| 群=单 Thread | 多需求互相干扰 | UI 提示；后续可考虑"话题前缀"约定 |
| 配额 5000/月 | 超限静默失败 | M0 实测；健康里报 20001 |
| 应用多连接 | 消息随机分叉 | 一应用一实例 |

**备选（不做 Source）**
1. 钉钉只当通知渠道：用机器人 Webhook 把工单结果推给群，0 行新代码。
2. 用 `dws` 手工轮询 AI 表格/待办当需求池：绕开授权模型，不推荐。

## 16. 待确认

1. 应用是否已发布（决定 `senderStaffId` 和名单能不能用）。
2. 团队是否能接受"群里只能收到 @ 机器人的消息"——这是最容易被误解的一条。
3. 无历史补收、无消息链接、无"回复某条"，是否可接受。
4. 免费版 5000 次/月推送配额是否存在、企业版额度多少。
5. 群成员列表端点（用于 `syncChat`）是否开放给企业内部应用。
6. 接入层用 in-process SDK，还是坚持包一层 `dingtalk-cli`（进程隔离）。
7. 这个连接器和 Source 是否共用一个钉钉应用——**不建议**：一个应用 50 条连接、消息随机投递，两边会抢消息；各建一个应用。
8. observer 的 `message_id` 与 bot 的 `msgId` 是否同一个值（决定去重成本）；bot 消息已确认会被投递，还缺我们 bot 的 `sender_open_dingtalk_id` 来源。
9. `sender_open_dingtalk_id` 能否稳定映射到 `senderStaffId`（决定按人名单能不能用于旁路）。
10. 组织是否允许个人事件订阅；操作者换人/换机后的交接方式。

## 17. 进度（2026-11-30）

**已实现**（`.submodule/dsh-superagent-prototype`）：

- bot Stream：连接注册、ACK、心跳、重连退避、`msgId`/内容指纹去重；
- `dws event consume` 观察：按群/全部群、`--ttl 0 --ephemeral`、ready 检测、退出退避、双入口去重；
- Channel：sessionWebhook 优先、群/单聊 OpenAPI 回退、`gone` 判定；
- Scope/Policy/准入行/环境变量/健康条目；
- 本地 Thread 上下文（`ThreadContext.local` + `SourceRegistry` 的 stored history）；
- 构建入口、package export、`cordis.patch.yml`、客户端 locale、docs/006、docs/007、20 个测试。

**已实现（配置）**：扫码创建应用（device-code 注册 → 终端二维码 → 写 600 凭据文件），对位钉钉 DSH 连接器的 `npx … setup` 流程。

**未实现（M2/M3）**：图片下载、群成员同步、setup 探针/facts、`sender_open_dingtalk_id` 名单映射、真实钉钉环境的联调。

**验证**：`npx vitest run` 1278 通过；`npx tsdown` 构建通过。扫码注册已对真实接口验证到「打印二维码并等待扫码」；真实 Stream 连接/凭据尚未实测。

## 18. 依据

- 接收消息：https://help.dingtalk.io/zh/open/development/receive-message
- 消息发送与接收类型：https://help.dingtalk.io/zh/open/development/robot-message-type
- 服务端 Stream 模式：https://help.dingtalk.io/zh/open/development/introduction-to-stream-mode
- 机器人发送群聊消息：https://help.dingtalk.io/zh/open/development/the-robot-sends-a-group-message
- 批量发送单聊：https://help.dingtalk.io/zh/open/development/chatbots-send-one-on-one-chat-messages-in-batches
- 下载机器人接收消息的文件：https://help.dingtalk.io/zh/open/development/download-the-file-content-of-the-robot-receiving-message
- 官方 Node SDK：https://github.com/open-dingtalk/dingtalk-stream-sdk-nodejs
- 协议细节（社区整理，含未核实项）：https://github.com/lobehub/lobehub/blob/main/apps/server/src/services/bot/platforms/dingtalk/protocol-spec.md
- 钉钉 DSH 连接器文档：https://open.dingtalk.com/document/development/deepseek-harness-dingtalk-integration（Markdown：同 URL + `.md`）
- 连接器仓库（MIT）：https://github.com/DingTalk-Real-AI/dsh-dingtalk
- Stream SDK：https://www.npmjs.com/package/dingtalk-stream
- 群聊感知 Agent（observer 的实测来源）：https://open.dingtalk.com/document/development/ai-digital-twin-group-chat（Markdown：同 URL + `.md`）
- `dws event` 能力：本地 skill `dingtalk-event` 的 `references/event-im-keys.md` 与 `references/event-im-output.md`
- 钉钉 CLI 事件订阅（产品级介绍）：https://open.dingtalk.com/document/development/dingtalk-cli-event-subscription（Markdown：同 URL + `.md`）

# 《DeepSeek Harness 钉钉插件》文档分析

> 分析对象：https://open.dingtalk.com/document/development/deepseek-harness-dingtalk-integration
> 文档镜像（Markdown）：把上面的 URL 末尾加 `.md` 可直接取到正文。
> 核对日期：2026-11-30。对应 npm 包：`@dingtalk-real-ai/dsh-dingtalk`，latest **0.10.2**（文档正文仍提到 0.5.0 的兼容问题，说明文档落后于包）。
> 仓库：https://github.com/DingTalk-Real-AI/dsh-dingtalk （MIT，32 stars，最近推送 2026-10-14）。

## 1. 这份文档是什么

一句话：**把本机的 `dsh web` 接到钉钉，让人在手机上继续使唤同一个 DSH agent。**

- 产物是一个 npm 包 `@dingtalk-real-ai/dsh-dingtalk`，由 **DingTalk Real AI** 维护。文档自己写明"不是 DeepSeek 官方组件"。
- 形态是 **Cordis 插件**：`cordis.patch.yml` 里 `id: dingtalk-channel`，`apply()` 注入 `agents`、`agentDefaultModel`、`credentials`、`llm` 四个服务。
- **只支持 DSH `web` profile**（文档原文），不涉及 dsh-superagent 的 `orchestrator`。
- 安装是交互式向导（`npx … setup`）：装插件 → 扫码建钉钉应用 → 写凭据 → 配 DWS/图片/访问范围 → 启动 `dsh web` → 私聊 `/bind <口令>` 绑管理员。

它解决的是 **"一个人遥控一个 agent"**，不是 **"一个团队把请求变成受权的工单"**。

## 2. 它实际提供的能力

| 能力 | 文档说法 | 源码/配置里的实现 |
|---|---|---|
| 消息接入 | Stream 长连接，私聊 + 按策略允许的群聊，零公网 | 依赖 `dingtalk-stream` SDK（`DWClient`），但**关掉 SDK 的 keepAlive/autoReconnect**，自己管心跳与重连 |
| 连接可靠性 | — | 10 秒 ws ping；20 秒没 pong 判半开；重连退避 `1s×2^n + 随机抖动`，上限 60 秒；重连前 15 秒宽限；`SYSTEM/disconnect` 立即重连 |
| 去重 | "消息去重状态互相隔离" | `SeenStore`：`msgId` + `SHA-256(conversationId + createAt + msgtype + content)` 双键，30 分钟 TTL，落盘跨重启 |
| ACK | — | **处理完才 ACK**（`finally` 里 ack），网关对未 ACK 的消息约 2–3 分钟重投一次，重投可能换 delivery id |
| 回复 | AI Card 流式，失败降级 Markdown/文本 | 默认 `aicard`；markdown/text 走 `sessionWebhook`，带 `x-acs-dingtalk-access-token` |
| 凭据 | 写入 `$DSH_HOME/.credentials.yaml`（默认 `~/.dsh/.credentials.yaml`） | 配置里用 `clientIdRef/clientSecretRef` 引用 DSH 凭据服务；Secret 不回显 |
| 身份/范围 | 发送者 all/owner/allowlist；群 all/none/allowlist | 配置默认 `owner` + `none`（源码），但**首次安装向导默认 all + all**（文档也提醒改） |
| 会话 | 持久化 DSH session、模型/工作区切换、取消、排队 | `sessionScope: 'chat' \| 'chat-sender'`，群聊可做到"按成员隔离" |
| 多机器人 | 一个 `dsh web` 连多个机器人 | `accounts[]`，凭据/连接/管理员/状态互相隔离 |
| 图片 | `auto/always/never`，支持纯图片和 `richText` 图文混排 | 读模型 `inputModalities` 判断；`contentParts` 保留图片与文字的原始顺序 |
| 文件 | 单聊 ≤20MB 落 `.dsh-dingtalk/inbox/`，可用 `send_file/send_image` 回传 | 先 `oapi.media/upload` 换 mediaId，再 `sampleFile/sampleImageMsg` |
| 人机协同 | 原生提问、Plan Review、敏感操作 fail-closed 审批 | 唯一管理员 `/bind`；审批只认绑定管理员，群成员只能触发、不能批准 |
| 诊断 | `doctor` / `doctor --offline` | 按机器人检查凭据、连接、绑定、卡片能力 |

值得注意的工程细节：

- **`robotCode` 就是 AppKey**：源码发送时直接 `robotCode: this.credentials.clientId`，不再从回调里取。
- **未知结果不重试**：媒体发送注释写得很直白——"API 接受不等于客户端送达，不自动重试未知结果"。
- **群聊只处理被允许的群**，不改变"群只推 @ 机器人"这个平台事实。
- 文档里 `doctor` 的 `version` 报错是 0.5.0 与 DSH v1 凭据格式的已知问题；现在 latest 是 0.10.2，**以 npm/仓库为准，文档只当入门**。

## 3. 和 dsh-superagent 的 Source 是什么关系

| 维度 | 这个连接器 | dsh-superagent 的 Source |
|---|---|---|
| 目标 | 一个人在手机上遥控一个 agent | 团队请求 → 评估授权 → 工单 → 执行 → 交付 |
| 插件契约 | `agents / agentDefaultModel / credentials / llm` | `orchestrator.sources` + `SourceKind` |
| 授权 | 粗粒度访问控制（谁能用机器人、哪个群能用） | Policy + 准入表（谁、哪类消息、explicit/inferred、每个范围逐格） |
| 状态 | 每个会话一个 DSH session | Thread → Eval → Ticket → 每票独立 worker Session |
| 执行 | 同一个 session，`/cd` 换目录 | 每票独立目录/worktree，prepare 命令建环境 |
| 交付 | 回到聊天 | 回到聊天 + PR/评论（按来源）+ 面板 |
| 并发 | 队列，一个 agent 串行 | `maxWorkers` 多工单并行 |
| 结论 | **互补，不替代** | |

所以：

- 如果目标只是"我在钉钉里就能用 DSH"，**直接装这个连接器，不要做 Source**。
- 如果目标是"群里同事提需求，按策略决定接不接，接了就开独立工单、独立工作区、最后回 PR"，**连接器做不到**，Source 仍然要做。

## 4. 对我们方案的事实核对

上一版 [DINGTALK-SOURCE-plan.md](DINGTALK-SOURCE-plan.md) 里有几处判断需要按这份文档/源码修正：

| 我们之前的判断 | 证据 | 修正 |
|---|---|---|
| "fire-and-forget，未 ACK 也不重推，停机就丢" | 连接器注释：网关对未 ACK 的消息每 ~2–3 分钟重投，重投可能换 delivery id | **改**：未 ACK 会重投；ACK 之后崩溃才丢；必须 `msgId` + 内容指纹去重，ACK 放在处理完成后 |
| "自建 CLI + 手写 WebSocket" | 连接器直接用 `dingtalk-stream` SDK，自管心跳 | **改**：优先依赖 SDK（MIT），不手写协议；CLI 只是可选的进程隔离 |
| "`robotCode` 从回调/config 取" | 源码 `robotCode: clientId` | **确认**：企业内部应用的 robotCode 就是 AppKey |
| "sessionWebhook 不需要 token" | 源码带 `x-acs-dingtalk-access-token` | **改**：带上 token 更稳（URL 即凭证的说法不冲突，待实测） |
| "没有幂等键 → 本地账本重试" | 连接器选择"结果未知就不重试" | **补充**：这是另一种取舍；superagent 要明确"超时算已发还是未发"，不能两头都想要 |
| "图片按 downloadCode 下载" | 连接器有 `contentParts` 保序 + 模型能力门 | **补充**：图文混排要保序；`always` 只控制接收，不能把纯文本模型变成视觉模型 |
| "多连接随机投递，一应用一实例" | 连接器每个机器人一条连接，未处理多实例 | **保持** |
| "群是一条 Thread" | 连接器提供 `chat-sender` 可选隔离，但默认 `chat` | **补充**：per-sender 是一个可选设计，但会改变准入与上下文语义，默认不做 |

## 5. 可以直接复用的东西

1. **`dingtalk-stream` SDK**（MIT，v2.1.x，依赖 `ws/axios/debug`）：注册连接、ticket、帧、ACK 都由它做；我们只需要关掉它的重连、自己管心跳（或者干脆用它自带的重连，先跑通再说）。
2. **连接参数**：10s ping / 20s 超时 / `1s·2^n` + 抖动、上限 60s / 15s 宽限。
3. **去重策略**：`msgId` + 内容指纹，30 分钟 TTL，落盘。superagent 的 Trigger id 按 `msgId` 已经能去重，但"重投可能换 delivery id"意味着要加内容指纹兜底。
4. **发送路径**：`sessionWebhook` + token + markdown；媒体先 upload 再 `sampleImageMsg/sampleFile`。
5. **`richText` 的 `contentParts` 保序** 和 **图片能力门（模型 `inputModalities`）**。
6. **`robotCode = clientId`** 这个事实。

## 6. 不能直接复用的东西

- 插件入口与服务注入（`agents/credentials/llm`）：superagent 的插件契约是 `orchestrator`，两者不能互相嵌套。
- 单 session 对话模型、`/bind`、`/cd`、消息队列：这是"遥控一个 agent"的 UX，不是工单模型。
- AI Card 流式：superagent 的回复是 Outbox 一次性消息，用不上；二期要"边干边播"再考虑。
- 它的访问控制：是"谁能用这个机器人"，不是"哪条消息能开工单"，不能替代 Policy/准入表。

## 7. 对现有方案的具体改动

1. **传输层**：从"自建 `dingtalk-cli` + 手写 WS"改为 **in-process 使用 `dingtalk-stream` SDK**；凭据仍放 600 文件（`credentialsFile`），Source 配置只写路径。若坚持进程隔离，再包一层 CLI。
2. **去重与 ACK**：§3 改写为"处理完再 ACK + msgId/内容指纹去重"；Trigger id 仍用 `msgId`。
3. **发送**：补 `robotCode = clientId`；sessionWebhook 带 token；明确"超时=不确定"的策略（建议：不自动重试，记为 dropped 并在健康里可见，避免重复）。
4. **图片**：`contentParts` 保序；`images(text)` 的占位改为有序片段；下载前判模型能力。
5. **模块表**：`tools/dingtalk-cli` 改为 `src/sources/dingtalk-stream.ts`（SDK 封装 + 心跳/重连），或保留 CLI 作为备选。
6. **M0**：增加两项验收——"断网 2 分钟再恢复，重投消息不产生重复工单"、"sessionWebhook 过期后回退 OpenAPI 成功"。
7. **待确认**：连接器和 Source 是否共用一个钉钉应用——**不建议**，一个应用 50 条连接、随机投递，两边会抢消息；各建一个应用。

## 8. 结论

- 这份文档证明了两件事：**Stream 路线是对的**，而且**钉钉侧已经把协议细节踩过一遍**。我们不需要再从零验证 WebSocket 帧和重连。
- 它**不是** dsh-superagent 的 DingTalk Source，也不应该被硬塞进 Source 抽象；两者的状态机、授权模型、执行模型完全不同。
- 最划算的做法：**传输层借 SDK 和它的参数，产品层保持我们的 Source 模型**；如果只是个人远程用 DSH，直接用这个连接器。

## 9. 依据

- 文档（Markdown 镜像）：https://open.dingtalk.com/document/development/deepseek-harness-dingtalk-integration.md
- 仓库：https://github.com/DingTalk-Real-AI/dsh-dingtalk
- 关键源码：`src/stream.ts`（连接/去重/ACK）、`src/outbound.ts`（sessionWebhook/媒体）、`src/config.ts`（账号/访问范围/`sessionScope`）、`src/index.ts`（插件注入）
- SDK：https://www.npmjs.com/package/dingtalk-stream

# dsh-superagent 是怎么工作的

> 依据仓库 `docs/000-008`，并对照你本机正在运行的实例（`127.0.0.1:3082`）写成。

## 一句话

它不是一个"会写代码的 agent"，而是一台**调度机**：把外部事件流（GitHub / 飞书）变成**受授权约束的工单**，再把工单派给**一票一个的 DSH Session** 去执行，最后把结果写回原对话。

里面有两个完全不同的 agent 角色：

| 角色 | 名字 | 干什么 | 不干什么 |
|---|---|---|---|
| 主 Session | `orchestrator` / router | 看门（能不能接）、判断（要不要接）、派活、回话 | **不写代码** |
| 执行器 Session | `worker-<ticket id>` | 在独立目录里真正干活、开 PR | 不管别人、不做授权决定 |

## 概念地图（12 个词就够）

| 概念 | 中文 | 一句话 |
|---|---|---|
| Source | 来源 | 一串事件流：GitHub 通知 / 飞书消息。记住读到哪了，重启不重放 |
| Trigger | 触发 | 一条不可变事件，带"谁发的" |
| Thread | 线程 | 一串按时间排的 Trigger，比如一个 Issue。同一 Thread 同时只跑一个 Eval |
| Channel | 渠道 | Thread 的写侧：回评论、开 PR、回飞书话题 |
| Policy | 策略 | 带版本号的规则：谁能在哪个 Source 派活、准入表、accept 模式 |
| Eval | 评估 | 两层：Gate（确定性筛人）+ Assessment（模型研判）→ 产出 Decision |
| Decision | 决定 | accept 接单 / stop 停止 / ignore 忽略 / unavailable 未完成 |
| Mandate | 授权 | accept 时发的一张"许可证"：范围、强度（explicit/inferred）、依据哪个 Policy 版本 |
| Ticket | 工单 | 单位的"被授权的工作"。只能由 Eval 创建 |
| Assignment | 派工 | 把某个 Ticket 绑到某个 Executor 实例，pending → running → ended |
| Subscription | 订阅 | Ticket 订阅 Thread。Thread 上的后续消息自动扇给已订阅的 Ticket |
| Report | 报告 | Executor 回报：progress / waiting / ready / blocked / failed / dropped |

## 主流程

```
                    ┌─────────────── 你 / 团队 ───────────────┐
                    │ 在 Issue 里 @agent 提需求 / 在飞书问     │
                    └───────────────────┬─────────────────────┘
                                        │
                          ┌─────────────▼─────────────┐
                          │  Source（GitHub / 飞书）   │  轮询 → 过滤 → 去重
                          │  记住 read position       │  丢掉 bot 自己的消息
                          └─────────────┬─────────────┘
                                        │ Trigger（不可变事件）
                                        ▼
                          ┌───────────────────────────┐
                          │  Thread（一个 Issue/群话题）│
                          └───────┬───────────┬───────┘
                 ①新请求        │           │  ②已订阅 Thread 的后续消息
                                ▼           ▼
                   ┌────────────────┐  ┌────────────────────────┐
                   │  Eval          │  │ Subscription 扇出      │
                   │  ├ Gate        │  │ 直接进 Ticket，绕过    │
                   │  │ 谁？@了吗？ │  │ Gate，不增加任何新授权 │
                   │  │ 准入表/模式 │  │ 由 Executor 判断接不接 │
                   │  └ Assessment  │  └───────────┬────────────┘
                   │    模型看上下文 │              │
                   └───────┬────────┘              │
                           │ Decision accept       │
                           │ + Mandate（范围/强度）│
                           ▼                       │
                   ┌───────────────────────────────▼────────┐
                   │  Ticket（工单）：open → ended          │
                   │  持有 Channels / Inputs / Subscriptions│
                   └────────────────┬───────────────────────┘
                                    │ Assignment（占一个 worker slot）
                                    ▼
                   ┌────────────────────────────────────────┐
                   │  Executor Session worker-<ticket id>   │
                   │  一票一目录（默认 <stateDir>/work/<name>）│
                   │  prepare 命令（git worktree）→ 干活 → PR│
                   └────────────────┬───────────────────────┘
                                    │ Report（progress/waiting/ready/…）
                                    ▼
                   ┌────────────────────────────────────────┐
                   │  Channel 回写：评论 / 飞书话题 / PR     │
                   │  + 面板 Overview 显示"需要人"的状态      │
                   └────────────────────────────────────────┘
```

## 三条路径，别混

| 路径 | 什么时候走 | 谁决定 | 是否给新授权 |
|---|---|---|---|
| **① Eval（新请求）** | 有人 @agent，且这条消息不属于任何 Ticket | Gate + Assessment | 是，产出 Mandate |
| **② Subscription（后续讨论）** | 已订阅 Thread 上的任何新消息（含 bot/CI） | 该 Ticket 的 Executor | 否，只在原 Mandate 范围内 |
| **③ 上下文订阅** | Executor 主动追踪相关 Issue/PR | Executor | 否，也不唤醒已结束的 Ticket |

②是这套设计的核心红利：**讨论继续，不用再 @agent 一次**。

## 授权：先确定性筛，再模型研判

```
一条消息
  │
  ├─ 发送者是名单里的人，且 @ 了 agent ──────────► explicit（明确请求）
  ├─ 发送者不在名单，但在已有 Ticket 的 Thread 上 ─► inferred（推断）
  ├─ 发送者是名单里的 bot ────────────────────────► inferred（只能推断）
  └─ 其他 ───────────────────────────────────────► not admitted（不进）
```

- **准入表（admission table）** 按"接收范围 × 是否在名单 × 是否 @agent"逐格配置；
- **accept 模式** 有 `off` / `observe` / `auto` 之类：`observe` 只**记录**它本来会做什么，不动手——上新时建议先用这个；
- 名单、规则、Mandate 由 host 强制执行；**评论和文档只是输入，改不了权限**。

## Ticket 状态机（面板标签就是这套）

```
                 ┌──────────────┐
     创建 ──────► │ working/queued│ 没 Assignment 或还在 pending
                 └──────┬───────┘
                        │ 拿到 slot
                        ▼
                 ┌──────────────┐
                 │   working     │ 正在跑 turn（后台任务也算）
                 └──┬────┬───┬───┘
        Report ready│    │   │Report blocked/failed
                    │    │   ▼
       ┌────────────▼┐   │ ┌──────────────────┐
       │person/review│   │ │person/blocked    │ 等人回一句就继续
       │  等人 review│   │ │person/failed     │
       └─────────────┘   │ └──────────────────┘
                         │Report waiting / Assignment ended
                         ▼
                 ┌──────────────┐
                 │     idle     │ 等订阅 Thread 上的新 Trigger
                 └──────┬───────┘
                        │ 人 stop / 完成
                        ▼
                 ┌──────────────┐
                 │    ended     │ 订阅保留，人再说话可 resume
                 └──────────────┘

      另外两个"等人"状态：
        person/answer    有 Attention（结构化提问，等回答）
        person/delivery  Input 投递失败（2s 起，退避到 1 分钟重试）
```

规则：从上往下读，**第一条满足的行决定 stage**。"person/*" 就是"卡在你这儿"。

## Executor 关键机制

| 机制 | 行为 |
|---|---|
| 一票一 Session | `worker-<ticket id>`，preset `dsh-superagent-worker` |
| 一票一目录 | 执行根默认 `<stateDir>/work`；首次派工前跑一次 **prepare 命令**（典型是 `git worktree`），限时 10 分钟 |
| 并发 | `maxWorkers`（你这里 **3**）+ 1 个"人优先"额外 slot，保证人能插队继续已有票 |
| 后台任务 | 一个 turn 结束后后台最多再跑 **30 分钟**；交回人手里（ready / 提问 / blocked）立刻释放 slot |
| 执行变量 | `DSH_SUPERAGENT_DIR / NAME / TICKET / GITHUB_* / FEISHU_*`，prepare 和提示词都能读，**不含凭据** |
| 权限 | 以你的 OS 用户、`danger-full-access` 跑；wrapper 只是默认值，**不是安全边界**（要真隔离用容器/独立账号） |

## 交付与结束

- Report `ready` → 人等 review；PR 归属规则：**分支名最后一段 = Ticket 短名**；
- **auto-merge 默认关**，由 "Delivery requirements" 提示词控制；host 不做合并判断。要开必须另备一个能合并的账号 CLI（因为 GitHub 把合并记在操作者名下）；
- Ticket 结束三种：人 stop / 工作完成 / Policy 变更后 Mandate 失效；
- 结束后 **Subscription 仍然保留**：PR 被关或合并后，人在 Thread 里再说一句，会**沿用原 Mandate** 直接 resume，不再走 Eval。

## 面板 6 个 tab = 这条流水线的六个切面

| Tab | 看什么 |
|---|---|
| Overview | 需要你做的事、系统问题、24 小时活跃数、Executor 负载 |
| Source | 来源状态、被过滤的 Trigger、掉线的会话 |
| Trigger | Threads（已订阅 / 评估中 / 24h 新 / 全部）及每条 Trigger、Decision、订阅 |
| Eval | 每个 Decision 的理由和命中的规则 |
| Execution | Ticket（open/pending/working/waiting/ended）、Pause processing、并发 |
| Settings | Sources / Eval / Execution / Prompts / Deployment，每组带保存历史 |

## 你现在的实例在做什么

```
health:
  runtime     paused   Waiting for the deployment check   ← 不是坏了
  github      paused   Waiting for the deployment check
  relay/notice/launch/delivery/assessment/reply/evals  ready
setup.problem: github / repositoryUnset
   "The GitHub Source names no repository."
load: { running: 0, queued: 0, maxWorkers: 3 }
```

即：**骨架全绿，只差配置**。填完下面三项，`runtime` 会自动转 `ready`：

1. **Sources** → GitHub：仓库 `owner/name`、agent CLI（`~/.local/bin/gh-agent`）
2. **Eval** → Policy：允许名单（先只放你自己）、准入表、accept 模式（先用 observe）
3. **Execution** → worker 模型、并发、目录根、prepare 命令（`git worktree` 那段）

然后验证：允许名单里的账号在仓库 issue 里评论 `@<agent login> <需求>` → 约一分钟出现 Ticket。

## 设计哲学（为什么长这样）

**用最少的人类注意力，换最大的价值。**

- 只在被要求、或团队写下的规则允许时行动；
- 只在"必须有人动手"或"结果有用"时说话；
- 按影响停，不按工作量停：本地小改就一路做到可 review，需要设计决策就停下来问一个具体问题；
- 诚实报告：草稿标明未完成，失败就说失败，不绕过限制。

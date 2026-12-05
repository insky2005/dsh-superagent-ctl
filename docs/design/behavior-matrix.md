# 行为矩阵：准入 × 评估接单模式

> 适用：dsh-superagent 的 Source 准入表 + Eval 接单模式（`off` / `observe` / `auto`）。
> 结论先行：**准入决定“能不能进 Eval、以 explicit 还是 inferred 进”；模式只决定 inferred 候选“能不能真的开单”。explicit 在任何模式下都进 Eval。**
> 标记：🎫 评估通过后开单（仍要方向确定、至少一条启用规则、intent evidence） · 👁 跑了 Eval 但只记“本会接单” · ❌ 不成为候选，根本不进 Eval。

## 1. 两层模型

```text
消息
  → Source scope（群/私聊，或 Issue/PR/评论/CI）
  → Policy gate + 准入表：explicit / inferred / ignore
  → Eval：对每条启用的规则逐条判断
  → Decision：接单 / 忽略 / 本会接单
  → Ticket → worker
```

- **准入**在 Eval 之前；`ignore` 不会进 Eval。
- **模式**在 Eval 之后（也参与 gate 对 inferred 的放行）；`observe` 仍会花模型 token 评估，只是不落单。
- **显式请求**（名单内的人 @ 或私聊）不受模式限制；但它仍要过规则判断，模式不是“绕过规则”。

## 2. 触发如何分类

| # | 场景 | 发送人 | 点名 | 观察 | 准入格 | 分类 |
|---|---|---|---|---|---|---|
| 1 | 群/其他群 @机器人 | 名单内 | 是 | — | 无 | **explicit** |
| 2 | 群/其他群 @机器人 | 名单外 | 是 | — | `unlistedAddressed` | 按格 |
| 3 | 群消息未 @（observer） | 名单内 | 否 | 是 | `listedUnaddressed` | 按格 |
| 4 | 群消息未 @（observer） | 名单外 | 否 | 是 | `unlistedUnaddressed` | 按格 |
| 5 | 私聊 | 名单内 | 是 | — | 无 | **explicit** |
| 6 | 私聊 | 名单外 | 是 | — | `unlistedAddressed` | 按格 |
| 7 | 群消息未 @，但来源不观察 | 任意 | 否 | 否 | 不看表 | 不入 Eval（`no_mention`） |
| 8 | 机器人消息 | 在 `bots` 名单 | — | 看 scope | `bot` | **inferred** |
| 9 | CI / 无发送人的系统事件 | — | — | 看 scope | `unlistedUnaddressed` | 按格 |
| 10 | 已有工单的 Thread 上的 follow-up | 名单内 | 否 | — | follow-up | **explicit** |
| 11 | 已有工单的 Thread 上的 follow-up | 名单外（非私聊） | 是/否 | — | follow-up | **inferred**（`off` 除外） |

补充：

- “按格”= 单元格的值是 `explicit` / `inferred` / `ignore`。
- `listedUnaddressed` 和 `unlistedUnaddressed` 只能选 `inferred` / `ignore`；未 @ 的消息不可能是 explicit。
- 私聊的“名单外”没有 follow-up 兜底；私聊未列出的人只由 `unlistedAddressed` 决定。
- 名单内的人在已有工单 Thread 上**即使没 @**，也是 explicit follow-up（不受 `listedUnaddressed` 限制）。
- 名单外的人在已有工单 Thread 上（非私聊）可能成为 inferred follow-up，即使准入格是 `ignore`；`off` 时不行。

## 3. 模式 × 强度

| 强度 | `off` | `observe`（默认） | `auto` |
|---|---|---|---|
| **explicit** | 进 Eval → 规则通过则 🎫 | 同左 | 同左 |
| **inferred** | ❌ 不成为候选 | 进 Eval → 评估为“该接”时只记 👁 | 进 Eval → 规则通过则 🎫 |
| **ignore** | ❌ | ❌ | ❌ |

🎫 不是自动开单：必须方向确定、至少匹配一条启用规则、提供 intent evidence；否则 Eval 仍会 ignore（`noRuleMatched` / `directionUnsettled`）。

## 4. 具体场景 × 模式（默认准入）

默认值：`listedUnaddressed = inferred`、`unlistedAddressed = ignore`、`unlistedUnaddressed = ignore`。

| 消息 | 默认准入 | `off` | `observe` | `auto` |
|---|---|---|---|---|
| 名单内的人 @机器人 / 私聊 | explicit | 🎫 | 🎫 | 🎫 |
| 名单内的人未 @（observer） | inferred | ❌ | 👁 | 🎫 |
| 名单外的人 @机器人 / 私聊 | ignore | ❌ | ❌ | ❌ |
| 名单外的人未 @（observer） | ignore | ❌ | ❌ | ❌ |
| 名单外的人 @，改成 `inferred` | inferred | ❌ | 👁 | 🎫 |
| 名单外的人 @，改成 `explicit` | explicit | 🎫 | 🎫 | 🎫 |
| 机器人 / CI | inferred | ❌ | 👁 | 🎫 |
| 名单内的人 follow-up（已有工单） | explicit | 🎫 | 🎫 | 🎫 |
| 名单外的人 follow-up（非私聊） | inferred | ❌ | 👁 | 🎫 |

## 5. 三个准入格的作用

| 单元格 | 适用 | 可选值 | 调整后的效果 |
|---|---|---|---|
| `listedUnaddressed` | 名单内、未 @、来源观察全部消息 | inferred / ignore | 默认 inferred；改 ignore 后，名单内的人“没 @"不再成为候选，但 @/私聊仍是 explicit |
| `unlistedAddressed` | 名单外、@ 或私聊 | explicit / inferred / ignore | 默认 ignore；改 inferred 后 @/私聊成为推断候选；改 explicit 后名单外的人也能明确发起（等于放松 allowlist） |
| `unlistedUnaddressed` | 名单外、未 @、来源观察全部消息 | inferred / ignore | 默认 ignore；改 inferred 后陌生人的群聊闲话也会进 Eval（auto 下可能开单） |

## 6. 常见配置配方

| 目标 | Eval 模式 | 准入建议 |
|---|---|---|
| **只允许名单内的人 @/私聊** | 任意 | 三个格都 `ignore`；不要用 `unlistedAddressed: explicit` |
| **只观察推断候选（名单内 @/私聊仍会开单）** | `observe` | 名单内未 @ 用 `inferred`，其余 `ignore` |
| **名单内 @/私聊开单，未 @ 不进 Eval** | `auto` | `listedUnaddressed: ignore`；未 @ 的消息直接被过滤 |
| **名单内未 @ 也自动接** | `auto` | `listedUnaddressed: inferred` |
| **连 @/私聊也不开单** | 任意 | 模式做不到：把发送人从 `allowed` 移除，并保持 `unlistedAddressed: ignore`；或直接暂停 |
| **任何 @ 机器人的都能发起** | `auto` 或 `observe` | `unlistedAddressed: explicit`（谨慎） |
| **完全关闭推断，只走明确请求** | `off` | 三个格都 `ignore`；explicit 仍可用 |

> **没有任何模式能阻止 explicit**：`off` / `observe` / `auto` 下，名单内的人 @ 或私聊都会进 Eval、都可能开单。
> 要“只允许名单内”，靠 `allowed` 名单 + `unlistedAddressed: ignore`；要完全停下，用暂停或移除名单。

## 7. 变更与已接工单

- 改准入表、规则、模式任一都会产生新的 **Policy 版本**；运行中的 Eval 作废重排。
- **inferred** 接的工单，在 `auto → observe/off` 后失效（不再算主动授权）；**explicit** 的 Mandate 不受影响。
- 模式变化不会追溯把已有显式工单降级。

## 8. 一句话记忆

- **准入**：这条消息“配不配进 Eval”。
- **explicit**：明确要求，模式管不着。
- **inferred**：推断候选，`off` 不收、`observe` 只看、`auto` 才可能落单。
- **ignore**：连 Eval 都不进。

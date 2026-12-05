# CNB Source 方案（dsh-superagent）

> 状态：方案稿，待评审。所有 API 结论来自 2026-11-28 对 `api.cnb.cool` 的**实测**。
> 实测仓库：`supwisdom.com/pingtai/zhongtai/liuhongqing/dsh-superagent`
>（issue #1 + 一条评论由探测脚本创建，作为联调 fixture）
> 标记：✅ 实测通过 · ⚠️ 未验证 · ❌ 不可用

## 1. 目标与非目标

**目标**：给 dsh-superagent 增加一个 `cnb` Source，让"在 CNB 仓库 issue 评论里 @agent 提需求"跑通：
事件 → 评估授权 → 工单 → worker 在独立工作区干活 → 回评论/开 PR。

**非目标**：不替代 GitHub Source；不做跨仓库聚合（一个实例 = 一个仓库，与 GitHub 一致）；
不做流水线触发作为入口；不做组织级配额展示。

**为什么值得做**：CNB 的写侧比 GitHub 还全（评论 CRUD、PR 评审、review comment 回复、merge、
commit-status），缺的只是"事件推送"——已找到可用的增量原语（§4），缺口可接受。

## 2. CNB API 实测结论

| 能力 | 端点 | 结果 | 需要的 scope |
|---|---|---|---|
| 令牌自省 | `GET /user/token/introspect` | ✅ 200，**无需任何 scope** | — |
| 仓库信息 | `GET /{repo}` | ✅ 200 | repo-basic-info:r |
| Issue 列表 | `GET /{repo}/-/issues?state=open&order_by=-last_acted_at` | ✅ 200 | repo-issue:r |
| Issue 详情 | `GET /{repo}/-/issues/{number}` | ✅ | repo-issue:r |
| **活动流** | `GET /{repo}/-/issues/{number}/activities` | ✅ 200 | repo-issue:r |
| **增量活动** | `GET /{repo}/-/issues/{number}/activities/latest/{id}` | ✅ 200 | repo-issue:r |
| 建 Issue | `POST /{repo}/-/issues` | ✅ 201 | repo-issue:rw |
| 读评论 | `GET /{repo}/-/issues/{number}/comments` | ✅ 200 | repo-notes:r |
| 发评论 | `POST /{repo}/-/issues/{number}/comments` | ✅ 201 | repo-notes:rw |
| PR 列表 | `GET /{repo}/-/pulls?state=open` | ✅ 200 | repo-pr:r |
| PR 评审 / 合并 | `POST .../reviews`、`PUT .../merge` | ⚠️ 未实测（有权限） | repo-pr:rw |
| CI 状态 | `GET /{repo}/-/pulls/{n}/commit-statuses` | ✅ 200（空） | repo-pr:r |
| **仓库动态** | `GET /events/{repo}/-/{date}` | ❌ 一律 404 | — |
| `state=all` | — | ❌ 400，只支持 open / closed | — |
| `latest/0` | — | ❌ 400「参数 id 必须大于零」 | — |

**当前令牌实际 scope**（自省结果）：repo-issue:rw / repo-code:rw / repo-pr:rw /
repo-basic-info:r / repo-commit-status:r / repo-notes:rw —— 读写齐全，
唯一缺 `account-profile:r`，只影响 `GET /user`，不影响本方案。

## 3. 域模型映射

| dsh-superagent 概念 | CNB 对应 |
|---|---|
| Source 实例 | 一个仓库（config: repository = group/sub/repo） |
| Trigger | 一条 activity，type=commented（二期加 opened / closed / commit-status） |
| Trigger id | `cnb:<repo>:<activity.id>`（含 comment id，天然去重） |
| Thread | `cnb:<repo>#<number>`（number 是**字符串**） |
| Actor | activity.actor.username |
| Channel | 发评论到同一个 issue |
| 接收范围（准入行） | issue-comment（二期 new-issue） |
| 允许名单 | CNB 用户名（如 hongqing.liu） |
| 机器人识别 | author.is_npc === true；另有 RobotUser（助手用户）账号类型 |
| 执行变量 | DSH_SUPERAGENT_CNB_REPO / _NUMBER / _COMMENT / _WEB_URL |
| 健康条目 | cnb（轮询） |

**@ 解析**（实测正文原样存储 `@hongqing.liu(刘洪青)`）：

```js
const MENTION = /@([A-Za-z0-9._-]+)(?:\([^)]*\))?/g
// 取 username 后与 agent 账号名精确比对，禁止子串匹配
```

⚠️ IssueComment / activity payload **都没有结构化 mentions 字段**，只能解析 body。

## 4. 事件获取设计（核心）

### 4.1 为什么放弃 events 端点

`GET /events/{repo}/-/{date}` 在私库 + 个人令牌下恒 404（试过 `26-11-28`、`26-11-28-05`、
`2026-11-28` 等）。即使可用也是"按天/小时导出的静态文件"，延迟不可控。**不作主路径。**

### 4.2 选定原语：issue 列表 + 活动增量

```
每轮 poll（默认 60s，可配 30~3600）：
  issues = GET /{repo}/-/issues?state=open&order_by=-last_acted_at&page_size=100
  for issue in issues:
      if issue.last_acted_at <= last_scan: continue        # 没动过
      cursor = KV.cnb.cursor(issue.number)
      if cursor 不存在:
          baseline = GET /issues/{n}/activities?page_size=1  # 只取最新一条当基线
          KV.set(cursor, baseline[0].id); continue           # 首轮不回放历史
      new = GET /issues/{n}/activities/latest/{cursor}       # 一次返回全部新增，不分页
      for act in new: handle(act, issue)
      KV.set(cursor, max(act.id))
  last_scan = 本轮开始时间
```

**为什么成立**
1. `latest/{id}` 是官方为增量设计的："返回该 ID 之后的所有新变更，不分页"。与 GitHub
   notifications 的 since 游标语义等价，但**没有"索引延迟导致漏读"的竞态**（按 id 序，不按时间戳过滤）。
2. `payload.body` 直接带评论正文，一次请求就拿到"谁说了什么"。
3. `order_by=-last_acted_at` 让候选集天然按活跃度排序，用 last_scan 过滤掉没动的票。

**首轮基线**对齐"重启不重放"：新装实例不会把历史评论当请求。

### 4.3 已知缺口

| 缺口 | 影响 | 缓解 |
|---|---|---|
| 没有 webhook | 延迟 ≥ pollSeconds | 默认 60s；可降到 30s（速率限制 ⚠️ 未测） |
| state 没有 all | 已关闭 issue 的新评论发现不了 | 有 Ticket 的 Thread 靠 Subscription 维持；二期用 updated_time_begin 补扫 |
| 无通知流 | 只能整仓扫描 | page_size=100；超过时按 -last_acted_at 分页 |

## 5. 授权设计

复用 Gate + Policy，新增 Source 分区：

```
policy.sources.cnb = {
  allowed: [{ id: "hongqing.liu" }, ...],
  bots:    [{ id: "cnb-robot" }]
}
admission = {
  "issue-comment": { listedUnaddressed: inferred, unlistedAddressed: ignore, unlistedUnaddressed: ignore },
  "new-issue":     { ... }
}
```

判定顺序（沿用 002-authorization）：

1. actor.is_npc === true → 只有在 bots 名单里才进入评估，强度只能是 inferred
2. actor.username ∈ allowed 且正文 mention 了 agent → explicit
3. actor.username ∈ allowed 但没 mention，且该 Thread 已有 Ticket → inferred（follow-up）
4. 其他 → not admitted，记入 filtered

**agent 账号名从哪来**：`GET /user/token/introspect` 不返回 username，所以 config 增加必填字段
`agentUsername`（面板填），不去猜。

## 6. Channel（回话）

```json
POST /{repo}/-/issues/{number}/comments
{"body": "..."}
```

**幂等**：CNB 无嵌套回复，正文末尾加 marker：

```
<回复正文>

<!-- dsh-superagent:ticket=<ticketId> -->
```

⚠️ 未验证评论是否原样保留 HTML 注释。**Fallback**：纯文本收尾
`— dsh-superagent (<ticketId> 前 8 位)` + KV 记录已发送 comment id 去重。

**失败处理**（对齐 003-execution）：
- 404/410（issue 被删/转私密）→ gone，Ticket 记「对话已消失」
- 5xx / 超时 → waiting，由 outbox 指数退避重试

## 7. 执行环境与准备命令

令牌不能进环境变量（DSH 会剥离名字含 TOKEN/SECRET/KEY/PASSWORD 的变量，也不该进模型上下文）。

**做法**：与 gh-agent 同构的包装脚本

```sh
# ~/.local/bin/cnb-agent（600）
#!/bin/sh
TOKEN=$(cat "$DSH_HOME/.cnb.token")
exec curl -sS -H "Authorization: Bearer $TOKEN" -H "Accept: application/json" "$@"
```

git 侧在 `<stateDir>/worker-gitconfig` 里配 credential helper（读同一份 token 文件）：

```
[credential "https://cnb.cool"]
    helper = "!f() { echo username=oauth2; echo password=$(cat $DSH_HOME/.cnb.token); }; f"
```

prepare 命令（每票一个工作区）：

```sh
git -C /path/to/mirror fetch --no-tags \
  "https://cnb.cool/<group/repo>.git" "HEAD:refs/dsh/$DSH_SUPERAGENT_CNB_NUMBER" &&
git -C /path/to/mirror worktree add -b "agent/$DSH_SUPERAGENT_NAME" "$DSH_SUPERAGENT_DIR" \
  "refs/dsh/$DSH_SUPERAGENT_CNB_NUMBER"
```

blockedCommands 建议加 `cnb`、`gh`（防止 worker 误用别的身份）。

## 8. 代码结构

| 文件 | 导出 | 职责 | 估算 |
|---|---|---|---|
| src/sources/cnb.ts | cnbKind, SOURCE | SourceKind：schema/fields/scope/channel/policy/health/environment + 轮询入口 | 250 行 |
| src/sources/cnb-read.ts | pollRound, readActivities | 轮询循环、游标、基线、分页 | 250 行 |
| src/sources/cnb-trigger.ts | cnbTrigger, parseMentions, threadIdOf | activity → Trigger、mention 解析、thread id | 120 行 |
| src/sources/cnb-channel.ts | sendCnb, cnbLink | 发评论、幂等、错误分类 | 100 行 |
| tests/cnb.spec.ts | — | 用 issue #1 的真实响应做 fixture | 200 行 |

**登记三处**（照 008-cookbook 第 10 步）：tsdown entry 加 `cnb-watch`；package.json
exports 加 `"./cnb-watch": "./lib/cnb-watch.js"`；bundle 的 cordis.patch.yml 加：

```yaml
- id: dsh-superagent-cnb
  name: dsh-superagent/cnb-watch
  disabled: true
```

启用：profile 的 cordis.patch.yml 写 `id: dsh-superagent-cnb` + `disabled: false`，重启。

**KV 键**：`KV.cnb.since`（全局扫描游标）、`KV.cnb.cursor(<number>)`（每 Thread 活动游标）。

## 9. 坑与边界（实测确认）

| 项 | 事实 | 处理 |
|---|---|---|
| ID 是字符串 | number / id 都是 string | 全链路 string，禁止 parseInt |
| latest/0 报错 | errcode 2000007 | 首轮用 activities?page_size=1 取基线 |
| state=all 不存在 | 400 | 只扫 open；closed 二期补扫 |
| events 恒 404 | 私库 + 个人令牌 | 不用 |
| Accept 头必须 | 不带 → 406 | CLI 包装脚本默认带 |
| 评论无嵌套 | 只有 body / work_mode | 平铺新评论，正文引用 comment id |
| 机器人识别 | author.is_npc | 与 bots 名单双重判定 |
| 私库 | visibility_level: Private | clone 必须带凭据 |

## 10. 里程碑

**M1 · 最小闭环（3–5 天）**
只做 type=commented + 回评论 + 票执行。验收：允许名单账号评论 `@agent 请把 README 第一行改成 X`
→ 60s 内出 Ticket → worker 在独立 worktree 改文件 → 回评论说明结果。

**M2 · 交付链路（2–3 天）**
PR 创建、commit-statuses 轮询、review comment 作为 Channel。验收：一票开一个 PR；
CI 结果回来自动回评论；人工 review 意见能唤醒 worker。

**M3 · 收敛与硬化（2 天）**
新 issue 入口、准入表、closed 补扫、限流退避、测试补齐、文档增补（docs/001、docs/008）。

合计 **7–10 个工作日**（不含评审与 CNB 侧权限协调）。

### 进度（2026-11-29）

| 里程碑 | 状态 |
|---|---|
| M1 最小闭环 | **已完成并实测**：评论 @ → 票 → 独立目录改文件 → 回评论（issue #1） |
| M2 交付链路 | **完成**：worker 推分支 + 开 PR + review 评论唤醒已实测（issue #6 → PR #7，issue #8 → PR #9）；默认分支 CI（`observeCi` 行）与合并请求自己的 CI 都已接入 |
| M3 收敛与硬化 | **完成**：新 Issue 入口、准入表（5 行）、合并/关闭收尾、关闭 Issue 补扫、单条失败隔离、翻页、退避与 `failuresBeforeError`、合并请求 CI 回评论、测试补齐 |

## 11. 测试策略

**单元（不碰网络）**：用实测 JSON 做 fixture
- 活动归一化：commented / opened / 机器人 / 无正文
- mention 解析：`@a.b(名称)`、`@a.b`、`@a.bc` 不误命中、多 mention
- 游标：首轮基线、latest 返回空、乱序
- Channel 幂等：同 payload 两次 → 一次发送

**集成（打真实仓库，手动，CI 里 skip）**：建 issue → 评论 → 断言 Trigger；发评论 → 断言可读回。
用现有 issue #1 当沙盒。

## 12. 风险与备选

| 风险 | 影响 | 应对 |
|---|---|---|
| 个人令牌 = 行为挂你名下 | 团队看到"刘洪青"在评论/开 PR | 上线前换 RobotUser |
| 速率限制未知 | 60s 轮询 + N 次活动请求可能限流 | M1 埋日志统计每轮请求数；必要时降到 120s |
| 评论不保留 HTML 注释 | 幂等 marker 失效 | §6 的 fallback |
| 分支保护 / CODEOWNERS | 可能无法直推或开 PR | 上线前确认；必要时 fork + PR |
| API 演进 | 私库 spec 1.0，字段可能变 | 全部用 zod 宽松解析（照 github.ts） |

**备选方案（不写 Source）**
1. **CNB 只当执行环境**：活从 GitHub/钉钉来，prepare 里从 CNB clone —— 0 行新代码，今天可用
2. **流水线当入口**：需要加一个"外部建票"的管理 API 路由（小改造，但绕开授权模型，不推荐）

## 13. 待确认（需要你或 CNB 管理员回答）

1. RobotUser（助手用户）怎么创建、能否被 @、用户名规则
2. 私库 API 速率限制（有没有配额页）
3. 评论是否原样保留 Markdown/HTML（决定幂等 marker 方案）
4. 目标仓库分支保护：允许机器人直推 agent/* 并开 PR 吗
5. 是否接受 60s 轮询延迟；CNB 侧若有 webhook 隐藏能力可降到秒级

## 14. 附：实测样例

活动流响应（已脱敏）：

```json
[{ "id": "2126542629994364928", "type": "commented",
   "actor": { "username": "hongqing.liu", "nickname": "刘洪青", "is_npc": false },
   "actor_access_role": "Owner",
   "payload": { "comment_id": "2126542629994364928",
                "body": "@hongqing.liu(刘洪青) hello，这是联调评论",
                "author": { "username": "hongqing.liu", "is_npc": false } },
   "submitted_at": "2026-11-28T05:04:06Z" },
  { "id": "2126542586117750784", "type": "opened", "actor": {...}, "payload": "" }]
```

增量请求：

```sh
GET /{repo}/-/issues/1/activities/latest/2126542586117750784
→ 200 [{"id":"2126542629994364928","type":"commented",...}]

GET /{repo}/-/issues/1/activities/latest/0
→ 400 {"errcode":2000007,"errmsg":"参数 id 必须大于零"}
```

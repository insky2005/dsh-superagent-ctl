# 对原始代码库的破坏性评估（CNB Source）

> 对象：`.submodule/dsh-superagent-prototype`（上游 `8c32a9d`，根仓库 submodule）
> 本地分支：`feat/cnb-source`（已建，当前无改动）
> 结论先行：**新增 Source 属于"增量扩展"，上游行为零变更；真正需要动的公共代码约 60 行 / 8 个文件，
> 全部是"加字段、加分支、加条目"，没有删除、没有重命名、没有语义变更。**
> 唯一中风险点是 `src/app/setup.ts`（启动关键路径）。

## 1. 先分清：我们到底改过什么

| 我们做过的事 | 位置 | 对上游的 diff |
|---|---|---|
| 隔离安装（DSH_HOME、profile、端口） | 工作区 `.sa/`、NaN/.dsh` 之外 | **0** |
| `sa` 运行脚本 | 工作区根目录 `./bin/dsadev` | **0**（不在仓库里） |
| Qoder CN 插件 | profile 的 `node_modules`（符号链接到 toolchain） | **0**（没有写进源码树） |
| 模型凭据 / secrets | `.sa/secrets.env`、钥匙串 | **0** |
| **CNB Source** | `.submodule/dsh-superagent-prototype`（本次） | 见 §3 |

也就是说：到目前为止，**上游仓库一个字节都没被改过**；仓库工作区是干净的（`git status` 0 改动）。

## 2. 这个仓库的扩展机制本来就为"新增 Source"设计

好消息（决定了破坏性上限）：

- 每个 Source 是**自己独立的插件入口**：`export const name` / `inject` / `apply`，
  在 `apply` 里 `ctx.orchestrator.sources.register(kind)` 自注册
  （见 `src/sources/github.ts:111-124`、`src/sources/feishu.ts:131-136`）。
  **没有需要修改的 kind 注册表**，`registry.ts` 一行都不用动。
- 面板 Sources 卡片是**从 `kind.fields` 生成**的（`src/app/views/sources.ts` 只读 `kind?.title`、`form`），
  客户端没有按 kind 硬编码的分支 → 加 kind 不需要改 UI。
- 准入表 / 允许名单 / 变量登记都走 `kind` 的声明式字段 → 不改引擎。
- 官方还提供了 cookbook（`docs/008`）专门写这件事 —— 说明这是**受支持的扩展点**，不是打补丁。

## 3. 逐文件影响表

### 3.1 纯新增（对上游 0 风险）

| 文件 | 说明 |
|---|---|
| `src/sources/cnb.ts` | SourceKind 定义 + 插件入口（`apply` 自注册） |
| `src/sources/cnb-read.ts` | 轮询、游标、增量 |
| `src/sources/cnb-trigger.ts` | activity → Trigger、mention 解析 |
| `src/sources/cnb-channel.ts` | 发评论、幂等 |
| `tests/cnb.spec.ts` | 单测（fixture 用真实响应） |

### 3.2 改动既有文件（增量式）

| 文件 | 改什么 | 行数 | 风险 | 为什么必须动 |
|---|---|---|---|---|
| `tsdown.config.ts` | entry 加 `cnb-watch` | +1 | 无 | 打包入口 |
| `package.json` | exports 加 `./cnb-watch` | +1 | 无 | 外部可解析 |
| `cordis.patch.yml`（bundle） | insert 一项，`disabled: true` | +4 | 无 | 默认关闭，装了也不生效 |
| `src/kv.ts` | 加 `cnb: { since, cursor }` 命名空间 | +6 | 无 | 游标持久化（新键前缀，不碰旧键） |
| `src/setup.ts` | 加 3~4 条错误码文案 | +4 | 无 | 面板要显示 cnb 的 setup 问题 |
| `src/deployment.ts` | 加 `CnbBot` schema、`resolveCnb()`、`Deployment.cnb?`、`SETUP_FIELDS.cnb` | ~+30 | 低 | 部署校验与账号事实 |
| `src/app/setup.ts` | 在 resolve 链里加 cnb 分支（未配置时返回 `undefined`） | ~+8 | **中** | 启动路径，写错会起不来 |
| `docs/007、docs/008` | 模块表 / 测试表 / 新增一节 | +10 | 无 | `tests/docs.spec.ts` 会校验索引完整性，不补就红 |

合计：**修改既有代码 ≈ 60 行，跨 8 个文件；新增代码 ≈ 720 行 + 200 行测试。**

### 3.3 明确"不改"的东西

- `src/sources/registry.ts`、`src/core/*`（引擎/授权/工单状态机）、`src/executor/*`、`src/app/views/*`
- `src/client/*`（面板前端）
- 现有 `github` / `feishu` 的 Source 实现，一个字都不动

## 4. 破坏性判定（三个层次）

### 4.1 对"已部署的实例"（包括你现在这个 GitHub 实例）

**无影响。** 依据：

1. 新插件在 bundle 里 `disabled: true`，不启用就不加载；
2. `Deployment.cnb` 是**可选字段**，`resolveCnb` 未配置时返回 `undefined`（照抄 `resolveFeishuBot` 的模式）；
3. 新增 KV 命名空间用新前缀，不迁移、不覆盖旧键；
4. 既有 setup 校验顺序不变（github 仍是必填，cnb 缺席不报错）。

唯一可能"出事"的是 `src/app/setup.ts` 里那个分支：如果写成"cnb 未配置就抛错"，现有实例会起不来。
**验收标准**：不启用 cnb 时，`./bin/dsadev status` 仍然返回 3（等配置）/0（正常），行为与今天完全一致。

### 4.2 对"从上游升级"

改动集中在 3 个"上游也可能改"的文件：`tsdown.config.ts`、`package.json`、`cordis.patch.yml`。
都是单行/单块追加 → 升级时 `git rebase origin/main` 冲突概率低，且冲突点一眼可见（同一行插入）。
`deployment.ts` / `setup.ts` 的改动与上游逻辑正交（新增分支 + 可选字段），冲突可手工解决。

### 4.3 对"代码库的语义完整性"

- 不引入新概念（Source/Thread/Trigger/Channel 全部沿用），符合 `docs/000` 的"few concepts"原则；
- 不绕过授权模型（走 Gate + Policy + Mandate）；
- 不新增全局配置（全部落在 source 的 config schema 里）；
- 文档同步更新（007/008 索引），`tests/docs.spec.ts` 保持绿。

## 5. 一个更保守的替代（如果坚持"上游 0 改动"）

把 CNB Source 做成**仓库外的独立插件包**（`dsh-plugin-cnb`），用 `dsh plugin add link:` 挂进 profile。
代价与前提：

| 项 | 现状 |
|---|---|
| `SourceKind` 类型 | ❌ 未从包入口导出（`package.json exports` 只有 `.` / `./client` / `./github-watch` / `./feishu-watch`） |
| `sourceContext`（构造 SourceContext） | ❌ 未导出（在 `src/sources/host.ts`） |
| 部署校验（setup） | ⚠️ 无第三方扩展点，只能自己在 `apply` 里校验并报 health |

**结论**：走这条路需要上游先补 2 行导出（`export type { SourceKind }` + `export { sourceContext }`），
本质上还是改上游——只是把 60 行缩减到 2 行。而且拿不到 `SETUP_FIELDS` 的面板字段联动。
**不推荐**，除非以后要多个外部 Source 插件共存。

## 6. 验证协议（改完之后按这个顺序跑）

1. `pnpm check`（= typecheck + test + build）全绿 —— 这是仓库自带的门禁
2. `git diff --stat origin/main` 复核改动面，确认只有 §3 列出的文件
3. **回归**：把 `.sa` 实例的 `link:` 指向该分支 → `./bin/dsadev restart` →
   - `./bin/dsadev status` 与今天一致（GitHub 仍 ready，无 cnb 相关报错）
   - 面板 Superagent → Sources 只剩 GitHub 一张卡
   - 现有 issue #2 的 Ticket 历史不受影响
4. **启用**：profile 的 `cordis.patch.yml` 加 `disabled: false` → 重启 → Sources 出现 CNB 卡片 →
   填仓库 + agentUsername + token → setup 通过
5. **升级演练**：`git fetch origin && git rebase origin/main`，记录冲突数（目标：≤ 3 处，均为单行）

## 7. 结论

| 问题 | 答案 |
|---|---|
| 会破坏现有 GitHub 实例吗 | **不会**（默认 disabled + 可选字段 + 新 KV 前缀） |
| 会改上游多少既有代码 | **约 60 行 / 8 文件**，全部增量 |
| 最危险的地方 | `src/app/setup.ts` 的启动分支（有明确验收标准） |
| 升级会不会很难 | 冲突面小且可预期；`rebase` 成本低 |
| 我们此前的工作有没有污染上游 | **没有**：`sa` 脚本、Qoder 插件、凭据全在仓库之外，`git status` 干净 |

## 8. M1 第一步实测结果（2026-11-28）

代码已落地并跑通门禁。实际改动面比方案里预估的**多一个文件**，原因值得记下来。

### 8.1 实际改动面

```
$ git status --porcelain
 M cordis.patch.yml
 M docs/007-architecture.md
 M package.json
 M src/kv.ts
 M tests/bundle-patch.spec.ts
 M tsdown.config.ts
?? src/sources/cnb-read.ts
?? src/sources/cnb.ts

$ git diff --stat
 cordis.patch.yml           | 4 ++++
 docs/007-architecture.md   | 2 ++
 package.json               | 1 +
 src/kv.ts                  | 2 ++
 tests/bundle-patch.spec.ts | 4 ++--
 tsdown.config.ts           | 2 +-
 6 files changed, 12 insertions(+), 3 deletions(-)

新增代码：src/sources/cnb.ts (88 行) + src/sources/cnb-read.ts (40 行)
```

### 8.2 计划外的那个文件：`tests/bundle-patch.spec.ts`

`pnpm check` 第一次跑时**只有这一个测试红**：

```
FAIL tests/bundle-patch.spec.ts > defines the worker preset ...
AssertionError: expected [ 'dsh-superagent', …(5) ] to deeply equal [ 'dsh-superagent', …(4) ]
+   "dsh-superagent-cnb",
```

它断言 bundle patch 里的**行 id 列表和顺序**。加一个 Source 必须同步改这个期望值。

这不是坏事，反而证明：**上游用测试锁住了 bundle 的插件清单**，任何"顺手加一行"都会被门禁发现。
补上之后：`1197 个测试全绿`。

### 8.3 门禁结果

```
$ pnpm check          # typecheck + test + build
tsc --noEmit          ✓ 无错误
vitest run            ✓ 1197 passed (59 files)
tsdown                ✓ lib/cnb-watch.js (8.64 kB) + lib/cnb-watch.d.ts
```

### 8.4 不启用时对上游零影响（已用配置树验证）

```
$ dsh --profile superagent --dump-config | grep -A2 dsh-superagent-cnb
- id: dsh-superagent-cnb
  name: dsh-superagent/cnb-watch
  disabled: false        ← 这是我们 profile 里主动打开的；bundle 默认是 disabled: true
```

bundle 里默认 `disabled: true`，所以任何**从上游安装的人**不会因为这次改动多出任何行为；
只有显式在 profile 打开才会加载。

### 8.5 新增的运行期依赖（在仓库之外）

为了让 Source 的 `cli` 字段有东西可指，生成了 `.sa/bin/cnb-agent`（600，不在 git 里）：

```sh
# 用法：cnb-agent <METHOD> <path> [json body]
# 令牌从 .sa/cnb.token 读取，不经过环境变量
```

实测三条：`GET /{repo}` 200、`GET /issues/1/activities` 200、错误路径 exit 22（`--fail-with-body`）。

### 8.6 当前能力边界（M1 第一步）

已有：配置 schema、面板卡片字段、Policy 分区、准入表行、执行变量、健康条目、轮询骨架（只读仓库信息）。

没有（下一步）：活动流读取、`@` 解析 → Trigger、Channel 回评论、`threadContext`、`find`。
所以现在即使有人在 Issue 里 @ 智能体，也**还不会建票** —— 卡片和健康是通的，业务链路还没接。

# Qoder CLI 路径的「模型分级」为什么总是 Auto

> **已停用**：qoder 相关命令已从 `dshsactl` / Makefile 移除（插件尚不成熟），本文只保留调研记录。

> 结论：`@yeeeck/dsh-connect-qoder` 走的是 Qoder 的 CLI/agent 请求形态，**服务端按 auto 路由记账**，
> 插件里传的 `model_config.key` 不会改变这一点。实测于 2026-11-28。

## 观察到的差异

| 时间 | 客户端 | 操作 | 模型分级 | Credits |
|---|---|---|---|---|
| 11-27 17:57 | Qoder（IDE） | 智能体 | **DeepSeek-Flash** | 6.89 |
| 11-27 18:00 | Qoder（IDE） | 智能体 | **DeepSeek-Flash** | 3.24 |
| 11-28 14:29 | **Qoder CLI** | 智能体 | **Auto** | 0.13 / 0.23 |
| 11-28 14:43（实验） | **Qoder CLI** | 智能体 | **Auto** | 0.05 / 0.28 / 0.37 / 0.07 |

同一个账号、同一个「智能体」操作，只有客户端不同：IDE 显示具体模型，CLI 显示 Auto；credits 差 1~2 个数量级。

## 插件发出去的请求长什么样

`lib/index.js` 里硬编码：

```js
model_config: { key: model, source: "system", is_reasoning: ... },
business:     { product: "cli", type: "agent", version: "1.0.0" },
session_type: "qodercli",
agent_id: "agent_common",
task_id: "common",
```

- `客户端 = Qoder CLI` ← `business.product` + `session_type`
- `模型分级 = Auto` ← 怀疑 `model_config.source: "system"`

## 实验：把 source 改成 user

备份后改一处：

```js
model_config: { key: "DeepSeek-Flash", source: "user" }   // 原来是 "system"
```

重启、发一条极小需求（"只回复 ok，不要改任何文件"），产生 **4 次**模型调用（轮询 1 次评估 + worker 3 次）。

用量面板结果：**4 条全部仍是 `Qoder CLI / Auto`**。

→ `source` 不是根因。**Qoder 的 CLI/agent 路径由服务端决定路由，客户端指定的模型名不生效。**

## 对 dsh-superagent 的影响

| 影响 | 说明 |
|---|---|
| 实际模型不可控 | 配置写 `DeepSeek-Flash`，实际由 Qoder 的 Auto 选 |
| 质量不可预测 | superagent 的评估与改代码质量强依赖模型 |
| 成本很低 | 0.05~0.37 credits/次，比 IDE 指定模型便宜 1~2 个数量级 |
| 但够用 | 实测用 Auto 完成了「改 README 标题 → 提交 → 开 PR → 回评论」全链路 |

## 三条可选策略

| 策略 | eval.model | executor.model | 适合 |
|---|---|---|---|
| A. 全用 DeepSeek 官方 | deepseek-official | deepseek-official | 质量可预测，成本按 token 计 |
| B. 全用 Qoder（现状） | qoder-cn | qoder-cn | 便宜，但实际是 Auto，质量不定 |
| **C. 混合** | qoder-cn（便宜） | deepseek-official（稳） | **评估省钱、干活要稳**，推荐 |

## 复现与回滚

```sh
# 备份
cp lib/index.js ~/qoder-index.js.bak
# 打补丁
sed -i '' 's/source: "system"/source: "user"/' lib/index.js
# 回滚
cp ~/qoder-index.js.bak lib/index.js
```

仓库内备份位置：`.sa/backup/qoder-index.js.orig`（已回滚，与当前文件一致）。

## 还可以做的验证

1. 向插件作者提 issue，问 `model_config.source` 与 `business.type` 的语义，以及能否让 CLI 请求指定模型；
2. 抓一次 SSE 响应的 `llm_model_result`，看是否带实际模型名（插件本身不解析它）；
3. 拿同一段 prompt 分别用 IDE 和插件跑，比较输出质量与 credits。

---

# 追加（2026-11-28 15:04）：协议层证据 —— 服务端确实回 auto

## 实验：在插件里埋两层探针

探针一：请求侧，记录即将发出的模型 key

```js
// 在 const request = { model: resolveUpstreamKey?.(displayModel) ?? body.model } 之前
__probeAppend(log, JSON.stringify({ displayModel, catalogId, catalogKey, resolved, bodyModel }))
```

4 次调用的结果全部相同：

```json
{"displayModel":"DeepSeek-Flash","catalogId":"DeepSeek-Flash",
 "catalogKey":"dfmodel","resolved":"dfmodel","bodyModel":"DeepSeek-Flash"}
```

→ **插件映射是对的，发出去的就是 `dfmodel`。**

探针二：响应侧，记录每响应前 3 帧原始 SSE

```js
if (__probeFrames < 3) { __probeAppend(rawLog, payload.slice(0, 900)) }
```

响应帧（节选）：

```json
{"body":"{\"choices\":[...],\"id\":\"chatcmpl-...\",\"model\":\"auto\",\"object\":\"chat.completion.chunk\"}"}
```

全文里出现的 model 值集合：`{'auto'}`

## 结论

| 位置 | 值 |
|---|---|
| DSH 配置 | `qoder-cn / DeepSeek-Flash` |
| 目录映射 | `DeepSeek-Flash → dfmodel`（priceFactor 0.1） |
| 插件发出 | `dfmodel` |
| **服务端返回** | **`auto`** |

**Qoder 的 CLI/agent 通道（`session_type: "qodercli"`、`business.type: "agent"`、`agent_id: "agent_common"`）
在服务端强制 auto 路由，客户端传的 `model_config.key` 不生效。**

所以：
- 不是插件 bug（它照做了）；
- 不是 `model_config.source` 的问题（上一轮实验已排除）；
- 无法通过配置让 CLI 通道跑指定模型。

## 对模型策略的影响

`priceFactor`：Auto 0.3，DeepSeek-Flash 0.1 → **走 CLI 通道等于按 3 倍单价买一个不确定的模型**。

三条路：

| 策略 | eval.model | executor.model | 说明 |
|---|---|---|---|
| A 全 DeepSeek 官方 | deepseek-official | deepseek-official | 可预测，按 token 计费 |
| B 全 Qoder CLI（现状） | qoder-cn | qoder-cn | 便宜但实际是 auto，3 倍单价 |
| C 混合 | qoder-cn | deepseek-official | 评估省钱、干活稳 |

## 想继续用 Qoder 的模型，只剩两条待验证的路

1. **换请求形态**：把 `business.type` 从 `"agent"` 改成 `"chat"`（或改 `task_id`）看服务端是否按 key 服务 —— 属于协议逆推，不稳定，Qoder 侧一改就失效；
2. **等插件支持**：向作者提 issue，问 CLI 通道能否指定模型（当前 0.8.0 不能）。

## 探针已回滚

`.sa/backup/qoder-index.js.orig` 已还原，`probe` 标记 0 处；证据日志保留：
- `.sa/qoder-wire.log`（请求侧）
- `.sa/qoder-raw.log`（响应侧）

---

# 追加（15:20）：把 modelKey 签进 COSY 元数据 —— 仍然 auto

## 这次的线索来源

在 Qoder CLI 自己的二进制里扫到（`qoderclicn-1.1.100`）：

```js
.withWasmInferSigningMeta({ modelKey: i.model_config.key, ... })
operation("inference.remoteChat.stream").endpoint(...).post("/")
```

也就是说 **CLI 会把 modelKey 放进「签名元数据」**，而插件的 COSY `info` 里只有
`uid / security_oauth_token / name / aid / email`，没有模型。

## 实验

给插件的签名函数加参数，把模型 key 塞进被签名的 info：

```js
function authHeaders(body, url, credential, modelKey) {
  const infoB64 = aesEncryptCBCBase64(JSON.stringify({
    uid, security_oauth_token, name,
    model_key: modelKey ?? "",   // 两个名字都放，赌字段名
    modelKey: modelKey ?? "",
    aid, email
  }), aesKey)
}
```

补丁时间 15:19:18，服务重启 15:19:45（补丁已加载），请求 3 帧响应的 model 全是 `auto`。

## 结论：六种假设全部排除

| # | 假设 | 做法 | 结果 |
|---|---|---|---|
| 1 | DSH 模型配置错 | 查 settings / profile / 目录 | ❌ 三处都对 |
| 2 | 插件漏了 id→key 映射 | 埋探针看发出的 key | ❌ 发的是 `dfmodel` |
| 3 | `model_config.source` 必须是 user | 改成 user | ❌ 仍 auto |
| 4 | 网关读顶层 `model` | 加 `model: dfmodel` | ❌ 仍 auto |
| 5 | 网关读顶层 `key` | 加 `key: dfmodel` | ❌ 仍 auto |
| 6 | 模型要签进 COSY 元数据 | 加 `model_key` / `modelKey` 到 info | ❌ 仍 auto |

补充事实：目录里 `dfmodel` 的 `source` 也是 `"system"`（与 auto 相同），
所以 "按 (key, source) 配对" 的说法也不成立。

## 真正的差异：两套不同的传输协议

| | 插件（IDE 协议） | Qoder CLI（1.1.100） |
|---|---|---|
| 端点 | `/algo/api/v2/service/pro/sse/agent_chat_generation?AgentId=agent_common` | `inference.remoteChat.stream` + `POST /` |
| 签名 | COSY 1.1.38，md5(payload + cosyKey + ts + body + path) | `withWasmInferSigningMeta({ modelKey })` |
| 模型选择 | 无（服务端 auto） | 有（签进元数据） |

**结论：插件实现的是 IDE 那条协议，那条协议在服务端就是 auto 路由。要让 CLI 通道选模型，
必须把传输层整体换成 CLI 的新端点 + WASM 签名元数据——这是重写传输，不是改配置。**

## 建议（停止折腾接入层）

1. **superagent 改用 `deepseek-official`**：质量可预测、按 token 计费，你有现成 key；
2. **Qoder 留给 IDE 手动用**：那里能真正选 DeepSeek-Flash，按 0.1x 计费；
3. 若仍想用 Qoder 跑 agent：接受 Auto（0.3x），它是能用的，只是模型不可控；
4. 想要真正解决，只剩两条：给插件作者提 issue（附本文的实验数据），或等 Qoder CLI 的
   协议被社区逆向出来。

## 环境已还原

- `lib/index.js` 已用 `.sa/backup/qoder-index.js.orig` 覆盖（探针与补丁全部移除），
  下次重启即回到官方 0.8.0 行为；
- 证据日志保留：`.sa/qoder-wire.log`、`.sa/qoder-raw.log`、`.sa/qoder-modellist.raw`。

---

# 追加（15:4x）：换用 @dmh2002/dsh-connect-qoder 1.27.1

## 为什么换

yeeeck 0.8.0 走的是 **IDE 协议**（`agent_chat_generation` + COSY 1.1.38），服务端对该协议的请求
一律 auto 路由（6 次实验已排除所有客户端因素，见上文）。dmh2002 版是另一套实现：

| | yeeeck 0.8.0 | dmh2002 1.27.1 |
|---|---|---|
| 认证 | 桌面登录凭据 | **PAT**（`pt-…`）→ JobToken 交换 |
| 模型列表 | 含 `Auto` | **不含 auto**，模型名带倍率 |
| 模型 id | 显示名（DeepSeek-Flash） | **上游 key**（`dfmodel`） |
| 额外能力 | — | 账号池 / 每日签到 / 积分读数 / doctor |

## 装法与配置

```sh
cd .sa/dsh-home/profiles/superagent
pnpm add @dmh2002/dsh-connect-qoder
```

`cordis.patch.yml`：

```yaml
- id: llm-qoder
  name: "@yeeeck/dsh-connect-qoder"
  disabled: true          # 旧版停用，配置保留便于回滚
  config: { ... }

- id: dsh-connect-qoder
  name: "@dmh2002/dsh-connect-qoder"   # provider: qoder / qoder-global
```

PAT 走「设置 → Qoder → 国内版 → 添加 PAT」，或环境变量 `QODERCN_PERSONAL_ACCESS_TOKEN`。

## 现在的模型清单（真实 key + 倍率）

```text
qmodel_latest  Qwen4-Max · x0.40        dmodel  DeepSeek-V4-Pro · x0.50
qmodel_38max   Qwen3.8-Max · x0.50      dfmodel DeepSeek-Flash · x0.10  ← 当前默认
qfmodel        Qwen3.8-Flash · x0.10    gmodel_latest GLM-5.4 · x0.80
...（共 13 个，auto 不在列）
```

默认模型：`qoder / dfmodel`（DeepSeek-Flash，x0.10）。

## 用量在小程序里看不到，但**确实在扣**

实验：一次评估调用（发一条极小评论触发）前后读插件自己的积分读数：

```text
调用前 creditsTotal: 2788
调用后 creditsTotal: 2787     ← 扣了 1
```

结论：

- **计费正常**，只是 Qoder 控制台那份「客户端 = Qoder CLI / Qoder」的用量明细里看不到
  —— 本插件走 PAT→JobToken，属于 API/令牌流量，与 IDE/CLI 客户端的用量不是同一张表；
- 想看用量用插件自己的入口：**设置 → Qoder → 积分读数**，或命令行
  ```sh
  DSH_HOME=.sa/dsh-home node node_modules/@dmh2002/dsh-connect-qoder/lib/bin.js status --region cn --json
  ```

## 副作用提醒

- 旧插件禁用后，`agent-default-model` 里指向 `qoder-cn` 的 provider 已失效；默认模型现在是
  `qoder/dfmodel`（插件注册的 provider 是 `qoder`）；
- 两个插件可以共存（provider id 不同），但模型选择器会出现两组 Qoder 条目，所以旧的保持
  `disabled: true`。

---

# 追加（16:4x）：用 MITM 抓真实 CLI 请求 —— 仍然 auto，最后一格是凭证身份

## 方法

本地 MITM 代理（自签 CA + CONNECT 中间人），让 Qoder CLI 走代理，抓明文请求：

```sh
HTTPS_PROXY=http://127.0.0.1:8899 NODE_EXTRA_CA_CERTS=.sa/mitm/ca.pem \
  qoderclicn -p -m DeepSeek-Flash "say ok"
```

抓到 31 个请求，含聊天请求 170KB body。COSY 的 body 是「自定义字母表 base64 + 三等分重排」，
字母表是固定字符串（插件源码里有），所以**可以解码**：

```text
_d oRTgHZBKcGVjlvpC,@aFSx#DPuNJme&i*MzLOEn)sUrthbf%Y^w.(kIQyXqWA!   （64 字符）
```

解码结果存于 `.sa/mitm/cli-body.json`。

## CLI 与插件的差异（逐项试过，全部无效）

| # | 试的东西 | 结果 |
|---|---|---|
| 1 | `model_config.key = dfmodel` | auto |
| 2 | `model_config.source = user` | auto |
| 3 | 顶层 `model` / `key` | auto |
| 4 | 把 modelKey 签进 COSY 元数据 | auto |
| 5 | 换 dmh2002 插件（PAT 认证） | auto |
| 6 | `X-Qoder-Model` 头（显示名 / key） | auto |
| 7 | CLI 全部头（region/scene/business/org/machine/UA）+ `cosy-version 1.1.100` | auto |
| 8 | CLI body 字段（`session_type:qoderclicn`、`business.model_key`、`model_config.display_name/format/max_input_tokens`） | auto |
| 9 | `aliyun_user_type: ""` | auto（此前一次"成功"实为该请求未产生响应帧） |

## 剩下唯一的差异：凭证身份

| | CLI | 插件 |
|---|---|---|
| 令牌 | 设备登录会话换来的 jobToken | **PAT → jobToken** |
| 机器头 | machinecode / machinetoken / machinetype / machineos / machinehostname | 部分缺失 |
| `cosy-user` | 登录账号 uid | PAT 账号 uid |

推断：**网关对 PAT 会话强制 auto 路由**，对设备登录会话才允许指定模型。
这也解释了为什么 yeeeck 版（用的也是交换令牌）同样是 auto。

## 响应的 `model` 字段怎么读

| 请求方 | 响应里的 `model` |
|---|---|
| 真实 CLI（-m 生效） | **没有该字段** |
| 我们的插件 | `"model":"auto"` |

所以「响应里有没有 `model` 字段」可以作为是否被 auto 路由的判据 —— 但要注意
**必须确认真的收到了响应帧**，否则空结果会被误读成"成功"（我踩过这个坑）。

## 结论与建议

- 客户端能改的都改完了，**PAT 通道拿不到指定模型**；
- 要指定模型，目前只有两条路：
  1. 用 **Qoder IDE / CLI**（设备登录）直接干活；
  2. 给插件作者提 issue：附上 `.sa/mitm/cli-body.json` 与本文的对照表，问「PAT 会话能否指定模型」；
- superagent 要稳，建议改用 **deepseek-official**。

## 环境已还原

插件 `host-heartbeat` 已与官方包逐字节一致；`.sa/qoder2-headers.json` 已删除。
证据保留：`.sa/mitm/capture.jsonl`（31 请求头）、`.sa/mitm/cli-body.json`（解码 body）、
`.sa/mitm/chat-body-*.bin`（原始 body）。

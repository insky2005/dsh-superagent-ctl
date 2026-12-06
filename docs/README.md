# 文档索引

本仓库的文档分四层：上游设计文档、使用指南、方案设计、运维手册。

## 上游设计文档（源码 submodule 内）

这些文档随 bundle 一起演进，路径在 `.submodule/dsh-superagent-prototype/docs/`：

| 文档 | 内容 |
|---|---|
| [000 哲学](../.submodule/dsh-superagent-prototype/docs/000-philosophy.md) | 产品定位与设计原则 |
| [001 领域模型](../.submodule/dsh-superagent-prototype/docs/001-domain.md) | Thread / Ticket / Session |
| [002 授权](../.submodule/dsh-superagent-prototype/docs/002-authorization.md) | Policy 与准入 |
| [003 执行](../.submodule/dsh-superagent-prototype/docs/003-execution.md) | Executor 与工作目录 |
| [004 提示词](../.submodule/dsh-superagent-prototype/docs/004-prompts.md) | 角色 prompt 的组织 |
| [005 面板](../.submodule/dsh-superagent-prototype/docs/005-panel.md) | Web 面板结构 |
| [006 部署](../.submodule/dsh-superagent-prototype/docs/006-deployment.md) | 安装、配置、升级、排障 |
| [007 架构](../.submodule/dsh-superagent-prototype/docs/007-architecture.md) | 模块与数据流 |
| [008 Cookbook](../.submodule/dsh-superagent-prototype/docs/008-cookbook.md) | 常见改法与配方 |

## 使用指南（`guides/`）

- [CNB Source 配置](guides/cnb-setup.md)：CNB 令牌、`cnb-api`、Policy、验证清单
- [钉钉 Source 快速开始](guides/dingtalk-quickstart.md)：扫码建应用、Stream 模式、话题

## 方案设计（`design/`）

- [行为矩阵](design/behavior-matrix.md)：准入 × 评估接单模式
- [工作流](design/workflow.md)：从消息到工单的整体流程
- CNB Source：[方案](design/cnb-source/plan.md) · [影响评估](design/cnb-source/impact.md)
- 钉钉 Source：[方案](design/dingtalk-source/plan.md) · [连接器分析](design/dingtalk-source/connector-analysis.md) · [Observer 方案](design/dingtalk-source/observer-option.md)

## 运维手册（`ops/`）

- [本地运行与隔离](ops/quickstart.md)：`sa` 命令、目录、端口、凭据
- [Windows（WSL2）安装与运行](ops/windows.md)：install.ps1、Node/pnpm/tmux 准备、面板访问、开机自启、排障
- [Docker 部署](ops/docker.md)：镜像预安装、ENV 配置、init 幂等判断、数据卷
- [产品站与 GitHub Pages](ops/site.md)：`site/` 结构、本地预览、`make site-publish`、自定义域名
- 安装 / 升级 / 回滚：见根 [README](../README.md) 与 `sa help`

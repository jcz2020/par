# PAR 架构决策档案 (DECISIONS)

**目的**: 记录影响公共 API、类型设计、模块结构、ROADMAP scope 的重大决策。每条决策含背景、理由、§11 R1 标注、escalation trigger、回退方式。防止未来重复讨论已决事项。

**关联**: [STRATEGY.md](STRATEGY.md) §11 开发原则 | v0.9-ROADMAP.md（内部文档）

---

## 决策索引

| 日期 | # | 决策 | 性质 | §11 R1 标注 |
|---|---|---|---|---|
| 2026-07-29 | 1 | 拒绝 Plan 一等公民提案（按提案形状） | API 级 + 架构级 | 架构正确 |
| 2026-07-29 | 2 | 拒绝 Mode 一等公民提案，增强 Skill 替代 | API 级 + 架构级 | 架构正确 |
| 2026-07-29 | 3 | 接受 P2：暴露 `memory_object` 的 `last_used_at` / `usage_count` | API 级 | 架构正确 |
| 2026-07-29 | 4 | 拒绝 P3：`memory_object.t` 的 `scope` 字段已存在 | 事实纠正 | 不适用 |
| 2026-08-09 | 5 | 取消 Plan/Goal spike（v0.9 Track D）：调研已充分，SDK 不做产品概念 | 范围级 | 架构正确 |
| 2026-10-21 | 6 | 三层边界判据：PAR / par-code / 独立能力项目 | 战略级 | 架构正确 |
| 2026-11-02 | 7 | 持久化执行语义：at-least-once + 显式恢复 + 原子控制流节点 | API 级 + 架构级 | 架构正确 |
| 2026-11-03 | 8 | 持久化 invoke：批次检查点 + 显式恢复 + 运行名由调用方给 | API 级 + 架构级 | 架构正确（3 处 R2 妥协） |
| 2026-11-03 | 9 | 注入的 event_bus 与内部持久化总线组合而非二选一 | API 级 | 架构正确 |
| 2026-11-03 | 10 | 上下文窗口未知即跳过主动压缩；截断/请求边界统一修复 tool pair | API 级 + 架构级 | 架构正确（1 处 R2 妥协） |
| 2026-11-03 | 11 | 分支会话/会话枚举/工具分层的 API 形状 | API 级 + 架构级 | 架构正确 |
| 2026-11-04 | 12 | invoke 检查点 schema v2：重放 workspace/appendix/skills | API 级 + 架构级 | 架构正确 |
| 2026-11-09 | 13 | durable invoke 的跨 runtime 所有权（租约） | API 级 + 架构级 | 架构正确 |
| 2026-11-09 | 14 | 审批挂起与崩溃恢复合流（一个恢复入口） | API 级 + 架构级 | 架构正确 |
| 2026-11-09 | 15 | 可取消阻塞读：机制已验证，传输层重写推迟到 v0.17 | 范围级 | **范围妥协** |
| 2026-11-28 | 20 | 对话持久化改为逐消息行（增量写入 + 压缩安全的前缀 diff） | 架构级 | 架构正确 |
| 2026-12-01 | 21 | 对话历史搜索升格为一等公民（FTS5 + typed API） | API 级 + 架构级 | 架构正确（4 处 R2 妥协） |
| 2026-12-13 | 22 | 工具结果事件携带引用，全文按需查找 | API 级 + 架构级 | 架构正确（2 处 R2 妥协） |
| 2026-12-13 | 23 | Provider 请求头分层：静态 provider 头 + per-invoke 上下文 | API 级 + 架构级 | 架构正确（2 处 R2 妥协） |
| 2026-12-14 | 24 | durable invoke 的孤儿治理面（元数据/inspect/restore/原子 discard/保留式取消） | API 级 + 架构级 | 架构正确（2 处 R2 妥协） |

---

## #1: 拒绝 Plan 一等公民提案

**日期**: 2026-07-29
**触发**: 下游编码 agent 集成反馈
**调研**: 5 个并行 agent（3 explore + 2 librarian）+ 两轮 Oracle 架构审查 + 源码逐行核验 + 6 框架业界对比 + 8 生产产品模式研究

### 提案摘要

下游提议新增 `Plan` 类型（字段 `goal / approach / files_to_touch / steps / risks / status`），SQLite 持久化，`register_plan / get_plan / list_plans / update_plan_status` API，`Runtime.invoke` 加 `?plan_id` 参数，`Draft → Active → Completed/Abandoned` 生命周期。

### 决策：拒绝（按提案形状）

### 理由（4 条，均经源码 + 业界证据核验）

**1. `files_to_touch` 是产品概念泄漏，不是 runtime 抽象**

字段 `files_to_touch` 是编码 agent 专有概念。PAR STRATEGY.md §2 明确目标用户是"LLM 后端工程师"（覆盖全场景），不是"编码 agent 开发者"。把产品形态字段固化进 runtime 违反 §11 R4（"抛开范围是否还成立"——答案：不成立）。

**§11 R1 标注**：提案是**范围妥协伪装成架构决策**（把下游产品概念包装成 runtime 一等公民）。

**2. 业界 6 大框架 + 8 大生产产品零例外用应用层工具实现 plan**

| 维度 | 证据 |
|---|---|
| 6 大通用框架 | LangGraph / OpenAI Agents SDK / AutoGen / Google ADK / CrewAI / PydanticAI — **0/6 有强制 Plan 类型**；2/6 有 opt-in Plan（CrewAI `PlanStep`、PydanticAI `Planning` capability） |
| 4 大编码 agent | LangChain open-swe（`plan_mode: bool` + `PlanModeExcludedTools` middleware + `/workspace/plans/*.md`）/ ByteDance deer-flow / HKUDS OpenSpace / claude-code-from-scratch — **全部用 boolean flag + middleware + markdown 文件存储**，零个用用户可注册的 runtime Plan 类型 |
| 8 大生产产品 | Claude Code TodoWrite / Aider / Cursor / Devin / AutoGPT / LangChain v1 TodoListMiddleware / ruflo / Google Cloud Concierge — **全部用应用层工具**，agent 调 `TodoWrite(plan_items)` 更新 state |

**关键发现**：编码 agent 领域 `plan_mode` / `permission_mode` 是普遍模式（open-swe / deerflow / OpenSpace / claude-code-from-scratch 都有），但全部是 **(a) 布尔/短字符串 flag + (b) 硬编码模式 + (c) markdown 文件存储**——零个是用户可注册的 runtime 类型。这**更强力地支持**"用应用层工具实现"的结论。

**3. PAR 现有原语已覆盖 Plan 的生产实现路径**

| Plan 需求 | PAR 现有覆盖 |
|---|---|
| agent 创建/更新/读取 plan | `register_tool` 注册 `plan_read` / `plan_write` 工具（参考 Claude Code TodoWrite 模式） |
| plan 跨 session 持久化 | `memory_service`（FTS5 搜索 + SQLite 持久化），`scope = "plan:<id>"` |
| 多 subagent 共享同一 plan | 同一 runtime 共享 `memory_service`，天然达成 |
| plan 进度跟踪 | `task_state`（8 态状态机 + SQLite 持久化 + Task_* 事件） |
| plan 编排 | `workflow`（sequential / parallel / conditional / map_reduce） |

已验证：技术上无阻塞。设计决策：`memory_object.scope` 用 workspace-level 值（非 session-level）以跨 session 共享。

**4. Workflow 静态 DAG 的真实 gap 不需要新 Plan 类型来解决**

下游核心痛点之一是"workflow 不能运行时变异（agent 跑完一轮发现要改方案）"。已核验 `workflow_step` 是不可变递归 ADT，0 个 add/remove/replace API——**gap 真实存在**。但解决方案不是 Plan 类型，而是：
- **首选**：plan 存 workflow variables，workflow 用 Conditional + 变量驱动分支（LangGraph 模式："state IS the plan"）
- **次选**：bounded `Loop` step 变体（不是 mutable DAG——后者破坏 checkpoint / 确定性重放 / 并发安全三保证）
- **验证方法**：~~2 周联合 spike~~（**已取消，见 #5**）——调研结论已充分，app 层工具方案被业界 6/6 框架 + 8/8 生产产品验证

### 替代方案（app 层工具模式——业界标准做法）

下游用 PAR 现有原语自建 `plan_read` / `plan_write` 工具——参考 Claude Code TodoWrite / LangChain v1 TodoListMiddleware 模式。这是 6/6 业界框架的标准做法，不需要 SDK 侧配合验证。

### Escalation Trigger（何时重评）

出现以下任一情况时，重新评估"是否引入 runtime Plan 类型"：

1. **CrewAI 或 LangGraph 演进出 rich Plan 类型并成为 de-facto 标准** → 季度监控
2. **非编码 agent 用户请求 Plan 且 shape 不同**（如研究 agent 的 hypothesis/experiment/conclusion 生命周期）→ "产品概念泄漏"论点弱化
3. **下游实测反馈**：app 层 plan 工具 + workflow + memory_service 组合**无法满足**下游核心需求（运行时 plan 变异 + 多 agent 共享 + 跨 session 持久化）——需下游提供具体用例证明现有原语不够（非假设性问题）

### 回退方式

不适用（拒绝提案，无代码变更）。

---

## #2: 拒绝 Mode 一等公民提案，增强 Skill 替代

**日期**: 2026-07-29
**触发**: 同 #1
**调研**: 同 #1

### 提案摘要

下游提议 `Runtime` 和 `invoke_context` 加 `mode : string` 字段（与 `agent_id` 解耦），`register_mode ~id ~allowed_tools ~prompt_fragment` API，`set_mode` 触发 `Mode_entered / Mode_exited` 事件，mode 随 session 持久化。

### 决策：拒绝（作为独立类型）。用 Skill 系统增强替代。

### 理由（3 条）

**1. Skill 系统的数据模型是 Mode 提案的超集**

已源码核验（`types.mli:299-351`）：

| Mode 提案字段 | Skill 等价 |
|---|---|
| `allowed_tools` | `skill_effect.tool_filter_overlay`（`All_tools \| Only \| Except`） |
| `prompt_fragment` | `skill_effect.system_prompt_override`（`Stable_prompt \| Volatile_prompt \| Both_prompts`） |
| `set_mode` | `Runtime.set_user_activated_skills rt ["id"]` |
| `register_mode` | `Runtime.register_skill rt descriptor` |
| `Mode_entered / Mode_exited` 事件 | **缺**（见下文 E2） |

Skill 组合语义：`tool_filter` = 交集（最严格者赢），`system_prompt_override` = 后者覆盖前者。

**2. 引入 Mode 会创建与 Skill 并行的重复系统**

§11 R1 标注：**架构不正确**。两套系统做同一件事（行为切换），用户须学两个，组合语义爆炸（Skill `tool_filter` 和 Mode `allowed_tools` 取交集还是并集？文档无法自洽）。违反 STRATEGY.md §3 差异化主张 #1（类型严谨）。

**3. 业界 6 大框架零个有用户可注册的 Mode 类型**

LangGraph（conditional edges）/ OpenAI Agents SDK（Handoffs）/ AutoGen（SelectorGroupChat）/ Google ADK（`RoutedAgent` routing function）/ CrewAI / PydanticAI — **0/6 有用户可注册的 Mode 类型**。通用模式是"不同行为 = 不同 agent + 路由"。

注意：编码 agent 领域的 `permission_mode`（Claude Code / OpenSpace）是 mutually-exclusive 的硬编码模式，不是用户可注册类型。PAR 的 Skill（用户可注册 + 可组合）实际上**比这些更灵活**。

### Skill 系统的 4 个真实 UX gap（需修补，不是新抽象）

调研中发现 Skill 系统虽有 Mode 的数据模型，但 UX 有 4 个缺口：

| Gap | 详情 | 修复（纳入 v0.9-ROADMAP Track B） |
|---|---|---|
| **E1** | `Runtime.invoke` 无 `?skills` 参数（per-call 激活须调 `set_user_activated_skills`，race condition）；`invoke_async` 连 `?context` 都没有 | 加 `?skills:string list` 到 `invoke` + `invoke_async`（~15 LOC） |
| **E2** | 无 `Skill_activated / Skill_deactivated` 事件（仅有 `Cache_invalidated_by_skill`） | 加 2 个事件变体到 event ADT（~10 LOC） |
| **E3** | Python FFI 未暴露 `set_user_activated_skills`（Python 用户**完全不能**激活 Manual skill） | 加 `par_set_user_activated_skills` callback + Python binding（~30 LOC） |
| **E4** | `user_activated_skills` 未持久化（进程重启即丢） | **延后**——等 session 抽象一等公民化（当前 session 是隐式 string tag，无 session 表） |

**E1 重要修正**（Oracle 终审发现）：原以为"无 race-free per-call 激活路径"，实际 `?context:invoke_context` + `Invoke_context.create ~skills:[...]` 已提供（`runtime.ml:727-728` 尊重 caller 传入的 context，`runtime.ml:774` 从 `ctx` 而非 `rt` 读 skills）。E1 是**人机工程学补全**（caller 自建 context 会丢失 runtime 的 session_id / hooks 自动快照），不是能力缺口。

### Skill 不会因 E1-E3 过载

Oracle 终审：E1-E3 不增加新概念职责，只补全现有激活/观察/FFI 生命周期。Skill 蠕变（creep）只在未来添加正交职责（路由、中间件组合）时才发生。E1-E3 不触发。

### Escalation Trigger（何时重评 Mode 作为独立类型）

出现以下**特定**情况时，Mode 作为独立状态机类型才架构正当：

> 下游需要 **用户可注册、动态定义、带类型化转换守卫的互斥行为状态**——例如"未经过 review-mode 不能进 ship-mode"，或"同一时刻只能激活一个 mode 且有禁转表"。

**关键**：Skill 的可组合模型（交集/并集）对互斥状态机在结构上是错的。这是 Skill 增强无法覆盖的唯一场景。

**注意**：编码 agent 领域的 `permission_mode`（Claude Code / OpenSpace）是互斥的，但都是**硬编码**（非用户可注册）。若下游只需硬编码互斥模式（plan / default / accept_edits），Skill + `?skills` 参数 + 约定已覆盖——不需要 Mode 类型。

### 回退方式

不适用（拒绝提案，无代码变更）。E1-E3 是 Skill 系统增强，独立可回退。

---

## #3: 接受 P2 — 暴露 `memory_object` 的 `last_used_at` / `usage_count`

**日期**: 2026-07-29
**触发**: 同 #1
**版本**: v0.8.0-beta 吸收

### 背景

下游反馈 "`Memory_object.t` 暴露 `last_used_at` / `usage_count`（Sqlite_memory 内部已维护，只是 type 没暴露）"。

### 源码核验

| 位置 | 证据 |
|---|---|
| `sqlite_memory.ml:90-91` | schema 有 `last_used_at REAL` + `usage_count INTEGER` |
| `sqlite_memory.ml:339-340` | `bump_usage` 每次检索都 `UPDATE memory_entries SET usage_count = usage_count + 1, last_used_at = ?` |
| `sqlite_memory.ml:217,221` | `row_to_memory` 读取但用 `_last_used_at` / `_usage_count` 前缀丢弃 |
| `sqlite_memory.ml:583,595` | `list_all` 排序用 `ORDER BY last_used_at DESC NULLS LAST, usage_count DESC` |
| `memory_object.mli:1-11` | 公开 type **无**这两字段 |

**结论**：内部记账泄漏到外部影响排序行为、却不让外部读——合法 fix。

### 决策：接受

### 实施细节

- `memory_object.mli` + `.ml` 加 2 字段：`last_used_at : float option` + `usage_count : int`
- `sqlite_memory.ml:row_to_memory` 去掉 `_` 前缀，填入返回的 record
- `to_yojson` / `of_yojson` 跟新（`[@@deriving yojson]` 自动）
- 不需 schema migration（列已存在）

**§11 R1 标注**：架构正确（暴露已维护数据，R5 适用——不是架构决策，是 bug fix 性质）。
**SemVer**：MINOR（新增公开字段）。v0.8.0-beta 吸收。
**工作量**：~20 LOC + 1 个测试。

### 回退方式

移除 2 字段，恢复 `_` 前缀。

---

## #4: 拒绝 P3 — `memory_object.t` 的 `scope` 字段已存在

**日期**: 2026-07-29
**触发**: 同 #1

### 背景

下游反馈 "`Memory_object.t` 增 `scope : string` 字段（schema 有，type 漏了）"。

### 源码核验

`memory_object.mli` 第 5 行（直读确认）：

```ocaml
type memory_object = {
  id : string;
  content : string;
  summary : string option;
  scope : string option;        (* ← 已存在 *)
  metadata : (string * Yojson.Safe.t) list;
  categories : string list;
  created_at : float;
  updated_at : float;
  source : string;
}
```

### 决策：拒绝（事实纠正）

下游报告事实错误。`scope` 字段自 v0.7.1 起已存在于 `memory_object.t`。建议回信时附文件:行号让下游核实——可能看的是旧版本，或与 P2（`last_used_at` / `usage_count`，确实漏了）混在一封信里写错了。

### 回退方式

不适用。

---

## #5: 取消 Plan/Goal spike（v0.9 Track D）

**日期**: 2026-08-09
**触发**: 战略复盘——v0.9.0 ROADMAP 新鲜度核实后发现 Track A+B 已以 v0.8.1 发出，仅 Track D spike 未启动

### 背景

v0.9-ROADMAP Track D 规划了 2 周 Plan/Goal spike（联合下游），验证三个 option：(A) bounded `Loop` step、(B) 中性 `Goal` 类型、(C) 维持现状 + 文档。

### 决策：取消 spike，SDK 不做 Plan/Goal 类型

§11 R1 标注：**架构正确**（范围级——"不做"也是架构决策）。

理由：

1. **调研已充分**。#1 的调研（6/6 框架 + 8/8 生产产品零例外用 app 层工具）已给出确定结论。spike 是当时为对外交涉留的台阶（"联合验证 2 周再定"），不是技术必要性。再花 2 周不改变答案。

2. **SDK 不做产品概念**。Plan/Goal 的字段（`files_to_touch` / `steps` / status 状态机）是产品层决定的。SDK 硬编码 = 把某个下游的产品模型耦合进运行时，违反 narrow-deep-module 原则。PAR 现有原语（`register_tool` + `memory_service` + `workflow`）全覆盖。

3. **唯一可分离的子问题**：bounded `Loop` workflow step。但那是工作流引擎的控制流原语（iteration），不是 plan 语义。该不该加取决于"用户有无表达不出现有 Sequential + Conditional + Map_reduce 组合的迭代需求"，与 Plan/Goal 独立，不紧急，单独评估。

### Escalation Trigger

同 #1（CrewAI/LangGraph 演进出 runtime Plan 类型 / 非编码 agent 不同 shape / 下游实测证明现有原语不够）。

### 回退方式

不适用（取消研究，无代码变更）。

---

## #6: 三层边界判据 — PAR / par-code / 独立能力项目

**日期**: 2026-10-21
**触发**: 规划 URL 抓取增强时，发现「放进 PAR 还是另起项目」的判断反复摇摆，且多次在核实前就下了架构结论。根因是判断时只用了两分类，忽略了既有的第三层。

### 背景

v0.6.7 已经确立过一次边界：「引擎归引擎、产品归产品」——CLI 从 PAR 移出，产品形态下沉到独立的 par-code 仓库。那条决策确立了"PAR 是什么"，但没有回答"一个既不是运行时语义、也不是产品 UX 的能力该去哪"。

同时存在三个实际约束：

1. **PAR 没有插件系统**。可用扩展位只有两个：`Runtime.register_tool`（普通函数 + JSON Schema）与 MCP client（stdio / HTTP-SSE）。
2. **par-code 已是既有的第二层**。它自己就有 `par_code_git_tools.ml` / `par_code_memory_tools.ml` / `par_code_plan_tools.ml` —— 产品专用能力工具住在这里，通过 `register_tool` 接进 PAR，模式已经存在。
3. **par-code 自己的策略已写明耦合关系**（par-code `docs/STRATEGY.md` §2）：它同时是用户工具和 PAR 的验证用例，"当 par-code 发现 PAR 的限制时，第一反应是修 PAR，而不是在 par-code 里绕开"。

### 决策

按"这个能力承诺的是运行时保证，还是产品形态，还是领域适配"分三层：

| 层 | 归属 | 判据 | 落地形态 |
|---|---|---|---|
| **运行时语义** | PAR | 需要**保证**的地方：类型契约、事件、ReAct 循环、工具协议、provider 协议、并发、持久化 | OCaml SDK / Python binding |
| **产品形态 / 领域能力** | par-code | 属于 agent 产品形态或代码领域能力：REPL、goal chaining、代码专用工具（git / plan / memory） | par-code 内的 `par_code_*_tools.ml`，经 `register_tool` 注册 |
| **领域适配器** | 独立项目 | 需要异构重型依赖栈（浏览器、搜索引擎 SDK 等） | 普通库（`register_tool` 消费）或 MCP server（跨客户端复用时） |

补充规则：

- **运行时层面的限制 → 修 PAR**，即使 par-code 是唯一受影响的消费者。这是 par-code §2 已经写下的耦合承诺。
- **领域能力默认不单独开项目**。先看它是否属于 par-code；只有当它需要非 PAR 的消费者（Claude Code 等 MCP 客户端）或需要自己的依赖栈时，才做成独立项目。
- **不新增插件机制**。独立项目用 `register_tool` 或 MCP 接入，不为它们扩展 PAR 的 API 表面。

### 理由

1. **判据可判定**。前两类的区别是"是否是运行时该保证的东西"，这是可以逐条论证的；而"是否另起项目"不是——它会随项目数量线性增加判断成本。
2. **避免重复发明扩展位**。PAR 已有 MCP client，若再设计"插件系统"，就是第二个同类机制，且没有 MCP 的跨客户端复用价值。
3. **与既有决策一致**。本决策是 v0.6.7「引擎归引擎」的三层细化，不推翻它。

### 现状约束（MCP 路径尚不可用）

MCP server 目前**不能**让模型直接调用其工具：`tool_registry.ml` 与 `engine.ml` 无任何 MCP 引用，`Mcp_client.call_tool` 在库内没有调用点，测试也只覆盖服务器生命周期与原始 JSON-RPC。因此：

- 走 `register_tool` 的形态今天可用（Python 侧 `register_tool_with_handler` 已在绑定中）。
- 走 MCP 的形态需要先补上工具接线（见 bd `PAR-zno`），这也是 par-code 自己的 roadmap v0.11.0「MCP 客户端初始化」的前置条件。

### Escalation Trigger

出现以下任一情况时重评：

- 某能力被多个非 PAR 客户端需要 → 倾向 MCP 形态。
- PAR 的 opam 依赖面因某能力而不可接受 → 该能力移出 PAR。
- par-code 之外的第二个 PAR 旗舰消费者出现 → 重新评估「产品能力放 par-code」这一层是否仍然成立。

### 回退方式

不适用（文档级决策，无代码变更）。

---

## #7: 持久化执行的语义边界（at-least-once + 显式恢复）

**日期**: 2026-11-02
**触发**: 实现 `PAR-ni4`（持久化工作流执行）后，发布前审查发现检查点虽在写、却不可恢复。需要把"到底保证什么"固定下来，而不是每次由实现细节决定。

### 决策

1. **语义是 at-least-once**。进程在某一步执行中途死亡时，检查点仍指向上一个完成的步，该步会在恢复时重跑。PAR 不提供 exactly-once，也不假装提供。
2. **恢复是显式的**。`Runtime.create` 只负责把 `running` 行读回并发 `Workflow_orphaned`；不自动执行。是否重跑有副作用的步骤由调用方决定。
3. **控制流节点是原子的**。`Parallel`、`Map_reduce`、`Sub_workflow`、`Conditional` 的子树不写检查点；崩溃后整块重跑。理由：节点内部的并发/分支状态无法从检查点安全重建，部分恢复会造出"半执行"的假状态。
4. **检查点携带步后状态**。写入的是该步完成后累积的变量，而不是运行开始时的变量。`schema_version` 记录格式版本；更高版本被拒绝，而不是猜测。
5. **恢复资格来自启动时的孤儿集合**，不是 `Wf_running` 状态本身。状态无法区分"崩溃孤儿"与"本进程正在跑"，按状态恢复会导致双重执行。

### §11 R1 标注

**架构正确**。前四条是把"运行时保证"写成可验证的契约；第五条是审查中发现的实现缺陷，属于正确性要求而非范围妥协。

**范围妥协（R2 合规）**：
- 子工作流不能独立恢复（崩溃后整块重跑）。退役触发：出现需要细粒度恢复子工作流的部署，且检查点能安全表达子运行边界。
- agent 循环中途崩溃恢复不做（`PAR-mrr`）。退役触发：出现"长工具调用崩溃后无法接受重跑"的生产反馈。**已于 2026-11-03 退役，见 #8。**
- 流式 reasoning 的块级结构同理，见推理块决策。

### 已知冲突（已解决）

`~event_bus` 在 persistence 非 noop 时被忽略：运行时自建总线用于落盘，注入的服务收不到 `Workflow_orphaned` 等事件。

**已于 2026-11-03 解决，见 #9**：两个总线组合，事件先发内部（落盘）再发调用方。`Workflow_orphaned` 与 `Invoke_orphaned` 现在都能被注入的总线看到。

### Escalation Trigger

- 出现要求 exactly-once 的部署 → 需要幂等键 + 工具回执表，重新评估整体模型。
- 检查点体积成为问题（变量累积）→ 需要压缩或增量检查点。
- 恢复被误用为"重启即继续" → 说明显式恢复的门槛设计需要更醒目的文档/API 反馈。

### 回退方式

公开面为 additive；删除 `Runtime.recover_workflow`、孤儿集合与 `Workflow_orphaned` 即回到 v0.13 行为。带 `schema_version` 的检查点旧二进制可读（缺字段按 1）。

---

## #8: 持久化 invoke 的恢复语义（agent 循环崩溃恢复）

**日期**: 2026-11-03
**触发**: `PAR-mrr`。v0.14 让工作流可恢复，但 agent 循环中途崩溃后，已完成的工具调用只存在于内存里，重跑会重复副作用。

### 决策

1. **检查点表独立**：新增 `invoke_checkpoints`（`invoke_id` 主键、`state_json`、`updated_at`）。不复用 `task_states`（invoke 不是 task 行，把会话大小的负载塞进调度器状态记录会让每次任务查询为用不到的数据付费），也不塞进 `approvals`（那是审批状态）。这张表是 `PAR-4dt` Checkpointer 层的第一块，工作流表暂不迁移。
2. **边界是工具批次**：第 0 次迭代后写一次，之后每个完成的工具批次后写一次。并行批次是原子的——全部结果折入会话后才写一次，批次内部崩溃则整批重跑（与 #7 的 `Parallel` 规则同构）。
3. **行存在 = 在途**：任何终止结果（成功、失败、取消、审批挂起）都删除该行。启动时发现的行走 `Invoke_orphaned` + 显式 `Runtime.recover_invoke`，资格规则复用 #7：只认启动时记录的孤儿集合，并加在途保护，避免恢复一个活运行导致双重执行。
4. **运行名由调用方给**：`~invoke_id` 隐含 `durable = true`。自动生成的 id 只出现在返回值里，而崩溃的进程返回不了它——"可恢复"的前提是调用方能命名。
5. **系统提示词原样重放**：恢复不重算 skill / appendix，避免恢复后的上下文与崩溃前不一致。
6. **可选开启**：`~durable` 默认 `false`。
7. **取消是终止，不是崩溃**：主动取消（包括以异常形式展开的取消）删除检查点；意外异常保留，那才是恢复要处理的路径。
8. **检查点记录当前 agent**：handoff 之后记录的是目标 agent，恢复以目标 agent 的工具与配置继续，而不是调用方最初指定的那个。
9. **孤儿 id 不能复用**：用启动孤儿的 id 发起新 invoke 会被拒绝并指向 `recover_invoke`，避免新运行静默覆盖可恢复的进度。
10. **写失败可见**：检查点写失败继续运行（不做中途失败），但会发布 `Invoke_checkpoint_failed` 事件——durability 降级不能只留在日志里。

### §11 R1 标注

**架构正确**：1–5 是契约。第 3 条复用了 #7 审查中发现的正确性要求——状态本身无法区分孤儿与活运行。

**范围妥协（R2 合规）**：
- 每步重写整份会话快照（单次 O(n)，累计 O(n²) 字节写入量）。退役触发：快照改为增量/差分后，把 `durable` 改为默认开启。
- 审批挂起不并入同一条恢复路径，仍由 `approvals` 行 + `resume_approval` 负责。该行默认 300 秒过期，过期后该运行不可恢复。退役触发：出现"同一运行既要跨崩溃又要跨审批"的部署需求。
- 工作流检查点未迁移到统一 Checkpointer。退役触发：`PAR-4dt` 的 Store 层落地时一并迁移。
- `invoke_structured` / `invoke_generate` 不支持 durable。退役触发：结构化输出的长工具循环出现崩溃恢复需求。

### Escalation Trigger

- 检查点体积成为瓶颈 → 需要增量快照。
- 出现 exactly-once 要求 → 需要幂等键 + 工具回执表。
- 恢复被当作"重启即继续" → 说明显式恢复的门槛需要更醒目的文档/API 反馈。

### 回退方式

公开面为 additive。删除 `invoke_checkpoints` 表、`Runtime.recover_invoke` / `list_orphaned_invokes`、`Invoke_orphaned` 事件与 `~durable` / `~invoke_id` 参数即回到 v0.14 行为；已写下的行对旧二进制只是无读取方的空表。

---

## #9: 注入的 event_bus 与内部持久化总线组合

**日期**: 2026-11-03
**触发**: #7 记录为"未决冲突"。persistence 非 noop 时 `Runtime.create` 自建内部总线供落盘，调用方通过 `~event_bus` 注入的服务被整个丢弃——注入的总线收不到任何事件，包括 `Workflow_orphaned` 与 `Invoke_orphaned`。durable 恢复的孤儿通知对外不可见，等于哑巴。

### 决策

1. **组合，不二选一**：事件先发内部总线（落盘），再发调用方总线。顺序固定且内部优先——落盘不因调用方 handler 抛异常而丢失。
2. **`set_session_id` 双写**；`subscribe` / `unsubscribe` / `start_dispatcher` 委派给调用方总线，因为那才是调用方持有的实例。
3. **未注入总线时行为不变**：只使用内部总线。

### §11 R1 标注

**架构正确**。其余选项（拒绝组合、只发调用方、只用内部）都会让可观测性取决于 persistence 配置，是更差的契约。

### Escalation Trigger

- 调用方 handler 抛异常开始影响 invoke 延迟 → 需要异步 fan-out 或隔离。
- 出现跨总线订阅顺序要求 → 需要显式优先级。

### 回退方式

恢复 `(Event_bus.to_service bus, Some bus, Some writer)` 分支并删除组合记录，即回到 v0.14 行为。

---

## 附录：调研方法论

| 维度 | 方法 |
|---|---|
| 源码核验 | Oracle 直读 `types.mli` / `runtime.ml` / `runtime.mli` / `sqlite_memory.ml` / `memory_object.mli` / `invoke_context.mli` / `workflow_engine.ml`，所有 load-bearing claim 逐行验证 |
| 业界对比 | 6 大通用框架（LangGraph / OpenAI Agents SDK / AutoGen / Google ADK / CrewAI / PydanticAI）官方文档 + GitHub 源码（带 commit SHA） |
| 生产模式 | 8 大生产产品（Claude Code TodoWrite / Aider / Cursor / Devin / AutoGPT / LangChain v1 TodoListMiddleware / ruflo / Google Cloud Concierge）实际代码（带 URL） |
| 编码 agent 专项 | LangChain open-swe / ByteDance deer-flow / HKUDS OpenSpace / claude-code-from-scratch（`plan_mode` / `permission_mode` 模式核验） |
| 架构审查 | 两轮 Oracle（架构审查 3m34s + 怀疑论终审 4m14s），§11 R1-R5 标注逐条验证 |
| 自我修正 | E1（per-call skill 激活）原分析有误，Oracle 终审发现 `?context` + `Invoke_context.create ~skills` 已提供 race-free 路径，已公开修正 |

---

## #10: 上下文窗口未知即跳过压缩；tool pair 在截断/请求边界统一修复

**日期**: 2026-11-03
**触发**: 下游集成反馈（自研模型不在静态表内，长会话在 6–8K 被截断；一次畸形 tool args 让会话永久 400）

### 决策

1. **未知模型窗口 = 0，跳过主动压缩**。`default_context_window` 返回 0，引擎发 `Context_compression_skipped \`No_window_size` + 一次警告。真正的 provider context-length 错误仍触发 reactive 压缩。
2. **`make_agent` 默认 `context_strategy = None`**，由 ratio gate 走按窗口推导预算的默认摘要；`Summarize { summary_model = None }` 表示使用当前 `agent.model`，不再退化为 truncate。
3. **新增 `Conversation_repair`**：同时识别 `tool_calls` 字段与 `Tool_use_block`/`Tool_result_block` content；所有压缩/截断路径返回 provider-replay-valid 对话；请求前严格校验 result ↔ call，错误带 id/name。非对象 arguments 归一为 `{}`。handoff call 在切换 agent 前补 `<handoff>` result。
4. **流式取消异常上移到 `Cancellation`**，provider 不得把它当 malformed SSE chunk 吞掉；OpenAI/Anthropic 均改为解析 try 之外调用 callback。

**§11 R1 标注**: 1–4 全部为**架构正确**——修复的是实现与已文档化契约的偏离，并把不变量集中到一个边界，而不是逐个调用点打补丁。

**§11 R2 范围妥协**: 阻塞读（无新 chunk）的即时取消仍不可用。根因是 cohttp-eio 的 `Eio.Flow.read_exact` 不响应 Eio 取消（`test/test_http_timeout.ml` 已记录）。长期方案是用裸 `Eio.Net` socket 重写 HTTP 栈，或等待上游修复。**退役触发**: 生产用户要求“连接卡死时也能立刻停”，或 cohttp-eio/Eio 修复 blocked-read cancellation。

**回退方式**: 恢复未知窗口 8000 + 默认 `Summarize {max_tokens=8000}`；删除 `Conversation_repair` 的调用点（模块本身可保留）；恢复 provider 的吞异常行为需 revert 对应 catch 分支。

---

## #11: 分支会话 / 会话枚举 / 工具分层的 API 形状

**日期**: 2026-11-03
**触发**: 下游集成反馈（并行分支无法接管 history；事件维度看不到 fork 会话；自定义工具全在 Always 层）

### 决策

1. **模型窗口声明放在 `model_config.context_window`**。上下文窗口是模型属性，不是 provider 全局属性；resolver 顺序为 agent override → model → provider fn → 静态表 → 0。
2. **`parallel_invoke_result.successes` 用 typed record `{spec; result; conversation}`**，而不是 tuple + 并行的 conversation 列表。类型严谨优先；旧文档里的 `cancelled`/`duration` 字段从未实现，本次一并删除。
3. **会话枚举走 conversations 表**（`conversation_summary` + `load_conversations_fn` + `Runtime.list_conversations`），不把 scope 硬塞进 events。events 是可观测日志，不应该承担 session registry；fork 会话也可能没有 events。
4. **工具层在注册时声明**（`Runtime.register_tool ?layer` + `set_tool_layer`），因为 registry 已有 `Always | Searchable`，只是没有在公共注册边界暴露。
5. **save 的 session 边界是当前 `Invoke_context.session_id`**。`invoke_async` 的 `?save` 只有在这个边界正确时才能真正隔离分支；继续用 `rt.session_id` 会覆盖父会话。

**§11 R1 标注**: 1–5 全部为**架构正确**。没有新增并行抽象；扩展的是已有原语（model_config、parallel result、conversations 表、tool_registry 层）。

**§11 R2 范围妥协**: `blocking_approval` 仍未实现（字段保留自 v0.8.0）。**退役触发**: 下游需要 branch-level blocking approval 时单独实现。

**回退方式**: 移除 `context_window` 字段 + resolver 分支；恢复 `successes` tuple；移除 `load_conversations_fn`（及 SQLite/FFI/Python 接线）；移除 `?layer`/`set_tool_layer`；恢复 `save_conversation` 使用 `rt.session_id`。

---

## #12: invoke 检查点 schema v2——重放 workspace/appendix/skills

**日期**: 2026-11-04
**触发**: v0.15 review 发现 `recover_invoke` 重建了全新的 `Invoke_context`：崩溃前使用的 workspace、`system_prompt_appendix`、已激活 skill 快照全部丢失，恢复后的运行会静默改用 runtime 默认值。

### 决策

1. **在 `invoke_checkpoint` 中记录运行上下文**：`workspace_roots`、`workspace_sensitive_prefixes`、`system_prompt_appendix`、`skills`。恢复时优先使用调用方显式传入的参数，否则重放检查点记录值。
2. **workspace 记录 roots + policy，而不是只记录主目录**。多根 workspace 与自定义 sensitive-prefix 策略都会影响路径放行；只存一个路径会改变安全语义。恢复用 `Workspace.of_dirs ~policy` 重建。
3. **记录中的 workspace 根目录不存在时拒绝恢复**，不回退到 runtime 默认 workspace。回退会放行与崩溃前不同的路径集合，属于静默安全漂移。
4. **invoke checkpoint schema 升到 2**。新增字段对旧 reader 是可忽略的，这恰恰意味着旧 runtime 会静默丢掉上下文；升版本让旧 runtime 走“拒绝而不是猜测”的既有路径（配合同批的“保留更新版行”修复）。

**§11 R1 标注**: **架构正确**。恢复语义的完整性属于持久化执行原语的一部分，不是新功能；扩展的是已有 checkpoint 类型与已有 `Invoke_context` 字段，没有引入并行抽象。schema bump 也复用已有的版本校验机制。

**§11 R2 范围妥协**: 无新增妥协。明确不持久化、也不假装持久化的内容：`tool_search` 动态提升、调用方回调（`on_tool_event`/`on_chunk`）、steering/follow-up 队列。它们要么是每进程状态，要么可由调用方在 `recover_invoke` 时重新传入。

**影响范围**: `types.ml/.mli`（字段 + 版本常量）、`runtime.ml/.mli`（写入与恢复路径、`?system_prompt_appendix`/`?skills`）、`sqlite_persistence.ml`（版本判断）、`test_invoke_durability.ml`、文档 EN+ZH。

**回退方式**: 删除四个字段与版本常量，恢复 `recover_invoke` 的旧签名；已写入的 v2 行会被回退后的 runtime 以“更新 schema”拒绝，这正是期望行为，不需要数据迁移。

---

## #14: durable invoke 的跨 runtime 所有权（租约）

**日期**: 2026-11-09
**触发**: `PAR-53d`——两个 runtime 共用一个 SQLite 文件时，各自会把对方**仍在运行**的 invoke 当成遗留行并恢复，导致同一批工具被执行两次。

### 决策

1. **新增 `invoke_leases` 表**（`invoke_id` / `owner` / `pid` / `expires_at`）。运行在途期间，持有者对该 invoke id 持有租约；启动时重水化会跳过「被他人持有且持有者存活」的行。
2. **租约的接管是 compare-and-swap**（先读旧值，再按旧值 UPDATE），两个 runtime 不可能同时拿到同一把租约。
3. **存活性以进程为主信号**：持有者进程消失即释放租约，因此崩溃的运行可以立即恢复，不受过期时间拖累。过期时间（300 秒）是退路——没有进程探针的平台（Windows）与 pid 复用时靠它兜底。
4. **持有者随运行刷新租约**（每次写检查点时），正常关闭（`Runtime.close`）释放租约。

**§11 R1 标注**: **架构正确**。扩展的是已有原语（invoke 检查点与其生命周期），没有引入进程间协调框架；判定「对方是否还在跑」用的是操作系统已有的事实（进程是否活着），不是新造的协议。

**§11 R2 范围妥协**: 租约刷新挂在检查点写入上，没有独立心跳 fiber；因此在没有进程探针的平台上，一次超过 TTL 的长工具调用可能让租约过期。**退役触发**：出现可移植的进程存活原语（文件锁等）时改为锁，或需要在无探针平台上做到秒级恢复时引入心跳。

**影响范围**: `types.ml/.mli`（`invoke_lease` + 三个持久化函数）、`sqlite_persistence.ml`（表与三个函数）、`noop_persistence.ml`、`runtime.ml`（持有、刷新、启动过滤、关闭释放）、`invoke_lease.ml`（新模块：存活判定）、FFI、测试 `test_invoke_lease.ml`、文档 EN+ZH。

**回退方式**: 删除 `invoke_leases` 表与三个持久化函数，恢复「启动时把所有遗留行当孤儿」的旧行为；不需要数据迁移（表是新建的）。

---

## #15: 审批挂起与崩溃恢复合流（一个恢复入口）

**日期**: 2026-11-09
**触发**: `PAR-1g9`——durable invoke 落地后有两条「中途暂停」路径：`invoke_checkpoints`（崩溃恢复）与 `approvals`（等人审批）。两者互不感知：因审批挂起的运行会删掉 durable 检查点，等待期间进程崩溃则整个运行丢失。

### 决策

1. **审批挂起时保留检查点**，并在检查点里记录 `pending_approval`（决定 id、agent、工具、过期时间）。挂起不是终止，运行不该在这里被丢掉。
2. **决定归 `approvals` 行所有**：决定仍然开放时，`recover_invoke` 拒绝该运行并指向 `resume_approval`，而不是重跑批次再问一次审批。决定过期后批次重跑，审批重新发起。
3. **决定落地时删除检查点**：恢复后的运行取代了旧的 durable 状态，两者不能同时存在。`resume_approval` 因此需要知道它对应哪个 invoke——`approvals` 载荷里记下 `invoke_id`。

**§11 R1 标注**: **架构正确**。没有新增恢复入口：崩溃恢复仍是 `recover_invoke`，审批仍是 `resume_approval`，两者通过检查点里的 `pending_approval` 互相说明对方的状态。扩展的是已有 checkpoint 记录与已有的 approvals 行。

**§11 R2 范围妥协**: 无新增妥协。明确不做的是「恢复时自动重新发起审批」——决定仍然开放时直接拒绝，避免无人值守地反复骚扰审批人。

**影响范围**: `types.ml/.mli`（`pending_approval`）、`runtime.ml`（挂起写检查点、终态判定、恢复拒绝、决定落地删除）、`test_invoke_durability.ml`、文档 EN+ZH。

**回退方式**: 删除 `pending_approval` 字段与相关分支，恢复「审批挂起即删除检查点」的旧行为；`approvals` 载荷里的 `invoke_id` 多余字段可忽略。

---

## #16: 可取消阻塞读——机制已验证，传输层重写推迟到 v0.17

**日期**: 2026-11-09
**触发**: `PAR-9km`。流式取消只在下一个 chunk 生效；连接卡死、没有新 chunk 时打不断 HTTP 读。

### 决策

1. **本版不重写 HTTP 传输层**。`cohttp-eio` 仍负责全部 HTTP（provider / MCP transport / fetch_url）。
2. **机制已验证**：自有 `Eio.Net` socket 上，另一 fiber 调用 `Eio.Flow.shutdown sock \`All` 能在 0.20s 内打断阻塞读（`End_of_file`）。spike 结论：自有 `Eio.Net` socket 上另一 fiber 调用 `Eio.Flow.shutdown`，阻塞读在 0.20s 内以 `End_of_file` 返回（本地 spike 笔记，不随仓库发布）。
3. **长期方案已定**：新建 `http_transport.ml`（`Eio.Net` + `tls-eio`，先只做 `Connection: close`），迁移顺序 provider 非流式 → provider 流式 → MCP transport → fetch_url，每步保留回退开关；全部迁移后删除 cohttp-eio 依赖。

**§11 R1 标注**: **范围妥协**（明确标注，不伪装成架构决策）。原因是传输层重写是 provider / MCP / fetch_url 三条关键路径的共同底座，与三个已落地的大改动同版风险不成比例。

**§11 R2 退役计划**: 长期方案见上；**退役触发**：生产需要「连接卡死时立即停止」，或 v0.17 排期启动。spike 已把未知技术验证消除，v0.17 可以直接实现而不是再调研。

**影响范围**: 本版只新增 spike 笔记与 bd 记录，不改代码。

**回退方式**: 不适用（未改代码）。

---

## #17: TLS 证书身份校验统一入口（IP 端点与 fail closed）

**日期**: 2026-11-14
**触发**: v0.16 安全 review。provider 的 TLS 包装层先用 `Domain_name.host` 解析 URL host；IP 字面量会被它拒绝，随后代码调用 `Tls_eio.client_of_flow` 时既不传 `~host` 也不传 `~ip`。链路证书仍然校验，但证书身份不再校验——以 `https://<ip>` 访问的端点可被任意合法证书 MITM。MCP HTTP 和内置 HTTP 工具各自复制了一份 host 解析，行为也在漂移。

### 决策

1. **单一入口**：新增 `Par.Tls_client`，provider HTTP、MCP HTTP、内置 HTTP 工具全部经 `Tls_client.connect`；不再各自解析 host。
2. **IP 身份**：先 `Ipaddr.of_string`，IP 字面量传 `~ip`（tls-eio >= 2.1.5 提供）；域名走 `Domain_name.host` 传 `~host`。
3. **失败关闭**：既不是域名也不是 IP 的 host 直接 `failwith`，绝不退化为「只校验证书链、不校验身份」。
4. **依赖下限**：`tls-eio >= 2.1.5`（`~ip` API + 内存泄漏修复）；`ipaddr` 成为直接依赖。

**§11 R1 标注**: **架构正确**。TLS 身份校验只有一个正确位置；把三份 host 解析收敛到 `Tls_client` 消除了漂移源。没有新增平行抽象，只是把已有的 provider/MCP/fetch_url 三条路径接到同一个原语上。

**§11 R2 范围妥协**: 无新增。剩余 fail-open 分支是 `Ca_certs.authenticator ()` 失败时回退 `no_auth`（provider / MCP / builtin 三处），已记录为 `PAR-is4`，退役触发 = 下一次安全收口或任何生产部署报告 CA store 不可用。**2026-11-19 已退役**：三处 fallback 合并到 `Tls_client.config`，CA 加载失败直接报错，连接中止（`PAR-is4` 修复）。

**影响范围**: `lib/core/tls_client.ml`（新）、`lib/providers/http_client.ml/.mli`、`lib/mcp/mcp_transport_http.ml`、`lib/tools/builtin_tools.ml`、`lib/par.ml`、`dune-project`/`par.opam`、`lib/dune`、`test/test_tls_client.ml`。

**回退方式**: 删除 `Tls_client` 并把三处恢复为各自的 host 解析；`tls-eio` 下限和 `ipaddr` 可保留（它们不改变 API）。

---

## #18: 事件总线 session 契约（prepare 回调 + 并发归属限制）

**日期**: 2026-11-14
**触发**: `PAR-188` 与 v0.16 review。`invoke_generate` / `invoke_structured` 给总线打上运行 session 后从不恢复；生成的 session 也可能在 agent 校验之前写入 `rt.session_id`。此外，`with_bus_session` 原先由调用方传入「先前的 session」，正是 PAR-48p 修过的排序 bug 的入口。

### 决策

1. **一个契约覆盖三个入口**：`Runtime.invoke`、`invoke_generate`、`invoke_structured` 都在运行期间给总线打运行 session，结束后恢复调用方 session；原来没有 session 时恢复为空串。
2. **`with_bus_session ~prepare`**：`prepare` 接收调用方 session，返回运行 session 与 `f` 需要的状态。捕获与 mint 在同一处发生，新入口无法把顺序写反。
3. **先校验再 mint**：generate/structured 在创建 session 之前校验 agent；失败路径不再留下一个从未运行的 `rt.session_id`。
4. **并发归属限制**：总线 session 是 runtime 级单值，不是 fiber 级。并发后台运行无法按运行归属事件；`generate.md`（EN+ZH）明确写出，并指向 `on_tool_event` / `on_chunk`。

**§11 R1 标注**: **架构正确**（在当前事件总线 API 内）。恢复契约与 session 生命周期一致；`prepare` 把 PAR-48p 的隐式顺序要求变成结构性约束。

**§11 R2 范围妥协**: 并发运行的事件归属仍受 runtime 级总线限制。**长期方案**：`publish_event` 从 fiber-local 的 `Invoke_context` 取 session。**退役触发**：有消费方需要并发运行的事件按 run 归属（例如多分支 UI 实时订阅）。

**影响范围**: `lib/core/runtime.ml`、`test/test_invoke_session_restore.ml`、`docs/sdk/generate.md` + `docs/zh/sdk/generate.md`。

**回退方式**: 恢复调用方捕获 `previous_session`，或让 generate/structured 回到「只设置不恢复」的旧行为（不建议，会重新引入错误事件归属）。

## #19: v0.18 SDK 体验列车——Python 原生 API、类型化 tracing、MCP sampling

**日期**: 2026-11-18
**触发**: 连续 6 个版本（v0.16.0 → v0.17.3）都在补可靠性/安全欠账，backlog 中没有面向体验的大功能。三个真实缺口：Python 仍在拼 JSON 字符串、生产没有调用链、MCP sampling 只有未暴露的底层钩子。按 `DECISIONS #6`，产品层功能仍 `out-of-par`。

### 决策

1. **W1 Python 原生 API**：`par_runtime.models` dataclass + `invoke_result()` + `AsyncRuntime`；JSON 只保留在 FFI 边界；旧 `invoke()` 弃用，v1.0 删除。第一批覆盖 invoke 主路径与 agent/tool 配置，workflow/skill/approval 的 typed 化延后（R2）。
2. **W2 类型化 tracing**：runtime 只产生 span，导出交给宿主；出站 HTTP/MCP 注入 W3C `traceparent`；Python 提供可选 `par-runtime[otel]`，OCaml 提供 adapter 示例，不内置 OTLP exporter（R2）。
3. **W3 MCP sampling**：补 stdio server→client 请求；`mcp_sampling` 默认 `Disabled`，显式 `Auto` 带 `max_tokens` / `max_requests_per_invoke` / `timeout`；默认路由只做一次内部 LLM 调用，不进入 ReAct、不递归注册工具。
4. **W4 `PAR-9km`**：自持 socket HTTP 并行推进，不阻塞 v0.18。

### 理由

Python 是目标用户的一半，typed + async 是最高杠杆的开发者体验改进；生产团队上线 agent 的第一诉求是“出问题能查”，而 runtime 产生 span、宿主导出 span 的分层避免了把 PAR 绑定到某个后端；MCP sampling 能解锁一整类需要 LLM 的 MCP 工具，但必须默认关闭并设硬上限，防止 MCP server 静默消耗 token。三项都落在 runtime/SDK 层，符合 `DECISIONS #6`。

**§11 R1 标注**: **架构正确**——typed 模型只加在 FFI 边界，不改变 OCaml 核心类型；span 的产生与导出职责分离；sampling 复用现有 LLM 调用，不新造 ReAct 循环或第二套 provider 栈。

**§11 R2 范围妥协**:
- **D5**：Python typed 第一批不覆盖 workflow/skill/approval。长期方案 = 同一套 `par_runtime.models` 覆盖全部公开 JSON 入口；退役触发 = 发布后 2 个版本内无进展或 3+ 用户请求。
- **D9**：不内置 OCaml OTLP exporter。长期方案 = `par_otel` 子库；退役触发 = 首个生产 OCaml 用户需要零配置 OTLP，或 opam 出现 maintained 客户端。
- **D13**：MCP sampling 的 `modelPreferences` 只做简单选择。长期方案 = provider 能力表 + 偏好打分；退役触发 = 多 provider 且需要按偏好路由的生产用户。

**影响范围**: `docs/v0.18-ROADMAP.md`（本地规划文档，.gitignore）、bd epic `PAR-ga4q` 及子项 `PAR-ga4q.1` / `PAR-ga4q.2` / `PAR-wn7`。暂未改代码。

**回退方式**: 仅规划，无代码可回退；取消 epic 与 roadmap 即可。

---

## #20: 对话持久化改为逐消息行——增量写入 + 压缩安全的前缀 diff

**日期**: 2026-11-28
**触发**: GitHub #45。下游真实会话的 `messages_json` 达到 620 MB，手机上一次保存约 4.9 s：每次 save 重编码并 `INSERT OR REPLACE` 整行，成本 O(历史总量)。单行 620 MB 已逼近 SQLite 单值上限，反复重写还留下大量死页。

### 决策

1. **存储规范化**：`conversations` 只保留元数据行；消息进入 `conversation_messages(session_id, seq, message_json)`，按 `seq` 有序读取。
2. **增量写入**：保存时用物理相等（`==`）比对「本句柄上次保存的消息列表」，公共前缀之前的行不重写，只 DELETE/INSERT 分歧点之后的后缀。物理相等是充分不必要条件——命中即增量，未命中（压缩改写、解码得到的对话、新句柄）退化为全量重写，永远不会写错。
3. **压缩安全**：上下文压缩会把 `conv.messages` 改写为「摘要 + 保留消息」，因此不能用调用方传入的 `offset` 做纯追加；diff 从第一条变化的记录开始，前缀保留、后缀重写。
4. **并发安全**：每个句柄生成 `writer_epoch` 写入 `conversations`。仅当库里的 epoch 仍是自己时才走增量，否则整表重写。两个进程或句柄交替写同一 session 时，不会把陈旧前缀拼到别人的历史上。
5. **惰性迁移**：`storage_version=1` 的旧行仍按 `messages_json` 读取；首次 save 升级为 v2，并把 `messages_json` 置空。升级后不支持降级（旧版本无法解析该行）。
6. **公开 API 不变**：`save_conversation_fn` / `Runtime.save_conversation` 签名不动；纯元数据保存（消息未变）自然只更新 `conversations` 行。

**§11 R1 标注**: **架构正确**。修的是存储模型本身（单 blob → 逐消息行），不是给 O(history) 路径加缓存。压缩改写、跨进程写入、metadata-only 更新三个场景由同一套 diff 语义覆盖，没有特例分支。

**§11 R2 范围妥协**: 无新增。相关但未做：SQLite 空闲页回收（`auto_vacuum`/`VACUUM`）不在本次范围内；增量写入已经消除了「每轮产生死页」的主因，整段删除后的空间回收仍是独立运维项。

**影响范围**: `lib/persistence/sqlite_persistence.ml`（schema、save/load、writer epoch、弱引用前缀缓存）、`test/test_sqlite_conversation_store.ml`（新增 9 个用例）、`CHANGES.md`、`docs/sdk/persistence.md`、`docs/zh/sdk/persistence.md`。

**回退方式**: revert 本次 commit。注意旧代码无法解析 v2 行的空 `messages_json`；回退前需先把 `conversation_messages` 拼回 `messages_json`，或接受已升级 session 不可读。

---

## #21: 对话历史搜索升格为一等公民（FTS5 + typed API）

**日期**: 2026-12-01
**触发**: GitHub #45 后续。下游在 `conversations.messages_json` 上自建 FTS5 索引，v2 逐消息存储后索引失效。根因不是「要不要兼容旧表」，而是持久化层缺少对话搜索能力：内置 `search_history` 工具只能加载最近会话做线性子串扫描，且错误地要求配置 `memory_service`。

### 决策

1. **搜索能力归持久化层**：`conversation_messages` 增加稳定 `message_id`（external-content FTS 的 rowid）与 `text`（`Message.text_of_message`，含工具结果）；`conversation_messages_fts` 与三个触发器由 `init_schema` 创建，索引随保存事务同步维护。
2. **typed 公开 API**：`search_conversation_history ?scope ?session_id ?limit`（OCaml + Python），命中 `{session_id, seq, message_role, snippet}`，按匹配度排序。查询清洗为「每个 token 加引号 + AND」，任意用户输入不会造成 MATCH 解析错误。
3. **内置工具改调 API**：`search_history` 改为「有真实 persistence 就注册」，去掉 `memory_service` 前置和 O(history) 线性扫描。
4. **v1 旧会话显式迁移**：`reindex_conversation_search` 一次性把单 blob 会话写入逐消息存储与索引；不在启动时自动解析大库。
5. **拒绝把 `conversation_messages` 升格为公开契约**：schema 保持内部，下游消费 typed API。

**§11 R1 标注**: **架构正确**。搜索是 PAR 自己写入数据的查询能力，和 memory 服务、`load_sessions` 同级；typed API 符合类型严谨优先级，索引在写路径维护符合并发/性能优先级。

**§11 R2 范围妥协**（4 处，均附退役触发）:
- 只索引 `Message.text_of_message`（文本 + 工具结果），不索引完整 JSON。退役触发：需要按 role / 工具名过滤时给 FTS 加列。
- 命中返回 snippet 而非完整消息。退役触发：需要消息级操作时增加 `load_message(session_id, seq)`。
- v1 会话用显式 reindex，不自动后台回填。退役触发：启动预算允许后台索引时改为自动。
- 仅关键词 FTS，不做向量/语义搜索。退役触发：会话级 embedding 配置落地。

**影响范围**: `types.ml/.mli`（命中类型 + service 字段）、`sqlite_persistence.ml/.mli`（schema 迁移、FTS、search/reindex）、`noop_persistence`、`runtime.ml/.mli`、`builtin_tools.ml/.mli`、`fts_query.ml`（新）、FFI `par_capi.ml` / `par_ffi.c/.h`、Python `runtime.py` / `_ffi.py`、`test_sqlite_conversation_store.ml`、`test_memory_tools.ml`、`test_conversation_search.py`（新）、文档 EN+ZH。

**回退方式**: revert 本次 commit。v3 表（`message_id`/`text` + FTS）需要重建回 v2 形状；本次改动尚未发版，回退成本可接受。

---

## #22: 工具结果事件携带引用，全文按需查找

**日期**: 2026-12-13
**触发**: GitHub #46。`Tool_completed.result_preview` 固定 500 字节且没有 `tool_call_id`，宿主无法在 TUI 实时展开完整工具结果；完整结果其实已经在对话存储中，只是事件缺一个引用。

### 决策

1. 事件只携带 `tool_call_id` 与有界预览；`runtime_config.tool_result_preview_chars` 默认 500、`0` 关闭、上限跟随 `max_tool_result_chars`。
2. `Runtime.load_tool_result ?session_id ~tool_call_id` 按引用取回存储文本；`conversation_messages` 增加生成列 `tool_call_id`（`json_extract`）+ 索引，旧库通过 `ALTER TABLE ... ADD COLUMN` 自动迁移（`PRAGMA table_xinfo` 识别生成列）。
3. Python 同步 `Runtime.load_tool_result` 与 `RuntimeConfig(tool_result_preview_chars=...)`。
4. 富内容（图片）不在文本查找内，走 `Runtime.load_conversation`。

**§11 R1 标注**: **架构正确**。事件是可观测引用，存储是唯一数据源；避免把大结果复制进事件与事件日志，符合类型严谨与性能优先级。

**§11 R2 范围妥协**（2 处，均附退役触发）:
- 文本查找不覆盖图片/富内容。退役触发：内容块级访问器落地。
- `save:false` 或无持久化时返回 `None`，宿主回退到 `invoke_result.conversation`。退役触发：事件总线提供内存内完整结果投递。

**影响范围**: `types.ml/.mli`（事件字段、config 字段、service 字段）、`engine.ml`（预览上限与事件构造）、`runtime.ml/.mli`、`sqlite_persistence`（生成列、索引、查找）、`noop_persistence`、FFI/Python、测试、文档 EN+ZH。

**回退方式**: revert 本次 commit；事件字段移除会破坏模式匹配，需连同调用方一起回退。

---

## #23: Provider 请求头分层——静态 provider 头 + per-invoke 上下文

**日期**: 2026-12-13
**触发**: GitHub #48。`llm_provider_config.Custom` 声明了 `headers`/`request_format` 但从未实现；FFI 还丢弃了两者。真实网关要求每个会话一个会话头，静态 provider 头在语义上不够（所有会话共用一个路由桶，破坏 prompt caching）；官方 SDK 均提供客户端默认 + 每请求覆盖两层。

### 决策

1. 实现 `Custom`（两种格式），静态 `headers` 随每次请求发送；自定义鉴权头大小写不敏感地覆盖默认 `Authorization`/`x-api-key`。
2. 新增 `Http_headers.with_headers`：基于 `Eio.Fiber.key` 的 per-invoke 头上下文，子 fiber 继承；合并优先级 provider 静态 < per-invoke < `traceparent`。
3. `Content-Type`/`Accept` 可覆盖；`Host`/`Content-Length`/`Connection` 由传输层管理。
4. FFI 按 `request_format` 路由并透传 headers；Python 的 invoke 系列接受 `extra_headers`。
5. `Custom` 不新增 `api_key`/`embedding_model`：鉴权放 headers 更通用（Bearer / x-api-key / 自定义均可），embedding 请求不需要会话头。

**§11 R1 标注**: **架构正确**。静态头与 per-invoke 头分层，秘密不进入持久化配置；per-invoke 头复用已有的 fiber-local 机制，不引入新的并发模型。

**§11 R2 范围妥协**（2 处，均附退役触发）:
- `Custom` 不支持 embedding。退役触发：宿主需要通过自定义网关做 embedding。
- 不提供 per-request 头回调（官方 SDK 的 `extra_headers` 也是每次调用一个静态映射）。退役触发：需要请求体签名（如 SigV4）等由请求内容派生头的场景。

**影响范围**: `lib/providers/http_headers.ml`（新）、`http_client.ml`、`openai_provider`、`anthropic_provider`、FFI `par_capi.ml`/`par_ffi.c/.h`、Python `runtime.py`/`async_runtime.py`/`_ffi.py`、测试、文档 EN+ZH。

**回退方式**: revert 本次 commit；C ABI 与 Python 参数需同步回退。

---

## #24: durable invoke 的孤儿治理面（元数据 / inspect / restore / 原子 discard / 保留式取消）

**日期**: 2026-12-14
**触发**: GitHub #49、#50。宿主只能拿到 `(invoke_id, agent_id)`，无法稳定判断最新运行、查看年龄/会话/上下文大小、在不执行的情况下查看或消费会话；绕过 Runtime 直接删 `invoke_checkpoints` 会留下内存孤儿与 approvals/leases 漂移。取消恢复是终态，宿主无法「停掉慢恢复、稍后重试」。

### 决策

1. 新增 `orphaned_invoke_info` / `orphaned_invoke_inspection` 与 `orphaned_invoke_status`（`Interrupted` | `Awaiting_approval`，仅决定未过期时算后者）。
2. `list_orphaned_invoke_infos` 以 `updated_at DESC` + `invoke_id` tie-break 返回元数据；checkpoint 表是事实来源，内存孤儿集合只做资格过滤。
3. `inspect_orphaned_invoke` 只读加载；`restore_orphaned_invoke` 原子消费（claim lease → 单事务删 checkpoint 与该租约 → 摘内存条目），两者都不触发 LLM 或工具。
4. `discard_orphaned_invoke` 原子删除 checkpoint、checkpoint 记录的 approvals 行与本 runtime 租约；成功后摘内存条目；行已被外部删除时仍清理运行时状态。
5. `recover_invoke ?on_cancel:[ \`Discard | \`Keep_checkpoint ]`，默认 `Discard`（历史行为）；策略必须下传到 `invoke_content_impl` 的 checkpoint 删除点（结果与 Eio 异常两条路径），否则 keep 无效；Keep 时同时保留内存孤儿条目。
6. 原子性落在 persistence 层：新增 additive 字段 `delete_invoke_state_fn ~invoke_id ?approval_run_id ?lease_owner`，SQLite 用 `BEGIN IMMEDIATE` 单事务。

**§11 R1 标注**: **架构正确**。恢复入口没有分叉：执行仍是 `recover_invoke` / `resume_approval`，新增的是同一孤儿集合上的只读/消费/删除原语；原子性由已有 persistence 服务扩展承担，不在宿主里复制状态。

**§11 R2 范围妥协**（2 处，均附退役触发）:
- `list_orphaned_invoke_infos` 复用 `list_invoke_checkpoints_fn`，会解码全部会话 JSON。退役触发：孤儿数量/上下文规模使选择器打开明显变慢 → 增加 metadata-only 持久化查询。
- `persistence_service` 新增一个字段。用 `empty_persistence_service` 打底的宿主源码兼容；直接写字面量记录的宿主需补一行。退役触发：不适用（这是服务接口演进的既定方式）。

**影响范围**: `types.ml/.mli`、`runtime.ml/.mli`、`sqlite_persistence`、`noop_persistence`、FFI、Python binding、测试、文档 EN+ZH。

**回退方式**: revert 本次 commit；新增 API/字段均为 additive，已写下的行不受影响。

---

## Phase 2 / Deferred Items

以下项目在 v0.8.1/v0.8.2 中明确标注为延后，记录于此防止遗忘。每项含退役触发条件。

### P2-1: Python FFI for `get_fn` / `upsert_fn`

**状态**：延后。OCaml SDK 路径已验证（`Runtime.memory_service` + `get_fn`/`upsert_fn`），Python 路径缺 4 层 FFI bridge。
**影响**：Python 用户无法精确查询/稳定更新 memory entry（只能用 FTS5 search 或 list_all + filter）。
**工作量**：~1h（照抄 `set_user_activated_skills` 的 5 层 FFI 模式）。
**触发**：下游 Python 用户明确需要 plan_read/plan_write 工具时。

### P2-2: `user_activated_skills` 持久化（原 E4）

**状态**：延后（§11 R2 范围妥协，合规）。
**影响**：进程重启后 skill 激活态丢失（conversation 持久化了但 skill overlay 没有）。
**依赖**：session 一等公民化（当前 session 是隐式 string tag，无 session 表）。
**触发**：session 一等公民化启动时。

### P2-3: Plan lifecycle 事件（`Memory_upserted`）

**状态**：延后。
**影响**：下游想订阅 plan 变更事件（实时 UI 显示 plan 进度）当前做不到——upsert 不发射 event_bus 事件。
**设计决策待定**：(a) 是否所有 upsert 都发事件（可能嘈杂），(b) 是否只对 `scope = "plan:*"` 发，(c) 是否需要 throttle。
**工作量**：~10 LOC（event 变体 + 发射），但需先确认设计。
**触发**：下游明确需要 plan 变更订阅时。

### P2-4: opam-repository 正式审核

**状态**：等待外部审核（不可控）。
**影响**：用户不能 `opam install par` 直接安装（需 `opam pin add`）。
**bd issue**：PAR-hbt（P3）。
**触发**：ocaml/opam-repository 维护者 merge PR 后自动解决。

---

**最后更新**: 2026-12-13

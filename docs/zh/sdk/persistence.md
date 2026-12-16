<!-- language: zh -->

[English](https://github.com/jcz2020/par/blob/main/sdk/persistence.md) · **简体中文**

# Persistence API

PAR 内置一个持久化层，将事件、任务状态、工作流检查点、invoke 检查点和对话历史存储在本地 SQLite 数据库中。持久化服务是可选的。配置后，每次 `Runtime.invoke` 调用都会获得持久存储。不配置时，runtime 以临时模式运行，适合快速实验和单元测试。

## 概览

持久化层遵循与 `llm_service` 和 `memory_service` 相同的闭包记录模式。`persistence_service` 记录持有函数指针，每个操作一个。默认后端是 SQLite。Noop 后端用于测试。

```ocaml
type persistence_service = {
  save_events_fn : ?scope:string -> event_envelope list -> (unit, error_category) result;
  load_events_fn : Task_id.t -> (event list, error_category) result;
  load_events_by_session_fn : ?scope:string -> string -> (event list, error_category) result;
  load_sessions_fn : ?scope:string -> int -> (session_summary list, error_category) result;
  delete_session_fn : string -> (session_delete_result, error_category) result;
  save_task_state_fn : task_state -> (unit, error_category) result;
  load_task_state_fn : Task_id.t -> (task_state option, error_category) result;
  save_workflow_state_fn : Workflow_run_id.t -> workflow_status -> workflow_checkpoint option -> (unit, error_category) result;
  load_workflow_state_fn : Workflow_run_id.t -> (workflow_checkpoint option, error_category) result;
  load_all_suspended_workflows_fn : unit -> ((Workflow_run_id.t * workflow_status) list, error_category) result;
  save_workflow_def_fn : string -> Yojson.Safe.t -> (unit, error_category) result;
  load_all_workflow_defs_fn : unit -> ((string * Yojson.Safe.t) list, error_category) result;
  save_conversation_fn : ?scope:string -> string -> conversation -> (unit, error_category) result;
  load_conversation_fn : string -> (conversation option, error_category) result;
  load_most_recent_conversation_fn : ?scope:string -> unit -> ((string * conversation) option, error_category) result;
  load_conversations_fn : ?scope:string -> int -> (conversation_summary list, error_category) result;
  load_tool_result_fn : string -> string -> (string option, error_category) result;
  close_fn : unit -> unit;
}
```

## 后端

### SQLite（默认）

`Sqlite_persistence` 是生产后端。它将所有内容存储在单个 SQLite 文件中，使用 WAL 模式支持并发读取。Schema 在首次打开时自动创建，迁移会在新版本引入新列时静默运行。

```ocaml
val Sqlite_persistence.create :
  ?retention_ttl:float -> string -> (Sqlite_persistence.t, error_category) result
```

可选的 `retention_ttl` 参数设置旧事件保留时长（秒）。默认值为 7 天（604800 秒）。创建时，超过 TTL 的事件会被清理。

### Noop（测试）

`Noop_persistence` 什么都不做。每个操作返回 `Ok ()` 或 `Ok None`。当你想让 runtime 编译运行但不触碰磁盘时使用它。

```ocaml
val Noop_persistence.create : string -> (Noop_persistence.t, error_category) result
```

### 构造部分实现的服务

`Types.empty_persistence_service` 是一个所有操作均为 no-op 的 `persistence_service`。只实现部分 API 的宿主从它出发，覆盖自己需要的函数：

```ocaml
let persistence = { Types.empty_persistence_service with
  save_events_fn = (fun ?scope events -> ...);
  load_events_fn = (fun task_id -> ...);
}
```

后续版本新增的能力会继承 no-op，宿主记录字面量无需随 service 记录增长而改动。

## `scope` 维度

许多持久化函数接受可选的 `?scope:string` 参数。Scope 是一个通用的分区键。应用层决定它的含义：workspace id、user id、tenant id、部署环境或任何其他分组维度。runtime 不解释这个值。

当 `scope` 为 `None` 时，操作覆盖所有 scope。当 `scope` 为 `Some "workspace-123"` 时，操作仅限于该分区。

```python
# Python：按 workspace 分区
config = json.dumps({
    "persistence": {"tag": "sqlite", "contents": "par.db"},
})
with Runtime(config) as rt:
    rt.set_session_id("workspace-123")
    rt.invoke(agent, "总结日志")  # 以 scope="workspace-123" 存储

    rt.set_session_id("workspace-456")
    rt.invoke(agent, "总结日志")  # 以 scope="workspace-456" 存储
```

```ocaml
(* OCaml：加载特定 workspace 的事件 *)
let events = rt.persistence.load_events_by_session_fn
  ~scope:"workspace-123" session_id
in ...
```

## CRUD 函数

### 事件

事件是核心审计日志。每次任务转换、LLM 调用、工具调用和工作流步骤都会发布事件。持久化层持久存储这些事件。

| 函数 | Scope 参数 | 说明 |
|------|-----------|------|
| `save_events_fn` | `?scope:string` | 向事件日志追加一批事件 |
| `load_events_fn` | 无 | 加载指定 task id 的所有事件 |
| `load_events_by_session_fn` | `?scope:string` | 加载 session id 的所有事件，可按 scope 过滤 |
| `load_sessions_fn` | `?scope:string` | 列出最近的会话及事件计数，可按 scope 过滤 |

`load_sessions_fn` 返回的 `session_summary` 类型：

```ocaml
type session_summary = {
  session_id : string;
  event_count : int;
  first_event_at : float;
  last_event_at : float;
}
```

### 任务状态

任务状态快照让你可以恢复或检查任务进度，无需重放事件。

| 函数 | 说明 |
|------|------|
| `save_task_state_fn` | 更新 task_state 记录 |
| `load_task_state_fn` | 按 task id 加载 task_state，不存在则返回 `None` |

### 工作流状态

工作流持久化处理检查点、挂起的工作流和工作流定义。

| 函数 | 说明 |
|------|------|
| `save_workflow_state_fn` | 保存工作流状态和可选检查点 |
| `load_workflow_state_fn` | 加载工作流运行的检查点 |
| `load_recoverable_runs_fn` | 列出崩溃写入者留下的行（`running` 与 `suspended`），供启动时重水化 |
| `save_workflow_def_fn` | 按 id 存储工作流定义 |
| `load_all_workflow_defs_fn` | 列出所有已存储的工作流定义 |

### Invoke 检查点

持久化 invoke（`Runtime.invoke ~durable:true`）为每个在途运行保留一行。该行仅在 invoke 运行期间存在：第 0 次迭代后、以及每个完成的工具批次后更新，并在成功、失败与主动取消时删除。默认 `?on_cancel:\`Discard` 的恢复取消会删除它；`?on_cancel:\`Keep_checkpoint` 则保留它以便稍后重试。审批挂起同样保留该行，并记录 `pending_approval`，因为决定归 approvals 行所有。因此启动时发现的行属于「没有跑完就停止的写入者」，正是 `Runtime.list_orphaned_invokes` / `list_orphaned_invoke_infos`、`inspect_orphaned_invoke`、`restore_orphaned_invoke`、`discard_orphaned_invoke` 与 `recover_invoke` 的操作对象。检查点以 `invoke_id` 为键，不按 `scope` 分区；它们属于拥有该数据库的单个 runtime。Schema 版本 2 会记录 workspace 根目录与策略、系统提示词 appendix 以及已激活 skill 快照，因此恢复时重放同一上下文，而不是回退到运行时默认值。因审批决定而挂起的运行会保留检查点，并在 `pending_approval` 里记录该决定：决定归 `approvals` 行所有，因此决定开放期间恢复会拒绝该运行，并指向 `Runtime.resume_approval`。检查点是同步写入；写失败会记录日志并发布 `Invoke_checkpoint_failed`，运行继续，但那一步不受保护。`Runtime.close` 会关闭句柄，因此应在 runtime 空闲时调用。由更新 `schema_version` 写入的行即使无法解码也会在启动时保留：只删除真正的损坏行，旧运行时不得销毁新写入者的状态。`Runtime.recover_invoke` 会把这样的 id 报告为 schema 版本过新。`discard_orphaned_invoke` 在一个持久化事务里删除检查点、其中记录的 approvals 行与本 runtime 的租约，成功后才摘掉内存中的孤儿条目。

| 函数 | 说明 |
|------|------|
| `save_invoke_checkpoint_fn` | 更新在途 invoke 的检查点 |
| `load_invoke_checkpoint_fn` | 按 invoke id 加载检查点；解码失败是错误而非 `None`，由更新 schema 写入的行会报告为 schema 版本过新 |
| `list_invoke_checkpoints_fn` | 列出启动重水化所需的遗留行（损坏行记录日志后删除；`schema_version` 更新的行会保留） |
| `delete_invoke_checkpoint_fn` | 终止结果时删除检查点 |

### Invoke 租约

检查点行只有在写入它的 runtime 已经消失之后才可恢复。运行在途期间，它的
runtime 持有该 invoke id 的租约，因此共用同一个数据库的另一个 runtime 不会
把这行当成遗留行，去恢复一个仍在运行的运行。

租约记录持有者（runtime 实例 id 与进程号）与过期时间。租约过期、或持有者的进程
已经消失时可以被接管——死掉的进程什么也持有不了，因此崩溃的运行可以立即恢复。
接管是 compare-and-swap：两个 runtime 不可能同时成功。持有者会在运行推进时刷新
租约，正常关闭（`Runtime.close`）也会释放它。

| 函数 | 说明 |
|------|------|
| `claim_invoke_lease_fn` | 取得在途 invoke 的所有权；租约空闲、过期、已属于自己、或持有进程已消失时成功 |
| `release_invoke_lease_fn` | 交还租约（终止结果、正常关闭） |
| `list_invoke_leases_fn` | 列出数据库中的租约（启动时用来区分「仍在运行」与「遗留行」） |

### 对话历史

对话存储一个 session id 的完整消息历史。保存是逻辑上的替换：该 session id 的对话就是刚保存的这一份。物理上，SQLite 后端每条消息一行（`conversation_messages`，以 `session_id` 和 `seq` 为键），只重写发生变化的后缀。追加一轮是 O(新增消息)，与历史总量无关；改写历史（例如上下文压缩用摘要替换前缀）会从第一条变化的消息开始重写。消息列表未变的纯元数据保存只更新 `conversations` 行。

每个句柄带一个 writer epoch。如果另一个进程（或同一进程中的另一个句柄）在上次保存之后写过该 session，下一次保存会整表重写，而不是信任过期前缀。旧版本写入的行会惰性迁移：`load_conversation` 仍能读取遗留的 `messages_json` 值，首次保存会把该 session 升级为逐消息行。已升级的 session 不支持降级——旧版本无法解析该 session。

| 函数 | Scope 参数 | 说明 |
|------|-----------|------|
| `save_conversation_fn` | `?scope:string` | 为 session id 保存对话 |
| `load_conversation_fn` | 无 | 按 session id 加载对话 |
| `load_most_recent_conversation_fn` | `?scope:string` | 加载最近更新的对话，可按 scope 过滤 |
| `load_conversations_fn` | `?scope:string` | 按更新时间倒序列出对话（`session_id`、`updated_at`、`turn_count`、`scope`） |
| `delete_session_fn` | 无 | 在一个事务内删除会话、消息/搜索索引、事件、任务状态、durable invoke checkpoint/lease 和待处理审批 |

`load_conversations_fn` 返回的 `conversation_summary` 类型：

```ocaml
type conversation_summary = {
  session_id : string;
  updated_at : float;
  turn_count : int;
  scope : string option;
}
```

该列表来自 conversations 表，而不是事件日志。已保存但从未发过事件的会话（例如
fork 分支）仍然可见。`load_sessions_fn` 仍是事件活动视图。

`?scope:None` 会列出**所有** scope；传显式 scope 可限制到单个 tenant/workspace
分区。`turn_count` 是存储的消息数，不是用户轮次数。

`delete_session` 是事务性操作，返回 `session_delete_result`：包含删除计数，
以及供宿主清理自有侧表使用的 `invoke_ids` 和 `approval_run_ids`。删除不存在的
会话会幂等成功并返回零。被删除的 session id 会写入墓碑，因此并发或进行中的
保存会明确失败，不会静默重建会话；事务失败则完整回滚。

公共 Runtime API 将这些暴露为：

```ocaml
val Runtime.save_conversation :
  runtime -> ?conversation:conversation -> ?session_id:string ->
  ?scope:string -> unit -> (unit, error_category) result

val Runtime.load_most_recent_conversation :
  runtime -> ?scope:string ->
  unit -> ((string * Types.conversation) option, error_category) result

val Runtime.list_conversations :
  runtime -> ?scope:string -> ?limit:int -> unit ->
  (Types.conversation_summary list, error_category) result

val Runtime.delete_session :
  runtime -> string -> (Types.session_delete_result, error_category) result
```

```python
# Python 绑定
rt.save_conversation(scope="workspace-123")
rt.load_most_recent_conversation(scope="workspace-123")
rt.list_conversations(scope="workspace-123", limit=20)
deleted = rt.delete_session("session-123")
```

设置 `scope` 时，对话存储在该分区下，只能通过相同 scope 的查询检索。省略时，对话存储为无 scope，对无 scope 的加载可见。scope 值对 runtime 来说是不透明的；使用一致的值（workspace id、tenant id、部署环境等）是应用层的职责。

### 对话历史搜索

SQLite 后端对存储的消息文本（含工具结果）维护 FTS5 索引。索引由保存对话的同一个事务维护，因此追加、上下文压缩和缩短都不会让索引失配，调用方无需额外操作。

```ocaml
val Runtime.search_conversation_history :
  runtime -> ?scope:string -> ?session_id:string -> ?limit:int -> string ->
  (Types.conversation_search_hit list, error_category) result

val Runtime.reindex_conversation_search :
  runtime -> ?scope:string -> unit -> (int, error_category) result
```

命中类型：

```ocaml
type conversation_search_hit = {
  session_id : string;
  seq : int;                (* 消息在存储对话中的下标 *)
  message_role : message_role;
  snippet : string;         (* 命中处附近的文本 *)
}
```

结果按匹配度从高到低返回。`limit` 默认 10，限制在 1..100；空查询或纯空白返回 `[]`。查询 token 会被加引号并以 `AND` 组合，用户输入里的 FTS 操作符不会造成解析错误。`?scope` 按对话 scope 过滤，`?session_id` 限定单个对话。

旧版本写入的会话（v1 单 blob `messages_json` 布局）不会自动进入索引，除非再次保存或显式迁移：

```ocaml
Runtime.reindex_conversation_search rt ()
```

该辅助函数是一次性升级成本，与历史总量成正比；它是幂等的，会跳过已经是逐消息布局的会话。内置 `search_history` 工具使用同一个 API，因此 agent 无需 `memory_service` 也能使用索引搜索。

```python
# Python 绑定
hits = rt.search_conversation_history("Eio concurrency", scope="workspace-123", limit=5)
rt.reindex_conversation_search()  # v1 会话的一次性升级
```

### 工具结果查找

收到 `Tool_completed` 事件的宿主可以用 `tool_call_id` 取回存储的结果文本。对话存储保留文本（受 `max_tool_result_chars` 限制），事件只需要携带引用。

```ocaml
val Runtime.load_tool_result :
  runtime -> ?session_id:string -> tool_call_id:string -> unit ->
  (string option, error_category) result
```

`session_id` 默认取当前 invoke context，其次取 runtime session。持久化关闭、invoke 使用 `~save:false`、或 id 未知时返回 `None`。图片等富内容只能通过 `Runtime.load_conversation` 获取；这个查找返回文本。

```python
result = rt.load_tool_result("call-abc", session_id="workspace-123")
```

## 配置持久化

### OCaml SDK

```ocaml
open Par

let config = {
  Types.persistence = `Sqlite "par.db";
  event_bus = Runtime.default_event_bus_config;
  default_quota = Runtime.default_quota;
  shutdown = Runtime.default_shutdown_config;
  llm_providers = [];
  eval_limits = { max_depth = 10; max_node_visits = 1000 };
  parallel_tool_execution = true;
  bash_confirm = Runtime.default_bash_confirm;
  event_retention_seconds = 604800.0;
}
```

`persistence` 字段接受：

- `` `Sqlite "path/to/db" `` 用于文件数据库
- `` `Sqlite ":memory:" `` 用于内存数据库（测试、演示）

### Python 绑定

```python
from par_runtime import Runtime
import json

config = json.dumps({
    "persistence": {"tag": "sqlite", "contents": "par.db"},
})
with Runtime(config) as rt:
    agent = rt.make_agent(id="assistant", model="openai/gpt-4o-mini")
    rt.invoke(agent, "Hello")
```

## SQLite Schema

后端在首次打开时创建以下表：

| 表 | 用途 |
|----|------|
| `events` | 事件日志，包含 task_id、session_id、scope、payload |
| `task_states` | 任务状态快照 |
| `workflow_states` | 工作流检查点和状态 |
| `invoke_checkpoints` | 在途持久化 invoke 的检查点（每个运行中的 invoke 一行） |
| `invoke_leases` | 在途 invoke 的跨 runtime 所有权租约 |
| `conversations` | 对话元数据（scope、updated_at、turn_count、存储版本） |
| `conversation_messages` | 逐消息存储（`session_id`、`seq`、`text`、`message_json`） |
| `conversation_messages_fts` | 对话搜索的 FTS5 external-content 索引（随保存事务维护） |
| `workflow_definitions` | 按 id 存储的工作流定义 |
| `approvals` | 待处理的 HITL 审批请求及其会话快照 |

索引创建在 `task_id`、`session_id`、`scope` 和 `updated_at` 上以支持高效查询。`scope` 列通过迁移添加，如果从旧版本升级。

## 线程安全

所有 SQLite 操作通过 `Eio.Mutex.t` 序列化。同一个 runtime 上的并发 `Runtime.invoke` 调用安全共享同一个持久化后端。写操作使用 `Eio.Mutex.use_rw`，读操作使用 `Eio.Mutex.use_ro`。

## 限制

- **单进程范围。** 一个进程中的两个 `Runtime` 实例可以打开同一个 SQLite 文件，但来自不同进程的并发写入可能导致 `SQLITE_BUSY`。对于多进程环境，每个进程使用一个 runtime 或使用外部数据库。
- **无网络后端。** 持久化层仅支持本地 SQLite。对于分布式持久化，使用共享数据库并编写你自己的 `persistence_service` 记录。
- **无向量存储。** 事件 payload 以 JSON 文本存储。向量化检索由单独的 `Memory_service` 模块处理。

## 另请参阅

- [Agent API](agent.md) - `Runtime.create`、`invoke` 以及生成事件的生命周期
- [Memory API](memory.md) - 带 FTS5 搜索的跨会话知识存储
- [可观测性](observability.md) - 用于监控持久化活动的指标计数器和事件总线
- [架构](https://github.com/jcz2020/par/blob/main/explanation/architecture.md) - 持久化如何融入整体 runtime 设计

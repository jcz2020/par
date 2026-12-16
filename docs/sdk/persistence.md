<!-- language: en -->

**English** · [简体中文](https://github.com/jcz2020/par/blob/main/zh/sdk/persistence.md)

# Persistence API

PAR ships with an embedded persistence layer that stores events, task states, workflow checkpoints, invoke checkpoints, and conversation history in a local SQLite database. The persistence service is optional. When configured, it gives every `Runtime.invoke` call durable storage. When omitted, the runtime works in ephemeral mode, great for quick experiments and unit tests.

## Overview

The persistence layer follows the same closure-record pattern as `llm_service` and `memory_service`. A `persistence_service` record holds function pointers, one per operation. The default backend is SQLite. A Noop backend exists for testing.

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

## Backends

### SQLite (default)

`Sqlite_persistence` is the production backend. It stores everything in a single SQLite file with WAL mode for concurrent reads. The schema is created automatically on first open, and migrations run silently to add columns that newer versions introduce.

```ocaml
val Sqlite_persistence.create :
  ?retention_ttl:float -> string -> (Sqlite_persistence.t, error_category) result
```

The optional `retention_ttl` parameter sets how long old events are kept, in seconds. The default is 7 days (604800s). On creation, events older than the TTL are pruned.

### Noop (testing)

`Noop_persistence` does nothing. Every operation returns `Ok ()` or `Ok None`. Use it when you want the runtime to compile and run without touching disk.

```ocaml
val Noop_persistence.create : string -> (Noop_persistence.t, error_category) result
```

### Building a partial service

`Types.empty_persistence_service` is a `persistence_service` whose operations are all no-ops. A host that implements only part of the API starts from it and overrides what it needs:

```ocaml
let persistence = { Types.empty_persistence_service with
  save_events_fn = (fun ?scope events -> ...);
  load_events_fn = (fun task_id -> ...);
}
```

Capabilities added by later releases inherit the no-op, so the host literal does not have to change when the service record grows.

## The `scope` dimension

Many persistence functions accept an optional `?scope:string` parameter. Scope is a generic partition key. Applications decide what it means: workspace id, user id, tenant id, deployment environment, or any other grouping dimension. The runtime does not interpret the value.

When `scope` is `None`, the operation covers all scopes. When `scope` is `Some "workspace-123"`, the operation is scoped to that partition only.

```python
# Python: scope by workspace
config = json.dumps({
    "persistence": {"tag": "sqlite", "contents": "par.db"},
})
with Runtime(config) as rt:
    rt.set_session_id("workspace-123")
    rt.invoke(agent, "Summarize the logs")  # stored with scope="workspace-123"

    rt.set_session_id("workspace-456")
    rt.invoke(agent, "Summarize the logs")  # stored with scope="workspace-456"
```

```ocaml
(* OCaml: load events scoped to a specific workspace *)
let events = rt.persistence.load_events_by_session_fn
  ~scope:"workspace-123" session_id
in ...
```

## CRUD functions

### Events

Events are the core audit log. Every task transition, LLM call, tool invocation, and workflow step publishes an event. The persistence layer stores these durably.

| Function | Scope param | Description |
|----------|-------------|-------------|
| `save_events_fn` | `?scope:string` | Append a batch of events to the event log |
| `load_events_fn` | none | Load all events for a given task id |
| `load_events_by_session_fn` | `?scope:string` | Load all events for a session id, optionally filtered by scope |
| `load_sessions_fn` | `?scope:string` | List recent sessions with event counts, optionally filtered by scope |

The `session_summary` type returned by `load_sessions_fn`:

```ocaml
type session_summary = {
  session_id : string;
  event_count : int;
  first_event_at : float;
  last_event_at : float;
}
```

### Task state

Task state snapshots let you resume or inspect a task's progress without replaying events.

| Function | Description |
|----------|-------------|
| `save_task_state_fn` | Upsert a task_state record |
| `load_task_state_fn` | Load a task_state by task id, or `None` if not found |

### Workflow state

Workflow persistence handles checkpoints, suspended workflows, and workflow definitions.

| Function | Description |
|----------|-------------|
| `save_workflow_state_fn` | Save workflow status and optional checkpoint |
| `load_workflow_state_fn` | Load the checkpoint for a workflow run |
| `load_recoverable_runs_fn` | List rows a crashed writer left behind (`running` and `suspended`) for startup rehydration |
| `save_workflow_def_fn` | Store a workflow definition by id |
| `load_all_workflow_defs_fn` | List all stored workflow definitions |

### Invoke checkpoints

Durable invokes (`Runtime.invoke ~durable:true`) keep one row per in-flight run. The row exists only while the invoke is running: it is upserted after iteration zero and after every completed tool batch, and deleted on success, failure and an intentional cancellation. A recovery cancelled with the default `?on_cancel:\`Discard` removes it; `?on_cancel:\`Keep_checkpoint` leaves it in place for a later retry. An approval suspension also keeps it and records `pending_approval`, because the approvals row owns that decision. A row found at startup therefore belongs to a writer that stopped without finishing, which is what `Runtime.list_orphaned_invokes` / `list_orphaned_invoke_infos`, `inspect_orphaned_invoke`, `restore_orphaned_invoke`, `discard_orphaned_invoke` and `recover_invoke` operate on. Checkpoints are keyed by `invoke_id` and are not partitioned by `scope`; they belong to the single runtime that owns the database. Schema version 2 records the workspace roots and policy, the system prompt appendix and the activated skill snapshot, so recovery replays the same context instead of falling back to runtime defaults. A run suspended for an approval decision keeps its checkpoint and records that decision in `pending_approval`: the approvals row owns the decision, so recovery refuses the run while it is open and points at `Runtime.resume_approval`. Checkpoint writes are synchronous; a failed write is logged and published as `Invoke_checkpoint_failed`, and the run continues with that step unprotected. `Runtime.close` closes the handle, so call it when the runtime is idle. A row written by a newer `schema_version` is kept at startup even when its payload cannot be decoded: only genuinely corrupt rows are deleted, so an older runtime cannot destroy a newer writer's state. `Runtime.recover_invoke` reports such an id as a schema-version refusal. `discard_orphaned_invoke` deletes the checkpoint, the approvals row recorded in it and the runtime's lease in one persistence transaction, and only then drops the in-memory orphan entry.

| Function | Description |
|----------|-------------|
| `save_invoke_checkpoint_fn` | Upsert the checkpoint for an in-flight invoke |
| `load_invoke_checkpoint_fn` | Load a checkpoint by invoke id; a decode failure is an error, not `None`, and a row from a newer schema is reported as a schema-version refusal |
| `list_invoke_checkpoints_fn` | List leftover rows for startup rehydration (corrupt rows are logged and deleted; rows with a newer `schema_version` are kept) |
| `delete_invoke_checkpoint_fn` | Remove a checkpoint on terminal outcome |

### Invoke leases

A leftover checkpoint row is only recoverable once the runtime that wrote it
is gone. While a run is in flight its runtime holds a lease on the invoke id,
so a second runtime over the same database does not treat the row as a
leftover and recover a run that is still running.

A lease names the holder (runtime instance id and process) and an expiry. It
can be taken over when it has expired, or when the holder's process is gone —
a process that died holds nothing, so a crashed run is recoverable at once.
The takeover is a compare-and-swap: two runtimes cannot both win it. The
holder refreshes its lease as the run works, and a clean `Runtime.close`
releases it.

| Function | Description |
|----------|-------------|
| `claim_invoke_lease_fn` | Take ownership of an in-flight invoke; succeeds when the lease is free, expired, already ours, or held by a process that is gone |
| `release_invoke_lease_fn` | Give the lease back (terminal outcome, clean shutdown) |
| `list_invoke_leases_fn` | List the leases in the database (used at startup to tell a live run from a leftover row) |

### Conversation history

Conversations store the full message history for a session. A save is a logical replace: the conversation for that session id becomes the one that was just saved. Physically, the SQLite backend stores one row per message (`conversation_messages`, keyed by `session_id` and `seq`) and rewrites only the suffix that changed. Appending a turn is O(new messages), not O(history); rewriting history (for example when context compression replaces a prefix with a summary) rewrites from the first changed message. A metadata-only save, where the message list is unchanged, updates just the `conversations` row.

Each handle carries a writer epoch. If another process, or another handle in the same process, wrote the session since the last save, the next save rewrites the full message list instead of trusting a stale prefix. Rows written by earlier releases are migrated lazily: `load_conversation` still reads the legacy `messages_json` value, and the first save upgrades that session to per-message rows. Downgrading an upgraded session is not supported — older builds fail to decode it.

| Function | Scope param | Description |
|----------|-------------|-------------|
| `save_conversation_fn` | `?scope:string` | Save a conversation for a session id |
| `load_conversation_fn` | none | Load a conversation by session id |
| `load_most_recent_conversation_fn` | `?scope:string` | Load the most recently updated conversation, optionally filtered by scope |
| `load_conversations_fn` | `?scope:string` | List conversations (newest first) with `session_id`, `updated_at`, `turn_count`, `scope` |
| `delete_session_fn` | none | Atomically delete a session across conversations, messages/search, events, task states, durable invoke checkpoints/leases, and pending approvals |

The `conversation_summary` type returned by `load_conversations_fn`:

```ocaml
type conversation_summary = {
  session_id : string;
  updated_at : float;
  turn_count : int;
  scope : string option;
}
```

This list is derived from the conversations table, not the event log. A session
that was saved but never emitted an event (for example a forked branch) is still
visible here. `load_sessions_fn` remains the event-activity view.

`?scope:None` lists across **all** scopes. Pass an explicit scope to restrict the
result to one tenant/workspace partition. `turn_count` is the number of stored
messages, not a count of user turns.

`delete_session` is transactional. It returns a `session_delete_result` with
the removed counts plus `invoke_ids` and `approval_run_ids` for host-owned side
tables. Missing sessions succeed idempotently with zero counts. The deleted id
is tombstoned so an in-flight or concurrent save fails closed instead of
silently recreating the session. A failed transaction rolls back completely.

The public Runtime API exposes these as:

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
# Python binding
rt.save_conversation(scope="workspace-123")
rt.load_most_recent_conversation(scope="workspace-123")
rt.list_conversations(scope="workspace-123", limit=20)
deleted = rt.delete_session("session-123")
```

When `scope` is set, conversations are stored under that partition and only retrievable by queries with the same scope. When omitted, the conversation is stored without a scope, visible to unscoped loads. The scope value is opaque to the runtime; it is your application's responsibility to use consistent values (workspace id, tenant id, deployment environment, and so on).

### Conversation history search

The SQLite backend keeps an FTS5 index over stored message text (including tool results). The index is maintained by the same transaction that saves the conversation, so appends, context compression and shortening keep it consistent without extra work from the caller.

```ocaml
val Runtime.search_conversation_history :
  runtime -> ?scope:string -> ?session_id:string -> ?limit:int -> string ->
  (Types.conversation_search_hit list, error_category) result

val Runtime.reindex_conversation_search :
  runtime -> ?scope:string -> unit -> (int, error_category) result
```

A hit is:

```ocaml
type conversation_search_hit = {
  session_id : string;
  seq : int;                (* message index in the stored conversation *)
  message_role : message_role;
  snippet : string;         (* text around the match *)
}
```

Hits come back best match first. `limit` defaults to 10 and is clamped to 1..100; an empty or whitespace-only query returns `[]`. Query tokens are quoted and combined with `AND`, so FTS operators in user input cannot cause a parse error. `?scope` filters by the conversation's scope and `?session_id` restricts the search to one conversation.

Sessions written by earlier releases (the v1 single-blob `messages_json` layout) are not in the index until they are saved again or migrated:

```ocaml
Runtime.reindex_conversation_search rt ()
```

That helper is a one-time upgrade cost proportional to the history; it is idempotent and skips sessions already in the per-message layout. The builtin `search_history` tool uses the same API, so agents get the indexed search without a `memory_service`.

```python
# Python binding
hits = rt.search_conversation_history("Eio concurrency", scope="workspace-123", limit=5)
rt.reindex_conversation_search()  # one-time upgrade for v1 sessions
```

### Tool result lookup

A host that receives a `Tool_completed` event can fetch the stored result text by its `tool_call_id`. The conversation store keeps the text (capped by `max_tool_result_chars`), so the event only needs the reference.

```ocaml
val Runtime.load_tool_result :
  runtime -> ?session_id:string -> tool_call_id:string -> unit ->
  (string option, error_category) result
```

`session_id` defaults to the current invoke context, then the runtime session. The lookup returns `None` when persistence is off, the invoke used `~save:false`, or the id is unknown. Rich content such as images is only available through `Runtime.load_conversation`; this lookup returns text.

```python
result = rt.load_tool_result("call-abc", session_id="workspace-123")
```

## Configuring persistence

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

The `persistence` field accepts:

- `` `Sqlite "path/to/db" `` for a file-backed database
- `` `Sqlite ":memory:" `` for an in-memory database (tests, demos)

### Python binding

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

## SQLite schema

The backend creates seven tables on first open:

| Table | Purpose |
|-------|---------|
| `events` | Event log with task_id, session_id, scope, payload |
| `task_states` | Task state snapshots |
| `workflow_states` | Workflow checkpoints and status |
| `invoke_checkpoints` | In-flight durable invoke checkpoints (one row per running invoke) |
| `conversations` | Conversation messages and metadata |
| `workflow_definitions` | Workflow definitions by id |
| `approvals` | Pending HITL approval requests with their conversation snapshot |

Indexes are created on `task_id`, `session_id`, `scope`, and `updated_at` for efficient queries. The `scope` column is added via migration if upgrading from an older version that did not have it.

## Thread safety

All SQLite operations are serialized through an `Eio.Mutex.t`. Concurrent `Runtime.invoke` calls on the same runtime share the same persistence backend safely. Writes use `Eio.Mutex.use_rw` and reads use `Eio.Mutex.use_ro`.

## Limitations

- **Single-process scope.** Two `Runtime` instances in one process can open the same SQLite file, but concurrent writes from separate processes may cause `SQLITE_BUSY`. For multi-process setups, use a single runtime per process or an external database.
- **No network backends.** The persistence layer is local SQLite only. For distributed persistence, use a shared database and wire your own `persistence_service` record.
- **No vector storage.** Event payloads are stored as JSON text. Vector-based retrieval is handled by the separate `Memory_service` module.

## See also

- [Agent API](agent.md) - `Runtime.create`, `invoke`, and the lifecycle that generates events
- [Memory API](memory.md) - cross-session knowledge storage with FTS5 search
- [Observability](observability.md) - metrics counters and event bus for monitoring persistence activity
- [Architecture](https://github.com/jcz2020/par/blob/main/explanation/architecture.md) - how persistence fits into the overall runtime design

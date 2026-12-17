<!-- language: en -->

**English** · [简体中文](https://github.com/jcz2020/par/blob/main/zh/sdk/agent.md)

# Agent API Reference

> Translated to English for v0.3.2. Source-of-truth: the OCaml types in `lib/core/runtime.mli` and `lib/core/types.mli`.

This document describes the P-A-R SDK's Agent configuration, runtime management, and tool registration API. The `Par` facade (see `lib/par.ml`) re-exports every public module, so a single `open Par` brings the runtime, types, providers, persistence, and middleware into scope.

## Runtime configuration

### runtime_config

A runtime is created through `Par.Runtime.create` and needs the following configuration:

```ocaml
type runtime_config = {
  persistence : [ `Sqlite of string ];
  event_bus : event_bus_config;
  default_quota : resource_quota;
  shutdown : shutdown_config;
  llm_providers : (string * llm_provider_config) list;
  eval_limits : eval_limits;
  parallel_tool_execution : bool;
  embedding_provider : embedding_provider_config option;
  bash_confirm : bash_confirm_config;
  event_retention_seconds : float;
  max_tool_schema_tokens : int option;
  max_tool_result_chars : int;
  tool_result_preview_chars : int;
  mcp_sampling : mcp_sampling_policy;
}
```

The `Par` facade (`lib/par.ml`) re-exports `Types`, `Runtime`, and the persistence and event-bus modules. The full source-of-truth `runtime_config` is in `lib/core/types.ml`.

`Par.Runtime` provides these default configuration values that you can use directly:

```ocaml
Runtime.default_event_bus_config   (* buffer_capacity=10000, DLQ enabled *)
Runtime.default_quota             (* max_concurrent_tasks=10 *)
Runtime.default_shutdown_config   (* drain_timeout=30s *)
Runtime.default_bash_confirm      (* Always policy *)
```

### Creating a runtime

```ocaml
val Runtime.create :
  ?persistence:persistence_service ->
  ?event_bus:Types.event_bus_service ->
  ?llm:llm_service ->
  ?embeddings:embedding_service ->
  ?memory:memory_service ->
  ?vector_store_backend:Types.vector_store_backend ->
  ?bash_policy:(module Bash_policy.POLICY) ->
  ?workspace:Workspace.workspace ->
  ?mcp_servers:Mcp_types.server_config list ->
  ?mcp_process_mgr:_ Eio.Process.mgr ->
  ?mcp_net:_ Eio.Net.t ->
  ?mcp_clock:_ Eio.Time.clock ->
  ?mcp_startup_policy:Mcp_types.startup_policy ->
  ?net:_ Eio.Net.t ->
  config:runtime_config ->
  Eio.Switch.t ->
  (runtime, error_category) result
```

All optional parameters are `None` by default. Key optional parameters:

| Parameter | Description |
|-----------|-------------|
| `?persistence` | Persistence backend (e.g. `Sqlite` or `Noop`). |
| `?event_bus` | Custom event bus configuration. |
| `?llm` | Primary LLM service provider. |
| `?embeddings` | Embedding service for RAG pipelines. See [RAG API](rag.md). |
| `?memory` | Memory service for cross-session agent memory (FTS5). See [Memory API](memory.md). |
| `?vector_store_backend` | Vector store backend for RAG similarity search. See [RAG API](rag.md). |
| `?bash_policy` | Bash trust-boundary policy module. Default: `Always` (allow all). |
| `?workspace` | Workspace for file-system sandboxing. Defaults to CWD. |
| `?mcp_servers` | MCP server configurations to start on creation. |
| `?mcp_process_mgr` | Eio process manager for MCP stdio servers. |
| `?mcp_net` | Eio network capability for MCP HTTP/SSE servers. |
| `?mcp_clock` | Eio clock for MCP startup timeouts. |
| `?mcp_startup_policy` | MCP server startup policy (blocking vs lazy). |
| `?net` | Eio network capability for runtime-wide outbound I/O (separate from `?mcp_net`, which scopes only to MCP servers). |

Full example:

```ocaml
open Par

let config = {
  persistence = `Sqlite "par.db";
  event_bus = Runtime.default_event_bus_config;
  default_quota = Runtime.default_quota;
  shutdown = Runtime.default_shutdown_config;
  llm_providers = [];
  eval_limits = { max_depth = 10; max_node_visits = 1000 };
}

let () = Eio_main.run (fun _env ->
  Eio.Switch.run (fun switch ->
    match Runtime.create ~config switch with
    | Error _ -> Printf.eprintf "Runtime creation failed\n"
    | Ok rt ->
      (* ... use the runtime ... *)
      let exit_code = Runtime.close rt in
      exit exit_code
  )
)
```

## Token resource quotas

`resource_quota` is enforced for every model call routed through the runtime:
foreground and background invocation, structured/judge calls, workflows,
delegated agents, MCP sampling, and context-compression summaries.

| Field | Semantics |
|-------|-----------|
| `max_tokens_per_turn : int option` | Maximum completion tokens for one provider request. PAR clamps the request's `max_tokens` to this value and rejects an overrun after the response. |
| `max_total_tokens : int option` | Maximum cumulative provider-reported tokens. `runtime_config.default_quota.max_total_tokens` is the runtime-wide ceiling across all model calls. `agent_config.resource_quota.max_total_tokens` adds an independent per-agent ceiling. When both exist, both are enforced. |
| `max_concurrent_tasks : int` | Runtime-level concurrent task limit. |
| `max_concurrent_tools_per_agent : int` | Per-agent tool concurrency setting. |

For token accounting, PAR uses `max(usage.total_tokens,
usage.prompt_tokens + usage.completion_tokens)`. If a provider omits usage,
PAR estimates tokens from the serialized request/response at four characters
per token. In-flight calls reserve estimated input plus clamped output tokens
so parallel tools, delegates, and workflows cannot all spend the same remaining
budget. Actual usage settles the reservation.

Exhaustion returns the public `Quota_exceeded` error category:

```ocaml
Quota_exceeded {
  scope;             (* Scope_runtime | Scope_agent { agent_id } *)
  limit_kind;        (* Max_tokens_per_turn | Max_total_tokens *)
  limit;
  consumed;
  attempted;
  phase;             (* Before_request | After_request *)
}
```

`Before_request` means no provider request was sent. `After_request` means the
provider response (or stream) exceeded a limit; its actual tokens remain
counted and the blocking exception is returned instead of a successful result.

Inspect current limits, consumed/reserved/remaining tokens, rejection counts,
and the last rejection through:

```ocaml
Runtime.quota_state rt ()                 (* runtime-wide *)
Runtime.quota_state rt ~agent_id:"agent" () (* per-agent *)
```

```python
runtime.quota_state()
runtime.quota_state("agent")
```

## Agent configuration

### agent_config

```ocaml
type agent_config = {
  id : string;                            (* Unique Agent identifier *)
  system_prompt : system_prompt;          (* Typed record: { sp_raw : string; sp_zone : zone_tag } *)
  system_prompt_template : system_prompt_template option;  (* Optional templated prompt with variables *)
  model : model_config;                   (* LLM model configuration *)
  tools : tool_descriptor list;           (* Available tool list *)
  max_iterations : int;                   (* ReAct loop max iterations *)
  middleware : middleware_hook list;       (* Middleware pipeline *)
  retry_policy : retry_policy option;     (* Optional retry policy *)
  context_strategy : context_strategy option;  (* Context window management strategy *)
  resource_quota : resource_quota option;  (* Optional resource quota override *)
  max_execution_time : float option;      (* Optional max execution time in seconds *)
  early_stopping_method : early_stopping_method;  (* Force or Generate on iteration cap *)
  on_max_tokens : on_max_tokens_behavior option;  (* None=Auto (default), or explicit Retry/Continue/Return_partial *)
  max_continuation_chunks : int option;           (* None=Auto (default), or explicit cap *)
  tool_timeout : float option;            (* Optional per-tool-call timeout in seconds *)
  context_compression_threshold : float option;   (* v0.6.3+: auto-compress at ratio. None=manual mode, Some 0.8=default *)
  compression_cooldown_messages : int option;     (* v0.6.3+: min iterations between auto-compressions. Some 6=default *)
  context_window_override : int option;           (* v0.6.3+: override context window size; None=use provider capability or static table *)
  cache_strategy : cache_strategy;        (* Prompt caching strategy: No_caching | With_cache_of of cache_ttl *)
  approval_handler : approval_context Approval.approval_handler option;
                                          (* v0.8.0+: optional HITL approval handler. None=default runtime handler.
                                             When Some _, this agent's ReAct loop suspends on Approval_required
                                             tool results and resumes via Runtime.resume_approval. *)
}
```

### Auto context compression (v0.6.3+)

When `context_compression_threshold` is set (default `Some 0.8`), the engine checks
`estimated_tokens / context_window` before every LLM call. If the ratio crosses the
threshold AND the cooldown has elapsed, the configured `context_strategy` is applied
(or `Summarize` by default if `context_strategy = None`).

The context window size is resolved via a 4-tier resolver:
1. `context_window_override` (user-supplied per agent, wins over everything)
2. `model_config.context_window` (per-model declaration)
3. `llm_service.context_window_fn` (provider capability function)
4. Static lookup table (`default_context_window`): gpt-4o family=128K, claude-4 family=200K, gpt-3.5-turbo=16385

Unknown models resolve to `0` ("window unknown"). PAR then **skips the
window-derived proactive compression** and emits
`Context_compression_skipped { reason = \`No_window_size }` plus a one-time
warning, instead of guessing a small window and truncating a healthy
conversation every turn. An explicit `context_strategy` is still applied (see
below). A real provider context-length error still triggers the reactive
compression path.

Two observability events fire:
- `Context_compressed { trigger; tokens_before; tokens_after; messages_before; messages_after; strategy_used; elapsed_ms }` on successful compression
- `Context_compression_skipped { reason }` when skipped, with typed reason: `` `Below_threshold of float ``, `` `Cooldown_active of int ``, `` `No_window_size ``, or `` `No_strategy ``

**Default**: `make_agent` leaves `context_strategy = None`. With the default
`context_compression_threshold = Some 0.8`, the engine applies the window-derived
default summarize path. Set an explicit strategy only when you want a fixed
policy.

`Summarize { summary_model = None }` means "summarize with the model that is
running this conversation" (`agent.model`). It does **not** silently fall back
to truncation. Set `summary_model = Some model` to use a cheaper summarizer.

### model_config

```ocaml
type model_config = {
  provider : [ `Openai | `Anthropic | `Ollama | `Custom of string ];
  model_name : string;
  api_base : string option;          (* Custom API endpoint *)
  temperature : float;
  max_tokens : int option;
  top_p : float option;
  stop_sequences : string list option;
  thinking_budget_tokens : int option;  (* Anthropic extended thinking; None = off *)
  context_window : int option;          (* Per-model context window; None = provider/static fallback *)
}
```

`thinking_budget_tokens = Some n` turns on Anthropic extended thinking with an `n`-token budget. Anthropic requires `n >= 1024` and `n < max_tokens`; the adapter checks both locally and returns `Invalid_input` instead of letting the provider reject the request. Anthropic rejects `temperature` and `top_p` alongside thinking, so the adapter omits both when thinking is on. Other providers ignore the field.

`context_window = Some n` declares this model's context window directly. It is
the recommended way to support a custom or newly released model: the resolver
prefers it over `llm_service.context_window_fn` and the static table, so PAR
does not have to guess. `None` keeps the fallback chain.

Provider examples:

```ocaml
(* OpenAI *)
{ provider = `Openai; model_name = "gpt-4"; api_base = None;
  temperature = 0.7; max_tokens = Some 4096; top_p = None;
  stop_sequences = None; thinking_budget_tokens = None; context_window = None }

(* Anthropic with extended thinking: temperature/top_p are ignored by the
   adapter when a budget is set *)
{ provider = `Anthropic; model_name = "claude-sonnet-4-20250514";
  api_base = None;
  temperature = 1.0; max_tokens = Some 8192; top_p = None;
  stop_sequences = None; thinking_budget_tokens = Some 2048; context_window = None }

(* Ollama local model *)
{ provider = `Ollama; model_name = "llama3"; api_base = None;
  temperature = 0.8; max_tokens = None; top_p = None;
  stop_sequences = None; thinking_budget_tokens = None; context_window = None }

(* Custom endpoint *)
{ provider = `Custom "my-provider"; model_name = "my-model";
  api_base = Some "http://localhost:8000/v1";
  temperature = 0.7; max_tokens = None; top_p = None;
  stop_sequences = None; thinking_budget_tokens = None; context_window = None }
```

### LLM provider configuration

Provider instances are created through `llm_provider_config` and passed to the `llm` parameter of `Runtime.create`. The `` `Mock `` provider from `lib/providers` is the deterministic choice for tests; production code reaches for `` `Openai `` or `` `Anthropic ``.

```ocaml
type llm_provider_config =
  | Openai of { api_key : string; base_url : string option;
                organization : string option;
                embedding_model : string option;
                prompt_cache_key : string option }
  | Anthropic of { api_key : string; base_url : string option }
  | Ollama of { base_url : string }
  | Custom of { base_url : string; headers : (string * string) list;
                request_format : [ `Openai_compatible | `Anthropic_compatible ] }
```

#### Custom providers and per-invoke headers

`Custom` implements both formats: `Openai_compatible` routes through `Openai_provider` (chat/completions), `Anthropic_compatible` through `Anthropic_provider` (messages). `headers` are sent on every request; put the gateway's auth header there when it does not use the default scheme. Custom headers override the provider's default `Authorization` / `x-api-key` case-insensitively.

For values that change per conversation (a session or tenant id), bind them to the invoke rather than the provider:

```ocaml
Http_headers.with_headers
  [("x-gateway-session", session_id)]
  (fun () -> Runtime.invoke rt ~agent_id:"assistant" ~message:"hi" ())
```

The binding is inherited by the engine's forked fibers, so every LLM request in that invoke carries the header. Precedence is provider static headers < per-invoke headers < the active `traceparent`. Headers are never persisted. `Content-Type` and `Accept` can be overridden; `Host`, `Content-Length` and `Connection` stay transport-managed.

Python passes `extra_headers={...}` to `invoke`, `invoke_result`, `invoke_content`, `invoke_stream`, `AsyncRuntime.invoke` and `AsyncRuntime.stream`.

### Model discovery

`Openai_provider.to_llm_service` and `Anthropic_provider.to_llm_service` build a complete `llm_service`, including `list_models_fn`. Pass it to `Runtime.create ~llm` (or `Runtime.register_llm_provider`), then:

```ocaml
match Runtime.list_models rt () with
| Ok models -> List.iter print_endline models
| Error e -> ...
```

The OpenAI path uses `GET {base_url}/models` and also works for Ollama (`/v1/models`) and OpenAI-compatible gateways; Anthropic uses `GET {base_url}/v1/models?limit=1000`. The mock provider returns `["mock-model"]`. A hand-built `llm_service` must set `list_models_fn` itself; otherwise `Runtime.list_models` returns `Internal "list_models not supported for this provider"`.

## Multimodal user input

Use `Runtime.invoke_content rt ~agent_id ~content ()` for mixed text and image
blocks. The existing `Runtime.invoke ... ~message` remains the string wrapper;
both use one engine path and share workspace, cancellation, skills, streaming
callbacks, persistence and current-conversation options.

Python provides `rt.invoke_content(agent_id, content, *, save=False,
update_current=True)` with `text`, `image_url`, `image_base64` and `image_file`
constructors. Tool protocol blocks are not valid user input. See
[Content blocks](content_blocks.md) for examples and the exact JSON representation.

## Runtime operations

### Registering an agent

```ocaml
val Runtime.register_agent : runtime -> agent_config -> (unit, error_category) result
```

```ocaml
let agent = {
  Types.id = "my-agent";
  system_prompt = Types.stable_prompt "You are a helpful assistant.";
  model = { provider = `Openai; model_name = "gpt-4"; api_base = None;
            temperature = 0.7; max_tokens = None; top_p = None;
            stop_sequences = None };
  tools = [ tool.descriptor ];   (* from Runtime.register_tool *)
  max_iterations = 5;
  middleware = [];
  retry_policy = None;
  context_strategy = None;
  resource_quota = None;
  max_execution_time = None;
  early_stopping_method = Types.Force;
  on_max_tokens = None;              (* Auto: Return_partial (this agent has tools) *)
  max_continuation_chunks = None;    (* Auto: 3 (tool-bearing agent default) *)
  tool_timeout = None;
} in
ignore (Runtime.register_agent rt agent)
```

### Invoking an agent

```ocaml
val Runtime.invoke :
  runtime ->
  agent_id:string ->
  message:string ->
  ?workspace:Workspace.workspace ->
  ?cancellation_token:cancellation_token ->
  ?conversation:conversation ->
  ?on_tool_event:(event -> unit) ->
  ?on_chunk:(llm_response_chunk -> unit) option ->
  ?enable_handoff:bool ->
  ?system_prompt_appendix:string ->
  ?skills:string list ->
  ?context:Invoke_context.invoke_context ->
  ?update_current:bool ->
  ?save:bool ->
  ?durable:bool ->
  ?invoke_id:string ->
  unit ->
  (invoke_result, error_category * conversation) result
```

All optional parameters:

| Parameter | Type | Description |
|-----------|------|-------------|
| `?workspace` | `Workspace.workspace` | Per-call workspace override. Tools use this workspace instead of the runtime's default. |
| `?cancellation_token` | `cancellation_token` | Token for cooperative cancellation. See [Cancellation](#cancellation). |
| `?conversation` | `conversation option` | Resumed conversation history. Pass `None` to start fresh. |
| `?on_tool_event` | `event -> unit` | Callback fired for tool-related events (tool_call_sent, tool_result_received, etc.). |
| `?on_chunk` | `(llm_response_chunk -> unit) option` | Streaming callback for LLM response chunks. `None` disables streaming. |
| `?enable_handoff` | `bool` | Enable agent-to-agent handoff via the `handoff` tool. Default: `false`. |
| `?system_prompt_appendix` | `string` | Text appended to the system prompt for this invocation only. See [invoke_context](invoke_context.md). |
| `?skills` | `string list` | Per-call activation override for Skills (v0.8.1+). Pass skill ids to activate only those skills for this call, ignoring each skill's trigger mode. See [Skills API](skills.md). |
| `?context` | `Invoke_context.invoke_context` | Pre-built per-call isolation context. When provided, uses this context instead of creating a fresh one. See [invoke_context](invoke_context.md). |
| `?update_current` | `bool` | When `true`, persist this invocation's resulting conversation back to the agent's current conversation handle (v0.7.7+). Default follows the runtime's persistence policy. |
| `?save` | `bool` | When `true`, persist the resulting conversation to the persistence backend (v0.7.7+). When `false`, the conversation stays in memory only. Default follows the runtime's persistence policy. |
| `?durable` | `bool` | Checkpoint the invoke after every completed tool batch so a crashed process can resume it. Requires a real persistence backend; the noop service is rejected. Default: `false`. |
| `?invoke_id` | `string` | Name the run and imply `durable = true`. Supply one when the run must be recoverable: a minted id is only returned in `invoke_result.invoke_id`, which a crashed process never returns. |

The return type is `invoke_result`, which wraps `llm_response`:

```ocaml
type llm_response = {
  text : string option;
  reasoning : content_block list;   (* Reasoning_block / Redacted_reasoning_block *)
  tool_calls : tool_call list option;
  finish_reason : finish_reason;
  usage : usage_stats;
  model : string;
}
```

`reasoning` holds the model's chain of thought as content blocks, in the provider's order: OpenAI o1/o3 and DeepSeek-R1 return it as a separate `reasoning_content` field (one unsigned `Reasoning_block`), and Anthropic extended thinking returns signed `thinking` blocks plus, when it redacts, `Redacted_reasoning_block`s. It is empty for non-reasoning models. The model's actual answer is still in `text` (or `tool_calls`), so both can carry data at once; `Message.text_of_message` never includes reasoning.

```ocaml
type invoke_result = {
  response : llm_response;
  conversation : conversation;
  approval_pending : approval_pending_info option;
  invoke_id : string option;   (* present when durability is enabled *)
}
```

When the agent is configured with an async/webhook `approval_handler` and the ReAct loop hits an `Approval_required` tool result, the engine suspends the loop and returns with `approval_pending = Some { run_id; agent_id; tool_name; expires_at }` (v0.8.0+). Callers should pass the `run_id` to `Runtime.resume_approval` to resolve the request and continue execution. `None` means the invocation completed without suspending for approval.

The `conversation` field in the error tuple carries the conversation state up to the point of failure, enabling error recovery or partial result extraction.

```ocaml
match Runtime.invoke rt ~agent_id:"my-agent" ~message:"Hello!" () with
| Ok result ->
  let resp = result.response in
  (match resp.text with Some text -> Printf.printf "Response: %s\n" text
  | None -> Printf.printf "No text response\n")
| Error (err, _conv) ->
  Printf.eprintf "Error: %s\n"
    (Types.error_category_to_yojson err |> Yojson.Safe.to_string)
```

### Durable invokes and crash recovery

A durable invoke checkpoints the conversation after iteration zero and after every completed tool batch. The checkpoint is deleted on success, failure and an intentional cancellation (a cancelled recovery keeps it with `?on_cancel:\`Keep_checkpoint`); an approval suspension keeps it and records the decision, so a row that outlives the process was left by a writer that stopped without finishing.

```ocaml
val Runtime.recover_invoke :
  runtime ->
  invoke_id:string ->
  ?workspace:Workspace.workspace ->
  ?system_prompt_appendix:string ->
  ?skills:string list ->
  ?cancellation_token:cancellation_token ->
  ?on_tool_event:(event -> unit) ->
  ?on_chunk:(llm_response_chunk -> unit) option ->
  ?on_cancel:invoke_cancel_policy ->
  ?update_current:bool ->
  ?save:bool ->
  unit ->
  (invoke_result, error_category * conversation) result

val Runtime.list_orphaned_invokes : runtime -> (string * string) list

val Runtime.list_orphaned_invoke_infos :
  runtime -> (orphaned_invoke_info list, error_category) result

val Runtime.inspect_orphaned_invoke :
  runtime -> invoke_id:string ->
  (orphaned_invoke_inspection, error_category) result

val Runtime.restore_orphaned_invoke :
  runtime -> invoke_id:string ->
  (orphaned_invoke_inspection, error_category) result

val Runtime.discard_orphaned_invoke :
  runtime -> invoke_id:string -> (unit, error_category) result
```

Name the run yourself when it must survive a crash:

```ocaml
match Runtime.invoke rt ~agent_id:"ops" ~message:"reconcile accounts"
        ~invoke_id:"reconcile-2026-11-03" () with
| Ok result -> (* ... *)
| Error (err, _) -> (* ... *)
```

After a restart, `Runtime.create` rehydrates leftover rows and emits `Invoke_orphaned` once per row; `list_orphaned_invokes` returns them as `(invoke_id, agent_id)`. The event is published while `create` runs, so subscribe on the injected bus before creating the runtime, or call `list_orphaned_invokes` afterwards. Nothing resumes automatically, because replaying a tool with side effects is the caller's decision:

```ocaml
List.iter (fun (invoke_id, _agent_id) ->
  match Runtime.recover_invoke rt ~invoke_id () with
  | Ok result -> ignore result
  | Error (err, _) -> ignore err)
  (Runtime.list_orphaned_invokes rt)
```

For a recovery picker, `list_orphaned_invoke_infos` returns the same orphans as typed metadata — session, `updated_at`, iteration, message count, estimated context tokens and an `Interrupted` / `Awaiting_approval` status — newest first by `updated_at`, ties broken by `invoke_id`. `inspect_orphaned_invoke` loads the conversation and metadata without consuming the run. `restore_orphaned_invoke` does the same and atomically removes the checkpoint and lease, so the host owns the conversation and no later recovery can run it. Neither executes the model or a tool. `discard_orphaned_invoke` removes the checkpoint, the approvals row recorded in it and the runtime's lease in one persistence transaction, then drops the in-memory orphan entry.

A run waiting for an approval decision is classified as `Awaiting_approval` while the decision is open. It can be inspected or restored (the approvals row stays, so `resume_approval` still owns it); `discard_orphaned_invoke` removes that decision with the run.

Recovery semantics:

- **at-least-once** — the iteration that was in progress runs again. The checkpoint is taken after a completed batch, so the interrupted iteration's assistant turn was never persisted: the model is asked again and may choose a different tool call. Completed batches do not re-run;
- a parallel tool batch is atomic: it checkpoints once, after every result is folded into the conversation, so a crash inside the batch re-runs that iteration as a whole;
- only ids rehydrated at startup are eligible for recovery; an invoke still in flight in this process is refused, because recovering it would execute it twice;
- a run another runtime is still executing is not recoverable here: its owner holds a lease on the invoke id, and a lease whose holder is gone is released, so a crashed run becomes recoverable at once;
- re-using an orphan's id for a fresh invoke is refused as well — call `recover_invoke`, or start with a new id;
- cancelling a recovery is terminal by default: the checkpoint and the orphan entry are removed. Pass `~on_cancel:\`Keep_checkpoint` to keep both, so a host can stop a slow recovery and retry later (the retry is at-least-once from the last completed batch);
- the checkpoint records the agent actually running the batch, so a run recovered after a handoff continues as the target agent;
- the system prompt and static tool set are replayed as recorded, and `schema_version` 2 checkpoints also replay the workspace, appendix and skill snapshot, so recovery keeps the same path admission and prompt composition; a recorded workspace root that no longer exists refuses recovery instead of falling back to a different workspace (dynamic `tool_search` promotions and caller steering queues are not replayed);
- a checkpoint whose `schema_version` is newer than the runtime understands is refused; if its shape cannot be decoded, the row is kept at startup and the refusal names the version.

A run suspended for approval keeps its checkpoint and records the decision it waits for, so a crash while it waits does not lose the run. The approvals row owns that decision and `Runtime.resume_approval` is its path; while the decision is open, `recover_invoke` refuses the run and points at `resume_approval`. Applying the decision removes the checkpoint. Checkpoint writes are best-effort: a failure is logged and published as `Invoke_checkpoint_failed`, but the run continues and that step is not recoverable.

Durability covers `invoke` and `invoke_content` (and `invoke_async`, which forwards). `invoke_structured`, `invoke_generate`, `invoke_parallel` and workflow `Agent_call` steps are not checkpointed by this mechanism. A `save=false` run that uses durability still writes its conversation to the checkpoint table.

In Python, the method surface is `invoke(..., durable=True, invoke_id=..., save=..., update_current=...)`, `recover_invoke(invoke_id, save=..., update_current=..., on_cancel="discard" | "keep_checkpoint")`, `list_orphaned_invokes()`, `list_orphaned_invoke_infos()`, `inspect_orphaned_invoke(invoke_id)`, `restore_orphaned_invoke(invoke_id)` and `discard_orphaned_invoke(invoke_id)`. `save` and `update_current` mean the same thing as in OCaml, and `on_cancel="keep_checkpoint"` leaves a cancelled recovery recoverable. The Python binding does not expose `cancellation_token`, `on_chunk`, `on_tool_event`, `workspace` or `system_prompt_appendix` on these calls; use `invoke_stream` for incremental output.

### Structured output

`Runtime.invoke_structured` returns schema-validated JSON instead of free-form text. The function signature:

```ocaml
val Runtime.invoke_structured :
  runtime ->
  agent_id:string ->
  message:string ->
  response_schema:Yojson.Safe.t ->
  ?max_repair_attempts:int ->
  ?cancellation_token:cancellation_token ->
  ?conversation:conversation ->
  ?system_prompt_appendix:string ->
  ?on_tool_event:(event -> unit) ->
  ?on_repair_attempt:(int -> error_category -> conversation -> unit) ->
  unit ->
  (structured_invoke_result, error_category * conversation) result
```

The return type `structured_invoke_result` carries the validated JSON plus the raw LLM response, the full conversation, and the repair-loop attempt count:

```ocaml
type structured_invoke_result = {
  value : Yojson.Safe.t;          (* schema-validated JSON *)
  raw_response : llm_response;   (* original LLM reply (debugging / token accounting) *)
  conversation : conversation;   (* full conversation history including repair turns *)
  attempts : int;                (* 1 = happy path; >1 = repair-loop fired *)
}
```

The repair loop fires when `Json_extract.extract_json_from_text` fails to parse valid JSON from the LLM text, or when the parsed JSON fails schema validation via `Validation.validate_tool_input_result`. Up to `max_repair_attempts` (default 3) retries are issued with user-feedback messages appended to the conversation. A cancellation token check at the top of each iteration prevents unbounded LLM calls.

**Tool execution + structured output (v0.7.4+)**: When the agent has registered tools AND you need validated JSON, the runtime automatically routes to `Engine.run_agent_structured` — a two-phase pattern:

1. **Phase 1**: Full ReAct loop runs the agent with tools (bash, http, custom) until the LLM produces a final text response.
2. **Phase 2**: The complete conversation history (including all tool call results) is passed to a separate structured LLM call that extracts and validates JSON against `response_schema`.

This pattern matches LangGraph's `create_react_agent(response_format=)` approach. It works across all LLM providers (OpenAI, Anthropic, Ollama, custom) without requiring provider-specific `tools + response_format` support (which is unreliable on non-OpenAI providers — see CrewAI issue #5472).

**Native structured output (v0.7.5+)**: OpenAI and Anthropic providers now use their native structured output modes instead of the text-injection fallback. OpenAI sends `response_format: {type: json_schema, json_schema: {name, schema, strict: true}}` for strict JSON schema enforcement. Anthropic sends `output_config: {format: {type: json_schema, schema}}`. Ollama and Custom providers continue to use the text-injection fallback (prompt-based JSON extraction with schema validation), as they may not support strict JSON schema mode.

```ocaml
match Runtime.invoke_structured rt
    ~agent_id:"env-detector"
    ~message:"Inspect the project and report the runtime environment"
    ~response_schema:(`Assoc [
      ("language", `String "OCaml");
      ("ocaml_version", `String "5.x.x");
      ("dune_version", `String "3.x.x");
    ]) () with
| Ok { value; _ } -> Yojson.Safe.to_string value
| Error (err, _conv) -> Printf.eprintf "Error: %s" (Types.error_category_to_string err)
```

If the agent has no tools (`config.tools = []`), `invoke_structured` uses the lightweight `run_structured` path directly — no ReAct loop, single LLM call. Set `?on_tool_event` to observe tool calls during the ReAct phase.

### Streaming example

```ocaml
Runtime.invoke rt ~agent_id:"my-agent" ~message:"Tell me a story"
  ~on_chunk:(fun chunk ->
    Printf.printf "%s%!" chunk.text)
  ()
```

### Async invocation

`Runtime.invoke_async` runs the invocation in a background fiber and returns immediately with an `invoke_handle` you can use to await, cancel, or poll the result. See [invoke_context](invoke_context.md) for full details.

```ocaml
val Runtime.invoke_async :
  runtime ->
  agent_id:string ->
  message:string ->
  ?workspace:Workspace.workspace ->
  ?cancellation_token:cancellation_token ->
  ?conversation:conversation ->
  ?on_tool_event:(event -> unit) ->
  ?on_chunk:(llm_response_chunk -> unit) option ->
  ?enable_handoff:bool ->
  ?system_prompt_appendix:string ->
  ?context:Invoke_context.invoke_context ->
  ?update_current:bool ->
  ?save:bool ->
  unit ->
  Invoke_context.invoke_handle
```

The handle functions:

```ocaml
val Invoke_context.invoke_handle_await :
  invoke_handle ->
  (invoke_result, error_category * conversation) result

val Invoke_context.invoke_handle_cancel : invoke_handle -> unit
val Invoke_context.invoke_handle_status : invoke_handle -> invoke_status
```

```ocaml
let handle = Runtime.invoke_async rt ~agent_id:"researcher"
  ~message:"Find recent papers on OCaml effects" () in
(* Do other work while the agent runs in the background ... *)
match Invoke_context.invoke_handle_await handle with
| Ok result ->
  Printf.printf "Done: %s\n" (result.response.text |> Option.value ~default:"")
| Error (err, _) ->
  Printf.eprintf "Failed: %s\n"
    (Types.error_category_to_yojson err |> Yojson.Safe.to_string)
```

### Shutting down the runtime

```ocaml
val Runtime.close : runtime -> int   (* returns exit code *)
```

`Runtime.close` also stops every MCP server child spawned through `Runtime.mcp_server`; the returned integer is the exit code, and a non-zero value means a child process refused to exit cleanly.

## Python dispatch-queue: invoke_start / invoke_poll / invoke_cancel

The Python binding provides a non-blocking dispatch-queue trio for cancellation-safe invoke from Python. Blocking `Runtime.invoke` holds the OCaml lock for the entire ReAct loop, which means Python callbacks cannot cancel while the lock is held. The dispatch-queue trio is the only correct isolation path for cancellation from Python.

### API

```python
# Start an invocation — returns a handle id (string)
handle_id: str = rt.invoke_start(agent_id, message, *, save=None, update_current=None)

# Poll for results — returns a dict with status: "pending" / "ok" / "error" / "cancelled"
result: dict = rt.invoke_poll(handle_id, timeout_ms=0)

# Cancel the invocation
rt.invoke_cancel(handle_id) -> None
```

### Usage example

```python
from par_runtime import Runtime
import json

config = json.dumps({"persistence": {"tag": "sqlite", "contents": ":memory:"}})

with Runtime(config) as rt:
    # Start a long-running invocation
    handle = rt.invoke_start("my-agent", "Research OCaml 5 effects")

    # Poll until done
    while True:
        result = rt.invoke_poll(handle, timeout_ms=100)
        status = result.get("status")
        if status == "ok":
            print(f"Done: {result['text']}")
            break
        elif status in ("error", "cancelled"):
            print(f"Failed: {result}")
            break
        # status == "pending" — do other work, then poll again

    # Or cancel from another thread/fiber
    # rt.invoke_cancel(handle)
```

### Terminal poll consumes the handle

A poll that returns a terminal status (`ok`, `error`, or `cancelled`) consumes the handle. After a terminal poll, the handle is no longer valid and further calls to `invoke_poll` or `invoke_cancel` on it will return an error. This is by design: it prevents double-consumption of results.

### When to use the trio vs blocking invoke

| Pattern | Use when |
|---------|----------|
| `rt.invoke(agent_id, message)` | Simple synchronous call, no cancellation needed |
| `rt.invoke_start` / `invoke_poll` / `invoke_cancel` | Need cancellation from Python, or need to do other work while the agent runs |
| `Runtime.invoke_async` (OCaml) | OCaml-side async with `invoke_handle_await` / `invoke_handle_cancel` |

The trio and `invoke_async` solve the same problem (non-blocking invoke with cancellation) on their respective surfaces. The trio exists because Python's `invoke` holds the OCaml lock for the full loop, making Python-side cancellation impossible without a separate dispatch path.

## Tool registration

### tool_descriptor

```ocaml
type tool_descriptor = {
  name : string;
  description : string;
  input_schema : Yojson.Safe.t;     (* JSON Schema format *)
  output_schema : Yojson.Safe.t option;  (* optional JSON Schema for tool output *)
  permission : tool_permission;     (* default Allow *)
  timeout : float option;
  concurrency_limit : int option;
  on_update : (string -> unit) option;  (* optional progress callback *)
  cache_control : cache_control option;  (* optional prompt-caching breakpoint *)
}
```

### Handler function signature

A tool handler receives JSON input and a cancellation token and returns a `handler_result`:

```ocaml
type handler_fn = Yojson.Safe.t -> Types.cancellation_token -> Types.handler_result

type handler_result =
  | Success of Yojson.Safe.t
  | Error of {
      category : error_category;
      message : string;
      retryable : bool;
      metadata : (string * Yojson.Safe.t) list;
    }
  | Handoff of {
      target_agent_id : string;
      carry_context : bool;
      task : string option;
    }
```

### Runtime.register_tool

```ocaml
val Runtime.register_tool :
  runtime ->
  name:string ->
  description:string ->
  input_schema:Yojson.Safe.t ->
  handler:handler_fn ->
  ?output_schema:Yojson.Safe.t ->
  ?permission:tool_permission ->
  ?timeout:float ->
  ?concurrency_limit:int ->
  ?on_update:(string -> unit) option ->
  ?cache_control:cache_control option ->
  unit ->
  (tool_binding, error_category) result
```

`tool_binding` contains `descriptor` (for `agent_config.tools`) and `handler` (already registered with the registry):

```ocaml
type tool_binding = {
  descriptor : tool_descriptor;
  handler : Yojson.Safe.t -> cancellation_token -> handler_result;
}
```

### Tool registration example

```ocaml
(* Define a calculator tool *)
let calc_tool = Runtime.register_tool rt
  ~name:"calculator"
  ~description:"Evaluate a math expression"
  ~input_schema:(`Assoc [
    ("type", `String "object");
    ("properties", `Assoc [
      ("expression", `Assoc [
        ("type", `String "string");
        ("description", `String "The math expression to evaluate");
      ])
    ]);
    ("required", `List [`String "expression"]);
  ])
  ~handler:(fun input token ->
    match input with
    | `Assoc fields ->
      (match List.assoc_opt "expression" fields with
       | Some (`String expr) ->
         (try
           let result = float_of_string expr in
           Types.Success (`Float result)
         with _ ->
           Types.Error {
             category = Types.Invalid_input "Invalid expression";
             message = "Could not parse expression";
             retryable = false;
             metadata = [];
           })
       | _ -> Types.Error {
           category = Types.Invalid_input "Missing expression";
           message = "Expression field is required";
           retryable = false;
           metadata = [];
         })
    | _ -> Types.Error {
        category = Types.Invalid_input "Invalid input";
        message = "Input must be a JSON object";
        retryable = false;
        metadata = [];
      })
  ()
```

## ReAct loop

The agent execution core is `Par.Engine.run_agent`:

1. Build the conversation (system prompt + user message).
2. Apply `context_strategy` (if configured) to manage the context window.
3. Send the `on_before_llm` hook through the middleware chain.
4. Call the LLM provider to get a response.
5. Send the `on_after_llm` hook through the middleware chain.
6. If the response contains `tool_calls`, execute each tool in order:
   - Look up the tool descriptor.
   - Resolve the handler from the `Tool_registry`.
   - Execute the tool (with `on_before_tool` / `on_after_tool` hooks).
   - Append the tool result to the conversation.
7. Recurse until `finish_reason` is `Stop` or `max_iterations` is reached.

Before each provider request the engine normalizes non-object tool arguments to
`{}` and validates tool-call/tool-result pairing. This check is provider-agnostic:
a custom provider that would accept an unpaired history is still rejected,
because the same conversation may later be replayed through OpenAI or Anthropic.
A malformed caller-supplied conversation returns `Invalid_input` with the
offending tool_call id/name instead of a provider 400.

### max_iterations behavior

When the iteration count reaches `max_iterations`, `run_agent` returns `Result.Error (Internal "Max iterations exceeded")`.

### on_max_tokens behavior

**v0.6.x behavior change**: As of v0.6.x, `on_max_tokens` is an option type. `None` (the new default) means Auto — the engine resolves the policy at runtime based on the effective tool set: `Continue` for tool-less agents (long-output generation mode), `Return_partial` for tool-bearing agents (backwards-compatible default). An explicit `Some Return_partial` / `Some Retry` / `Some Continue` always overrides Auto. The same Auto logic applies to `max_continuation_chunks`: `None` means unbounded for tool-less agents and 3 for tool-bearing.

When the LLM returns `finish_reason=Max_tokens` (truncated response), the behavior depends on `agent.on_max_tokens`:

- `Return_partial` (default): If the truncated response has non-empty text, preserve it and return `Ok` with the partial result. Empty truncations retain error/retry behavior.
- `Retry`: Preserve the truncated message for context, then re-enter the ReAct loop (bounded by `max_iterations`).
- `Continue`: Inject a "continue from where you stopped" follow-up, concatenate chunks until `finish_reason=Stop`. Capped by `max_continuation_chunks` (default 3). A diminishing-returns guard stops if a chunk adds fewer than 500 characters.

A `Llm_response_truncated` event is emitted on every truncation for observability.

## System prompt design guidance

- Pin the agent's role and capability boundaries up front.
- List the available tools and the scenarios where each one fits.
- Specify the output format requirement (JSON, plain text, and so on).
- For tasks that need multi-step reasoning, prompt the agent to think step by step.

```ocaml
system_prompt = {|
  You are a data analysis assistant. You have access to a calculator tool.
  When asked to compute something:
  1. Identify the mathematical expression
  2. Use the calculator tool
  3. Present the result clearly

  Always show your reasoning step by step.
|}
```

## System prompt templates

When the system prompt needs to vary per invocation (injecting the agent id, the runtime id, the available tool list, or user-supplied variables), reach for `system_prompt_template` instead of a plain `system_prompt`. Added as the `agent_config.system_prompt_template` field, it ships mustache-style `{{variable}}` substitution without pulling in a templating dependency.

### The template type

```ocaml
type system_prompt_template = {
  template : string;        (* Body text with {{var}} placeholders *)
  variables : string list;  (* Every placeholder the template may use *)
  required : string list;   (* Subset of `variables` that must be supplied *)
}
```

`variables` is the complete set of names the renderer recognizes. `required` is the subset that must be present at render time; omitting a required variable returns `Error` rather than silently substituting an empty string. Keeping the two lists separate lets a template declare optional niceties (a user's locale, a session tag) alongside hard requirements (the agent id).

### render_context

The renderer pulls values from a `render_context` record. The runtime builds one internally; if you call `Template.render` by hand you construct it yourself.

```ocaml
type render_context = {
  agent_id : string;
  runtime_id : string;
  user_variables : (string * Yojson.Safe.t) list;
  available_tools : string list;
}
```

`agent_id` and `runtime_id` are always available. `available_tools` is the list of tool names registered on the agent. `user_variables` is where caller-supplied values land. The renderer consults all four when resolving a `{{name}}`.

### Rendering

```ocaml
val Template.render :
  template:string ->
  variables:(string * Yojson.Safe.t) list ->
  required:string list ->
  context:render_context ->
  (string, Types.error_category) result

val Template.effective_system_prompt :
  Types.agent_config ->
  runtime_id:string ->
  (string, Types.error_category) result
```

`Template.render` is the low-level entrypoint. `effective_system_prompt` is the convenience wrapper: pass an `agent_config` and a `runtime_id`, and it returns the final string the Engine will send to the LLM. If `system_prompt_template` is `None`, it falls back to the plain `system_prompt` field, so existing agents keep working unchanged.

### When to use a template

Use a template when any of these apply:

- The prompt must reference the agent id or runtime id, and you do not want to interpolate by hand.
- The prompt needs per-call variables (user locale, session metadata, dynamic examples) that the caller supplies.
- You want the renderer to enforce required variables at startup rather than discovering a missing value mid-conversation.

Stick with a plain `system_prompt` when the text is static. A template with an empty `variables` list buys nothing and adds a render step.

### Example

```ocaml
let agent = {
  Types.id = "support";
  system_prompt = Types.stable_prompt "You are a helpful assistant.";   (* fallback *)
  system_prompt_template = Some {
    template = {|
      You are {{role}}, assisting agent {{agent_id}} on runtime {{runtime_id}}.
      Available tools: {{available_tools}}.
      User context: {{user_locale}}.
    |};
    variables = ["role"; "agent_id"; "runtime_id";
                 "available_tools"; "user_locale"];
    required = ["role"; "user_locale"];
  };
  model = (* ... *);
  tools = [];
  max_iterations = 5;
  middleware = [];
  retry_policy = None;
  context_strategy = None;
  resource_quota = None;
  max_execution_time = None;
  early_stopping_method = Types.Force;
  on_max_tokens = None;              (* Auto: Continue (this agent has no tools) *)
  max_continuation_chunks = None;    (* Auto: unbounded (tool-less long-output mode) *)
  tool_timeout = None;
}
```

At invoke time, the renderer substitutes `agent_id`, `runtime_id`, and `available_tools` from the runtime, and pulls `role` and `user_locale` from the per-call `user_variables`. Because both are `required`, a caller that forgets `user_locale` gets an `Error` before the first LLM round trip, not a garbled prompt.

## Context strategy

Long conversations outgrow the model's context window. The `agent_config.context_strategy` field decides how PAR trims a conversation before each LLM call. Leave it as `None` and the runtime applies its default; set it explicitly to override.

### The strategy variant

```ocaml
type context_strategy =
  | Truncate_oldest of { keep_system : bool; min_messages : int }
  | Summarize of { max_tokens : int; summary_model : model_config option }
  | Sliding_window of { max_messages : int; max_tokens : int }
```

`Truncate_oldest` drops the oldest non-system messages until the conversation fits. `keep_system` (default true) pins system messages at the front; `min_messages` is the floor below which nothing else is dropped even if the token estimate is over budget. Reach for this strategy when the recent turns carry the signal and old turns are noise.

`Summarize` compresses earlier turns into a summary message using a second LLM call. `max_tokens` bounds the summary length. `summary_model` optionally routes the summarization call to a cheaper or faster model than the agent's primary model; `None` reuses the agent's own `model_config`. This is the right choice when early context genuinely matters but token budget is tight, at the cost of an extra LLM round trip per summarization.

`Sliding_window` keeps the most recent `max_messages` messages and drops everything older, subject to a `max_tokens` ceiling. It is the cheapest strategy because it never calls another model, and it preserves the tail of the conversation verbatim. An explicit strategy is applied even when the model's context window is unknown; only the ratio-based auto path needs a window.

### How the Engine applies a strategy

Before each LLM round trip, the Engine calls `Context_manager.apply_strategy` on the current conversation. The function either returns the (possibly reduced) conversation or an `Error` if the strategy could not satisfy its constraints (for example, `Truncate_oldest` hitting `min_messages` while still over `max_tokens`).

```ocaml
val Context_manager.apply_strategy :
  ?default_model:Types.model_config ->
  Types.context_strategy -> Types.conversation ->
  Types.llm_service option ->
  on_event:(Types.event -> unit) option ->
  (Types.conversation, Types.error_category) result

val Context_manager.estimate_tokens : Types.conversation -> int
```

`estimate_tokens` is a rough character-divided-by-four heuristic. It is not a tokenizer. Treat the number as advisory when reasoning about budgets.

### The default

`make_agent` leaves `context_strategy = None`. With the default
`context_compression_threshold = Some 0.8`, the engine uses the window-derived
default summarize path. Set an explicit strategy only when you want a fixed
policy. `Summarize { summary_model = None }` uses the running agent model.

For a fixed policy on a small-window model, set an explicit
`Sliding_window`/`Truncate_oldest`; it is applied even if PAR cannot resolve
the model's window.

## Cancellation

First-class cancellation lets you abort a running `invoke` from another fiber. Cancellation is cooperative: the engine checks a token at defined points and returns a typed error with a recoverable conversation.

### cancel_reason

```ocaml
type cancel_reason =
  | User_cancelled
  | Guard_cancelled of string
```

`User_cancelled` is the default when no specific reason is provided. `Guard_cancelled` carries a descriptive string (for example, `"loop-detector"` from an observer callback).

### Cancellation API

```ocaml
val Cancellation.create_token : Eio.Switch.t -> cancellation_token
val Cancellation.request_cancel : cancellation_token -> cancel_reason -> unit
val Cancellation.is_cancelled : cancellation_token -> bool
val Cancellation.check_cancel : cancellation_token -> unit
  (* raises Eio.Cancel.Cancelled if already cancelled *)
val Cancellation.reason : cancellation_token -> cancel_reason option
val Cancellation.with_timeout : float -> cancellation_token ->
  (cancellation_token -> 'a) -> ('a, [ `Cancelled | `Timeout ]) result
```

```ocaml
let token = Cancellation.create_token switch in
(* Request cancellation with a reason from another fiber *)
Cancellation.request_cancel token (Guard_cancelled "loop-detector")
```

### First-cause-wins semantics

`Cancellation.request_cancel` is first-cause-wins: the first call latches the reason; subsequent calls are ignored. This means concurrent cancellation requests don't race over the reason.

### Where cancellation takes effect

The engine checks the cancellation token at three points:

1. **Loop top** (per iteration): before each LLM call, the engine checks `Cancellation.is_cancelled token`. If cancelled, it returns `Error (Cancelled reason, conversation)` immediately.

2. **Before each tool dispatch**: if a tool call is pending and the token is cancelled, the tool is never executed. The model receives a synthetic result: `"[cancelled] Tool call aborted before dispatch — not executed."` This is honest: the tool did not run, so the conversation says so.

3. **Per streaming chunk**: after the user callback fires for each chunk, the token is checked. A mid-stream cancel leaves no partial assistant message in the conversation (atomic materialization).

**Honest limitation**: blocked C reads in the HTTP layer remain bounded by their own HTTP timeouts. Cancellation cannot interrupt a blocking `recv` call; it takes effect at the next check point after the I/O completes.

### Return contract on cancellation

Cancelled runs return:

```ocaml
Error (Cancelled reason, recovered_conversation)
```

The conversation is always provider-replay-valid:

- Dangling `tool_call` ids get synthetic `Tool` messages (so the conversation can be sent back to the provider without errors).
- Mid-execution aborts say *"may have partially completed; verify the effect (e.g. read the file) before retrying"* (side-effect honesty: never assume no-op).

### Provider fallback does not retry cancelled runs

If a provider call fails and the Retry middleware would normally retry, a `Cancelled` error is not retryable. The cancellation propagates cleanly through the middleware chain.

### Resume via ?conversation

The `recovered_conversation` in the error tuple can be passed back via `?conversation` to resume or inspect the state at the point of cancellation:

```ocaml
match Runtime.invoke rt ~agent_id:"my-agent" ~message:"Hello!"
  ~cancellation_token:token () with
| Ok result -> (* ... *)
| Error (Cancelled reason, conv) ->
  Printf.eprintf "Cancelled: %s\n"
    (match reason with
     | User_cancelled -> "user cancelled"
     | Guard_cancelled msg -> msg);
  (* conv is replay-valid — can be passed to ?conversation on next invoke *)
  let _next = Runtime.invoke rt ~agent_id:"my-agent"
    ~message:"Continue where you left off"
    ~conversation:conv () in
  ()
```

### Single-use token

A cancellation token is single-use: reusing a cancelled token insta-cancels the next `invoke`. Create a fresh token for each invocation if you need independent cancellation control.

### Observer-intervention pattern

The `on_tool_event` callback receives events as `unit` (observe-only). To intervene, close over the cancellation token and call `Cancellation.request_cancel` from the callback:

```ocaml
let token = Cancellation.create_token switch in
let loop_count = ref 0 in
Runtime.invoke rt ~agent_id:"my-agent" ~message:"..."
  ~cancellation_token:token
  ~on_tool_event:(fun ev ->
    incr loop_count;
    if !loop_count > 50 then
      Cancellation.request_cancel token (Guard_cancelled "loop-detector"))
  ()
```

This follows the Go-context pattern: the callback observes, the token carries the cancellation intent.

**FFI asymmetry**: Python callbacks cannot cancel while the OCaml lock is held. From Python, the dispatch-queue trio (`invoke_start` / `invoke_poll` / `invoke_cancel`) is the only correct isolation path for cancellation. See the Python section below.

## Agent as Tool (v0.11.0)

`Runtime.register_agent_as_tool` exposes an existing registered agent as a callable tool. The parent agent calls it like any other tool; the child runs with its own fresh conversation, system prompt, metrics, and hooks (isolated `Invoke_context`), then returns its final text and usage stats to the parent, which continues its ReAct loop.

This differs from handoff: handoff *transfers* control (the parent loop ends), while agent-as-tool *returns* control (the parent continues after the child completes).

### Registration

#### OCaml

```ocaml
val Runtime.register_agent_as_tool :
  runtime ->
  agent_id:string ->
  ?tool_name:string ->
  ?description:string ->
  ?max_depth:int ->
  ?inherit_cancellation:bool ->
  unit ->
  (unit, error_category) result
```

Default values:
- `tool_name`: `"agent_" ^ agent_id` (for example, `"agent_researcher"`)
- `description`: auto-generated from the agent's system prompt
- `max_depth`: `3`
- `inherit_cancellation`: `true`

```ocaml
(* Register agent "researcher" as a callable tool *)
Runtime.register_agent_as_tool rt ~agent_id:"researcher" ()

(* With custom tool name and depth limit *)
Runtime.register_agent_as_tool rt
  ~agent_id:"researcher"
  ~tool_name:"research_tool"
  ~description:"Research topics and return findings"
  ~max_depth:2
  ()
```

#### Python

```python
rt.register_agent_as_tool(agent_id, *, tool_name=None, description=None,
                          max_depth=3, inherit_cancellation=True)
```

```python
# Register agent "researcher" as a callable tool
rt.register_agent_as_tool("researcher")

# With custom name and depth limit
rt.register_agent_as_tool("researcher", tool_name="research_tool",
                          description="Research topics and return findings",
                          max_depth=2)
```

### Isolation semantics

Each invocation of an agent-as-tool runs in an isolated `Invoke_context`:

- **Fresh conversation**: the child starts with a new conversation, not the parent's history.
- **Own system prompt**: the child uses its registered `agent_config.system_prompt`, not the parent's.
- **Own metrics and hooks**: tool counts, token usage, and middleware hooks are tracked independently.
- **Return value**: the child's final text response and `usage_stats` are returned as JSON to the parent:
  ```json
  {
    "result": "The research findings are: ...",
    "usage": {
      "prompt_tokens": 1234,
      "completion_tokens": 567,
      "total_tokens": 1801,
      "iterations": 3,
      "tool_calls": 2
    }
  }
  ```
  The parent receives this as a standard tool result and continues its own ReAct loop.

### Handoff vs agent-as-tool

| Aspect | Handoff | Agent as Tool |
|--------|---------|---------------|
| Control flow | Parent loop ends; child takes over | Parent loop continues after child returns |
| Conversation | Shared or carried via `carry_context` | Child starts fresh; parent's conversation unchanged |
| Return value | Parent never sees child's result | Child's result returned as tool output to parent |
| Termination | Child's `finish_reason` ends the whole run | Child completes, parent decides next step |
| Nested calls | Not supported (`enable_handoff=false` when used as tool) | Supported up to `max_depth` |

### Depth limit

Recursion is bounded by `max_depth` (default 3). Each nested agent-as-tool invocation decrements the depth counter. When the limit is exceeded, the tool returns an error:

```
[agent-tool] Maximum agent-tool nesting depth (3) exceeded.
Cannot invoke agent 'researcher' as a tool from within a nested agent call.
Reduce nesting depth or flatten the agent hierarchy.
```

### Cancellation inheritance

When `inherit_cancellation=true` (the default), the child agent shares the parent's cancellation token. Cancelling the parent's `invoke` propagates to all active child agents. When `inherit_cancellation=false`, the child runs independently and is not affected by parent cancellation.

### Event observability

The parent stream receives a single summary event when the child completes, rather than every child tool call and LLM chunk:

```ocaml
Agent_tool_completed {
  tool_name : string;          (* e.g. "agent_researcher" *)
  child_agent_id : string;     (* e.g. "researcher" *)
  iterations : int;            (* child ReAct loop iterations *)
  duration_s : float;          (* wall-clock seconds *)
  usage : usage_stats;         (* child's token usage *)
}
```

All intermediate child events (tool calls, LLM chunks, middleware hooks) are suppressed from the parent stream to avoid noise. Only the summary event fires.

### Approval limitation

If a child agent encounters an `Approval_required` tool result, it does **not** suspend the parent flow. Instead, it converts the approval into an error:

```
[agent-tool] Nested agent cannot await approval. Agent 'researcher' requested
approval for tool 'bash', but agent-as-tool invocations do not support
synchronous approval suspension. Configure the child agent to avoid tools
that require approval, or use handoff instead.
```

This is a design constraint: agent-as-tool must return synchronously to the parent's tool dispatch, and approval suspension would block the parent's ReAct loop indefinitely.

### Usage accounting

The child agent's token usage is independent but reported back to the parent. The parent's `usage_stats` do not include the child's tokens. The child's usage is available in the `Agent_tool_completed` event and in the JSON result body (`result.usage`).

## See also

- [Overview](overview.md) -- SDK architecture overview
- [invoke_context](invoke_context.md) -- Per-call isolation, `invoke_async`, dynamic system prompt
- [Workflow API](workflow.md) -- Workflow orchestration
- [Middleware API](middleware.md) -- Middleware pipeline
- [Memory API](memory.md) -- Cross-session agent memory with FTS5 search
- [MCP client](mcp.md) -- `Runtime.mcp_server` lifecycle, `call_tool`, `read_resource`, `get_prompt`
- [examples/basic_agent.ml](https://github.com/jcz2020/par/blob/main/../examples/basic_agent.ml) -- Complete runnable example

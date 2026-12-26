open Types

type runtime

type agent_dispatch_spec = {
  agent_id : string;
  input : string option;
  workspace : Workspace.workspace option;
  approval_handler : approval_context Approval.approval_handler option;
  blocking_approval : bool;
  conversation : conversation option;
}

type parallel_success = {
  spec : agent_dispatch_spec;
  result : Yojson.Safe.t;
  conversation : conversation;
}

type parallel_invoke_result = {
  successes : parallel_success list;
  failures : (agent_dispatch_spec * error_category) list;
  merged : Yojson.Safe.t option;
}

type invoke_cancel_policy = [ `Discard | `Keep_checkpoint ]
(** What a cancelled recovery does with its durable checkpoint. [`Discard] is
    the historical behaviour: cancellation is terminal and removes the
    checkpoint. [`Keep_checkpoint] leaves the checkpoint and the runtime's
    orphan entry in place, so the run can be recovered again later. *)

val default_event_bus_config : event_bus_config
val default_shutdown_config : shutdown_config
val default_quota : resource_quota
val default_bash_confirm : bash_confirm_config

val create :
  ?persistence:persistence_service ->
  ?tracer:Tracing.tracer ->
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

val close : runtime -> int

val set_tracer : runtime -> Tracing.tracer -> unit
(** Replace the span producer. Used by the C bridge to install a Python
    tracer after [par_init]; hosts should prefer [create ?tracer]. *)

val install_bash_tool :
  ?process_mgr:[> [> `Generic ] Eio.Process.mgr_ty ] Eio.Resource.t ->
  ?clock:[> float Eio.Time.clock_ty ] Eio.Resource.t ->
  ?fs:Eio.Fs.dir_ty Eio.Path.t ->
  runtime -> (unit, error_category) result
(** Idempotent: registers the bash tool with the runtime's configured policy.
    Returns Invalid_input if bash is already installed.
    Must be called after create, before any agent invocation that uses bash.
    A [process_mgr] is required for actual command execution; without it,
    the install registers a handler that will error when invoked.
    A [clock] is required for timeout enforcement; without it, commands
    that exceed [timeout] will run to completion.
    An [fs] (filesystem capability, typically [Eio.Stdenv.fs env]) is required
    so the spawned process can be launched with the cwd validated by
    [Workspace.admit]. Without it, commands would silently run in the parent
    process's cwd, defeating the workspace sandbox. *)

val per_call_registry :
  rt:runtime -> workspace:Workspace.workspace -> Tool_registry.t
(** Build a fresh tool registry for a single invocation where the bash handler
    closes over [workspace] (the effective workspace) rather than [rt.workspace].
    All caller-registered tools are copied as-is; then file tools are rebuilt via
    [rt.file_tools_rebuild] (if set) and the bash handler via [rt.bash_rebuild]
    (set by [install_bash_tool]) against [{ rt with workspace }].

    Used internally by [invoke]/[submit_workflow]/[submit_workflow_async] when
    the caller passes [?workspace]. Exposed for testing and advanced users who
    build their own dispatch path. *)

val register_file_tools_rebuild :
  runtime -> (Workspace.workspace -> (string * Tool_registry.handler_fn) list) -> unit
(** Register a closure that rebuilds the builtin file tools (read/ls/find/grep/
    write/edit) bound to a given workspace. Called by the entity that registers
    builtin tools (e.g. [bin/main.ml]) after [Builtin_tools.builtin_tools] is
    first registered, capturing the Eio switch + net. [per_call_registry] reads
    this so per-call [?workspace] override applies to file tools too. *)

val register_agent :
  runtime -> agent_config -> (unit, error_category) result

val register_agent_as_tool :
  runtime ->
  agent_id:string ->
  ?tool_name:string ->
  ?description:string ->
  ?max_depth:int ->
  ?inherit_cancellation:bool ->
  unit ->
  (unit, error_category) result

val list_agents : runtime -> agent_config list

val make_agent :
  id:string ->
  ?system_prompt:system_prompt ->
  ?system_prompt_template:system_prompt_template option ->
  model:model_config ->
  ?tools:tool_descriptor list ->
  ?max_iterations:int ->
  ?middleware:middleware_hook list ->
  ?retry_policy:retry_policy option ->
  ?context_strategy:context_strategy option ->
  ?resource_quota:resource_quota option ->
  ?max_execution_time:float option ->
  ?early_stopping_method:early_stopping_method ->
  ?on_max_tokens:on_max_tokens_behavior option ->
  ?max_continuation_chunks:int option ->
  ?tool_timeout:float option ->
  ?context_compression_threshold:float option ->
  ?compression_cooldown_messages:int option ->
  ?context_window_override:int option ->
  ?cache_strategy:cache_strategy ->
  ?approval_handler:Types.approval_context Approval.approval_handler option ->
  unit ->
  (agent_config, error_category) result

val register_tool :
  runtime ->
  name:string ->
  description:string ->
  input_schema:Yojson.Safe.t ->
  handler:Tool_registry.handler_fn ->
  ?output_schema:Yojson.Safe.t ->
  ?permission:tool_permission ->
  ?timeout:float ->
  ?concurrency_limit:int ->
  ?on_update:(string -> unit) option ->
  ?cache_control:cache_control option ->
  ?layer:Tool_registry.tool_layer ->
  unit ->
  (tool_binding, error_category) result
(** [layer] defaults to [Tool_registry.Always]. A [Searchable] tool is hidden
    from the provider's tool list when [max_tool_schema_tokens] switches the
    invoke into progressive mode; it becomes callable after [tool_search]
    promotes it. Without a schema budget, the layer has no effect. *)

val register_tool_typed :
  runtime ->
  name:string ->
  description:string ->
  input_schema:Yojson.Safe.t ->
  handler:Tool_registry.handler_fn ->
  ?output_schema:Yojson.Safe.t ->
  ?permission:tool_permission ->
  ?timeout:float ->
  ?concurrency_limit:int ->
  ?on_update:(string -> unit) option ->
  ?layer:Tool_registry.tool_layer ->
  unit ->
  (tool_binding, error_category) result
(** Typed-input convenience wrapper around [register_tool].

    [register_tool_typed] is intended for tools whose input schema is
    produced by a derivation (e.g. [ppx_deriving_jsonschema] and the
    [Jsonschema] strict-mode wrapper). It:

    - rejects any [input_schema] that is not a top-level JSON object
      (`` `Assoc _ ``), returning [Error (Internal "schema must be a
      JSON object")] — this satisfies the FFI guard the agent runtime
      applies to every tool input;
    - applies {!Jsonschema.to_strict_object_schema} to make the
      schema OpenAI-strict-compatible before passing it to
      [register_tool].

    The remaining arguments and return type are identical to
    [register_tool]. *)

(** {1 Dynamic Toolset API} *)

(** These three functions enable runtime mutation of agent toolsets
    without re-registering the whole [agent_config]. Changes propagate
    to in-flight [invoke] calls on their next hashtbl lookup. *)

val update_agent_tools :
  runtime ->
  agent_id:string ->
  add:Types.tool_binding list ->
  remove:string list ->
  (unit, error_category) result
(** Atomically add and/or remove tools on a registered agent.

    - [add] tools have their handlers upserted into the global tool
      registry (existing handlers are replaced, new ones registered)
      and their descriptors appended to the agent's [tools] list.
    - [remove] names are filtered out of the agent's [tools] list.
      The handlers stay in the global registry (other agents may
      reference them); call [unregister_tool] to remove a handler
      globally.
    - [remove] is applied before [add] within the same call, so
      passing the same name in both lets you replace a tool on a
      specific agent.

    Returns [Error (Invalid_input "Agent not found: ...")] if [agent_id]
    is not registered. *)

val set_tool_layer :
  runtime ->
  name:string ->
  layer:Tool_registry.tool_layer ->
  (unit, error_category) result
(** Move an already-registered tool between [Always] and [Searchable].
    Returns [Invalid_input] when [name] is not registered. *)

val unregister_tool :
  runtime ->
  name:string ->
  (unit, error_category) result
(** Remove a tool handler from the global registry.

    Agents that reference this tool keep their descriptor (now stale);
    the engine returns [Internal "Tool handler not registered: ..."]
    at invoke time. To clean up agents, call
    [update_agent_tools ~remove:[name]] per agent.

    Returns [Error (Invalid_input "Tool not registered: ...")] if no
    handler exists under [name]. *)

val set_tool_description_overrides :
  runtime -> (string * string) list -> unit
(** Override tool descriptions by tool name. Pairs of (tool_name, custom_description).
    Applied at [register_agent] time — existing agents are not affected.
    Empty list (default) uses built-in descriptions. *)

val replace_tool :
  runtime ->
  name:string ->
  descriptor:Types.tool_descriptor ->
  handler:Tool_registry.handler_fn ->
  (unit, error_category) result
(** Replace an existing tool's handler AND update its descriptor in
    every agent that references it.

    [name] and [descriptor.name] must match (no implicit rename).
    Every agent whose [tools] list contains a descriptor named [name]
    gets that descriptor replaced with the new one — so LLM-visible
    schema/description updates propagate alongside handler changes.

    Returns [Error] if [name <> descriptor.name], or if no handler
    exists under [name] (use [register_tool] for new tools). *)

(** {1 Skills} *)

val register_skill :
  runtime -> Types.skill_descriptor ->
  (Types.skill_binding, error_category) result
(** Register a skill. A duplicate id is an [Invalid_input] error; use
    {!replace_skill} to apply a rewritten definition. *)

val replace_skill :
  runtime -> Types.skill_descriptor ->
  (Types.skill_binding, error_category) result
(** Replace an existing skill's descriptor and activation function. Unlike
    {!Skill_registry.replace}, the rewritten frontmatter (prompt override,
    tool filter, trigger) takes effect too. An unknown id is an
    [Invalid_input] error. *)

val unregister_skill : runtime -> string -> (unit, error_category) result
(** Remove a skill by id and drop it from the manually activated list. An
    unknown id is an [Invalid_input] error. This is the counterpart of
    {!register_skill} that makes a rewritten skill set apply without a
    process restart. *)

val list_skills : runtime -> Types.skill_descriptor list

val make_skill :
  id:string ->
  description:string ->
  ?system_prompt_override:skill_prompt_zone ->
  ?tool_filter:Types.tool_filter ->
  ?trigger:Types.skill_trigger ->
  ?expected_output:Yojson.Safe.t ->
  unit ->
  (Types.skill_descriptor, error_category) result

(** {1 Skill activation (internal)} *)

val compute_active_skill_effects :
  ?user_skills:string list -> runtime -> string -> Types.skill_effect list

val get_active_skill_ids :
  ?user_skills:string list -> runtime -> string -> string list

val compose_skill_effects : Types.skill_effect list -> Types.skill_effect

val apply_skill_effect_to_config :
  Types.skill_effect -> Types.agent_config -> Types.agent_config

(** {1 Agent invocation} *)

(** [invoke_content rt ~agent_id ~content ...] invokes an agent with rich
    user content — a list of [Types.content_block] values, which may mix
    text and images. Use this for multimodal input; [invoke] is the
    string-only convenience wrapper around it.

    Tool protocol blocks are rejected with [Invalid_input] before any provider
    call; tool results belong to the engine, not to user input.

    Both entry points share one implementation: [invoke] delegates here with
    the message wrapped as a single text block, so there is exactly one
    code path and no divergent behaviour between them.

    The durability parameters ([?durable], [?invoke_id]) behave as documented
    on {!invoke}. *)
val invoke_content :
  runtime ->
  agent_id:string ->
  content:Types.content_block list ->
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
(** [~durable:true] checkpoints the invoke after every completed tool batch, so
    a crashed process can resume it with {!recover_invoke}. On terminal cleanup failure a
    completed invoke returns [Error (error, final_conversation)] and publishes
    [Invoke_checkpoint_failed]. With SQLite, save the final conversation again
    on the same runtime once storage is writable. This retries any pending
    checkpoint retirement without invoking the model or tools.

    [~invoke_id] names the run and implies [~durable:true]. Supply one when the
    caller must be able to recover the run after a crash: the id is otherwise
    minted and only visible in the result, which a crashed process never
    returns. Durability requires a real persistence backend; the noop service
    is rejected rather than silently checkpointing into nothing.

    A run suspended for approval is not recoverable through {!recover_invoke};
    the approvals row owns that state and {!resume_approval} resumes it. *)
val invoke :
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

(** [invoke_async rt ...] runs [invoke] in a background fiber and returns
    immediately with an [Invoke_context.invoke_handle]. Use the handle to
    [await], [cancel], or poll [status]. The fiber is forked under
    [rt.cancellation_root], mirroring [submit_workflow_async].

    [~save] and [~update_current] mirror {!invoke}: pass [~update_current:false]
    and [~save:false] for a branch/background call that must not replace the
    parent's current conversation or persist into its session. *)
val invoke_async :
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
  Invoke_context.invoke_handle

(** Long-output pure generation API (plan §3.1.2).

    Use for: long text artifacts (PRDs, HTML mockups, plans, docs) where no
    tool calls are needed. Skips the ReAct loop entirely.

    Reuses: session store, event bus, LLM-service abstraction, skill/prompt
    management. Skips: ReAct iteration budget, per-iteration max_execution_time.

    @param agent_id resolves a registered agent (must have tools = [])
    @param message the prompt / user message
    @param max_output_tokens optional per-call cap; continuations accumulate beyond this
    @param total_timeout optional wall-clock cap on entire generation
    @param on_tool_event observation callback for events (Llm_request_sent,
           Llm_response_received, Llm_response_truncated, Generate_continuation)
    @param on_chunk optional streaming callback
*)
val invoke_generate :
  runtime ->
  agent_id:string ->
  message:string ->
  ?max_output_tokens:int ->
  ?total_timeout:float ->
  ?save:bool ->
  ?update_current:bool ->
  ?on_tool_event:(event -> unit) ->
  ?on_chunk:(llm_response_chunk -> unit) ->
  ?system_prompt_appendix:string ->
  unit ->
  (generate_result, error_category * conversation) result

val invoke_structured :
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

val embed : runtime -> string list -> (float array list, error_category) result

val invoke_with_rag :
  runtime ->
  agent_id:string ->
  message:string ->
  ?k:int ->
  ?vector_store:Vector_store.t ->
  unit ->
  (invoke_result * Vector_store.document list, error_category) result

val submit_task :
  runtime ->
  ?priority:int ->
  ?timeout:float ->
  task_input ->
  Task_id.t

val get_task_status :
  runtime ->
  Task_id.t ->
  (task_status option, error_category) result

val cancel_task : runtime -> Task_id.t -> (unit, error_category) result

val approve_task : runtime -> Task_id.t -> approver:string -> (unit, error_category) result

val resume_approval :
  rt:runtime ->
  run_id:string ->
  outcome:Approval.approval_outcome ->
  approver:string ->
  (unit, error_category) result
(** [resume_approval ~rt ~run_id ~outcome ~approver] applies an external
    approver's decision to a previously suspended invoke.

    Use the [run_id] from [invoke_result.approval_pending] (populated
    when [Runtime.invoke] returned Ok with the conversation in a
    suspended state — i.e. an async / webhook approval handler was
    triggered and the engine suspended the ReAct loop).

    Outcomes:
    - [Approved]: re-dispatches the agent; the approval_handler is
      replaced with a [Sync_local] that returns [Approved], so the
      engine's ReAct loop resolves synchronously.
    - [Modified { new_input }]: same re-dispatch path; the modified
      new_input is the outcome returned by the handler (the engine's
      execute_approval Modified branch reruns the tool with it).
    - [Escalated { target }]: same re-dispatch path with the escalated
      outcome; engine routes to the target agent.
    - [Rejected { reason }] / [Timeout]: emits the corresponding event,
      deletes the pending row, returns [Ok ()] WITHOUT re-dispatching.
      The conversation remains in its suspended snapshot.

    Returns:
    - [Ok ()] on successful outcome application (including terminal outcomes).
    - [Error (Invalid_input _)] if [run_id] not found or auto-expired on read.
    - [Error (Invalid_input _)] if the agent_id stored at suspend time is
      no longer registered on this runtime.
    - [Error (Internal _)] if persistence load fails or re-dispatch raises.

    Wave 3 simplification: the re-dispatch appends a synthetic user
    message and uses a fresh cancellation token; the original invoke's
    token cannot be recovered from the persisted snapshot. Wave 5 tests
    will validate end-to-end semantics. *)

val submit_workflow :
  runtime ->
  ?workspace:Workspace.workspace ->
  ?inputs:(string * Yojson.Safe.t) list ->
  workflow ->
  (Workflow_run_id.t, error_category) result
(** Submit a workflow for execution, returning its run id immediately.
    [?inputs] are merged into (and override) [wf.def.variables] for this
    run only — the workflow definition itself is not mutated. Lets the
    same workflow definition be parameterized differently per run without
    callers having to copy-and-modify the record.

    SYNCHRONOUS: blocks the caller fiber until the workflow reaches a
    terminal state (Completed/Failed) or suspends at Human_approval.
    For long-running workflows prefer [submit_workflow_async]. *)

val submit_workflow_async :
  runtime ->
  ?workspace:Workspace.workspace ->
  ?inputs:(string * Yojson.Safe.t) list ->
  workflow ->
  (Workflow_run_id.t, error_category) result
(** Fire-and-forget variant of [submit_workflow]. Forks execution in a
    background fiber and returns the run id immediately. Track progress
    via [get_workflow_status] or subscribe to events on the runtime's
    event bus (Workflow_started/step_completed/completed/failed,
    Approval_requested). Suitable for long-running workflows where the
    caller cannot afford to block. *)

type workflow_submission

val prepare_workflow_submission :
  runtime ->
  ?workspace:Workspace.workspace ->
  ?inputs:(string * Yojson.Safe.t) list ->
  workflow ->
  (workflow_submission, error_category) result
(** Allocate and validate a run without executing it. Hosts that own their
    own scheduling loop can read {!workflow_submission_id} and invoke
    {!run_workflow_submission} from a dedicated work item. *)

val workflow_submission_id : workflow_submission -> Workflow_run_id.t
val run_workflow_submission : workflow_submission -> unit

val invoke_workflow_sync :
  runtime ->
  ?workspace:Workspace.workspace ->
  ?inputs:(string * Yojson.Safe.t) list ->
  workflow ->
  (workflow_result option, error_category) result
(** Convenience wrapper: calls [submit_workflow] (sync, which blocks the
    caller fiber until terminal state or suspension) then maps the run id
    to the terminal result. Returns [Some result] on completion, [None]
    on suspension (Human_approval awaiting approve), [Error] on failure.
    Useful for tests and short workflows. For long-running workflows
    where blocking the caller is undesirable, use [submit_workflow_async]
    and track progress via events or [get_workflow_status]. *)

val invoke_parallel :
  rt:runtime ->
  specs:agent_dispatch_spec list ->
  ?parallel_limit:int ->
  ?failure_policy:failure_policy ->
  ?merge_fn:(Yojson.Safe.t list -> Yojson.Safe.t) ->
  ?cancellation_token:cancellation_token ->
  unit ->
  (parallel_invoke_result, error_category) result

val get_workflow_status :
  runtime ->
  Workflow_run_id.t ->
  (workflow_status, error_category) result

val get_workflow_definition_ref :
  runtime ->
  Workflow_run_id.t ->
  (string * int) option
(** Return the immutable [(workflow_id, version)] selected when a run started,
    when known to this runtime process. *)

val cancel_workflow :
  runtime ->
  Workflow_run_id.t ->
  (unit, error_category) result
(** Cancel a workflow run, end its active fibers, persist
    [Wf_failed (Cancelled User_cancelled)], and emit [Workflow_failed].
    Returns [Error (Invalid_input _)] when the id is unknown or terminal. *)

val register_workflow : runtime -> workflow -> (unit, error_category) result
(** Validate and register an immutable [(id, version)] workflow definition.
    Re-registering the same id and version fails instead of overwriting. *)

val get_workflow_definition :
  runtime ->
  id:string ->
  version:int ->
  workflow option

val list_workflow_definitions :
  runtime ->
  workflow_definition_info list

val deprecate_workflow :
  runtime ->
  id:string ->
  version:int ->
  deprecated:bool ->
  (unit, error_category) result
(** Mark a definition deprecated (or reactivate it). Deprecated definitions
    remain runnable by explicit id+version but are skipped by id-only lookup. *)

val unregister_workflow :
  runtime ->
  id:string ->
  version:int ->
  (unit, error_category) result
(** Remove a definition and persist a tombstone so it does not rehydrate. *)

val approve_workflow :
  runtime -> Workflow_run_id.t -> approver:string -> (unit, error_category) result

val resume_workflow :
  runtime -> Workflow_run_id.t -> (workflow_result option, error_category) result

val recover_workflow :
  runtime -> Workflow_run_id.t -> (workflow_result option, error_category) result

val workflow_runtime : runtime -> Workflow_runtime.t
(** The durable, long-running state-machine runtime owned by this runtime. *)

val runtime_id : runtime -> string

val with_trace :
  runtime ->
  name:string ->
  attributes:(string * string) list ->
  (unit -> 'a) ->
  'a

val run_workflow_instance_once :
  runtime ->
  instance_id:string ->
  owner:string ->
  ((workflow_store * bool), error_category) result
(** Claim one fenced lease and drive one durable workflow instance until it
    completes, waits, suspends or is cancelled. *)

val run_workflow_instance_async :
  runtime -> instance_id:string -> unit
(** Fork [run_workflow_instance_once] on the runtime switch. The fabric keeps
    scheduling while this work is in flight. *)
(** Recover a run that was interrupted by a crash. Such a run is left as
    [running] in the store, and [create] rehydrates it and emits
    {!Workflow_orphaned}; nothing resumes automatically, because re-running
    steps that already had side effects is the caller's decision.

    Execution restarts after the last completed step recorded in the
    checkpoint. Control-flow nodes ([Parallel], [Map_reduce], [Conditional],
    [Sub_workflow]) are atomic for recovery: if the checkpoint falls inside one,
    the whole node runs again. A checkpoint with a newer [schema_version] than
    this runtime understands is rejected rather than guessed at. *)

val list_orphaned_invokes : runtime -> (string * string) list
(** Durable invokes rehydrated at startup as orphans, as [(invoke_id, agent_id)].
    These are the only ids {!recover_invoke} accepts. Each one also produced an
    {!Invoke_orphaned} event at [create] time. *)

val list_orphaned_invoke_infos :
  runtime -> (orphaned_invoke_info list, error_category) result
(** The same orphans with the metadata a recovery picker needs: session,
    [updated_at], iteration, message count, estimated context size and whether
    the run is waiting for an approval decision. Newest first by [updated_at];
    ties break on [invoke_id] so the order is stable.

    The checkpoint table is the source of truth, so a row deleted by the host
    directly cannot reappear here. Returns [Error] when the store cannot be
    read; an empty list means there is nothing to recover. *)

val inspect_orphaned_invoke :
  runtime ->
  invoke_id:string ->
  (orphaned_invoke_inspection, error_category) result
(** Load an orphan's conversation and metadata without consuming it. No model
    request and no tool execution happen here. Eligibility matches
    {!recover_invoke}: only ids rehydrated at [Runtime.create] time, never a
    run live in this process, and never a checkpoint from a newer schema. A
    run waiting for an approval decision is inspectable; its [info.status] is
    {!Awaiting_approval}. *)

val restore_orphaned_invoke :
  runtime ->
  invoke_id:string ->
  (orphaned_invoke_inspection, error_category) result
(** Consume an orphan: return its conversation and metadata, and atomically
    remove the checkpoint and this runtime's lease, so no later
    {!recover_invoke} can run it. No model request and no tool execution happen
    here. The host takes ownership of the conversation.

    A run waiting for an approval decision keeps its approvals row, because
    {!resume_approval} still owns that decision; the returned [info.status]
    says so. Use {!discard_orphaned_invoke} to remove the decision as well. *)

val discard_orphaned_invoke :
  runtime -> invoke_id:string -> (unit, error_category) result
(** Remove an orphan through the runtime that owns it. The checkpoint, the
    approvals row recorded in it (when the run was waiting for a decision) and
    this runtime's lease are removed in one persistence transaction; the
    in-memory orphan entry is dropped only after that succeeds, so the store
    and the runtime cannot disagree.

    A missing checkpoint row still lets the runtime entry and lease be
    cleared: the row may have been deleted outside the runtime. *)

val recover_invoke :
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
(** Resume a durable invoke that was interrupted by a crash. The semantics are
    at-least-once: steps recorded before the checkpoint do not run again, and a
    tool that was executing when the process died runs again.

    Only ids rehydrated at [Runtime.create] time are eligible, and an invoke
    still in flight in this process is refused, because recovering a live run
    would execute it twice. A checkpoint from a newer schema is refused rather
    than guessed at.

    The checkpointed workspace, [system_prompt_appendix] and skill list are
    replayed so the resumed run keeps admitting and composing the same context.
    Explicit arguments win; a recorded workspace whose root no longer exists is
    an error rather than a silent fallback to the runtime default. Caller
    callbacks ([on_tool_event], [on_chunk]), steering and follow-up queues are
    not part of the checkpoint and must be supplied again when needed.

    [on_cancel] defaults to [`Discard]: cancelling a recovery removes the
    checkpoint and its orphan entry, as before. [`Keep_checkpoint] keeps both,
    so a host can stop a slow or unwanted recovery and retry it later. The
    checkpoint still describes the last completed tool batch, so a retry is
    at-least-once with respect to the batch that was in flight. *)

val tool_registry : runtime -> Tool_registry.t

val bash_policy : runtime -> (module Bash_policy.POLICY)
(** The bash trust-boundary policy passed to [create], used by
    [install_bash_tool] to filter invocations. *)

val workspace : runtime -> Workspace.workspace
(** The workspace (path-admission authority) created from CWD at
    [create] time. Used to thread path-admission into tools that
    need it (e.g. [Builtin_tools.builtin_tools]). *)

val memory_service : runtime -> Types.memory_service option
(** The memory service if configured at [create] time. Use this to
    build app-layer tools that read/write structured data (e.g.
    plan_read / plan_write). Returns [None] when no memory backend
    is configured. *)

val cancellation_root : runtime -> Eio.Switch.t
(** The root switch passed to [create]. Useful for spawning
    cancellation tokens in tests and external tools. *)

val has_pending_eio_activity : runtime -> bool
(** Whether runtime-owned background work must continue to be scheduled while
    an embedding event loop is otherwise waiting for the next request. *)

val mcp_servers : runtime -> (Mcp_types.server_id, Mcp_server.t) Types.protected_hashtbl

val mcp_server : runtime -> Mcp_types.server_id -> (Mcp_server.t, error_category) result

val mcp_tool_descriptors : runtime -> Types.tool_descriptor list
(** The tools exposed by the MCP servers configured on this runtime.

    Pass the ones an agent should advertise to {!make_agent}; the matching
    handlers are already in every per-call registry, so an advertised MCP tool
    is callable. Names are the server's own, so a name an explicitly
    registered tool already uses keeps the explicit tool.

    Selection is explicit on purpose: MCP servers can expose many tools, and
    advertising all of them to every agent would work against
    [max_tool_schema_tokens]. *)

val mcp_tool_bindings : runtime -> Types.tool_binding list
(** The bindings backing {!mcp_tool_descriptors}: each descriptor paired with
    its MCP handler, ready for {!update_agent_tools} [~add] (GitHub #39).

    Read this *after* {!reload_mcp_servers}: the list reflects the current
    server set, and each handler routes to the instance that set owns. Merge
    the result with [~remove:(previous MCP tool names)] so a reloaded server's
    fresh handler replaces the stale one.

    OCaml-only. The Python binding has no [update_agent_tools]; a Python host
    rebuilds the agent from {!mcp_tool_descriptors} instead. *)

val reload_mcp_servers :
  runtime ->
  servers:Mcp_types.server_config list ->
  (Types.tool_descriptor list, error_category) result
(** Reconcile the managed MCP server set with [servers] (GitHub #35).

    Servers are keyed by [Mcp_types.server_name]; duplicate names are an
    [Invalid_input] error. An unchanged config keeps its running instance; a
    new or changed config is spawned, and a removed or changed config's old
    instance is stopped after the new set is up.

    The call is transactional for additions: if any new/changed server fails
    to spawn, the instances spawned by this call are stopped and the runtime
    keeps its previous servers, tools and configs. This holds regardless of the
    [mcp_startup_policy] passed to [create].

    On success the returned list is the full descriptor set now exposed by the
    MCP servers. Agents keep their own [~tools] lists, so merge the change with
    {!update_agent_tools} — pass the previous descriptor names in [~remove]
    and {!mcp_tool_bindings} in [~add], or rebuild the agent.

    In-flight invokes keep the registry snapshot they started with. A tool
    whose server is stopped by the reload fails through the MCP transport error
    path; the caller does not need to cancel anything.

    Requires the runtime to have been created with the MCP dependencies its
    configs need ([?mcp_clock], plus [?mcp_process_mgr] for stdio and
    [?mcp_net] for HTTP). *)

val publish_event : runtime -> event -> unit

val steer : runtime -> string -> unit

val follow_up : runtime -> string -> unit

val drain_steering : runtime -> string list

val drain_followup : runtime -> string list

val has_pending_steering : runtime -> bool

val has_pending_followup : runtime -> bool

val health : runtime -> Types.health_status

val metrics_snapshot : runtime -> (string * int) list

val cancel_stream_requested : runtime -> bool ref

val set_session_id : runtime -> string -> unit

val get_session_id : runtime -> string

val get_default_provider_id : runtime -> string option

val set_default_provider : runtime -> string -> (unit, error_category) result

val set_user_activated_skills : runtime -> string list -> unit
(** Manually activate skills by id, regardless of their trigger type.
    Adds the given ids to the active set; effects compose with auto-triggered
    skills (last-override-wins for system_prompt, intersection for tool_filter).
    Ids not present in the registry are silently ignored at activation time. *)

val clear_user_activated_skills : runtime -> unit
(** Clear the manual activation set. *)

val get_user_activated_skills : runtime -> string list
(** Current manually-activated skill ids. *)

val record_llm_success : runtime -> unit

val record_llm_error : runtime -> error_category -> unit

val record_tool_invocation : runtime -> unit

val record_task_completed : runtime -> unit

val record_task_failed : runtime -> unit

val register_tool_call_hook : runtime -> Hook.tool_call_hook -> unit

val clear_tool_call_hooks : runtime -> unit

val run_tool_call_hooks : runtime -> Hook.tool_call_context -> Hook.chain_result

val save_conversation : runtime -> ?conversation:conversation -> ?session_id:string -> ?scope:string -> unit -> (unit, error_category) result

val load_conversation : runtime -> string -> (Types.conversation option, error_category) result

val load_most_recent_conversation : runtime -> ?scope:string -> unit -> ((string * Types.conversation) option, error_category) result

val list_conversations :
  runtime -> ?scope:string -> ?limit:int -> unit ->
  (Types.conversation_summary list, error_category) result

val delete_session :
  runtime -> string -> (Types.session_delete_result, error_category) result
(** Delete a session atomically across its conversation, messages/search
    entries, persisted events and task metadata, and SDK-owned durable-invoke
    checkpoints, leases, and pending approvals. A missing session is an
    idempotent success with zero counts. The returned [invoke_ids] and
    [approval_run_ids] let a host clean up its own side tables. Deleted
    session ids are tombstoned so concurrent/in-flight saves fail closed and
    cannot recreate the session. *)

val search_conversation_history :
  runtime -> ?scope:string -> ?session_id:string -> ?limit:int -> string ->
  (conversation_search_hit list, error_category) result
(** Full-text search over stored conversation messages, best match first.
    [limit] defaults to 10 (clamped to 1..100). Empty or whitespace-only
    queries return [Ok []]. [scope] filters by the conversation's scope;
    [session_id] restricts the search to one conversation.

    Search covers the per-message store. Sessions still in the v1 single-blob
    layout are indexed by {!reindex_conversation_search} or by their next save. *)

val reindex_conversation_search :
  runtime -> ?scope:string -> unit -> (int, error_category) result
(** One-time upgrade helper: migrate v1 sessions into the per-message store and
    the search index, returning how many sessions were migrated. Idempotent;
    sessions already in the v2 layout are skipped. *)

val load_tool_result :
  runtime -> ?session_id:string -> tool_call_id:string -> unit ->
  (string option, error_category) result
(** The stored text of a finished tool call, looked up by [tool_call_id] (from
    [Tool_completed] or [Tool_invoked]). [session_id] defaults to the current
    invoke context, then the runtime session. Returns [None] when the result is
    not stored (no persistence, [~save:false], or an unknown id). Rich content
    such as images is only in the conversation; this returns text. *)
(** List sessions from the conversations table, newest first.

    Unlike [Sqlite_persistence.load_sessions], this does not require the session to
    have events: a forked/branch conversation that was saved but never emitted
    an event is still listed. [limit] defaults to 50. *)

val register_llm_provider : runtime -> string -> llm_service -> (unit, error_category) result
(** Add a provider under [id] to the runtime's provider registry. If [id]
    already exists, returns [`Duplicate_provider id] and the existing service
    is unchanged. The first registered provider becomes the default. *)

val list_llm_providers : runtime -> string list
(** Registered provider ids, sorted. *)

val get_llm_service : runtime -> ?id:string -> unit -> llm_service
(** Look up an LLM service by id. Defaults to the current default
    provider. Raises [Failure _] if [id] unknown or no default set. *)

val quota_state : runtime -> ?agent_id:string -> unit -> Types.quota_state
(** Inspect token-quota accounting for the runtime or one agent. Runtime state
    is shared by every model call; agent state is populated when the agent has
    a [resource_quota]. [remaining_tokens] subtracts both consumed tokens and
    currently reserved in-flight tokens. *)

val list_models : runtime -> ?id:string -> unit -> (string list, error_category) result
(** List available models from a provider. Defaults to the current default. *)

val set_fallback_policy : runtime -> Types.fallback_policy -> unit
(** Set the cross-provider fallback policy for [invoke]. Default: [No_fallback]. *)

val get_fallback_policy : runtime -> Types.fallback_policy

val vector_store : runtime -> Vector_store.t option
(** The vector store configured at [create] time via [?vector_store_backend],
    if any. [None] when no backend was specified. *)

<!-- language: en -->

**English** · [简体中文](https://github.com/jcz2020/par/blob/main/zh/sdk/workflow.md)

> Source-of-truth: the OCaml types in lib/core/types.ml and the engine in lib/core/workflow_engine.ml.

# Workflow API Reference

This document describes the P-A-R SDK's workflow definition, execution, and state management API.

## Overview

A workflow is a multi-step orchestration engine. It composes agent calls, tool calls, and human approvals into a structured execution plan. Workflows support checkpointing and can suspend or resume at human approval points.

## workflow_def and workflow types

The workflow model is split into two records: a serializable definition and a runtime value that may carry an optional completion callback.

```ocaml
(* Serializable definition. Round-trips to JSON via [@@deriving yojson]. *)
type workflow_def = {
  id : string;
  name : string;
  version : int;
  steps : workflow_step;                          (* Entry step *)
  variables : (string * Yojson.Safe.t) list;      (* Template variables *)
  failure_policy : failure_policy;
  parallel_limit : int;
  timeout : float;
}
[@@deriving yojson]

(* Runtime value. Carries the definition plus an optional completion hook.
   Not serializable: on_complete is a closure. *)
type workflow = {
  def : workflow_def;
  on_complete : (workflow_result -> unit) option;  (* Invoked once with the final result *)
}
```

Field access goes through `wf.def`: `wf.def.id`, `wf.def.variables`, `wf.def.steps`, and so on. Only `wf.on_complete` is read directly off the `workflow` record.

To build a workflow, either construct the records directly or deserialize JSON into a `workflow_def` and wrap it:

```ocaml
let wf : workflow = {
  def = { id; name; version = 1; steps; variables;
          failure_policy = Fail_fast; parallel_limit = 4; timeout = 600.0 };
  on_complete = None;
}
```

### failure_policy

```ocaml
type failure_policy =
  | Fail_fast                                     (* Stop on first error, default *)
  | Continue_on_failure                           (* Skip failed steps and keep running *)
  | Conditional of { on_failure : workflow_step } (* Run a compensation step on failure *)
```

### workflow_result

Result returned after a workflow execution completes:

```ocaml
type workflow_result = {
  outputs : (string * Yojson.Safe.t) list;  (* Key-value pair outputs *)
  status : [ `Success | `Partial | `Failed ];
  elapsed : float;                          (* Execution time in seconds *)
  metadata : (string * string) list;        (* workflow_id, workflow_name *)
}
```

If `wf.on_complete` is set, the engine invokes it with this record exactly once when the workflow reaches a terminal state.

## Step types

### workflow_step

```ocaml
type workflow_step =
  | Agent_call of {
      agent_id : string;
      prompt_template : string;           (* Supports {{variable}} templates *)
      response_schema : Yojson.Safe.t option;
    }
  | Tool_call of {
      tool_name : string;
      input : Yojson.Safe.t;              (* {{var}} substitution applied to string leaves *)
    }
  | Parallel of workflow_step list
  | Sequential of workflow_step list
  | Conditional of {
      condition : expression;             (* See the Expression module *)
      then_step : workflow_step;
      else_step : workflow_step option;
    }
  | Map_reduce of {
      over : string;                      (* Variable name to iterate over *)
      step : workflow_step;               (* Applied to each element *)
      reduce : [ `Collect_all | `First_success | `Majority ];
    }
  | Human_approval of {
      prompt_template : string;
      timeout : float;                    (* Approval timeout in seconds *)
      allowed_roles : string list;
    }
  | Sub_workflow of {
      workflow_id : string;
      variables : (string * Yojson.Safe.t) list;
    }
  | With_timeout of {
      timeout : float;                    (* Inclusive deadline for this step *)
      step : workflow_step;
    }
```

### Agent_call

Calls a registered agent. `prompt_template` supports `{{variable_name}}` placeholders:

```ocaml
Agent_call {
  agent_id = "summarizer";
  prompt_template = "Please summarize: {{content}}";
  response_schema = None;  (* optional JSON Schema for schema-validated structured output *)
}
```

The result of an `Agent_call` is a structured JSON value of shape `` `Assoc [("text", `String _); ("tool_calls", `List _)] ``. Downstream steps in a Sequential can reference the parts individually, for example `{{result.text}}` for the assistant text and `{{result.tool_calls}}` for the tool-call array. When `response_schema` is `Some _`, a third key `output` is added with the schema-validated JSON object, and `Conditional` steps can reference nested fields via dot-paths (e.g. `result.output.sentiment`). See [Variables and context propagation](#variables-and-context-propagation) for the full binding rules.

### Tool_call

Calls a registered tool directly. The `input` JSON has `{{variable}}` template substitution applied recursively to every string leaf, so any nested string can reference variables from the workflow context or from prior Sequential steps:

```ocaml
Tool_call {
  tool_name = "calculator";
  input = `Assoc [("expression", `String "{{result.text}}")];  (* substituted from previous step *)
}
```

A literal value (no templates) works too:

```ocaml
Tool_call {
  tool_name = "calculator";
  input = `Assoc [("expression", `String "2 + 3")];
}
```

### Sequential

Executes a list of steps in order. Each completed step propagates its result to all subsequent siblings in the same Sequential (see [Variables and context propagation](#variables-and-context-propagation)):

```ocaml
Sequential [
  Agent_call { agent_id = "agent-a"; prompt_template = "Describe X"; response_schema = None };
  Agent_call { agent_id = "agent-b"; prompt_template = "Critique: {{result.text}}"; response_schema = None };
]
```

In the second step, `{{result.text}}` resolves to the `text` field of the structured result produced by `agent-a`. If the previous step returned a bare string (not an `Assoc`), `{{result}}` resolves to that string directly.

### Parallel

Executes multiple steps concurrently, bounded by the `parallel_limit` semaphore:

```ocaml
Parallel [
  Tool_call { tool_name = "fetch_url"; input = `Assoc [("url", `String "https://a.com")] };
  Tool_call { tool_name = "fetch_url"; input = `Assoc [("url", `String "https://b.com")] };
]
```

### Conditional

Branches on an expression. Expression evaluation uses the workflow's `variables` as its context:

```ocaml
Conditional {
  condition = Greater_than (
    Variable "score", Literal (`Int 80)
  );
  then_step = Agent_call { agent_id = "approver"; prompt_template = "Approve"; response_schema = None };
  else_step = Tool_call { tool_name = "echo"; input = `Assoc [("msg", `String "Rejected")] };
}
```

### Map_reduce

Runs a step against each element of an array variable, then aggregates the results:

```ocaml
(* variables must contain items = ["a", "b", ...] *)
Map_reduce {
  over = "items";
  step = Tool_call { tool_name = "review"; input = `Assoc [("item", `String "{{items}}")] };
  reduce = `Collect_all;
}
```

Each element runs under the workflow's `parallel_limit`. Every element produces
an indexed envelope:

```json
{"index": 0, "status": "ok", "value": "..."}
{"index": 1, "status": "error", "error": ["External_failure", "..."]}
```

Three reduce strategies:

| Strategy | Behavior |
|------|------|
| `Collect_all` | Return every indexed envelope, including failures |
| `First_success` | Return the first successful value; ignore failed entries |
| `Majority` | Return the most frequent successful value; ignore failed entries |

Timeout and cancellation failures are fatal and are returned directly rather
than converted into `Collect_all` entries.

### Human_approval

Suspends the workflow pending human approval. When the timeout elapses, the workflow is automatically marked as failed:

```ocaml
Human_approval {
  prompt_template = "Please review the action: {{action}}";
  timeout = 300.0;        (* 5 minute timeout *)
  allowed_roles = ["admin"; "reviewer"];
}
```

The `allowed_roles` list is captured into the checkpoint at suspension time and enforced by `Runtime.approve_workflow`.

### Sub_workflow

Nests another registered workflow. Variables are merged with the parent:

```ocaml
Sub_workflow {
  workflow_id = "data-processing";
  variables = [("source", `String "input.csv")];
}
```

## Runtime API

All functions in this section take a `runtime` value created by `Runtime.create`. The same runtime also serves `Runtime.invoke` for direct agent calls, so a workflow and a single-shot invocation can share state, tools, and event subscribers.

### Register a workflow definition

```ocaml
val Runtime.register_workflow : runtime -> workflow -> (unit, error_category) result
```

Stores the workflow under `wf.def.id` so it can be referenced by `Sub_workflow` and reloaded on resume. The same record can be passed straight to `submit_workflow` without registering first.

Definitions are immutable by `(id, version)`. Re-registering the same pair with
different content is rejected. Submitting an unregistered definition registers
it atomically before the run starts; submitting identical content reuses the
existing definition.

```ocaml
val Runtime.get_workflow_definition :
  runtime -> id:string -> version:int -> workflow option
val Runtime.list_workflow_definitions :
  runtime -> workflow_definition_info list
val Runtime.deprecate_workflow :
  runtime -> id:string -> version:int -> deprecated:bool ->
  (unit, error_category) result
val Runtime.unregister_workflow :
  runtime -> id:string -> version:int -> (unit, error_category) result
```

`deprecate_workflow` hides a version from ID-only lookup while still allowing
exact runs and recovery using that version. `unregister_workflow` writes a
tombstone and refuses while a suspended or running instance still needs the
definition.

### Submit a workflow execution

Three entry points cover the common patterns. All three accept an optional `?inputs` list that is merged into (and overrides) `wf.def.variables` for this run only. The workflow definition itself is not mutated, so one definition can be parameterized differently per run.

```ocaml
(* Synchronous. Blocks the caller fiber until the workflow reaches a
   terminal state (Completed / Failed) or suspends at Human_approval. *)
val Runtime.submit_workflow :
  runtime ->
  ?inputs:(string * Yojson.Safe.t) list ->
  workflow ->
  (Workflow_run_id.t, error_category) result

(* Fire-and-forget. Forks execution in a background fiber and returns the
   run id immediately. Track progress via get_workflow_status or by
   subscribing to events on the runtime's event bus. *)
val Runtime.submit_workflow_async :
  runtime ->
  ?inputs:(string * Yojson.Safe.t) list ->
  workflow ->
  (Workflow_run_id.t, error_category) result

(* Convenience wrapper. Calls submit_workflow_async then blocks until the
   workflow terminates. Returns [Some result] on completion, [None] on
   suspension, [Error] on failure. Handy for tests and short workflows. *)
val Runtime.invoke_workflow_sync :
  runtime ->
  ?inputs:(string * Yojson.Safe.t) list ->
  workflow ->
  (workflow_result option, error_category) result
```

For long-running workflows prefer `submit_workflow_async` so the caller fiber is not pinned.

`wf.def.timeout` bounds the whole workflow, including suspended approval time.
`With_timeout` bounds a single node. When either deadline or `cancel_workflow`
fires, the run's cancellation token reaches in-flight LLM, HTTP, and tool work;
the persisted terminal state is `Wf_failed Timeout` or
`Wf_failed (Cancelled User_cancelled)`.

### Query workflow status

```ocaml
val Runtime.get_workflow_status : runtime -> Workflow_run_id.t ->
  (workflow_status, error_category) result
val Runtime.get_workflow_definition_ref :
  runtime -> Workflow_run_id.t -> (string * int) option
```

### Cancel a workflow

```ocaml
val Runtime.cancel_workflow : runtime -> Workflow_run_id.t ->
  (unit, error_category) result
```

Cancellation interrupts the active fiber and persists
`Wf_failed (Cancelled User_cancelled)`. Cancelling an unknown or already
terminal run returns `Invalid_input`.

### Approve a suspended workflow

```ocaml
val Runtime.approve_workflow : runtime -> Workflow_run_id.t -> approver:string ->
  (unit, error_category) result
```

The `approver` string is validated against the checkpoint's `allowed_roles` (captured from the `Human_approval` step at suspension time). If `allowed_roles = Some roles` and `approver` is not on that list, the call returns `Permission_denied` without resuming. When `allowed_roles = None` the check is unrestricted. On a successful approve the engine publishes an `Approval_granted` event, removes the approval deadline, and resumes the workflow.

### Resume a suspended workflow

```ocaml
val Runtime.resume_workflow : runtime -> Workflow_run_id.t ->
  (workflow_result option, error_category) result
```

Checkpoint resume covers `Sequential` and `Conditional` step types. A checkpoint that falls inside `Parallel`, `Map_reduce` or `Sub_workflow` makes that whole node run again instead of returning an error, because mid-node concurrency state cannot be reconstructed; the run keeps at-least-once semantics.

Returns `Ok (Some result)` if the workflow ran to completion, `Ok None` if it suspended again at a later approval, and `Error` otherwise.

### Recover an interrupted workflow

```ocaml
val Runtime.recover_workflow : runtime -> Workflow_run_id.t ->
  (workflow_result option, error_category) result
```

A run whose process died stays `running` in the store. `Runtime.create` rehydrates those rows and emits `Workflow_orphaned` for each; nothing resumes automatically, because replaying a step that already had a side effect is the caller's decision.

`recover_workflow` re-enters at the last checkpoint: steps before it do not run again, the rest do. The semantics are **at-least-once** — if the process died during a step, the checkpoint still points at the previous one and that step runs again. `Parallel`, `Map_reduce` and `Sub_workflow` are atomic: a checkpoint inside one re-runs the whole node. `Sub_workflow` steps are not independently recoverable. A checkpoint whose `schema_version` is newer than the runtime understands is refused rather than guessed at.

Resume and recovery resolve the exact `(workflow_id, workflow_version)` stored
in the checkpoint. Submitted definitions are persisted automatically, so
recovery works after a restart without registering again. Deprecating that
version does not break existing runs. Recovery refuses a suspended run — use
`resume_workflow` for that.

## Variables and context propagation

Workflows support the `{{variable_name}}` template syntax. Variables are available at the following places:

- `Agent_call.prompt_template`, substituted with the string representation of a JSON value (for nested fields, dotted keys like `{{result.text}}` resolve to the leaf)
- `Human_approval.prompt_template`, same rules as above
- `Tool_call.input`, applied recursively to every string leaf in the JSON tree

Variable sources, in order of precedence (later sources override earlier ones for the same key):

1. `workflow_def.variables` (initial variables declared with the workflow definition)
2. `Sub_workflow.variables` (a sub-workflow can pass extra variables, merged with the parent's)
3. `Map_reduce` iteration binding (the current iteration element is injected as a variable of the same name as the `over` field)
4. **Step results from preceding `Sequential` siblings.** Each completed step in a Sequential publishes its output under three families of keys:
   - `result` is the most recent sibling's output
   - `result_N` (zero-indexed: `result_0`, `result_1`, ...) is sibling N's output
   - `results` is the accumulated array of every sibling output so far

   When the step result is an `Assoc` (the shape `Agent_call` produces), flat dotted bindings are added too: `result.text`, `result.tool_calls`, `result_0.text`, `result_1.tool_calls`, and so on. This is what makes the `Critique: {{result.text}}` pattern in the Sequential example work.

Expression evaluation (the `condition` of `Conditional`) uses `variables` as its context and supports `Variable "key"` to reference a value.

## Workflow lifecycle events

The engine emits an event on the runtime's event bus at every state transition. External systems subscribe via `Runtime.create ~event_bus: ...` and listen for these variants of the `event` type:

| Event | Emitted when | Payload |
|-------|------|---------|
| `Workflow_started` | A workflow run begins | `{ workflow_run_id }` |
| `Workflow_step_completed` | Any step finishes successfully | `{ step_id }` where `step_id` is a dot-separated path like `"0.1.2"` |
| `Workflow_completed` | A run reaches a terminal success state | `{ workflow_run_id }` |
| `Workflow_failed` | A run reaches a terminal failure state | `{ workflow_run_id; error }` |
| `Approval_requested` | A `Human_approval` step suspends the run | `{ prompt; allowed_roles }` |
| `Approval_granted` | `approve_workflow` succeeds and resumes the run | `{ approver }` |
| `Approval_timeout` | An approval deadline elapses without a grant | (no payload) |

For long-running or cross-process workflows, subscribe to the event bus rather than polling `get_workflow_status`.

## Checkpoint and resume

### workflow_status

```ocaml
type workflow_status =
  | Wf_pending
  | Wf_running
  | Wf_suspended of workflow_checkpoint    (* Suspended for human approval *)
  | Wf_completed of workflow_result
  | Wf_failed of error_category
```

### workflow_checkpoint

```ocaml
type workflow_checkpoint = {
  workflow_id : string;                          (* Identifies the workflow_def for resume *)
  workflow_version : int;                        (* Exact immutable definition version *)
  step_path : int list;                          (* Dot-separated path to the suspension point *)
  variables : (string * Yojson.Safe.t) list;     (* Current variable snapshot *)
  step_results : Yojson.Safe.t list;             (* Result of the step that wrote this checkpoint *)
  allowed_roles : string list option;            (* None = unrestricted *)
  schema_version : int;                          (* 1 = current; older rows default to 1 *)
}
[@@deriving yojson]
```

`workflow_id` lets the engine look up the original `workflow_def` from `rt.workflow_defs` at resume time, so a fresh process can pick up a run that another process suspended. `allowed_roles` is `Some roles` when the suspending step was a `Human_approval` with a non-empty role list, and is what `Runtime.approve_workflow` checks against. `None` means the approval is unrestricted.

A workflow automatically creates a checkpoint and suspends when it reaches a `Human_approval` step. The persistence layer saves the checkpoint to the database, which makes cross-process recovery possible.

### Resume flow

1. The workflow reaches `Human_approval` and its status becomes `Wf_suspended`. The checkpoint carries `workflow_id`, `step_path`, accumulated `variables`, `step_results`, and `allowed_roles`.
2. An external system calls `Runtime.approve_workflow` (which performs the role check, publishes `Approval_granted`, then triggers resume internally) or `Runtime.resume_workflow` (skips the role check and resumes directly).
3. The engine reloads the exact workflow definition by
   `(checkpoint.workflow_id, checkpoint.workflow_version)`, restores variables
   from the checkpoint, and runs the remaining steps.
4. If the earliest of the workflow deadline and approval timeout elapses
   first, the status becomes `Wf_failed Timeout` automatically and an
   `Approval_timeout` event is published.

### workflow_run

```ocaml
type workflow_run = {
  id : Workflow_run_id.t;
  workflow_id : string;
  status : workflow_status;
  checkpoint : workflow_checkpoint option;
  created_at : float;
  updated_at : float;
}
```

## Approval timeout

When a workflow reaches a `Human_approval` step, the engine automatically
registers a timeout fiber for the earlier of the approval timeout and the
workflow deadline. Once that deadline passes, the engine removes the entry,
marks the workflow `Wf_failed Timeout`, publishes `Approval_timeout`, and
persists the state change.

The timeout mechanism is managed internally by the `Workflow_engine.Approval_deadline` module.

## Persistence and recovery

Workflow state is persisted through the following functions on `persistence_service`:

```ocaml
save_workflow_state_fn : Workflow_run_id.t -> workflow_status ->
  workflow_checkpoint option -> (unit, error_category) result
load_workflow_state_fn : Workflow_run_id.t ->
  (workflow_checkpoint option, error_category) result
load_recoverable_runs_fn : unit ->
  ((Workflow_run_id.t * workflow_status) list, error_category) result
```

The SQLite backend automatically creates a `workflow_states` table that stores the status and checkpoint as JSON.

### Rehydration at boot

At `Runtime.create`, the runtime loads persisted workflow definitions plus
recoverable (`suspended` and `running`) runs. Suspended runs resume with the
exact checkpoint version; running runs are exposed as orphans until an explicit
`recover_workflow`.

Rehydration does **not** auto-resume anything. A suspended run sitting in the database stays suspended until something explicitly approves or resumes it. The runtime also does not re-arm the approval deadline fiber on boot; if you want the original timeout to keep ticking across a process restart, surface that through your own scheduler.

## Complete workflow example

The runtime `rt` below is created with `Runtime.create` (see [Agent API](agent.md) for the full creation sequence). The same `rt` is also used by `Runtime.invoke` for direct agent invocations outside a workflow.

```ocaml
open Par

let wf : workflow = {
  def = {
    id = "research-workflow";
    name = "Research and Summary";
    version = 1;
    steps = Sequential [
      Agent_call {
        agent_id = "researcher";
        prompt_template = "Research the topic: {{topic}}";
        response_schema = None;
      };
      Human_approval {
        prompt_template = "Research complete. Continue to summarize?";
        timeout = 60.0;
        allowed_roles = ["admin"];
      };
      Agent_call {
        agent_id = "summarizer";
        prompt_template = "Summarize this: {{result.text}}";
        response_schema = None;
      };
    ];
    variables = [("topic", `String "OCaml 5 concurrency")];
    failure_policy = Fail_fast;
    parallel_limit = 3;
    timeout = 600.0;
  };
  on_complete = None;
} in
ignore (Runtime.register_workflow rt wf);
match Runtime.submit_workflow_async rt wf with
| Ok run_id ->
  Printf.printf "Workflow started: %s\n" (Workflow_run_id.to_string run_id)
| Error err ->
  Printf.eprintf "Workflow submission failed\n"
```

The third step uses `{{result.text}}` to pull the assistant text from the previous `Agent_call` sibling. Because the approval step sits between the two agents, `result` at that point refers to the researcher's structured output.

## JSON workflow format

A workflow definition can be loaded from JSON. Deserialize into a `workflow_def` (which carries `[@@deriving yojson]`) and wrap it in a `workflow` record with `on_complete = None`:

```json
{
  "id": "test-wf-seq",
  "name": "Sequential Workflow",
  "version": 1,
  "steps": ["Sequential", [
    ["Agent_call", {
      "agent_id": "default-agent",
      "prompt_template": "Describe OCaml in 3 words"
    }],
    ["Agent_call", {
      "agent_id": "default-agent",
      "prompt_template": "Describe Rust in 3 words"
    }]
  ]],
  "variables": [],
  "failure_policy": "Fail_fast",
  "parallel_limit": 5,
  "timeout": 60.0
}
```

A step is serialized as `["StepType", arguments]`. The argument shape depends on the step type. Only `workflow_def` is JSON-serializable; `workflow.on_complete` is a closure and is not part of the wire format.

## Durable workflow instances

`Workflow_engine` executes one bounded workflow run. `Workflow_runtime` adds a
long-running state-machine layer on top of it:

```ocaml
let runtime = match Runtime.create ~persistence ~config sw with
  | Ok rt -> Runtime.workflow_runtime rt
  | Error _ -> failwith "runtime"
```

Each instance has a stable `instance_id`, optional `business_key`, immutable
`(definition_id, definition_version)`, JSON state + schema/state versions, an
attempt history, a durable command/event inbox, timers, effect receipts and an
ordered audit log. The whole bundle is committed atomically by
`commit_workflow_store_fn`; `create_workflow_store_fn`,
`claim_workflow_lease_fn` and `release_workflow_lease_fn` are the only other
required persistence operations. SQLite implements all of them, while
`empty_persistence_service` keeps the historical no-op semantics for hosts
that do not need durability.

```ocaml
type counter = { count : int; status : string }

let codec =
  Workflow_runtime.make_state_codec
    ~state_schema_version:1
    ~encode:counter_to_yojson
    ~decode:counter_of_yojson
    ~validate:(fun state ->
      if state.count < 0 then Error (Invalid_input "negative")
      else Ok ())
    ()

let transition : Workflow_runtime.state_transition = {
  name = "increment";
  on = Command_or_event;
  event_name = "increment";
  guard = None;
  action = {
    set_state = [];
    step = Some (Tool_call { tool_name = "increment"; input = `Null });
    result_var = None;
  };
}
```

Register a definition once. `(id, version)` is immutable; registering the same
definition again is idempotent and can attach an OCaml state codec after a
restart. Instances pin the exact definition version they were created with.

`send_command` and `send_event` append to the persistent inbox before returning
and return `duplicate = true` for a repeated idempotency key. Sequence numbers
are assigned monotonically per instance; an explicit sequence must be greater
than the current maximum. Commands and events are processed in sequence order.

`run_once` acquires a lease and increments the fencing token before reading or
writing state. Only one executor can drive an instance at a time. Every state
commit is compare-and-swap on that token, so a worker that lost its lease
cannot overwrite the successor. `cancel_instance`, `terminate_instance`,
`resume_instance`, `approve_instance`, `reject_instance_approval` and
`retry_command` are durable control commands; `query_instances` filters by
business key, definition, phase and update time.

### Additional control-flow nodes

The workflow step DSL includes bounded `Loop`, `For_each`, `Try` (with optional
catch and finally), `Compensate`, `Retry`, `Await_event`, `Await_condition` and
`Wait_until`. `Loop` and `For_each` carry optional timeout and token budgets;
cancellation is checked at every iteration. `Retry` honors its per-step retry
policy, records every attempt, and supports an `effect_key` passed through the
durable `effect_hook` (`check` before work, `commit` after success) so an
outbox or transactional adapter can suppress duplicate side effects.

Waiting nodes persist their checkpoint and deadline. They survive a process
restart and resume when a matching inbox event, a condition, a timer or a human
approval becomes available. `Human_approval` uses the same wait/lease path as
the other wait nodes.

### Migration and deterministic tests

State codecs supply `migrate ~from_version`; `migrate_instance_state` validates
the decoded target state and atomically advances the schema version.
`migrate_instance` upgrades the pinned definition version and validates the
target contract before one atomic commit; a rejected migration leaves the
instance unchanged. Checkpoints whose schema version is newer than the runtime
are refused.

For deterministic tests, `Workflow_runtime.create` accepts fixed `clock`,
`sleep` and `generate_id` functions plus `fault_injector`. Use
`crash_at [Step_after; Checkpoint_before; Effect_commit_after;
State_commit_before]` to inject crashes at durable boundaries and replay the
same instance. State transitions, command receipt, step attempts and waits
produce audit records, event-bus events and trace spans carrying instance,
definition, command and attempt identifiers.

Python exposes the same model through typed `WorkflowDefinition`,
`WorkflowDefinitionInfo`, `WorkflowInstance`, `WorkflowWait`, `WorkflowStore`,
command/attempt/effect dataclasses and `Runtime` methods such as
`register_workflow_definition`, `create_workflow_instance`,
`send_workflow_command`, `send_workflow_event`, `run_workflow_instance`,
`get_workflow_instance`, `workflow_instances`,
`approve_workflow_instance` and `migrate_workflow_instance`.

Step-tree definition management is available through `register_workflow`,
`get_workflow_definition`, `list_workflow_definitions`, `deprecate_workflow`
and `unregister_workflow`, backed by `WorkflowRunDefinition` and
`WorkflowRunDefinitionInfo`. State-machine definitions can be read back with
`get_registered_workflow_definition` as typed `WorkflowDefinition` values.

## See also

- [Overview](overview.md) -- SDK architecture overview
- [Agent API](agent.md) -- Agent configuration and runtime management
- [examples/sequential_workflow.json](https://github.com/jcz2020/par/blob/main/../examples/sequential_workflow.json) -- Workflow JSON example

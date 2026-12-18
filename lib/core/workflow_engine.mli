open Types

(* -------------------------------------------------------------------------- *)
(* Workflow engine — approval deadline tracking                         *)
(* -------------------------------------------------------------------------- *)

module Approval_deadline : sig
  type t
  val record : Workflow_run_id.t -> deadline:float -> switch:Eio.Switch.t -> unit
  val lookup : Workflow_run_id.t -> t option
  val remove : Workflow_run_id.t -> unit
  val deadline_of : t -> float
  val switch_of : t -> Eio.Switch.t
end

(* -------------------------------------------------------------------------- *)
(* Workflow engine — execution context and entry points                 *)
(* -------------------------------------------------------------------------- *)

(* C3.3: Payload delivered to [on_approval_pending] when a Parallel branch
   suspends for async/webhook approval. *)
type approval_suspend_payload = {
  run_id : string;
  agent_id : string;
  tool_name : string;
  tool_input : Yojson.Safe.t;
  conv_snapshot : conversation;
  pending_payload : Yojson.Safe.t;
  expires_at : float;
}

(** What a completed step reports. [variables] is the accumulated variable set
    *after* the step, which is what a checkpoint needs; the old callback shape
    only received the step result, so checkpoints carried the variables from
    before the run started. *)
type step_completion = {
  path : int list;
  variables : (string * Yojson.Safe.t) list;
  result : Yojson.Safe.t;
}

type step_attempt_status =
  | Step_started
  | Step_succeeded
  | Step_failed
  | Step_cancelled
  | Step_timed_out

type step_attempt_event = {
  attempt_id : string;
  path : int list;
  attempt_no : int;
  status : step_attempt_status;
  result : Yojson.Safe.t option;
  error : error_category option;
  started_at : float;
  finished_at : float option;
  elapsed : float option;
}

type effect_hook = {
  check : string -> (Yojson.Safe.t option, error_category) result;
  commit : string -> Yojson.Safe.t -> (unit, error_category) result;
}

type exec_context = {
  variables : (string * Yojson.Safe.t) list;
  token : cancellation_token;
  agent_resolver : string -> agent_config option;
  tool_resolver : string -> tool_descriptor option;
  llm : llm_service;
  registry : Tool_registry.t;
  parallel_limit : int;
  failure_policy : failure_policy;
  tool_call_hooks : Hook.tool_call_hook list;
  (** Snapshot of [Runtime.tool_call_hooks] taken when the context is built.
      Every tool call started by this context — an agent run in a workflow
      [Agent_call] step, a [Runtime.invoke_parallel] branch, or a direct
      workflow [Tool_call] step — runs the chain, so an application approval
      gate applies on these paths exactly as it does in [Runtime.invoke]. *)
  workflow_resolver : string -> workflow option;
  (** Invoked after each *resume-safe* step completes. Only children of a
      Sequential chain report: Parallel, Map_reduce, Sub_workflow and
      Conditional subtrees run with this set to [None], so a crash inside one
      of them leaves the checkpoint before the node and the whole node is
      re-run on recovery. *)
  on_step_complete : (step_completion -> unit) option;
  workflow_run_id : Workflow_run_id.t option;
  workflow_id_resolver : unit -> (string * int) option;
  workspace : Workspace.workspace;
  workspace_overrides : (string * Workspace.workspace) list;
  approval_handler_overrides : (string * approval_context Approval.approval_handler) list;
  per_call_registry_fn : (Workspace.workspace -> Tool_registry.t) option;
  (** [on_approval_pending], when set, is invoked by [execute_parallel] the
      moment a branch's agent raises [Engine.Approval_pending]. The callback
      owns persistence (saving to the [approvals] table) and event emission.
      It returns [[`Block]] to park the entire Parallel node (re-raises
      [Workflow_suspended]) or [[`Continue]] to let sibling branches finish
      while the suspended branch records a marker result. [None] (tests /
      no-persistence runtimes) means non-blocking with no persistence — the
      caller must scan results for [("status", "suspended")] markers. *)
  on_approval_pending :
    (approval_suspend_payload -> [`Block | `Continue]) option;
  on_step_attempt : (step_attempt_event -> unit) option;
  effect_hook : effect_hook option;
  net : Obj.t option;
  clock : unit -> float;
  sleep : (float -> unit) option;
  (** Timer used by workflow and node timeouts. [None] falls back to
      cooperative yielding for hosts that do not supply an Eio clock. *)
}

exception Workflow_suspended of {
  prompt : string;
  allowed_roles : string list;
  checkpoint : workflow_checkpoint;
}

exception Workflow_timeout
exception Workflow_cancelled of cancel_reason
exception Simulated_crash of string
exception Workflow_waiting of {
  wait_kind : workflow_wait_kind;
  deadline : float option;
  result_var : string option;
  checkpoint : workflow_checkpoint;
}

val set_clock : 'a -> unit
val set_clock_functions :
  now:(unit -> float) -> sleep:(float -> unit) -> unit
val current_clock_functions : unit -> (unit -> float) * (float -> unit)
val sleep : float -> unit

val with_timeout :
  ?sleep:(float -> unit) ->
  ?clock:(unit -> float) ->
  token:cancellation_token ->
  timeout:float ->
  (unit -> ('a, error_category) result) ->
  ('a, error_category) result

(** Build a checkpoint from the current execution context. *)
val make_checkpoint :
  step_path:int list ->
  ?step_results:Yojson.Safe.t list ->
  ?allowed_roles:string list option ->
  (** Overrides the context's variables. A step-completion callback passes the
      accumulated set it received, so the checkpoint reflects the run's state
      rather than the caller's starting state. *)
  ?variables:(string * Yojson.Safe.t) list ->
  exec_context -> workflow_checkpoint

(** Execute a single workflow step, returning its result as JSON.
    Recursively dispatches to the appropriate handler based on step variant.
    May raise [Workflow_suspended] for Human_approval steps. *)
val execute_step :
  ?path:int list ->
  exec_context -> workflow_step -> (Yojson.Safe.t, error_category) result

(** Run one plain [Agent_call] (no response schema) and return both its JSON
    result and the updated conversation.  Used by [Runtime.invoke_parallel] so
    a branch can start from, and hand back, its own history. *)
val run_agent_call :
  ?conversation:conversation ->
  exec_context ->
  agent_id:string ->
  prompt:string ->
  (Yojson.Safe.t * conversation, error_category) result

(** Execute a complete workflow, recording timing and invoking on_complete callback.
    Returns [Ok workflow_result] on success or partial completion,
    [Error error_category] on unrecoverable failure.
    May raise [Workflow_suspended] for Human_approval steps. *)
val execute_workflow :
  exec_context -> workflow -> (workflow_result, error_category) result

(** Resume a workflow from a checkpoint. Re-enters execution at the
    suspended step (which must be Human_approval), treats it as approved,
    and continues executing remaining siblings.

    Returns [Ok json] with the final step result, or [Error] for
    unsupported step types (Parallel, Map_reduce) at the step_path.
    May raise [Workflow_suspended] if a subsequent Human_approval is
    encountered. *)
val resume_from_checkpoint :
  exec_context -> workflow_step -> workflow_checkpoint ->
    (Yojson.Safe.t, error_category) result

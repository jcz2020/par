(* P-A-R Core Types — DESIGN.md v1.1 
   All types use [@@deriving yojson] for serialization.
   Only depends on: base, yojson, eio. *)

(* -------------------------------------------------------------------------- *)
(* Identifier types                                                     *)
(* -------------------------------------------------------------------------- *)

module Task_id : sig
  type t [@@deriving yojson]

  val create : unit -> t
  val to_string : t -> string
  val of_string : string -> (t, [> `Invalid_id of string ]) result
  val equal : t -> t -> bool
  val compare : t -> t -> int
  val sexp_of_t : t -> Sexplib0.Sexp.t
end

module Workflow_run_id : sig
  type t [@@deriving yojson]

  val create : unit -> t
  val to_string : t -> string
  val of_string : string -> t
  val equal : t -> t -> bool
end

module Session_id : sig
  type t [@@deriving yojson]

  val create : unit -> t
  val to_string : t -> string
  val equal : t -> t -> bool
end

(* -------------------------------------------------------------------------- *)
(* Error categories and handler result                                  *)
(* -------------------------------------------------------------------------- *)

type cancel_reason =
  | User_cancelled
  | Guard_cancelled of string
[@@deriving yojson]

type quota_scope =
  | Scope_runtime
  | Scope_agent of { agent_id : string }
[@@deriving yojson]

type quota_rejection_phase =
  | Before_request
  | After_request
[@@deriving yojson]

type quota_limit_kind =
  | Max_tokens_per_turn
  | Max_total_tokens
[@@deriving yojson]

type quota_rejection = {
  scope : quota_scope;
  limit_kind : quota_limit_kind;
  limit : int;
  consumed : int;
  attempted : int;
  phase : quota_rejection_phase;
}
[@@deriving yojson]

type quota_state = {
  scope : quota_scope;
  max_tokens_per_turn : int option;
  max_total_tokens : int option;
  consumed_tokens : int;
  reserved_tokens : int;
  remaining_tokens : int option;
  rejected_before_request : int;
  rejected_after_request : int;
  last_rejection : quota_rejection option;
}
[@@deriving yojson]
(** Stable, inspectable token-quota accounting. [reserved_tokens] are
    in-flight reservations; [remaining_tokens] is
    [max_total_tokens - consumed_tokens - reserved_tokens], clamped at zero.
    [last_rejection] records whether a call was rejected before or after the
    provider request. *)

type error_category =
  | Timeout
  | Invalid_input of string
  | External_failure of string
  | Rate_limited
  | Quota_exceeded of quota_rejection
  | Permission_denied of string
  | Internal of string
  | Embedding_unsupported
  | Cancelled of cancel_reason
[@@deriving yojson]

val string_of_error_category : error_category -> string
(** A short human-readable rendering of an error category. Lives here so any
    module can describe an error without depending on the runtime. *)

(* -------------------------------------------------------------------------- *)
(* LLM response types                                                   *)
(* -------------------------------------------------------------------------- *)

type tool_call = {
  id : string;
  name : string;
  arguments : Yojson.Safe.t;
}
[@@deriving yojson]

type finish_reason =
  | Stop
  | Tool_calls
  | Max_tokens
  | Content_filter
[@@deriving yojson]

type usage_stats = {
  prompt_tokens : int;
  completion_tokens : int;
  total_tokens : int;
  cached_tokens : int;
  cache_creation_input_tokens : int;
  cache_read_input_tokens : int;
}
[@@deriving yojson]

(* -------------------------------------------------------------------------- *)
(* Prompt caching + content block types (PAR-4lh, v0.6.4)                   *)
(* -------------------------------------------------------------------------- *)

type cache_ttl = [`Five_min | `One_hour]
[@@deriving yojson]

type cache_control = {
  type_ : [`Ephemeral];
  ttl : cache_ttl option;
}
[@@deriving yojson]

type image_source =
  | Url of string
  | Base64 of string
[@@deriving yojson]

type content_block =
  | Text_block of {
      text : string;
      cache_control : cache_control option;
    }
  | Tool_use_block of {
      id : string;
      name : string;
      arguments : Yojson.Safe.t;
      cache_control : cache_control option;
    }
  | Tool_result_block of {
      tool_use_id : string;
      content : string;
      cache_control : cache_control option;
    }
  | Image_block of {
      source : image_source;
      media_type : string;
      data : string;
      detail : string option [@default None];
      cache_control : cache_control option;
    }
  | Reasoning_block of {
      text : string;
      (** Anthropic extended thinking requires the block to be sent back
          verbatim, signature included, when the assistant message also carries
          a [tool_use] block. [None] for providers that do not sign. *)
      signature : string option [@default None];
      cache_control : cache_control option;
    }
  | Redacted_reasoning_block of {
      (** Anthropic replaces flagged thinking with an opaque blob. It carries
          no text, and it must also be echoed back for the round-trip to be
          valid. *)
      data : string;
      cache_control : cache_control option;
    }
[@@deriving yojson]

type handler_result =
  | Success of Yojson.Safe.t
  | Success_content of content_block list
  (* A tool that produced content for the model rather than a JSON payload:
     text, images, or both. The blocks go into the conversation as the tool
     result, so a model can look at what the tool produced. *)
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
  | Approval_required of {
      tool_name : string;
      tool_input : Yojson.Safe.t;
      prompt : string;
      timeout : float option;
      allowed_roles : string list;
    }
[@@deriving yojson]

(** A run waiting for an approval decision. The approvals row owns the
    decision; the checkpoint only records that the run is waiting, so a
    recovery attempt can say so instead of re-running the tool silently. *)
type pending_approval = {
  approval_id : string;   (* the approvals row id *)
  agent_id : string;
  tool_name : string;
  expires_at : float;
}
[@@deriving yojson]

(** Ownership of an in-flight durable invoke, for runtimes that share one
    database. The row exists while a runtime is running the invoke; another
    runtime must not recover it while the holder is alive. *)
type invoke_lease = {
  invoke_id : string;
  owner : string;      (* runtime instance id *)
  pid : int;           (* process holding the lease *)
  expires_at : float;  (* wall-clock deadline; the fallback liveness signal *)
}

(* -------------------------------------------------------------------------- *)
(* Rich tool results                                                     *)
(* -------------------------------------------------------------------------- *)

val tool_content_key : string
(** Wire envelope key for a tool handler that returns content blocks. *)

val tool_content_to_yojson : content_block list -> Yojson.Safe.t
(** Encode content blocks as the envelope a foreign tool handler returns. *)

val tool_content_of_yojson : Yojson.Safe.t -> (content_block list, string) result
(** Decode the envelope. A plain JSON payload is an error, not rich content. *)

type llm_response = {
  text : string option;
  (** Reasoning output, in the provider's order. Holds [Reasoning_block] and
      [Redacted_reasoning_block] values; the engine prepends them to the
      assistant message so an Anthropic tool-use round-trip stays valid. *)
  reasoning : content_block list;
  tool_calls : tool_call list option;
  finish_reason : finish_reason;
  usage : usage_stats;
  model : string;
}
[@@deriving yojson]

val llm_response_validate : llm_response -> (unit, string) result

(* -------------------------------------------------------------------------- *)
(* Conversation types (early — referenced by middleware_hook)            *)
(* -------------------------------------------------------------------------- *)

type message_role = System | User | Assistant | Tool
[@@deriving yojson]

type message = {
  role : message_role;
  content_blocks : content_block list;
  tool_calls : tool_call list option;
  tool_call_id : string option;
  name : string option;
}
[@@deriving yojson]

and conversation = {
  messages : message list;
  metadata : (string * Yojson.Safe.t) list;
}
[@@deriving yojson]

type approval_pending_info = {
  run_id : string;
  agent_id : string;
  tool_name : string;
  expires_at : float;
}
[@@deriving yojson]

type invoke_result = {
  response : llm_response;
  conversation : conversation;
  approval_pending : approval_pending_info option;
  (* Present when the invoke ran with durability enabled. The caller can pass
     this id to [Runtime.recover_invoke] after a crash, so a durable run is
     only recoverable when the caller can name it (either by supplying
     [~invoke_id] or by reading this field). *)
  invoke_id : string option;
}

type structured_invoke_result = {
  value        : Yojson.Safe.t;   (* schema-validated JSON returned by LLM *)
  raw_response : llm_response;    (* original LLM reply (debugging / token accounting) *)
  conversation : conversation;    (* updated, includes any repair messages *)
  attempts     : int;             (* 1 = happy path; >1 = repairs happened *)
}

(* Long-output generation result (plan §3.1.1). *)
type generate_result = {
  text          : string;
  finish_reason : finish_reason;
  continuations : int;
  total_tokens  : int option;
  session_id    : string;
  elapsed       : float;
}
[@@deriving yojson]

(* -------------------------------------------------------------------------- *)
(* Agent configuration types                                            *)
(* -------------------------------------------------------------------------- *)

type model_config = {
  provider : [ `Openai | `Anthropic | `Ollama | `Custom of string ];
  model_name : string;
  api_base : string option;
  temperature : float;
  max_tokens : int option;
  top_p : float option;
  stop_sequences : string list option;
  (** Anthropic extended thinking budget. [Some n] turns thinking on with a
      budget of [n] tokens; other providers ignore it. Anthropic rejects
      temperature/top_p alongside thinking, so the adapter omits them when this
      is set, and [n] must be smaller than the request's max_tokens. *)
  thinking_budget_tokens : int option [@default None];
  (** Model context window in tokens. [Some n] is the most specific declaration
      (per model) and is preferred over the provider-level
      [llm_service.context_window_fn]; [None] falls through to that capability
      and then to the static lookup table. 0 is treated as "unknown" at every
      tier. *)
  context_window : int option [@default None];
}
[@@deriving yojson]

type mcp_sampling_policy =
  | Disabled
  | Auto of {
      model : model_config;
      max_tokens : int;
      max_requests_per_invoke : int;
      timeout : float;
    }
[@@deriving yojson]

(* Forward declaration — expression defined in *)
type expression =
  | Literal of Yojson.Safe.t
  | Variable of string
  | Equals of expression * expression
  | Not_equals of expression * expression
  | Greater_than of expression * expression
  | Less_than of expression * expression
  | And of expression * expression
  | Or of expression * expression
  | Not of expression
  | Contains of expression * expression
  | Has_key of expression * string
  | Is_empty of expression
  | Matches of expression * string
[@@deriving yojson]

type tool_permission =
  | Allow
  | Confirm
  | Deny
  | Role_based of { allowed_roles : string list }
  | Condition_based of expression
[@@deriving yojson]

type cancellation_token = {
  switch : Eio.Switch.t;
  cancelled : bool Atomic.t;
  reason : cancel_reason option Atomic.t;
  (* Shutdown hooks for owned resources (GitHub #44 / PAR-9km). Guarded by a
     Mutex because request_cancel may run on another domain. *)
  cancel_hooks : (unit -> unit) list ref;
  cancel_hooks_mutex : Mutex.t;
}

type tool_descriptor = {
  name : string;
  description : string;
  input_schema : Yojson.Safe.t;
  output_schema : Yojson.Safe.t option;
  permission : tool_permission;
  timeout : float option;
  concurrency_limit : int option;
  on_update : (string -> unit) option;
  cache_control : cache_control option;
}

type tool_binding = {
  descriptor : tool_descriptor;
  handler : Yojson.Safe.t -> cancellation_token -> handler_result;
}
(* Note: handler is a function type, not derivable *)

(** Tool-calling protocol mode (PAR-k38, T0.5 stub).

    - [`Native]      the provider's wire protocol carries structured tool
                     calls (OpenAI functions / Anthropic tool_use). Preferred
                     when available — no parsing risk.
    - [`Synthesized] the provider does not natively support tool calls, so
                     the runtime injects tool descriptors into the prompt
                     and parses synthesised JSON tool calls back out of the
                     model's text response
                     (see [Par_core.Tool_prompt]).
                     Slower and slightly less reliable than [`Native].
    - [`Json_mode]   a forced structured-output mode — model returns raw
                     JSON only; runtime handles tool-call synthesis
                     downstream. Reserved for providers that emit JSON but
                     no tool metadata.

    T3.1 wires this into [model_config] / [llm_service]. *)
type tool_mode = [
  | `Native
  | `Synthesized
  | `Json_mode
  | `Auto
]
[@@deriving yojson]

(** Skill system — typed abstraction over reusable instruction bundles.
    Mirrors [tool_descriptor] pattern. Revised 2026-06-24 after Oracle
    architectural review (see docs/v0.5.2-ROADMAP.md A.0 revision log). *)
type tool_filter =
  | All_tools
  | Only of string list       (** allowlist *)
  | Except of string list     (** denylist *)

type skill_trigger =
  | Auto                                                (** always load desc; LLM judges *)
  | Manual                                              (** never auto-load; explicit invoke only *)
  | Keyword of { keywords : string list;
                 llm_confirm : bool }                   (** [false] = deterministic activate-on-match;
                                                           [true] = filter then LLM judges (2-stage) *)

type skill_prompt_zone =
  | Stable_prompt of string
  | Volatile_prompt of string
  | Both_prompts of { stable : string; volatile : string }
[@@deriving yojson]

(** Effect returned by skill activation. Runtime applies per-invoke, discards after.
    Pure: reads runtime state, returns overlay. Does NOT mutate runtime directly.

    Composition rule (INTERSECTION): when multiple skills activate simultaneously,
    effective filter = intersection of all [Only] filters
                      ∪ (universe − union of all [Except] filters).
    [All_tools] is identity element. Fails safe (most restrictive wins). *)
type skill_effect = {
  system_prompt_override : skill_prompt_zone option;
  tool_filter_overlay    : tool_filter;
}

type skill_descriptor = {
  schema_version : int;                              (** required frontmatter field: 1 for v0.5.2.
                                                        Loader rejects unknown versions with clear
                                                        error pointing to MIGRATION.md. *)
  id : string;                                       (** lowercase-hyphen, matches dir name *)
  name : string;                                     (** display name *)
  description : string;                              (** ≤1024 chars; L1 metadata always resident *)
  system_prompt_override : skill_prompt_zone option;            (** OpenAI instructions pattern *)
  tool_filter : tool_filter;                         (** typed — better than all 5 competitors *)
  trigger : skill_trigger;                           (** ADT, not bool flags *)
  expected_output : Yojson.Safe.t option;            (** STOLEN FROM CREWAI — typed success criteria.
                                                        Forward-looking: informational-only in v0.5.2
                                                        (no LLM judge consumer yet); v0.5.3+ will add
                                                        judge that reads this field. STRATEGY §3
                                                        differentiation: only framework with typed
                                                        success criteria. *)
  body_path : string;                                (** L2 lazy-loaded content (markdown body) *)
}

type skill_binding = {
  descriptor : skill_descriptor;
  activate   : unit -> skill_effect
}

type middleware_hook = {
  name : string;
  on_before_llm : (conversation -> conversation option) option;
  on_after_llm : (llm_response -> llm_response option) option;
  on_before_tool : (tool_call -> tool_call option) option;
  on_after_tool : (tool_call * handler_result -> handler_result option) option;
  (** PAR-6ad (GH#16): receives the [conversation] as the first argument
      so per-call state (e.g. retry attempt count) can be isolated across
      concurrent [Runtime.invoke] calls on the same agent. *)
  on_error : (conversation -> error_category -> handler_result option) option;
}
(* Note: function fields, not derivable *)

type context_strategy =
  | Truncate_oldest of { keep_system : bool; min_messages : int }
  | Summarize of { max_tokens : int; summary_model : model_config option }
  | Sliding_window of { max_messages : int; max_tokens : int }
[@@deriving yojson]

(** PAR-p70: Why the compression was skipped. Typed polymorphic variant so
    downstream consumers pattern-match instead of grepping string logs.
    - [`Below_threshold f]: ratio r did not reach the configured threshold.
      [f] is the current ratio (for telemetry / dashboards).
    - [`Cooldown_active n]: would compress but N more messages needed.
      [n] is messages remaining before cooldown expires.
    - [`No_window_size]: threshold set but no resolver could determine
      the context window size (tier-1 table miss + tier-3 capability
      unset + tier-3 override None).
    - [`No_strategy]: threshold set but agent.context_strategy = None
      AND no auto-default strategy available. *)
type context_compression_skip_reason =
  [ `Below_threshold of float
  | `Cooldown_active of int
  | `No_window_size
  | `No_strategy ]
[@@deriving yojson]

type retryable_condition =
  | Timeout
  | Rate_limited
  | External_failure
  | Connection_error
  | Any_retryable
[@@deriving yojson]

type backoff_strategy =
  | Exponential of { base : float; max_delay : float }
  | Fixed of float
  | Linear of { increment : float; max_delay : float }
[@@deriving yojson]

type retry_policy = {
  max_attempts : int;
  initial_delay : float;
  backoff : backoff_strategy;
  retry_on : retryable_condition list;
  jitter : float option;
}
[@@deriving yojson]

type resource_quota = {
  max_concurrent_tasks : int;
  max_concurrent_tools_per_agent : int;
  max_tokens_per_turn : int option;
  max_total_tokens : int option;
}
[@@deriving yojson]

type system_prompt_template = {
  template : string;
  variables : string list;
  required : string list;
}
[@@deriving yojson]

type early_stopping_method = Force | Generate

type on_max_tokens_behavior = Retry | Continue | Return_partial

type cache_strategy =
  | No_caching
  | With_cache_of of cache_ttl
[@@deriving yojson]

type zone_tag = Zone_stable | Zone_volatile
[@@deriving yojson]

type system_prompt = {
  sp_raw : string;
  sp_zone : zone_tag;
}
[@@deriving yojson]

val stable_prompt : string -> system_prompt
val volatile_prompt : string -> system_prompt
val prompt_text : system_prompt -> string
val zone_of : system_prompt -> zone_tag

type approval_context = {
  agent_id : string;
  tool_name : string;
  tool_input : Yojson.Safe.t;
  conversation : conversation;
  pending_action : Yojson.Safe.t;
  metadata : (string * Yojson.Safe.t) list;
}

type agent_config = {
  id : string;
  system_prompt : system_prompt;
  system_prompt_template : system_prompt_template option;
  model : model_config;
  tools : tool_descriptor list;
  max_iterations : int;
  middleware : middleware_hook list;
  retry_policy : retry_policy option;
  context_strategy : context_strategy option;
  resource_quota : resource_quota option;
  max_execution_time : float option;
  early_stopping_method : early_stopping_method;
  on_max_tokens : on_max_tokens_behavior option;
  max_continuation_chunks : int option;
  (** PAR-19b (GH#17): engine-level tool timeout. When [Some seconds],
      each tool handler call is wrapped in [Cancellation.with_timeout] so
      the handler is cancelled and a [Timeout] [handler_result] is
      returned when the deadline is reached. Replaces the old no-op
      [Timeout.timeout_middleware] (cannot enforce timeouts from inside
      the [middleware_hook] contract). *)
  tool_timeout : float option;
  (** PAR-p70: Auto context compression by window ratio.
      - [context_compression_threshold] When Some r (0.0–1.0), auto-fires
        compression when estimate_tokens(conv) / context_window ≥ r.
        Default Some 0.8 in make_agent. None = disabled (manual context_strategy only).
      - [compression_cooldown_messages] Min iterations between auto-compressions.
        Prevents LLM-summarize thrash. Default Some 6. None = no cooldown.
      - [context_window_override] User-supplied context window size (tier-3 resolver).
        None = fall through to llm.context_window_fn then static table. *)
  context_compression_threshold : float option;
  compression_cooldown_messages : int option;
  context_window_override : int option;
  cache_strategy : cache_strategy;
  approval_handler : approval_context Approval.approval_handler option;
}

(* -------------------------------------------------------------------------- *)
(* Task state machine                                                    *)
(* -------------------------------------------------------------------------- *)

type task_status =
  | Pending
  | Scheduled
  | Running
  | Waiting_input
  | Suspended
  | Completed
  | Failed
  | Cancelled
[@@deriving yojson]

type task_type =
  | Agent_call
  | Tool_call
  | Human_approval
  | Workflow
[@@deriving yojson]

val validate_transition : task_status -> task_status -> (unit, string) result

val status_to_string : task_status -> string

val valid_transitions : (task_status * task_status) list

(* -------------------------------------------------------------------------- *)
(* Task types                                                            *)
(* -------------------------------------------------------------------------- *)

type task_input =
  | Agent_input of { agent_id : string; message : string }
  | Tool_input of { tool_name : string; arguments : Yojson.Safe.t }
  | Approval_input of { prompt : string; timeout : float; allowed_roles : string list }
  | Workflow_input of { workflow_id : string; variables : (string * Yojson.Safe.t) list }
[@@deriving yojson]

type task_state = {
  id : Task_id.t;
  input : task_input;
  status : task_status;
  parent_id : Task_id.t option;
  workflow_run_id : Workflow_run_id.t option;
  priority : int;
  schedule : [ `At of float | `Delay of float ] option;
  timeout : float;
  retry_policy : retry_policy option;
  retry_count : int;
  dependencies : Task_id.t list;
  depend_mode : [ `All_success | `Any_success | `All_complete ];
  created_at : float;
  updated_at : float;
  output : Yojson.Safe.t option;
  error : error_category option;
}
[@@deriving yojson]

(* -------------------------------------------------------------------------- *)
(* Event types                                                           *)
(* -------------------------------------------------------------------------- *)

type event_metadata = {
  trace_id : string option;
  span_id : string option;
  timestamp : float;
  source : string;
  session_id : string;
}
[@@deriving yojson]

type event =
  | Task_created of { task_id : Task_id.t; task_type : string; priority : int }
  | Task_started of { task_id : Task_id.t }
  | Task_completed of { task_id : Task_id.t; duration_ms : float }
  | Task_failed of { task_id : Task_id.t; error : error_category }
  | Task_cancelled of { task_id : Task_id.t; reason : string }
  | Task_suspended of { task_id : Task_id.t }
  | Task_resumed of { task_id : Task_id.t }
  | Llm_request_sent of { task_id : Task_id.t; model : string }
  | Llm_response_received of { task_id : Task_id.t; usage : usage_stats }
  | Tool_invoked of { task_id : Task_id.t; tool_name : string; tool_call_id : string option [@default None] }
  | Tool_completed of { task_id : Task_id.t; tool_name : string; duration_ms : float; result_preview : string option; tool_call_id : string option [@default None] }
  | Tool_failed of { task_id : Task_id.t; tool_name : string; error : error_category }
  | Tool_progress of { task_id : Task_id.t; tool_name : string; message : string }
  | Bash_invoked of {
      task_id : Task_id.t;
      tool_name : string;
      argv : string list;
      cwd : string;
      timeout : float;
      risk : string;
      started_at : float;
    }
  | Bash_completed of {
      task_id : Task_id.t;
      tool_name : string;
      argv : string list;
      exit_code : int;
      duration : float;
      stdout_truncated : bool;
      stderr_truncated : bool;
    }
  | Workflow_started of { workflow_run_id : Workflow_run_id.t }
  | Workflow_step_completed of { step_id : string }
  | Workflow_completed of { workflow_run_id : Workflow_run_id.t }
  | Workflow_failed of { workflow_run_id : Workflow_run_id.t; error : error_category }
  | Workflow_instance_created of {
      instance_id : string;
      definition_id : string;
      definition_version : int;
    }
  | Workflow_command_received of {
      instance_id : string;
      command_id : string;
      name : string;
      source : string;
      sequence : int;
    }
  | Workflow_event_received of {
      instance_id : string;
      event_id : string;
      name : string;
      source : string;
      sequence : int;
    }
  | Workflow_instance_transitioned of {
      instance_id : string;
      transition_name : string;
      state_version : int;
      command_id : string option;
    }
  | Workflow_step_attempt_recorded of {
      instance_id : string;
      attempt_id : string;
      step_id : string;
      attempt_no : int;
      status : string;
      duration_ms : float option;
    }
  | Workflow_wait_started of {
      instance_id : string;
      wait_id : string;
      kind : string;
    }
  | Workflow_wait_completed of {
      instance_id : string;
      wait_id : string;
    }
  (** A run was still marked running when the process started, i.e. its writer
      died. Emitted once per row at startup; nothing is resumed automatically. *)
  | Workflow_orphaned of { workflow_run_id : Workflow_run_id.t }
  (** A durable invoke left a checkpoint behind when the process started, i.e.
      its writer died. Emitted once per row at startup; nothing is resumed
      automatically. *)
  | Invoke_orphaned of { invoke_id : string; agent_id : string }
  (** A durable checkpoint write failed. The run continues (durability is
      best-effort at that moment), but the step that could not be persisted is
      not recoverable. *)
  | Invoke_checkpoint_failed of { invoke_id : string; error : error_category }
  | Approval_requested of { prompt : string; allowed_roles : string list }
  | Approval_granted of { approver : string }
  | Approval_timeout
  | Approval_rejected of { reason : string; approver : string }
  | Approval_modified of { new_input : Yojson.Safe.t; approver : string }
  | Approval_escalated of { target : string; approver : string }
  | Approval_handler_missing of { agent_id : string; tool_name : string }
  | Shutdown_initiated
  | Shutdown_completed of { exit_code : int }
  (* MCP server lifecycle events *)
  | Mcp_server_started of { server_id : string; server_name : string }
  | Mcp_server_failed of { server_id : string; error : error_category }
  | Mcp_server_stopped of { server_id : string }
  | Mcp_tool_invoked of { server_id : string; tool_name : string }
  | Mcp_tool_completed of { server_id : string; tool_name : string; duration_ms : float }
  | Mcp_resource_read of { server_id : string; uri : string }
  | Mcp_prompt_rendered of { server_id : string; prompt_name : string }
  | Mcp_sampling_requested of { server_id : string; max_tokens : int }
  | Mcp_sampling_completed of {
      server_id : string;
      tokens : int;
      duration_ms : float;
    }
  | Mcp_sampling_failed of { server_id : string; error : error_category }
  | Agent_handoff of { from_agent : string; to_agent : string; task_id : Task_id.t }
  | Structured_output_completed of {
      attempts : int;
      schema_valid : bool;
      task_id : Task_id.t;
    }
  | Embedding_request_sent of { model : string; input_count : int }
  | Embedding_response_received of { model : string; output_count : int; duration_ms : float }
  | Retrieval_completed of { query_count : int; retrieved_count : int; top_k : int }
  | Provider_fallback_attempted of { from_provider : string; to_provider : string }
  | Llm_response_truncated of { task_id : Task_id.t; model : string; finish_reason : finish_reason }
  | Generate_continuation of { task_id : Task_id.t; chunk_index : int; chars_added : int }
  | Context_compressed of {
      trigger : float;              (** threshold that fired *)
      tokens_before : int;
      tokens_after : int;
      messages_before : int;
      messages_after : int;
      strategy_used : context_strategy;
      elapsed_ms : int;
    }
   | Context_compression_skipped of {
       reason : context_compression_skip_reason;
     }
   | Cache_write of {
       tokens_written : int;
       ttl : cache_ttl;
     }
   | Cache_read of {
       tokens_read : int;
       total_prompt_tokens : int;
     }
   | Cache_strategy_skipped of {
       reason : cache_skip_reason;
     }
   | Cache_breakpoint_dropped of {
       location : breakpoint_location;
       reason : drop_reason;
     }
    | Cache_invalidated_by_skill of {
        skill_id : string;
        before_tool_count : int;
        after_tool_count : int;
        estimated_wasted_tokens : int;
      }
  (** Fired by [Deprecation.warn_once] the first time a deprecated API is
      called in this process. Lets the event bus / persistence layer surface
      stale-API usage to operators. Idempotent per [fn_name]. *)
  | Deprecated_api_called of {
      fn_name : string;
      since : string;
      removed_in : string;
      migration : string;
    }
  | Skill_activated of { skill_id : string }
  | Skill_deactivated of { skill_id : string }
  | Agent_tool_completed of {
      tool_name : string;
      child_agent_id : string;
      iterations : int;
      duration_s : float;
      usage : usage_stats;
    }
    [@@deriving yojson]

 and cache_skip_reason =
   [ `Volatile_system
   | `Volatile_builtins of string list
   | `Unsupported_provider
   | `No_strategy ]

 and breakpoint_location =
   [ `System | `Tool of int | `Message of int * int ]

 and drop_reason =
   | Over_budget
   | Unsupported_by_provider
   | Lower_priority_than_dropped

type event_envelope = {
  id : string;
  metadata : event_metadata;
  payload : event;
  idempotency_key : string;
  delivery_attempt : int;
}
[@@deriving yojson]

(* -------------------------------------------------------------------------- *)
(* Event bus config                                                      *)
(* -------------------------------------------------------------------------- *)

type event_delivery_config = {
  max_delivery_attempts : int;
  initial_retry_delay : float;
  retry_backoff : backoff_strategy;
  delivery_timeout : float;
}
[@@deriving yojson]

type dead_letter_entry = {
  envelope : event_envelope;
  error : string;
  failure_reason : error_category;
  failed_at : float;
  attempt_count : int;
}
[@@deriving yojson]

type event_bus_config = {
  buffer_capacity : int;
  delivery : event_delivery_config;
  dlq_enabled : bool;
  dlq_max_size : int;
  critical_event_types : string list;
}
[@@deriving yojson]

(* -------------------------------------------------------------------------- *)
(* LLM Provider types                                                    *)
(* -------------------------------------------------------------------------- *)

type llm_provider_config =
  | Openai of { api_key : string; base_url : string option; organization : string option; embedding_model : string option; prompt_cache_key : string option }
  | Anthropic of { api_key : string; base_url : string option }
  | Ollama of { base_url : string }
  | Custom of {
      base_url : string;
      headers : (string * string) list;
      request_format : [ `Openai_compatible | `Anthropic_compatible ];
    }
[@@deriving yojson]

(* Provider registry + fallback policy (T0.5 stubs — semantics filled in by
   Wave 3/T6a and Wave 4/T6c). Declared now to avoid later patch conflicts. *)
type provider_config = {
  id : string;
  provider : llm_provider_config;
  is_default : bool option;
  extras : (string * Yojson.Safe.t) list;
}
[@@deriving yojson]

type fallback_policy =
  | No_fallback
  | Ordered of string list
  | Tagged of { primary : string; backup : string }
[@@deriving yojson]

(* -------------------------------------------------------------------------- *)
(* Streaming types                                                       *)
(* -------------------------------------------------------------------------- *)

type llm_response_chunk =
  | Text_delta of { text : string }
  | Reasoning_delta of { text : string }
  (** Anthropic sends the thinking block's signature as its own delta, at the
      end of the block. Consumers that only render text can ignore it. *)
  | Reasoning_signature of { signature : string }
  | Tool_call_start of { tool_call_id : string; name : string }
  | Tool_call_delta of { tool_call_id : string; args_json : string }
  | Usage_update of usage_stats
  | Done of { finish_reason : finish_reason }
[@@deriving yojson]

type stream_config = {
  chunk_timeout : float;
  total_timeout : float option;
  buffer_size : int;
}
[@@deriving yojson]

type stream_complete = {
  final_usage : usage_stats;
  finish_reason : finish_reason;
  chunks_received : int;
}
[@@deriving yojson]

type embedding_provider_config = {
  base_url : string;
  api_key : string option;
  headers : (string * string) list;
  model : string;
  dimension : int option;
}
(** Configuration for an embedding endpoint independent of the chat
    provider. [base_url] is the OpenAI-compatible API root (for example
    ["http://127.0.0.1:11434/v1"]). [headers] are static headers, and
    [api_key], when present, produces the default bearer header. [dimension]
    may be omitted when it is not known ahead of time. *)

(* -------------------------------------------------------------------------- *)
(* Shutdown config                                                         *)
(* -------------------------------------------------------------------------- *)

type shutdown_config = {
  drain_timeout : float;
  cancel_grace_period : float;
  flush_batch_size : int;
}
[@@deriving yojson]

(* -------------------------------------------------------------------------- *)
(* Expression evaluator limits                                           *)
(* -------------------------------------------------------------------------- *)

type eval_limits = {
  max_depth : int;
  max_node_visits : int;
}
[@@deriving yojson]

(* -------------------------------------------------------------------------- *)
(* Bash confirmation policy                                              *)
(* -------------------------------------------------------------------------- *)

type bash_confirm_policy = [
  | `Always
  | `Never
  | `Pattern
]
[@@deriving yojson]

type bash_confirm_config = {
  default_policy : bash_confirm_policy;
  patterns : (string * bash_confirm_policy) list;
}
[@@deriving yojson]

val default_bash_confirm_config : bash_confirm_config

(* -------------------------------------------------------------------------- *)
(* Runtime config                                                        *)
(* -------------------------------------------------------------------------- *)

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
[@@deriving yojson]

(* -------------------------------------------------------------------------- *)
(* Service registry (module types)                                       *)
(* -------------------------------------------------------------------------- *)

module type PERSISTENCE_SERVICE = sig
  type t

  val save_events :
    t -> event_envelope list -> (unit, error_category) result

  val load_events :
    t -> Task_id.t -> (event list, error_category) result

  val save_task_state :
    t -> task_state -> (unit, error_category) result

  val load_task_state :
    t -> Task_id.t -> (task_state option, error_category) result

  val transaction :
    t -> (t -> 'a) -> ('a, error_category) result
end

module type LLM_SERVICE = sig
  type t

  val create : llm_provider_config -> (t, error_category) result

  val complete :
    t -> model_config -> tool_descriptor list -> conversation ->
    (llm_response, error_category) result

  val stream :
    t -> model_config -> tool_descriptor list -> conversation -> stream_config ->
    (llm_response_chunk -> unit) ->
    (stream_complete, error_category) result

  val close : t -> unit
end

module type EMBEDDING_SERVICE = sig
  type t

  val create : llm_provider_config -> (t, error_category) result

  val embed : t -> string list -> (float array list, error_category) result

  val close : t -> unit
end

type event_subscription = string

type event_bus_service = {
  publish_fn : event -> unit;
  subscribe_fn : (event_envelope -> unit) -> event_subscription;
  unsubscribe_fn : event_subscription -> unit;
  set_session_id_fn : string -> unit;
  start_dispatcher_fn : Eio.Switch.t -> unit;
}

type session_summary = {
  session_id : string;
  event_count : int;
  first_event_at : float;
  last_event_at : float;
}
[@@deriving yojson]

(** Conversation-dimension session listing. Unlike [session_summary], this is
    derived from the conversations table, so a session with no events (for
    example a forked branch) is still visible. *)
type conversation_summary = {
  session_id : string;
  updated_at : float;
  turn_count : int;
  scope : string option;
}
[@@deriving yojson]

(** One hit from conversation history search. [seq] is the message index in the
    stored conversation; [snippet] is an FTS5 excerpt around the match. *)
type conversation_search_hit = {
  session_id : string;
  seq : int;
  message_role : message_role;
  snippet : string;
}
[@@deriving yojson]

type llm_service = {
  complete_fn : model_config -> tool_descriptor list -> conversation -> (llm_response, error_category) result;
  stream_fn : model_config -> tool_descriptor list -> conversation -> stream_config ->
    (llm_response_chunk -> unit) ->
    (stream_complete, error_category) result;
  close_fn : unit -> unit;
  complete_structured_fn :
    (model_config -> tool_descriptor list -> conversation ->
     Yojson.Safe.t ->
     (llm_response, error_category) result) option;
  list_models_fn : (unit -> (string list, error_category) result) option;
  (** See [Types.llm_service] in the [.ml] for the semantics of
      [supports_native_tools_fn]. [None] (default) means "assume native
      tool-calling support" — backwards compatible with every provider
      PAR ships today. Set to [Some (fun () -> false)] for providers that
      do not accept the [tools] request parameter. *)
  supports_native_tools_fn : (unit -> bool) option;
  (** PAR-p70: Provider-declared context window size for the current model.
      When Some f, called by Context_manager.resolve_context_window as tier-3
      resolver (tier-1 = static table, tier-3 = user override). None = unknown,
      fall through to static table. Mirrors the supports_native_tools_fn capability
      pattern. *)
  context_window_fn : (unit -> int) option;
  cache_control_fn : (unit -> cache_control_capability) option;
}

and cache_control_capability = {
  supported_ttls : cache_ttl list;
  max_breakpoints : int;
}

type embedding_service = {
  embed_fn : string list -> (float array list, error_category) result;
  close_fn : unit -> unit;
}

(* Forward declarations for persistence_service (full definitions in ) *)
type workflow_result = {
  outputs : (string * Yojson.Safe.t) list;
  status : [ `Success | `Partial | `Failed ];
  elapsed : float;
  metadata : (string * string) list;
}
[@@deriving yojson]

type workflow_checkpoint = {
  workflow_id : string;
  workflow_version : int [@default 1];
  step_path : int list;
  variables : (string * Yojson.Safe.t) list;
  step_results : Yojson.Safe.t list;
  allowed_roles : string list option;
  (** Bumped when the checkpoint shape changes in a way a reader must know
      about. Rows written before this field existed read as 1. *)
  schema_version : int [@default 1];
}
[@@deriving yojson]

(** Checkpoint for a durable [Runtime.invoke] (PAR-mrr). Written after every
    completed tool batch; the row's existence in the store means the invoke is
    in flight. A row that survives a process is an orphan: recovery is explicit
    because replaying a tool with side effects is the caller's decision. *)
type invoke_checkpoint = {
  invoke_id : string;
  agent_id : string;
  session_id : string;
  schema_version : int [@default 1];
  (* Completed ReAct iterations at snapshot time; recovery resumes counting
     here so the iteration budget is not silently reset. *)
  iteration : int;
  (* Wall-clock seconds spent before the snapshot; recovery restores the
     [max_execution_time] budget instead of restarting it. *)
  elapsed : float;
  (* Recorded because it changes loop behavior: a checkpoint taken with
     handoff enabled must resume with handoff enabled. *)
  enable_handoff : bool;
  (* The tool set the model actually saw, after skill filters and description
     overrides. Recovery replays it instead of recomputing skill effects from a
     conversation that may have grown since. Empty means "not recorded". *)
  tool_names : string list [@default []];
  (* Workspace in effect for the run. Recovery reconstructs it so file and
     bash tools keep admitting the same roots; [None] on v1 rows means the
     runtime default is the only honest choice. *)
  workspace_roots : string list option [@default None];
  workspace_sensitive_prefixes : string list option [@default None];
  (* Effective invoke context values. The checkpointed conversation already
     carries the appendix in its system message, but a mid-recovery handoff
     recomposes the new agent's prompt from the context, so it is recorded
     explicitly. [None] on v1 rows. *)
  system_prompt_appendix : string option [@default None];
  skills : string list option [@default None];
  (* Set when the run suspended for an approval decision. The approvals row
     owns the decision; this says the run is waiting for it. *)
  pending_approval : pending_approval option [@default None];
  conversation : conversation;
  updated_at : float;
}
[@@deriving yojson]

val invoke_checkpoint_schema_version : int
(** Schema version this runtime writes. A checkpoint with a higher number is
    refused rather than guessed at. *)

(** How an orphaned durable invoke was interrupted. A run waiting for an
    approval decision that is still open is classified separately: the
    approvals row owns the decision, and [Runtime.resume_approval] is its
    recovery path. An expired approval is an ordinary interrupted run again. *)
type orphaned_invoke_status =
  | Interrupted
  | Awaiting_approval of pending_approval
[@@deriving yojson]

(** Metadata for a durable invoke rehydrated as an orphan at startup: enough
    for a host to render a recovery picker without loading or executing the
    run. [estimated_context_tokens] uses the same chars/4 heuristic as
    {!Context_manager.estimate_tokens}. *)
type orphaned_invoke_info = {
  invoke_id : string;
  agent_id : string;
  session_id : string;
  updated_at : float;
  iteration : int;
  message_count : int;
  estimated_context_tokens : int;
  status : orphaned_invoke_status;
}
[@@deriving yojson]

(** A checkpoint loaded for inspection. [inspect_orphaned_invoke] returns it
    without consuming the orphan; [restore_orphaned_invoke] returns it after
    consuming the orphan, so no later [recover_invoke] can run it. *)
type orphaned_invoke_inspection = {
  info : orphaned_invoke_info;
  conversation : conversation;
}
[@@deriving yojson]

type workflow_status =
  | Wf_pending
  | Wf_running
  | Wf_suspended of workflow_checkpoint
  | Wf_completed of workflow_result
  | Wf_failed of error_category
 [@@deriving yojson]

type workflow_definition_info = {
  id : string;
  version : int;
  name : string;
  deprecated : bool;
}
[@@deriving yojson]

type workflow_instance_phase =
  | Instance_active
  | Instance_waiting
  | Instance_suspended
  | Instance_completed
  | Instance_failed
  | Instance_cancelled
[@@deriving yojson]

type workflow_wait_resume =
  | Wait_resume_entry
  | Wait_resume_transition of {
      name : string;
      result_var : string option;
      trigger_id : string option;
    }
[@@deriving yojson]

type workflow_wait_kind =
  | Wait_for_event of {
      event_name : string;
      result_var : string option;
    }
  | Wait_for_condition of {
      condition : expression;
      result_var : string option;
    }
  | Wait_for_time of { wake_at : float }
  | Wait_for_approval of {
      prompt : string;
      allowed_roles : string list;
    }
[@@deriving yojson]

type workflow_wait = {
  wait_id : string;
  kind : workflow_wait_kind;
  deadline : float option;
  created_at : float;
  resume : workflow_wait_resume;
}
[@@deriving yojson]

type workflow_instance = {
  instance_id : string;
  business_key : string option;
  definition_id : string;
  definition_version : int;
  state_schema_version : int;
  state : Yojson.Safe.t;
  state_version : int;
  phase : workflow_instance_phase;
  wait : workflow_wait option;
  active_attempt : string option;
  fencing_token : int;
  lease_owner : string option;
  lease_pid : int option;
  lease_expires_at : float option;
  last_error : error_category option;
  created_at : float;
  updated_at : float;
}
[@@deriving yojson]

type workflow_attempt_status =
  | Attempt_running
  | Attempt_succeeded
  | Attempt_failed
  | Attempt_cancelled
  | Attempt_timed_out
  | Attempt_waiting
[@@deriving yojson]

type workflow_attempt = {
  attempt_id : string;
  instance_id : string;
  attempt_no : int;
  fencing_token : int;
  owner : string;
  status : workflow_attempt_status;
  checkpoint : workflow_checkpoint option;
  error : error_category option;
  started_at : float;
  finished_at : float option;
  elapsed : float option;
}
[@@deriving yojson]

type workflow_step_attempt_status =
  | Step_attempt_running
  | Step_attempt_succeeded
  | Step_attempt_failed
  | Step_attempt_cancelled
  | Step_attempt_timed_out
[@@deriving yojson]

type workflow_step_attempt = {
  step_attempt_id : string;
  instance_id : string;
  attempt_id : string;
  attempt_no : int;
  step_id : string;
  step_path : int list;
  status : workflow_step_attempt_status;
  result : Yojson.Safe.t option;
  error : error_category option;
  started_at : float;
  finished_at : float option;
  elapsed : float option;
  fencing_token : int;
}
[@@deriving yojson]

type workflow_command_status =
  | Command_pending
  | Command_applied
  | Command_rejected
[@@deriving yojson]

type workflow_command = {
  command_id : string;
  instance_id : string;
  idempotency_key : string;
  sequence : int [@default 0];
  source : string;
  name : string;
  payload : Yojson.Safe.t;
  status : workflow_command_status [@default Command_pending];
  result : Yojson.Safe.t option;
  error : error_category option;
  created_at : float;
  processed_at : float option;
}
[@@deriving yojson]

type workflow_inbox_event_status =
  | Inbox_pending
  | Inbox_consumed
  | Inbox_rejected
[@@deriving yojson]

type workflow_inbox_event = {
  event_id : string;
  instance_id : string;
  idempotency_key : string;
  sequence : int [@default 0];
  source : string;
  name : string;
  payload : Yojson.Safe.t;
  status : workflow_inbox_event_status [@default Inbox_pending];
  error : error_category option;
  created_at : float;
  consumed_at : float option;
}
[@@deriving yojson]

type workflow_effect_receipt = {
  effect_key : string;
  instance_id : string;
  step_id : string;
  result : Yojson.Safe.t;
  committed_at : float;
  fencing_token : int;
}
[@@deriving yojson]

type workflow_timer = {
  timer_id : string;
  instance_id : string;
  wait_id : string;
  wake_at : float;
  fired : bool [@default false];
  fired_at : float option;
}
[@@deriving yojson]

type workflow_audit_record = {
  audit_sequence : int;
  instance_id : string;
  kind : string;
  state_version_from : int option;
  state_version_to : int option;
  command_id : string option;
  run_attempt : string option;
  step_id : string option;
  data : Yojson.Safe.t;
  timestamp : float;
}
[@@deriving yojson]

type workflow_store = {
  instance : workflow_instance;
  checkpoint : workflow_checkpoint option;
  attempts : workflow_attempt list;
  step_attempts : workflow_step_attempt list;
  commands : workflow_command list;
  inbox : workflow_inbox_event list;
  effects : workflow_effect_receipt list;
  timers : workflow_timer list;
  audits : workflow_audit_record list;
}
[@@deriving yojson]

type session_delete_result = {
  session_id : string;
  conversation_deleted : bool;
  conversation_messages_deleted : int;
  events_deleted : int;
  task_states_deleted : int;
  invoke_checkpoints_deleted : int;
  invoke_leases_deleted : int;
  approvals_deleted : int;
  invoke_ids : string list;
  approval_run_ids : string list;
}
[@@deriving yojson]
(** Counts and identifiers removed by [delete_session_fn]. The identifier
    lists let a host clean up its own per-session side tables and let
    [Runtime.delete_session] drop matching in-memory orphan entries. *)

type persistence_service = {
  save_events_fn : ?scope:string -> event_envelope list -> (unit, error_category) result;
  load_events_fn : Task_id.t -> (event list, error_category) result;
  load_events_by_session_fn : ?scope:string -> string -> (event list, error_category) result;
  load_sessions_fn : ?scope:string -> int -> (session_summary list, error_category) result;
  delete_session_fn : string -> (session_delete_result, error_category) result;
  (** Delete one session atomically across conversations, messages, search
      rows, events, task metadata, durable invoke checkpoints, invoke leases,
      and pending approvals. Implementations must make a deleted session fail
      closed against later writes rather than silently recreating it. *)
  save_task_state_fn : task_state -> (unit, error_category) result;
  load_task_state_fn : Task_id.t -> (task_state option, error_category) result;
  save_workflow_state_fn : Workflow_run_id.t -> workflow_status -> workflow_checkpoint option -> (unit, error_category) result;
  load_workflow_state_fn : Workflow_run_id.t -> (workflow_checkpoint option, error_category) result;
  load_recoverable_runs_fn : unit -> ((Workflow_run_id.t * workflow_status) list, error_category) result;
  save_workflow_def_fn : string -> Yojson.Safe.t -> (unit, error_category) result;
  load_all_workflow_defs_fn : unit -> ((string * Yojson.Safe.t) list, error_category) result;
  create_workflow_store_fn : workflow_store -> (unit, error_category) result;
  commit_workflow_store_fn : expected_fencing_token:int -> workflow_store -> (unit, error_category) result;
  load_workflow_store_fn : string -> (workflow_store option, error_category) result;
  list_workflow_stores_fn : unit -> (workflow_store list, error_category) result;
  append_workflow_command_fn : workflow_command -> (workflow_command, error_category) result;
  append_workflow_inbox_event_fn : workflow_inbox_event -> (workflow_inbox_event, error_category) result;
  claim_workflow_lease_fn :
    instance_id:string -> owner:string -> pid:int -> ttl:float ->
    (workflow_store, error_category) result;
  release_workflow_lease_fn : instance_id:string -> owner:string -> (unit, error_category) result;
  save_conversation_fn : ?scope:string -> string -> conversation -> (unit, error_category) result;
  load_conversation_fn : string -> (conversation option, error_category) result;
  load_most_recent_conversation_fn : ?scope:string -> unit -> ((string * conversation) option, error_category) result;
  load_conversations_fn : ?scope:string -> int -> (conversation_summary list, error_category) result;
  search_conversation_history_fn :
    ?scope:string -> ?session_id:string -> ?limit:int -> string ->
    (conversation_search_hit list, error_category) result;
  reindex_conversation_search_fn :
    ?scope:string -> unit -> (int, error_category) result;
  load_tool_result_fn :
    string -> string -> (string option, error_category) result;
  save_pending_approval_fn :
    run_id:string -> agent_id:string -> payload:Yojson.Safe.t -> expires_at:float ->
    (unit, error_category) result;
  load_pending_approval_fn :
    run_id:string -> (Yojson.Safe.t option, error_category) result;
  delete_pending_approval_fn :
    run_id:string -> (unit, error_category) result;
  (* Durable invoke checkpoints (PAR-mrr). A row exists only while the invoke
     is in flight: it is upserted after each completed tool batch and deleted
     on every terminal outcome. Rows found at startup belong to a dead writer. *)
  save_invoke_checkpoint_fn :
    invoke_checkpoint -> (unit, error_category) result;
  load_invoke_checkpoint_fn :
    string -> (invoke_checkpoint option, error_category) result;
  list_invoke_checkpoints_fn :
    unit -> (invoke_checkpoint list, error_category) result;
  delete_invoke_checkpoint_fn :
    string -> (unit, error_category) result;
  (* Atomically remove every persistence row an orphaned invoke owns: its
     checkpoint, the approvals row that was waiting on it (when
     [approval_run_id] is given), and the lease held by [lease_owner] (when
     given). Implementations must do this in one transaction, so a partial
     failure cannot leave an approvals row pointing at a checkpoint that no
     longer exists. *)
  delete_invoke_state_fn :
    invoke_id:string -> ?approval_run_id:string -> ?lease_owner:string -> unit ->
    (unit, error_category) result;
  (* Ownership of an in-flight durable invoke, so that two runtimes over one
     database cannot both treat the same run as recoverable. A lease is
     claimable when it is free, expired, already ours, or held by a process
     that is gone. *)
  claim_invoke_lease_fn :
    invoke_id:string -> owner:string -> pid:int -> ttl:float ->
    (bool, error_category) result;
  release_invoke_lease_fn :
    invoke_id:string -> owner:string -> (unit, error_category) result;
  list_invoke_leases_fn :
    unit -> (invoke_lease list, error_category) result;
  close_fn : unit -> unit;
}

val empty_persistence_service : persistence_service
(** A service whose operations are all no-ops. Use it as the base for a
    partial implementation:
    [{ empty_persistence_service with save_events_fn = ...; load_events_fn = ... }].
    Overriding only the functions you need keeps a host source compatible when
    a later release adds a capability field. *)

type memory_service = {
  add_fn :
    content:string ->
    ?summary:string ->
    ?scope:string ->
    ?metadata:(string * Yojson.Safe.t) list ->
    ?categories:string list ->
    ?source:string ->
    unit ->
    (Yojson.Safe.t, error_category) result;
  search_fn :
    ?scope:string ->
    ?limit:int ->
    string ->
    (Yojson.Safe.t list, error_category) result;
  update_fn :
    Yojson.Safe.t ->
    (Yojson.Safe.t, error_category) result;
  delete_fn :
    string ->
    (unit, error_category) result;
  list_all_fn :
    ?scope:string ->
    ?limit:int ->
    unit ->
    (Yojson.Safe.t list, error_category) result;
  get_fn :
    string ->
    (Yojson.Safe.t option, error_category) result;
  upsert_fn :
    Yojson.Safe.t ->
    (Yojson.Safe.t, error_category) result;
  close_fn : unit -> unit;
  render_index_fn :
    ?max_entries:int ->
    ?scope:string ->
    unit ->
    string;
}

type vector_store_backend =
  | Vs_sqlite_vec of { db_path : string; vec_extension_path : string; dimension : int }
  | Vs_hnsw of {
      persist_path : string option;
      dimension : int;
      m : int;
      ef_construction : int;
      ef_search : int;
    }

type service_registry = {
  persistence : persistence_service;
  llm : llm_service;
  embeddings : embedding_service option;
  memory : memory_service option;
  event_bus : event_bus_service;
  config : runtime_config;
}

(* -------------------------------------------------------------------------- *)
(* Concurrent hashtbl                                                    *)
(* -------------------------------------------------------------------------- *)

type ('k, 'v) protected_hashtbl = {
  data : ('k, 'v) Hashtbl.t;
  mutex : Eio.Mutex.t;
}

val htbl_get : ('k, 'v) protected_hashtbl -> 'k -> 'v option
val htbl_set : ('k, 'v) protected_hashtbl -> 'k -> 'v -> unit
(** [htbl_claim tbl key] inserts [()] and returns [true] only if [key] was
    absent, in one critical section. Use it wherever "check then register"
    is a correctness boundary: two separate calls can interleave and both see
    an empty slot. *)
val htbl_claim : (string, unit) protected_hashtbl -> string -> bool
val htbl_remove : ('k, 'v) protected_hashtbl -> 'k -> unit
val htbl_iter : ('k, 'v) protected_hashtbl -> ('k -> 'v -> unit) -> unit

(* -------------------------------------------------------------------------- *)
(* Middleware stack                                                     *)
(* -------------------------------------------------------------------------- *)

type middleware_stack

val compose_middleware : middleware_hook list -> middleware_stack

(* -------------------------------------------------------------------------- *)
(* Workflow types                                                       *)
(* -------------------------------------------------------------------------- *)

type workflow_step =
  | Agent_call of {
      agent_id : string;
      prompt_template : string;
      response_schema : Yojson.Safe.t option;
    }
  | Tool_call of { tool_name : string; input : Yojson.Safe.t }
  | Parallel of workflow_step list
  | Sequential of workflow_step list
  | Conditional of {
      condition : expression;
      then_step : workflow_step;
      else_step : workflow_step option;
    }
  | Map_reduce of {
      over : string;
      step : workflow_step;
      reduce : [ `Collect_all | `First_success | `Majority ];
    }
  | Human_approval of {
      prompt_template : string;
      timeout : float;
      allowed_roles : string list;
    }
  | Sub_workflow of {
      workflow_id : string;
      variables : (string * Yojson.Safe.t) list;
    }
  | With_timeout of {
      timeout : float;
      step : workflow_step;
    }
  | Loop of {
      max_iterations : int;
      condition : expression option;
      step : workflow_step;
      timeout : float option;
      max_tokens : int option;
    }
  | For_each of {
      over : string;
      step : workflow_step;
      max_iterations : int;
      timeout : float option;
      max_tokens : int option;
    }
  | Try of {
      body : workflow_step;
      catch_step : workflow_step option;
      finally_step : workflow_step option;
    }
  | Compensate of {
      step : workflow_step;
      compensation : workflow_step;
    }
  | Retry of {
      step : workflow_step;
      policy : retry_policy;
      timeout : float option;
      effect_key : string option;
    }
  | Await_event of {
      event_name : string;
      timeout : float option;
      result_var : string option;
    }
  | Await_condition of {
      condition : expression;
      timeout : float option;
      result_var : string option;
    }
  | Wait_until of {
      wake_at : float;
    }
[@@deriving yojson]

type failure_policy =
  | Fail_fast
  | Continue_on_failure
  | Conditional of { on_failure : workflow_step }
[@@deriving yojson]

type workflow_run = {
  id : Workflow_run_id.t;
  workflow_id : string;
  status : workflow_status;
  checkpoint : workflow_checkpoint option;
  created_at : float;
  updated_at : float;
}
[@@deriving yojson]

type task_completion = {
  task_id : Task_id.t;
  result : (Yojson.Safe.t, error_category) result;
  elapsed : float;
}

val task_completion_to_yojson : task_completion -> Yojson.Safe.t
val task_completion_of_yojson : Yojson.Safe.t -> (task_completion, string) result

type workflow_def = {
  id : string;
  name : string;
  version : int;
  steps : workflow_step;
  variables : (string * Yojson.Safe.t) list;
  failure_policy : failure_policy;
  parallel_limit : int;
  timeout : float;
}
[@@deriving yojson]

type workflow = {
  def : workflow_def;
  on_complete : (workflow_result -> unit) option;
}

type health_status = {
  runtime_alive : bool;
  last_llm_call_at : float option;
  last_llm_call_status : [ `Success | `Error of error_category | `Never_called ];
  persistence_ok : bool;
}

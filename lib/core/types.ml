(* P-A-R Core Types — implementation *)

(* -------------------------------------------------------------------------- *)
(* Identifier types                                                     *)
(* -------------------------------------------------------------------------- *)

module Task_id = struct
  type t = string [@@deriving yojson]

  let create () =
    let uuid = Uuidm.v4_gen (Random.State.make_self_init ()) () in
    Uuidm.to_string uuid

  let to_string t = t

  let of_string s =
    match Uuidm.of_string s with
    | Some _ -> Ok s
    | None -> Result.Error (`Invalid_id s)

  let equal = String.equal

  let compare a b = String.compare a b

  let sexp_of_t s = Sexplib0.Sexp.Atom s
end

module Workflow_run_id = struct
  type t = string [@@deriving yojson]

  let create () =
    let uuid = Uuidm.v4_gen (Random.State.make_self_init ()) () in
    Uuidm.to_string uuid

  let to_string t = t
  let of_string s = s
  let equal = String.equal
end

module Session_id = struct
  type t = string [@@deriving yojson]

  let create () =
    let uuid = Uuidm.v4_gen (Random.State.make_self_init ()) () in
    Uuidm.to_string uuid

  let to_string t = t
  let equal = String.equal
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

(* The renderer for [error_category] lives with the type it renders. It used
   to sit in [Runtime], which put a dependency cycle in the way of any core
   module that needed to describe an error, and two other modules carried
   their own copies. *)
let string_of_error_category (e : error_category) =
  match e with
  | Timeout -> "Timeout"
  | Invalid_input msg -> Printf.sprintf "Invalid_input: %s" msg
  | External_failure msg -> Printf.sprintf "External_failure: %s" msg
  | Rate_limited -> "Rate_limited"
  | Quota_exceeded q ->
    let phase =
      match q.phase with
      | Before_request -> "before_request"
      | After_request -> "after_request"
    in
    let kind =
      match q.limit_kind with
      | Max_tokens_per_turn -> "max_tokens_per_turn"
      | Max_total_tokens -> "max_total_tokens"
    in
    Printf.sprintf
      "Quota_exceeded(%s=%d consumed=%d attempted=%d phase=%s)"
      kind q.limit q.consumed q.attempted phase
  | Permission_denied msg -> Printf.sprintf "Permission_denied: %s" msg
  | Internal msg -> Printf.sprintf "Internal: %s" msg
  | Embedding_unsupported -> "Embedding_unsupported"
  | Cancelled _ -> "Cancelled"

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

(* cache_ttl: the canonical TTL type. Single definition in types.ml.
   Referenced by cache_strategy, content_block.cache_control,
   cache_breakpoint.ml, and event payloads. *)
type cache_ttl = [`Five_min | `One_hour]
[@@deriving yojson]

(* cache_control: typed breakpoint marker, mirrors Anthropic's
   CacheControlEphemeralParam. type_ is always `Ephemeral today;
   future-proofed as a variant for persistent cache modes. *)
type cache_control = {
  type_ : [`Ephemeral];
  ttl : cache_ttl option;
}
[@@deriving yojson]

(* image_source: where an image block's data lives. *)
type image_source =
  | Url of string
  | Base64 of string
[@@deriving yojson]

(* content_block: structured content, replacing the old
   message.content : string option. Each block is independently
   addressable for cache_control marking. *)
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
      (* Anthropic extended thinking requires the thinking block to be sent
         back verbatim, signature included, when the assistant message also
         carries a tool_use block. None for providers that do not sign. *)
      signature : string option [@default None];
      cache_control : cache_control option;
    }
  | Redacted_reasoning_block of {
      (* Anthropic replaces flagged thinking with an opaque blob. It carries no
         text, and it must also be echoed back for the round-trip to be valid. *)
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
[@@deriving yojson]

(* -------------------------------------------------------------------------- *)
(* Rich tool results                                                     *)
(* -------------------------------------------------------------------------- *)

(** Wire envelope for a tool handler that returns content blocks instead of a
    JSON payload. A handler on the other side of the FFI bridge cannot build
    an OCaml variant, so this envelope is the single wire form of
    [Success_content]. Both sides share the key and the block encoding, so a
    payload built by one is understood by the other. *)
let tool_content_key = "_par_content"

let tool_content_to_yojson (blocks : content_block list) : Yojson.Safe.t =
  `Assoc [ (tool_content_key, `List (List.map content_block_to_yojson blocks)) ]

(** [tool_content_of_yojson json] reads the envelope written by
    [tool_content_to_yojson]. Anything else is an error: a plain JSON payload
    is not rich content, and treating one as such would silently drop it. *)
let tool_content_of_yojson (json : Yojson.Safe.t) : (content_block list, string) result =
  match json with
  | `Assoc fields ->
    (match List.assoc_opt tool_content_key fields with
     | Some (`List raw_blocks) ->
       List.fold_left
         (fun acc raw ->
            match acc with
            | Result.Error _ -> acc
            | Result.Ok blocks ->
              (match content_block_of_yojson raw with
               | Result.Ok block -> Result.Ok (blocks @ [ block ])
               | Result.Error msg -> Result.Error msg))
         (Result.Ok []) raw_blocks
     | Some _ ->
       Result.Error "tool content envelope must hold a list of content blocks"
     | None -> Result.Error "not a tool content envelope")
  | _ -> Result.Error "not a tool content envelope"

type llm_response = {
  text : string option;
  (* Reasoning output, in the provider's order. Holds Reasoning_block and
     Redacted_reasoning_block values; the engine prepends them to the assistant
     message so an Anthropic tool-use round-trip stays valid. *)
  reasoning : content_block list;
  tool_calls : tool_call list option;
  finish_reason : finish_reason;
  usage : usage_stats;
  model : string;
}
[@@deriving yojson]

let llm_response_validate resp =
  match (resp.text, resp.tool_calls) with
  | None, None | None, Some [] ->
    if resp.reasoning <> [] then
      Result.Error "reasoning_only_response: model produced reasoning but no actionable output (consider increasing max_tokens)"
    else
      Result.Error "llm_response must have text or tool_calls"
  | _ -> Ok ()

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

(* Persisted before v0.13, reasoning was a []string option] field on the
   message instead of a block. The derived parser rejects unknown keys, so
   without this shim every conversation written by an earlier version would
   fail to load. The legacy text is moved into a [Reasoning_block] rather than
   dropped: it stays readable, and the Anthropic adapter skips unsigned
   thinking blocks when building a request, so it can never produce an invalid
   replay. *)
let message_of_yojson_derived = message_of_yojson

let message_of_yojson (json : Yojson.Safe.t) : (message, string) result =
  match json with
  | `Assoc fields ->
    let legacy, fields = List.partition (fun (key, _) -> key = "reasoning_content") fields in
    (match message_of_yojson_derived (`Assoc fields) with
     | Ok msg ->
       (match legacy with
        | (_, `String text) :: _ when text <> "" ->
          Ok { msg with
               content_blocks =
                 Reasoning_block { text; signature = None; cache_control = None }
                 :: msg.content_blocks }
        | _ -> Ok msg)
     | Error _ as e -> e)
  | _ -> message_of_yojson_derived json

type conversation = {
  messages : message list;
  metadata : (string * Yojson.Safe.t) list;
}
[@@deriving yojson]

(* HITL suspend metadata returned by [Runtime.invoke] when an async /
   webhook approval handler suspends the ReAct loop. Carries enough
   state for the caller to call [Runtime.resume_approval] with the
   matching [run_id] plus an [Approval.approval_outcome]. The full
   pending state (conversation snapshot, tool_input, etc.) is persisted
   in the [approvals] SQLite table keyed by [run_id]; this record is
   the surface-level handle the caller needs. *)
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
  (* [None] on the normal completion path. [Some _] when the ReAct loop
     suspended waiting for an external approval decision; the caller
     resolves via [Runtime.resume_approval]. Default-None keeps the
     field backwards-compatible with the v0.7.x single-shot invoke
     semantics — existing call sites pass [approval_pending = None]. *)
  approval_pending : approval_pending_info option;
  (* Present when the invoke ran with durability enabled; pass it to
     [Runtime.recover_invoke] after a crash. *)
  invoke_id : string option;
}

type structured_invoke_result = {
  value        : Yojson.Safe.t;   (* schema-validated JSON returned by LLM *)
  raw_response : llm_response;    (* original LLM reply (debugging / token accounting) *)
  conversation : conversation;    (* updated, includes any repair messages *)
  attempts     : int;             (* 1 = happy path; >1 = repairs happened *)
}

(* Long-output generation result (plan §3.1.1). Returned by
   [Runtime.invoke_generate]. Distinct from [invoke_result] because the
   generate path does not run the ReAct loop, so the shape exposes
   continuation/token accounting instead of an iteration count. *)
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
  (* Anthropic extended thinking budget. [Some n] turns thinking on with a
     budget of [n] tokens; other providers ignore it. Anthropic rejects
     temperature/top_p alongside thinking, so the adapter omits them when this
     is set, and [n] must be smaller than the request's max_tokens. *)
  thinking_budget_tokens : int option [@default None];
  (* Model context window in tokens. [Some n] is the most specific
     declaration (per model) and is preferred over the provider-level
     [llm_service.context_window_fn]; [None] falls through to that
     capability and then to the static lookup table. 0 is treated as
     "unknown" at every tier. *)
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
(* Intentionally no [@@deriving yojson]: the on_update function field
   cannot be serialised to JSON. The runtime/FFI paths use the in-memory
   representation; JSON is not used for tool_descriptor transport. *)


(* Tool-calling protocol mode (PAR-k38, T0.5 stub).
   - `Native:     the provider's wire protocol carries structured tool calls
                   (OpenAI functions / Anthropic tool_use). Preferred when
                   available — no parsing risk.
   - `Synthesized:the provider does not natively support tool calls, so the
                   runtime injects tool descriptors into the prompt and
                   parses synthesised JSON tool calls back out of the
                   model's text response (see lib/core/tool_prompt.ml).
                   Slower and slightly less reliable than `Native.
   - `Json_mode:  a forced structured-output mode — model returns raw JSON
                   only; runtime handles tool-call synthesis downstream.
                   Reserved for providers that emit JSON but no tool metadata.

   T3.1 wires this into model_config / llm_service. T0.5 only declares the
   shape so later tasks do not touch types.ml. *)
type tool_mode = [
  | `Native
  | `Synthesized
  | `Json_mode
  | `Auto  (* PAR-k38 capability detection: consult supports_native_tools_fn *)
]
[@@deriving yojson]

type tool_binding = {
  descriptor : tool_descriptor;
   handler : Yojson.Safe.t -> cancellation_token -> handler_result;
}

(* Skill system — typed abstraction over reusable instruction bundles.
   Mirrors tool_descriptor pattern. NO [@@deriving yojson] on the binding
   (function field), same as tool_binding.
   Revised 2026-06-24 after Oracle architectural review (see Revision Log
   in docs/v0.5.2-ROADMAP.md A.0). *)
type tool_filter =
  | All_tools
  | Only of string list       (* allowlist *)
  | Except of string list     (* denylist *)

type skill_trigger =
  | Auto                                                (* always load desc; LLM judges *)
  | Manual                                              (* never auto-load; explicit invoke only *)
  | Keyword of { keywords : string list;
                 llm_confirm : bool }                   (* false = deterministic activate-on-match;
                                                           true = filter then LLM judges (2-stage) *)

type skill_prompt_zone =
  | Stable_prompt of string
  | Volatile_prompt of string
  | Both_prompts of { stable : string; volatile : string }
[@@deriving yojson]

(* Effect returned by skill activation. Runtime applies per-invoke, discards after.
   Pure: reads runtime state, returns overlay. Does NOT mutate runtime directly. *)
type skill_effect = {
  system_prompt_override : skill_prompt_zone option;
  tool_filter_overlay    : tool_filter;
  (* Composition rule (INTERSECTION): when multiple skills activate simultaneously,
     effective filter = intersection of all `Only` filters
                       ∪ (universe − union of all `Except` filters).
     `All_tools` is identity element. Fails safe (most restrictive wins). *)
}

type skill_descriptor = {
  schema_version : int;                              (* required frontmatter field: 1 for v0.5.2.
                                                        Loader rejects unknown versions with clear
                                                        error pointing to MIGRATION.md. *)
  id : string;                                       (* lowercase-hyphen, matches dir name *)
  name : string;                                     (* display name *)
  description : string;                              (* ≤1024 chars; L1 metadata always resident *)
  system_prompt_override : skill_prompt_zone option;            (* OpenAI instructions pattern *)
  tool_filter : tool_filter;                         (* typed — better than all 5 competitors *)
  trigger : skill_trigger;                           (* ADT, not bool flags *)
  expected_output : Yojson.Safe.t option;            (* STOLEN FROM CREWAI — typed success criteria.
                                                        Forward-looking: informational-only in v0.5.2
                                                        (no LLM judge consumer yet); v0.5.3+ will add
                                                        judge that reads this field. STRATEGY §3
                                                        differentiation: only framework with typed
                                                        success criteria. *)
  body_path : string;                                (* L2 lazy-loaded content (markdown body) *)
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
  (* PAR-6ad (GH#16): [on_error] now receives the conversation so per-call
     state (e.g. retry attempt count) can be isolated across concurrent
     [Runtime.invoke] calls on the same agent. *)
  on_error : (conversation -> error_category -> handler_result option) option;
}

type context_strategy =
  | Truncate_oldest of { keep_system : bool; min_messages : int }
  | Summarize of { max_tokens : int; summary_model : model_config option }
  | Sliding_window of { max_messages : int; max_tokens : int }
[@@deriving yojson]

(* PAR-p70: Why the compression was skipped. Typed polymorphic variant so
   downstream consumers pattern-match instead of grepping string logs.
   - `Below_threshold f: ratio r did not reach the configured threshold.
     [f] is the current ratio (for telemetry / dashboards).
   - `Cooldown_active n: would compress but N more messages needed.
     [n] is messages remaining before cooldown expires.
   - `No_window_size: threshold set but no resolver could determine
     the context window size (tier-1 table miss + tier-3 capability
     unset + tier-3 override None).
   - `No_strategy: threshold set but agent.context_strategy = None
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

(* Long-output generation mode (plan §2.1.1).
   - [on_max_tokens = None] means Auto: the engine resolves the policy
     from effective tool set (tool-less -> Continue, otherwise Return_partial).
   - [on_max_tokens = Some p] is an explicit override.
   - [max_continuation_chunks = None] means Auto: unbounded for tool-less
     agents, 3 for tool-bearing. [Some n] is an explicit cap.
   This typed option approach replaces the previous non-option fields
   (breaking change in 0.x per SemVer §4). Sentinel values are forbidden
   by the type-safety red line. *)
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

let stable_prompt s : system_prompt = { sp_raw = s; sp_zone = Zone_stable }
let volatile_prompt s : system_prompt = { sp_raw = s; sp_zone = Zone_volatile }
let prompt_text (sp : system_prompt) = sp.sp_raw
let zone_of (sp : system_prompt) = sp.sp_zone

(** Approval context — passed to {!Approval.approval_handler} at runtime.
    Lives here (not in [Approval]) because it references [Types.conversation],
    and the parameterized {!Approval.approval_handler} breaks the cycle by
    deferring context type to the instantiation site. *)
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
  (* PAR-19b: per-tool timeout enforced at the engine layer.
     When [Some seconds], each tool handler call is wrapped in
     Cancellation.with_timeout, so the timeout cannot be silently bypassed
     by middleware composition (GH#17 fix). The legacy
     [tool_descriptor.timeout] field is still respected by individual tool
     implementations that consult it; this field is the engine-level
     authoritative cutoff. *)
  tool_timeout : float option;
  (* PAR-p70: Auto context compression by window ratio.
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

let valid_transitions : (task_status * task_status) list =
  [
    (Pending, Scheduled);
    (Pending, Cancelled);
    (Scheduled, Running);
    (Scheduled, Cancelled);
    (Running, Waiting_input);
    (Running, Suspended);
    (Running, Completed);
    (Running, Failed);
    (Running, Cancelled);
    (Waiting_input, Running);
    (Waiting_input, Completed);
    (Waiting_input, Failed);
    (Waiting_input, Cancelled);
    (Suspended, Scheduled);
    (Suspended, Running);
    (Suspended, Completed);
    (Suspended, Failed);
    (Suspended, Cancelled);
  ]

let status_to_string = function
  | Pending -> "Pending"
  | Scheduled -> "Scheduled"
  | Running -> "Running"
  | Waiting_input -> "Waiting_input"
  | Suspended -> "Suspended"
  | Completed -> "Completed"
  | Failed -> "Failed"
  | Cancelled -> "Cancelled"

let validate_transition from_status to_status =
  let is_terminal = function Completed | Failed | Cancelled -> true | _ -> false in
  if from_status = to_status then
    Result.Error (Printf.sprintf "Self-transition not allowed: %s" (status_to_string from_status))
  else if is_terminal from_status then
    Result.Error (Printf.sprintf "Terminal state cannot transition: %s" (status_to_string from_status))
  else if List.mem (from_status, to_status) valid_transitions then
    Ok ()
  else
    Result.Error
      (Printf.sprintf "Invalid transition: %s -> %s"
         (status_to_string from_status)
         (status_to_string to_status))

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
  (* A run was still marked running when the process started: its writer died.
     Emitted once per row at startup; nothing is resumed automatically. *)
  | Workflow_orphaned of { workflow_run_id : Workflow_run_id.t }
  (* A durable invoke left a checkpoint behind when the process started: its
     writer died. Emitted once per row at startup; nothing is resumed
     automatically. *)
  | Invoke_orphaned of { invoke_id : string; agent_id : string }
  (* A durable checkpoint write failed: the run can no longer be recovered from
     the step that could not be persisted. Best-effort by design — the run keeps
     going, but the durability guarantee is degraded and this event says so. *)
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
  (* v0.18 W3: one sampling round trip, logged for cost visibility. *)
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
  (* Fired by the long-output generate path ([Runtime.invoke_generate])
     after each successful Continue chunk so callers can track progress
     on long artifacts (PRDs / mockups / plans). [chunk_index] is 0-based
     for the continuation chunks (the initial response is not a continuation). *)
  | Context_compressed of {
      trigger : float;              (* threshold that fired *)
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
  (* Fired by [Deprecation.warn_once] the first time a deprecated API is
     called in this process. Lets the event bus / persistence layer surface
     stale-API usage to operators (e.g. an audit log entry naming the
     function, the version it was deprecated in, the version that will
     remove it, and the one-line migration). Idempotent per [fn_name]. *)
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

type embedding_provider_config = {
  base_url : string;
  api_key : string option;
  headers : (string * string) list;
  model : string;
  dimension : int option;
}
[@@deriving yojson]

(* -------------------------------------------------------------------------- *)
(* Provider registry + fallback policy (T0.5 stubs)                         *)
(*                                                                          *)
(* These are DECLARATIONS ONLY. Semantics filled in by:                     *)
(*   - provider_config -> Wave 3 / T6a A.1 (provider registry)              *)
(*   - fallback_policy -> Wave 4 / T6c A.3 (provider fallback)              *)
(* T0.5 just pre-populates so T6a/T6c do not need to edit this file.        *)
(* -------------------------------------------------------------------------- *)

(* Named entry in the provider registry. [is_default] is optional in JSON
   (option type so [@@deriving yojson] decodes a missing field as None);
   T6a A.1 will enforce the "exactly one default" invariant at registration
   time, not at the type level. *)
type provider_config = {
  id : string;
  provider : llm_provider_config;
  is_default : bool option;
  extras : (string * Yojson.Safe.t) list;
}
[@@deriving yojson]

(* Fallback ordering across providers. T6c A.3 will wire this into the LLM
   call path; T0.5 only declares the shape so later tasks do not touch types.ml. *)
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
  (* Anthropic sends the thinking block's signature as its own delta, at the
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

let default_bash_confirm_config = {
  default_policy = `Always;
  patterns = [];
}

(* -------------------------------------------------------------------------- *)
(* Runtime config                                                        *)
(* -------------------------------------------------------------------------- *)

(* `_runtime_config_base` exists so we can reuse the auto-derived yojson
   codecs while still letting `bash_confirm` be optional on decode. *)
type _runtime_config_base = {
  persistence : [ `Sqlite of string ];
  event_bus : event_bus_config;
  default_quota : resource_quota;
  shutdown : shutdown_config;
  llm_providers : (string * llm_provider_config) list;
  eval_limits : eval_limits;
  parallel_tool_execution : bool;
}
[@@deriving yojson { strict = false }]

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
  (* v0.18 GitHub #44: cap on the text a tool can add to the conversation.
     <= 0 disables the cap; the default is 100_000 characters. *)
  max_tool_result_chars : int;
  (* v0.19 GitHub #46: bytes of a tool result included in Tool_completed.
     0 disables the preview; clamped to max_tool_result_chars. The full
     result stays in the conversation and is reachable through
     Runtime.load_tool_result. *)
  tool_result_preview_chars : int;
  mcp_sampling : mcp_sampling_policy;
}
[@@deriving yojson]

(* Override the derived decoder so that `bash_confirm` is optional:
   configs that omit it (pre-T13, including the Python FFI and
   `~/.par/config.json`) decode successfully with the safe default. *)
let runtime_config_of_yojson (j : Yojson.Safe.t) :
    (runtime_config, string) result =
  let open Yojson.Safe.Util in
  let bash_confirm =
    match member "bash_confirm" j with
    | `Null -> default_bash_confirm_config
    | v ->
      (match bash_confirm_config_of_yojson v with
       | Ok cfg -> cfg
       | Error _ -> default_bash_confirm_config)
  in
  let event_retention_seconds =
    match member "event_retention_seconds" j with
    | `Float f -> f
    | `Int i -> float_of_int i
    | _ -> 604800.0
  in
  let max_tool_schema_tokens =
    match member "max_tool_schema_tokens" j with
    | `Null -> None
    | `Int n -> Some n
    | _ -> None
  in
  let max_tool_result_chars =
    match member "max_tool_result_chars" j with
    | `Int n -> n
    | _ -> 100_000
  in
  let tool_result_preview_chars =
    match member "tool_result_preview_chars" j with
    | `Int n -> n
    | _ -> 500
  in
  let mcp_sampling =
    match member "mcp_sampling" j with
    | `Null -> Disabled
    | value ->
      (match mcp_sampling_policy_of_yojson value with
       | Ok policy -> policy
       | Error _ -> Disabled)
  in
  let embedding_provider =
    match member "embedding_provider" j with
    | `Null -> Ok None
    | value ->
      (match embedding_provider_config_of_yojson value with
       | Ok cfg -> Ok (Some cfg)
       | Error msg -> Error ("embedding_provider: " ^ msg))
  in
  match _runtime_config_base_of_yojson j, embedding_provider with
  | Ok base, Ok embedding_provider ->
    Ok {
      persistence = base.persistence;
      event_bus = base.event_bus;
      default_quota = base.default_quota;
      shutdown = base.shutdown;
      llm_providers = base.llm_providers;
      eval_limits = base.eval_limits;
      parallel_tool_execution = base.parallel_tool_execution;
      embedding_provider;
      bash_confirm;
      event_retention_seconds;
      max_tool_schema_tokens;
      max_tool_result_chars;
      tool_result_preview_chars;
      mcp_sampling;
    }
  | Error e, _ -> Error e
  | _, Error e -> Error e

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
  (* PAR-k38: provider capability declaration.
     When [Some true], the provider transports tool calls natively (OpenAI
     functions / Anthropic tool_use). When [Some false], the provider does
     NOT accept the [tools] request parameter — the engine must inject tool
     descriptors into the system prompt and parse synthesised tool calls
     out of the model's text response (see [Tool_prompt]). [None] is
     equivalent to [Some true] for backwards compatibility — every provider
     PAR ships with today sends native tools, so the safe default is
     "native". Future providers that don't support [tools] should set this
     to [Some false] at construction time. *)
  supports_native_tools_fn : (unit -> bool) option;
  (* PAR-p70: Provider-declared context window size for the current model.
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

(* -------------------------------------------------------------------------- *)
(* Concurrent hashtbl                                                    *)
(* -------------------------------------------------------------------------- *)

type ('k, 'v) protected_hashtbl = {
  data : ('k, 'v) Hashtbl.t;
  mutex : Eio.Mutex.t;
}

let htbl_get tbl key =
  Eio.Mutex.use_ro tbl.mutex (fun () -> Hashtbl.find_opt tbl.data key)

let htbl_set tbl key value =
  Eio.Mutex.use_rw ~protect:false tbl.mutex (fun () -> Hashtbl.replace tbl.data key value)

(* Check-and-insert in one critical section. [htbl_get] followed by [htbl_set]
   is two critical sections; a fiber can yield between them and a second
   claimant can pass the same check. *)
let htbl_claim tbl key =
  Eio.Mutex.use_rw ~protect:false tbl.mutex (fun () ->
    if Hashtbl.mem tbl.data key then false
    else (Hashtbl.replace tbl.data key (); true))

let htbl_remove tbl key =
  Eio.Mutex.use_rw ~protect:false tbl.mutex (fun () -> Hashtbl.remove tbl.data key)

let htbl_iter tbl f =
  Eio.Mutex.use_ro tbl.mutex (fun () -> Hashtbl.iter f tbl.data)

(* -------------------------------------------------------------------------- *)
(* Middleware stack                                                     *)
(* -------------------------------------------------------------------------- *)

type middleware_stack = middleware_hook list

let compose_middleware hooks = hooks

(* -------------------------------------------------------------------------- *)
(* Workflow types                                                       *)
(* -------------------------------------------------------------------------- *)

type workflow_step =
  | Agent_call of {
      agent_id : string;
      prompt_template : string;
      response_schema : Yojson.Safe.t option
        [@deriving.yojson.default None];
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

type workflow_result = {
  outputs : (string * Yojson.Safe.t) list;
  status : [ `Success | `Partial | `Failed ];
  elapsed : float;
  metadata : (string * string) list;
}
[@@deriving yojson]

(* -------------------------------------------------------------------------- *)
(* Workflow checkpoint and run tracking                                  *)
(* -------------------------------------------------------------------------- *)

type workflow_checkpoint = {
  workflow_id : string;
  workflow_version : int [@default 1];
  step_path : int list;
  variables : (string * Yojson.Safe.t) list;
  step_results : Yojson.Safe.t list;
  allowed_roles : string list option;
  (* Bumped when the checkpoint shape changes in a way a reader must know
     about. Rows written before this field existed read as 1. *)
  schema_version : int [@default 1];
}
[@@deriving yojson]

type invoke_checkpoint = {
  invoke_id : string;
  agent_id : string;
  session_id : string;
  schema_version : int [@default 1];
  iteration : int;
  elapsed : float;
  enable_handoff : bool;
  tool_names : string list [@default []];
  workspace_roots : string list option [@default None];
  workspace_sensitive_prefixes : string list option [@default None];
  system_prompt_appendix : string option [@default None];
  skills : string list option [@default None];
  (* Set when the run suspended for an approval decision. The approvals row
     owns the decision; this says the run is waiting for it. *)
  pending_approval : pending_approval option [@default None];
  conversation : conversation;
  updated_at : float;
}
[@@deriving yojson]

(** Current schema version written for invoke checkpoints. Version 2 adds the
    workspace, appendix and skill snapshot that recovery replays; a v1 reader
    would silently fall back to its own defaults, so it must refuse instead. *)
let invoke_checkpoint_schema_version = 2

type orphaned_invoke_status =
  | Interrupted
  | Awaiting_approval of pending_approval
[@@deriving yojson]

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

(* Durable long-running workflow instances. A definition version is fixed;
   attempts and commands are stored inside one atomic bundle so state,
   checkpoints, command acknowledgements and audit records cannot diverge. *)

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

type workflow_run = {
  id : Workflow_run_id.t;
  workflow_id : string;
  status : workflow_status;
  checkpoint : workflow_checkpoint option;
  created_at : float;
  updated_at : float;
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
  (* HITL pending approvals (v0.8.0 A7). Persistent suspend state for
     async / webhook approval handlers. Lifecycle: save on suspend, load
     on resume, delete after outcome applied. Load auto-expires stale
     rows based on stored expires_at. Noop backend stubs return Ok () /
     Ok None to keep tests green without SQLite. *)
  save_pending_approval_fn :
    run_id:string -> agent_id:string -> payload:Yojson.Safe.t -> expires_at:float ->
    (unit, error_category) result;
  load_pending_approval_fn :
    run_id:string -> (Yojson.Safe.t option, error_category) result;
  delete_pending_approval_fn :
    run_id:string -> (unit, error_category) result;
  save_invoke_checkpoint_fn :
    invoke_checkpoint -> (unit, error_category) result;
  load_invoke_checkpoint_fn :
    string -> (invoke_checkpoint option, error_category) result;
  list_invoke_checkpoints_fn :
    unit -> (invoke_checkpoint list, error_category) result;
  delete_invoke_checkpoint_fn :
    string -> (unit, error_category) result;
  (* Atomically remove every persistence row an orphaned invoke owns. See
     [Types.persistence_service] in the interface for the contract. *)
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

(* A service whose operations are all no-ops. Hosts that implement only part
   of the record start from it and override the functions they need:
   [{ empty_persistence_service with save_events_fn = ...; ... }]. Fields
   added by a later release then inherit a default instead of forcing every
   host's record literal to change. *)
let empty_persistence_service : persistence_service = {
  save_events_fn = (fun ?scope:_ _events -> Ok ());
  load_events_fn = (fun _task_id -> Ok []);
  load_events_by_session_fn = (fun ?scope:_ _session_id -> Ok []);
  load_sessions_fn = (fun ?scope:_ _limit -> Ok []);
  delete_session_fn =
    (fun session_id ->
       Ok {
         session_id;
         conversation_deleted = false;
         conversation_messages_deleted = 0;
         events_deleted = 0;
         task_states_deleted = 0;
         invoke_checkpoints_deleted = 0;
         invoke_leases_deleted = 0;
         approvals_deleted = 0;
         invoke_ids = [];
         approval_run_ids = [];
       });
  save_task_state_fn = (fun _ts -> Ok ());
  load_task_state_fn = (fun _task_id -> Ok None);
  save_workflow_state_fn = (fun _id _status _checkpoint -> Ok ());
  load_workflow_state_fn = (fun _id -> Ok None);
  load_recoverable_runs_fn = (fun () -> Ok []);
  save_workflow_def_fn = (fun _ _ -> Ok ());
  load_all_workflow_defs_fn = (fun () -> Ok []);
  create_workflow_store_fn = (fun _ -> Ok ());
  commit_workflow_store_fn = (fun ~expected_fencing_token:_ _ -> Ok ());
  load_workflow_store_fn = (fun _ -> Ok None);
  list_workflow_stores_fn = (fun () -> Ok []);
  append_workflow_command_fn = (fun command -> Ok command);
  append_workflow_inbox_event_fn = (fun event -> Ok event);
  claim_workflow_lease_fn =
    (fun ~instance_id ~owner:_ ~pid:_ ~ttl:_ ->
       Result.Error
         (Invalid_input
            (Printf.sprintf "workflow instance not found: %s" instance_id)));
  release_workflow_lease_fn = (fun ~instance_id:_ ~owner:_ -> Ok ());
  save_conversation_fn = (fun ?scope:_ _sid _conv -> Ok ());
  load_conversation_fn = (fun _sid -> Ok None);
  load_most_recent_conversation_fn = (fun ?scope:_ () -> Ok None);
  load_conversations_fn = (fun ?scope:_ _limit -> Ok []);
  search_conversation_history_fn =
    (fun ?scope:_ ?session_id:_ ?limit:_ _query -> Ok []);
  reindex_conversation_search_fn = (fun ?scope:_ () -> Ok 0);
  load_tool_result_fn = (fun _session_id _tool_call_id -> Ok None);
  save_pending_approval_fn =
    (fun ~run_id:_ ~agent_id:_ ~payload:_ ~expires_at:_ -> Ok ());
  load_pending_approval_fn = (fun ~run_id:_ -> Ok None);
  delete_pending_approval_fn = (fun ~run_id:_ -> Ok ());
  save_invoke_checkpoint_fn = (fun _cp -> Ok ());
  load_invoke_checkpoint_fn = (fun _id -> Ok None);
  list_invoke_checkpoints_fn = (fun () -> Ok []);
  delete_invoke_checkpoint_fn = (fun _id -> Ok ());
  delete_invoke_state_fn =
    (fun ~invoke_id:_ ?approval_run_id:_ ?lease_owner:_ () -> Ok ());
  claim_invoke_lease_fn = (fun ~invoke_id:_ ~owner:_ ~pid:_ ~ttl:_ -> Ok true);
  release_invoke_lease_fn = (fun ~invoke_id:_ ~owner:_ -> Ok ());
  list_invoke_leases_fn = (fun () -> Ok []);
  close_fn = ignore;
}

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

type task_completion = {
  task_id : Task_id.t;
  result : (Yojson.Safe.t, error_category) result;
  elapsed : float;
}

let task_completion_to_yojson tc =
  let result_json = match tc.result with
    | Ok v -> `Assoc [ ("Ok", v) ]
    | Error e -> `Assoc [ ("Error", error_category_to_yojson e) ]
  in
  `Assoc [
    ("task_id", Task_id.to_yojson tc.task_id);
    ("result", result_json);
    ("elapsed", `Float tc.elapsed);
  ]

let task_completion_of_yojson = function
  | `Assoc xs ->
    let get_task_id = match List.assoc_opt "task_id" xs with
      | None -> Result.Error "task_completion: missing task_id"
      | Some v -> (match Task_id.of_yojson v with
          | Ok t -> Ok t
          | Error _ -> Result.Error "task_completion: invalid task_id")
    in
    let get_elapsed = match List.assoc_opt "elapsed" xs with
      | Some (`Float f) -> Ok f
      | Some (`Int i) -> Ok (float_of_int i)
      | _ -> Result.Error "task_completion: invalid elapsed"
    in
    let get_result : (_, string) result = match List.assoc_opt "result" xs with
      | Some (`Assoc [ ("Ok", v) ]) -> Ok (Ok v)
      | Some (`Assoc [ ("Error", e) ]) ->
        (match error_category_of_yojson e with
        | Ok ec -> Ok (Error ec)
        | Error _ -> Result.Error "task_completion: invalid error category")
      | _ -> Result.Error "task_completion: invalid result"
    in
    (match get_task_id, get_result, get_elapsed with
     | Ok task_id, Ok result, Ok elapsed ->
       Result.Ok { task_id; result; elapsed }
     | Error e, _, _ | _, Error e, _ | _, _, Error e -> Result.Error e)
  | _ -> Result.Error "task_completion: expected object"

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
} [@@deriving yojson]

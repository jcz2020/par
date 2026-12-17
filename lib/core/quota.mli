(** Uniform token-quota enforcement for every [llm_service] call. *)

type t

val create : Types.resource_quota -> t
(** Create the runtime-wide token-quota state. Token counters start at zero. *)

val with_agent :
  agent_id:string ->
  Types.resource_quota option ->
  (unit -> 'a) ->
  'a
(** Bind the current fiber to an agent quota scope. A [None] quota clears the
    binding so nested agents do not inherit a parent's agent budget. *)

val wrap_llm_service :
  t ->
  Types.llm_service ->
  Types.llm_service
(** Wrap [complete], [stream], and native [complete_structured] calls. The
    wrapper enforces the runtime-wide token limits and any bound per-agent
    limits, reserves budget across parallel calls, and settles actual provider
    usage before returning a response. *)

val state :
  t ->
  ?agent_id:string ->
  unit ->
  Types.quota_state
(** Snapshot runtime-wide quota state, or one agent's state. *)

open Types

(** Typed domain-state contract for a workflow definition.

    The instance persists JSON, while OCaml callers can register a codec for
    their concrete state type. [validate] runs on every transition and
    [migrate] upgrades previously persisted state before validation. *)
type 'a state_codec = {
  state_schema_version : int;
  encode : 'a -> Yojson.Safe.t;
  decode : Yojson.Safe.t -> ('a, error_category) result;
  validate : 'a -> (unit, error_category) result;
  migrate :
    from_version:int -> Yojson.Safe.t ->
    (Yojson.Safe.t, error_category) result;
}

val make_state_codec :
  state_schema_version:int ->
  encode:('a -> Yojson.Safe.t) ->
  decode:(Yojson.Safe.t -> ('a, error_category) result) ->
  validate:('a -> (unit, error_category) result) ->
  ?migrate:(from_version:int -> Yojson.Safe.t ->
            (Yojson.Safe.t, error_category) result) ->
  unit ->
  'a state_codec

type transition_source =
  | Command
  | Event
  | Command_or_event
[@@deriving yojson]

(** What a transition does after its guard passes. [set_state] applies shallow
    key replacements to an object state. [step] optionally runs a PAR
    [workflow_step]; its result is stored under [result_var], or merged into
    the state fields when both are objects. *)
type transition_action = {
  set_state : (string * Yojson.Safe.t) list [@default []];
  step : workflow_step option;
  result_var : string option;
}
[@@deriving yojson]

type state_transition = {
  name : string;
  on : transition_source;
  event_name : string;
  guard : expression option;
  action : transition_action;
}
[@@deriving yojson]

type state_machine_definition = {
  id : string;
  name : string;
  version : int;
  state_schema_version : int;
  transitions : state_transition list;
  initial_step : workflow_step option;
  timeout : float;
  max_transitions : int;
}
[@@deriving yojson]

type definition_info = {
  id : string;
  name : string;
  version : int;
  state_schema_version : int;
  transition_count : int;
}

type fault_point =
  | Step_before
  | Step_after
  | Checkpoint_before
  | Checkpoint_after
  | Effect_check_before
  | Effect_commit_before
  | Effect_commit_after
  | State_commit_before
  | State_commit_after

exception Simulated_crash of string

val fault_point_name : fault_point -> string
val crash_at : fault_point list -> fault_point -> string -> unit

type t

val create :
  ?clock:(unit -> float) ->
  ?sleep:(float -> unit) ->
  ?generate_id:(string -> string) ->
  ?publish_event:(event -> unit) ->
  ?fault_injector:(fault_point -> string -> unit) ->
  persistence_service ->
  (t, error_category) result

(** [register_json_definition] registers the JSON contract used by Python
    callers. Definitions are immutable by [(id, version)]: registering the
    same JSON again is idempotent, while a changed definition is rejected. *)
val register_json_definition :
  t -> state_machine_definition -> (definition_info, error_category) result

(** Typed registration also installs validation and migration for future state
    commits. Re-registering the same immutable definition with its codec is
    allowed after process restart. *)
val register_definition :
  t ->
  id:string ->
  version:int ->
  name:string ->
  'a state_codec ->
  transitions:state_transition list ->
  ?initial_step:workflow_step ->
  ?timeout:float ->
  ?max_transitions:int ->
  unit ->
  (definition_info, error_category) result

val get_definition :
  t -> id:string -> version:int -> (state_machine_definition option, error_category) result

val list_definitions : t -> (definition_info list, error_category) result

val create_instance_typed :
  t ->
  'a state_codec ->
  definition_id:string ->
  definition_version:int ->
  ?instance_id:string ->
  ?business_key:string ->
  initial_state:'a ->
  unit ->
  (workflow_instance, error_category) result

val create_instance_json :
  t ->
  definition_id:string ->
  definition_version:int ->
  ?instance_id:string ->
  ?business_key:string ->
  ?state_schema_version:int ->
  state:Yojson.Safe.t ->
  unit ->
  (workflow_instance, error_category) result

val get_store :
  t -> string -> (workflow_store option, error_category) result

val get_instance :
  t -> string -> (workflow_instance option, error_category) result

val decode_state :
  'a state_codec -> workflow_store -> ('a, error_category) result

val query_instances :
  t ->
  ?business_key:string ->
  ?definition_id:string ->
  ?definition_version:int ->
  ?phase:workflow_instance_phase ->
  ?updated_since:float ->
  ?state_predicate:(Yojson.Safe.t -> bool) ->
  ?limit:int ->
  unit ->
  (workflow_store list, error_category) result

type command_receipt = {
  command : workflow_command;
  duplicate : bool;
}

type event_receipt = {
  event : workflow_inbox_event;
  duplicate : bool;
}

val send_command :
  t ->
  instance_id:string ->
  name:string ->
  payload:Yojson.Safe.t ->
  ?idempotency_key:string ->
  ?sequence:int ->
  ?source:string ->
  unit ->
  (command_receipt, error_category) result

val send_event :
  t ->
  instance_id:string ->
  name:string ->
  payload:Yojson.Safe.t ->
  ?idempotency_key:string ->
  ?sequence:int ->
  ?source:string ->
  unit ->
  (event_receipt, error_category) result

val retry_command :
  t -> instance_id:string -> command_id:string ->
  (command_receipt, error_category) result

val cancel_instance :
  t -> instance_id:string -> ?reason:string -> unit ->
  (command_receipt, error_category) result

val terminate_instance :
  t -> instance_id:string -> ?reason:string -> unit ->
  (command_receipt, error_category) result

val resume_instance :
  t -> instance_id:string -> (command_receipt, error_category) result

val approve_instance :
  t -> instance_id:string -> approver:string ->
  (command_receipt, error_category) result

val reject_instance_approval :
  t -> instance_id:string -> approver:string -> reason:string ->
  (command_receipt, error_category) result

(** Run one leased attempt. The caller supplies the same execution context
    used by the workflow engine; [run_once] replaces its variables, stable
    instance identity, attempt callbacks and durable effect hook. A second
    executor is rejected until the lease expires, and every state commit is
    fenced so a stale executor cannot overwrite a successor. *)
val run_once :
  t ->
  instance_id:string ->
  owner:string ->
  pid:int ->
  lease_ttl:float ->
  exec_context:Workflow_engine.exec_context ->
  ((workflow_store * bool), error_category) result

(** Migrate a waiting/ready instance to a newer immutable definition version.
    The migration is atomic: [migrate_state] either returns a state accepted
    by the target contract and the instance changes definition version, or no
    row is modified. *)
val migrate_instance :
  t ->
  instance_id:string ->
  to_definition_version:int ->
  migrate_state:(state_schema_version:int -> Yojson.Safe.t ->
                 (Yojson.Safe.t, error_category) result) ->
  (workflow_store, error_category) result

(** State-schema migration using a registered typed codec. *)
val migrate_instance_state :
  t -> 'a state_codec -> instance_id:string ->
  ?to_definition_version:int ->
  unit ->
  (workflow_store, error_category) result

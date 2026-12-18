open Types

type 'a state_codec = {
  state_schema_version : int;
  encode : 'a -> Yojson.Safe.t;
  decode : Yojson.Safe.t -> ('a, error_category) result;
  validate : 'a -> (unit, error_category) result;
  migrate :
    from_version:int -> Yojson.Safe.t ->
    (Yojson.Safe.t, error_category) result;
}

let make_state_codec ~state_schema_version ~encode ~decode ~validate
    ?migrate () =
  let migrate =
    Option.value migrate
      ~default:(fun ~from_version json ->
        if from_version = state_schema_version then Ok json
        else
          Result.Error
            (Invalid_input
               (Printf.sprintf
                  "no state migration registered from schema %d to %d"
                  from_version state_schema_version)))
  in
  { state_schema_version; encode; decode; validate; migrate }

type transition_source =
  | Command
  | Event
  | Command_or_event
[@@deriving yojson]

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

exception Simulated_crash = Workflow_engine.Simulated_crash

let fault_point_name = function
  | Step_before -> "step.before"
  | Step_after -> "step.after"
  | Checkpoint_before -> "checkpoint.before"
  | Checkpoint_after -> "checkpoint.after"
  | Effect_check_before -> "effect_check.before"
  | Effect_commit_before -> "effect_commit.before"
  | Effect_commit_after -> "effect_commit.after"
  | State_commit_before -> "state_commit.before"
  | State_commit_after -> "state_commit.after"

let crash_at points point detail =
  if List.mem point points then
    raise (Simulated_crash (fault_point_name point ^ ": " ^ detail))

type command_receipt = {
  command : workflow_command;
  duplicate : bool;
}

type event_receipt = {
  event : workflow_inbox_event;
  duplicate : bool;
}

type engine_wait = {
  wait_kind : workflow_wait_kind;
  deadline : float option;
  result_var : string option;
  checkpoint : workflow_checkpoint;
}

type engine_suspension = {
  prompt : string;
  allowed_roles : string list;
  checkpoint : workflow_checkpoint;
}

type state_contract = {
  schema_version : int;
  validate_json : Yojson.Safe.t -> (unit, error_category) result;
  migrate :
    from_version:int -> Yojson.Safe.t ->
    (Yojson.Safe.t, error_category) result;
}

type definition_entry = {
  definition : state_machine_definition;
  contract : state_contract;
}

type t = {
  persistence : persistence_service;
  definitions : ((string * int), definition_entry) protected_hashtbl;
  clock : unit -> float;
  sleep_override : (float -> unit) option;
  generate_id : string -> string;
  publish_event : (event -> unit) option;
  fault_injector : (fault_point -> string -> unit) option;
}

let publish t event =
  match t.publish_event with
  | None -> ()
  | Some publish ->
    (try publish event with exn ->
       Logs.err (fun m ->
         m "workflow_runtime: event publish failed: %s"
           (Printexc.to_string exn)))

let hit t point detail =
  match t.fault_injector with
  | None -> ()
  | Some inject -> inject point detail

let bind result f =
  match result with
  | Ok value -> f value
  | Error _ as error -> error

let map result f =
  match result with
  | Ok value -> Ok (f value)
  | Error _ as error -> error

let map_r f result =
  map result f

let invalid format =
  Printf.ksprintf (fun message -> Result.Error (Invalid_input message)) format

let definition_storage_key id version =
  Printf.sprintf "@workflow-runtime-definition/%s/%d" id version

let json_contract schema_version =
  {
    schema_version;
    validate_json = (fun _ -> Ok ());
    migrate = (fun ~from_version:_ json -> Ok json);
  }

let typed_contract (codec : 'a state_codec) =
  let validate_json json =
    bind (codec.decode json) codec.validate
  in
  let migrate ~from_version json =
    if from_version = codec.state_schema_version then Ok json
    else
      bind (codec.migrate ~from_version json) (fun migrated ->
        bind (validate_json migrated) (fun () -> Ok migrated))
  in
  {
    schema_version = codec.state_schema_version;
    validate_json;
    migrate;
  }

let definition_info entry =
  let definition = entry.definition in
  {
    id = definition.id;
    name = definition.name;
    version = definition.version;
    state_schema_version = definition.state_schema_version;
    transition_count = List.length definition.transitions;
  }

let validate_step def_id def_version field step =
  let temporary : workflow_def = {
    id = def_id ^ ":" ^ field;
    name = "runtime validation";
    version = max 1 def_version;
    steps = step;
    variables = [];
    failure_policy = Fail_fast;
    parallel_limit = 4;
    timeout = 60.0;
  } in
  match Validation.validate_workflow_def temporary with
  | Ok () -> Ok ()
  | Result.Error message -> invalid "%s: %s" field message

let validate_definition (definition : state_machine_definition) =
  if String.trim definition.id = "" then
    invalid "definition id must not be empty"
  else if String.trim definition.name = "" then
    invalid "definition name must not be empty"
  else if definition.version <= 0 then
    invalid "definition version must be > 0 (got %d)" definition.version
  else if definition.state_schema_version <= 0 then
    invalid "state schema version must be > 0 (got %d)"
      definition.state_schema_version
  else if not (Float.is_finite definition.timeout)
          || definition.timeout <= 0.0 then
    invalid "definition timeout must be finite and > 0 (got %g)"
      definition.timeout
  else if definition.max_transitions <= 0 then
    invalid "max_transitions must be > 0 (got %d)"
      definition.max_transitions
  else
    let names = Hashtbl.create (List.length definition.transitions) in
    let rec check_transitions = function
      | [] -> Ok ()
      | (transition : state_transition) :: rest ->
        if String.trim transition.name = "" then
          invalid "transition name must not be empty"
        else if Hashtbl.mem names transition.name then
          invalid "duplicate transition name %S" transition.name
        else if String.trim transition.event_name = "" then
          invalid "transition %S event_name must not be empty"
            transition.name
        else begin
          Hashtbl.add names transition.name ();
          match transition.action.step with
          | None -> check_transitions rest
          | Some step ->
            (match
               validate_step definition.id definition.version
                 ("transition " ^ transition.name) step
             with
             | Ok () -> check_transitions rest
             | Error _ as error -> error)
        end
    in
    match check_transitions definition.transitions with
    | Error _ as error -> error
    | Ok () ->
      (match definition.initial_step with
       | None -> Ok ()
       | Some step ->
         validate_step definition.id definition.version "initial_step" step)

let stored_definition_json definition =
  let json = state_machine_definition_to_yojson definition in
  match json with
  | `Assoc fields ->
    `Assoc (("__workflow_runtime_definition", `Bool true) :: fields)
  | _ -> json

let load_definition_entry json =
  match json with
  | `Assoc fields ->
    (match List.assoc_opt "__workflow_runtime_definition" fields with
     | Some (`Bool true) ->
       let definition_json =
         `Assoc
           (List.remove_assoc "__workflow_runtime_definition" fields)
       in
       (match state_machine_definition_of_yojson definition_json with
        | Ok definition ->
          Ok {
            definition;
            contract = json_contract definition.state_schema_version;
          }
        | Result.Error message ->
          Result.Error (Internal ("workflow runtime definition: " ^ message)))
     | _ -> Ok { definition = {
         id = "";
         name = "";
         version = 0;
         state_schema_version = 0;
         transitions = [];
         initial_step = None;
         timeout = 0.0;
         max_transitions = 0;
       }; contract = json_contract 0 })
  | _ -> Ok { definition = {
      id = "";
      name = "";
      version = 0;
      state_schema_version = 0;
      transitions = [];
      initial_step = None;
      timeout = 0.0;
      max_transitions = 0;
    }; contract = json_contract 0 }

let default_generate_id kind =
  let uuid = Uuidm.v4_gen (Random.State.make_self_init ()) () in
  Printf.sprintf "%s-%s" kind (Uuidm.to_string uuid)

let create ?clock ?sleep ?(generate_id = default_generate_id)
    ?(publish_event = fun _ -> ())
    ?(fault_injector = fun _ _ -> ()) persistence =
  let current_now, _ = Workflow_engine.current_clock_functions () in
  let clock = Option.value clock ~default:current_now in
  match persistence.load_all_workflow_defs_fn () with
  | Error _ as error -> error
  | Ok definitions ->
    let table = {
      data = Hashtbl.create 16;
      mutex = Eio.Mutex.create ();
    } in
    let rec load = function
      | [] -> Ok {
          persistence;
          definitions = table;
          clock;
          sleep_override = sleep;
          generate_id;
          publish_event = Some publish_event;
          fault_injector = Some fault_injector;
        }
      | (storage_key, json) :: rest ->
        if not (String.starts_with ~prefix:"@workflow-runtime-definition/"
                  storage_key)
        then load rest
        else
          match load_definition_entry json with
          | Error _ as error -> error
          | Ok entry ->
            let definition = entry.definition in
            htbl_set table (definition.id, definition.version) entry;
            load rest
    in
    load definitions

let persist_definition t (definition : state_machine_definition) =
  t.persistence.save_workflow_def_fn
    (definition_storage_key definition.id definition.version)
    (stored_definition_json definition)

let register_json_definition t definition =
  match validate_definition definition with
  | Error _ as error -> error
  | Ok () ->
    Eio.Mutex.use_rw ~protect:false t.definitions.mutex (fun () ->
      let key = (definition.id, definition.version) in
      match Hashtbl.find_opt t.definitions.data key with
      | Some existing when existing.definition <> definition ->
        invalid
          "workflow definition %s version %d is immutable and already registered"
          definition.id definition.version
      | Some existing ->
        Ok (definition_info existing)
      | None ->
        let entry = {
          definition;
          contract = json_contract definition.state_schema_version;
        } in
        match persist_definition t definition with
        | Ok () ->
          Hashtbl.replace t.definitions.data key entry;
          Ok (definition_info entry)
        | Error _ as error -> error)

let register_definition t ~id ~version ~name (codec : 'a state_codec)
    ~transitions ?initial_step ?(timeout = 3600.0)
    ?(max_transitions = 10_000) () =
  let definition = {
    id;
    name;
    version;
    state_schema_version = codec.state_schema_version;
    transitions;
    initial_step;
    timeout;
    max_transitions;
  } in
  match validate_definition definition with
  | Error _ as error -> error
  | Ok () ->
    Eio.Mutex.use_rw ~protect:false t.definitions.mutex (fun () ->
      let key = (id, version) in
      let entry = { definition; contract = typed_contract codec } in
      match Hashtbl.find_opt t.definitions.data key with
      | Some existing when existing.definition <> definition ->
        invalid
          "workflow definition %s version %d is immutable and already registered"
          id version
      | Some _ ->
        (* Re-registering the identical definition may attach its OCaml codec
           after a process restart. *)
        Hashtbl.replace t.definitions.data key entry;
        Ok (definition_info entry)
      | None ->
        match persist_definition t definition with
        | Ok () ->
          Hashtbl.replace t.definitions.data key entry;
          Ok (definition_info entry)
        | Error _ as error -> error)

let get_definition t ~id ~version =
  Eio.Mutex.use_ro t.definitions.mutex (fun () ->
    match Hashtbl.find_opt t.definitions.data (id, version) with
    | None -> Ok None
    | Some entry -> Ok (Some entry.definition))

let list_definitions t =
  Eio.Mutex.use_ro t.definitions.mutex (fun () ->
    Hashtbl.fold
      (fun _ entry acc -> definition_info entry :: acc)
      t.definitions.data []
    |> List.sort (fun a b ->
         let by_id = String.compare a.id b.id in
         if by_id <> 0 then by_id else compare a.version b.version)
    |> fun definitions -> Ok definitions)

let definition_entry_exn t ~id ~version =
  match htbl_get t.definitions (id, version) with
  | Some entry -> Ok entry
  | None ->
    invalid "workflow runtime definition not found: %s version %d"
      id version

let audit_sequence store =
  List.fold_left
    (fun acc (audit : workflow_audit_record) ->
       max acc audit.audit_sequence)
    0 store.audits

let append_audit store ~kind ?state_version_from ?state_version_to
    ?command_id ?run_attempt ?step_id ?(data = `Null) timestamp =
  let audit : workflow_audit_record = {
    audit_sequence = audit_sequence store + 1;
    instance_id = store.instance.instance_id;
    kind;
    state_version_from;
    state_version_to;
    command_id;
    run_attempt;
    step_id;
    data;
    timestamp;
  } in
  { store with audits = store.audits @ [audit] }

let validate_instance_state entry state_schema_version state =
  if state_schema_version > entry.contract.schema_version then
    invalid
      "state schema version %d is newer than runtime contract %d"
      state_schema_version entry.contract.schema_version
  else
    bind (entry.contract.migrate ~from_version:state_schema_version state)
      (fun migrated ->
         bind (entry.contract.validate_json migrated)
           (fun () -> Ok (migrated, entry.contract.schema_version)))

let create_instance_internal t ~definition_id ~definition_version
    ?instance_id ?business_key ~state_schema_version state =
  match definition_entry_exn t ~id:definition_id ~version:definition_version with
  | Error _ as error -> error
  | Ok entry ->
    (match business_key with
     | Some key when String.trim key = "" ->
       invalid "business_key must not be empty"
     | _ -> Ok ())
    |> (fun result -> bind result (fun () ->
         validate_instance_state entry state_schema_version state))
    |> (fun result -> bind result (fun (state, state_schema_version) ->
      let instance_id =
        Option.value instance_id
          ~default:(t.generate_id "workflow-instance")
      in
      let now = t.clock () in
      let instance = {
        instance_id;
        business_key;
        definition_id;
        definition_version;
        state_schema_version;
        state;
        state_version = 1;
        phase = Instance_active;
        wait = None;
        active_attempt = None;
        fencing_token = 0;
        lease_owner = None;
        lease_pid = None;
        lease_expires_at = None;
        last_error = None;
        created_at = now;
        updated_at = now;
      } in
      let store = {
        instance;
        checkpoint = None;
        attempts = [];
        step_attempts = [];
        commands = [];
        inbox = [];
        effects = [];
        timers = [];
        audits = [];
      } in
      let store =
        append_audit store ~kind:"instance_created"
          ~state_version_to:1
          ~data:(`Assoc [
            ("definition_id", `String definition_id);
            ("definition_version", `Int definition_version);
            ("state_schema_version", `Int state_schema_version);
          ])
          now
      in
      match t.persistence.create_workflow_store_fn store with
      | Ok () ->
        publish t (Workflow_instance_created {
          instance_id;
          definition_id;
          definition_version;
        });
        Ok instance
      | Error _ as error -> error))

let create_instance_json t ~definition_id ~definition_version
    ?instance_id ?business_key ?state_schema_version ~state () =
  let state_schema_version =
    match state_schema_version with
    | Some version -> version
    | None ->
      match htbl_get t.definitions (definition_id, definition_version) with
      | Some entry -> entry.definition.state_schema_version
      | None -> 1
  in
  create_instance_internal t ~definition_id ~definition_version
    ?instance_id ?business_key ~state_schema_version state

let create_instance_typed t (codec : 'a state_codec) ~definition_id
    ~definition_version ?instance_id ?business_key ~initial_state () =
  match codec.validate initial_state with
  | Error _ as error -> error
  | Ok () ->
    create_instance_internal t ~definition_id ~definition_version
      ?instance_id ?business_key
      ~state_schema_version:codec.state_schema_version
      (codec.encode initial_state)

let get_store t instance_id =
  t.persistence.load_workflow_store_fn instance_id

let get_instance t instance_id =
  match get_store t instance_id with
  | Error _ as error -> error
  | Ok None -> Ok None
  | Ok (Some store) -> Ok (Some store.instance)

let decode_state (codec : 'a state_codec) store =
  let instance = store.instance in
  match
    codec.migrate ~from_version:instance.state_schema_version
      instance.state
  with
  | Error _ as error -> error
  | Ok json ->
    bind (codec.decode json) (fun value ->
      bind (codec.validate value) (fun () -> Ok value))

let query_instances t ?business_key ?definition_id ?definition_version ?phase
    ?updated_since ?state_predicate ?limit () =
  bind (t.persistence.list_workflow_stores_fn ()) (fun stores ->
    let matches store =
      let instance = store.instance in
      (match business_key with
       | Some key -> instance.business_key = Some key
       | None -> true)
      && (match definition_id with
          | Some id -> instance.definition_id = id
          | None -> true)
      && (match definition_version with
          | Some version -> instance.definition_version = version
          | None -> true)
      && (match phase with
          | Some expected -> instance.phase = expected
          | None -> true)
      && (match updated_since with
          | Some since -> instance.updated_at >= since
          | None -> true)
      && (match state_predicate with
          | Some predicate -> predicate instance.state
          | None -> true)
    in
    let stores = List.filter matches stores in
    let stores =
      List.sort
        (fun a b ->
           let by_time =
             compare b.instance.updated_at a.instance.updated_at
           in
           if by_time <> 0 then by_time
           else String.compare a.instance.instance_id b.instance.instance_id)
        stores
    in
    let stores =
      match limit with
      | Some count when count >= 0 -> List.filteri (fun index _ -> index < count) stores
      | _ -> stores
    in
    Ok stores)

let instance_exists t instance_id =
  match get_store t instance_id with
  | Error _ as error -> error
  | Ok None -> invalid "workflow instance not found: %s" instance_id
  | Ok (Some store) -> Ok store

let terminal_phase = function
  | Instance_completed | Instance_failed | Instance_cancelled -> true
  | Instance_active | Instance_waiting | Instance_suspended -> false

let send_command t ~instance_id ~name ~payload ?idempotency_key ?sequence
    ?(source = "external") () =
  bind (instance_exists t instance_id) (fun store ->
    if terminal_phase store.instance.phase then
      invalid "workflow instance %s is already terminal" instance_id
    else
    let command_id = t.generate_id "workflow-command" in
    let idempotency_key =
      Option.value idempotency_key ~default:command_id
    in
    let command : workflow_command = {
      command_id;
      instance_id;
      idempotency_key;
      sequence = Option.value sequence ~default:0;
      source;
      name;
      payload;
      status = Command_pending;
      result = None;
      error = None;
      created_at = t.clock ();
      processed_at = None;
    } in
    match
      Tracing.with_span ~name:"workflow.command.receive"
        ~attributes:[
          ("par.workflow.instance_id", instance_id);
          ("par.workflow.command_id", command_id);
          ("par.workflow.command_name", name);
          ("par.workflow.command_source", source);
        ]
        (fun () -> t.persistence.append_workflow_command_fn command)
    with
    | Error _ as error -> error
    | Ok stored ->
      if stored.command_id = command_id then
        publish t (Workflow_command_received {
          instance_id;
          command_id = stored.command_id;
          name = stored.name;
          source = stored.source;
          sequence = stored.sequence;
        });
      Ok { command = stored; duplicate = stored.command_id <> command_id })

let send_event t ~instance_id ~name ~payload ?idempotency_key ?sequence
    ?(source = "external") () =
  bind (instance_exists t instance_id) (fun store ->
    if terminal_phase store.instance.phase then
      invalid "workflow instance %s is already terminal" instance_id
    else
    let event_id = t.generate_id "workflow-event" in
    let idempotency_key = Option.value idempotency_key ~default:event_id in
    let event : workflow_inbox_event = {
      event_id;
      instance_id;
      idempotency_key;
      sequence = Option.value sequence ~default:0;
      source;
      name;
      payload;
      status = Inbox_pending;
      error = None;
      created_at = t.clock ();
      consumed_at = None;
    } in
    match
      Tracing.with_span ~name:"workflow.event.receive"
        ~attributes:[
          ("par.workflow.instance_id", instance_id);
          ("par.workflow.event_id", event_id);
          ("par.workflow.event_name", name);
          ("par.workflow.event_source", source);
        ]
        (fun () -> t.persistence.append_workflow_inbox_event_fn event)
    with
    | Error _ as error -> error
    | Ok stored ->
      if stored.event_id = event_id then
        publish t (Workflow_event_received {
          instance_id;
          event_id = stored.event_id;
          name = stored.name;
          source = stored.source;
          sequence = stored.sequence;
        });
      Ok { event = stored; duplicate = stored.event_id <> event_id })

let retry_command t ~instance_id ~command_id =
  bind (instance_exists t instance_id) (fun store ->
    match
      List.find_opt
        (fun (command : workflow_command) -> command.command_id = command_id)
        store.commands
    with
    | None ->
      invalid "workflow command not found: %s" command_id
    | Some original ->
      let reset_result =
        if terminal_phase store.instance.phase then
          let now = t.clock () in
          let instance = {
            store.instance with
            phase = Instance_active;
            wait = None;
            last_error = None;
            updated_at = now;
          } in
          let store = { store with instance } in
          let store =
            append_audit store ~kind:"manual_retry_requested"
              ~command_id ~data:original.payload now
          in
          t.persistence.commit_workflow_store_fn
            ~expected_fencing_token:store.instance.fencing_token store
        else Ok ()
      in
      bind reset_result (fun () ->
        send_command t ~instance_id ~name:original.name
          ~payload:original.payload ~source:"manual_retry" ()))

let control_command t instance_id name payload =
  send_command t ~instance_id ~name ~payload ~source:"control" ()

let cancel_instance t ~instance_id ?(reason = "cancelled") () =
  control_command t instance_id "__par_cancel"
    (`Assoc [("reason", `String reason)])

let terminate_instance t ~instance_id ?(reason = "terminated") () =
  control_command t instance_id "__par_terminate"
    (`Assoc [("reason", `String reason)])

let resume_instance t ~instance_id =
  control_command t instance_id "__par_resume" `Null

let approve_instance t ~instance_id ~approver =
  control_command t instance_id "__par_approve"
    (`Assoc [("approver", `String approver)])

let reject_instance_approval t ~instance_id ~approver ~reason =
  control_command t instance_id "__par_reject"
    (`Assoc [
      ("approver", `String approver);
      ("reason", `String reason);
    ])

let pending_commands store =
  store.commands
  |> List.filter (fun (command : workflow_command) ->
       command.status = Command_pending)
  |> List.sort (fun (a : workflow_command) (b : workflow_command) ->
       compare a.sequence b.sequence)

let pending_events store =
  store.inbox
  |> List.filter (fun (event : workflow_inbox_event) ->
       event.status = Inbox_pending)
  |> List.sort (fun (a : workflow_inbox_event)
                      (b : workflow_inbox_event) ->
       compare a.sequence b.sequence)

let variables_of_state state =
  match state with
  | `Assoc fields -> fields
  | value -> [("state", value)]

let replace_assoc fields replacements =
  List.fold_left
    (fun acc (key, value) ->
       (key, value) :: List.filter (fun (existing, _) -> existing <> key) acc)
    fields replacements

let apply_state_patch ~set_state ~result_opt ~result_var state =
  match state with
  | `Assoc fields ->
    let fields = replace_assoc fields set_state in
    let fields =
      match result_opt, result_var with
      | Some result, Some key -> replace_assoc fields [(key, result)]
      | Some `Null, None -> fields
      | Some (`Assoc result_fields), None ->
        replace_assoc fields result_fields
      | Some result, None ->
        replace_assoc fields [("result", result)]
      | None, _ -> fields
    in
    `Assoc fields
  | other ->
    let result_fields =
      match result_opt, result_var with
      | Some result, Some key -> [(key, result)]
      | Some `Null, None -> []
      | Some result, None -> [("result", result)]
      | None, _ -> []
    in
    let fields = replace_assoc set_state result_fields in
    if fields = [] then other else `Assoc fields

let error_of_exception exn : error_category =
  if Printexc.to_string exn = "Workflow_engine.Workflow_timeout" then
    Types.Timeout
  else Internal (Printexc.to_string exn)

let phase_of_wait_kind = function
  | Wait_for_approval _ -> Instance_suspended
  | Wait_for_event _ | Wait_for_condition _ | Wait_for_time _ ->
    Instance_waiting

let wait_kind_name = function
  | Wait_for_event _ -> "event"
  | Wait_for_condition _ -> "condition"
  | Wait_for_time _ -> "time"
  | Wait_for_approval _ -> "approval"

let update_attempt store ~attempt_id ~status ~error ~finished_at ~checkpoint =
  let attempts =
    List.map
      (fun (attempt : workflow_attempt) ->
         if attempt.attempt_id <> attempt_id then attempt
         else {
           attempt with
           status;
           error;
           finished_at;
           elapsed =
             Option.map
               (fun ended -> ended -. attempt.started_at)
               finished_at;
           checkpoint;
         })
      store.attempts
  in
  { store with attempts }

let engine_attempt_status = function
  | Workflow_engine.Step_started -> Step_attempt_running
  | Workflow_engine.Step_succeeded -> Step_attempt_succeeded
  | Workflow_engine.Step_failed -> Step_attempt_failed
  | Workflow_engine.Step_cancelled -> Step_attempt_cancelled
  | Workflow_engine.Step_timed_out -> Step_attempt_timed_out

let upsert_step_attempt store (event : Workflow_engine.step_attempt_event)
    ~instance_id ~run_attempt_id ~fencing_token =
  let status = engine_attempt_status event.status in
  let existing =
    List.find_opt
      (fun (attempt : workflow_step_attempt) ->
         attempt.step_attempt_id = event.attempt_id)
      store.step_attempts
  in
  match existing with
  | Some _ ->
    let step_attempts =
      List.map
        (fun (attempt : workflow_step_attempt) ->
           if attempt.step_attempt_id <> event.attempt_id then attempt
           else {
             attempt with
             status;
             result = event.result;
             error = event.error;
             finished_at = event.finished_at;
             elapsed = event.elapsed;
           })
        store.step_attempts
    in
    { store with step_attempts }
  | None ->
    let attempt : workflow_step_attempt = {
      step_attempt_id = event.attempt_id;
      instance_id;
      attempt_id = run_attempt_id;
      attempt_no = event.attempt_no;
      step_id =
        String.concat "." (List.map string_of_int event.path);
      step_path = event.path;
      status;
      result = event.result;
      error = event.error;
      started_at = event.started_at;
      finished_at = event.finished_at;
      elapsed = event.elapsed;
      fencing_token;
    } in
    { store with step_attempts = store.step_attempts @ [attempt] }

let mark_command store command_id status timestamp =
  let commands =
    List.map
      (fun (command : workflow_command) ->
         if command.command_id <> command_id then command
         else {
           command with
           status;
           processed_at = Some timestamp;
         })
      store.commands
  in
  { store with commands }

let request_transition definition source name variables =
  let rec find first_rejection = function
    | [] ->
      Result.Error
        (Option.value first_rejection
           ~default:
             (Invalid_input
                (Printf.sprintf "no matching transition for %s" name)))
    | (transition : state_transition) :: rest ->
      let source_matches =
        match transition.on, source with
        | Command_or_event, _ -> true
        | Command, `Command -> true
        | Event, `Event -> true
        | _ -> false
      in
      if not source_matches || transition.event_name <> name then
        find first_rejection rest
      else
        match transition.guard with
        | None -> Ok transition
        | Some guard ->
          (match Expression.evaluate_to_bool variables guard with
           | Ok true -> Ok transition
           | Ok false ->
             let rejection =
               Permission_denied
                 (Printf.sprintf "guard rejected transition %s"
                    transition.name)
             in
             find
               (match first_rejection with
                | None -> Some rejection
                | Some _ -> first_rejection)
               rest
           | Result.Error error ->
             find
               (match first_rejection with
                | None -> Some error
                | Some _ -> first_rejection)
               rest)
  in
  find None definition.transitions

let migrate_store t ~instance_id ~to_definition_version migrate_state =
  bind (instance_exists t instance_id) (fun store ->
    bind
      (definition_entry_exn t ~id:store.instance.definition_id
         ~version:to_definition_version)
      (fun target ->
        let now = t.clock () in
        let lease_live =
          match store.instance.lease_expires_at with
          | Some expires_at -> expires_at > now
          | None -> false
        in
        if lease_live then
          invalid "cannot migrate workflow %s while an executor lease is active"
            instance_id
        else
          bind
            (migrate_state store.instance.state_schema_version
               store.instance.state)
            (fun state ->
              let state_schema_version = target.contract.schema_version in
              bind
                (validate_instance_state target state_schema_version state)
                (fun (state, state_schema_version) ->
                  let state_version_before = store.instance.state_version in
                  let instance = {
                    store.instance with
                    definition_version = to_definition_version;
                    state_schema_version;
                    state;
                    state_version = store.instance.state_version + 1;
                    updated_at = now;
                  } in
                  let checkpoint =
                    Option.map
                      (fun checkpoint ->
                         { checkpoint with
                           workflow_version = to_definition_version;
                         })
                      store.checkpoint
                  in
                  let store = { store with instance; checkpoint } in
                  let store =
                    append_audit store ~kind:"definition_migrated"
                      ~state_version_from:state_version_before
                      ~state_version_to:instance.state_version
                      ~data:(`Assoc [
                        ("to_definition_version", `Int to_definition_version);
                        ("state_schema_version", `Int state_schema_version);
                      ])
                      now
                  in
                  match
                    t.persistence.commit_workflow_store_fn
                      ~expected_fencing_token:instance.fencing_token store
                  with
                  | Ok () -> Ok store
                  | Error _ as error -> error))))

let migrate_instance t ~instance_id ~to_definition_version ~migrate_state =
  migrate_store t ~instance_id ~to_definition_version
    (fun state_schema_version state ->
       migrate_state ~state_schema_version state)

let migrate_instance_state : type a.
    t -> a state_codec -> instance_id:string ->
    ?to_definition_version:int ->
    unit ->
    (workflow_store, error_category) result =
  fun t (codec : a state_codec) ~instance_id ?to_definition_version () ->
    bind (instance_exists t instance_id) (fun store ->
      bind
        (definition_entry_exn t ~id:store.instance.definition_id
           ~version:store.instance.definition_version)
        (fun current ->
          let target_result =
            match to_definition_version with
            | Some version ->
              bind
                (definition_entry_exn t
                   ~id:store.instance.definition_id ~version)
                (fun target ->
                  if target.contract.schema_version
                     <> codec.state_schema_version then
                    invalid
                      "definition version %d has state schema %d, codec has %d"
                      version target.contract.schema_version
                      codec.state_schema_version
                  else Ok version)
            | None ->
              if current.contract.schema_version
                 = codec.state_schema_version then
                Ok store.instance.definition_version
              else
                let best = ref None in
                htbl_iter t.definitions
                  (fun (id, version) entry ->
                     if id = store.instance.definition_id
                        && entry.contract.schema_version
                           = codec.state_schema_version
                     then
                       match !best with
                       | Some existing when existing >= version -> ()
                       | _ -> best := Some version);
                (match !best with
                 | Some version -> Ok version
                 | None ->
                   invalid
                     "no definition version of %s uses state schema %d"
                     store.instance.definition_id
                     codec.state_schema_version)
          in
          bind target_result (fun target_version ->
            migrate_store t ~instance_id
              ~to_definition_version:target_version
              (fun from_version state ->
                 if from_version > codec.state_schema_version then
                   invalid
                     "state schema %d is newer than codec schema %d"
                     from_version codec.state_schema_version
                 else
                   let migrated =
                     if from_version = codec.state_schema_version then
                       Ok state
                     else codec.migrate ~from_version state
                   in
                   bind migrated (fun json ->
                     bind (codec.decode json) (fun decoded ->
                       bind (codec.validate decoded) (fun () ->
                         Ok (codec.encode decoded))))))))

let run_once t ~instance_id ~owner ~pid ~lease_ttl
    ~exec_context:(base_context : Workflow_engine.exec_context) =
  if String.trim owner = "" then
    invalid "workflow executor owner must not be empty"
  else if not (Float.is_finite lease_ttl) || lease_ttl <= 0.0 then
    invalid "workflow lease ttl must be finite and > 0 (got %g)" lease_ttl
  else
    match
      t.persistence.claim_workflow_lease_fn
        ~instance_id ~owner ~pid ~ttl:lease_ttl
    with
    | Error _ as error -> error
    | Ok claimed ->
      let fencing_token = claimed.instance.fencing_token in
      let store_ref = ref claimed in
      let progressed = ref false in
      let pending_resume_ref : (workflow_wait_resume * (string * Yojson.Safe.t) list) option ref =
        ref None
      in
      let callback_error = ref None in
      let persist store =
        match !callback_error with
        | Some error -> Result.Error error
        | None ->
          hit t State_commit_before instance_id;
          (match
             t.persistence.commit_workflow_store_fn
               ~expected_fencing_token:fencing_token store
           with
           | Ok () ->
             store_ref := store;
             hit t State_commit_after instance_id;
             Ok ()
           | Error error ->
             callback_error := Some error;
             Result.Error error)
      in
      let check_callback_error () =
        match !callback_error with
        | None -> Ok ()
        | Some error -> Result.Error error
      in
      let release () =
        ignore
          (t.persistence.release_workflow_lease_fn
             ~instance_id ~owner)
      in
      let result =
        Fun.protect ~finally:release (fun () ->
          let run_body () =
            let definition =
              match
                definition_entry_exn t
                  ~id:claimed.instance.definition_id
                  ~version:claimed.instance.definition_version
              with
              | Ok entry -> entry
              | Error error -> raise (Failure
                  (Types.string_of_error_category error))
            in
            let definition = definition.definition in
            let stable_run_id =
              Workflow_run_id.of_string instance_id
            in
            let effect_hook : Workflow_engine.effect_hook = {
              check =
                (fun key ->
                   hit t Effect_check_before key;
                   match
                     List.find_opt
                       (fun receipt -> receipt.effect_key = key)
                       (!store_ref).effects
                   with
                   | Some receipt -> Ok (Some receipt.result)
                   | None -> Ok None);
              commit =
                (fun key result ->
                   hit t Effect_commit_before key;
                   if
                     List.exists
                       (fun receipt -> receipt.effect_key = key)
                       (!store_ref).effects
                   then Ok ()
                   else
                     let now = t.clock () in
                     let receipt : workflow_effect_receipt = {
                       effect_key = key;
                       instance_id;
                       step_id = key;
                       result;
                       committed_at = now;
                       fencing_token;
                     } in
                     let store = {
                       (!store_ref) with
                       effects = (!store_ref).effects @ [receipt];
                     } in
                     bind (persist store) (fun () ->
                       hit t Effect_commit_after key;
                       Ok ()));
            } in
            let on_step_attempt (event : Workflow_engine.step_attempt_event) =
              let status =
                match event.status with
                | Workflow_engine.Step_started -> "running"
                | Workflow_engine.Step_succeeded -> "succeeded"
                | Workflow_engine.Step_failed -> "failed"
                | Workflow_engine.Step_cancelled -> "cancelled"
                | Workflow_engine.Step_timed_out -> "timed_out"
              in
              let step_id =
                String.concat "."
                  (List.map string_of_int event.path)
              in
              let store =
                upsert_step_attempt !store_ref event ~instance_id
                  ~run_attempt_id:
                    (Option.value (!store_ref).instance.active_attempt
                       ~default:"")
                  ~fencing_token
              in
              let store =
                append_audit store ~kind:("step_attempt_" ^ status)
                  ~run_attempt:
                    (Option.value store.instance.active_attempt
                       ~default:"")
                  ~step_id
                  ~data:(`Assoc [
                    ("attempt_id", `String event.attempt_id);
                    ("attempt_no", `Int event.attempt_no);
                    ("status", `String status);
                  ])
                  (t.clock ())
              in
              store_ref := store;
              publish t (Workflow_step_attempt_recorded {
                instance_id;
                attempt_id = event.attempt_id;
                step_id;
                attempt_no = event.attempt_no;
                status;
                duration_ms =
                  Option.map (fun seconds -> seconds *. 1000.0)
                    event.elapsed;
              })
              ;
              Tracing.with_span ~name:"workflow.step.attempt"
                ~attributes:[
                  ("par.workflow.instance_id", instance_id);
                  ("par.workflow.definition_id", definition.id);
                  ("par.workflow.definition_version",
                   string_of_int definition.version);
                  ("par.workflow.attempt_id",
                   Option.value (!store_ref).instance.active_attempt
                     ~default:"");
                  ("par.workflow.step_id",
                   String.concat "."
                     (List.map string_of_int event.path));
                  ("par.workflow.step_attempt_no",
                   string_of_int event.attempt_no);
                  ("par.workflow.step_status", status);
                ]
                (fun () -> ())
            in
            let on_step_complete (completion : Workflow_engine.step_completion) =
              let checkpoint : workflow_checkpoint = {
                workflow_id = definition.id;
                workflow_version = definition.version;
                step_path = completion.path;
                variables = completion.variables;
                step_results = [completion.result];
                allowed_roles = None;
                schema_version = 1;
              } in
              let store = {
                (!store_ref) with checkpoint = Some checkpoint;
              } in
              let path =
                String.concat "."
                  (List.map string_of_int completion.path)
              in
              let store =
                append_audit store ~kind:"checkpoint_saved"
                  ~run_attempt:
                    (Option.value store.instance.active_attempt
                       ~default:"")
                  ~step_id:path
                  ~data:(`Assoc [("step_path", `String path)])
                  (t.clock ())
              in
              hit t Checkpoint_before path;
              (match persist store with
               | Ok () -> hit t Checkpoint_after path
               | Error _ -> ())
            in
            let context = {
              base_context with
              variables = variables_of_state (!store_ref).instance.state;
              clock = t.clock;
              sleep =
                (match t.sleep_override with
                 | Some _ as sleep -> sleep
                 | None -> base_context.sleep);
              workflow_run_id = Some stable_run_id;
              workflow_id_resolver =
                (fun () -> Some (definition.id, definition.version));
              on_step_complete = Some on_step_complete;
              on_step_attempt = Some on_step_attempt;
              effect_hook = Some effect_hook;
            } in
            let now = t.clock () in
            let current = !store_ref in
            match current.checkpoint with
            | Some checkpoint when checkpoint.schema_version > 1 ->
              Result.Error
                (Invalid_input
                   (Printf.sprintf
                      "workflow checkpoint schema_version %d is newer than \
                       this runtime understands (1)"
                      checkpoint.schema_version))
            | _ ->
            if terminal_phase current.instance.phase then
              Ok (current, false)
            else begin
              let recovered_attempts =
                List.map
                  (fun (attempt : workflow_attempt) ->
                     if attempt.instance_id = instance_id
                        && attempt.status = Attempt_running
                        && attempt.fencing_token < fencing_token
                     then {
                       attempt with
                       status = Attempt_failed;
                       error =
                         Some
                           (Internal
                              "workflow executor interrupted before attempt \
                               completion");
                       finished_at = Some now;
                       elapsed = Some (now -. attempt.started_at);
                     }
                     else attempt)
                  current.attempts
              in
              let recovered_step_attempts =
                List.map
                  (fun (attempt : workflow_step_attempt) ->
                     if attempt.instance_id = instance_id
                        && attempt.status = Step_attempt_running
                        && attempt.fencing_token < fencing_token
                     then {
                       attempt with
                       status = Step_attempt_failed;
                       error =
                         Some
                           (Internal
                              "workflow executor interrupted before step \
                               completion");
                       finished_at = Some now;
                       elapsed = Some (now -. attempt.started_at);
                     }
                     else attempt)
                  current.step_attempts
              in
              let current = {
                current with
                attempts = recovered_attempts;
                step_attempts = recovered_step_attempts;
              } in
              let max_attempt =
                List.fold_left
                  (fun acc (attempt : workflow_attempt) ->
                     max acc attempt.attempt_no)
                  0 current.attempts
              in
              let attempt_id = t.generate_id "workflow-attempt" in
              let attempt : workflow_attempt = {
                attempt_id;
                instance_id;
                attempt_no = max_attempt + 1;
                fencing_token;
                owner;
                status = Attempt_running;
                checkpoint = current.checkpoint;
                error = None;
                started_at = now;
                finished_at = None;
                elapsed = None;
              } in
              let instance = {
                current.instance with
                active_attempt = Some attempt_id;
                updated_at = now;
              } in
              let store = {
                current with
                instance;
                attempts = recovered_attempts @ [attempt];
              } in
              bind (persist store) (fun () ->
                let remove_timer store wait_id =
                  let timers =
                    List.map
                      (fun (timer : workflow_timer) ->
                         if timer.wait_id <> wait_id || timer.fired then timer
                         else {
                           timer with fired = true; fired_at = Some now;
                         })
                      store.timers
                  in
                  { store with timers }
                in
                let install_wait store ~wait_kind ~deadline ~result_var
                    ~checkpoint ~resume =
                  let wait_id = t.generate_id "workflow-wait" in
                  let wait : workflow_wait = {
                    wait_id;
                    kind = wait_kind;
                    deadline;
                    created_at = now;
                    resume;
                  } in
                  let timers =
                    match deadline with
                    | None -> store.timers
                    | Some wake_at ->
                      let timer : workflow_timer = {
                        timer_id = t.generate_id "workflow-timer";
                        instance_id;
                        wait_id;
                        wake_at;
                        fired = false;
                        fired_at = None;
                      } in
                      store.timers @ [timer]
                  in
                  let phase = phase_of_wait_kind wait_kind in
                  let instance = {
                    store.instance with
                    phase;
                    wait = Some wait;
                    updated_at = now;
                  } in
                  let store = {
                    store with
                    instance;
                    checkpoint = Some checkpoint;
                    timers;
                  } in
                  let store =
                    append_audit store ~kind:"wait_started"
                      ~run_attempt:attempt_id
                      ~data:(`Assoc [
                        ("wait_id", `String wait_id);
                        ("kind", workflow_wait_kind_to_yojson wait_kind);
                        ("result_var", Option.fold ~none:`Null
                           ~some:(fun value -> `String value) result_var);
                      ])
                      now
                  in
                  bind (persist store) (fun () ->
                    publish t (Workflow_wait_started {
                      instance_id;
                      wait_id;
                      kind = wait_kind_name wait_kind;
                    });
                    Tracing.with_span ~name:"workflow.wait.started"
                      ~attributes:[
                        ("par.workflow.instance_id", instance_id);
                        ("par.workflow.wait_id", wait_id);
                        ("par.workflow.wait_kind",
                         wait_kind_name wait_kind);
                        ("par.workflow.attempt_id", attempt_id);
                      ]
                      (fun () -> ());
                    Ok ())
                in
                let invoke_step context step =
                  hit t Step_before definition.id;
                  let outcome =
                    try
                      (match
                         Workflow_engine.with_timeout
                           ?sleep:context.Workflow_engine.sleep
                           ~clock:context.Workflow_engine.clock
                           ~token:context.Workflow_engine.token
                           ~timeout:definition.timeout
                           (fun () ->
                              Workflow_engine.execute_step context step)
                       with
                       | Ok value -> `Ok value
                       | Error error -> `Error error)
                    with
                    | Workflow_engine.Workflow_waiting waiting ->
                      `Waiting {
                        wait_kind = waiting.wait_kind;
                        deadline = waiting.deadline;
                        result_var = waiting.result_var;
                        checkpoint = waiting.checkpoint;
                      }
                    | Workflow_engine.Workflow_suspended suspended ->
                      `Suspended {
                        prompt = suspended.prompt;
                        allowed_roles = suspended.allowed_roles;
                        checkpoint = suspended.checkpoint;
                      }
                    | Eio.Cancel.Cancelled _ as exception_ ->
                      if Cancellation.is_cancelled context.token then
                        let error : Types.error_category =
                          Types.Cancelled
                            (Option.value (Cancellation.reason context.token)
                               ~default:User_cancelled)
                        in
                        `Error error
                      else raise exception_
                    | Workflow_engine.Workflow_timeout ->
                      `Error (Types.Timeout : Types.error_category)
                    | Workflow_engine.Workflow_cancelled reason ->
                      let error : Types.error_category =
                        Types.Cancelled reason
                      in
                      `Error error
                    | Workflow_engine.Simulated_crash _ as exn -> raise exn
                    | exception_ -> `Error (error_of_exception exception_)
                  in
                  hit t Step_after definition.id;
                  outcome
                in
                let apply_action store action result =
                  let updated_state =
                    apply_state_patch
                      ~set_state:action.set_state
                      ~result_opt:result
                      ~result_var:action.result_var
                      store.instance.state
                  in
                  match
                    definition_entry_exn t
                      ~id:store.instance.definition_id
                      ~version:store.instance.definition_version
                  with
                  | Error _ as error -> error
                  | Ok entry ->
                    bind
                      (entry.contract.validate_json updated_state)
                      (fun () ->
                         let instance = {
                           store.instance with
                           state = updated_state;
                           state_schema_version =
                             entry.contract.schema_version;
                           state_version =
                             store.instance.state_version + 1;
                           last_error = None;
                           updated_at = now;
                         } in
                         Ok { store with instance })
                in
                let handle_action store
                    ~(context : Workflow_engine.exec_context)
                    ~action ~payload
                    ~resume_source =
                  match action.step with
                  | None ->
                    bind (apply_action store action None) (fun store ->
                      Ok (`Applied (store, `Null)))
                  | Some step ->
                    let trigger_vars
                        =
                      ("payload", payload)
                      :: ("event", payload)
                      :: variables_of_state (!store_ref).instance.state
                    in
                    let step_context = {
                      context with
                      variables = trigger_vars;
                      workflow_run_id = Some stable_run_id;
                      on_step_complete = None;
                    } in
                    (match invoke_step step_context step with
                     | `Ok result ->
                       bind (apply_action !store_ref action (Some result))
                         (fun store -> Ok (`Applied (store, result)))
                     | `Error error -> Ok (`Error error)
                     | `Waiting waiting ->
                       let deadline = waiting.deadline in
                       bind
                         (install_wait !store_ref
                            ~wait_kind:waiting.wait_kind
                            ~deadline
                            ~result_var:waiting.result_var
                            ~checkpoint:waiting.checkpoint
                            ~resume:resume_source)
                         (fun () -> Ok `Waiting)
                     | `Suspended suspended ->
                       let deadline =
                         match
                           Workflow_engine.Approval_deadline.lookup
                             stable_run_id
                         with
                         | Some deadline ->
                           Some
                             (Workflow_engine.Approval_deadline.deadline_of
                                deadline)
                         | None -> None
                       in
                       let wait_kind =
                         Wait_for_approval {
                           prompt = suspended.prompt;
                           allowed_roles = suspended.allowed_roles;
                         }
                       in
                       bind
                         (install_wait !store_ref ~wait_kind ~deadline
                            ~result_var:None
                            ~checkpoint:suspended.checkpoint
                            ~resume:resume_source)
                         (fun () -> Ok `Waiting))
                in
                let fail_store store (error : Types.error_category) =
                  let attempt_status =
                    match error with
                    | Types.Cancelled _ -> Attempt_cancelled
                    | Types.Timeout -> Attempt_timed_out
                    | _ -> Attempt_failed
                  in
                  let phase =
                    match error with
                    | Types.Cancelled _ -> Instance_cancelled
                    | _ -> Instance_failed
                  in
                  let instance = {
                    store.instance with
                    phase;
                    wait = None;
                    last_error = Some error;
                    updated_at = now;
                  } in
                  let store = { store with instance } in
                  let store =
                    update_attempt store ~attempt_id
                      ~status:attempt_status ~error:(Some error)
                      ~finished_at:(Some now) ~checkpoint:store.checkpoint
                  in
                  let store =
                    append_audit store ~kind:"instance_failed"
                      ~run_attempt:attempt_id
                      ~data:(`Assoc [
                        ("error", error_category_to_yojson error);
                      ])
                      now
                  in
                  bind (persist store) (fun () -> Ok (false, false))
                in
                let complete_attempt store progressed =
                  let status, phase =
                    match store.instance.phase with
                    | Instance_waiting | Instance_suspended ->
                      Attempt_waiting, store.instance.phase
                    | Instance_completed -> Attempt_succeeded, Instance_completed
                    | Instance_cancelled -> Attempt_cancelled, Instance_cancelled
                    | Instance_failed -> Attempt_failed, Instance_failed
                    | Instance_active -> Attempt_succeeded, Instance_active
                  in
                  let instance = {
                    store.instance with
                    phase;
                    active_attempt = None;
                    updated_at = now;
                  } in
                  let store = { store with instance } in
                  let store =
                    update_attempt store ~attempt_id ~status
                      ~error:store.instance.last_error
                      ~finished_at:(Some now) ~checkpoint:store.checkpoint
                  in
                  let store =
                    append_audit store ~kind:"attempt_finished"
                      ~run_attempt:attempt_id
                      ~data:(`Assoc [
                        ("attempt_status", workflow_attempt_status_to_yojson status);
                        ("progressed", `Bool progressed);
                      ])
                      now
                  in
                  bind (persist store) (fun () ->
                    Ok ({ store with instance = {
                      store.instance with
                      lease_owner = None;
                      lease_pid = None;
                      lease_expires_at = None;
                    } }, progressed))
                in
                let rec drive activation_count =
                  if activation_count > definition.max_transitions then
                    fail_store !store_ref
                      (Invalid_input
                         (Printf.sprintf
                            "workflow exceeded max_transitions %d"
                            definition.max_transitions))
                  else
                    match pending_commands !store_ref with
                    | command :: _
                      when command.name = "__par_cancel" ->
                      let reason =
                        match command.payload with
                        | `Assoc fields ->
                          (match List.assoc_opt "reason" fields with
                           | Some (`String reason)
                             when String.trim reason <> "" ->
                             Guard_cancelled reason
                           | _ -> User_cancelled)
                        | _ -> User_cancelled
                      in
                      let error : Types.error_category =
                        Types.Cancelled reason
                      in
                      let store =
                        mark_command !store_ref command.command_id
                          Command_applied now
                      in
                      let store = {
                        store with
                        commands =
                          List.map
                            (fun (stored : workflow_command) ->
                               if stored.command_id <> command.command_id then
                                 stored
                               else {
                                 stored with
                                 result = Some `Null;
                                 processed_at = Some now;
                               })
                            store.commands;
                      } in
                      let instance = {
                        store.instance with
                        phase = Instance_cancelled;
                        wait = None;
                        last_error = Some error;
                        updated_at = now;
                      } in
                      let store = { store with instance } in
                      let store =
                        append_audit store ~kind:"instance_cancelled"
                          ~command_id:command.command_id
                          ~run_attempt:attempt_id ~data:command.payload now
                      in
                      progressed := true;
                      bind (persist store) (fun () -> Ok (false, false))
                    | command :: _
                      when command.name = "__par_terminate" ->
                      let reason =
                        match command.payload with
                        | `Assoc fields ->
                          (match List.assoc_opt "reason" fields with
                           | Some (`String reason) -> reason
                           | _ -> "terminated")
                        | _ -> "terminated"
                      in
                      let error = Types.Invalid_input reason in
                      let store =
                        mark_command !store_ref command.command_id
                          Command_applied now
                      in
                      let instance = {
                        store.instance with
                        phase = Instance_failed;
                        wait = None;
                        last_error = Some error;
                        updated_at = now;
                      } in
                      let store = { store with instance } in
                      let store =
                        append_audit store ~kind:"instance_terminated"
                          ~command_id:command.command_id
                          ~run_attempt:attempt_id ~data:command.payload now
                      in
                      progressed := true;
                      bind (persist store) (fun () -> Ok (false, false))
                    | command :: _
                      when command.name = "__par_approve"
                           || command.name = "__par_reject" ->
                      (match !store_ref.instance.wait with
                       | Some wait
                         when
                           (match wait.kind with
                            | Wait_for_approval _ -> true
                            | _ -> false) ->
                         let approved =
                           command.name = "__par_approve"
                         in
                         let approval_vars =
                           match command.payload with
                           | `Assoc fields ->
                             ("approval", command.payload)
                             :: List.filter
                                  (fun (key, _) ->
                                     key = "approver" || key = "reason")
                                  fields
                           | value -> [("approval", value)]
                         in
                         if approved then
                           pending_resume_ref := Some (wait.resume, approval_vars)
                         else pending_resume_ref := None;
                         Workflow_engine.Approval_deadline.remove
                           stable_run_id;
                         let store =
                           remove_timer !store_ref wait.wait_id
                         in
                         let store =
                           mark_command store command.command_id
                             Command_applied now
                         in
                         let instance = {
                           store.instance with
                           phase =
                             if approved then Instance_active
                             else Instance_failed;
                           wait = None;
                           last_error =
                             if approved then None
                             else
                               Some
                                 (Permission_denied
                                    "workflow approval rejected");
                           updated_at = now;
                         } in
                         let store = {
                           store with
                           instance;
                           commands =
                             List.map
                               (fun (stored : workflow_command) ->
                                  if stored.command_id <> command.command_id
                                  then stored
                                  else {
                                    stored with
                                    result = Some command.payload;
                                    processed_at = Some now;
                                  })
                               store.commands;
                         } in
                         let store =
                           append_audit store ~kind:"approval_resolved"
                             ~command_id:command.command_id
                             ~run_attempt:attempt_id
                             ~data:command.payload now
                         in
                         progressed := true;
                         bind (persist store) (fun () ->
                           publish t (Workflow_wait_completed {
                             instance_id;
                             wait_id = wait.wait_id;
                           });
                           Tracing.with_span ~name:"workflow.wait.completed"
                             ~attributes:[
                               ("par.workflow.instance_id", instance_id);
                               ("par.workflow.wait_id", wait.wait_id);
                             ]
                             (fun () -> ());
                           if approved then
                             drive (activation_count + 1)
                           else Ok (false, false))
                       | _ ->
                         let store =
                           mark_command !store_ref command.command_id
                             Command_rejected now
                         in
                         let store =
                           List.map
                             (fun (stored : workflow_command) ->
                                if stored.command_id <> command.command_id then
                                  stored
                                else {
                                  stored with
                                  error = Some
                                    (Invalid_input
                                       "workflow is not waiting for approval");
                                })
                             store.commands
                           |> fun commands -> { store with commands }
                         in
                         bind (persist store) (fun () ->
                           drive (activation_count + 1)))
                    | command :: _
                      when command.name = "__par_resume" ->
                      (match !store_ref.instance.wait with
                       | None ->
                         let store =
                           mark_command !store_ref command.command_id
                             Command_rejected now
                         in
                         bind (persist store) (fun () ->
                           drive (activation_count + 1))
                       | Some wait ->
                         pending_resume_ref := Some (wait.resume, []);
                         let store =
                           remove_timer !store_ref wait.wait_id
                           |> fun store ->
                           mark_command store command.command_id
                             Command_applied now
                         in
                         let instance = {
                           store.instance with
                           phase = Instance_active;
                           wait = None;
                           updated_at = now;
                         } in
                         let store = { store with instance } in
                         let store =
                           append_audit store ~kind:"wait_force_resumed"
                             ~command_id:command.command_id
                             ~run_attempt:attempt_id
                             ~data:command.payload now
                         in
                         progressed := true;
                         bind (persist store) (fun () ->
                           publish t (Workflow_wait_completed {
                             instance_id;
                             wait_id = wait.wait_id;
                           });
                           Tracing.with_span ~name:"workflow.wait.completed"
                             ~attributes:[
                               ("par.workflow.instance_id", instance_id);
                               ("par.workflow.wait_id", wait.wait_id);
                             ]
                             (fun () -> ());
                           drive (activation_count + 1)))
                    | command :: _ ->
                      (match !store_ref.instance.wait with
                       | Some wait when
                           (match wait.kind with
                            | Wait_for_approval _ -> true
                            | _ -> false) ->
                         let store =
                           mark_command !store_ref command.command_id
                             Command_rejected now
                         in
                         let store =
                           List.map
                             (fun (stored : workflow_command) ->
                                if stored.command_id <> command.command_id then
                                  stored
                                else {
                                  stored with
                                  error =
                                    Some
                                      (Invalid_input
                                         "workflow is waiting for approval");
                                })
                             store.commands
                           |> fun commands -> { store with commands }
                         in
                         bind (persist store) (fun () ->
                           drive (activation_count + 1))
                       | _ ->
                         let variables =
                           ("payload", command.payload)
                           :: ("event", command.payload)
                           :: ("command", `String command.name)
                           :: variables_of_state
                                !store_ref.instance.state
                         in
                         let transition_result =
                           match
                             request_transition definition `Command
                               command.name variables
                           with
                           | Ok transition
                             when
                               (match
                                  !store_ref.instance.wait,
                                  transition.action.step
                                with
                                | Some _, Some _ -> true
                                | _ -> false) ->
                             Result.Error
                               (Invalid_input
                                  "a transition with a step cannot start while \
                                   the instance is waiting")
                           | result -> result
                         in
                         (match transition_result with
                          | Error error ->
                            let store =
                              mark_command !store_ref command.command_id
                                Command_rejected now
                            in
                            let store =
                              List.map
                                (fun (stored : workflow_command) ->
                                   if stored.command_id <> command.command_id
                                   then stored
                                   else { stored with error = Some error })
                                store.commands
                              |> fun commands -> { store with commands }
                            in
                            let store =
                              append_audit store
                                ~kind:"transition_rejected"
                                ~command_id:command.command_id
                                ~run_attempt:attempt_id
                                ~data:
                                  (error_category_to_yojson error)
                                now
                            in
                            progressed := true;
                            bind (persist store) (fun () ->
                              drive (activation_count + 1))
                          | Ok transition ->
                            let resume =
                              Wait_resume_transition {
                                name = transition.name;
                                result_var =
                                  transition.action.result_var;
                                trigger_id = Some command.command_id;
                              }
                            in
                            bind
                              (Tracing.with_span
                                 ~name:"workflow.transition"
                                 ~attributes:[
                                   ("par.workflow.instance_id", instance_id);
                                   ("par.workflow.definition_id",
                                    definition.id);
                                   ("par.workflow.definition_version",
                                    string_of_int definition.version);
                                   ("par.workflow.transition",
                                    transition.name);
                                   ("par.workflow.command_id",
                                    command.command_id);
                                   ("par.workflow.attempt_id",
                                    attempt_id);
                                 ]
                                 (fun () ->
                                    handle_action !store_ref ~context
                                      ~action:transition.action
                                      ~payload:command.payload
                                      ~resume_source:resume))
                              (function
                                | `Error error ->
                                  let store =
                                    mark_command !store_ref command.command_id
                                      Command_rejected now
                                  in
                                  let store =
                                    List.map
                                      (fun (stored : workflow_command) ->
                                         if stored.command_id
                                            <> command.command_id
                                         then stored
                                         else { stored with error = Some error })
                                      store.commands
                                    |> fun commands ->
                                    { store with commands }
                                  in
                                  fail_store store error
                                | `Waiting -> Ok (false, false)
                                | `Applied (store, result) ->
                                  let state_version_before =
                                    (!store_ref).instance.state_version
                                  in
                                  let commands =
                                    List.map
                                      (fun (stored : workflow_command) ->
                                         if stored.command_id
                                            <> command.command_id
                                         then stored
                                         else {
                                           stored with
                                           status = Command_applied;
                                           result = Some result;
                                           error = None;
                                           processed_at = Some now;
                                         })
                                      store.commands
                                  in
                                  let store = { store with commands } in
                                  let store =
                                    append_audit store
                                      ~kind:"transition_applied"
                                      ~state_version_from:state_version_before
                                      ~state_version_to:
                                        store.instance.state_version
                                      ~command_id:command.command_id
                                      ~run_attempt:attempt_id
                                      ~data:
                                        (`Assoc [
                                          ("transition",
                                           `String transition.name);
                                          ("result", result);
                                        ])
                                      now
                                  in
                                  progressed := true;
                                  bind (persist store) (fun () ->
                                    publish t
                                      (Workflow_instance_transitioned {
                                         instance_id;
                                         transition_name = transition.name;
                                         state_version =
                                           store.instance.state_version;
                                         command_id =
                                           Some command.command_id;
                                      });
                                    Tracing.with_span
                                      ~name:"workflow.transition"
                                      ~attributes:[
                                        ("par.workflow.instance_id",
                                         instance_id);
                                        ("par.workflow.definition_id",
                                         definition.id);
                                        ("par.workflow.definition_version",
                                         string_of_int
                                           definition.version);
                                        ("par.workflow.transition",
                                         transition.name);
                                        ("par.workflow.command_id",
                                         command.command_id);
                                        ("par.workflow.attempt_id",
                                         attempt_id);
                                        ("par.workflow.state_version",
                                         string_of_int
                                           store.instance.state_version);
                                      ]
                                      (fun () -> ());
                                    if terminal_phase
                                         (!store_ref).instance.phase
                                    then Ok (false, false)
                                    else drive (activation_count + 1)))))
                    | [] ->
                      (match pending_events !store_ref with
                       | event :: _ ->
                         (match !store_ref.instance.wait with
                          | Some wait
                            when
                              (match wait.kind with
                               | Wait_for_event { event_name; _ } ->
                                 event_name = event.name
                               | _ -> false) ->
                            let wait_kind =
                              match wait.kind with
                              | Wait_for_event { event_name; result_var } ->
                                Wait_for_event { event_name; result_var }
                              | _ -> assert false
                            in
                            let result_var =
                              match wait_kind with
                              | Wait_for_event { result_var; _ } -> result_var
                              | _ -> None
                            in
                            let store =
                              remove_timer !store_ref wait.wait_id
                            in
                            let inbox =
                              List.map
                                (fun (stored : workflow_inbox_event) ->
                                   if stored.event_id <> event.event_id then
                                     stored
                                   else {
                                     stored with
                                     status = Inbox_consumed;
                                     consumed_at = Some now;
                                   })
                                store.inbox
                            in
                            let instance = {
                              store.instance with
                              phase = Instance_active;
                              wait = None;
                              updated_at = now;
                            } in
                            let store = { store with instance; inbox } in
                            let store =
                              append_audit store ~kind:"wait_resumed"
                                ~run_attempt:attempt_id
                                ~data:
                                  (`Assoc [
                                    ("kind", `String "event");
                                    ("event_name", `String event.name);
                                    ("payload", event.payload);
                                  ])
                                now
                            in
                            progressed := true;
                            bind (persist store) (fun () ->
                              resume_pending_wait wait ~store
                                ~variables:
                                  (("event", event.payload)
                                   :: ("event_payload", event.payload)
                                   :: Option.fold ~none:[]
                                     ~some:(fun key ->
                                       [(key, event.payload)])
                                     result_var))
                          | Some wait
                            when
                              (match wait.kind with
                               | Wait_for_condition _ -> false
                               | _ -> true) ->
                            let error =
                              match wait.kind with
                              | Wait_for_event { event_name; _ } ->
                                Invalid_input
                                  (Printf.sprintf
                                     "workflow is waiting for event %s; \
                                      rejected event %s"
                                     event_name event.name)
                              | _ ->
                                Invalid_input
                                  (Printf.sprintf
                                     "workflow is waiting for %s; rejected \
                                      event %s"
                                     (wait_kind_name wait.kind) event.name)
                            in
                            let inbox =
                              List.map
                                (fun (stored : workflow_inbox_event) ->
                                   if stored.event_id <> event.event_id then
                                     stored
                                   else {
                                     stored with
                                     status = Inbox_rejected;
                                     error = Some error;
                                     consumed_at = Some now;
                                   })
                                (!store_ref).inbox
                            in
                            let store = { !store_ref with inbox } in
                            let store =
                              append_audit store ~kind:"event_rejected"
                                ~run_attempt:attempt_id
                                ~data:(error_category_to_yojson error)
                                now
                            in
                            progressed := true;
                            bind (persist store) (fun () ->
                              drive (activation_count + 1))
                          | _ ->
                            let variables =
                              ("event", event.payload)
                              :: ("payload", event.payload)
                              :: variables_of_state
                                   !store_ref.instance.state
                            in
                            let transition_result =
                              match
                                request_transition definition `Event
                                  event.name variables
                              with
                              | Ok transition
                                when
                                  (match
                                     !store_ref.instance.wait,
                                     transition.action.step
                                   with
                                   | Some _, Some _ -> true
                                   | _ -> false) ->
                                Result.Error
                                  (Invalid_input
                                     "a transition with a step cannot start \
                                      while the instance is waiting")
                              | result -> result
                            in
                            (match transition_result with
                             | Error error ->
                               let inbox =
                                 List.map
                                   (fun (stored : workflow_inbox_event) ->
                                      if stored.event_id <> event.event_id then
                                        stored
                                      else {
                                        stored with
                                        status = Inbox_rejected;
                                        error = Some error;
                                        consumed_at = Some now;
                                      })
                                   (!store_ref).inbox
                               in
                               let store = { !store_ref with inbox } in
                               let store =
                                 append_audit store
                                   ~kind:"event_rejected"
                                   ~run_attempt:attempt_id
                                   ~data:
                                     (error_category_to_yojson error)
                                   now
                               in
                               progressed := true;
                               bind (persist store) (fun () ->
                                 drive activation_count)
                             | Ok transition ->
                               let resume =
                                 Wait_resume_transition {
                                   name = transition.name;
                                   result_var =
                                     transition.action.result_var;
                                   trigger_id = Some event.event_id;
                                 }
                               in
                               bind
                                 (Tracing.with_span
                                    ~name:"workflow.transition"
                                    ~attributes:[
                                      ("par.workflow.instance_id",
                                       instance_id);
                                      ("par.workflow.definition_id",
                                       definition.id);
                                      ("par.workflow.definition_version",
                                       string_of_int definition.version);
                                      ("par.workflow.transition",
                                       transition.name);
                                      ("par.workflow.event_id",
                                       event.event_id);
                                      ("par.workflow.attempt_id",
                                       attempt_id);
                                    ]
                                    (fun () ->
                                       handle_action !store_ref ~context
                                         ~action:transition.action
                                         ~payload:event.payload
                                         ~resume_source:resume))
                                 (function
                                   | `Error error ->
                                     let inbox =
                                       List.map
                                         (fun
                                           (stored : workflow_inbox_event) ->
                                            if stored.event_id <> event.event_id
                                            then stored
                                            else {
                                              stored with
                                              status = Inbox_rejected;
                                              error = Some error;
                                              consumed_at = Some now;
                                            })
                                         (!store_ref).inbox
                                     in
                                     fail_store
                                       { !store_ref with inbox } error
                                   | `Waiting -> Ok (false, false)
                                   | `Applied (store, result) ->
                                     let inbox =
                                       List.map
                                         (fun
                                           (stored : workflow_inbox_event) ->
                                            if stored.event_id <> event.event_id
                                            then stored
                                            else {
                                              stored with
                                              status = Inbox_consumed;
                                              consumed_at = Some now;
                                            })
                                         store.inbox
                                     in
                                     let store = { store with inbox } in
                                     let store =
                                       append_audit store
                                         ~kind:"transition_applied"
                                         ~state_version_from:
                                           (!store_ref).instance.state_version
                                         ~state_version_to:
                                           store.instance.state_version
                                         ~run_attempt:attempt_id
                                         ~data:
                                           (`Assoc [
                                             ("transition",
                                              `String transition.name);
                                             ("result", result);
                                           ])
                                         now
                                     in
                                     progressed := true;
                                     bind (persist store) (fun () ->
                                       publish t
                                         (Workflow_instance_transitioned {
                                            instance_id;
                                            transition_name =
                                              transition.name;
                                            state_version =
                                              store.instance.state_version;
                                            command_id = None;
                                         });
                                       Tracing.with_span
                                         ~name:"workflow.transition"
                                         ~attributes:[
                                           ("par.workflow.instance_id",
                                            instance_id);
                                           ("par.workflow.definition_id",
                                            definition.id);
                                           ("par.workflow.definition_version",
                                            string_of_int
                                              definition.version);
                                           ("par.workflow.transition",
                                            transition.name);
                                           ("par.workflow.event_id",
                                            event.event_id);
                                           ("par.workflow.attempt_id",
                                            attempt_id);
                                           ("par.workflow.state_version",
                                            string_of_int
                                              store.instance.state_version);
                                         ]
                                         (fun () -> ());
                                       drive (activation_count + 1)))))
                       | [] ->
                         let store = !store_ref in
                         (match store.instance.phase with
                          | Instance_waiting | Instance_suspended ->
                            let wait = Option.get store.instance.wait in
                            let expired =
                              match wait.deadline with
                              | Some deadline when now >= deadline ->
                                (* Wait_until is due, not expired. *)
                                (match wait.kind with
                                 | Wait_for_time _ -> false
                                 | _ -> true)
                              | _ -> false
                            in
                            if expired then
                              fail_store store Types.Timeout
                            else
                              (match wait.kind with
                               | Wait_for_time { wake_at } when now >= wake_at ->
                                 let store =
                                   remove_timer store wait.wait_id
                                 in
                                 let store =
                                   append_audit store ~kind:"wait_resumed"
                                     ~run_attempt:attempt_id
                                     ~data:(`Assoc [("kind", `String "time")])
                                     now
                                 in
                                 progressed := true;
                                 bind (persist store) (fun () ->
                                   resume_pending_wait wait ~store
                                     ~variables:[])
                               | Wait_for_condition { condition; result_var } ->
                                 let vars =
                                   variables_of_state store.instance.state
                                 in
                                 (match
                                    Expression.evaluate_to_bool vars condition
                                  with
                                  | Ok true ->
                                    let store =
                                      remove_timer store wait.wait_id
                                    in
                                    let store =
                                      append_audit store
                                        ~kind:"wait_resumed"
                                        ~run_attempt:attempt_id
                                        ~data:
                                          (`Assoc
                                             [("kind", `String "condition")])
                                        now
                                    in
                                    progressed := true;
                                    bind (persist store) (fun () ->
                                      resume_pending_wait wait ~store
                                        ~variables:
                                          (Option.fold ~none:[]
                                             ~some:(fun key ->
                                               [(key, `Bool true)])
                                             result_var))
                                  | Ok false -> Ok (false, false)
                                  | Error error -> fail_store store error)
                               | _ -> Ok (false, false))
                          | Instance_active ->
                            (match store.checkpoint with
                             | Some checkpoint ->
                               let pending = !pending_resume_ref in
                               pending_resume_ref := None;
                               let checkpoint =
                                 match pending with
                                 | Some (_, variables) ->
                                   {
                                     checkpoint with
                                     variables =
                                       variables @ checkpoint.variables;
                                   }
                                 | None -> checkpoint
                               in
                               run_resume store checkpoint pending
                             | None ->
                               let entry_completed =
                                 List.exists
                                   (fun audit ->
                                      audit.kind = "entry_completed")
                                   store.audits
                               in
                               if entry_completed then Ok (false, false)
                               else
                                 (match definition.initial_step with
                                  | None ->
                                    let store =
                                      append_audit store
                                        ~kind:"entry_completed"
                                        ~run_attempt:attempt_id
                                        ~data:`Null now
                                    in
                                    let phase =
                                      if definition.transitions = [] then
                                        Instance_completed
                                      else store.instance.phase
                                    in
                                    let store = {
                                      store with
                                      instance = {
                                        store.instance with
                                        phase;
                                        updated_at = now;
                                      };
                                    } in
                                    progressed := true;
                                    bind (persist store) (fun () ->
                                      Ok (true, false))
                                  | Some step ->
                                    let entry_context = {
                                      context with
                                      variables =
                                        variables_of_state
                                          (!store_ref).instance.state;
                                    } in
                                    (match invoke_step entry_context step with
                                     | `Error error ->
                                       fail_store !store_ref error
                                     | `Waiting waiting ->
                                       install_wait !store_ref
                                         ~wait_kind:waiting.wait_kind
                                         ~deadline:waiting.deadline
                                         ~result_var:waiting.result_var
                                         ~checkpoint:waiting.checkpoint
                                         ~resume:Wait_resume_entry
                                       |> map_r (fun () -> (true, false))
                                     | `Suspended suspended ->
                                       let deadline =
                                         match
                                           Workflow_engine.Approval_deadline.lookup
                                             stable_run_id
                                         with
                                         | Some deadline ->
                                           Some
                                             (Workflow_engine.Approval_deadline.deadline_of
                                                deadline)
                                         | None -> None
                                       in
                                       install_wait !store_ref
                                         ~wait_kind:
                                           (Wait_for_approval {
                                              prompt = suspended.prompt;
                                              allowed_roles =
                                                suspended.allowed_roles;
                                            })
                                         ~deadline ~result_var:None
                                         ~checkpoint:suspended.checkpoint
                                         ~resume:Wait_resume_entry
                                       |> map_r (fun () -> (true, false))
                                     | `Ok result ->
                                       bind
                                         (apply_action !store_ref {
                                            set_state = [];
                                            step = None;
                                            result_var = None;
                                          } (Some result))
                                         (fun store ->
                                           let store =
                                             append_audit store
                                               ~kind:"entry_completed"
                                               ~state_version_from:
                                                 store.instance.state_version
                                               ~state_version_to:
                                                 store.instance.state_version
                                               ~run_attempt:attempt_id
                                               ~data:result now
                                           in
                                           let phase =
                                             if definition.transitions = [] then
                                               Instance_completed
                                             else
                                               store.instance.phase
                                           in
                                           let store = {
                                             store with
                                             instance = {
                                               store.instance with
                                               phase;
                                             };
                                           } in
                                           progressed := true;
                                           bind (persist store) (fun () ->
                                             Ok (true, false))))))
                          | Instance_completed | Instance_failed
                          | Instance_cancelled ->
                            Ok (false, false)))
                and resume_pending_wait wait ~store ~variables =
                  publish t (Workflow_wait_completed {
                    instance_id;
                    wait_id = wait.wait_id;
                  });
                  Tracing.with_span ~name:"workflow.wait.completed"
                    ~attributes:[
                      ("par.workflow.instance_id", instance_id);
                      ("par.workflow.wait_id", wait.wait_id);
                    ]
                    (fun () -> ());
                  let checkpoint =
                    Option.value store.checkpoint
                      ~default:{
                        workflow_id = definition.id;
                        workflow_version = definition.version;
                        step_path = [];
                        variables = [];
                        step_results = [];
                        allowed_roles = None;
                        schema_version = 1;
                      }
                  in
                  let checkpoint = {
                    checkpoint with
                    variables = variables @ checkpoint.variables;
                  } in
                  run_resume store checkpoint
                    (Some (wait.resume, variables))
                and run_resume store checkpoint pending =
                  let resume_target =
                    match pending with
                    | Some (resume, _) -> Some resume
                    | None ->
                      (match store.instance.wait with
                       | Some wait -> Some wait.resume
                       | None -> None)
                  in
                  let action_for_resume =
                    match resume_target with
                    | Some (Wait_resume_transition { name; _ }) ->
                      List.find_opt
                        (fun (transition : state_transition) ->
                           transition.name = name)
                        definition.transitions
                    | _ -> None
                  in
                  let step =
                    match resume_target with
                    | Some (Wait_resume_transition _) ->
                      Option.bind action_for_resume
                        (fun (transition : state_transition) ->
                           transition.action.step)
                    | Some Wait_resume_entry | None -> definition.initial_step
                  in
                  let context = {
                    context with
                    variables = checkpoint.variables;
                    on_step_complete =
                      (match resume_target with
                       | Some (Wait_resume_transition _) -> None
                       | Some Wait_resume_entry | None ->
                         context.on_step_complete);
                  } in
                  let outcome =
                    match step with
                    | None -> `Ok `Null
                    | Some step ->
                      try
                        (match
                           Workflow_engine.resume_from_checkpoint context step
                             checkpoint
                         with
                         | Ok value -> `Ok value
                         | Error error -> `Error error)
                      with
                      | Workflow_engine.Workflow_waiting waiting ->
                        `Waiting {
                          wait_kind = waiting.wait_kind;
                          deadline = waiting.deadline;
                          result_var = waiting.result_var;
                          checkpoint = waiting.checkpoint;
                        }
                      | Workflow_engine.Workflow_suspended suspended ->
                        `Suspended {
                          prompt = suspended.prompt;
                          allowed_roles = suspended.allowed_roles;
                          checkpoint = suspended.checkpoint;
                        }
                      | Eio.Cancel.Cancelled _ as exception_ ->
                        if Cancellation.is_cancelled context.token then
                          `Error
                            (let error : Types.error_category =
                               Types.Cancelled
                                 (Option.value
                                    (Cancellation.reason context.token)
                                    ~default:User_cancelled)
                             in
                             error)
                        else raise exception_
                      | Workflow_engine.Simulated_crash _ as exception_ ->
                        raise exception_
                      | exception_ -> `Error (error_of_exception exception_)
                  in
                  match outcome with
                  | `Error error -> fail_store !store_ref error
                  | `Waiting waiting ->
                    install_wait !store_ref ~wait_kind:waiting.wait_kind
                      ~deadline:waiting.deadline
                      ~result_var:waiting.result_var
                      ~checkpoint:waiting.checkpoint
                      ~resume:
                        (Option.value resume_target
                           ~default:Wait_resume_entry)
                    |> map_r (fun () -> (true, false))
                  | `Suspended suspended ->
                    let deadline =
                      match
                        Workflow_engine.Approval_deadline.lookup stable_run_id
                      with
                      | Some deadline ->
                        Some
                          (Workflow_engine.Approval_deadline.deadline_of
                             deadline)
                      | None -> None
                    in
                    install_wait !store_ref
                      ~wait_kind:
                        (Wait_for_approval {
                           prompt = suspended.prompt;
                           allowed_roles = suspended.allowed_roles;
                         })
                      ~deadline ~result_var:None
                      ~checkpoint:suspended.checkpoint
                      ~resume:
                        (Option.value resume_target
                           ~default:Wait_resume_entry)
                    |> map_r (fun () -> (true, false))
                  | `Ok result ->
                    let result =
                      match result with
                      | `List [single] -> single
                      | other -> other
                    in
                    let action =
                      match action_for_resume with
                      | Some transition -> transition.action
                      | None -> {
                          set_state = [];
                          step = None;
                          result_var = None;
                        }
                    in
                    let state_version_before =
                      store.instance.state_version
                    in
                    bind (apply_action !store_ref action (Some result))
                      (fun store ->
                        let checkpoint = None in
                        let store = { store with checkpoint } in
                        let store =
                          match resume_target with
                          | Some
                              (Wait_resume_transition { trigger_id = Some id; _ }) ->
                            let store =
                              List.exists
                                (fun (command : workflow_command) ->
                                   command.command_id = id)
                                store.commands
                              |> fun is_command ->
                              if is_command then
                                {
                                  store with
                                  commands =
                                    List.map
                                      (fun (command : workflow_command) ->
                                         if command.command_id <> id then
                                           command
                                         else {
                                           command with
                                           status = Command_applied;
                                           result = Some result;
                                           processed_at = Some now;
                                         })
                                      store.commands;
                                }
                              else store
                            in
                            {
                              store with
                              inbox =
                                List.map
                                  (fun (event : workflow_inbox_event) ->
                                     if event.event_id <> id then event
                                     else {
                                       event with
                                       status = Inbox_consumed;
                                       consumed_at = Some now;
                                     })
                                  store.inbox;
                            }
                          | _ -> store
                        in
                        let entry_completed =
                          match resume_target with
                          | Some Wait_resume_entry | None -> true
                          | Some (Wait_resume_transition _) -> false
                        in
                        let store =
                          if entry_completed then
                            append_audit store ~kind:"entry_completed"
                              ~run_attempt:attempt_id ~data:result now
                          else store
                        in
                        let store =
                          append_audit store ~kind:"wait_completed"
                            ~state_version_from:state_version_before
                            ~state_version_to:store.instance.state_version
                            ~run_attempt:attempt_id
                            ~data:(`Assoc [("result", result)])
                            now
                        in
                        let phase =
                          if entry_completed && definition.transitions = []
                          then Instance_completed
                          else Instance_active
                        in
                        let store = {
                          store with
                          instance = {
                            store.instance with
                            phase;
                            wait = None;
                            updated_at = now;
                          };
                        } in
                        progressed := true;
                        bind (persist store) (fun () ->
                          if terminal_phase store.instance.phase then
                            Ok (false, false)
                          else drive 0))
                in
                let outcome = drive 0 in
                bind outcome (fun (progressed_any, _) ->
                  let progressed = !progressed || progressed_any in
                  bind (check_callback_error ()) (fun () ->
                    complete_attempt !store_ref progressed)))
            end
          in
          try run_body () with
          | Failure message when String.starts_with ~prefix:"Invalid_input:" message ->
            Result.Error (Invalid_input message)
          | exception_ -> Result.Error (error_of_exception exception_)
          )
      in
      result

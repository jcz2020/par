open Types

(* -------------------------------------------------------------------------- *)
(* Workflow engine — approval deadline tracking                         *)
(* -------------------------------------------------------------------------- *)

module Approval_deadline = struct
  type t = {
    deadline : float;
    switch : Eio.Switch.t;
  }
  let table : (Workflow_run_id.t, t) protected_hashtbl = {
    data = Hashtbl.create 16;
    mutex = Eio.Mutex.create ();
  }

  let record run_id ~deadline ~switch =
    htbl_set table run_id { deadline; switch }

  let lookup run_id =
    htbl_get table run_id

  let deadline_of t = t.deadline

  let switch_of t = t.switch

  let remove run_id =
    htbl_remove table run_id
end

(* -------------------------------------------------------------------------- *)
(* Workflow engine — execution context                                  *)
(* -------------------------------------------------------------------------- *)

(* C3.3: Payload delivered to [on_approval_pending] when a Parallel branch
   suspends for async/webhook approval. Mirrors the fields of
   [Engine.Approval_pending] as a named record so the callback signature is
   stable and does not leak Engine's exception type into [exec_context]. *)
type approval_suspend_payload = {
  run_id : string;
  agent_id : string;
  tool_name : string;
  tool_input : Yojson.Safe.t;
  conv_snapshot : conversation;
  pending_payload : Yojson.Safe.t;
  expires_at : float;
}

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
  workflow_resolver : string -> workflow option;
  on_step_complete : (step_completion -> unit) option;
  workflow_run_id : Workflow_run_id.t option;
  workflow_id_resolver : unit -> (string * int) option;
  workspace : Workspace.workspace;
  workspace_overrides : (string * Workspace.workspace) list;
  approval_handler_overrides : (string * approval_context Approval.approval_handler) list;
  per_call_registry_fn : (Workspace.workspace -> Tool_registry.t) option;
  on_approval_pending :
    (approval_suspend_payload -> [`Block | `Continue]) option;
  on_step_attempt : (step_attempt_event -> unit) option;
  effect_hook : effect_hook option;
  net : Obj.t option;
  clock : unit -> float;
  sleep : (float -> unit) option;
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

let now_impl : (unit -> float) ref = ref Unix.gettimeofday
let sleep_impl : (float -> unit) ref = ref (fun _ -> ())

let set_clock clock =
  let clock =
    (Obj.obj (Obj.repr clock) : _ Eio.Time.clock_ty Eio.Resource.t)
  in
  now_impl := (fun () -> Eio.Time.now clock);
  sleep_impl := (fun seconds ->
    if seconds > 0.0 then Eio.Time.sleep clock seconds)

let set_clock_functions ~now ~sleep =
  now_impl := now;
  sleep_impl := sleep

let current_clock_functions () =
  (!now_impl, !sleep_impl)

let sleep seconds =
  !sleep_impl seconds

let cancellation_error token : error_category =
  Types.Cancelled
    (Option.value (Cancellation.reason token) ~default:User_cancelled)

let is_fatal_error (err : error_category) =
  match err with
  | Types.Timeout | Types.Cancelled _ -> true
  | _ -> false

let with_timeout ?sleep ?clock ~token ~timeout f =
  if Cancellation.is_cancelled token then
    Result.Error (cancellation_error token)
  else if not (Float.is_finite timeout) || timeout <= 0.0 then
    Result.Error
      (Invalid_input
         (Printf.sprintf "workflow timeout must be finite and > 0 (got %g)"
            timeout))
  else
    let timed_out = ref false in
    try
      Eio.Switch.run @@ fun sw ->
      ignore
        (Eio.Fiber.fork_daemon ~sw (fun () ->
           (match sleep with
            | Some sleep -> sleep timeout
            | None ->
              let now = Option.value clock ~default:Unix.gettimeofday in
              let deadline = now () +. timeout in
              while now () < deadline do
                Eio.Fiber.yield ()
              done);
           if not (Cancellation.is_cancelled token) then begin
             timed_out := true;
             Cancellation.request_cancel token
               (Guard_cancelled "workflow timeout");
             Eio.Switch.fail sw Workflow_timeout
           end;
           `Stop_daemon));
      match f () with
      | Ok _ as result when not !timed_out -> result
      | Error _ as result when not !timed_out -> result
      | _ -> Result.Error (Types.Timeout : error_category)
    with
    | Workflow_timeout -> Result.Error (Types.Timeout : error_category)
    | Eio.Cancel.Cancelled _ when !timed_out ->
      Result.Error (Types.Timeout : error_category)

let make_checkpoint ~step_path ?(step_results = []) ?(allowed_roles = None)
    ?variables ctx =
  let workflow_id, workflow_version =
    match ctx.workflow_id_resolver () with
    | Some (id, version) -> id, version
    | None -> "", 1
  in
  {
    workflow_id;
    workflow_version;
    step_path;
    variables = (match variables with Some v -> v | None -> ctx.variables);
    step_results;
    allowed_roles;
    schema_version = 1;
  }

(* -------------------------------------------------------------------------- *)
(* Variable substitution — replace {{key}} with JSON value in template        *)
(* -------------------------------------------------------------------------- *)

let json_value_to_string = function
  | `String s -> s
  | `Int n -> string_of_int n
  | `Float f -> string_of_float f
  | `Bool b -> string_of_bool b
  | `Null -> ""
  | json -> Yojson.Safe.pretty_to_string json

let substitute template vars =
  List.fold_left (fun acc (key, value) ->
    let placeholder = Printf.sprintf "{{%s}}" key in
    Str.global_replace (Str.regexp_string placeholder)
      (json_value_to_string value) acc
  ) template vars

let rec json_substitute (vars : (string * Yojson.Safe.t) list) (json : Yojson.Safe.t) : Yojson.Safe.t =
  match json with
  | `String s -> `String (substitute s vars)
  | `Assoc fields -> `Assoc (List.map (fun (k, v) -> (k, json_substitute vars v)) fields)
  | `List xs -> `List (List.map (json_substitute vars) xs)
  | other -> other

let rec flatten_json prefix (json : Yojson.Safe.t) : (string * Yojson.Safe.t) list =
  match json with
  | `Assoc fields ->
    List.concat_map (fun (k, v) ->
      let path = if prefix = "" then k else prefix ^ "." ^ k in
      match v with
      | `Assoc _ -> flatten_json path v
      | `List _ -> flatten_json path v
      | other -> [(path, other)]
    ) fields
  | `List items ->
    List.concat_map (fun (idx, item) ->
      let path = if prefix = "" then string_of_int idx else prefix ^ "." ^ string_of_int idx in
      flatten_json path item
    ) (List.mapi (fun i v -> (i, v)) items)
  | other -> if prefix = "" then [] else [(prefix, other)]

(* [results] is documented as "every sibling output so far". A resumed run
   starts with an empty loop accumulator but already carries result_N bindings
   in its variables, so the list is rebuilt from the bindings instead of from
   the accumulator. Sorting by index also fixes the order: the accumulator
   version emitted the list reversed. *)
let step_results_from_bindings bindings =
  let prefix = "result_" in
  let plen = String.length prefix in
  bindings
  |> List.filter_map (fun (key, value) ->
      if String.length key > plen
         && (not (String.contains key '.'))
         && String.sub key 0 plen = prefix
      then
        match int_of_string_opt (String.sub key plen (String.length key - plen)) with
        | Some idx -> Some (idx, value)
        | None -> None
      else None)
  |> List.sort (fun (a, _) (b, _) -> compare a b)
  |> List.map snd

(* The result_N / result.N binding scheme, shared by the executor and any
   caller that has to reproduce one step's bindings. *)
let bind_step_result ~idx result =
  let flat = flatten_json "" result in
  ("result", result)
  :: List.map (fun (k, v) -> ("result." ^ k, v)) flat
  @ [ (Printf.sprintf "result_%d" idx, result) ]
  @ List.map (fun (k, v) -> (Printf.sprintf "result_%d.%s" idx k, v)) flat

let notify_step ctx ~path ~variables result =
  match ctx.on_step_complete with
  | Some cb -> cb { path; variables; result }
  | None -> ()

(* Atomic node: a crash inside it leaves the checkpoint before it, and recovery
   re-runs the whole node. Children therefore must not report completion. *)
let without_step_notifications ctx = { ctx with on_step_complete = None }

let retryable policy (error : error_category) =
  List.exists
    (function
      | Any_retryable -> true
      | Timeout -> error = Types.Timeout
      | Rate_limited -> error = Types.Rate_limited
      | External_failure ->
        (match error with Types.External_failure _ -> true | _ -> false)
      | Connection_error -> false)
    policy.retry_on

let retry_delay policy attempt =
  let raw =
    match policy.backoff with
    | Exponential { base; max_delay } ->
      Float.min max_delay
        (base *. Float.pow 2.0 (Float.of_int attempt))
    | Fixed delay -> delay
    | Linear { increment; max_delay } ->
      Float.min max_delay (increment *. Float.of_int (attempt + 1))
  in
  let delay =
    if policy.initial_delay <= 0.0 then raw
    else if attempt = 0 then policy.initial_delay
    else raw
  in
  match policy.jitter with
  | Some factor when factor > 0.0 ->
    let spread = min 1.0 factor in
    delay *. (1.0 -. (Random.float (2.0 *. spread) -. spread))
  | _ -> delay

let optional_timeout ?sleep ?clock ~token timeout f =
  match timeout with
  | None -> f ()
  | Some seconds ->
    with_timeout ?sleep ?clock ~token ~timeout:seconds f

let estimate_json_tokens value =
  max 1 ((String.length (Yojson.Safe.to_string value) + 3) / 4)

(* -------------------------------------------------------------------------- *)
(* Step execution — recursive dispatcher                                      *)
(* -------------------------------------------------------------------------- *)

(* Shared by workflow Agent_call steps and Runtime.invoke_parallel.  The
   workflow path drops the conversation; invoke_parallel returns it so the
   caller can take over a winning branch's history. *)
let response_to_json (resp : llm_response) : Yojson.Safe.t =
  let text_field = match resp.text with
    | Some t -> ("text", `String t)
    | None -> ("text", `Null) in
  let tool_calls_field = match resp.tool_calls with
    | Some tcs -> ("tool_calls", `List (List.map Types.tool_call_to_yojson tcs))
    | None -> ("tool_calls", `Null) in
  `Assoc [text_field; tool_calls_field]

let run_agent_call ?conversation ctx ~agent_id ~prompt :
    (Yojson.Safe.t * conversation, error_category) result =
  match ctx.agent_resolver agent_id with
  | None -> Result.Error (Invalid_input (Printf.sprintf "Agent not found: %s" agent_id))
  | Some agent ->
    (match Engine.run_agent ?conversation
             ~tool_call_hooks:(Some ctx.tool_call_hooks)
             ?net:(Option.map (fun n -> (Obj.obj n : _ Eio.Net.t)) ctx.net)
             ctx.token agent prompt ctx.llm ctx.registry with
     | Ok (resp, conv) -> Result.Ok (response_to_json resp, conv)
     | Result.Error (err, _) -> Result.Error err)

let notify_leaf_attempt ctx ~path f =
  match ctx.on_step_attempt with
  | None -> f ()
  | Some callback ->
    let started_at = ctx.clock () in
    let workflow_id =
      match ctx.workflow_run_id with
      | Some id -> Workflow_run_id.to_string id
      | None -> "workflow"
    in
    let attempt_id =
      Printf.sprintf "%s:%s:1:1" workflow_id
        (String.concat "." (List.map string_of_int path))
    in
    callback {
      attempt_id;
      path;
      attempt_no = 1;
      status = Step_started;
      result = None;
      error = None;
      started_at;
      finished_at = None;
      elapsed = None;
    };
    let finish (outcome : (Yojson.Safe.t, error_category) result) =
      let finished_at = ctx.clock () in
      let status, result, error =
        match outcome with
        | Ok value ->
          Step_succeeded, Some value, None
        | Error Types.Timeout ->
          Step_timed_out, None, Some (Types.Timeout : error_category)
        | Error (Types.Cancelled _ as error) ->
          Step_cancelled, None, Some error
        | Error error ->
          Step_failed, None, Some error
      in
      callback {
        attempt_id;
        path;
        attempt_no = 1;
        status;
        result;
        error;
        started_at;
        finished_at = Some finished_at;
        elapsed = Some (finished_at -. started_at);
      }
    in
    (match f () with
     | Ok _ as outcome -> finish outcome; outcome
     | Error _ as outcome -> finish outcome; outcome
     | exception exn ->
       finish
         (Result.Error
            (Internal (Printexc.to_string exn)));
       raise exn)

let rec execute_step ?(path=[]) ctx step =
  Tracing.with_span ~name:"workflow.step"
    ~attributes:[
      ("par.workflow.path",
       String.concat "." (List.map string_of_int path));
    ]
    ~status:(function Ok _ -> `Ok | Error _ -> `Error)
    (fun () -> execute_step_impl ~path ctx step)

and execute_step_impl ?(path=[]) ctx step =
  Cancellation.check_cancel ctx.token;
  match step with
  | Agent_call { agent_id; prompt_template; response_schema } ->
    notify_leaf_attempt ctx ~path (fun () ->
      match ctx.agent_resolver agent_id with
     | None -> Result.Error (Invalid_input (Printf.sprintf "Agent not found: %s" agent_id))
     | Some agent ->
       let prompt = substitute prompt_template ctx.variables in
       (match response_schema with
        | None ->
           (match run_agent_call ctx ~agent_id ~prompt with
            | Ok (json, _) -> Ok json
            | Result.Error err -> Result.Error err)
        | Some schema ->
          let run_fn =
            if agent.tools <> [] then
              Engine.run_agent_structured ~response_schema:schema
                ~tool_call_hooks:(Some ctx.tool_call_hooks)
                ?net:(Option.map (fun n -> (Obj.obj n : _ Eio.Net.t)) ctx.net)
                ctx.llm ctx.token agent prompt ctx.registry
            else
              Engine.run_structured ~response_schema:schema
                ctx.llm ctx.token agent prompt
          in
          (match run_fn with
           | Ok result ->
             let resp = result.raw_response in
             let text_field = match resp.text with
               | Some t -> ("text", `String t)
               | None -> ("text", `Null) in
             let tool_calls_field = match resp.tool_calls with
               | Some tcs -> ("tool_calls", `List (List.map Types.tool_call_to_yojson tcs))
               | None -> ("tool_calls", `Null) in
             Ok (`Assoc [text_field; tool_calls_field;
                         ("output", result.value)])
           | Result.Error (err, _) -> Result.Error err)))

  | Tool_call { tool_name; input } ->
    notify_leaf_attempt ctx ~path (fun () ->
      match ctx.tool_resolver tool_name with
     | None -> Result.Error (Invalid_input (Printf.sprintf "Tool not found: %s" tool_name))
     | Some _ ->
       (match Tool_registry.resolve ctx.registry tool_name with
        | None -> Result.Error (Internal (Printf.sprintf "Tool handler not registered: %s" tool_name))
        | Some handler ->
           let substituted_input = json_substitute ctx.variables input in
           (* A workflow Tool_call is a tool call like any other: the runtime's
              hook chain must see it, or an approval gate would be bypassable
              by routing the same tool through a workflow step. *)
           let hook_result =
             Hook.run_chain ctx.tool_call_hooks {
               Hook.tool_name;
               tool_call_id =
                 Printf.sprintf "workflow[%s]:%s"
                   (String.concat "." (List.map string_of_int path)) tool_name;
               input = substituted_input;
               has_ui = false;
             }
           in
           let invoke allow_input =
             match handler allow_input ctx.token with
             | Success json -> Ok json
             | Types.Error { category; _ } -> Result.Error category
             | Types.Success_content _ ->
               Result.Error (Invalid_input
                 "Rich tool content is not supported in a workflow Tool_call step")
             | Types.Handoff _ -> Result.Error (Invalid_input "Handoff not supported in workflow step")
             | Types.Approval_required _ -> Result.Error (Invalid_input "Approval not supported in workflow Tool_call step")
           in
           (match hook_result with
            | Hook.Final_allow -> invoke substituted_input
            | Hook.Final_modify modified_input -> invoke modified_input
            | Hook.Final_block reason ->
              Result.Error (Permission_denied
                (Printf.sprintf "tool '%s' blocked by hook: %s" tool_name reason)))))

  | Sequential steps ->
    execute_sequential ~path ctx steps

  | Parallel steps ->
    execute_parallel ~path (without_step_notifications ctx) steps

  | Conditional { condition; then_step; else_step } ->
    (match Expression.evaluate_to_bool ctx.variables condition with
     | Result.Error e -> Result.Error e
     | Ok true -> execute_step ~path (without_step_notifications ctx) then_step
     | Ok false ->
       match else_step with
       | Some s -> execute_step ~path (without_step_notifications ctx) s
       | None -> Ok `Null)

  | Map_reduce { over; step = inner_step; reduce } ->
    execute_map_reduce ~path (without_step_notifications ctx) over inner_step reduce

  | Human_approval { prompt_template; timeout; allowed_roles } ->
    let prompt = substitute prompt_template ctx.variables in
    (match ctx.workflow_run_id with
     | None -> Ok (`Bool true)
     | Some run_id ->
       Approval_deadline.record run_id
         ~deadline:(ctx.clock () +. timeout)
         ~switch:ctx.token.switch;
       let checkpoint = make_checkpoint ~step_path:path
                          ~allowed_roles:(Some allowed_roles) ctx in
       raise (Workflow_suspended {
         prompt;
         allowed_roles;
         checkpoint;
       }))

   | Sub_workflow { workflow_id; variables } ->
    (match ctx.workflow_resolver workflow_id with
     | None ->
       Result.Error (Invalid_input (Printf.sprintf "Sub-workflow not found: %s" workflow_id))
     | Some child_wf ->
       let merged_vars = variables @ ctx.variables in
       (* A sub-workflow's steps belong to its own run, not the parent's, so
          they must not overwrite the parent checkpoint. *)
       let child_ctx = { ctx with variables = merged_vars;
                                   on_step_complete = None } in
       (match execute_workflow child_ctx child_wf with
        | Ok wf_result ->
          (match List.assoc_opt "result" wf_result.outputs with
           | Some v -> Ok v
           | None -> Ok `Null)
        | Error err -> Error err))
  | With_timeout { timeout; step } ->
    with_timeout ?sleep:ctx.sleep ~clock:ctx.clock ~token:ctx.token ~timeout
      (fun () -> execute_step ~path ctx step)

  | Loop { max_iterations; condition; step; timeout; max_tokens } ->
    optional_timeout ?sleep:ctx.sleep ~clock:ctx.clock ~token:ctx.token timeout
      (fun () ->
      execute_loop ~path ctx ~max_iterations ?condition ?max_tokens step)

  | For_each { over; step; max_iterations; timeout; max_tokens } ->
    (match List.assoc_opt over ctx.variables with
     | Some (`List items) when List.length items > max_iterations ->
       Result.Error
         (Invalid_input
            (Printf.sprintf
               "For_each over %s has %d items, exceeding max_iterations %d"
               over (List.length items) max_iterations))
     | Some (`List _) ->
       optional_timeout ?sleep:ctx.sleep ~clock:ctx.clock ~token:ctx.token
         timeout (fun () ->
         match
           execute_map_reduce ~path (without_step_notifications ctx)
             over step `Collect_all
         with
         | Ok value ->
           (match max_tokens with
            | Some budget when estimate_json_tokens value > budget ->
              Result.Error
                (Invalid_input
                   (Printf.sprintf
                      "For_each output exceeded token budget %d" budget))
            | _ -> Ok value)
         | Error _ as e -> e)
     | Some _ ->
       Result.Error
         (Invalid_input
            (Printf.sprintf "For_each variable is not an array: %s" over))
     | None ->
       Result.Error
         (Invalid_input
            (Printf.sprintf "For_each variable not found: %s" over)))

  | Try { body; catch_step; finally_step } ->
    execute_try ~path ctx body catch_step finally_step

  | Compensate { step; compensation } ->
    (match execute_step ~path:(path @ [0]) ctx step with
     | Ok value -> Ok value
     | Error (Types.Timeout | Types.Cancelled _ as fatal) ->
       Result.Error fatal
     | Error original ->
       (match
          execute_step ~path:(path @ [1])
            (without_step_notifications ctx) compensation
        with
        | Ok _ -> Result.Error original
        | Error compensation_error ->
          Result.Error
            (Internal
               (Printf.sprintf
                  "compensation failed after %s: %s"
                  (Types.string_of_error_category original)
                  (Types.string_of_error_category compensation_error)))))

  | Retry { step; policy; timeout; effect_key } ->
    execute_retry ~path ctx step policy timeout effect_key

  | Await_event { event_name; timeout; result_var } ->
    let deadline =
      Option.map (fun seconds -> ctx.clock () +. seconds) timeout
    in
    raise
      (Workflow_waiting {
         wait_kind =
           Wait_for_event { event_name; result_var };
         deadline;
         result_var;
         checkpoint = make_checkpoint ~step_path:path ctx;
       })

  | Await_condition { condition; timeout; result_var } ->
    (match Expression.evaluate_to_bool ctx.variables condition with
     | Result.Error e -> Result.Error e
     | Ok true ->
       Ok (`Assoc [("condition", `Bool true)])
     | Ok false ->
       let deadline =
         Option.map (fun seconds -> ctx.clock () +. seconds) timeout
       in
       raise
         (Workflow_waiting {
            wait_kind =
              Wait_for_condition { condition; result_var };
            deadline;
            result_var;
            checkpoint = make_checkpoint ~step_path:path ctx;
          }))

  | Wait_until { wake_at } ->
    if ctx.clock () >= wake_at then Ok (`Assoc [("wake_at", `Float wake_at)])
    else
      raise
        (Workflow_waiting {
           wait_kind = Wait_for_time { wake_at };
           deadline = Some wake_at;
           result_var = None;
           checkpoint = make_checkpoint ~step_path:path ctx;
         })

and execute_loop ~path ctx ~max_iterations ?condition ?max_tokens step =
  let rec loop iteration acc used_tokens =
    Cancellation.check_cancel ctx.token;
    let iteration_vars =
      ("iteration", `Int iteration)
      :: ("loop_result", match acc with
          | [] -> `Null
          | result :: _ -> result)
      :: ctx.variables
    in
    let iteration_ctx = { ctx with variables = iteration_vars } in
    let should_run =
      match condition with
      | None -> Ok (iteration < max_iterations)
      | Some expression ->
        if iteration >= max_iterations then Ok false
        else Expression.evaluate_to_bool iteration_vars expression
    in
    match should_run with
    | Error error -> Result.Error error
    | Ok false -> Ok (`List (List.rev acc))
    | Ok true ->
      match execute_step ~path:(path @ [iteration]) iteration_ctx step with
      | Error (Types.Timeout | Types.Cancelled _ as fatal) ->
        Result.Error fatal
      | Error err -> Result.Error err
      | Ok value ->
        let used_tokens = used_tokens + estimate_json_tokens value in
        (match max_tokens with
         | Some budget when used_tokens > budget ->
           Result.Error
             (Invalid_input
                (Printf.sprintf
                   "Loop exceeded token budget %d after %d iterations"
                   budget (iteration + 1)))
         | _ -> loop (iteration + 1) (value :: acc) used_tokens)
  in
  loop 0 [] 0

and execute_try ~path ctx body catch_step finally_step =
  let run_finally outcome =
    match finally_step with
    | None -> outcome
    | Some final ->
      (match
         execute_step ~path:(path @ [2])
           (without_step_notifications ctx) final
       with
       | Ok _ -> outcome
       | Error final_error -> Result.Error final_error)
  in
  let outcome =
    match execute_step ~path:(path @ [0]) ctx body with
    | Ok value -> Ok value
    | Error (Types.Timeout | Types.Cancelled _ as fatal) ->
      Result.Error fatal
    | Error body_error ->
      (match catch_step with
       | None -> Result.Error body_error
       | Some catch ->
         let catch_vars =
           ("error", error_category_to_yojson body_error)
           :: ("try_error", `String (Types.string_of_error_category body_error))
           :: ctx.variables
         in
         execute_step ~path:(path @ [1])
           (without_step_notifications { ctx with variables = catch_vars })
           catch)
  in
  run_finally outcome

and execute_retry ~path ctx step policy timeout effect_key =
  let max_attempts = max 1 policy.max_attempts in
  let run_id =
    match ctx.workflow_run_id with
    | Some id -> Workflow_run_id.to_string id
    | None -> "workflow"
  in
  let scoped_effect_key =
    Option.map (fun key -> run_id ^ ":" ^ key) effect_key
  in
  let emit_attempt ~attempt_id ~number ~status ~result ~error
      ~started_at ~finished_at =
    match ctx.on_step_attempt with
    | None -> ()
    | Some callback ->
      callback {
        attempt_id;
        path;
        attempt_no = number;
        status;
        result;
        error;
        started_at;
        finished_at;
        elapsed = Option.map (fun ended -> ended -. started_at) finished_at;
      }
  in
  let check_effect () =
    match ctx.effect_hook, scoped_effect_key with
    | Some hook, Some key -> hook.check key
    | _ -> Ok None
  in
  let commit_effect result =
    match ctx.effect_hook, scoped_effect_key with
    | Some hook, Some key -> hook.commit key result
    | _ -> Ok ()
  in
  match check_effect () with
  | Error _ as e -> e
  | Ok (Some result) -> Ok result
  | Ok None ->
  let rec attempt number =
    Cancellation.check_cancel ctx.token;
    let started_at = ctx.clock () in
    let attempt_id =
      Printf.sprintf "%s:%s:%d:%d" run_id
        (String.concat "." (List.map string_of_int path))
        number number
    in
    emit_attempt ~attempt_id ~number ~status:Step_started
      ~result:None ~error:None ~started_at ~finished_at:None;
    let outcome =
      optional_timeout ?sleep:ctx.sleep ~clock:ctx.clock ~token:ctx.token timeout
        (fun () ->
           execute_step ~path:(path @ [number - 1])
             { ctx with on_step_attempt = None } step)
    in
    let finished_at = ctx.clock () in
    let finish ~status ~result ~error =
      emit_attempt ~attempt_id ~number ~status ~result ~error
        ~started_at ~finished_at:(Some finished_at)
    in
    match outcome with
    | Ok value ->
      (match commit_effect value with
       | Ok () ->
         finish ~status:Step_succeeded ~result:(Some value) ~error:None;
         Ok value
       | Error error ->
         finish ~status:Step_failed ~result:None ~error:(Some error);
         Result.Error error)
    | Error (Types.Timeout as fatal) ->
      finish ~status:Step_timed_out ~result:None ~error:(Some fatal);
      if number >= max_attempts || not (retryable policy fatal) then
        Result.Error fatal
      else begin
        (match ctx.sleep with
         | Some sleep -> sleep (retry_delay policy (number - 1))
         | None -> sleep (retry_delay policy (number - 1)));
        attempt (number + 1)
      end
    | Error (Types.Cancelled _ as fatal) ->
      finish ~status:Step_cancelled ~result:None ~error:(Some fatal);
      Result.Error fatal
    | Error error ->
      finish ~status:Step_failed ~result:None ~error:(Some error);
      if number >= max_attempts || not (retryable policy error) then
        Result.Error error
      else begin
        (match ctx.sleep with
         | Some sleep -> sleep (retry_delay policy (number - 1))
         | None -> sleep (retry_delay policy (number - 1)));
        attempt (number + 1)
      end
  in
  attempt 1

(* -------------------------------------------------------------------------- *)
(* Sequential execution — left-to-right, respects failure_policy              *)
(* -------------------------------------------------------------------------- *)

and execute_sequential ?(path=[]) ?(start_idx=0) ctx steps =
  (* §1.1 resume: start_idx offsets step_path and result_N bindings so resumed
     steps continue indexing from where the suspension occurred. Default 0. *)
  let rec loop acc idx acc_results = function
    | [] -> Ok (`List (List.rev acc))
    | step :: rest ->
      let effective_idx = start_idx + idx in
      let step_path = path @ [effective_idx] in
      let results_so_far = step_results_from_bindings (ctx.variables @ acc_results) in
      let effective_vars =
        ctx.variables @ acc_results
        @ [("results", `List results_so_far)] in
      let step_ctx = { ctx with variables = effective_vars } in
      match execute_step ~path:step_path step_ctx step with
      | Ok result ->
        let flat_with_prefix = bind_step_result ~idx:effective_idx result in
        let acc_results' = acc_results @ flat_with_prefix in
        notify_step ctx ~path:step_path
          ~variables:(ctx.variables @ acc_results') result;
        loop (result :: acc) (idx + 1) acc_results' rest
      | Result.Error err when is_fatal_error err ->
        Result.Error err
      | Result.Error err ->
        match ctx.failure_policy with
        | Fail_fast -> Result.Error err
        | Continue_on_failure ->
          let new_bindings =
            bind_step_result ~idx:effective_idx `Null in
          let acc_results' = acc_results @ new_bindings in
          notify_step ctx ~path:step_path
            ~variables:(ctx.variables @ acc_results') `Null;
          loop acc (idx + 1) acc_results' rest
        | Conditional { on_failure } ->
          match execute_step ~path:step_path step_ctx on_failure with
          | Ok _ -> loop acc (idx + 1) acc_results rest
          | Result.Error e -> Result.Error e
  in
  loop [] 0 [] steps


(* -------------------------------------------------------------------------- *)
(* Parallel execution — Eio fibers with semaphore-limited concurrency         *)
(* -------------------------------------------------------------------------- *)

and execute_parallel ?(path=[]) ctx steps =
  Eio.Switch.run @@ fun parallel_sw ->
  let sem = Eio.Semaphore.make ctx.parallel_limit in
  let suspended_marker ~run_id ~agent_id ~tool_name ~expires_at =
    `Assoc [
      ("status", `String "suspended");
      ("agent_id", `String agent_id);
      ("tool_name", `String tool_name);
      ("run_id", `String run_id);
      ("expires_at", `Float expires_at);
    ]
  in
  let promises = List.mapi (fun idx step ->
    let branch_ctx = match step with
      | Agent_call { agent_id; _ } ->
        let ws_override = List.assoc_opt agent_id ctx.workspace_overrides in
        let ah_override = List.assoc_opt agent_id ctx.approval_handler_overrides in
        (match ws_override, ah_override with
         | None, None -> ctx
         | _, _ ->
           let ctx1 = match ws_override with
             | Some ws ->
               let registry = match ctx.per_call_registry_fn with
                 | Some fn -> fn ws
                 | None -> ctx.registry
               in
               { ctx with workspace = ws; registry }
             | None -> ctx
           in
           (match ah_override with
            | Some ah ->
              let orig_resolver = ctx1.agent_resolver in
              { ctx1 with
                agent_resolver = (fun aid ->
                  match orig_resolver aid with
                  | Some agent when agent.id = agent_id ->
                    Some { agent with approval_handler = Some ah }
                  | other -> other)
              }
            | None -> ctx1))
      | _ -> ctx
    in
    Eio.Fiber.fork_promise ~sw:parallel_sw (fun () ->
      Eio.Semaphore.acquire sem;
      Fun.protect
        ~finally:(fun () -> Eio.Semaphore.release sem)
        (fun () ->
          try execute_step ~path:(path @ [idx]) branch_ctx step
          with Engine.Approval_pending pl ->
            let data : approval_suspend_payload = {
              run_id = pl.run_id;
              agent_id = pl.agent_id;
              tool_name = pl.tool_name;
              tool_input = pl.tool_input;
              conv_snapshot = pl.conv_snapshot;
              pending_payload = pl.pending_payload;
              expires_at = pl.expires_at;
            } in
            (match ctx.on_approval_pending with
             | Some cb ->
               (match cb data with
                | `Block ->
                  let checkpoint =
                    make_checkpoint ~step_path:(path @ [idx]) branch_ctx in
                  raise (Workflow_suspended {
                    prompt =
                      Printf.sprintf
                        "Approval required for tool %s on agent %s (blocking parallel branch at %s)"
                        data.tool_name data.agent_id
                        (String.concat "."
                           (List.map string_of_int (path @ [idx])));
                    allowed_roles = [];
                    checkpoint;
                  })
                | `Continue ->
                  Ok (suspended_marker ~run_id:data.run_id
                        ~agent_id:data.agent_id
                        ~tool_name:data.tool_name
                        ~expires_at:data.expires_at))
             | None ->
               Ok (suspended_marker ~run_id:data.run_id
                     ~agent_id:data.agent_id
                     ~tool_name:data.tool_name
                     ~expires_at:data.expires_at)))
    )
  ) steps in
  let results = List.map (fun p ->
    match Eio.Promise.await p with
    | Ok r -> r
    | Error ex ->
      (match ex with
       | Workflow_suspended _ -> raise ex
       | Simulated_crash _ -> raise ex
       | _ -> Result.Error (Internal (Printexc.to_string ex)))
  ) promises in
  let successes = List.filter_map (function Ok v -> Some v | Result.Error _ -> None) results in
  let has_error = List.exists (function Result.Error _ -> true | Ok _ -> false) results in
  if has_error then
        let errors : error_category list =
      List.filter_map (function Result.Error e -> Some e | Ok _ -> None) results
    in
    (match
       List.find_opt
         is_fatal_error
         errors
     with
     | Some fatal -> Result.Error fatal
     | None ->
       (match ctx.failure_policy with
        | Fail_fast ->
          (match errors with
           | e :: _ -> Result.Error e
           | [] -> Ok (`List successes))
        | Continue_on_failure ->
          Ok (`List successes)
        | Conditional { on_failure } ->
          match execute_step ctx on_failure with
          | Ok _ -> Ok (`List successes)
          | Result.Error e -> Result.Error e))
  else
    Ok (`List successes)

(* -------------------------------------------------------------------------- *)
(* Map-reduce execution — iterate over JSON array, apply reduce strategy      *)
(* -------------------------------------------------------------------------- *)

and execute_map_reduce ?(path=[]) ctx over_var step reduce =
  match List.assoc_opt over_var ctx.variables with
  | None ->
    Result.Error (Invalid_input (Printf.sprintf "Map_reduce variable not found: %s" over_var))
  | Some (`List items) ->
    Eio.Switch.run @@ fun map_sw ->
    let sem = Eio.Semaphore.make ctx.parallel_limit in
    let promises = List.mapi (fun idx item ->
      let new_vars =
        (over_var, item)
        :: List.filter (fun (k, _) -> k <> over_var) ctx.variables
      in
      let inner_ctx = { ctx with variables = new_vars } in
      (idx, Eio.Fiber.fork_promise ~sw:map_sw (fun () ->
        Eio.Semaphore.acquire sem;
        Fun.protect
          ~finally:(fun () -> Eio.Semaphore.release sem)
          (fun () -> execute_step ~path:(path @ [idx]) inner_ctx step)))
    ) items in
    let results =
      List.map (fun (idx, promise) ->
        match Eio.Promise.await promise with
        | Ok outcome -> (idx, outcome)
        | Error (Simulated_crash _ as exn) -> raise exn
        | Error exn ->
          (idx, Result.Error (Internal (Printexc.to_string exn))))
        promises
    in
    (match
       List.find_map
         (function
           | (_, Result.Error fatal) when is_fatal_error fatal -> Some fatal
           | _ -> None)
         results
     with
     | Some fatal -> Result.Error fatal
     | None ->
       apply_reduce reduce results)
  | Some _ ->
    Result.Error (Invalid_input (Printf.sprintf "Map_reduce variable is not an array: %s" over_var))

and apply_reduce reduce results =
  let result_json (index, outcome) =
    match outcome with
    | Ok value ->
      `Assoc [
        ("index", `Int index);
        ("status", `String "ok");
        ("value", value);
      ]
    | Error error ->
      `Assoc [
        ("index", `Int index);
        ("status", `String "error");
        ("error", error_category_to_yojson error);
      ]
  in
  let successes =
    List.filter_map (fun (_, outcome) ->
      match outcome with Ok value -> Some value | Error _ -> None)
      results
  in
  match reduce with
  | `Collect_all -> Ok (`List (List.map result_json results))
  | `First_success ->
    (match successes with
     | first :: _ -> Ok first
     | [] -> Result.Error (Internal "Map_reduce First_success: no successful results"))
  | `Majority ->
    (match results, successes with
     | [], _ -> Ok `Null
     | _ :: _, [] ->
       Result.Error (Internal "Map_reduce Majority: no successful results")
     | _ ->
       let rec count x = function
         | [] -> 0
         | y :: rest when Yojson.Safe.equal x y -> 1 + count x rest
         | _ :: rest -> count x rest
       in
       let rec find_majority best best_count = function
         | [] -> best
         | x :: rest ->
           let c = count x successes in
           if c > best_count then find_majority x c rest
           else find_majority best best_count rest
       in
       match successes with
       | first :: rest -> Ok (find_majority first (count first successes) rest)
       | [] -> Ok `Null)

(* -------------------------------------------------------------------------- *)
(* Top-level workflow execution                                               *)
(* -------------------------------------------------------------------------- *)

and execute_workflow ctx wf =
  let start_time = ctx.clock () in
  match
    with_timeout ?sleep:ctx.sleep ~clock:ctx.clock ~token:ctx.token
      ~timeout:wf.def.timeout
      (fun () -> execute_step ~path:[] ctx wf.def.steps)
  with
  | Ok value ->
    let elapsed = ctx.clock () -. start_time in
    let wf_result = {
      outputs = [ ("result", value) ];
      status = `Success;
      elapsed;
      metadata = [ ("workflow_id", wf.def.id); ("workflow_name", wf.def.name) ];
    } in
    (match wf.on_complete with Some cb -> cb wf_result | None -> ());
    Ok wf_result
  | Result.Error err ->
    let elapsed = ctx.clock () -. start_time in
    (match err with
     | _ when is_fatal_error err ->
       let wf_result = {
         outputs = [];
         status = `Failed;
         elapsed;
         metadata = [ ("workflow_id", wf.def.id); ("workflow_name", wf.def.name) ];
       } in
       (match wf.on_complete with Some cb -> cb wf_result | None -> ());
       Result.Error err
     | _ ->
       match ctx.failure_policy with
       | Continue_on_failure ->
         let wf_result = {
           outputs = [];
           status = `Partial;
           elapsed;
           metadata = [ ("workflow_id", wf.def.id); ("workflow_name", wf.def.name) ];
         } in
         (match wf.on_complete with Some cb -> cb wf_result | None -> ());
         Ok wf_result
       | Fail_fast | Conditional _ ->
      let wf_result = {
        outputs = [];
        status = `Failed;
        elapsed;
        metadata = [ ("workflow_id", wf.def.id); ("workflow_name", wf.def.name) ];
      } in
      (match wf.on_complete with Some cb -> cb wf_result | None -> ());
      Result.Error err)

(* -------------------------------------------------------------------------- *)
(* Resume from checkpoint (§1.1) — re-enter execution at suspended step       *)
(* -------------------------------------------------------------------------- *)

let step_type_name = function
  | Agent_call _ -> "Agent_call"
  | Tool_call _ -> "Tool_call"
  | Parallel _ -> "Parallel"
  | Sequential _ -> "Sequential"
  | Conditional _ -> "Conditional"
  | Map_reduce _ -> "Map_reduce"
  | Human_approval _ -> "Human_approval"
  | Sub_workflow _ -> "Sub_workflow"
  | With_timeout _ -> "With_timeout"
  | Loop _ -> "Loop"
  | For_each _ -> "For_each"
  | Try _ -> "Try"
  | Compensate _ -> "Compensate"
  | Retry _ -> "Retry"
  | Await_event _ -> "Await_event"
  | Await_condition _ -> "Await_condition"
  | Wait_until _ -> "Wait_until"

(* Variable restore is required because checkpoint.variables carries the
   accumulated result bindings from steps that completed before suspension. *)
let rec resume_from_checkpoint (ctx : exec_context) (wf_steps : workflow_step)
                                (checkpoint : workflow_checkpoint) =
  let ctx' = { ctx with variables = checkpoint.variables } in
  resume_step ~path:[] ctx' wf_steps checkpoint.step_path

and resume_step ~path (ctx : exec_context) (step : workflow_step) (step_path : int list) =
  match step_path with
  | [] ->
    (* The recorded step already ran: it either completed before the crash, or
       it is the Human_approval the run suspended on and is now granted. Both
       cases skip it and let the parent continue with the next sibling. *)
    ignore step;
    Ok `Null
  | idx :: rest ->
    (match step with
     | Sequential steps ->
       let rest_to_run =
         let rec skip n lst =
           if n <= 0 then lst
           else match lst with
             | _ :: tl -> skip (n - 1) tl
             | [] -> []
         in
         skip (idx + 1) steps
       in
       (match rest with
         | [] ->
           (match List.nth_opt steps idx with
            | None ->
              Result.Error (Internal
                (Printf.sprintf "resume: index %d out of bounds for Sequential at [%s]"
                   idx (String.concat "." (List.map string_of_int path))))
            | Some _ ->
              (* Completed or approved: continue after it. *)
              execute_sequential ~path ~start_idx:(idx + 1) ctx rest_to_run)
         | _ :: _ ->
          (match List.nth_opt steps idx with
           | None ->
             Result.Error (Internal
               (Printf.sprintf "resume: index %d out of bounds for Sequential at [%s]"
                  idx (String.concat "." (List.map string_of_int path))))
           | Some target ->
             (match resume_step ~path:(path @ [idx]) ctx target rest with
              | Ok _ -> execute_sequential ~path ~start_idx:(idx + 1) ctx rest_to_run
              | Error e -> Error e)))
     | Conditional { condition; then_step; else_step } ->
        (match Expression.evaluate_to_bool ctx.variables condition with
         | Ok true ->
           (match resume_step ~path:(path @ [0]) ctx then_step rest with
            | Ok _ -> Ok `Null
            | Error e -> Error e)
         | Ok false ->
           (match else_step with
            | Some s ->
              (match resume_step ~path:(path @ [1]) ctx s rest with
               | Ok _ -> Ok `Null
               | Error e -> Error e)
            | None -> Ok `Null)
         | Error e -> Error e)
     | Parallel _ | Map_reduce _ | Sub_workflow _ | With_timeout _
     | Loop _ | For_each _ | Try _ | Compensate _ | Retry _ ->
       (* Atomic for recovery: the checkpoint fell inside this node, so its
          partial state is not resumable. Run the whole node again; the caller
          gets at-least-once semantics rather than a wrong-state resume. *)
       (match execute_step ~path ctx step with
        | Ok _ -> Ok `Null
        | Error e -> Error e)
     | Agent_call _ | Tool_call _ | Human_approval _
     | Await_event _ | Await_condition _ | Wait_until _ ->
       Result.Error (Internal
         (Printf.sprintf "resume: step_path points past leaf %s at [%s]"
            (step_type_name step)
            (String.concat "." (List.map string_of_int (path @ step_path))))))

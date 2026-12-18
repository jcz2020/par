(** Lightweight JSON Schema subset validator.

    Supports a useful subset of JSON Schema keywords sufficient for validating
    LLM tool-call arguments:
    - [type] : "string" | "integer" | "number" | "boolean" | "null" | "array" | "object"
    - [required] : list of required property names
    - [properties] : per-property subschemas (1 level of nesting)
    - [enum] : list of allowed values (structural equality)
    - [minimum] / [maximum] : numeric bounds
    - [minLength] / [maxLength] : length bounds for strings and arrays

    Unknown keywords are ignored (forward compatibility). All access is total
    (no exceptions raised for missing or mistyped schema fields).
*)

type validation_error = { path : string list; reason : string }

let string_of_validation_error e =
  let path_str = match e.path with
    | [] -> ""
    | _ -> "/" ^ String.concat "/" e.path
  in
  Printf.sprintf "at %s: %s" path_str e.reason

(* -------------------------------------------------------------------------- *)
(* Result.bind                                                                *)
(* -------------------------------------------------------------------------- *)

let ( >>= ) x f = match x with
  | Ok v -> f v
  | Error e -> Error e

(* -------------------------------------------------------------------------- *)
(* Safe JSON accessors                                                       *)
(* -------------------------------------------------------------------------- *)

let json_to_list = function `List l -> Some l | _ -> None

let json_to_assoc = function `Assoc l -> Some l | _ -> None

let json_to_string = function `String s -> Some s | _ -> None

let json_to_int = function `Int i -> Some i | _ -> None

let json_to_float = function
  | `Float f -> Some f
  | `Int i -> Some (Float.of_int i)
  | _ -> None

(* -------------------------------------------------------------------------- *)
(* Type checking                                                             *)
(* -------------------------------------------------------------------------- *)

let check_type expected actual =
  let actual_kinds = match actual with
    | `String _ -> ["string"]
    | `Int _ -> ["integer"; "number"]
    | `Float _ -> ["number"]
    | `Bool _ -> ["boolean"]
    | `Null -> ["null"]
    | `List _ -> ["array"]
    | `Assoc _ -> ["object"]
    | `Intlit _ -> ["integer"; "number"]
    | `Floatlit _ -> ["number"]
    | `Stringlit _ -> ["string"]
  in
  if List.mem expected actual_kinds then Ok ()
  else Error (Printf.sprintf "expected %s, got %s" expected
                (String.concat "/" actual_kinds))

(* -------------------------------------------------------------------------- *)
(* Numeric and length predicates                                             *)
(* -------------------------------------------------------------------------- *)

let numeric_value = function
  | `Int i -> Float.of_int i
  | `Float f -> f
  | _ -> 0.0

let container_length = function
  | `String s -> String.length s
  | `List l -> List.length l
  | _ -> 0

let check_minimum v min_v =
  if numeric_value v >= min_v then Ok ()
  else Error (Printf.sprintf "value below minimum %g" min_v)

let check_maximum v max_v =
  if numeric_value v <= max_v then Ok ()
  else Error (Printf.sprintf "value above maximum %g" max_v)

let check_min_length v min_l =
  let len = container_length v in
  if len >= min_l then Ok ()
  else Error (Printf.sprintf "length %d below minLength %d" len min_l)

let check_max_length v max_l =
  let len = container_length v in
  if len <= max_l then Ok ()
  else Error (Printf.sprintf "length %d above maxLength %d" len max_l)

(* -------------------------------------------------------------------------- *)
(* Per-value validation against a subschema                                 *)
(* -------------------------------------------------------------------------- *)

let rec validate_value schema value path =
  (match json_to_string (member_opt schema "type") with
   | None -> Ok ()
   | Some t ->
     (match check_type t value with
      | Ok () -> Ok ()
      | Error reason -> Error { path; reason }))
  >>= fun () ->
  (match json_to_list (member_opt schema "enum") with
   | None | Some [] -> Ok ()
   | Some allowed ->
     if List.mem value allowed then Ok ()
     else Error { path; reason = "value not in enum" })
  >>= fun () ->
  (match json_to_float (member_opt schema "minimum") with
   | None -> Ok ()
   | Some m ->
     (match check_minimum value m with
      | Ok () -> Ok ()
      | Error reason -> Error { path; reason }))
  >>= fun () ->
  (match json_to_float (member_opt schema "maximum") with
   | None -> Ok ()
   | Some m ->
     (match check_maximum value m with
      | Ok () -> Ok ()
      | Error reason -> Error { path; reason }))
  >>= fun () ->
  (match json_to_int (member_opt schema "minLength") with
   | None -> Ok ()
   | Some m ->
     (match check_min_length value m with
      | Ok () -> Ok ()
      | Error reason -> Error { path; reason }))
  >>= fun () ->
  (match json_to_int (member_opt schema "maxLength") with
   | None -> Ok ()
   | Some m ->
     (match check_max_length value m with
      | Ok () -> Ok ()
      | Error reason -> Error { path; reason }))

and member_opt json key =
  match json with
  | `Assoc fields -> (match List.assoc_opt key fields with Some v -> v | None -> `Null)
  | _ -> `Null

(* -------------------------------------------------------------------------- *)
(* Top-level entry points                                                   *)
(* -------------------------------------------------------------------------- *)

(** [validate_tool_input schema value] validates [value] against [schema].
    Returns [Ok ()] on success, or [Error validation_error] describing the
    first violation found. The error category wrapper is provided by
    [validate_tool_input_result] below. *)
let validate_tool_input schema value =
  let path = [] in
  validate_value schema value path
  >>= fun () ->
  (match json_to_assoc value with
   | None -> Ok ()
   | Some fields ->
     let required = match json_to_list (member_opt schema "required") with
       | Some l -> List.filter_map json_to_string l
       | None -> []
     in
     let present = List.map fst fields in
     let missing = List.filter (fun r -> not (List.mem r present)) required in
     if missing = [] then Ok ()
     else Error {
       path = ["required"];
       reason = Printf.sprintf "missing required fields: %s"
         (String.concat ", " missing)
     })
  >>= fun () ->
  (match json_to_assoc value with
   | None -> Ok ()
   | Some fields ->
     let properties = match json_to_assoc (member_opt schema "properties") with
       | Some l -> l
       | None -> []
     in
     List.fold_left (fun acc (k, v) ->
       acc >>= fun () ->
       match List.assoc_opt k properties with
       | None -> Ok ()
       | Some subschema -> validate_value subschema v [k]
     ) (Ok ()) fields)

(** [validate_tool_input_result schema value] is the engine-facing entry
    point. It converts the internal [validation_error] into a
    [Types.error_category] of variant [Invalid_input]. *)
let validate_tool_input_result schema value =
  match validate_tool_input schema value with
  | Ok () -> Ok ()
  | Error e -> Result.Error (Types.Invalid_input (string_of_validation_error e))

(* -------------------------------------------------------------------------- *)
(* Runtime config validation                                                  *)
(* -------------------------------------------------------------------------- *)

let check_positive_int field value =
  if value > 0 then Ok ()
  else Error (Printf.sprintf "%s: must be > 0 (got %d)" field value)

let check_non_negative_float field value =
  if value >= 0.0 then Ok ()
  else Error (Printf.sprintf "%s: must be >= 0 (got %g)" field value)

let validate_event_bus cfg =
  check_positive_int "event_bus.buffer_capacity" cfg.Types.buffer_capacity

let validate_shutdown cfg =
  let r1 = check_non_negative_float "shutdown.drain_timeout" cfg.Types.drain_timeout in
  let r2 = check_non_negative_float "shutdown.cancel_grace_period" cfg.Types.cancel_grace_period in
  let r3 = check_positive_int "shutdown.flush_batch_size" cfg.Types.flush_batch_size in
  match r1, r2, r3 with
  | Ok (), Ok (), Ok () -> Ok ()
  | Error e, _, _ -> Error e
  | _, Error e, _ -> Error e
  | _, _, Error e -> Error e

let validate_resource_quota cfg =
  let r1 = check_positive_int "default_quota.max_concurrent_tasks" cfg.Types.max_concurrent_tasks in
  let r2 = check_positive_int "default_quota.max_concurrent_tools_per_agent" cfg.Types.max_concurrent_tools_per_agent in
  let r3 =
    match cfg.Types.max_tokens_per_turn with
    | None -> Ok ()
    | Some n ->
      check_positive_int "default_quota.max_tokens_per_turn" n
  in
  let r4 =
    match cfg.Types.max_total_tokens with
    | None -> Ok ()
    | Some n -> check_positive_int "default_quota.max_total_tokens" n
  in
  match r1, r2, r3, r4 with
  | Ok (), Ok (), Ok (), Ok () -> Ok ()
  | Error e, _, _, _ -> Error e
  | _, Error e, _, _ -> Error e
  | _, _, Error e, _ -> Error e
  | _, _, _, Error e -> Error e

let validate_eval_limits cfg =
  let r1 = check_positive_int "eval_limits.max_depth" cfg.Types.max_depth in
  let r2 = check_positive_int "eval_limits.max_node_visits" cfg.Types.max_node_visits in
  match r1, r2 with
  | Ok (), Ok () -> Ok ()
  | Error e, _ -> Error e
  | _, Error e -> Error e

let validate_llm_provider (name, cfg) =
  match cfg with
  | Types.Openai { api_key; _ } ->
    if String.length api_key = 0 then
      Result.Error (Printf.sprintf "llm_providers[%s] (openai): api_key must not be empty" name)
    else Ok ()
  | Types.Anthropic { api_key; _ } ->
    if String.length api_key = 0 then
      Result.Error (Printf.sprintf "llm_providers[%s] (anthropic): api_key must not be empty" name)
    else Ok ()
  | _ -> Ok ()

let validate_embedding_provider = function
  | None -> Ok ()
  | Some (cfg : Types.embedding_provider_config) ->
    if String.trim cfg.base_url = "" then
      Error "embedding_provider.base_url must not be empty"
    else if String.trim cfg.model = "" then
      Error "embedding_provider.model must not be empty"
    else
      (match cfg.dimension with
       | Some n when n > 0 -> Ok ()
       | Some n ->
         Error (Printf.sprintf
                  "embedding_provider.dimension: must be > 0 (got %d)" n)
       | None -> Ok ())

let validate_runtime_config (config : Types.runtime_config) =
  let r1 = validate_event_bus config.Types.event_bus in
  let r2 = validate_shutdown config.Types.shutdown in
  let r3 = validate_resource_quota config.Types.default_quota in
  let r4 = validate_eval_limits config.Types.eval_limits in
  let r5 = match config.Types.persistence with
    | `Sqlite "" -> Error "persistence: sqlite path must not be empty"
    | `Sqlite _ -> Ok ()
  in
  let r6 = match config.Types.llm_providers with
    | [] -> Ok ()
    | providers ->
      let rec check = function
        | [] -> Ok ()
        | p :: rest ->
          (match validate_llm_provider p with
           | Ok () -> check rest
           | Error e -> Error e)
      in check providers
  in
  let r7 = match config.Types.max_tool_schema_tokens with
    | None -> Ok ()
    | Some n when n > 0 -> Ok ()
    | Some n -> Error (Printf.sprintf "max_tool_schema_tokens: must be > 0 (got %d)" n)
  in
  let r8 = validate_embedding_provider config.Types.embedding_provider in
  match r1, r2, r3, r4, r5, r6, r7, r8 with
  | Ok (), Ok (), Ok (), Ok (), Ok (), Ok (), Ok (), Ok () -> Ok ()
  | Error e, _, _, _, _, _, _, _ -> Error e
  | _, Error e, _, _, _, _, _, _ -> Error e
  | _, _, Error e, _, _, _, _, _ -> Error e
  | _, _, _, Error e, _, _, _, _ -> Error e
  | _, _, _, _, Error e, _, _, _ -> Error e
  | _, _, _, _, _, Error e, _, _ -> Error e
  | _, _, _, _, _, _, Error e, _ -> Error e
  | _, _, _, _, _, _, _, Error e -> Error e

(* -------------------------------------------------------------------------- *)
(* Model config validation                                                  *)
(* -------------------------------------------------------------------------- *)

let temperature_min = 0.0
let temperature_max = 2.0

let validate_temperature t =
  if not (Float.is_finite t) then
    Error "model.temperature: must be a finite number"
  else if t < temperature_min then
    Error (Printf.sprintf "model.temperature: must be >= %g (got %g)"
             temperature_min t)
  else if t > temperature_max then
    Error (Printf.sprintf "model.temperature: must be <= %g (got %g)"
             temperature_max t)
  else Ok ()

let validate_temperature_result t =
  match validate_temperature t with
  | Ok () -> Ok ()
  | Error e -> Result.Error (Types.Invalid_input e)

let validate_runtime_config_result config =
  match validate_runtime_config config with
  | Ok () -> Ok ()
  | Error e -> Result.Error (Types.Invalid_input e)

let validate_workflow_bindings field bindings =
  let seen = Hashtbl.create (List.length bindings) in
  let rec loop = function
    | [] -> Ok ()
    | (name, _) :: rest ->
      if String.trim name = "" then
        Error (Printf.sprintf "%s: name must not be empty" field)
      else if Hashtbl.mem seen name then
        Error (Printf.sprintf "%s: duplicate name %S" field name)
      else begin
        Hashtbl.add seen name ();
        loop rest
      end
  in
  loop bindings

let validate_workflow_def (def : Types.workflow_def) =
  if String.trim def.id = "" then
    Error "workflow.id: must not be empty"
  else if def.version <= 0 then
    Error (Printf.sprintf "workflow.version: must be > 0 (got %d)" def.version)
  else if def.parallel_limit <= 0 then
    Error
      (Printf.sprintf "workflow.parallel_limit: must be > 0 (got %d)"
         def.parallel_limit)
  else if not (Float.is_finite def.timeout) || def.timeout <= 0.0 then
    Error
      (Printf.sprintf "workflow.timeout: must be finite and > 0 (got %g)"
         def.timeout)
  else
    match validate_workflow_bindings "workflow.variables" def.variables with
    | Error _ as e -> e
    | Ok () ->
      let rec validate_step path depth step =
        if depth > 256 then
          Error (Printf.sprintf "%s: nesting exceeds 256 levels" path)
        else
          match step with
          | Types.Agent_call { agent_id; _ } ->
            if String.trim agent_id = "" then
              Error (Printf.sprintf "%s.agent_id: must not be empty" path)
            else Ok ()
          | Types.Tool_call { tool_name; _ } ->
            if String.trim tool_name = "" then
              Error (Printf.sprintf "%s.tool_name: must not be empty" path)
            else Ok ()
          | Types.Parallel steps | Types.Sequential steps ->
            validate_steps path depth steps 0
          | Types.Conditional { then_step; else_step; _ } ->
            (match validate_step (path ^ ".then") (depth + 1) then_step with
             | Error _ as e -> e
             | Ok () ->
               match else_step with
               | None -> Ok ()
               | Some step ->
                 validate_step (path ^ ".else") (depth + 1) step)
          | Types.Map_reduce { over; step; _ } ->
            if String.trim over = "" then
              Error (Printf.sprintf "%s.over: must not be empty" path)
            else validate_step (path ^ ".step") (depth + 1) step
          | Types.Human_approval { timeout; allowed_roles; _ } ->
            if not (Float.is_finite timeout) || timeout <= 0.0 then
              Error
                (Printf.sprintf
                   "%s.timeout: must be finite and > 0 (got %g)"
                   path timeout)
            else if List.exists (fun role -> String.trim role = "") allowed_roles then
              Error
                (Printf.sprintf
                   "%s.allowed_roles: entries must not be empty" path)
            else Ok ()
          | Types.Sub_workflow { workflow_id; variables } ->
            if String.trim workflow_id = "" then
              Error
                (Printf.sprintf "%s.workflow_id: must not be empty" path)
            else
              validate_workflow_bindings (path ^ ".variables") variables
          | Types.With_timeout { timeout; step } ->
            if not (Float.is_finite timeout) || timeout <= 0.0 then
              Error
                (Printf.sprintf
                   "%s.timeout: must be finite and > 0 (got %g)"
                   path timeout)
            else validate_step (path ^ ".step") (depth + 1) step
          | Types.Loop {
              max_iterations; condition = _; step; timeout; max_tokens } ->
            if max_iterations <= 0 then
              Error
                (Printf.sprintf
                   "%s.max_iterations: must be > 0 (got %d)"
                   path max_iterations)
            else
              (match timeout with
               | Some value when not (Float.is_finite value) || value <= 0.0 ->
                 Error
                   (Printf.sprintf
                      "%s.timeout: must be finite and > 0 (got %g)"
                      path value)
               | _ ->
                 (match max_tokens with
                  | Some tokens when tokens <= 0 ->
                    Error
                      (Printf.sprintf
                         "%s.max_tokens: must be > 0 (got %d)"
                         path tokens)
                  | _ -> validate_step (path ^ ".step") (depth + 1) step))
          | Types.For_each {
              over; step; max_iterations; timeout; max_tokens } ->
            if String.trim over = "" then
              Error (Printf.sprintf "%s.over: must not be empty" path)
            else if max_iterations <= 0 then
              Error
                (Printf.sprintf
                   "%s.max_iterations: must be > 0 (got %d)"
                   path max_iterations)
            else if (match max_tokens with Some tokens -> tokens <= 0 | None -> false)
            then
              Error
                (Printf.sprintf
                   "%s.max_tokens: must be > 0" path)
            else
              (match timeout with
               | Some value when not (Float.is_finite value) || value <= 0.0 ->
                 Error
                   (Printf.sprintf
                      "%s.timeout: must be finite and > 0 (got %g)"
                      path value)
               | _ -> validate_step (path ^ ".step") (depth + 1) step)
          | Types.Try { body; catch_step; finally_step } ->
            (match validate_step (path ^ ".body") (depth + 1) body with
             | Error _ as e -> e
             | Ok () ->
               (match catch_step with
                | None -> Ok ()
                | Some step ->
                  validate_step (path ^ ".catch") (depth + 1) step)
               |> (function
                    | Error _ as e -> e
                    | Ok () ->
                      match finally_step with
                      | None -> Ok ()
                      | Some step ->
                        validate_step (path ^ ".finally") (depth + 1) step))
          | Types.Compensate { step; compensation } ->
            (match validate_step (path ^ ".step") (depth + 1) step with
             | Error _ as e -> e
             | Ok () ->
               validate_step (path ^ ".compensation") (depth + 1) compensation)
          | Types.Retry { step; policy; timeout; effect_key = _ } ->
            if policy.max_attempts <= 0 then
              Error
                (Printf.sprintf
                   "%s.policy.max_attempts: must be > 0 (got %d)"
                   path policy.max_attempts)
            else if not (Float.is_finite policy.initial_delay)
                    || policy.initial_delay < 0.0 then
              Error
                (Printf.sprintf
                   "%s.policy.initial_delay: must be finite and >= 0 (got %g)"
                   path policy.initial_delay)
            else
              let valid_backoff =
                match policy.backoff with
                | Types.Fixed delay ->
                  Float.is_finite delay && delay >= 0.0
                | Types.Exponential { base; max_delay } ->
                  Float.is_finite base && base >= 0.0
                  && Float.is_finite max_delay && max_delay >= 0.0
                | Types.Linear { increment; max_delay } ->
                  Float.is_finite increment && increment >= 0.0
                  && Float.is_finite max_delay && max_delay >= 0.0
              in
              if not valid_backoff then
                Error
                  (Printf.sprintf
                     "%s.policy.backoff: values must be finite and >= 0"
                     path)
              else
                (match timeout with
                 | Some value when not (Float.is_finite value) || value <= 0.0 ->
                   Error
                     (Printf.sprintf
                        "%s.timeout: must be finite and > 0 (got %g)"
                        path value)
                 | _ -> validate_step (path ^ ".step") (depth + 1) step)
          | Types.Await_event { event_name; timeout; result_var = _ } ->
            if String.trim event_name = "" then
              Error (Printf.sprintf "%s.event_name: must not be empty" path)
            else
              (match timeout with
               | Some value when not (Float.is_finite value) || value <= 0.0 ->
                 Error
                   (Printf.sprintf
                      "%s.timeout: must be finite and > 0 (got %g)"
                      path value)
               | _ -> Ok ())
          | Types.Await_condition { condition = _; timeout; result_var = _ } ->
            (match timeout with
             | Some value when not (Float.is_finite value) || value <= 0.0 ->
               Error
                 (Printf.sprintf
                    "%s.timeout: must be finite and > 0 (got %g)"
                    path value)
             | _ -> Ok ())
          | Types.Wait_until { wake_at } ->
            if not (Float.is_finite wake_at) then
              Error
                (Printf.sprintf
                   "%s.wake_at: must be finite (got %g)" path wake_at)
            else Ok ()
      and validate_steps path depth steps index =
        match steps with
        | [] -> Ok ()
        | step :: rest ->
          match
            validate_step
              (Printf.sprintf "%s[%d]" path index)
              (depth + 1) step
          with
          | Error _ as e -> e
          | Ok () -> validate_steps path depth rest (index + 1)
      in
      (match validate_step "workflow.steps" 0 def.steps with
       | Error _ as e -> e
       | Ok () ->
         match def.failure_policy with
         | Types.Conditional { on_failure } ->
           validate_step "workflow.failure_policy.on_failure" 0 on_failure
         | Types.Fail_fast | Types.Continue_on_failure -> Ok ())


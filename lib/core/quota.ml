open Types

type counter = {
  scope : quota_scope;
  mutable max_tokens_per_turn : int option;
  mutable max_total_tokens : int option;
  mutable consumed : int;
  mutable reserved : int;
  mutable rejected_before : int;
  mutable rejected_after : int;
  mutable last_rejection : quota_rejection option;
}

type t = {
  runtime : counter;
  agents : (string, counter) Hashtbl.t;
  mutex : Mutex.t;
}

type agent_binding = {
  agent_id : string;
  resource_quota : resource_quota option;
}

type reservation = {
  runtime_counter : counter;
  runtime_reserved : int;
  agent_counter : counter option;
  agent_reserved : int;
  per_turn : (int * counter) option;
  estimated_input : int;
}

let agent_binding_key : agent_binding Eio.Fiber.key =
  Eio.Fiber.create_key ()

let new_counter scope (quota : resource_quota) = {
  scope;
  max_tokens_per_turn = quota.max_tokens_per_turn;
  max_total_tokens = quota.max_total_tokens;
  consumed = 0;
  reserved = 0;
  rejected_before = 0;
  rejected_after = 0;
  last_rejection = None;
}

let create quota = {
  runtime = new_counter Scope_runtime quota;
  agents = Hashtbl.create 16;
  mutex = Mutex.create ();
}

let with_agent ~agent_id resource_quota f =
  Eio.Fiber.with_binding agent_binding_key
    { agent_id; resource_quota }
    f

let with_lock t f =
  Mutex.lock t.mutex;
  Fun.protect ~finally:(fun () -> Mutex.unlock t.mutex) f

let agent_counter_locked t binding =
  match binding.resource_quota with
  | None -> None
  | Some quota ->
    let counter =
      match Hashtbl.find_opt t.agents binding.agent_id with
      | Some counter -> counter
      | None ->
        let counter =
          new_counter (Scope_agent { agent_id = binding.agent_id }) quota
        in
        Hashtbl.replace t.agents binding.agent_id counter;
        counter
    in
    counter.max_tokens_per_turn <- quota.max_tokens_per_turn;
    counter.max_total_tokens <- quota.max_total_tokens;
    Some counter

let active_counters_locked t =
  let agent_counter =
    match Eio.Fiber.get agent_binding_key with
    | Some binding -> agent_counter_locked t binding
    | None -> None
  in
  t.runtime, agent_counter

let snapshot counter = {
  scope = counter.scope;
  max_tokens_per_turn = counter.max_tokens_per_turn;
  max_total_tokens = counter.max_total_tokens;
  consumed_tokens = counter.consumed;
  reserved_tokens = counter.reserved;
  remaining_tokens =
    Option.map
      (fun limit -> max 0 (limit - counter.consumed - counter.reserved))
      counter.max_total_tokens;
  rejected_before_request = counter.rejected_before;
  rejected_after_request = counter.rejected_after;
  last_rejection = counter.last_rejection;
}

let state t ?agent_id () =
  with_lock t (fun () ->
    match agent_id with
    | None -> snapshot t.runtime
    | Some agent_id ->
      (match Hashtbl.find_opt t.agents agent_id with
       | Some counter -> snapshot counter
       | None -> {
           scope = Scope_agent { agent_id };
           max_tokens_per_turn = None;
           max_total_tokens = None;
           consumed_tokens = 0;
           reserved_tokens = 0;
           remaining_tokens = None;
           rejected_before_request = 0;
           rejected_after_request = 0;
           last_rejection = None;
         }))

let tool_estimate tools =
  List.fold_left
    (fun chars (tool : tool_descriptor) ->
       let output_chars =
         match tool.output_schema with
         | None -> 0
         | Some schema -> String.length (Yojson.Safe.to_string schema)
       in
       chars
       + String.length tool.name
       + String.length tool.description
       + String.length (Yojson.Safe.to_string tool.input_schema)
       + output_chars)
    0 tools

let estimate_input_tokens conv tools =
  let conversation_tokens = Context_manager.estimate_tokens conv in
  let tool_tokens = (tool_estimate tools + 3) / 4 in
  max 1 (conversation_tokens + tool_tokens)

let available_total counter =
  Option.map
    (fun limit -> max 0 (limit - counter.consumed - counter.reserved))
    counter.max_total_tokens

let choose_per_turn runtime agent =
  match runtime.max_tokens_per_turn, agent with
  | None, None -> None
  | Some limit, None -> Some (limit, runtime)
  | None, Some counter ->
    Option.map (fun limit -> limit, counter) counter.max_tokens_per_turn
  | Some runtime_limit, Some counter ->
    (match counter.max_tokens_per_turn with
     | None -> Some (runtime_limit, runtime)
     | Some agent_limit ->
       if runtime_limit <= agent_limit then
         Some (runtime_limit, runtime)
       else Some (agent_limit, counter))

let choose_total_bottleneck counters =
  List.fold_left
    (fun best counter ->
       match available_total counter with
       | None -> best
       | Some available ->
         (match best with
          | None -> Some (counter, available)
          | Some (_, best_available) when available < best_available ->
            Some (counter, available)
          | Some _ -> best))
    None counters

let record_rejection counter (rejection : quota_rejection) =
  (match rejection.phase with
   | Before_request -> counter.rejected_before <- counter.rejected_before + 1
   | After_request -> counter.rejected_after <- counter.rejected_after + 1);
  counter.last_rejection <- Some rejection

let reserved_for counter amount =
  if Option.is_some counter.max_total_tokens then amount else 0

let reserve t (model : model_config) tools conv =
  with_lock t (fun () ->
    let runtime, agent = active_counters_locked t in
    let counters =
      runtime :: (match agent with Some counter -> [counter] | None -> [])
    in
    let per_turn_choice = choose_per_turn runtime agent in
    let requested_output = model.max_tokens in
    let per_turn_cap =
      match per_turn_choice, requested_output with
      | None, requested -> requested
      | Some (limit, _), None -> Some limit
      | Some (limit, _), Some requested -> Some (min limit requested)
    in
    let estimated_input = estimate_input_tokens conv tools in
    let total_bottleneck = choose_total_bottleneck counters in
    let reject_before bottleneck attempted =
      let limit = Option.value bottleneck.max_total_tokens ~default:0 in
      let rejection = {
        scope = bottleneck.scope;
        limit_kind = Max_total_tokens;
        limit;
        consumed = bottleneck.consumed;
        attempted;
        phase = Before_request;
      } in
      record_rejection bottleneck rejection;
      Result.Error (Types.Quota_exceeded rejection)
    in
    match total_bottleneck with
    | Some (bottleneck, available) ->
      let requested_attempt =
        estimated_input
        + Option.value requested_output
            ~default:(Option.value per_turn_cap ~default:1)
      in
      if available <= estimated_input then
        reject_before bottleneck requested_attempt
      else
        let room = available - estimated_input in
        let output_cap =
          match per_turn_cap with
          | None -> room
          | Some limit -> min limit room
        in
        if output_cap <= 0 then
          reject_before bottleneck requested_attempt
        else
          let adjusted_model =
            if model.max_tokens = Some output_cap then model
            else { model with max_tokens = Some output_cap }
          in
          let reserve_amount = estimated_input + output_cap in
          let runtime_reserved = reserved_for runtime reserve_amount in
          runtime.reserved <- runtime.reserved + runtime_reserved;
          let agent_reserved =
            match agent with
            | None -> 0
            | Some counter ->
              let amount = reserved_for counter reserve_amount in
              counter.reserved <- counter.reserved + amount;
              amount
          in
          Ok (adjusted_model, {
            runtime_counter = runtime;
            runtime_reserved;
            agent_counter = agent;
            agent_reserved;
            per_turn =
              Option.map (fun (limit, counter) -> limit, counter)
                per_turn_choice;
            estimated_input;
          })
    | None ->
      let adjusted_model =
        match per_turn_cap with
        | None -> model
        | Some cap when model.max_tokens = Some cap -> model
        | Some cap -> { model with max_tokens = Some cap }
      in
      Ok (adjusted_model, {
        runtime_counter = runtime;
        runtime_reserved = 0;
        agent_counter = agent;
        agent_reserved = 0;
        per_turn =
          Option.map (fun (limit, counter) -> limit, counter)
            per_turn_choice;
        estimated_input;
      })
  )

let release t reservation =
  with_lock t (fun () ->
    reservation.runtime_counter.reserved <-
      max 0 (reservation.runtime_counter.reserved
             - reservation.runtime_reserved);
    (match reservation.agent_counter with
     | None -> ()
     | Some counter ->
       counter.reserved <- max 0 (counter.reserved - reservation.agent_reserved))
  )

let settle t reservation ~usage ~fallback_completion =
  let prompt_tokens =
    if usage.prompt_tokens > 0 then usage.prompt_tokens
    else reservation.estimated_input
  in
  let completion_tokens =
    if usage.completion_tokens > 0 then usage.completion_tokens
    else if usage.total_tokens > 0 then
      max 0 (usage.total_tokens - prompt_tokens)
    else max 0 fallback_completion
  in
  let total_tokens =
    if usage.total_tokens > 0 then
      max usage.total_tokens (prompt_tokens + completion_tokens)
    else prompt_tokens + completion_tokens
  in
  with_lock t (fun () ->
    reservation.runtime_counter.reserved <-
      max 0 (reservation.runtime_counter.reserved
             - reservation.runtime_reserved);
    (match reservation.agent_counter with
     | None -> ()
     | Some counter ->
       counter.reserved <- max 0 (counter.reserved - reservation.agent_reserved));
    let counters =
      reservation.runtime_counter
      :: (match reservation.agent_counter with
          | None -> []
          | Some counter -> [counter])
    in
    List.iter (fun counter ->
      counter.consumed <- counter.consumed + total_tokens
    ) counters;
    let per_turn_violation =
      match reservation.per_turn with
      | Some (limit, counter) when completion_tokens > limit ->
        Some (counter, Max_tokens_per_turn, limit, completion_tokens)
      | Some _ | None -> None
    in
    let total_violation =
      List.find_map (fun counter ->
        match counter.max_total_tokens with
        | Some limit when counter.consumed > limit ->
          Some (counter, Max_total_tokens, limit, total_tokens)
        | Some _ | None -> None
      ) counters
    in
    match per_turn_violation, total_violation with
    | Some (counter, kind, limit, attempted), _
    | None, Some (counter, kind, limit, attempted) ->
      let rejection = {
        scope = counter.scope;
        limit_kind = kind;
        limit;
        consumed = counter.consumed;
        attempted;
        phase = After_request;
      } in
      record_rejection counter rejection;
      Result.Error (Types.Quota_exceeded rejection)
    | None, None -> Ok ()
  )

let estimate_response_tokens (resp : llm_response) =
  let text_chars =
    Option.fold ~none:0 ~some:String.length resp.text
  in
  let reasoning_chars =
    List.fold_left
      (fun chars -> function
         | Reasoning_block { text; _ } -> chars + String.length text
         | Text_block { text; _ } -> chars + String.length text
         | Tool_use_block { id; name; arguments; _ } ->
           chars + String.length id + String.length name
           + String.length (Yojson.Safe.to_string arguments)
         | Tool_result_block { tool_use_id; content; _ } ->
           chars + String.length tool_use_id
           + String.length content
         | Redacted_reasoning_block { data; _ } ->
           chars + String.length data
         | Image_block _ -> chars)
      0 resp.reasoning
  in
  let tool_chars =
    match resp.tool_calls with
    | None -> 0
    | Some calls ->
      List.fold_left
        (fun chars (call : tool_call) ->
           chars + String.length call.id + String.length call.name
           + String.length (Yojson.Safe.to_string call.arguments))
        0 calls
  in
  (text_chars + reasoning_chars + tool_chars + 3) / 4

let wrap_llm_service t (base : llm_service) : llm_service =
  let complete model tools conv =
    match reserve t model tools conv with
    | Error _ as e -> e
    | Ok (adjusted, reservation) ->
      (try
         match base.complete_fn adjusted tools conv with
         | Error e ->
           release t reservation;
           Error e
         | Ok response ->
           (match
              settle t reservation
                ~usage:response.usage
                ~fallback_completion:(estimate_response_tokens response)
            with
            | Ok () -> Ok response
            | Error _ as e -> e)
       with exn ->
         release t reservation;
         raise exn)
  in
  let stream model tools conv stream_cfg user_cb =
    match reserve t model tools conv with
    | Error _ as e -> e
    | Ok (adjusted, reservation) ->
      let streamed_chars = ref 0 in
      let last_reported_usage = ref None in
      let add_chars n = streamed_chars := !streamed_chars + n in
      let wrapped_cb chunk =
        (match chunk with
         | Text_delta { text } | Reasoning_delta { text } ->
           add_chars (String.length text)
         | Tool_call_start { tool_call_id; name } ->
           add_chars (String.length tool_call_id + String.length name)
         | Tool_call_delta { args_json; _ } ->
           add_chars (String.length args_json)
         | Reasoning_signature { signature } ->
           add_chars (String.length signature)
         | Usage_update usage ->
           last_reported_usage := Some usage
         | Done _ -> ());
        user_cb chunk
      in
      let reported usage =
        usage.prompt_tokens > 0
        || usage.completion_tokens > 0
        || usage.total_tokens > 0
      in
      (try
         match base.stream_fn adjusted tools conv stream_cfg wrapped_cb with
         | Error e ->
           release t reservation;
           Error e
         | Ok complete ->
           let usage =
             if reported complete.final_usage then complete.final_usage
             else
               Option.value !last_reported_usage
                 ~default:complete.final_usage
           in
           (match
              settle t reservation
                ~usage
                ~fallback_completion:((!streamed_chars + 3) / 4)
            with
            | Ok () -> Ok complete
            | Error _ as e -> e)
       with exn ->
         release t reservation;
         raise exn)
  in
  let complete_structured =
    match base.complete_structured_fn with
    | None -> None
    | Some fn ->
      Some (fun model tools conv schema ->
        match reserve t model tools conv with
        | Error _ as e -> e
        | Ok (adjusted, reservation) ->
          (try
             match fn adjusted tools conv schema with
             | Error e ->
               release t reservation;
               Error e
             | Ok response ->
               (match
                  settle t reservation
                    ~usage:response.usage
                    ~fallback_completion:(estimate_response_tokens response)
                with
                | Ok () -> Ok response
                | Error _ as e -> e)
           with exn ->
             release t reservation;
             raise exn))
  in
  {
    complete_fn = complete;
    stream_fn = stream;
    close_fn = base.close_fn;
    complete_structured_fn = complete_structured;
    list_models_fn = base.list_models_fn;
    supports_native_tools_fn = base.supports_native_tools_fn;
    context_window_fn = base.context_window_fn;
    cache_control_fn = base.cache_control_fn;
  }

open Par
open Types
module Quota = Par__Quota

let dummy_model ?max_tokens () : model_config = {
  provider = `Openai;
  model_name = "quota-mock";
  api_base = None;
  temperature = 0.0;
  max_tokens;
  top_p = None;
  stop_sequences = None;
  thinking_budget_tokens = None;
  context_window = Some 128_000;
}

let usage ?(prompt = 1) ?(completion = 1) total : usage_stats = {
  prompt_tokens = prompt;
  completion_tokens = completion;
  total_tokens = total;
  cached_tokens = 0;
  cache_creation_input_tokens = 0;
  cache_read_input_tokens = 0;
}

let response ?(text = "ok") ?(finish_reason = Stop) ?(tool_calls = None)
    (usage : usage_stats) : llm_response =
  {
    text = Some text;
    reasoning = [];
    tool_calls;
    finish_reason;
    usage;
    model = "quota-mock";
  }

let make_quota ?max_tokens_per_turn ?max_total_tokens () : resource_quota = {
  max_concurrent_tasks = 4;
  max_concurrent_tools_per_agent = 2;
  max_tokens_per_turn;
  max_total_tokens;
}

let runtime_config (default_quota : resource_quota) : runtime_config = {
  persistence = `Sqlite ":memory:";
  event_bus = Runtime.default_event_bus_config;
  default_quota;
  shutdown = Runtime.default_shutdown_config;
  llm_providers = [];
  embedding_provider = None;
  eval_limits = { max_depth = 10; max_node_visits = 1000 };
  parallel_tool_execution = false;
  bash_confirm = Runtime.default_bash_confirm;
  event_retention_seconds = 86_400.0;
  max_tool_schema_tokens = None;
  max_tool_result_chars = 100_000;
  tool_result_preview_chars = 500;
  mcp_sampling = Disabled;
}

let llm_service ?(on_call = fun (_ : model_config) -> ())
    ?(complete_structured = false) (respond : model_config -> llm_response) =
  {
    complete_fn = (fun model _tools _conv ->
      on_call model;
      Ok (respond model));
    stream_fn = (fun model _tools _conv _stream_config cb ->
      on_call model;
      let response = respond model in
      cb (Text_delta { text = Option.value response.text ~default:"" });
      Ok {
        final_usage = response.usage;
        finish_reason = response.finish_reason;
        chunks_received = 1;
      });
    close_fn = ignore;
    complete_structured_fn =
      if complete_structured then
        Some (fun model _tools _conv _schema ->
          on_call model;
          Ok (respond model))
      else None;
    list_models_fn = None;
    supports_native_tools_fn = None;
    context_window_fn = None;
    cache_control_fn = None;
  }

let make_agent ?resource_quota ?(tools = []) id : agent_config =
  match
    Runtime.make_agent
      ~id
      ~system_prompt:(stable_prompt "quota test")
      ~model:(dummy_model ())
      ~tools
      ~resource_quota
      ()
  with
  | Ok agent -> agent
  | Error e -> Alcotest.failf "make_agent: %s" (string_of_error_category e)

let register_agent rt agent =
  match Runtime.register_agent rt agent with
  | Ok () -> ()
  | Error e -> Alcotest.failf "register_agent: %s" (string_of_error_category e)

let empty_conv = { messages = []; metadata = [] }

let test_per_turn_limit_clamps_and_rejects_provider_overrun () =
  Eio_main.run @@ fun _env ->
  let quota = Quota.create (make_quota ~max_tokens_per_turn:4 ()) in
  let completion = ref 3 in
  let total = ref 6 in
  let seen_max_tokens = ref None in
  let base =
    llm_service ~complete_structured:true
      ~on_call:(fun model -> seen_max_tokens := model.max_tokens)
      (fun _ ->
         response
           (usage ~prompt:1 ~completion:!completion !total))
  in
  let wrapped = Quota.wrap_llm_service quota base in
  let model = dummy_model ~max_tokens:100 () in
  (match wrapped.complete_fn model [] empty_conv with
   | Error e -> Alcotest.failf "first call: %s" (string_of_error_category e)
   | Ok _ -> ());
  Alcotest.(check (option int)) "provider request clamped to per-turn limit"
    (Some 4) !seen_max_tokens;
  (match wrapped.complete_structured_fn with
   | Some fn ->
     (match fn model [] empty_conv (`Assoc []) with
      | Ok _ -> ()
      | Error e ->
        Alcotest.failf "structured call: %s" (string_of_error_category e))
   | None -> Alcotest.fail "structured wrapper missing");
  completion := 10;
  total := 12;
  let rejection =
    match wrapped.complete_fn model [] empty_conv with
    | Error e ->
      (match e with
       | Quota_exceeded r -> r
       | _ -> Alcotest.failf "wrong error: %s" (string_of_error_category e))
    | Ok _ -> Alcotest.fail "provider overrun should reject after request"
  in
  Alcotest.(check bool) "phase after request" true
    (rejection.phase = After_request);
  Alcotest.(check bool) "per-turn limit kind" true
    (rejection.limit_kind = Max_tokens_per_turn);
  Alcotest.(check int) "completion reported as attempted" 10 rejection.attempted;
  let state = Quota.state quota () in
  Alcotest.(check int) "consumed includes actual provider usage" 24
    state.consumed_tokens;
  Alcotest.(check int) "after-request rejection counted" 1
    state.rejected_after_request

let test_total_limit_rejects_before_and_after () =
  Eio_main.run @@ fun _env ->
  let quota = Quota.create (make_quota ~max_total_tokens:5 ()) in
  let reported_total = ref 5 in
  let calls = ref 0 in
  let wrapped =
    Quota.wrap_llm_service quota
      (llm_service
         ~on_call:(fun _ -> incr calls)
         (fun _ ->
            response (usage ~prompt:2 ~completion:(!reported_total - 2)
                        !reported_total)))
  in
  let model = dummy_model ~max_tokens:4 () in
  (match wrapped.complete_fn model [] empty_conv with
   | Ok _ -> ()
   | Error e -> Alcotest.failf "first call: %s" (string_of_error_category e));
  let before =
    match wrapped.complete_fn model [] empty_conv with
    | Error e ->
      (match e with
       | Quota_exceeded r -> r
       | _ -> Alcotest.failf "wrong error: %s" (string_of_error_category e))
    | Ok _ -> Alcotest.fail "exhausted budget should reject before request"
  in
  Alcotest.(check bool) "phase before request" true
    (before.phase = Before_request);
  Alcotest.(check int) "rejected call never reached provider" 1 !calls;
  let state = Quota.state quota () in
  Alcotest.(check int) "consumed" 5 state.consumed_tokens;
  Alcotest.(check (option int)) "remaining" (Some 0) state.remaining_tokens;
  Alcotest.(check int) "before rejection counted" 1
    state.rejected_before_request;
  let overrun_quota = Quota.create (make_quota ~max_total_tokens:5 ()) in
  let overrun_calls = ref 0 in
  let overrun =
    Quota.wrap_llm_service overrun_quota
      (llm_service
         ~on_call:(fun _ -> incr overrun_calls)
         (fun _ -> response (usage ~prompt:3 ~completion:5 8)))
  in
  let rejection =
    match overrun.complete_fn model [] empty_conv with
    | Error e ->
      (match e with
       | Quota_exceeded r -> r
       | _ -> Alcotest.failf "wrong error: %s" (string_of_error_category e))
    | Ok _ -> Alcotest.fail "provider overrun should return Quota_exceeded"
  in
  Alcotest.(check int) "provider was called once" 1 !overrun_calls;
  Alcotest.(check bool) "overrun rejected after request" true
    (rejection.phase = After_request);
  let state = Quota.state overrun_quota () in
  Alcotest.(check int) "actual consumed retained" 8 state.consumed_tokens;
  Alcotest.(check (option int)) "remaining clamped to zero" (Some 0)
    state.remaining_tokens;
  Alcotest.(check int) "after rejection counted" 1
    state.rejected_after_request

let test_parallel_calls_reserve_budget_atomically () =
  Eio_main.run @@ fun _env ->
  Eio.Switch.run @@ fun sw ->
  let quota = Quota.create (make_quota ~max_total_tokens:10 ()) in
  let provider_calls = ref 0 in
  let base =
    llm_service
      ~on_call:(fun _ ->
         incr provider_calls;
         Eio.Fiber.yield ())
      (fun _ -> response (usage ~prompt:1 ~completion:9 10))
  in
  let wrapped = Quota.wrap_llm_service quota base in
  let model = dummy_model ~max_tokens:9 () in
  let promise_a =
    Eio.Fiber.fork_promise ~sw (fun () ->
      wrapped.complete_fn model [] empty_conv)
  in
  let promise_b =
    Eio.Fiber.fork_promise ~sw (fun () ->
      wrapped.complete_fn model [] empty_conv)
  in
  let result_a = Eio.Promise.await_exn promise_a in
  let result_b = Eio.Promise.await_exn promise_b in
  let ok_count, rejected_count =
    List.fold_left
      (fun (ok, rejected) -> function
         | Ok _ -> ok + 1, rejected
         | Error (Quota_exceeded r) when r.phase = Before_request ->
           ok, rejected + 1
         | Error _ -> ok, rejected + 100)
      (0, 0) [result_a; result_b]
  in
  Alcotest.(check int) "one parallel call succeeds" 1 ok_count;
  Alcotest.(check int) "second fails before provider" 1 rejected_count;
  Alcotest.(check int) "provider called only for reservation winner" 1
    !provider_calls;
  let state = Quota.state quota () in
  Alcotest.(check int) "reservation settled to zero" 0 state.reserved_tokens;
  Alcotest.(check int) "remaining is zero" 0 (Option.value state.remaining_tokens ~default:0)

let test_stream_settles_final_usage () =
  Eio_main.run @@ fun _env ->
  let quota = Quota.create (make_quota ~max_total_tokens:5 ()) in
  let calls = ref 0 in
  let chunks = ref 0 in
  let base =
    llm_service ~on_call:(fun _ -> incr calls)
      (fun _ -> response (usage ~prompt:2 ~completion:6 8))
  in
  let wrapped = Quota.wrap_llm_service quota base in
  let stream_config : stream_config = {
    chunk_timeout = 5.0;
    total_timeout = Some 10.0;
    buffer_size = 4096;
  } in
  let rejection =
    match
      wrapped.stream_fn (dummy_model ()) [] empty_conv stream_config
        (fun _ -> incr chunks)
    with
    | Error e ->
      (match e with
       | Quota_exceeded r -> r
       | _ -> Alcotest.failf "wrong error: %s" (string_of_error_category e))
    | Ok _ -> Alcotest.fail "stream should reject after final usage"
  in
  Alcotest.(check bool) "rejected after provider stream" true
    (rejection.phase = After_request);
  Alcotest.(check int) "provider streamed once" 1 !calls;
  Alcotest.(check int) "delta reached callback before final settlement" 1
    !chunks;
  let state = Quota.state quota () in
  Alcotest.(check int) "stream final usage consumed" 8 state.consumed_tokens;
  Alcotest.(check (option int)) "stream remaining clamped" (Some 0)
    state.remaining_tokens

let test_stream_uses_reported_usage_when_final_usage_is_empty () =
  Eio_main.run @@ fun _env ->
  let quota = Quota.create (make_quota ~max_total_tokens:5 ()) in
  let base = {
    (llm_service (fun _ -> response (usage ~prompt:1 ~completion:1 2))) with
    stream_fn =
      (fun _model _tools _conv _stream_config cb ->
         cb (Text_delta { text = "ok" });
         cb (Usage_update (usage ~prompt:2 ~completion:5 7));
         Ok {
           final_usage = usage ~prompt:0 ~completion:0 0;
           finish_reason = Stop;
           chunks_received = 2;
         });
  } in
  let wrapped = Quota.wrap_llm_service quota base in
  let stream_config : stream_config = {
    chunk_timeout = 5.0;
    total_timeout = Some 10.0;
    buffer_size = 4096;
  } in
  (match
     wrapped.stream_fn (dummy_model ()) [] empty_conv stream_config (fun _ -> ())
   with
   | Error (Quota_exceeded rejection) ->
     Alcotest.(check bool) "reported usage enforces total" true
       (rejection.phase = After_request)
   | Error e ->
     Alcotest.failf "wrong error: %s" (string_of_error_category e)
   | Ok _ -> Alcotest.fail "reported usage should reject after request");
  let state = Quota.state quota () in
  Alcotest.(check int) "reported usage consumed" 7 state.consumed_tokens

let test_provider_error_releases_reservation () =
  Eio_main.run @@ fun _env ->
  let quota = Quota.create (make_quota ~max_total_tokens:3 ()) in
  let calls = ref 0 in
  let base = {
    (llm_service (fun _ ->
       incr calls;
       response (usage ~prompt:1 ~completion:1 2))) with
    complete_fn =
      (fun _model _tools _conv ->
         incr calls;
         if !calls = 1 then Error (External_failure "temporary")
         else Ok (response (usage ~prompt:1 ~completion:1 2)));
  } in
  let wrapped = Quota.wrap_llm_service quota base in
  let model = dummy_model ~max_tokens:2 () in
  (match wrapped.complete_fn model [] empty_conv with
   | Error (External_failure _) -> ()
   | Error e ->
     Alcotest.failf "first call wrong error: %s" (string_of_error_category e)
   | Ok _ -> Alcotest.fail "first provider call should fail");
  let after_error = Quota.state quota () in
  Alcotest.(check int) "failed provider call leaves no reservation" 0
    after_error.reserved_tokens;
  Alcotest.(check int) "failed provider call consumes no quota" 0
    after_error.consumed_tokens;
  (match wrapped.complete_fn model [] empty_conv with
   | Ok _ -> ()
   | Error e ->
     Alcotest.failf "second call was blocked: %s"
       (string_of_error_category e));
  let state = Quota.state quota () in
  Alcotest.(check int) "second call settled actual usage" 2
    state.consumed_tokens;
  Alcotest.(check int) "second call left no reservation" 0
    state.reserved_tokens

let test_runtime_and_agent_budgets_are_both_enforced () =
  Eio_main.run @@ fun _env ->
  Eio.Switch.run @@ fun sw ->
  let provider_calls = ref 0 in
  let base =
    llm_service
      ~on_call:(fun _ -> incr provider_calls)
      (fun _ -> response (usage ~prompt:1 ~completion:1 2))
  in
  let config = runtime_config (make_quota ~max_total_tokens:10 ()) in
  match Runtime.create ~config ~llm:base sw with
  | Error e -> Alcotest.failf "create: %s" (string_of_error_category e)
  | Ok rt ->
    let agent_quota = make_quota ~max_total_tokens:5 () in
    register_agent rt (make_agent ~resource_quota:agent_quota "limited");
    register_agent rt (make_agent "unlimited");
    (match Runtime.invoke rt ~agent_id:"limited" ~message:"one" () with
     | Ok _ -> ()
     | Error (e, _) ->
       Alcotest.failf "limited first call: %s" (string_of_error_category e));
    let rejection =
      match Runtime.invoke rt ~agent_id:"limited" ~message:"two" () with
      | Error (Quota_exceeded rejection, _) -> rejection
      | Error (e, _) ->
        Alcotest.failf "limited second call: %s"
          (string_of_error_category e)
      | Ok _ -> Alcotest.fail "agent budget was not enforced"
    in
    Alcotest.(check bool) "agent rejection has agent scope" true
      (rejection.scope = Scope_agent { agent_id = "limited" });
    Alcotest.(check int) "agent limit stops provider call" 1 !provider_calls;
    (match Runtime.invoke rt ~agent_id:"unlimited" ~message:"other" () with
     | Ok _ -> ()
     | Error (e, _) ->
       Alcotest.failf "runtime budget incorrectly consumed agent state: %s"
         (string_of_error_category e));
    let runtime_state = Runtime.quota_state rt () in
    let limited_state = Runtime.quota_state rt ~agent_id:"limited" () in
    Alcotest.(check int) "runtime shared budget consumed both calls" 4
      runtime_state.consumed_tokens;
    Alcotest.(check (option int)) "runtime remaining" (Some 6)
      runtime_state.remaining_tokens;
    Alcotest.(check int) "agent-independent budget remains separately counted" 2
      limited_state.consumed_tokens;
    Alcotest.(check (option int)) "agent remaining" (Some 3)
      limited_state.remaining_tokens;
    ignore (Runtime.close rt)

let test_runtime_shared_budget_across_model_paths () =
  Eio_main.run @@ fun _env ->
  Eio.Switch.run @@ fun sw ->
  let provider_calls = ref 0 in
  let base =
    llm_service
      ~on_call:(fun _ -> incr provider_calls)
      (fun _ -> response (usage ~prompt:1 ~completion:2 3))
  in
  let config = runtime_config (make_quota ~max_total_tokens:5 ()) in
  match Runtime.create ~config ~llm:base sw with
  | Error e -> Alcotest.failf "create: %s" (string_of_error_category e)
  | Ok rt ->
    register_agent rt (make_agent "foreground");
    (match
       Runtime.invoke rt ~agent_id:"foreground" ~message:"first" ()
     with
     | Ok _ -> ()
     | Error (e, _) ->
       Alcotest.failf "foreground: %s" (string_of_error_category e));
    let state = Runtime.quota_state rt () in
    Alcotest.(check int) "foreground consumed" 3 state.consumed_tokens;
    Alcotest.(check (option int)) "remaining" (Some 2) state.remaining_tokens;
    let rejection =
      match
        Runtime.invoke_generate rt ~agent_id:"foreground" ~message:"second" ()
      with
      | Error (e, _) ->
        (match e with
         | Quota_exceeded r -> r
         | _ -> Alcotest.failf "wrong generate error: %s"
                  (string_of_error_category e))
      | Ok _ -> Alcotest.fail "background generation bypassed quota"
    in
    Alcotest.(check bool) "generate rejected before request" true
      (rejection.phase = Before_request);
    (match
       Runtime.invoke_structured rt ~agent_id:"foreground" ~message:"third"
         ~response_schema:(`Assoc [("type", `String "object")]) ()
     with
     | Error (Quota_exceeded _, _) -> ()
     | Error (e, _) ->
       Alcotest.failf "wrong structured error: %s" (string_of_error_category e)
     | Ok _ -> Alcotest.fail "structured call bypassed quota");
    Alcotest.(check int) "no hidden provider call after budget exhaustion" 1
      !provider_calls;
    ignore (Runtime.close rt)

let test_registered_and_exposed_services_are_wrapped () =
  Eio_main.run @@ fun _env ->
  Eio.Switch.run @@ fun sw ->
  let default_calls = ref 0 in
  let alternate_calls = ref 0 in
  let default =
    llm_service
      ~on_call:(fun _ -> incr default_calls)
      (fun _ -> response (usage ~prompt:1 ~completion:1 2))
  in
  let alternate =
    llm_service
      ~on_call:(fun _ -> incr alternate_calls)
      (fun _ -> response (usage ~prompt:1 ~completion:1 2))
  in
  let config = runtime_config (make_quota ~max_total_tokens:10 ()) in
  match Runtime.create ~config ~llm:default sw with
  | Error e -> Alcotest.failf "create: %s" (string_of_error_category e)
  | Ok rt ->
    (match Runtime.register_llm_provider rt "alternate" alternate with
     | Ok () -> ()
     | Error e ->
       Alcotest.failf "register provider: %s" (string_of_error_category e));
    (match Runtime.set_default_provider rt "alternate" with
     | Ok () -> ()
     | Error e ->
       Alcotest.failf "set provider: %s" (string_of_error_category e));
    register_agent rt (make_agent "quota-agent");
    (match Runtime.invoke rt ~agent_id:"quota-agent" ~message:"registered" () with
     | Ok _ -> ()
     | Error (e, _) ->
       Alcotest.failf "registered provider invoke: %s"
         (string_of_error_category e));
    let after_invoke = Runtime.quota_state rt () in
    Alcotest.(check int) "registered provider consumed quota" 2
      after_invoke.consumed_tokens;
    let exposed = Runtime.get_llm_service rt ~id:"alternate" () in
    (match exposed.complete_fn (dummy_model ~max_tokens:1 ()) [] empty_conv with
     | Ok _ -> ()
     | Error e ->
       Alcotest.failf "exposed service call: %s"
         (string_of_error_category e));
    let after_direct = Runtime.quota_state rt () in
    Alcotest.(check int) "exposed service consumed quota" 4
      after_direct.consumed_tokens;
    Alcotest.(check int) "default provider was not called" 0 !default_calls;
    Alcotest.(check int) "alternate provider called twice" 2 !alternate_calls;
    ignore (Runtime.close rt)

let test_agent_scope_and_delegate_enforcement () =
  Eio_main.run @@ fun _env ->
  Eio.Switch.run @@ fun sw ->
  let script = ref 0 in
  let base =
    llm_service (fun _model ->
      let idx = !script in
      incr script;
      match idx with
      | 0 ->
        response ~finish_reason:Tool_calls
          ~tool_calls:(Some [{
            id = "delegate-call";
            name = "delegate_child";
            arguments = `Assoc [("message", `String "work")];
          }])
          (usage ~prompt:1 ~completion:1 2)
      | 1 ->
        response ~text:"child result"
          (usage ~prompt:1 ~completion:2 3)
      | _ ->
        response ~text:"parent result"
          (usage ~prompt:1 ~completion:1 2))
  in
  let config = runtime_config (make_quota ()) in
  match Runtime.create ~config ~llm:base sw with
  | Error e -> Alcotest.failf "create: %s" (string_of_error_category e)
  | Ok rt ->
    let child_quota = make_quota ~max_tokens_per_turn:1 () in
    register_agent rt (make_agent ~resource_quota:child_quota "child");
    (match
       Runtime.register_agent_as_tool rt ~agent_id:"child"
         ~tool_name:"delegate_child" ()
     with
     | Ok () -> ()
     | Error e -> Alcotest.failf "register delegate: %s"
                    (string_of_error_category e));
    let delegate_descriptor : tool_descriptor = {
      name = "delegate_child";
      description = "Invoke child";
      input_schema = `Assoc [("type", `String "object")];
      output_schema = None;
      permission = Allow;
      timeout = None;
      concurrency_limit = None;
      on_update = None;
      cache_control = None;
    } in
    register_agent rt
      (make_agent ~tools:[delegate_descriptor] "parent");
    let result =
      match Runtime.invoke rt ~agent_id:"parent" ~message:"go"
              ~update_current:false () with
      | Ok result -> result
      | Error (e, _) ->
        Alcotest.failf "parent invoke: %s" (string_of_error_category e)
    in
    let conversation_text =
      List.map Message.text_of_message result.conversation.messages
      |> String.concat "\n"
    in
    Alcotest.(check bool) "delegate quota error surfaced to parent tool result"
      true
      (try
         ignore
           (Str.search_forward
              (Str.regexp_string "Quota_exceeded") conversation_text 0);
         true
       with Not_found -> false);
    let child_state = Runtime.quota_state rt ~agent_id:"child" () in
    Alcotest.(check int) "child provider usage accounted" 3
      child_state.consumed_tokens;
    Alcotest.(check int) "child after-request rejection recorded" 1
      child_state.rejected_after_request;
    Alcotest.(check int) "three model calls total" 3 !script;
    ignore (Runtime.close rt)

let test_handoff_switches_agent_quota_scope () =
  Eio_main.run @@ fun _env ->
  Eio.Switch.run @@ fun sw ->
  let quota = Quota.create (make_quota ()) in
  let script = ref 0 in
  let wrapped =
    Quota.wrap_llm_service quota
      (llm_service (fun _model ->
         let idx = !script in
         incr script;
         match idx with
         | 0 ->
           response ~finish_reason:Tool_calls
             ~tool_calls:(Some [{
               id = "handoff-call";
               name = "handoff";
               arguments = `Assoc [];
             }])
             (usage ~prompt:1 ~completion:1 2)
         | _ ->
           response ~text:"target result"
             (usage ~prompt:2 ~completion:3 5)))
  in
  let handoff_descriptor : tool_descriptor = {
    name = "handoff";
    description = "Hand off to target";
    input_schema = `Assoc [("type", `String "object")];
    output_schema = None;
    permission = Allow;
    timeout = None;
    concurrency_limit = None;
    on_update = None;
    cache_control = None;
  } in
  let registry = Tool_registry.create () in
  ignore
    (Tool_registry.register registry handoff_descriptor
       (fun _tool_call_id _arguments ->
         Handoff {
           target_agent_id = "handoff-target";
           carry_context = true;
           task = None;
         }));
  let source = make_agent ~tools:[handoff_descriptor] "handoff-source" in
  let target =
    make_agent
      ~resource_quota:(make_quota ~max_tokens_per_turn:1 ())
      "handoff-target"
  in
  let resolver = function
    | "handoff-target" -> Some target
    | _ -> None
  in
  let token = Cancellation.create_token sw in
  let rejection =
    match
      Engine.run_agent ~agent_resolver:resolver ~enable_handoff:true
        token source "go" wrapped registry
    with
    | Error (Quota_exceeded rejection, _) -> rejection
    | Error (e, _) ->
      Alcotest.failf "handoff wrong error: %s" (string_of_error_category e)
    | Ok _ -> Alcotest.fail "handoff target quota was bypassed"
  in
  Alcotest.(check bool) "handoff rejection uses target agent scope" true
    (rejection.scope = Scope_agent { agent_id = "handoff-target" });
  Alcotest.(check bool) "handoff rejection is after request" true
    (rejection.phase = After_request);
  let target_state = Quota.state quota ~agent_id:"handoff-target" () in
  Alcotest.(check int) "source and target usage counted separately" 5
    target_state.consumed_tokens;
  Alcotest.(check int) "handoff target rejection recorded" 1
    target_state.rejected_after_request;
  let source_state = Quota.state quota ~agent_id:"handoff-source" () in
  Alcotest.(check int) "source agent quota untouched" 0
    source_state.consumed_tokens;
  Alcotest.(check int) "both provider calls completed" 2 !script

let test_workflow_and_compression_paths_use_quota () =
  Eio_main.run @@ fun _env ->
  Eio.Switch.run @@ fun sw ->
  let calls = ref 0 in
  let base =
    llm_service
      ~on_call:(fun _ -> incr calls)
      (fun _ -> response (usage ~prompt:1 ~completion:2 3))
  in
  let config = runtime_config (make_quota ~max_total_tokens:5 ()) in
  match Runtime.create ~config ~llm:base sw with
  | Error e -> Alcotest.failf "create: %s" (string_of_error_category e)
  | Ok rt ->
    register_agent rt (make_agent "wf-agent");
    let step = Agent_call {
      agent_id = "wf-agent";
      prompt_template = "step";
      response_schema = None;
    } in
    let wf : workflow = {
      def = {
        id = "quota-workflow";
        name = "quota workflow";
        version = 1;
        steps = Sequential [step; step];
        variables = [];
        failure_policy = Fail_fast;
        parallel_limit = 1;
        timeout = 30.0;
      };
      on_complete = None;
    } in
    (match Runtime.invoke_workflow_sync rt wf with
     | Error (Quota_exceeded _) -> ()
     | Error e ->
       Alcotest.failf "workflow wrong error: %s" (string_of_error_category e)
     | Ok _ -> Alcotest.fail "workflow second step bypassed quota");
    Alcotest.(check int) "workflow stopped before second provider call" 1
      !calls;
    ignore (Runtime.close rt);
    let quota = Quota.create (make_quota ~max_total_tokens:1 ()) in
    let compression_calls = ref 0 in
    let wrapped =
      Quota.wrap_llm_service quota
        (llm_service
           ~on_call:(fun _ -> incr compression_calls)
           (fun _ -> response ~text:"summary" (usage ~prompt:1 ~completion:1 2)))
    in
    let conv : conversation = {
      messages = List.init 8 (fun i -> {
        role = if i mod 2 = 0 then User else Assistant;
        content_blocks = Message.content_of_string (String.make 64 'x');
        tool_calls = None;
        tool_call_id = None;
        name = None;
      });
      metadata = [];
    } in
    let result =
      Context_manager.apply_strategy
        (Summarize { max_tokens = 1; summary_model = Some (dummy_model ()) })
        conv (Some wrapped) ~on_event:None
    in
    (match result with
     | Error (Quota_exceeded _) -> ()
     | Error e ->
       Alcotest.failf "compression wrong error: %s"
         (string_of_error_category e)
     | Ok _ -> Alcotest.fail "context compression swallowed quota error");
    Alcotest.(check int) "compression was blocked before provider call" 0
      !compression_calls

let () =
  Alcotest.run "quota" [
    ("wrapper", [
       Alcotest.test_case "per-turn clamp and provider overrun" `Quick
         test_per_turn_limit_clamps_and_rejects_provider_overrun;
       Alcotest.test_case "total budget rejects before and after provider" `Quick
         test_total_limit_rejects_before_and_after;
       Alcotest.test_case "parallel reservations are atomic" `Quick
         test_parallel_calls_reserve_budget_atomically;
       Alcotest.test_case "streaming settles final usage and rejects overrun" `Quick
         test_stream_settles_final_usage;
       Alcotest.test_case "streaming uses reported usage when final usage is empty" `Quick
         test_stream_uses_reported_usage_when_final_usage_is_empty;
       Alcotest.test_case "provider error releases reservation" `Quick
         test_provider_error_releases_reservation;
     ]);
    ("runtime_paths", [
       Alcotest.test_case "runtime and agent total budgets are both enforced" `Quick
         test_runtime_and_agent_budgets_are_both_enforced;
       Alcotest.test_case "foreground, generate, and structured share budget" `Quick
         test_runtime_shared_budget_across_model_paths;
       Alcotest.test_case "registered and exposed services are wrapped" `Quick
         test_registered_and_exposed_services_are_wrapped;
       Alcotest.test_case "delegate agents have independent enforced budgets" `Quick
         test_agent_scope_and_delegate_enforcement;
       Alcotest.test_case "handoff switches to target agent quota" `Quick
         test_handoff_switches_agent_quota_scope;
       Alcotest.test_case "workflow and compression paths enforce budget" `Quick
         test_workflow_and_compression_paths_use_quota;
     ]);
  ]

open Par
open Types

type counter_state = {
  count : int;
  status : string;
}

let counter_state_to_yojson state =
  `Assoc [
    ("count", `Int state.count);
    ("status", `String state.status);
  ]

let counter_state_of_yojson = function
  | `Assoc fields ->
    (match
       List.assoc_opt "count" fields,
       List.assoc_opt "status" fields
     with
     | Some (`Int count), Some (`String status) ->
       Ok { count; status }
     | _ -> Result.Error "invalid counter state")
  | _ -> Result.Error "counter state must be an object"

let dummy_usage : usage_stats = {
  prompt_tokens = 0;
  completion_tokens = 0;
  total_tokens = 0;
  cached_tokens = 0;
  cache_creation_input_tokens = 0;
  cache_read_input_tokens = 0;
}

let llm : llm_service = {
  complete_fn = (fun _ _ _ -> Ok {
    text = Some "ok";
    reasoning = [];
    tool_calls = None;
    finish_reason = Stop;
    usage = dummy_usage;
    model = "mock";
  });
  stream_fn = (fun _ _ _ _ _ -> Ok {
    final_usage = dummy_usage;
    finish_reason = Stop;
    chunks_received = 0;
  });
  close_fn = ignore;
  complete_structured_fn = None;
  list_models_fn = None;
  supports_native_tools_fn = None;
  context_window_fn = None;
  cache_control_fn = None;
}

let check_ok context = function
  | Ok value -> value
  | Error error ->
    Alcotest.failf "%s: %s" context (string_of_error_category error)

let persistence_service () =
  let sql = check_ok "sqlite create" (Sqlite_persistence.create ":memory:") in
  let service = {
    empty_persistence_service with
    save_workflow_def_fn = (fun id json ->
      Sqlite_persistence.save_workflow_def sql id json);
    load_all_workflow_defs_fn = (fun () ->
      Sqlite_persistence.load_all_workflow_defs sql);
    create_workflow_store_fn = (fun store ->
      Sqlite_persistence.create_workflow_store sql store);
    commit_workflow_store_fn = (fun ~expected_fencing_token store ->
      Sqlite_persistence.commit_workflow_store sql
        ~expected_fencing_token store);
    load_workflow_store_fn = (fun id ->
      Sqlite_persistence.load_workflow_store sql id);
    list_workflow_stores_fn = (fun () ->
      Sqlite_persistence.list_workflow_stores sql);
    append_workflow_command_fn = (fun command ->
      Sqlite_persistence.append_workflow_command sql command);
    append_workflow_inbox_event_fn = (fun event ->
      Sqlite_persistence.append_workflow_inbox_event sql event);
    claim_workflow_lease_fn = (fun ~instance_id ~owner ~pid ~ttl ->
      Sqlite_persistence.claim_workflow_lease sql
        ~instance_id ~owner ~pid ~ttl);
    release_workflow_lease_fn = (fun ~instance_id ~owner ->
      Sqlite_persistence.release_workflow_lease sql
        ~instance_id ~owner);
  } in
  service, sql

let descriptor name = {
  name;
  description = name;
  input_schema = `Assoc [];
  output_schema = None;
  permission = Allow;
  timeout = None;
  concurrency_limit = None;
  on_update = None;
  cache_control = None;
}

let tool_binding ~name handler =
  let descriptor = descriptor name in
  let handler input token = handler input token in
  { descriptor; handler }

let make_registry bindings =
  let registry = Tool_registry.create () in
  List.iter
    (fun (binding : tool_binding) ->
       ignore
         (Tool_registry.register registry binding.descriptor binding.handler))
    bindings;
  registry

let context ~token ~registry =
  {
    Workflow_engine.variables = [];
    token;
    agent_resolver = (fun _ -> None);
    tool_resolver =
      (fun name ->
         if Tool_registry.resolve registry name = None then None
         else Some (descriptor name));
    llm;
    registry;
    parallel_limit = 4;
    failure_policy = Fail_fast;
    tool_call_hooks = [];
    workflow_resolver = (fun _ -> None);
    on_step_complete = None;
    workflow_run_id = None;
    workflow_id_resolver = (fun () -> None);
    workspace =
      (match Workspace.of_cwd () with
       | Ok workspace -> workspace
       | Error _ -> failwith "workspace");
    workspace_overrides = [];
    approval_handler_overrides = [];
    per_call_registry_fn = None;
    on_approval_pending = None;
    on_step_attempt = None;
    effect_hook = None;
    net = None;
    sleep = None;
  }

let with_switch f =
  Eio_main.run @@ fun _env ->
  Eio.Switch.run @@ fun sw ->
  let token = Cancellation.create_token sw in
  f sw token

let state_codec ?(schema = 1) ?migrate () =
  Workflow_runtime.make_state_codec
    ~state_schema_version:schema
    ~encode:counter_state_to_yojson
    ~decode:(fun json ->
      match counter_state_of_yojson json with
      | Ok state -> Ok state
      | Error message -> Result.Error (Invalid_input message))
    ~validate:(fun state ->
      if state.count < 0 then Result.Error (Invalid_input "negative count")
      else Ok ())
    ?migrate ()

let increment_transition ~tool_name =
  {
    Workflow_runtime.name = "increment";
    on = Command_or_event;
    event_name = "increment";
    guard = None;
    action = {
      set_state = [];
      step = Some (Tool_call { tool_name; input = `Null });
      result_var = None;
    };
  }

let run_runtime runtime ~instance_id context =
  let store, progressed =
    check_ok "run_once"
      (Workflow_runtime.run_once runtime ~instance_id
         ~owner:"test-worker" ~pid:(Unix.getpid ()) ~lease_ttl:30.0
         ~exec_context:context)
  in
  ignore progressed;
  store

let test_instance_commands_and_idempotency () =
  with_switch @@ fun _sw token ->
  let persistence, _sql = persistence_service () in
  let runtime = check_ok "runtime" (Workflow_runtime.create persistence) in
  let counter = ref 0 in
  let tool =
    tool_binding ~name:"inc" (fun _ _ ->
      incr counter;
      Success (counter_state_to_yojson
        { count = !counter; status = "running" }))
  in
  let registry = make_registry [tool] in
  let codec = state_codec () in
  ignore
    (check_ok "register"
       (Workflow_runtime.register_definition runtime
          ~id:"counter" ~version:1 ~name:"Counter" codec
          ~transitions:[increment_transition ~tool_name:"inc"] ()));
  let instance =
    check_ok "create"
      (Workflow_runtime.create_instance_typed runtime codec
         ~definition_id:"counter" ~definition_version:1
         ~business_key:"order-1"
         ~initial_state:{ count = 0; status = "new" } ())
  in
  let first =
    check_ok "command 1"
      (Workflow_runtime.send_command runtime
         ~instance_id:instance.instance_id ~name:"increment"
         ~payload:`Null ~idempotency_key:"command-1" ())
  in
  let duplicate =
    check_ok "duplicate command"
      (Workflow_runtime.send_command runtime
         ~instance_id:instance.instance_id ~name:"increment"
         ~payload:`Null ~idempotency_key:"command-1" ())
  in
  Alcotest.(check bool) "duplicate receipt" true duplicate.duplicate;
  Alcotest.(check string) "same command id"
    first.command.command_id duplicate.command.command_id;
  ignore
    (check_ok "command 2"
       (Workflow_runtime.send_command runtime
          ~instance_id:instance.instance_id ~name:"increment"
          ~payload:`Null ~idempotency_key:"command-2" ()));
  let store =
    run_runtime runtime ~instance_id:instance.instance_id
      (context ~token ~registry)
  in
  Alcotest.(check int) "state version" 3 store.instance.state_version;
  let state =
    check_ok "decode" (Workflow_runtime.decode_state codec store)
  in
  Alcotest.(check int) "count" 2 state.count;
  Alcotest.(check int) "commands" 2 (List.length store.commands);
  Alcotest.(check bool) "all commands applied" true
    (List.for_all
       (fun (command : workflow_command) ->
          command.status = Command_applied)
       store.commands);
  Alcotest.(check int) "attempts" 1 (List.length store.attempts);
  let matches =
    check_ok "query"
      (Workflow_runtime.query_instances runtime ~business_key:"order-1"
         ~phase:Instance_active ())
  in
  Alcotest.(check int) "query result" 1 (List.length matches)

let test_await_event_restart_and_timers () =
  with_switch @@ fun _sw token ->
  let persistence, _sql = persistence_service () in
  let now = ref 100.0 in
  let runtime =
    check_ok "runtime"
      (Workflow_runtime.create ~clock:(fun () -> !now) persistence)
  in
  let tool =
    tool_binding ~name:"finish" (fun _ _ ->
      Success (counter_state_to_yojson
        { count = 9; status = "done" }))
  in
  let registry = make_registry [tool] in
  let codec = state_codec () in
  let initial_step =
    Sequential [
      Await_event {
        event_name = "paid";
        timeout = Some 30.0;
        result_var = Some "payment";
      };
      Tool_call { tool_name = "finish"; input = `Null };
    ]
  in
  ignore
    (check_ok "register"
       (Workflow_runtime.register_definition runtime
          ~id:"payment" ~version:1 ~name:"Payment" codec
          ~transitions:[] ~initial_step ()));
  let instance =
    check_ok "create"
      (Workflow_runtime.create_instance_typed runtime codec
         ~definition_id:"payment" ~definition_version:1
         ~initial_state:{ count = 0; status = "waiting" } ())
  in
  let waiting =
    run_runtime runtime ~instance_id:instance.instance_id
      (context ~token ~registry)
  in
  Alcotest.(check bool) "waiting phase" true
    (waiting.instance.phase = Instance_waiting);
  Alcotest.(check bool) "timer persisted" false (waiting.timers = []);
  let restarted =
    check_ok "restart"
      (Workflow_runtime.create ~clock:(fun () -> !now) persistence)
  in
  ignore
    (check_ok "re-register"
       (Workflow_runtime.register_definition restarted
          ~id:"payment" ~version:1 ~name:"Payment" codec
          ~transitions:[] ~initial_step ()));
  ignore
    (check_ok "event"
       (Workflow_runtime.send_event restarted
          ~instance_id:instance.instance_id ~name:"paid"
          ~payload:(`Assoc [("amount", `Int 42)])
          ~idempotency_key:"payment-event" ()));
  let completed =
    run_runtime restarted ~instance_id:instance.instance_id
      (context ~token ~registry)
  in
  Alcotest.(check bool) "completed phase" true
    (completed.instance.phase = Instance_completed);
  let decoded =
    check_ok "decode" (Workflow_runtime.decode_state codec completed)
  in
  Alcotest.(check int) "finish result" 9 decoded.count;
  Alcotest.(check string) "finish status" "done" decoded.status;
  Alcotest.(check bool) "event consumed" true
    (List.exists
       (fun (event : workflow_inbox_event) ->
          event.status = Inbox_consumed)
       completed.inbox);
  Alcotest.(check int) "two attempts" 2
    (List.length completed.attempts)

let test_wait_until_and_approval () =
  with_switch @@ fun _sw token ->
  let persistence, _sql = persistence_service () in
  let now = ref 200.0 in
  let runtime =
    check_ok "runtime"
      (Workflow_runtime.create ~clock:(fun () -> !now) persistence)
  in
  let codec = state_codec () in
  ignore
    (check_ok "register timer"
       (Workflow_runtime.register_definition runtime
          ~id:"timer" ~version:1 ~name:"Timer" codec
          ~transitions:[] ~initial_step:(Wait_until { wake_at = 205.0 }) ()));
  let timer_instance =
    check_ok "create timer"
      (Workflow_runtime.create_instance_typed runtime codec
         ~definition_id:"timer" ~definition_version:1
         ~initial_state:{ count = 0; status = "sleeping" } ())
  in
  let waiting =
    run_runtime runtime ~instance_id:timer_instance.instance_id
      (context ~token ~registry:(make_registry []))
  in
  Alcotest.(check bool) "still waiting" true
    (waiting.instance.phase = Instance_waiting);
  now := 206.0;
  let done_ =
    run_runtime runtime ~instance_id:timer_instance.instance_id
      (context ~token ~registry:(make_registry []))
  in
  Alcotest.(check bool) "timer completed" true
    (done_.instance.phase = Instance_completed);
  ignore
    (check_ok "register approval"
       (Workflow_runtime.register_definition runtime
          ~id:"approval" ~version:1 ~name:"Approval" codec
          ~transitions:[]
          ~initial_step:
            (Human_approval {
               prompt_template = "approve";
               timeout = 60.0;
               allowed_roles = ["admin"];
             })
          ()));
  let approval =
    check_ok "create approval"
      (Workflow_runtime.create_instance_typed runtime codec
         ~definition_id:"approval" ~definition_version:1
         ~initial_state:{ count = 0; status = "pending" } ())
  in
  let suspended =
    run_runtime runtime ~instance_id:approval.instance_id
      (context ~token ~registry:(make_registry []))
  in
  Alcotest.(check bool) "suspended" true
    (suspended.instance.phase = Instance_suspended);
  ignore
    (check_ok "approve"
       (Workflow_runtime.approve_instance runtime
          ~instance_id:approval.instance_id ~approver:"alice"));
  let approved =
    run_runtime runtime ~instance_id:approval.instance_id
      (context ~token ~registry:(make_registry []))
  in
  Alcotest.(check bool) "approval completed" true
    (approved.instance.phase = Instance_completed);
  let mark_ready = {
    Workflow_runtime.name = "mark_ready";
    on = Command_or_event;
    event_name = "mark_ready";
    guard = None;
    action = {
      set_state = [("ready", `Bool true)];
      step = None;
      result_var = None;
    };
  } in
  ignore
    (check_ok "register condition"
       (Workflow_runtime.register_definition runtime
          ~id:"condition" ~version:1 ~name:"Condition" codec
          ~transitions:[mark_ready]
          ~initial_step:
            (Await_condition {
               condition = Variable "ready";
               timeout = Some 60.0;
               result_var = None;
             })
          ()));
  let condition_instance =
    check_ok "create condition"
      (Workflow_runtime.create_instance_typed runtime codec
         ~definition_id:"condition" ~definition_version:1
         ~initial_state:{ count = 0; status = "waiting" } ())
  in
  let waiting =
    run_runtime runtime ~instance_id:condition_instance.instance_id
      (context ~token ~registry:(make_registry []))
  in
  Alcotest.(check bool) "condition waits" true
    (waiting.instance.phase = Instance_waiting);
  ignore
    (check_ok "mark_ready"
       (Workflow_runtime.send_command runtime
          ~instance_id:condition_instance.instance_id
          ~name:"mark_ready" ~payload:`Null
          ~idempotency_key:"condition-ready" ()));
  let condition_done =
    run_runtime runtime ~instance_id:condition_instance.instance_id
      (context ~token ~registry:(make_registry []))
  in
  Alcotest.(check bool) "condition wakes after state transition" true
    (condition_done.instance.phase = Instance_active
     && condition_done.instance.wait = None)

let test_retry_effect_and_leases () =
  with_switch @@ fun _sw token ->
  let persistence, _sql = persistence_service () in
  let runtime = check_ok "runtime" (Workflow_runtime.create persistence) in
  let attempts = ref 0 in
  let tool =
    tool_binding ~name:"flaky" (fun _ _ ->
      incr attempts;
      if !attempts < 3 then
        Error {
          category = External_failure "temporary";
          message = "temporary";
          retryable = true;
          metadata = [];
        }
      else
        Success (counter_state_to_yojson
          { count = 3; status = "retried" }))
  in
  let registry = make_registry [tool] in
  let codec = state_codec () in
  let policy : retry_policy = {
    max_attempts = 3;
    initial_delay = 0.0;
    backoff = Fixed 0.0;
    retry_on = [Any_retryable];
    jitter = None;
  } in
  ignore
    (check_ok "register"
       (Workflow_runtime.register_definition runtime
          ~id:"retry" ~version:1 ~name:"Retry" codec
          ~transitions:[]
          ~initial_step:
            (Retry {
               step = Tool_call { tool_name = "flaky"; input = `Null };
               policy;
               timeout = Some 5.0;
               effect_key = Some "charge";
             })
          ()));
  let instance =
    check_ok "create"
      (Workflow_runtime.create_instance_typed runtime codec
         ~definition_id:"retry" ~definition_version:1
         ~initial_state:{ count = 0; status = "new" } ())
  in
  let store =
    run_runtime runtime ~instance_id:instance.instance_id
      (context ~token ~registry)
  in
  Alcotest.(check int) "tool attempts" 3 !attempts;
  Alcotest.(check int) "recorded step attempts" 3
    (List.length store.step_attempts);
  Alcotest.(check int) "effect receipt" 1 (List.length store.effects);
  let claimed =
    check_ok "claim"
      (persistence.claim_workflow_lease_fn
         ~instance_id:instance.instance_id ~owner:"worker-a"
         ~pid:1 ~ttl:30.0)
  in
  let token1 = claimed.instance.fencing_token in
  (match
     persistence.claim_workflow_lease_fn
       ~instance_id:instance.instance_id ~owner:"worker-b"
       ~pid:2 ~ttl:30.0
   with
   | Error _ -> ()
   | Ok _ -> Alcotest.fail "second executor acquired an active lease");
  let expired = {
    claimed with
    instance = {
      claimed.instance with
      lease_expires_at = Some (Unix.gettimeofday () -. 1.0);
    };
  } in
  ignore
    (check_ok "expire simulated lease"
       (persistence.commit_workflow_store_fn
          ~expected_fencing_token:token1 expired));
  let taken_over =
    check_ok "take over expired lease"
      (persistence.claim_workflow_lease_fn
         ~instance_id:instance.instance_id ~owner:"worker-b"
         ~pid:2 ~ttl:30.0)
  in
  Alcotest.(check bool) "fencing token advanced" true
    (taken_over.instance.fencing_token > token1);
  ignore
    (check_ok "release successor"
       (persistence.release_workflow_lease_fn
          ~instance_id:instance.instance_id ~owner:"worker-b"));
  let stale_commit =
    persistence.commit_workflow_store_fn
      ~expected_fencing_token:token1 claimed
  in
  (match stale_commit with
   | Error _ -> ()
   | Ok () -> Alcotest.fail "stale fencing token committed")

let test_state_and_definition_migration () =
  with_switch @@ fun _sw token ->
  let persistence, _sql = persistence_service () in
  let runtime = check_ok "runtime" (Workflow_runtime.create persistence) in
  let codec1 = state_codec ~schema:1 () in
  let codec2 =
    state_codec ~schema:2
      ~migrate:(fun ~from_version json ->
        if from_version = 1 then
          match counter_state_of_yojson json with
          | Ok state ->
            Ok (counter_state_to_yojson
                  { state with count = state.count + 10 })
          | Error message -> Result.Error (Invalid_input message)
        else Ok json)
      ()
  in
  ignore
    (check_ok "register v1"
       (Workflow_runtime.register_definition runtime
          ~id:"migrate" ~version:1 ~name:"Migrate" codec1
          ~transitions:[] ()));
  ignore
    (check_ok "register v2"
       (Workflow_runtime.register_definition runtime
          ~id:"migrate" ~version:2 ~name:"Migrate v2" codec2
          ~transitions:[] ()));
  let instance =
    check_ok "create"
      (Workflow_runtime.create_instance_typed runtime codec1
         ~definition_id:"migrate" ~definition_version:1
         ~initial_state:{ count = 5; status = "v1" } ())
  in
  let migrated_state =
    check_ok "state migration"
      (Workflow_runtime.migrate_instance_state runtime codec2
         ~instance_id:instance.instance_id ())
  in
  Alcotest.(check int) "state schema" 2
    migrated_state.instance.state_schema_version;
  Alcotest.(check int) "matching definition version selected" 2
    migrated_state.instance.definition_version;
  let state =
    check_ok "decode migrated"
      (Workflow_runtime.decode_state codec2 migrated_state)
  in
  Alcotest.(check int) "state migrated" 15 state.count;
  let migrated_definition =
    check_ok "definition migration"
      (Workflow_runtime.migrate_instance runtime
         ~instance_id:instance.instance_id
         ~to_definition_version:2
         ~migrate_state:(fun ~state_schema_version json ->
           if state_schema_version = 2 then
             match counter_state_of_yojson json with
             | Ok state ->
               Ok (counter_state_to_yojson
                     { state with status = "v2" })
             | Error message -> Result.Error (Invalid_input message)
           else Result.Error (Invalid_input "unexpected schema")))
  in
  Alcotest.(check int) "definition version" 2
    migrated_definition.instance.definition_version;
  let invalid =
    Workflow_runtime.migrate_instance runtime
      ~instance_id:instance.instance_id
      ~to_definition_version:1
      ~migrate_state:(fun ~state_schema_version:_ _ ->
        Result.Error (Invalid_input "rollback"))
  in
  (match invalid with
   | Error _ -> ()
   | Ok _ -> Alcotest.fail "invalid migration committed");
  ignore token

let test_control_flow_steps () =
  with_switch @@ fun _sw token ->
  let counter = ref 0 in
  let ok_tool =
    tool_binding ~name:"ok" (fun input _ ->
      incr counter;
      Success input)
  in
  let fail_tool =
    tool_binding ~name:"fail" (fun _ _ ->
      Error {
        category = External_failure "boom";
        message = "boom";
        retryable = false;
        metadata = [];
      })
  in
  let registry = make_registry [ok_tool; fail_tool] in
  let ctx =
    {
      (context ~token ~registry) with
      variables = [("items", `List [`String "a"; `String "b"; `String "c"])];
    }
  in
  let loop =
    Loop {
      max_iterations = 3;
      condition = None;
      step = Tool_call { tool_name = "ok"; input = `String "loop" };
      timeout = None;
      max_tokens = None;
    }
  in
  (match Workflow_engine.execute_step ctx loop with
   | Ok (`List values) ->
     Alcotest.(check int) "loop iterations" 3 (List.length values)
   | Ok _ -> Alcotest.fail "loop returned non-list"
   | Error error -> Alcotest.failf "loop: %s" (string_of_error_category error));
  let each =
    For_each {
      over = "items";
      step = Tool_call { tool_name = "ok"; input = `String "{{item}}" };
      max_iterations = 5;
      timeout = None;
      max_tokens = None;
    }
  in
  (match Workflow_engine.execute_step ctx each with
   | Ok (`List values) ->
     Alcotest.(check int) "for_each results" 3 (List.length values)
   | Ok _ -> Alcotest.fail "for_each returned non-list"
   | Error error ->
     Alcotest.failf "for_each: %s" (string_of_error_category error));
  let finally_called = ref false in
  let finally_tool =
    tool_binding ~name:"finally" (fun input _ ->
      finally_called := true;
      Success input)
  in
  let registry = make_registry [ok_tool; fail_tool; finally_tool] in
  let ctx = context ~token ~registry in
  let try_step =
    Try {
      body = Tool_call { tool_name = "fail"; input = `Null };
      catch_step =
        Some (Tool_call { tool_name = "ok"; input = `String "caught" });
      finally_step =
        Some (Tool_call { tool_name = "finally"; input = `Null });
    }
  in
  (match Workflow_engine.execute_step ctx try_step with
   | Ok (`String "caught") -> ()
   | Ok _ -> Alcotest.fail "try/catch returned unexpected value"
   | Error error ->
     Alcotest.failf "try: %s" (string_of_error_category error));
  Alcotest.(check bool) "finally ran" true !finally_called;
  let compensated = ref false in
  let compensation =
    tool_binding ~name:"undo" (fun input _ ->
      compensated := true;
      Success input)
  in
  let registry = make_registry [fail_tool; compensation] in
  let ctx = context ~token ~registry in
  let step =
    Compensate {
      step = Tool_call { tool_name = "fail"; input = `Null };
      compensation = Tool_call { tool_name = "undo"; input = `Null };
    }
  in
  (match Workflow_engine.execute_step ctx step with
   | Error _ -> ()
   | Ok _ -> Alcotest.fail "compensated step unexpectedly succeeded");
  Alcotest.(check bool) "compensation ran" true !compensated;
  ignore counter

let test_fault_injection_replay () =
  with_switch @@ fun _sw token ->
  let persistence, _sql = persistence_service () in
  let next_id = ref 0 in
  let generate_id kind =
    incr next_id;
    Printf.sprintf "%s-%d" kind !next_id
  in
  let runtime =
    check_ok "runtime"
      (Workflow_runtime.create ~clock:(fun () -> 10.0)
         ~generate_id persistence)
  in
  let calls = ref 0 in
  let tool =
    tool_binding ~name:"charge" (fun _ _ ->
      incr calls;
      Success (counter_state_to_yojson
        { count = 7; status = "charged" }))
  in
  let registry = make_registry [tool] in
  let codec = state_codec () in
  let policy : retry_policy = {
    max_attempts = 2;
    initial_delay = 0.0;
    backoff = Fixed 0.0;
    retry_on = [Any_retryable];
    jitter = None;
  } in
  let action = Retry {
    step = Tool_call { tool_name = "charge"; input = `Null };
    policy;
    timeout = Some 5.0;
    effect_key = Some "charge-once";
  } in
  let transition = {
    Workflow_runtime.name = "charge";
    on = Command_or_event;
    event_name = "charge";
    guard = None;
    action = {
      set_state = [];
      step = Some action;
      result_var = None;
    };
  } in
  ignore
    (check_ok "register"
       (Workflow_runtime.register_definition runtime
          ~id:"fault" ~version:1 ~name:"Fault" codec
          ~transitions:[transition] ()));
  let instance =
    check_ok "create"
      (Workflow_runtime.create_instance_typed runtime codec
         ~definition_id:"fault" ~definition_version:1
         ~initial_state:{ count = 0; status = "new" } ())
  in
  Alcotest.(check string) "deterministic instance id"
    "workflow-instance-1" instance.instance_id;
  ignore
    (check_ok "command"
       (Workflow_runtime.send_command runtime
          ~instance_id:instance.instance_id ~name:"charge"
          ~payload:`Null ~idempotency_key:"charge-1" ()));
  let crashing =
    check_ok "crashing runtime"
      (Workflow_runtime.create ~clock:(fun () -> 10.0)
         ~generate_id
         ~fault_injector:(Workflow_runtime.crash_at [Step_after])
         persistence)
  in
  (match
     Workflow_runtime.run_once crashing ~instance_id:instance.instance_id
       ~owner:"worker-1" ~pid:1 ~lease_ttl:30.0
       ~exec_context:(context ~token ~registry)
   with
   | Error _ -> ()
   | Ok _ -> Alcotest.fail "injected step crash was not reported");
  Alcotest.(check int) "tool ran once before replay" 1 !calls;
  let persisted =
    check_ok "load after crash"
      (Workflow_runtime.get_store runtime instance.instance_id)
  in
  let persisted = Option.get persisted in
  Alcotest.(check int) "state not applied after crash" 1
    persisted.instance.state_version;
  Alcotest.(check bool) "effect receipt persisted" true
    (List.exists
       (fun receipt -> receipt.effect_key = instance.instance_id ^ ":charge-once")
       persisted.effects);
  let replayed =
    run_runtime runtime ~instance_id:instance.instance_id
      (context ~token ~registry)
  in
  Alcotest.(check int) "effect hook avoided replay side effect" 1 !calls;
  Alcotest.(check int) "state applied exactly once" 2
    replayed.instance.state_version

let test_concurrent_lease_and_cancellation () =
  with_switch @@ fun _sw token ->
  let persistence, _sql = persistence_service () in
  let runtime = check_ok "runtime" (Workflow_runtime.create persistence) in
  let started, started_resolver = Eio.Promise.create () in
  let finish, finish_resolver = Eio.Promise.create () in
  let calls = ref 0 in
  let blocking_tool =
    tool_binding ~name:"block" (fun _ _ ->
      incr calls;
      Eio.Promise.resolve started_resolver ();
      ignore (Eio.Promise.await finish);
      Success (counter_state_to_yojson
        { count = 1; status = "done" }))
  in
  let registry = make_registry [blocking_tool] in
  let codec = state_codec () in
  let transition =
    {
      Workflow_runtime.name = "block";
      on = Command_or_event;
      event_name = "block";
      guard = None;
      action = {
        set_state = [];
        step = Some (Tool_call { tool_name = "block"; input = `Null });
        result_var = None;
      };
    }
  in
  ignore
    (check_ok "register"
       (Workflow_runtime.register_definition runtime
          ~id:"lease" ~version:1 ~name:"Lease" codec
          ~transitions:[transition] ()));
  let instance =
    check_ok "create"
      (Workflow_runtime.create_instance_typed runtime codec
         ~definition_id:"lease" ~definition_version:1
         ~initial_state:{ count = 0; status = "new" } ())
  in
  ignore
    (check_ok "command"
       (Workflow_runtime.send_command runtime
          ~instance_id:instance.instance_id ~name:"block"
          ~payload:`Null ~idempotency_key:"block-1" ()));
  let ctx = context ~token ~registry in
  let running =
    Eio.Fiber.fork_promise ~sw:token.switch (fun () ->
      Workflow_runtime.run_once runtime ~instance_id:instance.instance_id
        ~owner:"worker-a" ~pid:1 ~lease_ttl:30.0 ~exec_context:ctx)
  in
  Eio.Promise.await started;
  let concurrent =
    Workflow_runtime.run_once runtime ~instance_id:instance.instance_id
      ~owner:"worker-b" ~pid:2 ~lease_ttl:30.0 ~exec_context:ctx
  in
  (match concurrent with
   | Error _ -> ()
   | Ok _ -> Alcotest.fail "concurrent worker bypassed the instance lease");
  Eio.Promise.resolve finish_resolver ();
  ignore (Eio.Promise.await running);
  Alcotest.(check int) "single tool execution" 1 !calls;
  let completed =
    Option.get
      (check_ok "load"
         (Workflow_runtime.get_store runtime instance.instance_id))
  in
  Alcotest.(check bool) "eventually active" true
    (completed.instance.phase = Instance_active);
  (* A pre-cancelled token must terminate before the next tool attempt. *)
  let cancelled_token = Cancellation.create_token token.switch in
  Cancellation.request_cancel cancelled_token User_cancelled;
  ignore
    (check_ok "small instance"
       (Workflow_runtime.create_instance_typed runtime codec
          ~definition_id:"lease" ~definition_version:1
          ~instance_id:"cancelled-instance"
          ~initial_state:{ count = 0; status = "new" } ()));
  ignore
    (check_ok "cancel command"
       (Workflow_runtime.send_command runtime
          ~instance_id:"cancelled-instance" ~name:"block"
          ~payload:`Null ~idempotency_key:"cancel-block" ()));
  let cancelled_store =
    run_runtime runtime ~instance_id:"cancelled-instance"
      (context ~token:cancelled_token ~registry)
  in
  Alcotest.(check bool) "cancelled phase" true
    (cancelled_store.instance.phase = Instance_cancelled)

let test_events_and_tracing () =
  with_switch @@ fun _sw token ->
  let persistence, _sql = persistence_service () in
  let events = ref [] in
  let runtime =
    check_ok "runtime"
      (Workflow_runtime.create
         ~publish_event:(fun event -> events := event :: !events)
         persistence)
  in
  let tool =
    tool_binding ~name:"inc" (fun _ _ ->
      Success (counter_state_to_yojson
        { count = 1; status = "done" }))
  in
  let registry = make_registry [tool] in
  let codec = state_codec () in
  ignore
    (check_ok "register"
       (Workflow_runtime.register_definition runtime
          ~id:"observed" ~version:1 ~name:"Observed" codec
          ~transitions:[increment_transition ~tool_name:"inc"] ()));
  let instance =
    check_ok "create"
      (Workflow_runtime.create_instance_typed runtime codec
         ~definition_id:"observed" ~definition_version:1
         ~initial_state:{ count = 0; status = "new" } ())
  in
  ignore
    (check_ok "command"
       (Workflow_runtime.send_command runtime
          ~instance_id:instance.instance_id ~name:"increment"
          ~payload:`Null ~idempotency_key:"observed-command" ()));
  let spans = ref [] in
  let tracer : Tracing.tracer = {
    on_start = (fun span -> spans := span :: !spans);
    on_end = (fun _ ~status:_ -> ());
  } in
  ignore
    (Tracing.with_root tracer ~name:"workflow.test" (fun () ->
       run_runtime runtime ~instance_id:instance.instance_id
         (context ~token ~registry)));
  Alcotest.(check bool) "instance created event" true
    (List.exists
       (function Workflow_instance_created _ -> true | _ -> false)
       !events);
  Alcotest.(check bool) "command received event" true
    (List.exists
       (function Workflow_command_received _ -> true | _ -> false)
       !events);
  Alcotest.(check bool) "transition event" true
    (List.exists
       (function Workflow_instance_transitioned _ -> true | _ -> false)
       !events);
  Alcotest.(check bool) "step attempt event" true
    (List.exists
       (function Workflow_step_attempt_recorded _ -> true | _ -> false)
       !events);
  let transition_span =
    List.find_opt
      (fun (span : Tracing.span) ->
         span.name = "workflow.transition"
         && List.assoc_opt "par.workflow.command_id" span.attributes
            <> None)
      !spans
  in
  match transition_span with
  | None -> Alcotest.fail "transition trace span was not emitted"
  | Some span ->
    let attribute name = List.assoc_opt name span.attributes in
    Alcotest.(check (option string)) "trace instance id"
      (Some instance.instance_id)
      (attribute "par.workflow.instance_id");
    Alcotest.(check (option string)) "trace definition id"
      (Some "observed")
      (attribute "par.workflow.definition_id");
    Alcotest.(check (option string)) "trace definition version"
      (Some "1")
      (attribute "par.workflow.definition_version");
    Alcotest.(check bool) "trace command id" true
      (Option.is_some (attribute "par.workflow.command_id"));
    Alcotest.(check bool) "trace attempt id" true
      (Option.is_some (attribute "par.workflow.attempt_id"))

let test_noop_persistence_contract () =
  let persistence = empty_persistence_service in
  let runtime = check_ok "noop runtime" (Workflow_runtime.create persistence) in
  let codec = state_codec () in
  ignore
    (check_ok "noop register"
       (Workflow_runtime.register_definition runtime
          ~id:"noop" ~version:1 ~name:"Noop" codec ~transitions:[] ()));
  let instance =
    check_ok "noop create"
      (Workflow_runtime.create_instance_typed runtime codec
         ~definition_id:"noop" ~definition_version:1
         ~initial_state:{ count = 0; status = "new" } ())
  in
  Alcotest.(check bool) "noop reads empty" true
    (check_ok "noop load"
       (Workflow_runtime.get_store runtime instance.instance_id)
     = None);
  Alcotest.(check int) "noop list empty" 0
    (List.length
       (check_ok "noop query" (Workflow_runtime.query_instances runtime ())));
  (match
     Workflow_runtime.send_command runtime
       ~instance_id:instance.instance_id ~name:"noop"
       ~payload:`Null ~idempotency_key:"noop-command" ()
   with
   | Error _ -> ()
   | Ok _ ->
     Alcotest.fail "noop persistence unexpectedly retained an instance")

let test_manual_retry_after_failure () =
  with_switch @@ fun _sw token ->
  let persistence, _sql = persistence_service () in
  let runtime = check_ok "runtime" (Workflow_runtime.create persistence) in
  let should_fail = ref true in
  let tool =
    tool_binding ~name:"may_fail" (fun _ _ ->
      if !should_fail then
        Error {
          category = External_failure "down";
          message = "down";
          retryable = false;
          metadata = [];
        }
      else
        Success (counter_state_to_yojson
          { count = 1; status = "recovered" }))
  in
  let registry = make_registry [tool] in
  let codec = state_codec () in
  let transition = {
    Workflow_runtime.name = "run";
    on = Command_or_event;
    event_name = "run";
    guard = None;
    action = {
      set_state = [];
      step = Some (Tool_call { tool_name = "may_fail"; input = `Null });
      result_var = None;
    };
  } in
  ignore
    (check_ok "register"
       (Workflow_runtime.register_definition runtime
          ~id:"manual-retry" ~version:1 ~name:"Manual retry" codec
          ~transitions:[transition] ()));
  let instance =
    check_ok "create"
      (Workflow_runtime.create_instance_typed runtime codec
         ~definition_id:"manual-retry" ~definition_version:1
         ~initial_state:{ count = 0; status = "new" } ())
  in
  ignore
    (check_ok "command"
       (Workflow_runtime.send_command runtime
          ~instance_id:instance.instance_id ~name:"run"
          ~payload:`Null ~idempotency_key:"first-attempt" ()));
  let failed =
    run_runtime runtime ~instance_id:instance.instance_id
      (context ~token ~registry)
  in
  Alcotest.(check bool) "instance failed" true
    (failed.instance.phase = Instance_failed);
  let rejected =
    match failed.commands with
    | command :: _ -> command
    | [] -> Alcotest.fail "failed instance should retain its rejected command"
  in
  should_fail := false;
  ignore
    (check_ok "manual retry"
       (Workflow_runtime.retry_command runtime
          ~instance_id:instance.instance_id
          ~command_id:rejected.command_id));
  let recovered =
    run_runtime runtime ~instance_id:instance.instance_id
      (context ~token ~registry)
  in
  Alcotest.(check bool) "retry reopens instance" true
    (recovered.instance.phase = Instance_active);
  let decoded =
    check_ok "decode" (Workflow_runtime.decode_state codec recovered)
  in
  Alcotest.(check int) "retried state" 1 decoded.count

let () =
  Alcotest.run "workflow runtime" [
    "instances", [
      Alcotest.test_case "commands are ordered and idempotent" `Quick
        test_instance_commands_and_idempotency;
      Alcotest.test_case "await event survives restart" `Quick
        test_await_event_restart_and_timers;
      Alcotest.test_case "timer and unified approval wait" `Quick
        test_wait_until_and_approval;
      Alcotest.test_case "retry attempts, effect receipts and fencing" `Quick
        test_retry_effect_and_leases;
      Alcotest.test_case "state and definition migration" `Quick
        test_state_and_definition_migration;
      Alcotest.test_case "fault injection and deterministic replay" `Quick
        test_fault_injection_replay;
      Alcotest.test_case "concurrent lease and cancellation" `Quick
        test_concurrent_lease_and_cancellation;
      Alcotest.test_case "events and tracing attributes" `Quick
        test_events_and_tracing;
      Alcotest.test_case "noop persistence semantics" `Quick
        test_noop_persistence_contract;
      Alcotest.test_case "manual retry after terminal failure" `Quick
        test_manual_retry_after_failure;
    ];
    "control flow", [
      Alcotest.test_case "loop, for_each, try/finally and compensation" `Quick
        test_control_flow_steps;
    ];
  ]

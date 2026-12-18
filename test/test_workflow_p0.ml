open Par
open Types

let test_config : runtime_config = {
  persistence = `Sqlite ":memory:";
  event_bus = Runtime.default_event_bus_config;
  default_quota = Runtime.default_quota;
  shutdown = Runtime.default_shutdown_config;
  embedding_provider = None;
  llm_providers = [];
  mcp_sampling = Disabled;
  eval_limits = { max_depth = 10; max_node_visits = 1000 };
  parallel_tool_execution = true;
  bash_confirm = Runtime.default_bash_confirm;
  event_retention_seconds = 604800.0;
  max_tool_schema_tokens = None;
  max_tool_result_chars = 100_000;
  tool_result_preview_chars = 500;
}

let workflow ?(id = "workflow-p0") ?(version = 1)
    ?(parallel_limit = 2) ?(timeout = 5.0) steps =
  {
    def = {
      id;
      name = id;
      version;
      steps;
      variables = [];
      failure_policy = Fail_fast;
      parallel_limit;
      timeout;
    };
    on_complete = None;
  }

let status_name = function
  | Wf_pending -> "pending"
  | Wf_running -> "running"
  | Wf_suspended _ -> "suspended"
  | Wf_completed _ -> "completed"
  | Wf_failed _ -> "failed"

let with_runtime f =
  Eio_main.run @@ fun env ->
  Eio.Switch.run @@ fun sw ->
  match Runtime.create ~config:test_config sw with
  | Error e ->
    Alcotest.failf "Runtime.create: %s" (Types.string_of_error_category e)
  | Ok rt ->
    Fun.protect
      ~finally:(fun () -> ignore (Runtime.close rt))
      (fun () -> f env sw rt)

let register_slow_tool rt ~started ~stopped ?(fast_calls = ref 0) () =
  match
    Runtime.register_tool rt ~name:"slow" ~description:"slow"
      ~input_schema:(`Assoc [])
      ~handler:(fun input _token ->
        match input with
        | `String "fast" ->
          incr fast_calls;
          Success (`String "finished")
        | _ ->
          started := true;
          Fun.protect
            ~finally:(fun () -> stopped := true)
            (fun () -> Eio.Fiber.await_cancel ()))
      ()
  with
  | Ok binding ->
    let model : model_config = {
      provider = `Openai;
      model_name = "mock";
      api_base = None;
      temperature = 0.0;
      max_tokens = None;
      top_p = None;
      stop_sequences = None;
      thinking_budget_tokens = None;
      context_window = None;
    } in
    let agent : agent_config = {
      id = "slow-agent";
      system_prompt = stable_prompt "slow tools";
      system_prompt_template = None;
      model;
      tools = [binding.descriptor];
      max_iterations = 10;
      middleware = [];
      retry_policy = None;
      context_strategy = None;
      resource_quota = None;
      max_execution_time = None;
      tool_timeout = None;
      early_stopping_method = Force;
      on_max_tokens = Some Return_partial;
      max_continuation_chunks = Some 3;
      context_compression_threshold = None;
      compression_cooldown_messages = None;
      context_window_override = None;
      cache_strategy = No_caching;
      approval_handler = None;
    } in
    (match Runtime.register_agent rt agent with
     | Ok () -> ()
     | Error e ->
       Alcotest.failf "register_agent: %s"
         (Types.string_of_error_category e))
  | Error e ->
    Alcotest.failf "register_tool: %s" (Types.string_of_error_category e)

let test_register_validates_and_versions () =
  with_runtime (fun _env _sw rt ->
    let valid = workflow ~id:"versioned" ~version:1 (Sequential []) in
    (match Runtime.register_workflow rt valid with
     | Ok () -> ()
     | Error e ->
       Alcotest.failf "register v1: %s"
         (Types.string_of_error_category e));
    (match Runtime.register_workflow rt valid with
     | Error (Invalid_input msg) ->
       Alcotest.(check bool) "duplicate version rejected" true
         (String.contains msg 'a')
     | Error e ->
       Alcotest.failf "duplicate wrong error: %s"
         (Types.string_of_error_category e)
     | Ok _ -> Alcotest.fail "same id+version must not overwrite");
    let v2 = workflow ~id:"versioned" ~version:2 (Sequential []) in
    Alcotest.(check bool) "different version accepted" true
      (Runtime.register_workflow rt v2 = Ok ());
    Alcotest.(check bool) "explicit version lookup" true
      (Runtime.get_workflow_definition rt ~id:"versioned" ~version:2
       <> None);
    (match Runtime.deprecate_workflow rt ~id:"versioned" ~version:2
             ~deprecated:true with
     | Ok () -> ()
     | Error e ->
       Alcotest.failf "deprecate: %s"
         (Types.string_of_error_category e));
    let infos = Runtime.list_workflow_definitions rt in
    let v2_info =
      List.find_opt
        (fun (info : workflow_definition_info) ->
           info.id = "versioned" && info.version = 2)
        infos
    in
    (match v2_info with
     | Some info ->
       Alcotest.(check bool) "deprecated flag visible" true info.deprecated
     | None -> Alcotest.fail "registered definition missing from list");
    (match Runtime.unregister_workflow rt ~id:"versioned" ~version:1 with
     | Ok () -> ()
     | Error e ->
       Alcotest.failf "unregister: %s"
         (Types.string_of_error_category e));
    Alcotest.(check bool) "unregistered definition gone" true
      (Runtime.get_workflow_definition rt ~id:"versioned" ~version:1 = None);
    let invalid_id = workflow ~id:"" (Sequential []) in
    (match Runtime.register_workflow rt invalid_id with
     | Error (Invalid_input _) -> ()
     | _ -> Alcotest.fail "empty id must be rejected");
    let invalid_timeout = workflow ~timeout:0.0 (Sequential []) in
    (match Runtime.register_workflow rt invalid_timeout with
     | Error (Invalid_input _) -> ()
     | _ -> Alcotest.fail "non-positive timeout must be rejected");
    let invalid_node =
      workflow
        (With_timeout {
           timeout = 0.0;
           step = Tool_call { tool_name = "x"; input = `Null };
         })
    in
    match Runtime.register_workflow rt invalid_node with
    | Error (Invalid_input _) -> ()
    | _ -> Alcotest.fail "non-positive node timeout must be rejected")

let test_submission_registers_immutable_definition () =
  with_runtime (fun _env _sw rt ->
    let original =
      workflow ~id:"submitted-immutable" ~version:3 (Sequential [])
    in
    let run_id =
      match Runtime.submit_workflow rt original with
      | Ok id -> id
      | Error e ->
        Alcotest.failf "submit original: %s"
          (Types.string_of_error_category e)
    in
    Alcotest.(check bool) "submitted definition was persisted in memory" true
      (Runtime.get_workflow_definition rt
         ~id:"submitted-immutable" ~version:3 <> None);
    Alcotest.(check (option (pair string int))) "run locks exact version"
      (Some ("submitted-immutable", 3))
      (Runtime.get_workflow_definition_ref rt run_id);
    let changed =
      workflow ~id:"submitted-immutable" ~version:3
        (Sequential [
           Tool_call { tool_name = "missing"; input = `Null };
         ])
    in
    match Runtime.submit_workflow rt changed with
    | Error (Invalid_input msg) ->
      Alcotest.(check bool) "explains immutable definition" true
        (String.contains msg 'a')
    | Error e ->
      Alcotest.failf "wrong error for changed definition: %s"
        (Types.string_of_error_category e)
    | Ok _ ->
      Alcotest.fail
        "same id+version must not run with different content")

let test_versioned_resume_survives_deprecation () =
  with_runtime (fun _env _sw rt ->
    let started = ref false in
    let stopped = ref false in
    let fast_calls = ref 0 in
    register_slow_tool rt ~started ~stopped ~fast_calls ();
    let approval = Human_approval {
      prompt_template = "approve";
      timeout = 60.0;
      allowed_roles = ["admin"];
    } in
    let fast = Tool_call { tool_name = "slow"; input = `String "fast" } in
    let v1 =
      workflow ~id:"resume-versioned" ~version:1
        (Sequential [approval; fast])
    in
    let v2 =
      workflow ~id:"resume-versioned" ~version:2
        (Sequential [fast; fast])
    in
    (match Runtime.register_workflow rt v1, Runtime.register_workflow rt v2 with
     | Ok (), Ok () -> ()
     | Error e, _ | _, Error e ->
       Alcotest.failf "register versions: %s"
         (Types.string_of_error_category e));
    let run_id =
      match Runtime.submit_workflow rt v1 with
      | Ok id -> id
      | Error e ->
        Alcotest.failf "submit v1: %s"
          (Types.string_of_error_category e)
    in
    (match Runtime.unregister_workflow rt
             ~id:"resume-versioned" ~version:1 with
     | Error (Invalid_input _) -> ()
     | Error e ->
       Alcotest.failf "wrong unregister error: %s"
         (Types.string_of_error_category e)
     | Ok () ->
       Alcotest.fail "must keep a definition needed by a suspended run");
    (match Runtime.deprecate_workflow rt
             ~id:"resume-versioned" ~version:1 ~deprecated:true with
     | Ok () -> ()
     | Error e ->
       Alcotest.failf "deprecate v1: %s"
         (Types.string_of_error_category e));
    (match Runtime.approve_workflow rt run_id ~approver:"admin" with
     | Ok () -> ()
     | Error e ->
       Alcotest.failf "approve: %s"
         (Types.string_of_error_category e));
    Alcotest.(check int) "resumed v1, not latest v2" 1 !fast_calls;
    match Runtime.get_workflow_status rt run_id with
    | Ok (Wf_completed _) -> ()
    | Ok _ -> Alcotest.fail "expected resumed v1 to complete"
    | Error e ->
      Alcotest.failf "status: %s"
        (Types.string_of_error_category e))

let test_suspended_workflow_timeout_uses_earliest_deadline () =
  with_runtime (fun env _sw rt ->
    let approval ~workflow_timeout ~approval_timeout id =
      workflow ~id ~timeout:workflow_timeout
        (Human_approval {
           prompt_template = "approve?";
           timeout = approval_timeout;
           allowed_roles = [];
         })
    in
    let check_deadline ~workflow_timeout ~approval_timeout id =
      let wf = approval ~workflow_timeout ~approval_timeout id in
      let run_id =
        match Runtime.submit_workflow rt wf with
        | Ok run_id -> run_id
        | Error e ->
          Alcotest.failf "submit %s: %s" id
            (Types.string_of_error_category e)
      in
      Eio.Time.sleep (Eio.Stdenv.clock env) 0.15;
      match Runtime.get_workflow_status rt run_id with
      | Ok (Wf_failed Timeout) -> ()
      | Ok status ->
        Alcotest.failf "%s: expected Timeout, got %s"
          id (status_name status)
      | Error e ->
        Alcotest.failf "%s status: %s" id
          (Types.string_of_error_category e)
    in
    check_deadline ~workflow_timeout:0.05 ~approval_timeout:10.0
      "workflow-deadline";
    check_deadline ~workflow_timeout:10.0 ~approval_timeout:0.05
      "approval-deadline")

let test_workflow_timeout_cancels_running_tool () =
  with_runtime (fun _env _sw rt ->
    let started = ref false in
    let stopped = ref false in
    register_slow_tool rt ~started ~stopped ();
    let wf =
      workflow ~timeout:0.05
        (Tool_call { tool_name = "slow"; input = `String "slow" })
    in
    let run_id =
      match Runtime.submit_workflow rt wf with
      | Ok id -> id
      | Error e ->
        Alcotest.failf "submit: %s"
          (Types.string_of_error_category e)
    in
    Alcotest.(check bool) "slow tool started" true !started;
    Alcotest.(check bool) "timeout canceled running tool" true !stopped;
    match Runtime.get_workflow_status rt run_id with
    | Ok (Wf_failed Timeout) -> ()
    | Ok (Wf_failed err) ->
      Alcotest.failf "expected failed Timeout, got failed %s"
        (Types.string_of_error_category err)
    | Ok status ->
      Alcotest.failf "expected failed Timeout, got %s" (status_name status)
    | Error e ->
      Alcotest.failf "status: %s" (Types.string_of_error_category e))

let test_node_timeout_prevents_later_steps () =
  with_runtime (fun _env _sw rt ->
    let started = ref false in
    let stopped = ref false in
    let fast_calls = ref 0 in
    register_slow_tool rt ~started ~stopped ~fast_calls ();
    let wf =
      workflow ~timeout:5.0
        (Sequential [
           With_timeout {
             timeout = 0.05;
             step =
               Tool_call { tool_name = "slow"; input = `String "slow" };
           };
           Tool_call { tool_name = "slow"; input = `String "fast" };
         ])
    in
    let run_id =
      match Runtime.submit_workflow rt wf with
      | Ok id -> id
      | Error e ->
        Alcotest.failf "submit: %s"
          (Types.string_of_error_category e)
    in
    Alcotest.(check bool) "timed-out node started" true !started;
    Alcotest.(check bool) "timed-out node was canceled" true !stopped;
    Alcotest.(check int) "later node did not run" 0 !fast_calls;
    match Runtime.get_workflow_status rt run_id with
    | Ok (Wf_failed Timeout) -> ()
    | Ok (Wf_failed err) ->
      Alcotest.failf "expected node failed Timeout, got failed %s"
        (Types.string_of_error_category err)
    | Ok status ->
      Alcotest.failf "expected failed Timeout, got %s" (status_name status)
    | Error e ->
      Alcotest.failf "status: %s" (Types.string_of_error_category e))

let test_cancel_active_workflow_interrupts_tool () =
  with_runtime (fun env _sw rt ->
    let started = ref false in
    let stopped = ref false in
    register_slow_tool rt ~started ~stopped ();
    let wf =
      workflow ~timeout:30.0
        (Tool_call { tool_name = "slow"; input = `String "slow" })
    in
    let run_id =
      match Runtime.submit_workflow_async rt wf with
      | Ok id -> id
      | Error e ->
        Alcotest.failf "submit async: %s"
          (Types.string_of_error_category e)
    in
    Eio.Time.sleep (Eio.Stdenv.clock env) 0.05;
    Alcotest.(check bool) "background tool started" true !started;
    (match Runtime.cancel_workflow rt run_id with
     | Ok () -> ()
     | Error e ->
       Alcotest.failf "cancel: %s"
         (Types.string_of_error_category e));
    Eio.Time.sleep (Eio.Stdenv.clock env) 0.05;
    Alcotest.(check bool) "cancel interrupted active tool" true !stopped;
    match Runtime.get_workflow_status rt run_id with
    | Ok (Wf_failed (Cancelled User_cancelled)) -> ()
    | Ok status ->
      Alcotest.failf "expected Cancelled, got %s" (status_name status)
    | Error e ->
      Alcotest.failf "status: %s" (Types.string_of_error_category e))

let test_cancel_before_async_run_starts () =
  with_runtime (fun _env _sw rt ->
    let started = ref false in
    let stopped = ref false in
    register_slow_tool rt ~started ~stopped ();
    let wf =
      workflow ~timeout:30.0
        (Tool_call { tool_name = "slow"; input = `String "slow" })
    in
    let run_id =
      match Runtime.submit_workflow_async rt wf with
      | Ok id -> id
      | Error e ->
        Alcotest.failf "submit async: %s"
          (Types.string_of_error_category e)
    in
    (match Runtime.cancel_workflow rt run_id with
     | Ok () -> ()
     | Error e ->
       Alcotest.failf "cancel before start: %s"
         (Types.string_of_error_category e));
    for _ = 1 to 8 do
      Eio.Fiber.yield ()
    done;
    Alcotest.(check bool) "cancelled run never invoked its tool" false !started;
    match Runtime.get_workflow_status rt run_id with
    | Ok (Wf_failed (Cancelled User_cancelled)) -> ()
    | Ok status ->
      Alcotest.failf "expected Cancelled, got %s" (status_name status)
    | Error e ->
      Alcotest.failf "status: %s" (Types.string_of_error_category e))

let () =
  Alcotest.run "workflow_p0" [
    ("contracts", [
       Alcotest.test_case "strict validation and version APIs" `Quick
         test_register_validates_and_versions;
       Alcotest.test_case "submission registers immutable definitions" `Quick
         test_submission_registers_immutable_definition;
       Alcotest.test_case "versioned resume survives deprecation" `Quick
         test_versioned_resume_survives_deprecation;
       Alcotest.test_case "suspended workflow honors earliest deadline" `Quick
         test_suspended_workflow_timeout_uses_earliest_deadline;
       Alcotest.test_case "overall timeout cancels active tool" `Quick
         test_workflow_timeout_cancels_running_tool;
       Alcotest.test_case "node timeout blocks later steps" `Quick
         test_node_timeout_prevents_later_steps;
       Alcotest.test_case "cancel interrupts active workflow" `Quick
         test_cancel_active_workflow_interrupts_tool;
       Alcotest.test_case "cancel before async run starts" `Quick
         test_cancel_before_async_run_starts;
    ]);
  ]

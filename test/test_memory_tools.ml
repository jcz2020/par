let vec0_available =
  let db = Sqlite3.db_open ":memory:" in
  let r = (try Sqlite3.enable_load_extension db true with Failure _ -> false) in
  ignore (Sqlite3.db_close db);
  r

let () =
  if not vec0_available then begin
    print_endline "[SKIP] SQLite load_extension not available";
    exit 0
  end
open Par

let make_test_memory svc =
  let open Par_memory in
  { Types.add_fn = (fun ~content ?summary ?scope ?metadata ?categories ?source () ->
    match svc.Memory_service.add_fn ~content ?summary ?scope ?metadata ?categories ?source () with
    | Ok obj -> Ok (Memory_object.to_yojson obj)
    | Error e -> Error (Types.Internal (Memory_error.to_string e)));
    search_fn = (fun ?scope ?limit query ->
      match svc.Memory_service.search_fn ?scope ?limit query with
      | Ok objs -> Ok (List.map Memory_object.to_yojson objs)
      | Error e -> Error (Types.Internal (Memory_error.to_string e)));
    update_fn = (fun json ->
      match Memory_object.of_yojson json with
      | Ok obj ->
        (match svc.Memory_service.update_fn obj with
         | Ok updated -> Ok (Memory_object.to_yojson updated)
         | Error e -> Error (Types.Internal (Memory_error.to_string e)))
      | Error msg -> Error (Types.Internal msg));
    delete_fn = (fun id ->
      match svc.Memory_service.delete_fn id with
      | Ok () -> Ok ()
      | Error e -> Error (Types.Internal (Memory_error.to_string e)));
    list_all_fn = (fun ?scope ?limit () ->
      match svc.Memory_service.list_all_fn ?scope ?limit () with
      | Ok objs -> Ok (List.map Memory_object.to_yojson objs)
      | Error e -> Error (Types.Internal (Memory_error.to_string e)));
    get_fn = (fun ext_id ->
      match svc.Memory_service.get_fn ext_id with
      | Ok None -> Ok None
      | Ok (Some obj) -> Ok (Some (Memory_object.to_yojson obj))
      | Error e -> Error (Types.Internal (Memory_error.to_string e)));
    upsert_fn = (fun json ->
      match Memory_object.of_yojson json with
      | Ok obj ->
        (match svc.Memory_service.upsert_fn obj with
         | Ok updated -> Ok (Memory_object.to_yojson updated)
         | Error e -> Error (Types.Internal (Memory_error.to_string e)))
      | Error msg -> Error (Types.Internal msg));
    close_fn = svc.Memory_service.close_fn;
    render_index_fn = svc.Memory_service.render_index_fn;
  }

let make_test_config () = Types.{
  persistence = `Sqlite ":memory:";
  event_bus = Runtime.default_event_bus_config;
  default_quota = Runtime.default_quota;
  shutdown = { drain_timeout = 1.0; cancel_grace_period = 0.1;
               flush_batch_size = 10 };
  embedding_provider = None;
  llm_providers = [];
  mcp_sampling = Disabled;
  eval_limits = { max_depth = 10; max_node_visits = 100 };
  parallel_tool_execution = true;
  bash_confirm = Runtime.default_bash_confirm;
  event_retention_seconds = 60.0;
    max_tool_schema_tokens = None;
    max_tool_result_chars = 100_000;
    tool_result_preview_chars = 500;
  }

let make_test_persistence () =
  match Sqlite_persistence.create ":memory:" with
  | Error e ->
    Alcotest.failf "sqlite persistence: %s"
      (Types.string_of_error_category e)
  | Ok sqlt ->
    let service : Types.persistence_service =
      { Types.empty_persistence_service with
      save_events_fn = (fun ?scope envs -> Sqlite_persistence.save_events ?scope sqlt envs);
      load_events_fn = (fun tid -> Sqlite_persistence.load_events sqlt tid);
      load_events_by_session_fn =
        (fun ?scope sid -> Sqlite_persistence.load_events_by_session ?scope sqlt sid);
      load_sessions_fn = (fun ?scope lim -> Sqlite_persistence.load_sessions ?scope sqlt lim);
      delete_session_fn = (fun sid -> Sqlite_persistence.delete_session sqlt sid);
      save_task_state_fn = (fun ts -> Sqlite_persistence.save_task_state sqlt ts);
      load_task_state_fn = (fun tid -> Sqlite_persistence.load_task_state sqlt tid);
      save_workflow_state_fn =
        (fun id st cp -> Sqlite_persistence.save_workflow_state sqlt id st cp);
      load_workflow_state_fn = (fun id -> Sqlite_persistence.load_workflow_state sqlt id);
      load_recoverable_runs_fn = (fun () -> Sqlite_persistence.load_recoverable_runs sqlt);
      save_workflow_def_fn = (fun id def -> Sqlite_persistence.save_workflow_def sqlt id def);
      load_all_workflow_defs_fn = (fun () -> Sqlite_persistence.load_all_workflow_defs sqlt);
      save_conversation_fn =
        (fun ?scope sid conv -> Sqlite_persistence.save_conversation ?scope sqlt sid conv);
      load_conversation_fn = (fun sid -> Sqlite_persistence.load_conversation sqlt sid);
      load_most_recent_conversation_fn =
        (fun ?scope () -> Sqlite_persistence.load_most_recent_conversation ?scope sqlt);
      load_conversations_fn =
        (fun ?scope limit -> Sqlite_persistence.load_conversations ?scope sqlt limit);
      load_tool_result_fn =
        (fun session_id tool_call_id ->
           Sqlite_persistence.load_tool_result sqlt session_id tool_call_id);
      search_conversation_history_fn =
        (fun ?scope ?session_id ?limit query ->
           Sqlite_persistence.search_conversation_history
             ?scope ?session_id ?limit sqlt query);
      reindex_conversation_search_fn =
        (fun ?scope () -> Sqlite_persistence.reindex_conversation_search ?scope sqlt);
      save_pending_approval_fn =
        (fun ~run_id ~agent_id ~payload ~expires_at ->
           Sqlite_persistence.save_pending_approval sqlt
             ~run_id ~agent_id ~payload ~expires_at);
      load_pending_approval_fn =
        (fun ~run_id -> Sqlite_persistence.load_pending_approval sqlt ~run_id);
      delete_pending_approval_fn =
        (fun ~run_id -> Sqlite_persistence.delete_pending_approval sqlt ~run_id);
      save_invoke_checkpoint_fn =
        (fun cp -> Sqlite_persistence.save_invoke_checkpoint sqlt cp);
      load_invoke_checkpoint_fn =
        (fun id -> Sqlite_persistence.load_invoke_checkpoint sqlt id);
      list_invoke_checkpoints_fn =
        (fun () -> Sqlite_persistence.list_invoke_checkpoints sqlt);
      delete_invoke_checkpoint_fn =
        (fun id -> Sqlite_persistence.delete_invoke_checkpoint sqlt id);
      delete_invoke_state_fn =
        (fun ~invoke_id ?approval_run_id ?lease_owner () ->
           Sqlite_persistence.delete_invoke_state sqlt
             ~invoke_id ?approval_run_id ?lease_owner ());
      claim_invoke_lease_fn =
        (fun ~invoke_id ~owner ~pid ~ttl ->
           Sqlite_persistence.claim_invoke_lease sqlt
             ~invoke_id ~owner ~pid ~ttl);
      release_invoke_lease_fn =
        (fun ~invoke_id ~owner ->
           Sqlite_persistence.release_invoke_lease sqlt ~invoke_id ~owner);
      list_invoke_leases_fn = (fun () -> Sqlite_persistence.list_invoke_leases sqlt);
      close_fn = (fun () -> Sqlite_persistence.close sqlt);
    } in
    (service, sqlt)

let run_handler handler input rt =
  let token = Cancellation.create_token (Runtime.cancellation_root rt) in
  handler input token

let test_memory_tools_scope_isolation () =
  Eio_main.run (fun _env ->
    Eio.Switch.run (fun sw ->
      let svc = match Par_memory.Sqlite_memory.make_service ":memory:" with
        | Error e -> Alcotest.failf "make_service: %s" (Par_memory.Memory_error.to_string e)
        | Ok svc -> svc
      in
      let memory = make_test_memory svc in
      let config = make_test_config () in
      match Runtime.create ~config ~memory sw with
      | Error _ -> Alcotest.fail "Runtime.create failed"
      | Ok rt ->
        let registry = Runtime.tool_registry rt in
        let scope_a = "session-alpha" in
        let scope_b = "session-beta" in
        let resolve name = match Tool_registry.resolve registry name with
          | Some h -> h
          | None -> Alcotest.failf "%s tool not found" name
        in

        let ctx_a = Invoke_context.create ~session_id:scope_a () in
        Invoke_context.with_context ctx_a (fun () ->
          let input = `Assoc [("content", `String "OCaml is a great language")] in
          match run_handler (resolve "remember_memory") input rt with
          | Types.Success _ -> ()
          | Types.Error e -> Alcotest.failf "remember_memory: %s" e.message
          | Types.Handoff _ -> Alcotest.fail "unexpected handoff"
          | Types.Approval_required _ -> Alcotest.fail "unexpected approval request"
          | Types.Success_content _ -> Alcotest.fail "unexpected rich content");

        Invoke_context.with_context ctx_a (fun () ->
          let input = `Assoc [("query", `String "OCaml great language")] in
          match run_handler (resolve "recall_memory") input rt with
          | Types.Success result ->
            let count = Yojson.Safe.Util.(result |> member "count" |> to_int) in
            Alcotest.(check int) "scope A recalls 1" 1 count
          | Types.Error e -> Alcotest.failf "recall_memory: %s" e.message
          | Types.Handoff _ -> Alcotest.fail "unexpected handoff"
          | Types.Approval_required _ -> Alcotest.fail "unexpected approval request"
          | Types.Success_content _ -> Alcotest.fail "unexpected rich content");

        let ctx_b = Invoke_context.create ~session_id:scope_b () in
        Invoke_context.with_context ctx_b (fun () ->
          let input = `Assoc [("query", `String "OCaml great language")] in
          match run_handler (resolve "recall_memory") input rt with
          | Types.Success result ->
            let count = Yojson.Safe.Util.(result |> member "count" |> to_int) in
            Alcotest.(check int) "scope B recalls 0" 0 count
          | Types.Error e -> Alcotest.failf "recall_memory: %s" e.message
          | Types.Handoff _ -> Alcotest.fail "unexpected handoff"
          | Types.Approval_required _ -> Alcotest.fail "unexpected approval request"
          | Types.Success_content _ -> Alcotest.fail "unexpected rich content");

        ignore (Runtime.close rt)))

let test_memory_tools_registered () =
  Eio_main.run (fun _env ->
    Eio.Switch.run (fun sw ->
      let svc = match Par_memory.Sqlite_memory.make_service ":memory:" with
        | Error e -> Alcotest.failf "make_service: %s" (Par_memory.Memory_error.to_string e)
        | Ok svc -> svc
      in
      let memory = make_test_memory svc in
      let config = make_test_config () in
      match Runtime.create ~config ~memory sw with
      | Error _ -> Alcotest.fail "Runtime.create failed"
      | Ok rt ->
        let registry = Runtime.tool_registry rt in
        Alcotest.(check bool) "recall_memory registered"
          true (Tool_registry.resolve registry "recall_memory" |> Option.is_some);
        Alcotest.(check bool) "remember_memory registered"
          true (Tool_registry.resolve registry "remember_memory" |> Option.is_some);
        Alcotest.(check bool) "search_history needs real persistence"
          false (Tool_registry.resolve registry "search_history" |> Option.is_some);
        ignore (Runtime.close rt)))

let test_history_tool_registered_with_persistence () =
  Eio_main.run (fun _env ->
    Eio.Switch.run (fun sw ->
      let persistence, _sqlt = make_test_persistence () in
      let config = make_test_config () in
      match Runtime.create ~persistence ~config sw with
      | Error _ -> Alcotest.fail "Runtime.create failed"
      | Ok rt ->
        let registry = Runtime.tool_registry rt in
        Alcotest.(check bool) "search_history registered"
          true (Tool_registry.resolve registry "search_history" |> Option.is_some);
        Alcotest.(check bool) "recall_memory not registered"
          false (Tool_registry.resolve registry "recall_memory" |> Option.is_some);
        ignore (Runtime.close rt)))

let test_history_tool_searches () =
  Eio_main.run (fun _env ->
    Eio.Switch.run (fun sw ->
      let persistence, sqlt = make_test_persistence () in
      let conv : Types.conversation = {
        messages = [{
          role = User;
          content_blocks = Message.content_of_string "a unique needle";
          tool_calls = None;
          tool_call_id = None;
          name = None;
        }];
        metadata = [];
      } in
      (match Sqlite_persistence.save_conversation sqlt "s1" conv with
       | Ok () -> ()
       | Error e ->
         Alcotest.failf "save: %s" (Types.string_of_error_category e));
      let config = make_test_config () in
      match Runtime.create ~persistence ~config sw with
      | Error _ -> Alcotest.fail "Runtime.create failed"
      | Ok rt ->
        let registry = Runtime.tool_registry rt in
        let handler = match Tool_registry.resolve registry "search_history" with
          | Some h -> h
          | None -> Alcotest.fail "search_history not found"
        in
        let input = `Assoc [("query", `String "needle")] in
        (match run_handler handler input rt with
         | Types.Success result ->
           let open Yojson.Safe.Util in
           Alcotest.(check int) "one hit" 1 (result |> member "count" |> to_int);
           let first = result |> member "results" |> to_list |> List.hd in
           Alcotest.(check string) "session" "s1"
             (first |> member "session_id" |> to_string);
           Alcotest.(check string) "role" "user"
             (first |> member "role" |> to_string);
           Alcotest.(check bool) "snippet has the match" true
             (let content = first |> member "content" |> to_string in
              try
                ignore (Str.search_forward (Str.regexp_string "needle") content 0);
                true
              with Not_found -> false)
         | Types.Error e -> Alcotest.failf "search_history: %s" e.message
         | Types.Handoff _ -> Alcotest.fail "unexpected handoff"
         | Types.Approval_required _ -> Alcotest.fail "unexpected approval request"
         | Types.Success_content _ -> Alcotest.fail "unexpected rich content");
        ignore (Runtime.close rt)))

let test_no_memory_no_tools () =
  Eio_main.run (fun _env ->
    Eio.Switch.run (fun sw ->
      let config = make_test_config () in
      match Runtime.create ~config sw with
      | Error _ -> Alcotest.fail "Runtime.create failed"
      | Ok rt ->
        let registry = Runtime.tool_registry rt in
        Alcotest.(check bool) "no recall_memory"
          false (Tool_registry.resolve registry "recall_memory" |> Option.is_some);
        Alcotest.(check bool) "no remember_memory"
          false (Tool_registry.resolve registry "remember_memory" |> Option.is_some);
        Alcotest.(check bool) "no search_history"
          false (Tool_registry.resolve registry "search_history" |> Option.is_some);
        ignore (Runtime.close rt)))

let () =
  Alcotest.run "memory_tools" [
    ("registration", [
       Alcotest.test_case "tools registered when memory provided" `Quick
         test_memory_tools_registered;
       Alcotest.test_case "no tools when memory not provided" `Quick
         test_no_memory_no_tools;
       Alcotest.test_case "history tool registered with persistence" `Quick
         test_history_tool_registered_with_persistence;
       Alcotest.test_case "history tool searches the store" `Quick
         test_history_tool_searches;
     ]);
    ("scope_isolation", [
       Alcotest.test_case "remember in A, recall in A, not in B" `Quick
         test_memory_tools_scope_isolation;
     ]);
  ]

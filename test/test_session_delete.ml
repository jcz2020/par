open Par
open Types

let rm_db path =
  List.iter
    (fun suffix ->
       try Sys.remove (path ^ suffix) with _ -> ())
    [""; "-wal"; "-shm"]

let with_temp_db f =
  let path = Filename.temp_file "par_session_delete" ".db" in
  rm_db path;
  Fun.protect ~finally:(fun () -> rm_db path) (fun () -> f path)

let sample_conversation () : conversation = {
  messages = [
    {
      role = User;
      content_blocks = Message.content_of_string "needle in this session";
      tool_calls = None;
      tool_call_id = None;
      name = None;
    };
    {
      role = Assistant;
      content_blocks = Message.content_of_string "saved answer";
      tool_calls = None;
      tool_call_id = None;
      name = None;
    };
  ];
  metadata = [];
}

let make_envelope id session_id task_id : event_envelope = {
  id;
  metadata = {
    trace_id = None;
    span_id = None;
    timestamp = Unix.gettimeofday ();
    source = "test";
    session_id;
  };
  payload =
    Tool_invoked {
      task_id;
      tool_name = "echo";
      tool_call_id = None;
    };
  idempotency_key = "idem-" ^ id;
  delivery_attempt = 0;
}

let sample_task_state task_id : task_state = {
  id = task_id;
  input = Agent_input { agent_id = "agent"; message = "hello" };
  status = Pending;
  parent_id = None;
  workflow_run_id = None;
  priority = 5;
  schedule = None;
  timeout = 30.0;
  retry_policy = None;
  retry_count = 0;
  dependencies = [];
  depend_mode = `All_success;
  created_at = 1.0;
  updated_at = 1.0;
  output = None;
  error = None;
}

let sample_checkpoint session_id conversation : invoke_checkpoint = {
  invoke_id = "inv-1";
  agent_id = "agent";
  session_id;
  schema_version = invoke_checkpoint_schema_version;
  iteration = 1;
  elapsed = 0.2;
  enable_handoff = false;
  tool_names = ["echo"];
  workspace_roots = None;
  workspace_sensitive_prefixes = None;
  system_prompt_appendix = None;
  skills = None;
  pending_approval =
    Some {
      approval_id = "approval-1";
      agent_id = "agent";
      tool_name = "echo";
      expires_at = Unix.gettimeofday () +. 60.0;
    };
  conversation;
  updated_at = Unix.gettimeofday ();
}

let query_journal_mode t =
  let db = Sqlite_persistence.raw_sqlite3_db t in
  let stmt = Sqlite3.prepare db "PRAGMA journal_mode" in
  let mode =
    match Sqlite3.step stmt with
    | Sqlite3.Rc.ROW -> Sqlite3.column_text stmt 0
    | _ -> ""
  in
  let _ = Sqlite3.finalize stmt in
  String.lowercase_ascii mode

let test_delete_session_removes_every_owned_row () =
  with_temp_db @@ fun path ->
  match Sqlite_persistence.create path with
  | Error e -> Alcotest.failf "create: %s" (string_of_error_category e)
  | Ok t ->
    let session_id = "session-delete" in
    let other_session = "session-keep" in
    let conv = sample_conversation () in
    let task_id = Task_id.create () in
    let other_task = Task_id.create () in
    Alcotest.(check string) "WAL enabled" "wal" (query_journal_mode t);
    (match Sqlite_persistence.save_conversation t session_id conv with
     | Ok () -> ()
     | Error e -> Alcotest.failf "save conversation: %s" (string_of_error_category e));
    ignore
      (Sqlite_persistence.save_conversation t other_session conv);
    ignore
      (Sqlite_persistence.save_events t
         [make_envelope "event-1" session_id task_id;
          make_envelope "event-2" other_session other_task]);
    ignore (Sqlite_persistence.save_task_state t (sample_task_state task_id));
    ignore (Sqlite_persistence.save_task_state t (sample_task_state other_task));
    let checkpoint = sample_checkpoint session_id conv in
    (match Sqlite_persistence.save_invoke_checkpoint t checkpoint with
     | Ok () -> ()
     | Error e -> Alcotest.failf "save checkpoint: %s" (string_of_error_category e));
    (match
       Sqlite_persistence.save_pending_approval t
         ~run_id:"approval-1" ~agent_id:"agent"
         ~payload:(`Assoc [("tool", `String "echo")])
         ~expires_at:(Unix.gettimeofday () +. 60.0)
     with
     | Ok () -> ()
     | Error e -> Alcotest.failf "save approval: %s" (string_of_error_category e));
    (match
       Sqlite_persistence.claim_invoke_lease t
         ~invoke_id:"inv-1" ~owner:"owner" ~pid:(Unix.getpid ()) ~ttl:60.0
     with
     | Ok true -> ()
     | Ok false -> Alcotest.fail "lease claim unexpectedly lost"
     | Error e -> Alcotest.failf "claim lease: %s" (string_of_error_category e));
    (match
       Sqlite_persistence.search_conversation_history t "needle"
     with
     | Ok hits -> Alcotest.(check bool) "search sees session first" true (hits <> [])
     | Error e -> Alcotest.failf "search before delete: %s" (string_of_error_category e));
    (match Sqlite_persistence.delete_session t session_id with
     | Error e -> Alcotest.failf "delete: %s" (string_of_error_category e)
     | Ok result ->
       Alcotest.(check bool) "conversation deleted" true result.conversation_deleted;
       Alcotest.(check int) "messages deleted" 2 result.conversation_messages_deleted;
       Alcotest.(check int) "events deleted" 1 result.events_deleted;
       Alcotest.(check int) "task state deleted" 1 result.task_states_deleted;
       Alcotest.(check int) "checkpoint deleted" 1 result.invoke_checkpoints_deleted;
       Alcotest.(check int) "lease deleted" 1 result.invoke_leases_deleted;
       Alcotest.(check int) "approval deleted" 1 result.approvals_deleted;
       Alcotest.(check (list string)) "invoke ids returned" ["inv-1"]
         result.invoke_ids;
       Alcotest.(check (list string)) "approval ids returned" ["approval-1"]
         result.approval_run_ids);
    (match Sqlite_persistence.load_conversation t session_id with
     | Ok None -> ()
     | Ok (Some _) -> Alcotest.fail "conversation still present"
     | Error e -> Alcotest.failf "load conversation: %s" (string_of_error_category e));
    (match Sqlite_persistence.load_conversation t other_session with
     | Ok (Some _) -> ()
     | Ok None -> Alcotest.fail "unrelated session was deleted"
     | Error e -> Alcotest.failf "load unrelated: %s" (string_of_error_category e));
    (match Sqlite_persistence.search_conversation_history t "needle" with
     | Ok hits ->
       Alcotest.(check int) "only unrelated session remains searchable" 1
         (List.length hits)
     | Error e -> Alcotest.failf "search after delete: %s" (string_of_error_category e));
    (match Sqlite_persistence.load_events_by_session t session_id with
     | Ok [] -> ()
     | Ok events -> Alcotest.failf "events remain: %d" (List.length events)
     | Error e -> Alcotest.failf "load events: %s" (string_of_error_category e));
    (match Sqlite_persistence.load_task_state t task_id with
     | Ok None -> ()
     | Ok (Some _) -> Alcotest.fail "task state still present"
     | Error e -> Alcotest.failf "load task: %s" (string_of_error_category e));
    (match Sqlite_persistence.load_task_state t other_task with
     | Ok (Some _) -> ()
     | Ok None -> Alcotest.fail "unrelated task state deleted"
     | Error e -> Alcotest.failf "load unrelated task: %s" (string_of_error_category e));
    (match Sqlite_persistence.load_invoke_checkpoint t "inv-1" with
     | Ok None -> ()
     | Ok (Some _) -> Alcotest.fail "checkpoint still present"
     | Error e -> Alcotest.failf "load checkpoint: %s" (string_of_error_category e));
    (match Sqlite_persistence.list_invoke_leases t with
     | Ok [] -> ()
     | Ok _ -> Alcotest.fail "lease still present"
     | Error e -> Alcotest.failf "list leases: %s" (string_of_error_category e));
    (match Sqlite_persistence.load_pending_approval t ~run_id:"approval-1" with
     | Ok None -> ()
     | Ok (Some _) -> Alcotest.fail "approval still present"
     | Error e -> Alcotest.failf "load approval: %s" (string_of_error_category e));
    (match Sqlite_persistence.save_conversation t session_id conv with
     | Error (Invalid_input msg) ->
       Alcotest.(check bool) "tombstone names session" true
         (String.starts_with ~prefix:"Session was deleted:" msg)
     | Error e -> Alcotest.failf "wrong save error: %s" (string_of_error_category e)
     | Ok () -> Alcotest.fail "deleted session was recreated by save_conversation");
    (match
       Sqlite_persistence.save_events t
         [make_envelope "event-retry" session_id (Task_id.create ())]
     with
     | Error (Invalid_input _) -> ()
     | Error e -> Alcotest.failf "wrong event error: %s" (string_of_error_category e)
     | Ok () -> Alcotest.fail "deleted session was recreated by save_events");
    (match
       Sqlite_persistence.save_invoke_checkpoint t
         { checkpoint with invoke_id = "inv-retry" }
     with
     | Error (Invalid_input _) -> ()
     | Error e -> Alcotest.failf "wrong checkpoint error: %s" (string_of_error_category e)
     | Ok () -> Alcotest.fail "deleted session was recreated by checkpoint");
    (match Sqlite_persistence.delete_session t session_id with
     | Ok result ->
       Alcotest.(check bool) "repeat delete is idempotent" false
         result.conversation_deleted;
       Alcotest.(check int) "repeat delete removes no messages" 0
         result.conversation_messages_deleted
     | Error e -> Alcotest.failf "repeat delete: %s" (string_of_error_category e));
    Sqlite_persistence.close t

let test_failed_delete_rolls_back () =
  with_temp_db @@ fun path ->
  match Sqlite_persistence.create path with
  | Error e -> Alcotest.failf "create: %s" (string_of_error_category e)
  | Ok t ->
    let session_id = "session-rollback" in
    let conv = sample_conversation () in
    ignore (Sqlite_persistence.save_conversation t session_id conv);
    ignore
      (Sqlite_persistence.save_events t
         [make_envelope "event-rb" session_id (Task_id.create ())]);
    let db = Sqlite_persistence.raw_sqlite3_db t in
    let broken = Sqlite3.prepare db
      "INSERT INTO invoke_checkpoints(invoke_id, state_json, updated_at) \
       VALUES ('broken-json', '{not json', 1.0)" in
    ignore (Sqlite3.step broken);
    ignore (Sqlite3.finalize broken);
    (match Sqlite_persistence.delete_session t session_id with
     | Error (Internal _) -> ()
     | Error e -> Alcotest.failf "wrong error: %s" (string_of_error_category e)
     | Ok _ -> Alcotest.fail "corrupt checkpoint should abort deletion");
    (match Sqlite_persistence.load_conversation t session_id with
     | Ok (Some _) -> ()
     | Ok None -> Alcotest.fail "failed delete removed conversation"
     | Error e -> Alcotest.failf "load: %s" (string_of_error_category e));
    (match Sqlite_persistence.load_events_by_session t session_id with
     | Ok [_] -> ()
     | Ok events ->
       Alcotest.failf "expected one event after rollback, got %d"
         (List.length events)
     | Error e -> Alcotest.failf "load events: %s" (string_of_error_category e));
    Sqlite_persistence.close t

let test_noop_delete_tombstone () =
  match Noop_persistence.create ":memory:" with
  | Error e -> Alcotest.failf "create: %s" (string_of_error_category e)
  | Ok t ->
    let session_id = "noop-delete" in
    let conv = sample_conversation () in
    ignore (Noop_persistence.save_conversation t session_id conv);
    (match Noop_persistence.delete_session t session_id with
     | Ok result ->
       Alcotest.(check bool) "deleted" true result.conversation_deleted;
       Alcotest.(check int) "messages counted" 2
         result.conversation_messages_deleted
     | Error e -> Alcotest.failf "delete: %s" (string_of_error_category e));
    (match Noop_persistence.save_conversation t session_id conv with
     | Error (Invalid_input _) -> ()
     | _ -> Alcotest.fail "noop backend recreated deleted session")

let () =
  Eio_main.run (fun _env ->
    Alcotest.run "sqlite_session_delete" [
      ("delete", [
         Alcotest.test_case "atomically removes owned rows and tombstones id"
           `Quick test_delete_session_removes_every_owned_row;
         Alcotest.test_case "failed transaction rolls back and preserves session"
           `Quick test_failed_delete_rolls_back;
       ]);
      ("noop", [
         Alcotest.test_case "noop backend applies the same tombstone contract"
           `Quick test_noop_delete_tombstone;
       ]);
    ])

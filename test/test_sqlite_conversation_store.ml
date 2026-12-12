(* GitHub #45 / PAR-lf60: the conversation store writes per-message rows and
   only rewrites the suffix that actually changed. These tests pin the two
   properties that matter: unchanged messages are not rewritten, and a changed
   prefix (context compression) is rewritten from the divergence point. *)

open Par
open Types

let tmp_db () =
  let p = Filename.temp_file "conv-store" ".db" in
  Sys.remove p;
  p

let msg text : message = {
  role = User;
  content_blocks = Message.content_of_string text;
  tool_calls = None;
  tool_call_id = None;
  name = None;
}

let conv ?(metadata = []) messages : conversation = { messages; metadata }

let texts (c : conversation) =
  List.map Message.text_of_message c.messages

let open_store db =
  match Sqlite_persistence.create db with
  | Ok t -> t
  | Error e ->
    Alcotest.failf "create: %s"
      (Yojson.Safe.to_string (error_category_to_yojson e))

let save ?scope t session_id conv =
  match Sqlite_persistence.save_conversation ?scope t session_id conv with
  | Ok () -> ()
  | Error e ->
    Alcotest.failf "save: %s"
      (Yojson.Safe.to_string (error_category_to_yojson e))

let load_exn t session_id : conversation =
  match Sqlite_persistence.load_conversation t session_id with
  | Ok (Some c) -> c
  | Ok None -> Alcotest.failf "conversation %s not found" session_id
  | Error e ->
    Alcotest.failf "load: %s"
      (Yojson.Safe.to_string (error_category_to_yojson e))

let load_opt t session_id =
  match Sqlite_persistence.load_conversation t session_id with
  | Ok c -> c
  | Error e ->
    Alcotest.failf "load: %s"
      (Yojson.Safe.to_string (error_category_to_yojson e))

let raw_db t = Sqlite_persistence.raw_sqlite3_db t

let raw_int t sql =
  let stmt = Sqlite3.prepare (raw_db t) sql in
  let v = match Sqlite3.step stmt with
    | Sqlite3.Rc.ROW -> Sqlite3.column_int stmt 0
    | _ -> Alcotest.failf "expected one row: %s" sql
  in
  ignore (Sqlite3.finalize stmt);
  v

let raw_text t sql =
  let stmt = Sqlite3.prepare (raw_db t) sql in
  let v = match Sqlite3.step stmt with
    | Sqlite3.Rc.ROW -> Sqlite3.column_text stmt 0
    | _ -> Alcotest.failf "expected one row: %s" sql
  in
  ignore (Sqlite3.finalize stmt);
  v

(* Overwrite one stored message behind the store's back. If a later save
   preserves that row, the save did not rewrite it. *)
let tamper t ~session_id ~seq text =
  let stmt =
    Sqlite3.prepare (raw_db t)
      "UPDATE conversation_messages SET message_json = ? \
       WHERE session_id = ? AND seq = ?"
  in
  let json = Yojson.Safe.to_string (message_to_yojson (msg text)) in
  let _ = Sqlite3.bind_text stmt 1 json in
  let _ = Sqlite3.bind_text stmt 2 session_id in
  let _ = Sqlite3.bind_int stmt 3 seq in
  let rc = Sqlite3.step stmt in
  let _ = Sqlite3.finalize stmt in
  match rc with
  | Sqlite3.Rc.DONE | Sqlite3.Rc.ROW -> ()
  | rc -> Alcotest.failf "tamper failed: %s" (Sqlite3.Rc.to_string rc)

let check_texts label expected c =
  Alcotest.(check (list string)) label expected (texts c)

let role_string (r : message_role) =
  match r with
  | System -> "system"
  | User -> "user"
  | Assistant -> "assistant"
  | Tool -> "tool"

let tool_msg text : message = {
  role = Tool;
  content_blocks = [Tool_result_block {
    tool_use_id = "call-1";
    content = text;
    cache_control = None;
  }];
  tool_calls = None;
  tool_call_id = Some "call-1";
  name = Some "grep";
}

let search_exn ?scope ?session_id ?limit t query =
  match
    Sqlite_persistence.search_conversation_history
      ?scope ?session_id ?limit t query
  with
  | Ok hits -> hits
  | Error e ->
    Alcotest.failf "search: %s"
      (Yojson.Safe.to_string (error_category_to_yojson e))

let hit_keys hits =
  List.map
    (fun (h : conversation_search_hit) ->
       (h.session_id, h.seq, role_string h.message_role))
    hits

let hit_labels hits =
  List.sort compare
    (List.map
       (fun (session_id, seq, role) ->
          Printf.sprintf "%s:%d:%s" session_id seq role)
       (hit_keys hits))

let reindex_exn ?scope t =
  match Sqlite_persistence.reindex_conversation_search ?scope t with
  | Ok n -> n
  | Error e ->
    Alcotest.failf "reindex: %s"
      (Yojson.Safe.to_string (error_category_to_yojson e))

let insert_legacy_row t ~session_id ?scope messages =
  let json =
    Yojson.Safe.to_string (`List (List.map message_to_yojson messages))
  in
  let stmt =
    Sqlite3.prepare (raw_db t)
      "INSERT INTO conversations \
       (session_id, messages_json, metadata_json, updated_at, turn_count, \
        scope, storage_version, writer_epoch) \
       VALUES (?, ?, '{}', 0.0, ?, ?, 1, NULL)"
  in
  let _ = Sqlite3.bind_text stmt 1 session_id in
  let _ = Sqlite3.bind_text stmt 2 json in
  let _ = Sqlite3.bind_int stmt 3 (List.length messages) in
  let _ = match scope with
    | Some s -> Sqlite3.bind_text stmt 4 s
    | None -> Sqlite3.bind stmt 4 Sqlite3.Data.NULL
  in
  let rc = Sqlite3.step stmt in
  let _ = Sqlite3.finalize stmt in
  match rc with
  | Sqlite3.Rc.DONE | Sqlite3.Rc.ROW -> ()
  | rc -> Alcotest.failf "legacy insert: %s" (Sqlite3.Rc.to_string rc)

let () =
  Alcotest.run "sqlite conversation store" [
    "conversations", [

      Alcotest.test_case "roundtrip_and_empty" `Quick (fun () ->
        let db = tmp_db () in
        let t = open_store db in
        let a = msg "a" in
        save t "s1" (conv [a]);
        check_texts "one message" ["a"] (load_exn t "s1");
        save t "s1" (conv []);
        let empty = load_exn t "s1" in
        Alcotest.(check int) "no messages" 0 (List.length empty.messages);
        Alcotest.(check int) "metadata row exists" 1
          (raw_int t "SELECT COUNT(*) FROM conversations WHERE session_id = 's1'");
        Alcotest.(check int) "no message rows" 0
          (raw_int t "SELECT COUNT(*) FROM conversation_messages WHERE session_id = 's1'");
        Alcotest.(check bool) "v2 layout" true
          (raw_int t "SELECT storage_version FROM conversations WHERE session_id = 's1'" = 2);
        Sqlite_persistence.close t);

      Alcotest.test_case "append_writes_only_the_suffix" `Quick (fun () ->
        let db = tmp_db () in
        let t = open_store db in
        let a = msg "a" and b = msg "b" and c = msg "c" in
        save t "s1" (conv [a; b]);
        tamper t ~session_id:"s1" ~seq:0 "TAMPERED-A";
        (* Same message records, one more at the end. *)
        save t "s1" (conv [a; b; c]);
        check_texts "prefix kept, suffix appended"
          ["TAMPERED-A"; "b"; "c"] (load_exn t "s1");
        Alcotest.(check int) "three rows" 3
          (raw_int t "SELECT COUNT(*) FROM conversation_messages WHERE session_id = 's1'");
        Sqlite_persistence.close t);

      Alcotest.test_case "compaction_rewrites_from_divergence" `Quick (fun () ->
        let db = tmp_db () in
        let t = open_store db in
        let a = msg "a" and b = msg "b" and c = msg "c" in
        let summary = msg "summary" in
        save t "s1" (conv [a; b; c]);
        tamper t ~session_id:"s1" ~seq:0 "TAMPERED-A";
        tamper t ~session_id:"s1" ~seq:1 "TAMPERED-B";
        (* Compression keeps the head, replaces the middle. *)
        save t "s1" (conv [a; summary; c]);
        check_texts "prefix kept, tail rewritten"
          ["TAMPERED-A"; "summary"; "c"] (load_exn t "s1");
        Alcotest.(check int) "still three rows" 3
          (raw_int t "SELECT COUNT(*) FROM conversation_messages WHERE session_id = 's1'");
        Sqlite_persistence.close t);

      Alcotest.test_case "metadata_only_update_skips_messages" `Quick (fun () ->
        let db = tmp_db () in
        let t = open_store db in
        let a = msg "a" in
        save t "s1" (conv [a]);
        tamper t ~session_id:"s1" ~seq:0 "TAMPERED-A";
        save t "s1" (conv ~metadata:[("k", `String "v")] [a]);
        let c = load_exn t "s1" in
        check_texts "message untouched" ["TAMPERED-A"] c;
        (match List.assoc_opt "k" c.metadata with
         | Some (`String "v") -> ()
         | _ -> Alcotest.fail "metadata not updated");
        Sqlite_persistence.close t);

      Alcotest.test_case "legacy_v1_row_loads_then_migrates" `Quick (fun () ->
        let db = tmp_db () in
        let t = open_store db in
        let legacy = msg "legacy" in
        insert_legacy_row t ~session_id:"old" [legacy];
        check_texts "legacy row readable" ["legacy"] (load_exn t "old");
        Alcotest.(check int) "no message rows yet" 0
          (raw_int t "SELECT COUNT(*) FROM conversation_messages WHERE session_id = 'old'");
        (* First save upgrades the row to the v2 layout. *)
        save t "old" (conv [legacy; msg "next"]);
        Alcotest.(check int) "migrated to v2" 2
          (raw_int t "SELECT storage_version FROM conversations WHERE session_id = 'old'");
        Alcotest.(check string) "legacy blob cleared" ""
          (raw_text t "SELECT messages_json FROM conversations WHERE session_id = 'old'");
        Alcotest.(check int) "two message rows" 2
          (raw_int t "SELECT COUNT(*) FROM conversation_messages WHERE session_id = 'old'");
        check_texts "migrated content" ["legacy"; "next"] (load_exn t "old");
        Sqlite_persistence.close t);

      Alcotest.test_case "epoch_conflict_forces_full_rewrite" `Quick (fun () ->
        let db = tmp_db () in
        let t1 = open_store db in
        let t2 = open_store db in
        let a = msg "a" and b = msg "b" and c = msg "c" in
        save t1 "s1" (conv [a; b]);
        (* Another handle rewrites the same session. A stale prefix from t1
           would turn the next save into [x; c]. *)
        save t2 "s1" (conv [msg "x"]);
        save t1 "s1" (conv [a; b; c]);
        check_texts "stale prefix discarded" ["a"; "b"; "c"] (load_exn t1 "s1");
        Sqlite_persistence.close t1;
        Sqlite_persistence.close t2);

      Alcotest.test_case "most_recent_uses_v2_rows_and_scope" `Quick (fun () ->
        let db = tmp_db () in
        let t = open_store db in
        save ~scope:"A" t "s-a" (conv [msg "from-a"]);
        save ~scope:"B" t "s-b" (conv [msg "from-b"]);
        (match Sqlite_persistence.load_most_recent_conversation ~scope:"A" t with
         | Ok (Some ("s-a", c)) -> check_texts "scoped load" ["from-a"] c
         | Ok (Some (sid, _)) -> Alcotest.failf "unexpected session %s" sid
         | Ok None -> Alcotest.fail "scoped conversation missing"
         | Error e ->
           Alcotest.failf "load_most_recent: %s"
             (Yojson.Safe.to_string (error_category_to_yojson e)));
        (match Sqlite_persistence.load_conversations t 10 with
         | Ok summaries ->
           Alcotest.(check int) "two conversations" 2 (List.length summaries)
         | Error e ->
           Alcotest.failf "load_conversations: %s"
             (Yojson.Safe.to_string (error_category_to_yojson e)));
        Sqlite_persistence.close t);

      Alcotest.test_case "turn_count_is_message_count" `Quick (fun () ->
        let db = tmp_db () in
        let t = open_store db in
        save t "s1" (conv [msg "a"; msg "b"; msg "c"]);
        Alcotest.(check int) "turn_count" 3
          (raw_int t "SELECT turn_count FROM conversations WHERE session_id = 's1'");
        Sqlite_persistence.close t);

      Alcotest.test_case "shortening_a_conversation_removes_rows" `Quick (fun () ->
        let db = tmp_db () in
        let t = open_store db in
        let a = msg "a" and b = msg "b" and c = msg "c" in
        save t "s1" (conv [a; b; c]);
        save t "s1" (conv [a; b]);
        check_texts "tail dropped" ["a"; "b"] (load_exn t "s1");
        Alcotest.(check int) "two rows left" 2
          (raw_int t "SELECT COUNT(*) FROM conversation_messages WHERE session_id = 's1'");
        Alcotest.(check bool) "unknown session" true (load_opt t "nope" = None);
        Sqlite_persistence.close t);

      Alcotest.test_case "tool_result_lookup" `Quick (fun () ->
        let db = tmp_db () in
        let t = open_store db in
        save t "s1"
          (conv [msg "run the tool"; tool_msg "full grep output: needle"]);
        (match Sqlite_persistence.load_tool_result t "s1" "call-1" with
         | Ok (Some text) ->
           Alcotest.(check string) "full result"
             "full grep output: needle" text
         | Ok None -> Alcotest.fail "expected the stored tool result"
         | Error e ->
           Alcotest.failf "load_tool_result: %s"
             (Yojson.Safe.to_string (error_category_to_yojson e)));
        (match Sqlite_persistence.load_tool_result t "s1" "missing" with
         | Ok None -> ()
         | _ -> Alcotest.fail "unknown tool_call_id should be None");
        (match Sqlite_persistence.load_tool_result t "other" "call-1" with
         | Ok None -> ()
         | _ -> Alcotest.fail "another session should not see the result");
        Sqlite_persistence.close t);

      Alcotest.test_case "migrates_v3_without_tool_call_id" `Quick (fun () ->
        let db = tmp_db () in
        let raw = Sqlite3.db_open db in
        let exec sql =
          match Sqlite3.exec raw sql with
          | Sqlite3.Rc.OK -> ()
          | rc -> Alcotest.failf "raw exec (%s): %s"
                    (Sqlite3.Rc.to_string rc) sql
        in
        exec "CREATE TABLE conversation_messages (\
              message_id INTEGER PRIMARY KEY, session_id TEXT NOT NULL, \
              seq INTEGER NOT NULL, text TEXT NOT NULL DEFAULT '', \
              message_json TEXT NOT NULL, UNIQUE(session_id, seq))";
        let stmt =
          Sqlite3.prepare raw
            "INSERT INTO conversation_messages \
             (session_id, seq, text, message_json) VALUES ('s', 0, ?, ?)"
        in
        let message = tool_msg "legacy tool output" in
        let _ = Sqlite3.bind_text stmt 1 "legacy tool output" in
        let _ = Sqlite3.bind_text stmt 2
            (Yojson.Safe.to_string (message_to_yojson message)) in
        let rc = Sqlite3.step stmt in
        let _ = Sqlite3.finalize stmt in
        (match rc with
         | Sqlite3.Rc.DONE | Sqlite3.Rc.ROW -> ()
         | rc -> Alcotest.failf "insert: %s" (Sqlite3.Rc.to_string rc));
        ignore (Sqlite3.db_close raw);
        let t = open_store db in
        (match Sqlite_persistence.load_tool_result t "s" "call-1" with
         | Ok (Some text) ->
           Alcotest.(check string) "generated column lookup"
             "legacy tool output" text
         | Ok None -> Alcotest.fail "expected the legacy row to be found"
         | Error e ->
           Alcotest.failf "load_tool_result: %s"
             (Yojson.Safe.to_string (error_category_to_yojson e)));
        Sqlite_persistence.close t);

      Alcotest.test_case "migrates_previous_v2_layout" `Quick (fun () ->
        let db = tmp_db () in
        let raw = Sqlite3.db_open db in
        let exec sql =
          match Sqlite3.exec raw sql with
          | Sqlite3.Rc.OK -> ()
          | rc -> Alcotest.failf "raw exec (%s): %s"
                    (Sqlite3.Rc.to_string rc) sql
        in
        exec "CREATE TABLE conversations (\
              session_id TEXT PRIMARY KEY, messages_json TEXT NOT NULL, \
              metadata_json TEXT NOT NULL, updated_at REAL NOT NULL, \
              turn_count INTEGER NOT NULL, scope TEXT, \
              storage_version INTEGER NOT NULL DEFAULT 1, writer_epoch TEXT)";
        exec "CREATE TABLE conversation_messages (\
              session_id TEXT NOT NULL, seq INTEGER NOT NULL, \
              message_json TEXT NOT NULL, PRIMARY KEY (session_id, seq))";
        let message = msg "alpha needle" in
        let stmt =
          Sqlite3.prepare raw
            "INSERT INTO conversation_messages (session_id, seq, message_json) \
             VALUES ('v2', 0, ?)"
        in
        let _ = Sqlite3.bind_text stmt 1
            (Yojson.Safe.to_string (message_to_yojson message)) in
        let rc = Sqlite3.step stmt in
        let _ = Sqlite3.finalize stmt in
        (match rc with
         | Sqlite3.Rc.DONE | Sqlite3.Rc.ROW -> ()
         | rc -> Alcotest.failf "v2 insert: %s" (Sqlite3.Rc.to_string rc));
        exec "INSERT INTO conversations \
              (session_id, messages_json, metadata_json, updated_at, \
               turn_count, scope, storage_version, writer_epoch) \
              VALUES ('v2', '', '{}', 0.0, 1, NULL, 2, NULL)";
        ignore (Sqlite3.db_close raw);
        let t = open_store db in
        check_texts "v2 rows readable" ["alpha needle"] (load_exn t "v2");
        Alcotest.(check (list string)) "v2 rows indexed" ["v2:0:user"]
          (hit_labels (search_exn t "needle"));
        Alcotest.(check int) "message_id added" 1
          (raw_int t "SELECT COUNT(*) FROM pragma_table_info('conversation_messages') \
                      WHERE name = 'message_id'");
        Sqlite_persistence.close t);
    ];

    "search", [

      Alcotest.test_case "finds_text_and_tool_messages" `Quick (fun () ->
        let db = tmp_db () in
        let t = open_store db in
        let a = msg "alpha needle" in
        let tool = tool_msg "grep output with needle" in
        save t "s1" (conv [a; tool]);
        Alcotest.(check (list string))
          "user + tool hits" ["s1:0:user"; "s1:1:tool"]
          (hit_labels (search_exn t "needle"));
        save t "s1" (conv [a; tool; msg "gamma needle"]);
        Alcotest.(check (list string))
          "suffix appended" ["s1:0:user"; "s1:1:tool"; "s1:2:user"]
          (hit_labels (search_exn t "needle"));
        Sqlite_persistence.close t);

      Alcotest.test_case "tracks_compression" `Quick (fun () ->
        let db = tmp_db () in
        let t = open_store db in
        let a = msg "alpha" and b = msg "beta" and c = msg "gamma" in
        save t "s1" (conv [a; b; c]);
        Alcotest.(check int) "beta indexed" 1
          (List.length (search_exn t "beta"));
        let summary = msg "compressed summary" in
        save t "s1" (conv [a; summary; c]);
        Alcotest.(check int) "removed message gone" 0
          (List.length (search_exn t "beta"));
        Alcotest.(check int) "summary indexed" 1
          (List.length (search_exn t "summary"));
        Alcotest.(check int) "kept message stays" 1
          (List.length (search_exn t "gamma"));
        Sqlite_persistence.close t);

      Alcotest.test_case "tracks_shortening" `Quick (fun () ->
        let db = tmp_db () in
        let t = open_store db in
        let a = msg "alpha" and b = msg "beta" and c = msg "gamma" in
        save t "s1" (conv [a; b; c]);
        save t "s1" (conv [a; b]);
        Alcotest.(check int) "dropped tail gone" 0
          (List.length (search_exn t "gamma"));
        Alcotest.(check int) "kept prefix present" 1
          (List.length (search_exn t "beta"));
        Sqlite_persistence.close t);

      Alcotest.test_case "scope_and_session_filters" `Quick (fun () ->
        let db = tmp_db () in
        let t = open_store db in
        save ~scope:"A" t "s-a" (conv [msg "needle"]);
        save ~scope:"B" t "s-b" (conv [msg "needle"]);
        Alcotest.(check (list string)) "scope A" ["s-a:0:user"]
          (hit_labels (search_exn ~scope:"A" t "needle"));
        Alcotest.(check (list string)) "session s-b" ["s-b:0:user"]
          (hit_labels (search_exn ~session_id:"s-b" t "needle"));
        Alcotest.(check (list string)) "scope and session agree" ["s-a:0:user"]
          (hit_labels (search_exn ~scope:"A" ~session_id:"s-a" t "needle"));
        Alcotest.(check int) "scope and session disagree" 0
          (List.length (search_exn ~scope:"A" ~session_id:"s-b" t "needle"));
        Alcotest.(check int) "limit clamps" 1
          (List.length (search_exn ~limit:1 t "needle"));
        Sqlite_persistence.close t);

      Alcotest.test_case "query_is_sanitized" `Quick (fun () ->
        let db = tmp_db () in
        let t = open_store db in
        save t "s1" (conv [msg "C++ and foo:bar"]);
        List.iter (fun q -> ignore (search_exn t q))
          ["C++"; "foo:bar"; "\"unbalanced"; "OR NEAR -"; "--"];
        Alcotest.(check int) "empty query" 0
          (List.length (search_exn t "   "));
        Sqlite_persistence.close t);

      Alcotest.test_case "legacy_sessions_need_reindex" `Quick (fun () ->
        let db = tmp_db () in
        let t = open_store db in
        insert_legacy_row t ~session_id:"old" ~scope:"A" [msg "legacy needle"];
        Alcotest.(check int) "not indexed yet" 0
          (List.length (search_exn t "needle"));
        Alcotest.(check int) "one session migrated" 1
          (reindex_exn t);
        Alcotest.(check (list string)) "indexed after reindex" ["old:0:user"]
          (hit_labels (search_exn t "needle"));
        Alcotest.(check (list string)) "scope preserved" ["old:0:user"]
          (hit_labels (search_exn ~scope:"A" t "needle"));
        Alcotest.(check int) "idempotent" 0 (reindex_exn t);
        Alcotest.(check int) "storage migrated" 2
          (raw_int t "SELECT storage_version FROM conversations WHERE session_id = 'old'");
        Alcotest.(check string) "legacy blob cleared" ""
          (raw_text t "SELECT messages_json FROM conversations WHERE session_id = 'old'");
        Sqlite_persistence.close t);
    ]
  ]

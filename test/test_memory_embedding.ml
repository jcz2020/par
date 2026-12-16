let vec0_available =
  let db = Sqlite3.db_open ":memory:" in
  let r = (try Sqlite3.enable_load_extension db true with Failure _ -> false) in
  ignore (Sqlite3.db_close db);
  r

let () =
  if not vec0_available then begin
    print_endline "[SKIP] SQLite load_extension not available on this platform";
    exit 0
  end
open Par_memory

let db_path = ":memory:"

let mock_embedding dim : Memory_service.embedding_fn =
  fun texts ->
    Ok (List.map (fun _ ->
      Array.init dim (fun i -> float_of_int (i mod 10) /. 10.0)
    ) texts)

let failing_embedding : Memory_service.embedding_fn =
  fun _texts -> Error "mock embedding failure"

let vec_row_count (t : Sqlite_memory.t) =
  let stmt =
    Sqlite3.prepare t.db
      "SELECT count(*) FROM memory_entries_vec"
  in
  let count =
    match Sqlite3.step stmt with
    | Sqlite3.Rc.ROW ->
      (match Sqlite3.column stmt 0 with
       | Sqlite3.Data.INT n -> Int64.to_int n
       | _ -> 0)
    | _ -> 0
  in
  let _ = Sqlite3.finalize stmt in
  count

let meta_value (t : Sqlite_memory.t) key =
  let stmt = Sqlite3.prepare t.db
    "SELECT value FROM memory_store_meta WHERE key = ?" in
  let _ = Sqlite3.bind stmt 1 (Sqlite3.Data.TEXT key) in
  let value =
    match Sqlite3.step stmt with
    | Sqlite3.Rc.ROW ->
      (match Sqlite3.column stmt 0 with
       | Sqlite3.Data.TEXT s -> Some s
       | _ -> None)
    | _ -> None
  in
  let _ = Sqlite3.finalize stmt in
  value

let vec_table_sql (t : Sqlite_memory.t) =
  let stmt = Sqlite3.prepare t.db
    "SELECT sql FROM sqlite_master \
     WHERE type='table' AND name='memory_entries_vec'" in
  let value =
    match Sqlite3.step stmt with
    | Sqlite3.Rc.ROW -> Some (Sqlite3.column_text stmt 0)
    | _ -> None
  in
  let _ = Sqlite3.finalize stmt in
  value

let with_temp_db f =
  let path = Filename.temp_file "par_memory_embedding" ".db" in
  let remove suffix =
    try Sys.remove (path ^ suffix) with _ -> ()
  in
  remove "";
  Fun.protect ~finally:(fun () ->
    remove ""; remove "-wal"; remove "-shm") (fun () -> f path)

let test_add_with_embedding_inserts_vec () =
  let embed_fn = mock_embedding 1536 in
  match Sqlite_memory.create ~embedding_fn:embed_fn db_path with
  | Error e -> Alcotest.failf "create: %s" (Memory_error.to_string e)
  | Ok t ->
    let _ = Sqlite_memory.add t ~content:"OCaml is a great language"
          ~scope:"proj" () in
    let count = vec_row_count t in
    Alcotest.(check int) "vec0 has 1 embedding" 1 count;
    Sqlite_memory.close t

let test_add_without_embedding_skips_vec () =
  match Sqlite_memory.create db_path with
  | Error e -> Alcotest.failf "create: %s" (Memory_error.to_string e)
  | Ok t ->
    let _ = Sqlite_memory.add t ~content:"OCaml is a great language"
          ~scope:"proj" () in
    let count = vec_row_count t in
    Alcotest.(check int) "vec0 stays empty" 0 count;
    Sqlite_memory.close t

let test_embedding_failure_graceful () =
  match Sqlite_memory.create ~embedding_fn:failing_embedding db_path with
  | Error e -> Alcotest.failf "create: %s" (Memory_error.to_string e)
  | Ok t ->
    (match Sqlite_memory.add t ~content:"test graceful failure" ~scope:"proj" () with
     | Error e -> Alcotest.failf "add should succeed despite embedding failure: %s"
                    (Memory_error.to_string e)
     | Ok m ->
       Alcotest.(check string) "content preserved" "test graceful failure" m.content);
    let count = vec_row_count t in
    Alcotest.(check int) "vec0 empty after failed embed" 0 count;
    Sqlite_memory.close t

let test_keyword_only_without_embedding () =
  match Sqlite_memory.create db_path with
  | Error e -> Alcotest.failf "create: %s" (Memory_error.to_string e)
  | Ok t ->
    let _ = Sqlite_memory.add t ~content:"OCaml is statically typed"
          ~scope:"proj" () in
    (match Sqlite_memory.search t ~mode:Keyword_only ~scope:"proj" "OCaml" with
     | Error e -> Alcotest.failf "search: %s" (Memory_error.to_string e)
     | Ok results ->
       Alcotest.(check int) "found 1" 1 (List.length results));
    Sqlite_memory.close t

let test_vector_only_requires_embedding () =
  match Sqlite_memory.create db_path with
  | Error e -> Alcotest.failf "create: %s" (Memory_error.to_string e)
  | Ok t ->
    (match Sqlite_memory.search t ~mode:Vector_only "query" with
     | Error Memory_error.Embedding_unavailable -> ()
     | Error e -> Alcotest.failf "wrong error: %s" (Memory_error.to_string e)
     | Ok _ -> Alcotest.fail "should have failed without embedding");
    Sqlite_memory.close t

let test_auto_hybrid_when_embedding_available () =
  let embed_fn = mock_embedding 1536 in
  match Sqlite_memory.create ~embedding_fn:embed_fn db_path with
  | Error e -> Alcotest.failf "create: %s" (Memory_error.to_string e)
  | Ok t ->
    let _ = Sqlite_memory.add t ~content:"OCaml is a great language"
          ~scope:"proj" () in
    (match Sqlite_memory.search t ~scope:"proj" "OCaml" with
     | Error e -> Alcotest.failf "search auto: %s" (Memory_error.to_string e)
     | Ok results ->
       Alcotest.(check bool) "found results" true (List.length results > 0));
    Sqlite_memory.close t

let test_auto_keyword_only_when_no_embedding () =
  match Sqlite_memory.create db_path with
  | Error e -> Alcotest.failf "create: %s" (Memory_error.to_string e)
  | Ok t ->
    let _ = Sqlite_memory.add t ~content:"OCaml is a great language"
          ~scope:"proj" () in
    (match Sqlite_memory.search t ~scope:"proj" "OCaml" with
     | Error e -> Alcotest.failf "search auto: %s" (Memory_error.to_string e)
     | Ok results ->
       Alcotest.(check int) "found 1" 1 (List.length results));
    Sqlite_memory.close t

let test_hybrid_fallback_to_fts_on_embed_error () =
  match Sqlite_memory.create ~embedding_fn:failing_embedding db_path with
  | Error e -> Alcotest.failf "create: %s" (Memory_error.to_string e)
  | Ok t ->
    let _ = Sqlite_memory.add t ~content:"OCaml is statically typed"
          ~scope:"proj" () in
    (match Sqlite_memory.search t ~mode:Hybrid ~scope:"proj" "OCaml" with
     | Error e -> Alcotest.failf "hybrid fallback: %s" (Memory_error.to_string e)
     | Ok results ->
       Alcotest.(check int) "found via fts fallback" 1 (List.length results));
    Sqlite_memory.close t

let test_make_service_with_embedding () =
  let embed_fn = mock_embedding 1536 in
  match Sqlite_memory.make_service ~embedding_fn:embed_fn db_path with
  | Error e -> Alcotest.failf "make_service: %s" (Memory_error.to_string e)
  | Ok svc ->
    let _ = svc.Memory_service.add_fn ~content:"test embedding via service"
          ~scope:"proj" () in
    (match svc.Memory_service.search_fn ~scope:"proj" "embedding" with
     | Error e -> Alcotest.failf "search: %s" (Memory_error.to_string e)
     | Ok results ->
       Alcotest.(check bool) "found via service" true (List.length results > 0));
    svc.Memory_service.close_fn ()

let test_embedding_field_present () =
  let embed_fn = mock_embedding 768 in
  match Sqlite_memory.create ~dimension:768 ~embedding_fn:embed_fn db_path with
  | Error e -> Alcotest.failf "create: %s" (Memory_error.to_string e)
  | Ok t ->
    Alcotest.(check bool) "embedding is Some" true
      (Option.is_some t.Sqlite_memory.embedding);
    Sqlite_memory.close t

let test_no_embedding_field_when_absent () =
  match Sqlite_memory.create db_path with
  | Error e -> Alcotest.failf "create: %s" (Memory_error.to_string e)
  | Ok t ->
    Alcotest.(check bool) "embedding is None" true
      (Option.is_none t.Sqlite_memory.embedding);
    Sqlite_memory.close t

let test_embedding_identity_persists_and_mismatch_requires_rebuild () =
  with_temp_db @@ fun path ->
  (match
     Sqlite_memory.create ~dimension:4 ~embedding_model:"model-a"
       ~embedding_fn:(mock_embedding 4) path
   with
   | Error e -> Alcotest.failf "initial create: %s" (Memory_error.to_string e)
   | Ok t ->
     ignore (Sqlite_memory.add t ~content:"alpha" ~scope:"proj" ());
     Alcotest.(check (option string)) "model persisted" (Some "model-a")
       (meta_value t "embedding_model");
     Alcotest.(check (option string)) "dimension persisted" (Some "4")
       (meta_value t "embedding_dimension");
     Sqlite_memory.close t);
  (match
     Sqlite_memory.create ~dimension:4 ~embedding_model:"model-b"
       ~embedding_fn:(mock_embedding 4) path
   with
   | Ok t ->
     Sqlite_memory.close t;
     Alcotest.fail "model change without rebuild should fail"
   | Error (Memory_error.Database_error msg) ->
     Alcotest.(check bool) "names mismatch and rebuild path" true
       (String.contains msg 'm'
        && (try
              ignore (Str.search_forward (Str.regexp_string "rebuild_embeddings") msg 0);
              true
            with Not_found -> false))
   | Error e ->
     Alcotest.failf "unexpected error: %s" (Memory_error.to_string e));
  (match
     Sqlite_memory.create ~dimension:4 ~embedding_model:"model-b"
       ~rebuild_embeddings:true ~embedding_fn:(mock_embedding 4) path
   with
   | Error e ->
     Alcotest.failf "rebuild create: %s" (Memory_error.to_string e)
   | Ok t ->
     Alcotest.(check (option string)) "new model persisted" (Some "model-b")
       (meta_value t "embedding_model");
     Alcotest.(check int) "vector rebuilt" 1 (vec_row_count t);
     Sqlite_memory.close t)

let test_dimension_change_requires_rebuild () =
  with_temp_db @@ fun path ->
  (match
     Sqlite_memory.create ~dimension:4 ~embedding_model:"model-a"
       ~embedding_fn:(mock_embedding 4) path
   with
   | Error e -> Alcotest.failf "initial create: %s" (Memory_error.to_string e)
   | Ok t ->
     ignore (Sqlite_memory.add t ~content:"alpha" ~scope:"proj" ());
     Sqlite_memory.close t);
  (match
     Sqlite_memory.create ~dimension:2 ~embedding_model:"model-a"
       ~embedding_fn:(mock_embedding 2) path
   with
   | Ok t ->
     Sqlite_memory.close t;
     Alcotest.fail "dimension change without rebuild should fail"
   | Error (Memory_error.Database_error _) -> ()
   | Error e ->
     Alcotest.failf "unexpected error: %s" (Memory_error.to_string e));
  (match
     Sqlite_memory.create ~dimension:2 ~embedding_model:"model-a"
       ~rebuild_embeddings:true ~embedding_fn:(mock_embedding 2) path
   with
   | Error e ->
     Alcotest.failf "dimension rebuild: %s" (Memory_error.to_string e)
   | Ok t ->
     let sql = Option.value (vec_table_sql t) ~default:"" in
     Alcotest.(check bool) "vec table uses new dimension" true
       (try
          ignore (Str.search_forward (Str.regexp_string "float[2]") sql 0);
          true
        with Not_found -> false);
     Alcotest.(check (option string)) "new dimension persisted" (Some "2")
       (meta_value t "embedding_dimension");
     Alcotest.(check int) "one row re-embedded" 1 (vec_row_count t);
     Sqlite_memory.close t)

let test_infers_dimension_for_empty_store () =
  with_temp_db @@ fun path ->
  match
    Sqlite_memory.create ~embedding_model:"local-model"
      ~infer_dimension:true ~embedding_fn:(mock_embedding 3) path
  with
  | Error e -> Alcotest.failf "create: %s" (Memory_error.to_string e)
  | Ok t ->
    ignore (Sqlite_memory.add t ~content:"alpha" ~scope:"proj" ());
    Alcotest.(check int) "inferred dimension" 3 t.dimension;
    Alcotest.(check (option string)) "inferred dimension persisted" (Some "3")
      (meta_value t "embedding_dimension");
    Alcotest.(check int) "vector stored" 1 (vec_row_count t);
    Sqlite_memory.close t

let test_explicit_rebuild_embeddings () =
  match
    Sqlite_memory.create ~dimension:3 ~embedding_model:"model-a"
      ~embedding_fn:(mock_embedding 3) db_path
  with
  | Error e -> Alcotest.failf "create: %s" (Memory_error.to_string e)
  | Ok t ->
    ignore (Sqlite_memory.add t ~content:"alpha" ~scope:"proj" ());
    ignore (Sqlite_memory.add t ~content:"beta" ~scope:"proj" ());
    (match Sqlite_memory.rebuild_embeddings t with
     | Error e -> Alcotest.failf "rebuild: %s" (Memory_error.to_string e)
     | Ok count ->
       Alcotest.(check int) "two rows rebuilt" 2 count;
       Alcotest.(check int) "two vectors present" 2 (vec_row_count t));
    Sqlite_memory.close t

let () =
  Eio_main.run (fun _env ->
    Alcotest.run "memory_embedding" [
      ("vec_insert", [
         Alcotest.test_case "add with embedding inserts vec" `Quick
           test_add_with_embedding_inserts_vec;
         Alcotest.test_case "add without embedding skips vec" `Quick
           test_add_without_embedding_skips_vec;
         Alcotest.test_case "embedding failure is graceful" `Quick
           test_embedding_failure_graceful;
       ]);
      ("search_mode", [
         Alcotest.test_case "keyword_only works without embedding" `Quick
           test_keyword_only_without_embedding;
         Alcotest.test_case "vector_only requires embedding" `Quick
           test_vector_only_requires_embedding;
         Alcotest.test_case "auto picks hybrid when available" `Quick
           test_auto_hybrid_when_embedding_available;
         Alcotest.test_case "auto picks keyword when unavailable" `Quick
           test_auto_keyword_only_when_no_embedding;
         Alcotest.test_case "hybrid falls back to fts on embed error" `Quick
           test_hybrid_fallback_to_fts_on_embed_error;
       ]);
      ("service", [
         Alcotest.test_case "make_service with embedding" `Quick
           test_make_service_with_embedding;
       ]);
      ("record", [
         Alcotest.test_case "embedding field present" `Quick
           test_embedding_field_present;
         Alcotest.test_case "embedding field absent" `Quick
           test_no_embedding_field_when_absent;
       ]);
      ("identity_and_migration", [
         Alcotest.test_case "model identity persists; mismatch requires rebuild" `Quick
           test_embedding_identity_persists_and_mismatch_requires_rebuild;
         Alcotest.test_case "dimension change requires rebuild" `Quick
           test_dimension_change_requires_rebuild;
         Alcotest.test_case "infer dimension for empty store" `Quick
           test_infers_dimension_for_empty_store;
         Alcotest.test_case "explicit rebuild re-embeds all rows" `Quick
           test_explicit_rebuild_embeddings;
      ]);
    ])

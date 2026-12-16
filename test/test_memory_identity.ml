open Par_memory

let with_temp_db f =
  let path = Filename.temp_file "par_memory_identity" ".db" in
  let remove suffix =
    try Sys.remove (path ^ suffix) with _ -> ()
  in
  remove "";
  Fun.protect
    ~finally:(fun () ->
      remove ""; remove "-wal"; remove "-shm")
    (fun () -> f path)

let raw_exec path sql =
  let db = Sqlite3.db_open path in
  let rc = Sqlite3.exec db sql in
  ignore (Sqlite3.db_close db);
  Alcotest.(check string) "raw sql succeeds" "OK" (Sqlite3.Rc.to_string rc)

let meta_value db_path key =
  let db = Sqlite3.db_open db_path in
  let stmt = Sqlite3.prepare db
    "SELECT value FROM memory_store_meta WHERE key = ?" in
  let _ = Sqlite3.bind stmt 1 (Sqlite3.Data.TEXT key) in
  let value =
    match Sqlite3.step stmt with
    | Sqlite3.Rc.ROW -> Some (Sqlite3.column_text stmt 0)
    | _ -> None
  in
  let _ = Sqlite3.finalize stmt in
  ignore (Sqlite3.db_close db);
  value

let table_exists db_path name =
  let db = Sqlite3.db_open db_path in
  let stmt = Sqlite3.prepare db
    "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?" in
  let _ = Sqlite3.bind stmt 1 (Sqlite3.Data.TEXT name) in
  let found = Sqlite3.step stmt = Sqlite3.Rc.ROW in
  let _ = Sqlite3.finalize stmt in
  ignore (Sqlite3.db_close db);
  found

let test_identity_is_persisted_without_vec_extension () =
  with_temp_db @@ fun path ->
  (match
     Sqlite_memory.create ~dimension:4 ~embedding_model:"model-a" path
   with
   | Error e -> Alcotest.failf "create failed: %s" (Memory_error.to_string e)
   | Ok t -> Sqlite_memory.close t);
  Alcotest.(check (option string)) "model" (Some "model-a")
    (meta_value path "embedding_model");
  Alcotest.(check (option string)) "dimension" (Some "4")
    (meta_value path "embedding_dimension")

let test_mismatch_fails_before_vector_operations () =
  with_temp_db @@ fun path ->
  (match
     Sqlite_memory.create ~dimension:4 ~embedding_model:"model-a" path
   with
   | Error e -> Alcotest.failf "create failed: %s" (Memory_error.to_string e)
   | Ok t -> Sqlite_memory.close t);
  if table_exists path "memory_entries_vec" then begin
    (* On hosts with vec0, create a real vector through the public API. *)
    let embed texts =
      Ok (List.map (fun _ -> [|0.1; 0.2; 0.3; 0.4|]) texts)
    in
    match
      Sqlite_memory.create ~dimension:4 ~embedding_model:"model-a"
        ~embedding_fn:embed path
    with
    | Error e ->
      Alcotest.failf "reopen for vector seed: %s" (Memory_error.to_string e)
    | Ok t ->
      ignore (Sqlite_memory.add t ~content:"seed" ~scope:"test" ());
      Sqlite_memory.close t
  end else
    (* An ordinary table with the vec table name and a float[4] marker lets
       this portable test exercise identity checks even when the host SQLite
       omits extension loading. *)
    raw_exec path
      "CREATE TABLE memory_entries_vec (\
         rowid INTEGER PRIMARY KEY,\
         embedding BLOB,\
         ddl_marker TEXT NOT NULL DEFAULT 'float[4]');\
       INSERT INTO memory_entries_vec(rowid, embedding) VALUES (1, x'00');";
  (match
     Sqlite_memory.create ~dimension:4 ~embedding_model:"model-b" path
   with
   | Ok t ->
     Sqlite_memory.close t;
     Alcotest.fail "model mismatch should fail"
   | Error (Memory_error.Database_error msg) ->
     Alcotest.(check bool) "error gives migration action" true
       (try
          ignore
            (Str.search_forward
               (Str.regexp_string "rebuild_embeddings") msg 0);
          true
        with Not_found -> false)
   | Error e ->
     Alcotest.failf "unexpected error: %s" (Memory_error.to_string e));
  (match
     Sqlite_memory.create ~dimension:3 ~embedding_model:"model-a" path
   with
   | Ok t ->
     Sqlite_memory.close t;
     Alcotest.fail "dimension mismatch should fail"
   | Error (Memory_error.Database_error msg) ->
     Alcotest.(check bool) "names requested dimension" true
       (try
          ignore
            (Str.search_forward
               (Str.regexp_string "requested model=model-a, dimension=3") msg 0);
          true
        with Not_found -> false)
   | Error e ->
     Alcotest.failf "unexpected error: %s" (Memory_error.to_string e))

let () =
  Alcotest.run "sqlite_memory_identity" [
    ("identity", [
       Alcotest.test_case "persists model and dimension without vec extension"
         `Quick test_identity_is_persisted_without_vec_extension;
       Alcotest.test_case "model/dimension mismatch fails with rebuild guidance"
         `Quick test_mismatch_fails_before_vector_operations;
     ]);
  ]

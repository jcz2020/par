open Memory_error
open Memory_object

type t = {
  db : Sqlite3.db;
  mutex : Eio.Mutex.t;
  mutable dimension : int;
  mutable infer_dimension : bool;
  embedding_model : string option;
  embedding : Memory_service.embedding_fn option;
}

let exec_sql db sql =
  match Sqlite3.exec db sql with
  | Sqlite3.Rc.OK -> Ok ()
  | rc ->
    Error (Database_error
             (Printf.sprintf "%s: %s"
                (Sqlite3.Rc.to_string rc) (Sqlite3.errmsg db)))

let check_fts5 db =
  match exec_sql db "CREATE VIRTUAL TABLE IF NOT EXISTS _fts5_check USING fts5(x);" with
  | Ok () ->
    ignore (exec_sql db "DROP TABLE IF EXISTS _fts5_check;");
    Ok ()
  | Error _ -> Error (FTS5_unavailable "this SQLite build lacks FTS5 support")

let resolve_vec_extension_path () =
  (match Sys.getenv_opt "PAR_VEC_EXTENSION_PATH" with
   | Some p when Sys.file_exists p -> Some p
   | _ -> None)
  |> function
  | Some p -> Some p
  | None ->
  let so_name =
    if Sys.os_type = "Win32" then "vec0.dll"
    else if Sys.file_exists "/System/Library" then "vec0.dylib"
    else "vec0.so"
  in
  let exe_dir = Filename.dirname Sys.executable_name in
  let cwd = Sys.getcwd () in
  let candidates = [
    Filename.concat exe_dir so_name;
    Filename.concat exe_dir ("../lib/ffi/" ^ so_name);
    Filename.concat "/usr/local/lib/par" so_name;
    Filename.concat "/usr/local/share/par" so_name;
    Filename.concat cwd ("vendor/sqlite-vec/linux-x86_64/" ^ so_name);
    Filename.concat cwd ("vendor/sqlite-vec/macos-aarch64/" ^ so_name);
    Filename.concat cwd ("vendor/sqlite-vec/windows-x86_64/" ^ so_name);
    Filename.concat cwd ("../vendor/sqlite-vec/linux-x86_64/" ^ so_name);
    Filename.concat cwd ("../vendor/sqlite-vec/macos-aarch64/" ^ so_name);
    Filename.concat cwd ("../vendor/sqlite-vec/windows-x86_64/" ^ so_name);
    Filename.concat cwd ("../../vendor/sqlite-vec/linux-x86_64/" ^ so_name);
    Filename.concat cwd ("../../vendor/sqlite-vec/macos-aarch64/" ^ so_name);
    Filename.concat cwd ("../../vendor/sqlite-vec/windows-x86_64/" ^ so_name);
  ] in
  List.find_opt Sys.file_exists candidates

let load_vec_extension db =
  match resolve_vec_extension_path () with
  | None -> Error (Database_error "vec0 extension not found in known locations")
  | Some path ->
    try
      if not (Sqlite3.enable_load_extension db true) then
        Error (Database_error "enable_load_extension returned false \
                               — SQLITE_OMIT_LOAD_EXTENSION")
      else
        let rc =
          Sqlite3.exec db (Printf.sprintf "SELECT load_extension('%s');" path)
        in
        let _ = Sqlite3.enable_load_extension db false in
        if rc <> Sqlite3.Rc.OK then
          Error (Database_error
                   (Printf.sprintf "load_extension failed: %s" (Sqlite3.errmsg db)))
        else Ok ()
    with Failure _ ->
      Error (Database_error "enable_load_extension not supported on this SQLite build")

let vec_table_sql dimension =
  Printf.sprintf
    "CREATE VIRTUAL TABLE IF NOT EXISTS memory_entries_vec USING vec0(\
     \n  embedding float[%d] distance_metric=cosine)"
    dimension

let create_vec_triggers db =
  let stmts = [
    {|CREATE TRIGGER IF NOT EXISTS memory_entries_vec_ad
      AFTER DELETE ON memory_entries BEGIN
        DELETE FROM memory_entries_vec WHERE rowid = OLD.id;
      END|};
    {|CREATE TRIGGER IF NOT EXISTS memory_entries_vec_au
      AFTER UPDATE OF content ON memory_entries BEGIN
        DELETE FROM memory_entries_vec WHERE rowid = OLD.id;
      END|};
  ] in
  List.find_map (fun sql ->
    match exec_sql db sql with
    | Ok () -> None
    | Error e -> Some (Error e)
  ) stmts
  |> Option.value ~default:(Ok ())

let create_vec_table db dimension =
  match exec_sql db (vec_table_sql dimension) with
  | Ok () -> create_vec_triggers db
  | Error e -> Error e

let table_exists db name =
  try
    let stmt = Sqlite3.prepare db
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?" in
    let _ = Sqlite3.bind stmt 1 (Sqlite3.Data.TEXT name) in
    let found = Sqlite3.step stmt = Sqlite3.Rc.ROW in
    let _ = Sqlite3.finalize stmt in
    found
  with _ -> false

let vec_table_dimension db =
  try
    let stmt = Sqlite3.prepare db
      "SELECT sql FROM sqlite_master \
       WHERE type='table' AND name='memory_entries_vec'" in
    let sql =
      match Sqlite3.step stmt with
      | Sqlite3.Rc.ROW -> Some (Sqlite3.column_text stmt 0)
      | _ -> None
    in
    let _ = Sqlite3.finalize stmt in
    match sql with
    | None -> None
    | Some sql ->
      let re = Str.regexp "float\\[\\([0-9]+\\)\\]" in
      if Str.string_match re sql 0 then
        int_of_string_opt (Str.matched_group 1 sql)
      else None
  with _ -> None

let vec_row_count db =
  try
    let stmt = Sqlite3.prepare db
      "SELECT count(*) FROM memory_entries_vec" in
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
  with _ -> 1

let meta_get db key =
  try
    let stmt = Sqlite3.prepare db
      "SELECT value FROM memory_store_meta WHERE key = ?" in
    let _ = Sqlite3.bind stmt 1 (Sqlite3.Data.TEXT key) in
    let value =
      match Sqlite3.step stmt with
      | Sqlite3.Rc.ROW -> Some (Sqlite3.column_text stmt 0)
      | _ -> None
    in
    let _ = Sqlite3.finalize stmt in
    value
  with _ -> None

let meta_set db key value =
  let stmt = Sqlite3.prepare db
    "INSERT OR REPLACE INTO memory_store_meta(key, value) VALUES (?, ?)" in
  let _ = Sqlite3.bind stmt 1 (Sqlite3.Data.TEXT key) in
  let _ = Sqlite3.bind stmt 2 (Sqlite3.Data.TEXT value) in
  let rc = Sqlite3.step stmt in
  let _ = Sqlite3.finalize stmt in
  match rc with
  | Sqlite3.Rc.DONE -> Ok ()
  | _ -> Error (Database_error (Sqlite3.Rc.to_string rc))

let meta_get_dimension db =
  match meta_get db "embedding_dimension" with
  | Some value -> int_of_string_opt value
  | None -> None

let meta_get_model db =
  match meta_get db "embedding_model" with
  | Some "" | None -> None
  | Some model -> Some model

let persist_embedding_meta db ~dimension ~embedding_model =
  match meta_set db "embedding_dimension" (string_of_int dimension) with
  | Error _ as e -> e
  | Ok () ->
    meta_set db "embedding_model"
      (Option.value embedding_model ~default:"")

let init_base_schema db =
  let _ = exec_sql db "BEGIN" in
  let stmts = [
    "CREATE TABLE IF NOT EXISTS memory_entries (\
       id            INTEGER PRIMARY KEY AUTOINCREMENT,\
       ext_id        TEXT NOT NULL UNIQUE,\
       content       TEXT NOT NULL,\
       summary       TEXT,\
       scope         TEXT,\
       metadata      TEXT NOT NULL DEFAULT '{}',\
       categories    TEXT NOT NULL DEFAULT '[]',\
       created_at    REAL NOT NULL,\
       updated_at    REAL NOT NULL,\
       last_used_at  REAL,\
       usage_count   INTEGER NOT NULL DEFAULT 0,\
       source        TEXT NOT NULL DEFAULT ''\
     )";
    "CREATE TABLE IF NOT EXISTS memory_store_meta (\
       key   TEXT PRIMARY KEY,\
       value TEXT NOT NULL\
     )";
    "CREATE INDEX IF NOT EXISTS idx_memory_scope \
       ON memory_entries(scope, updated_at DESC)";
    "CREATE INDEX IF NOT EXISTS idx_memory_ext_id \
       ON memory_entries(ext_id)";
    "CREATE VIRTUAL TABLE IF NOT EXISTS memory_entries_fts USING fts5(\
       content, summary, scope,\
       content='memory_entries', content_rowid='id',\
       tokenize='porter unicode61'\
     )";
    {|CREATE TRIGGER IF NOT EXISTS memory_ai AFTER INSERT ON memory_entries BEGIN
        INSERT INTO memory_entries_fts(rowid, content, summary, scope)
        VALUES (new.id, new.content, new.summary, new.scope);
     END|};
    {|CREATE TRIGGER IF NOT EXISTS memory_ad AFTER DELETE ON memory_entries BEGIN
        INSERT INTO memory_entries_fts(memory_entries_fts, rowid, content, summary, scope)
        VALUES ('delete', old.id, old.content, old.summary, old.scope);
     END|};
    {|CREATE TRIGGER IF NOT EXISTS memory_au AFTER UPDATE ON memory_entries BEGIN
        INSERT INTO memory_entries_fts(memory_entries_fts, rowid, content, summary, scope)
        VALUES ('delete', old.id, old.content, old.summary, old.scope);
        INSERT INTO memory_entries_fts(rowid, content, summary, scope)
        VALUES (new.id, new.content, new.summary, new.scope);
     END|};
   ] in
  let result = match List.find_map (fun sql ->
    match exec_sql db sql with
    | Ok () -> None
    | Error e -> Some (Error e)
  ) stmts with
  | Some e -> e
  | None -> Ok ()
  in
  (match result with
   | Ok () -> ignore (exec_sql db "COMMIT")
   | Error _ -> ignore (exec_sql db "ROLLBACK"));
  result

let generate_id () =
  Uuidm.to_string (Uuidm.v4_gen (Random.State.make_self_init ()) ())

let float_array_to_blob (arr : float array) : string =
  let len = Array.length arr in
  let buf = Bytes.create (len * 4) in
  Array.iteri (fun i f ->
    let bits = Int32.bits_of_float f in
    Bytes.set_int32_le buf (i * 4) bits
  ) arr;
  Bytes.to_string buf

let recreate_vec_table db dimension =
  match exec_sql db "DROP TABLE IF EXISTS memory_entries_vec" with
  | Error _ as e -> e
  | Ok () -> create_vec_table db dimension

let recreate_vec_table_atomic db ~dimension ~embedding_model =
  match exec_sql db "BEGIN IMMEDIATE" with
  | Error _ as e -> e
  | Ok () ->
    let result =
      match recreate_vec_table db dimension with
      | Error _ as e -> e
      | Ok () ->
        persist_embedding_meta db ~dimension ~embedding_model
    in
    (match result with
     | Ok () ->
       exec_sql db "COMMIT"
     | Error _ as e ->
       ignore (exec_sql db "ROLLBACK");
       e)

let insert_vector_blob db ~rowid vec =
  let blob = float_array_to_blob vec in
  let stmt = Sqlite3.prepare db
    "INSERT OR IGNORE INTO memory_entries_vec(rowid, embedding) VALUES (?, ?)" in
  let _ = Sqlite3.bind stmt 1 (Sqlite3.Data.INT (Int64.of_int rowid)) in
  let _ = Sqlite3.bind stmt 2 (Sqlite3.Data.BLOB blob) in
  let rc = Sqlite3.step stmt in
  let _ = Sqlite3.finalize stmt in
  match rc with
  | Sqlite3.Rc.DONE -> ()
  | _ -> raise (Sqlite3.Error (Sqlite3.Rc.to_string rc))

let infer_dimension_if_empty t new_dimension =
  if not t.infer_dimension || new_dimension <= 0
     || vec_row_count t.db <> 0 then
    false
  else if Result.is_error (exec_sql t.db "BEGIN IMMEDIATE") then
    false
  else begin
    let result =
      match recreate_vec_table t.db new_dimension with
      | Error _ as e -> e
      | Ok () ->
        persist_embedding_meta t.db
          ~dimension:new_dimension
          ~embedding_model:t.embedding_model
    in
    match result with
    | Ok () ->
      ignore (exec_sql t.db "COMMIT");
      t.dimension <- new_dimension;
      t.infer_dimension <- false;
      true
    | Error _ ->
      ignore (exec_sql t.db "ROLLBACK");
      false
  end

let insert_embedding t ~rowid ~content =
  match t.embedding with
  | None -> ()
  | Some embedding_fn ->
  match embedding_fn [content] with
  | Error e ->
    Logs.warn (fun m -> m "Sqlite_memory: embedding generation failed: %s" e)
  | Ok vectors ->
    match vectors with
    | [] -> ()
    | vec :: _ ->
      if Array.length vec = 0 then ()
      else if Array.length vec <> t.dimension
              && not (infer_dimension_if_empty t (Array.length vec)) then
        Logs.warn (fun m ->
          m "Sqlite_memory: embedding dimension mismatch \
             (expected %d, got %d), skipping"
            t.dimension (Array.length vec))
      else
        insert_vector_blob t.db ~rowid vec

let select_cols =
  "ext_id, content, summary, scope, metadata, categories, \
    created_at, updated_at, last_used_at, usage_count, source"

let select_cols_qualified =
  "me.ext_id, me.content, me.summary, me.scope, me.metadata, me.categories, \
    me.created_at, me.updated_at, me.last_used_at, me.usage_count, me.source"

let row_to_memory (stmt : Sqlite3.stmt) : memory_object =
  (* sqlite3 5.3.x has no column_is_null. Keep the typed readers for
     non-NULL values so SQLite still performs the same conversions. *)
  let optional_column read index =
    match Sqlite3.column stmt index with
    | Sqlite3.Data.NULL -> None
    | _ -> Some (read stmt index)
  in
  let ext_id = Sqlite3.column_text stmt 0 in
  let content = Sqlite3.column_text stmt 1 in
  let summary = optional_column Sqlite3.column_text 2 in
  let scope = optional_column Sqlite3.column_text 3 in
  let metadata_json = Sqlite3.column_text stmt 4 in
  let categories_json = Sqlite3.column_text stmt 5 in
  let created_at = Sqlite3.column_double stmt 6 in
  let updated_at = Sqlite3.column_double stmt 7 in
  let last_used_at = optional_column Sqlite3.column_double 8 in
  let usage_count = Sqlite3.column_int stmt 9 in
  let source = Sqlite3.column_text stmt 10 in
  let metadata =
    match Yojson.Safe.from_string metadata_json with
    | `Assoc xs -> xs
    | _ -> []
    | exception _ -> []
  in
  let categories =
    match Yojson.Safe.from_string categories_json with
    | `List xs -> List.filter_map (function `String s -> Some s | _ -> None) xs
    | _ -> []
    | exception _ -> []
  in
  { id = ext_id; content; summary; scope; metadata; categories;
    created_at; updated_at; last_used_at; usage_count; source; }

let collect_rows db sql bind_fn =
  let stmt = Sqlite3.prepare db sql in
  let () = bind_fn stmt in
  let results = ref [] in
  let rec loop () =
    match Sqlite3.step stmt with
    | Sqlite3.Rc.ROW ->
      results := row_to_memory stmt :: !results;
      loop ()
    | Sqlite3.Rc.DONE -> ()
    | rc -> raise (Sqlite3.Error (Sqlite3.Rc.to_string rc))
  in
  loop ();
  let _ = Sqlite3.finalize stmt in
  List.rev !results

let wrap_db_error f =
  try Ok (f ())
  with
  | Sqlite3.Error msg -> Error (Database_error msg)
  | Sqlite3.SqliteError msg -> Error (Database_error msg)

let load_embedding_rows db =
  let stmt = Sqlite3.prepare db
    "SELECT id, content FROM memory_entries ORDER BY id" in
  let rec loop acc =
    match Sqlite3.step stmt with
    | Sqlite3.Rc.ROW ->
      let rowid =
        match Sqlite3.column stmt 0 with
        | Sqlite3.Data.INT n -> Int64.to_int n
        | _ -> 0
      in
      let content = Sqlite3.column_text stmt 1 in
      loop ((rowid, content) :: acc)
    | Sqlite3.Rc.DONE -> List.rev acc
    | rc -> raise (Sqlite3.Error (Sqlite3.Rc.to_string rc))
  in
  Fun.protect ~finally:(fun () -> ignore (Sqlite3.finalize stmt)) (fun () ->
    loop [])

let split_chunks size rows =
  let rec go acc current count = function
    | [] ->
      let acc = if current = [] then acc else List.rev current :: acc in
      List.rev acc
    | row :: rest when count = size ->
      go (List.rev current :: acc) [row] 1 rest
    | row :: rest ->
      go acc (row :: current) (count + 1) rest
  in
  go [] [] 0 rows

let embed_rows embed_fn rows =
  let texts = List.map snd rows in
  match embed_fn texts with
  | Error msg ->
    Error (Database_error ("embedding rebuild failed: " ^ msg))
  | Ok vectors ->
    if List.length vectors <> List.length rows then
      Error
        (Database_error
           (Printf.sprintf
              "embedding rebuild returned %d vectors for %d rows"
              (List.length vectors) (List.length rows)))
    else
      match vectors with
      | [] ->
        Error (Database_error "embedding rebuild returned no vectors")
      | first :: _ ->
        let dimension = Array.length first in
        if dimension <= 0 then
          Error (Database_error "embedding rebuild returned an empty vector")
        else if List.exists
                  (fun vector -> Array.length vector <> dimension) vectors then
          Error
            (Database_error
               "embedding rebuild returned vectors with inconsistent dimensions")
        else
          Ok
            (dimension,
             List.map2 (fun (rowid, _) vector -> rowid, vector) rows vectors)

let rebuild_embeddings_internal t =
  let rows =
    try Ok (load_embedding_rows t.db)
    with
    | Sqlite3.Error msg -> Error (Database_error msg)
    | Sqlite3.SqliteError msg -> Error (Database_error msg)
  in
  match rows with
  | Error _ as e -> e
  | Ok [] ->
    (match exec_sql t.db "BEGIN IMMEDIATE" with
     | Error _ as e -> e
     | Ok () ->
       let result =
         match recreate_vec_table t.db t.dimension with
         | Error _ as e -> e
         | Ok () ->
           persist_embedding_meta t.db
             ~dimension:t.dimension
             ~embedding_model:t.embedding_model
       in
       (match result with
        | Ok () ->
          ignore (exec_sql t.db "COMMIT");
          Ok 0
        | Error _ as e ->
          ignore (exec_sql t.db "ROLLBACK");
          e))
  | Ok rows ->
    (match t.embedding with
     | None -> Error Embedding_unavailable
     | Some embed_fn ->
       let chunks = split_chunks 32 rows in
       (match chunks with
        | [] -> Error (Database_error "embedding rebuild had no chunks")
        | first_chunk :: remaining_chunks ->
          (match embed_rows embed_fn first_chunk with
           | Error _ as e -> e
           | Ok (embedded_dim, first_pairs) ->
             let target_dim =
               if t.infer_dimension then embedded_dim else t.dimension
             in
             if not t.infer_dimension && embedded_dim <> t.dimension then
               Error
                 (Database_error
                    (Printf.sprintf
                       "embedding rebuild produced dimension %d, expected %d"
                       embedded_dim t.dimension))
             else begin
               let result =
                 match exec_sql t.db "BEGIN IMMEDIATE" with
                 | Error _ as e -> e
                 | Ok () ->
                   try
                   (match recreate_vec_table t.db target_dim with
                    | Error _ as e -> e
                    | Ok () ->
                      List.iter
                        (fun (rowid, vector) ->
                           insert_vector_blob t.db ~rowid vector)
                        first_pairs;
                      let rec insert_rest = function
                        | [] -> Ok ()
                        | chunk :: rest ->
                          (match embed_rows embed_fn chunk with
                           | Error _ as e -> e
                           | Ok (dim, pairs) ->
                             if dim <> target_dim then
                               Error
                                 (Database_error
                                    (Printf.sprintf
                                       "embedding rebuild produced mixed dimensions \
                                        (%d and %d)"
                                       target_dim dim))
                             else begin
                               List.iter
                                 (fun (rowid, vector) ->
                                    insert_vector_blob t.db ~rowid vector)
                                 pairs;
                               insert_rest rest
                             end)
                      in
                      (match insert_rest remaining_chunks with
                       | Error _ as e -> e
                       | Ok () ->
                         persist_embedding_meta t.db
                           ~dimension:target_dim
                           ~embedding_model:t.embedding_model))
                 with
                 | Sqlite3.Error msg -> Error (Database_error msg)
                 | Sqlite3.SqliteError msg -> Error (Database_error msg)
               in
               match result with
               | Ok () ->
                 ignore (exec_sql t.db "COMMIT");
                 t.dimension <- target_dim;
                 if t.infer_dimension then t.infer_dimension <- false;
                 Ok (List.length rows)
               | Error _ as e ->
                 ignore (exec_sql t.db "ROLLBACK");
                 e
             end)))

let rebuild_embeddings t =
  Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
    rebuild_embeddings_internal t)

let mismatch_message ~stored_model ~stored_dimension
    ~requested_model ~requested_dimension =
  let model_text = function
    | Some model -> model
    | None -> "<unspecified>"
  in
  let dimension_text = function
    | Some dimension -> string_of_int dimension
    | None -> "<unknown>"
  in
  Printf.sprintf
    "embedding configuration changed (stored model=%s, dimension=%s; \
     requested model=%s, dimension=%d); reopen with rebuild_embeddings=true \
     to regenerate vectors"
    (model_text stored_model)
    (dimension_text stored_dimension)
    (model_text requested_model)
    requested_dimension

let create ?(dimension=1536) ?embedding_model ?(infer_dimension=false)
    ?(rebuild_embeddings=false) ?embedding_fn db_path =
  if dimension <= 0 then
    invalid_arg "Sqlite_memory.create: dimension must be positive";
  let fts5_db = Sqlite3.db_open ":memory:" in
  let result = check_fts5 fts5_db in
  let _ = Sqlite3.db_close fts5_db in
  match result with
  | Error e -> Error e
  | Ok () ->
    let db = Sqlite3.db_open db_path in
    let close () = ignore (Sqlite3.db_close db) in
    try
      ignore (exec_sql db "PRAGMA journal_mode=WAL;");
      let _ = load_vec_extension db in
      match init_base_schema db with
      | Error e ->
        close ();
        Error e
      | Ok () ->
        let vec_exists = table_exists db "memory_entries_vec" in
        let stored_dimension = meta_get_dimension db in
        let vec_dimension =
          if vec_exists then vec_table_dimension db else None
        in
        let stored_model = meta_get_model db in
        let rows = if vec_exists then vec_row_count db else 0 in
        let effective_dimension =
          match stored_dimension with
          | Some _ as d -> d
          | None -> vec_dimension
        in
        let target_dimension =
          if infer_dimension then
            Option.value effective_dimension ~default:dimension
          else dimension
        in
        let effective_model =
          match embedding_model with
          | Some _ as model -> model
          | None -> stored_model
        in
        let dimension_mismatch =
          match effective_dimension with
          | Some stored -> stored <> target_dimension
          | None -> false
        in
        let model_mismatch =
          match embedding_model, stored_model with
          | Some requested, Some stored -> requested <> stored
          | Some _, None -> rows > 0
          | None, _ -> false
        in
        let mismatch = dimension_mismatch || model_mismatch in
        if mismatch && rows > 0 && not rebuild_embeddings then begin
          close ();
          Error
            (Database_error
               (mismatch_message
                  ~stored_model ~stored_dimension:effective_dimension
                  ~requested_model:embedding_model
                  ~requested_dimension:target_dimension))
        end else begin
          let t = {
            db;
            mutex = Eio.Mutex.create ();
            dimension = target_dimension;
            infer_dimension;
            embedding_model = effective_model;
            embedding = embedding_fn;
          } in
          let setup_result =
            if rebuild_embeddings then
              (match rebuild_embeddings_internal t with
               | Ok _ -> Ok ()
               | Error _ as e -> e)
            else if not vec_exists then
              (* vec0 is optional for keyword-only stores. Preserve that
                 behavior while persisting the configured identity. *)
              (match create_vec_table db target_dimension with
               | Ok () ->
                 persist_embedding_meta db
                   ~dimension:target_dimension
                   ~embedding_model:effective_model
               | Error _ ->
                 persist_embedding_meta db
                   ~dimension:target_dimension
                   ~embedding_model:effective_model)
            else if dimension_mismatch then
              recreate_vec_table_atomic db
                ~dimension:target_dimension
                ~embedding_model:effective_model
            else
              persist_embedding_meta db
                ~dimension:target_dimension
                ~embedding_model:effective_model
          in
          match setup_result with
          | Ok () -> Ok t
          | Error e ->
            close ();
            Error e
        end
    with
    | Sqlite3.Error msg ->
      close ();
      Error (Database_error msg)
    | Sqlite3.SqliteError msg ->
      close ();
      Error (Database_error msg)
    | Failure msg ->
      close ();
      Error (Database_error msg)

let add t ~content ?summary ?scope ?(metadata=[]) ?(categories=[]) ?(source="") () =
  Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
    wrap_db_error (fun () ->
      let ext_id = generate_id () in
      let now = Unix.gettimeofday () in
      let metadata_json = Yojson.Safe.to_string (`Assoc metadata) in
      let categories_json =
        Yojson.Safe.to_string (`List (List.map (fun s -> `String s) categories))
      in
      let stmt = Sqlite3.prepare t.db
        ("INSERT INTO memory_entries \
          (ext_id, content, summary, scope, metadata, categories, \
           created_at, updated_at, source) \
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)") in
      let _ = Sqlite3.bind stmt 1 (Sqlite3.Data.TEXT ext_id) in
      let _ = Sqlite3.bind stmt 2 (Sqlite3.Data.TEXT content) in
      let _ = Sqlite3.bind stmt 3 (match summary with
        | None -> Sqlite3.Data.NULL
        | Some s -> Sqlite3.Data.TEXT s) in
      let _ = Sqlite3.bind stmt 4 (match scope with
        | None -> Sqlite3.Data.NULL
        | Some s -> Sqlite3.Data.TEXT s) in
      let _ = Sqlite3.bind stmt 5 (Sqlite3.Data.TEXT metadata_json) in
      let _ = Sqlite3.bind stmt 6 (Sqlite3.Data.TEXT categories_json) in
      let _ = Sqlite3.bind stmt 7 (Sqlite3.Data.FLOAT now) in
      let _ = Sqlite3.bind stmt 8 (Sqlite3.Data.FLOAT now) in
      let _ = Sqlite3.bind stmt 9 (Sqlite3.Data.TEXT source) in
      let rc = Sqlite3.step stmt in
      let _ = Sqlite3.finalize stmt in
      (match rc with
       | Sqlite3.Rc.DONE -> ()
       | _ -> raise (Sqlite3.Error (Sqlite3.Rc.to_string rc)));
      let rowid = Int64.to_int (Sqlite3.last_insert_rowid t.db) in
      if Option.is_some t.embedding then
        insert_embedding t ~rowid ~content;
      { id = ext_id; content; summary; scope; metadata; categories;
        created_at = now; updated_at = now;
        last_used_at = None; usage_count = 0; source }))

(* Kept local to this library: [par_memory] and [par] are separate dune
   libraries, and the persistence search module has its own copy. Keep the two
   in sync when changing the query semantics. *)
let sanitize_fts_query (query : string) : string =
  let tokens = Str.split (Str.regexp "[ \t\r\n]+") (String.trim query) in
  let quoted = List.map (fun token ->
    let buf = Buffer.create (String.length token + 2) in
    Buffer.add_char buf '"';
    String.iter (fun c ->
      if c = '"' then Buffer.add_string buf "\"\""
      else Buffer.add_char buf c
    ) token;
    Buffer.add_char buf '"';
    Buffer.contents buf
  ) tokens in
  String.concat " AND " quoted

let bump_usage t ~ext_id =
  try
    let stmt = Sqlite3.prepare t.db
      "UPDATE memory_entries SET usage_count = usage_count + 1, \
       last_used_at = ? WHERE ext_id = ?" in
    let _ = Sqlite3.bind stmt 1 (Sqlite3.Data.FLOAT (Unix.gettimeofday ())) in
    let _ = Sqlite3.bind stmt 2 (Sqlite3.Data.TEXT ext_id) in
    let _ = Sqlite3.step stmt in
    let _ = Sqlite3.finalize stmt in
    ()
  with _ -> ()

let resolve_mode (mode : Memory_service.search_mode option) embedding_opt =
  match mode with
  | Some Memory_service.Auto | None ->
    (match embedding_opt with
     | Some _ -> Memory_service.Hybrid
     | None -> Memory_service.Keyword_only)
  | Some m -> m

let search_fts t ?scope ?(limit=5) query =
  let fts_query = sanitize_fts_query query in
  match scope with
  | None ->
    let sql =
      Printf.sprintf
        "SELECT %s FROM memory_entries_fts \
         JOIN memory_entries me ON me.id = memory_entries_fts.rowid \
         WHERE memory_entries_fts MATCH ? \
         ORDER BY rank LIMIT ?"
        select_cols_qualified in
    wrap_db_error (fun () ->
      let results = collect_rows t.db sql (fun stmt ->
        let _ = Sqlite3.bind stmt 1 (Sqlite3.Data.TEXT fts_query) in
        let _ = Sqlite3.bind stmt 2 (Sqlite3.Data.INT (Int64.of_int limit)) in
        ()) in
      List.iter (fun (m : memory_object) -> bump_usage t ~ext_id:m.id) results;
      results)
  | Some sc ->
    let sql =
      Printf.sprintf
        "SELECT %s FROM memory_entries_fts \
         JOIN memory_entries me ON me.id = memory_entries_fts.rowid \
         WHERE memory_entries_fts MATCH ? AND me.scope = ? \
         ORDER BY rank LIMIT ?"
        select_cols_qualified in
    wrap_db_error (fun () ->
      let results = collect_rows t.db sql (fun stmt ->
        let _ = Sqlite3.bind stmt 1 (Sqlite3.Data.TEXT fts_query) in
        let _ = Sqlite3.bind stmt 2 (Sqlite3.Data.TEXT sc) in
        let _ = Sqlite3.bind stmt 3 (Sqlite3.Data.INT (Int64.of_int limit)) in
        ()) in
      List.iter (fun (m : memory_object) -> bump_usage t ~ext_id:m.id) results;
      results)

let search_vec t ?scope ?(limit=5) query_vec =
  let blob = float_array_to_blob query_vec in
  match scope with
  | None ->
    let sql =
      Printf.sprintf
        "SELECT %s FROM memory_entries me \
         INNER JOIN ( \
           SELECT rowid, distance FROM memory_entries_vec \
           WHERE embedding MATCH ? AND k = ? \
         ) vec ON me.id = vec.rowid"
        select_cols_qualified in
    wrap_db_error (fun () ->
      let results = collect_rows t.db sql (fun stmt ->
        let _ = Sqlite3.bind stmt 1 (Sqlite3.Data.BLOB blob) in
        let _ = Sqlite3.bind stmt 2 (Sqlite3.Data.INT (Int64.of_int limit)) in
        ()) in
      List.iter (fun (m : memory_object) -> bump_usage t ~ext_id:m.id) results;
      results)
  | Some sc ->
    let sql =
      Printf.sprintf
        "SELECT %s FROM memory_entries me \
         INNER JOIN ( \
           SELECT rowid, distance FROM memory_entries_vec \
           WHERE embedding MATCH ? AND k = ? \
         ) vec ON me.id = vec.rowid \
         WHERE me.scope = ?"
        select_cols_qualified in
    wrap_db_error (fun () ->
      let results = collect_rows t.db sql (fun stmt ->
        let _ = Sqlite3.bind stmt 1 (Sqlite3.Data.BLOB blob) in
        let _ = Sqlite3.bind stmt 2 (Sqlite3.Data.INT (Int64.of_int limit)) in
        let _ = Sqlite3.bind stmt 3 (Sqlite3.Data.TEXT sc) in
        ()) in
      List.iter (fun (m : memory_object) -> bump_usage t ~ext_id:m.id) results;
      results)

let hybrid_search t ?scope ?(limit=5) ?(weight_fts=0.5) ?(weight_vec=0.5)
    ?(rrf_k=60) ~query ~query_vec () =
  let fts_query = sanitize_fts_query query in
  let blob = float_array_to_blob query_vec in
  let overfetch = limit * 3 in
  let combined_rank_expr =
    Printf.sprintf
      "COALESCE(1.0 / (%d + f.fts_rank), 0.0) * %.6f + \
       COALESCE(1.0 / (%d + v.vec_rank), 0.0) * %.6f"
      rrf_k weight_fts rrf_k weight_vec
  in
  let scope_clause = match scope with None -> "" | Some _ -> " AND me.scope = ?" in
  let sql =
    Printf.sprintf
      "WITH fts_ranks AS (\
       \n  SELECT me.id AS mid, ROW_NUMBER() OVER (ORDER BY rank) AS fts_rank\
       \n  FROM memory_entries_fts\
       \n  JOIN memory_entries me ON me.id = memory_entries_fts.rowid\
       \n  WHERE memory_entries_fts MATCH ?%s\
       \n  ORDER BY rank\
       \n  LIMIT ?\
       \n),\
       \nvec_ranks AS (\
       \n  SELECT rowid AS vid, ROW_NUMBER() OVER (ORDER BY distance) AS vec_rank\
       \n  FROM memory_entries_vec\
       \n  WHERE embedding MATCH ? AND k = ?\
       \n)\
       \nSELECT %s,\
       \n       %s AS combined_rank\
       \nFROM memory_entries me\
       \nLEFT JOIN fts_ranks f ON f.mid = me.id\
       \nLEFT JOIN vec_ranks v ON v.vid = me.id\
       \nWHERE (f.mid IS NOT NULL OR v.vid IS NOT NULL)%s\
       \nORDER BY combined_rank DESC\
       \nLIMIT ?"
      scope_clause select_cols_qualified combined_rank_expr scope_clause
  in
  wrap_db_error (fun () ->
    let results = collect_rows t.db sql (fun stmt ->
      let p = ref 1 in
      (* FTS CTE: query, [scope], overfetch *)
      Sqlite3.bind stmt !p (Sqlite3.Data.TEXT fts_query) |> ignore;
      incr p;
      (match scope with
       | Some sc ->
         Sqlite3.bind stmt !p (Sqlite3.Data.TEXT sc) |> ignore; incr p
       | None -> ());
      Sqlite3.bind stmt !p (Sqlite3.Data.INT (Int64.of_int overfetch)) |> ignore;
      incr p;
      (* Vec CTE: blob, overfetch-as-k *)
      Sqlite3.bind stmt !p (Sqlite3.Data.BLOB blob) |> ignore;
      incr p;
      Sqlite3.bind stmt !p (Sqlite3.Data.INT (Int64.of_int overfetch)) |> ignore;
      incr p;
      (* Outer WHERE: [scope] *)
      (match scope with
       | Some sc ->
         Sqlite3.bind stmt !p (Sqlite3.Data.TEXT sc) |> ignore; incr p
       | None -> ());
      (* Final LIMIT *)
      Sqlite3.bind stmt !p (Sqlite3.Data.INT (Int64.of_int limit)) |> ignore;
      ()) in
    List.iter (fun (m : memory_object) -> bump_usage t ~ext_id:m.id) results;
    results)

let search t ?mode ?scope ?(limit=5) query =
  Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
    let resolved = resolve_mode mode t.embedding in
    match resolved with
    | Keyword_only -> search_fts t ?scope ~limit query
    | Vector_only ->
      (match t.embedding with
       | None -> Error Embedding_unavailable
       | Some embed_fn ->
         (match embed_fn [query] with
          | Error msg -> Error (Database_error (Printf.sprintf "embedding failed: %s" msg))
          | Ok [] -> search_fts t ?scope ~limit query
          | Ok (vec :: _) -> search_vec t ?scope ~limit vec))
    | Auto ->
      search_fts t ?scope ~limit query
    | Hybrid ->
      (match t.embedding with
       | None -> search_fts t ?scope ~limit query
       | Some embed_fn ->
         (match embed_fn [query] with
          | Error _ -> search_fts t ?scope ~limit query
          | Ok [] -> search_fts t ?scope ~limit query
          | Ok (vec :: _) ->
            (match hybrid_search t ?scope ~limit ~query ~query_vec:vec () with
             | Ok results -> Ok results
             | Error _ -> search_fts t ?scope ~limit query))))

let update t (existing : memory_object) =
  Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
    wrap_db_error (fun () ->
      let ext_id = generate_id () in
      let now = Unix.gettimeofday () in
      let metadata_json = Yojson.Safe.to_string (`Assoc existing.metadata) in
      let categories_json =
        Yojson.Safe.to_string
           (`List (List.map (fun s -> `String s) existing.categories))
      in
      (* Delete old row — vec0 and FTS5 triggers handle cascading cleanup *)
      let del_stmt = Sqlite3.prepare t.db
        "DELETE FROM memory_entries WHERE ext_id = ?" in
      let _ = Sqlite3.bind del_stmt 1 (Sqlite3.Data.TEXT existing.id) in
      let _ = Sqlite3.step del_stmt in
      let _ = Sqlite3.finalize del_stmt in
      let stmt = Sqlite3.prepare t.db
        ("INSERT INTO memory_entries \
          (ext_id, content, summary, scope, metadata, categories, \
           created_at, updated_at, source) \
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)") in
      let _ = Sqlite3.bind stmt 1 (Sqlite3.Data.TEXT ext_id) in
      let _ = Sqlite3.bind stmt 2 (Sqlite3.Data.TEXT existing.content) in
      let _ = Sqlite3.bind stmt 3 (match existing.summary with
        | None -> Sqlite3.Data.NULL
        | Some s -> Sqlite3.Data.TEXT s) in
      let _ = Sqlite3.bind stmt 4 (match existing.scope with
        | None -> Sqlite3.Data.NULL
        | Some s -> Sqlite3.Data.TEXT s) in
      let _ = Sqlite3.bind stmt 5 (Sqlite3.Data.TEXT metadata_json) in
      let _ = Sqlite3.bind stmt 6 (Sqlite3.Data.TEXT categories_json) in
      let _ = Sqlite3.bind stmt 7 (Sqlite3.Data.FLOAT existing.created_at) in
      let _ = Sqlite3.bind stmt 8 (Sqlite3.Data.FLOAT now) in
      let _ = Sqlite3.bind stmt 9 (Sqlite3.Data.TEXT existing.source) in
      let rc = Sqlite3.step stmt in
      let _ = Sqlite3.finalize stmt in
      (match rc with
       | Sqlite3.Rc.DONE -> ()
       | _ -> raise (Sqlite3.Error (Sqlite3.Rc.to_string rc)));
      { existing with id = ext_id; updated_at = now }))

let delete t ext_id =
  Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
    wrap_db_error (fun () ->
      let stmt = Sqlite3.prepare t.db
        "DELETE FROM memory_entries WHERE ext_id = ?" in
      let _ = Sqlite3.bind stmt 1 (Sqlite3.Data.TEXT ext_id) in
      let rc = Sqlite3.step stmt in
      let _ = Sqlite3.finalize stmt in
      match rc with
      | Sqlite3.Rc.DONE ->
        if Sqlite3.changes t.db = 0 then
          raise (Sqlite3.Error "not found")
      | _ -> raise (Sqlite3.Error (Sqlite3.Rc.to_string rc))))

let get t ext_id =
  Eio.Mutex.use_ro t.mutex (fun () ->
    wrap_db_error (fun () ->
      let sql = Printf.sprintf "SELECT %s FROM memory_entries WHERE ext_id = ?" select_cols in
      let stmt = Sqlite3.prepare t.db sql in
      let _ = Sqlite3.bind stmt 1 (Sqlite3.Data.TEXT ext_id) in
      let result = match Sqlite3.step stmt with
        | Sqlite3.Rc.ROW -> Some (row_to_memory stmt)
        | Sqlite3.Rc.DONE -> None
        | rc -> raise (Sqlite3.Error (Sqlite3.Rc.to_string rc))
      in
      let _ = Sqlite3.finalize stmt in
      result))

let upsert t (m : memory_object) =
  Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
    wrap_db_error (fun () ->
      let del = Sqlite3.prepare t.db "DELETE FROM memory_entries WHERE ext_id = ?" in
      let _ = Sqlite3.bind del 1 (Sqlite3.Data.TEXT m.id) in
      let _ = Sqlite3.step del in
      let _ = Sqlite3.finalize del in
      let now = Unix.gettimeofday () in
      let metadata_json = Yojson.Safe.to_string (`Assoc m.metadata) in
      let categories_json =
        Yojson.Safe.to_string (`List (List.map (fun s -> `String s) m.categories)) in
      let stmt = Sqlite3.prepare t.db
        ("INSERT INTO memory_entries \
          (ext_id, content, summary, scope, metadata, categories, \
           created_at, updated_at, last_used_at, usage_count, source) \
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)") in
      let _ = Sqlite3.bind stmt 1 (Sqlite3.Data.TEXT m.id) in
      let _ = Sqlite3.bind stmt 2 (Sqlite3.Data.TEXT m.content) in
      let _ = Sqlite3.bind stmt 3 (match m.summary with
        | None -> Sqlite3.Data.NULL | Some s -> Sqlite3.Data.TEXT s) in
      let _ = Sqlite3.bind stmt 4 (match m.scope with
        | None -> Sqlite3.Data.NULL | Some s -> Sqlite3.Data.TEXT s) in
      let _ = Sqlite3.bind stmt 5 (Sqlite3.Data.TEXT metadata_json) in
      let _ = Sqlite3.bind stmt 6 (Sqlite3.Data.TEXT categories_json) in
      let _ = Sqlite3.bind stmt 7 (Sqlite3.Data.FLOAT m.created_at) in
      let _ = Sqlite3.bind stmt 8 (Sqlite3.Data.FLOAT now) in
      let _ = Sqlite3.bind stmt 9 (match m.last_used_at with
        | None -> Sqlite3.Data.NULL | Some f -> Sqlite3.Data.FLOAT f) in
      let _ = Sqlite3.bind stmt 10 (Sqlite3.Data.INT (Int64.of_int m.usage_count)) in
      let _ = Sqlite3.bind stmt 11 (Sqlite3.Data.TEXT m.source) in
      let rc = Sqlite3.step stmt in
      let _ = Sqlite3.finalize stmt in
      (match rc with
       | Sqlite3.Rc.DONE -> ()
       | _ -> raise (Sqlite3.Error (Sqlite3.Rc.to_string rc)));
      let rowid = Int64.to_int (Sqlite3.last_insert_rowid t.db) in
      if Option.is_some t.embedding then
        insert_embedding t ~rowid ~content:m.content;
      { m with updated_at = now }))

let list_all t ?scope ?(limit=50) () =
  Eio.Mutex.use_ro t.mutex (fun () ->
    match scope with
    | None ->
      let sql =
        Printf.sprintf
          "SELECT %s FROM memory_entries \
           ORDER BY last_used_at DESC NULLS LAST, usage_count DESC \
           LIMIT ?"
          select_cols in
      wrap_db_error (fun () ->
        collect_rows t.db sql (fun stmt ->
          let _ = Sqlite3.bind stmt 1 (Sqlite3.Data.INT (Int64.of_int limit)) in
          ()))
    | Some sc ->
      let sql =
        Printf.sprintf
          "SELECT %s FROM memory_entries \
           WHERE scope = ? \
           ORDER BY last_used_at DESC NULLS LAST, usage_count DESC \
           LIMIT ?"
          select_cols in
      wrap_db_error (fun () ->
        collect_rows t.db sql (fun stmt ->
          let _ = Sqlite3.bind stmt 1 (Sqlite3.Data.TEXT sc) in
          let _ = Sqlite3.bind stmt 2 (Sqlite3.Data.INT (Int64.of_int limit)) in
          ())))

let render_index t ?(max_entries=50) ?scope () =
  let results = match list_all t ?scope ~limit:max_entries () with
    | Ok l -> l
    | Error _ -> []
  in
  if results = [] then ""
  else
    let buf = Buffer.create 2048 in
    let count = ref 0 in
    List.iter (fun (m : memory_object) ->
      if !count < max_entries then begin
        let scope_tag = match m.scope with
          | None -> ""
          | Some s -> Printf.sprintf " [%s]" s
        in
        let summary_text = match m.summary with
          | None ->
            let len = min 80 (String.length m.content) in
            String.sub m.content 0 len
          | Some s -> s
        in
        let cat_tag = match m.categories with
          | [] -> ""
          | cs -> Printf.sprintf " (%s)" (String.concat ", " cs)
        in
        Buffer.add_string buf
          (Printf.sprintf "- %s%s%s — %s\n"
             m.id scope_tag cat_tag summary_text);
        incr count
      end
    ) results;
    Buffer.contents buf

let close t =
  match Sqlite3.db_close t.db with
  | true -> ()
  | false ->
    Logs.err (fun m -> m "Sqlite_memory: db_close failed: database was busy")

let make_service ?(dimension=1536) ?embedding_model ?(infer_dimension=false)
    ?(rebuild_embeddings=false) ?embedding_fn db_path =
  match create ~dimension ?embedding_model ~infer_dimension
          ~rebuild_embeddings ?embedding_fn db_path with
  | Error e -> Error e
  | Ok t ->
    Ok {
      Memory_service.add_fn = (fun ~content ?summary ?scope ?metadata ?categories ?source () ->
        add t ~content ?summary ?scope ?metadata ?categories ?source ());
      search_fn = (fun ?mode ?scope ?limit query ->
        search t ?mode ?scope ?limit query);
      update_fn = (fun obj -> update t obj);
      delete_fn = (fun id -> delete t id);
      list_all_fn = (fun ?scope ?limit () ->
        list_all t ?scope ?limit ());
      get_fn = (fun ext_id -> get t ext_id);
      upsert_fn = (fun m -> upsert t m);
      close_fn = (fun () -> close t);
      render_index_fn = (fun ?max_entries ?scope () ->
        render_index t ?max_entries ?scope ());
    }

(* — Persistence: SQLite backend *)

open Types

type t = {
  db : Sqlite3.db;
  mutex : Eio.Mutex.t;
  (* Identifies this handle as the writer of the rows it saved. A save only
     takes the incremental path when the stored row still carries this epoch,
     so a second process (or a second handle in this process) that rewrote the
     same session forces a full rewrite instead of appending onto a prefix we
     no longer own. *)
  writer_epoch : string;
  (* A full database can refuse even a terminal marker. Remember the exact
     failed row until a session save commits its retirement. *)
  pending_retirements : (string, string * string) Hashtbl.t;
  (* Last message list this handle persisted, held weakly: while the caller
     still owns the list (the runtime keeps the current conversation) the
     prefix diff is O(delta); once the list is dropped the GC clears the slot
     and the next save falls back to a full rewrite. *)
  saved_messages : (string, Types.message list Weak.t) Hashtbl.t;
}

let raw_sqlite3_db t = t.db

(* One epoch per handle. pid + a per-process counter + microseconds keeps
   handles distinct within a process and across restarts. *)
let epoch_counter = ref 0

let new_writer_epoch () =
  incr epoch_counter;
  Printf.sprintf "%d-%d-%Ld" (Unix.getpid ()) !epoch_counter
    (Int64.of_float (Unix.gettimeofday () *. 1_000_000.))

(* Keep the cache bounded; weak slots also keep it from pinning payloads. *)
let max_saved_sessions = 128

(* -------------------------------------------------------------------------- *)
(* Schema                                                                *)
(* -------------------------------------------------------------------------- *)

let exec_sql db sql =
  match Sqlite3.exec db sql with
  | Sqlite3.Rc.OK -> Ok ()
  | rc -> Result.Error (Internal (Printf.sprintf "SQLite error: %s" (Sqlite3.Rc.to_string rc)))

(* Mutex must already be held. The body returns a result so a failed
   statement rolls back instead of committing a partial write. *)
let with_transaction t f =
  match exec_sql t.db "BEGIN IMMEDIATE" with
  | Result.Error e -> Result.Error e
  | Ok () ->
    (match f () with
     | Ok v ->
       (match exec_sql t.db "COMMIT" with
        | Ok () -> Ok v
        | Result.Error e ->
          ignore (exec_sql t.db "ROLLBACK");
          Result.Error e)
     | Result.Error e ->
       ignore (exec_sql t.db "ROLLBACK");
       Result.Error e
     | exception ex ->
       ignore (exec_sql t.db "ROLLBACK");
       Result.Error (Internal (Printexc.to_string ex)))

let session_is_deleted db session_id =
  let stmt = Sqlite3.prepare db
    "SELECT 1 FROM deleted_sessions WHERE session_id = ?" in
  let _ = Sqlite3.bind_text stmt 1 session_id in
  let deleted = Sqlite3.step stmt = Sqlite3.Rc.ROW in
  let _ = Sqlite3.finalize stmt in
  deleted

let column_exists db table column =
  (* [table_xinfo] includes generated/hidden columns; [table_info] omits them,
     which would make every open retry the generated-column migration. *)
  let stmt = Sqlite3.prepare db
    (Printf.sprintf "PRAGMA table_xinfo(%s)" table) in
  let found = ref false in
  let stop = ref false in
  while not !stop do
    match Sqlite3.step stmt with
    | Sqlite3.Rc.ROW ->
      let name = Sqlite3.column_text stmt 1 in
      if name = column then found := true
    | _ -> stop := true
  done;
  let _ = Sqlite3.finalize stmt in
  !found

let add_column_if_missing db table column def =
  if not (column_exists db table column) then
    ignore (exec_sql db (Printf.sprintf "ALTER TABLE %s ADD COLUMN %s %s" table column def))

(* v2 stored messages with a composite primary key and no searchable text.
   v3 adds a stable integer id (the external-content FTS rowid) and the
   extracted text. v2 never left main, so the rebuild can compute [text] in one
   pass and drop the old table. *)
let migrate_conversation_messages db =
  if column_exists db "conversation_messages" "message_id" then Ok ()
  else begin
    Logs.info (fun m -> m
      "sqlite_persistence: rebuilding conversation_messages for the searchable layout (one-time)");
    match exec_sql db "BEGIN IMMEDIATE" with
    | Result.Error e -> Result.Error e
    | Ok () ->
      let rollback () = ignore (exec_sql db "ROLLBACK") in
      let result =
        try
          match exec_sql db "DROP TABLE IF EXISTS conversation_messages_v3" with
          | Result.Error e -> Result.Error e
          | Ok () ->
            (match exec_sql db
                     {|CREATE TABLE conversation_messages_v3 (
                          message_id   INTEGER PRIMARY KEY,
                          session_id   TEXT NOT NULL,
                          seq          INTEGER NOT NULL,
                          text         TEXT NOT NULL DEFAULT '',
                          message_json TEXT NOT NULL,
                          tool_call_id TEXT GENERATED ALWAYS AS (json_extract(message_json, '$.tool_call_id')) VIRTUAL,
                          UNIQUE (session_id, seq)
                        )|} with
             | Result.Error e -> Result.Error e
             | Ok () ->
               let select =
                 Sqlite3.prepare db
                   "SELECT session_id, seq, message_json \
                    FROM conversation_messages ORDER BY session_id, seq"
               in
               let insert =
                 Sqlite3.prepare db
                   "INSERT INTO conversation_messages_v3 \
                    (session_id, seq, text, message_json) VALUES (?, ?, ?, ?)"
               in
               let error = ref None in
               let stop = ref false in
               while not !stop do
                 match Sqlite3.step select with
                 | Sqlite3.Rc.ROW ->
                   let session_id = Sqlite3.column_text select 0 in
                   let seq = Sqlite3.column_int select 1 in
                   let json = Sqlite3.column_text select 2 in
                   let text =
                     try
                       match
                         Types.message_of_yojson (Yojson.Safe.from_string json)
                       with
                       | Ok m -> Message.text_of_message m
                       | Error _ -> ""
                     with _ -> ""
                   in
                   let _ = Sqlite3.bind_text insert 1 session_id in
                   let _ = Sqlite3.bind_int insert 2 seq in
                   let _ = Sqlite3.bind_text insert 3 text in
                   let _ = Sqlite3.bind_text insert 4 json in
                   (match Sqlite3.step insert with
                    | Sqlite3.Rc.DONE | Sqlite3.Rc.ROW ->
                      ignore (Sqlite3.reset insert)
                    | rc ->
                      error :=
                        Some (Internal
                                (Printf.sprintf
                                   "Conversation message migration insert: %s"
                                   (Sqlite3.Rc.to_string rc)));
                      stop := true)
                 | Sqlite3.Rc.DONE -> stop := true
                 | rc ->
                   error :=
                     Some (Internal
                             (Printf.sprintf
                                "Conversation message migration read: %s"
                                (Sqlite3.Rc.to_string rc)));
                   stop := true
               done;
               let _ = Sqlite3.finalize select in
               let _ = Sqlite3.finalize insert in
               (match !error with
                | Some e -> Result.Error e
                | None ->
                  (match exec_sql db "DROP TABLE conversation_messages" with
                   | Result.Error e -> Result.Error e
                   | Ok () ->
                     exec_sql db
                       "ALTER TABLE conversation_messages_v3 \
                        RENAME TO conversation_messages")))
        with exn ->
          Result.Error
            (Internal
               (Printf.sprintf "Conversation message migration: %s"
                  (Printexc.to_string exn)))
      in
      (match result with
       | Ok () ->
         (match exec_sql db "COMMIT" with
          | Ok () -> Ok ()
          | Result.Error e ->
            rollback ();
            Result.Error e)
       | Result.Error _ as e ->
         rollback ();
         e)
  end

let fts_table_exists db =
  let stmt =
    Sqlite3.prepare db
      "SELECT 1 FROM sqlite_master \
       WHERE type = 'table' AND name = 'conversation_messages_fts'"
  in
  let exists =
    match Sqlite3.step stmt with Sqlite3.Rc.ROW -> true | _ -> false
  in
  let _ = Sqlite3.finalize stmt in
  exists

(* The search index is maintained by triggers, so every write path in this
   module (append, compression rewrite, shortening) keeps it consistent inside
   the caller's transaction. The one-time rebuild only runs when the index is
   created, never on ordinary opens. *)
let init_conversation_search db =
  let existed = fts_table_exists db in
  let statements = [
    {|CREATE VIRTUAL TABLE IF NOT EXISTS conversation_messages_fts USING fts5(
         text,
         content='conversation_messages',
         content_rowid='message_id',
         tokenize='porter unicode61'
       )|};
    {|CREATE TRIGGER IF NOT EXISTS conversation_messages_ai
       AFTER INSERT ON conversation_messages BEGIN
         INSERT INTO conversation_messages_fts(rowid, text)
         VALUES (new.message_id, new.text);
       END|};
    {|CREATE TRIGGER IF NOT EXISTS conversation_messages_ad
       AFTER DELETE ON conversation_messages BEGIN
         INSERT INTO conversation_messages_fts(conversation_messages_fts, rowid, text)
         VALUES ('delete', old.message_id, old.text);
       END|};
    {|CREATE TRIGGER IF NOT EXISTS conversation_messages_au
       AFTER UPDATE ON conversation_messages BEGIN
         INSERT INTO conversation_messages_fts(conversation_messages_fts, rowid, text)
         VALUES ('delete', old.message_id, old.text);
         INSERT INTO conversation_messages_fts(rowid, text)
         VALUES (new.message_id, new.text);
       END|};
  ] in
  let setup () =
    match
      List.find_map
        (fun sql ->
           match exec_sql db sql with
           | Result.Error e -> Some (Result.Error e)
           | Ok () -> None)
        statements
    with
    | Some e -> e
    | None ->
      if existed then Ok ()
      else begin
        Logs.info (fun m -> m
          "sqlite_persistence: building conversation search index (one-time)");
        exec_sql db
          "INSERT INTO conversation_messages_fts(conversation_messages_fts) \
           VALUES('rebuild')"
      end
  in
  (* Creating the virtual table and filling it must be atomic: a crash between
     the two would otherwise leave an empty index that later opens skip. *)
  match exec_sql db "BEGIN IMMEDIATE" with
  | Result.Error e -> Result.Error e
  | Ok () ->
    (match setup () with
     | Ok () ->
       (match exec_sql db "COMMIT" with
        | Ok () -> Ok ()
        | Result.Error e ->
          ignore (exec_sql db "ROLLBACK");
          Result.Error e)
     | Result.Error _ as e ->
       ignore (exec_sql db "ROLLBACK");
       e
     | exception ex ->
       ignore (exec_sql db "ROLLBACK");
       Result.Error (Internal (Printexc.to_string ex)))

(* Migration: PRAGMA table_info replaces silent ALTER error swallowing *)
let init_schema db =
  let core_statements = [
    {|CREATE TABLE IF NOT EXISTS events (
         id                TEXT PRIMARY KEY,
         task_id           TEXT NOT NULL,
         payload           TEXT NOT NULL,
         timestamp         REAL NOT NULL,
         idempotency_key   TEXT UNIQUE NOT NULL,
         session_id        TEXT NOT NULL DEFAULT '',
         actions_json      TEXT
       )|};
     {|CREATE TABLE IF NOT EXISTS task_states (
         id          TEXT PRIMARY KEY,
         state       TEXT NOT NULL,
         updated_at  REAL NOT NULL
       )|};
     {|CREATE TABLE IF NOT EXISTS workflow_states (
         id          TEXT PRIMARY KEY,
         workflow_id TEXT NOT NULL,
         status      TEXT NOT NULL,
         checkpoint  TEXT,
         updated_at  REAL NOT NULL
       )|};
     {|CREATE TABLE IF NOT EXISTS conversations (
         session_id     TEXT PRIMARY KEY,
         messages_json  TEXT NOT NULL,
         metadata_json  TEXT NOT NULL,
         updated_at     REAL NOT NULL,
         turn_count     INTEGER NOT NULL
       )|};
    {|CREATE TABLE IF NOT EXISTS workflow_definitions (
         workflow_id  TEXT PRIMARY KEY,
         def_json     TEXT NOT NULL,
         updated_at   REAL NOT NULL
       )|};
    {|CREATE TABLE IF NOT EXISTS workflow_instances (
         instance_id       TEXT PRIMARY KEY,
         business_key      TEXT UNIQUE,
         definition_id     TEXT NOT NULL,
         definition_version INTEGER NOT NULL,
         phase             TEXT NOT NULL,
         state_version     INTEGER NOT NULL,
         fencing_token     INTEGER NOT NULL,
         updated_at        REAL NOT NULL,
         store_json        TEXT NOT NULL
       )|};
    {|CREATE TABLE IF NOT EXISTS conversation_messages (
         message_id   INTEGER PRIMARY KEY,
         session_id   TEXT NOT NULL,
         seq          INTEGER NOT NULL,
         text         TEXT NOT NULL DEFAULT '',
         message_json TEXT NOT NULL,
         tool_call_id TEXT GENERATED ALWAYS AS (json_extract(message_json, '$.tool_call_id')) VIRTUAL,
         UNIQUE (session_id, seq)
       )|};
    {|CREATE TABLE IF NOT EXISTS approvals (
         run_id       TEXT PRIMARY KEY,
         agent_id     TEXT NOT NULL,
         payload      TEXT NOT NULL,
         created_at   REAL NOT NULL,
         expires_at   REAL NOT NULL
       )|};
    {|CREATE TABLE IF NOT EXISTS invoke_checkpoints (
         invoke_id    TEXT PRIMARY KEY,
         state_json   TEXT NOT NULL,
         updated_at   REAL NOT NULL
       )|};
    {|CREATE TABLE IF NOT EXISTS invoke_leases (
         invoke_id    TEXT PRIMARY KEY,
         owner        TEXT NOT NULL,
         pid          INTEGER NOT NULL,
         expires_at   REAL NOT NULL
       )|};
    {|CREATE TABLE IF NOT EXISTS deleted_sessions (
         session_id TEXT PRIMARY KEY,
         deleted_at REAL NOT NULL
       )|};
  ] in
  (match List.find_map (fun sql ->
     match exec_sql db sql with
     | Result.Error e -> Some (Result.Error e)
     | Ok () -> None
   ) core_statements with
   | Some e -> e
   | None ->
     add_column_if_missing db "events" "session_id" "TEXT NOT NULL DEFAULT ''";
     add_column_if_missing db "events" "actions_json" "TEXT";
     add_column_if_missing db "events" "scope" "TEXT";
     add_column_if_missing db "conversations" "scope" "TEXT";
     add_column_if_missing db "conversations" "storage_version" "INTEGER NOT NULL DEFAULT 1";
     add_column_if_missing db "conversations" "writer_epoch" "TEXT";
      (match migrate_conversation_messages db with
       | Result.Error e -> Result.Error e
       | Ok () ->
         (* v3 databases created before the tool-result lookup was added need
            the generated column. It computes from message_json, so no backfill
            is required; the index below builds from it. *)
         add_column_if_missing db "conversation_messages" "tool_call_id"
           "TEXT GENERATED ALWAYS AS (json_extract(message_json, '$.tool_call_id')) VIRTUAL";
         if not (column_exists db "conversation_messages" "tool_call_id") then
           Result.Error
             (Internal "conversation_messages.tool_call_id migration failed")
         else
         (match init_conversation_search db with
          | Result.Error e -> Result.Error e
          | Ok () ->
            let indexes = [
              {|CREATE INDEX IF NOT EXISTS idx_events_task_id ON events(task_id, timestamp)|};
              {|CREATE INDEX IF NOT EXISTS idx_events_session_id ON events(session_id, timestamp)|};
              {|CREATE INDEX IF NOT EXISTS idx_events_scope ON events(scope)|};
              {|CREATE INDEX IF NOT EXISTS idx_conversations_scope ON conversations(scope)|};
              {|CREATE INDEX IF NOT EXISTS conv_updated ON conversations(updated_at DESC)|};
              {|CREATE INDEX IF NOT EXISTS idx_conversation_messages_tool_call ON conversation_messages(session_id, tool_call_id)|};
              {|CREATE INDEX IF NOT EXISTS idx_approvals_expires ON approvals(expires_at)|};
              {|CREATE INDEX IF NOT EXISTS idx_approvals_agent ON approvals(agent_id)|};
              {|CREATE INDEX IF NOT EXISTS idx_workflow_instances_business_key
                   ON workflow_instances(business_key)|};
              {|CREATE INDEX IF NOT EXISTS idx_workflow_instances_definition
                   ON workflow_instances(definition_id, definition_version)|};
              {|CREATE INDEX IF NOT EXISTS idx_workflow_instances_phase
                   ON workflow_instances(phase, updated_at DESC)|};
            ] in
            List.iter (fun sql -> ignore (exec_sql db sql)) indexes;
            Ok ())))

let _prune_raw db ~ttl_seconds =
  let cutoff = Unix.gettimeofday () -. ttl_seconds in
  exec_sql db (Printf.sprintf "DELETE FROM events WHERE timestamp < %f" cutoff)

let prune_old_events t ~ttl_seconds =
  Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
    _prune_raw t.db ~ttl_seconds)

let default_retention_ttl = 7. *. 24. *. 60. *. 60.

(* -------------------------------------------------------------------------- *)
(* Connection init                                                       *)
(* -------------------------------------------------------------------------- *)

let make_handle db = {
  db;
  mutex = Eio.Mutex.create ();
  writer_epoch = new_writer_epoch ();
  pending_retirements = Hashtbl.create 4;
  saved_messages = Hashtbl.create 8;
}

let create ?(retention_ttl = default_retention_ttl) db_path =
  let db = Sqlite3.db_open db_path in
  ignore (exec_sql db "PRAGMA journal_mode=WAL");
  match init_schema db with
  | Ok () ->
    (match retention_ttl with
     | ttl when ttl > 0.0 ->
       (match _prune_raw db ~ttl_seconds:ttl with
        | Ok () -> Ok (make_handle db)
        | Result.Error e ->
          ignore (Sqlite3.db_close db);
          Result.Error e)
     | _ -> Ok (make_handle db))
  | Result.Error e ->
    (if not (Sqlite3.db_close db) then
       Logs.err (fun m -> m "sqlite_persistence: db_close failed during create error path"));
    Result.Error e

let close t =
  Hashtbl.reset t.saved_messages;
  if not (Sqlite3.db_close t.db) then
    Logs.err (fun m -> m "sqlite_persistence: db_close failed")

(* -------------------------------------------------------------------------- *)
(* Event extraction helpers                                                *)
(* -------------------------------------------------------------------------- *)

let extract_task_id = Persistence_common.extract_task_id
let extract_session_id = Persistence_common.extract_session_id

(* -------------------------------------------------------------------------- *)
(* Invoke leases (PAR-53d)                                                 *)
(* -------------------------------------------------------------------------- *)

(* Ownership of an in-flight durable invoke. A lease is claimed when it is
   free, expired, already ours, or held by a process that is gone; the
   takeover is a compare-and-swap so two runtimes cannot both win it. *)

let list_invoke_leases t =
  Eio.Mutex.use_ro t.mutex (fun () ->
    let stmt =
      Sqlite3.prepare t.db
        "SELECT invoke_id, owner, pid, expires_at FROM invoke_leases \
         ORDER BY expires_at ASC"
    in
    let acc = ref [] in
    let stop = ref false in
    let error = ref None in
    while not !stop do
      match Sqlite3.step stmt with
      | Sqlite3.Rc.ROW ->
        let lease : invoke_lease = {
          invoke_id = Sqlite3.column_text stmt 0;
          owner = Sqlite3.column_text stmt 1;
          pid = Sqlite3.column_int stmt 2;
          expires_at = Sqlite3.column_double stmt 3;
        } in
        acc := lease :: !acc
      | Sqlite3.Rc.DONE -> stop := true
      | rc ->
        stop := true;
        error := Some (Result.Error (Internal
            (Printf.sprintf "list_invoke_leases: %s" (Sqlite3.Rc.to_string rc))))
    done;
    let _ = Sqlite3.finalize stmt in
    match !error with
    | Some e -> e
    | None -> Ok (List.rev !acc)
  )

let release_invoke_lease t ~invoke_id ~owner =
  Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
    let stmt =
      Sqlite3.prepare t.db
        "DELETE FROM invoke_leases WHERE invoke_id = ? AND owner = ?"
    in
    let _ = Sqlite3.bind_text stmt 1 invoke_id in
    let _ = Sqlite3.bind_text stmt 2 owner in
    let _ = Sqlite3.step stmt in
    let _ = Sqlite3.finalize stmt in
    Ok ()
  )

let claim_invoke_lease t ~invoke_id ~owner ~pid ~ttl =
  Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
    let now = Unix.gettimeofday () in
    let expires_at = now +. ttl in
    let read_row () =
      let stmt =
        Sqlite3.prepare t.db
          "SELECT owner, pid, expires_at FROM invoke_leases WHERE invoke_id = ?"
      in
      let _ = Sqlite3.bind_text stmt 1 invoke_id in
      let row =
        match Sqlite3.step stmt with
        | Sqlite3.Rc.ROW ->
          Some (Sqlite3.column_text stmt 0,
                Sqlite3.column_int stmt 1,
                Sqlite3.column_double stmt 2)
        | _ -> None
      in
      let _ = Sqlite3.finalize stmt in
      row
    in
    let update_where expected_owner expected_expires =
      (* Compare-and-swap: if another runtime claimed in the meantime, the
         row no longer matches and this update changes nothing. *)
      let stmt =
        Sqlite3.prepare t.db
          "UPDATE invoke_leases SET owner = ?, pid = ?, expires_at = ? \
           WHERE invoke_id = ? AND owner = ? AND expires_at = ?"
      in
      let _ = Sqlite3.bind_text stmt 1 owner in
      let _ = Sqlite3.bind_int stmt 2 pid in
      let _ = Sqlite3.bind_double stmt 3 expires_at in
      let _ = Sqlite3.bind_text stmt 4 invoke_id in
      let _ = Sqlite3.bind_text stmt 5 expected_owner in
      let _ = Sqlite3.bind_double stmt 6 expected_expires in
      let _ = Sqlite3.step stmt in
      let changed = Sqlite3.changes t.db in
      let _ = Sqlite3.finalize stmt in
      changed > 0
    in
    let insert () =
      let stmt =
        Sqlite3.prepare t.db
          "INSERT OR IGNORE INTO invoke_leases \
           (invoke_id, owner, pid, expires_at) VALUES (?, ?, ?, ?)"
      in
      let _ = Sqlite3.bind_text stmt 1 invoke_id in
      let _ = Sqlite3.bind_text stmt 2 owner in
      let _ = Sqlite3.bind_int stmt 3 pid in
      let _ = Sqlite3.bind_double stmt 4 expires_at in
      let _ = Sqlite3.step stmt in
      let changed = Sqlite3.changes t.db in
      let _ = Sqlite3.finalize stmt in
      changed > 0
    in
    match read_row () with
    | None -> Ok (insert ())
    | Some (current_owner, current_pid, current_expires) ->
      let lease : invoke_lease = {
        invoke_id; owner = current_owner; pid = current_pid;
        expires_at = current_expires;
      } in
      if Invoke_lease.is_owned_by ~owner lease
         || Invoke_lease.is_takeable ~now lease then
        Ok (update_where current_owner current_expires)
      else Ok false
  )

(* -------------------------------------------------------------------------- *)
(* Write operations                                                      *)
(* -------------------------------------------------------------------------- *)

let insert_event ?scope db (envelope : event_envelope) =
  let ev = envelope.payload in
  let session_id = extract_session_id envelope in
  let stmt =
    Sqlite3.prepare db
      "INSERT OR IGNORE INTO events (id, task_id, payload, timestamp, idempotency_key, session_id, actions_json, scope) \
       VALUES (?, ?, ?, ?, ?, ?, NULL, ?)"
  in
  let task_id = extract_task_id ev in
  let ts = envelope.metadata.timestamp in
  let id = envelope.id in
  let idem_key = envelope.idempotency_key in
  let json = Yojson.Safe.to_string (event_to_yojson ev) in
  let _ = Sqlite3.bind_text stmt 1 id in
  let _ = Sqlite3.bind_text stmt 2 task_id in
  let _ = Sqlite3.bind_text stmt 3 json in
  let _ = Sqlite3.bind_double stmt 4 ts in
  let _ = Sqlite3.bind_text stmt 5 idem_key in
  let _ = Sqlite3.bind_text stmt 6 session_id in
  let _ = match scope with
    | Some s -> Sqlite3.bind_text stmt 7 s
    | None -> Sqlite3.bind stmt 7 Sqlite3.Data.NULL
  in
  let step_result = Sqlite3.step stmt in
  let _ = Sqlite3.finalize stmt in
  match step_result with
  | Sqlite3.Rc.DONE | Sqlite3.Rc.ROW -> Ok ()
  | rc -> Result.Error (Internal (Printf.sprintf "Event insert: %s" (Sqlite3.Rc.to_string rc)))

let upsert_task_state db (ts : task_state) =
  let stmt =
    Sqlite3.prepare db
      "INSERT OR REPLACE INTO task_states (id, state, updated_at) VALUES (?, ?, ?)"
  in
  let id = Task_id.to_string ts.id in
  let json = Yojson.Safe.to_string (task_state_to_yojson ts) in
  let _ = Sqlite3.bind_text stmt 1 id in
  let _ = Sqlite3.bind_text stmt 2 json in
  let _ = Sqlite3.bind_double stmt 3 ts.updated_at in
  let step_result = Sqlite3.step stmt in
  let _ = Sqlite3.finalize stmt in
  match step_result with
  | Sqlite3.Rc.DONE | Sqlite3.Rc.ROW -> Ok ()
  | rc -> Result.Error (Internal (Printf.sprintf "Task upsert: %s" (Sqlite3.Rc.to_string rc)))

(* -------------------------------------------------------------------------- *)
(* PERSISTENCE_SERVICE implementation                                      *)
(* -------------------------------------------------------------------------- *)

let save_events ?scope t events =
  Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
    with_transaction t (fun () ->
      match
        List.find_opt
          (fun envelope ->
             session_is_deleted t.db (extract_session_id envelope))
          events
      with
      | Some envelope ->
        Result.Error
          (Invalid_input
             (Printf.sprintf "Session was deleted: %s"
                (extract_session_id envelope)))
      | None ->
        let results = List.map (insert_event ?scope t.db) events in
        match
          List.find_map
            (function Result.Error e -> Some e | _ -> None)
            results
        with
        | Some e -> Result.Error e
        | None -> Ok ())
  )

let load_events t task_id =
  Eio.Mutex.use_ro t.mutex (fun () ->
    let tid = Task_id.to_string task_id in
    let stmt =
      Sqlite3.prepare t.db
        "SELECT payload FROM events WHERE task_id = ? ORDER BY timestamp ASC"
    in
    let _ = Sqlite3.bind_text stmt 1 tid in
    let acc = ref [] in
    let result =
      let stop = ref false in
      let error = ref None in
      while not !stop do
        match Sqlite3.step stmt with
        | Sqlite3.Rc.ROW ->
          let payload = Sqlite3.column_text stmt 0 in
          (match event_of_yojson (Yojson.Safe.from_string payload) with
          | Ok ev -> acc := ev :: !acc
          | Error _ -> ()
          | exception Yojson.Json_error _ -> ())
        | Sqlite3.Rc.DONE -> stop := true
        | rc ->
          stop := true;
          error := Some (Result.Error (Internal (Printf.sprintf "Load events: %s" (Sqlite3.Rc.to_string rc))))
      done;
      match !error with
      | Some e -> e
      | None -> Ok (List.rev !acc)
    in
    let _ = Sqlite3.finalize stmt in
    result
  )

let load_events_by_session ?scope t session_id =
  Eio.Mutex.use_ro t.mutex (fun () ->
    let sql, bindings = match scope with
      | Some s ->
        ("SELECT payload FROM events WHERE session_id = ? AND scope = ? ORDER BY timestamp ASC",
         [session_id; s])
      | None ->
        ("SELECT payload FROM events WHERE session_id = ? ORDER BY timestamp ASC",
         [session_id])
    in
    let stmt = Sqlite3.prepare t.db sql in
    List.iteri (fun i v ->
      ignore (Sqlite3.bind_text stmt (i + 1) v)
    ) bindings;
    let acc = ref [] in
    let result =
      let stop = ref false in
      let error = ref None in
      while not !stop do
        match Sqlite3.step stmt with
        | Sqlite3.Rc.ROW ->
          let payload = Sqlite3.column_text stmt 0 in
          (match event_of_yojson (Yojson.Safe.from_string payload) with
          | Ok ev -> acc := ev :: !acc
          | Error _ -> ()
          | exception Yojson.Json_error _ -> ())
        | Sqlite3.Rc.DONE -> stop := true
        | rc ->
          stop := true;
          error := Some (Result.Error (Internal (Printf.sprintf "Load events by session: %s" (Sqlite3.Rc.to_string rc))))
      done;
      match !error with
      | Some e -> e
      | None -> Ok (List.rev !acc)
    in
    let _ = Sqlite3.finalize stmt in
    result
  )

let load_sessions ?scope t limit =
  Eio.Mutex.use_ro t.mutex (fun () ->
    let sql = match scope with
      | Some _ ->
        "SELECT session_id, COUNT(*) AS cnt, MIN(timestamp) AS first_at, MAX(timestamp) AS last_at \
         FROM events WHERE scope = ? GROUP BY session_id ORDER BY last_at DESC LIMIT ?"
      | None ->
        "SELECT session_id, COUNT(*) AS cnt, MIN(timestamp) AS first_at, MAX(timestamp) AS last_at \
         FROM events GROUP BY session_id ORDER BY last_at DESC LIMIT ?"
    in
    let stmt = Sqlite3.prepare t.db sql in
    let next_idx = match scope with
      | Some s -> ignore (Sqlite3.bind_text stmt 1 s); 2
      | None -> 1
    in
    let _ = Sqlite3.bind_int stmt next_idx limit in
    let acc = ref [] in
    let result =
      let stop = ref false in
      let error = ref None in
      while not !stop do
        match Sqlite3.step stmt with
        | Sqlite3.Rc.ROW ->
          let session_id = Sqlite3.column_text stmt 0 in
          let count = Sqlite3.column_int stmt 1 in
          let first_at = Sqlite3.column_double stmt 2 in
          let last_at = Sqlite3.column_double stmt 3 in
          acc := { session_id; event_count = count; first_event_at = first_at; last_event_at = last_at } :: !acc
        | Sqlite3.Rc.DONE -> stop := true
        | rc ->
          stop := true;
          error := Some (Result.Error (Internal (Printf.sprintf "Load sessions: %s" (Sqlite3.Rc.to_string rc))))
      done;
      match !error with
      | Some e -> e
      | None -> Ok (List.rev !acc)
    in
    let _ = Sqlite3.finalize stmt in
    result
  )

let collect_text_column t sql bind =
  try
    let stmt = Sqlite3.prepare t.db sql in
    let _ = bind stmt in
    let rec loop acc =
      match Sqlite3.step stmt with
      | Sqlite3.Rc.ROW ->
        loop (Sqlite3.column_text stmt 0 :: acc)
      | Sqlite3.Rc.DONE ->
        let _ = Sqlite3.finalize stmt in
        Ok (List.rev acc)
      | rc ->
        let _ = Sqlite3.finalize stmt in
        Result.Error
          (Internal
             (Printf.sprintf "session delete query: %s"
                (Sqlite3.Rc.to_string rc)))
    in
    loop []
  with
  | Sqlite3.Error msg | Sqlite3.SqliteError msg ->
    Result.Error (Internal ("session delete query: " ^ msg))

let exec_delete_count t sql bind =
  try
    let stmt = Sqlite3.prepare t.db sql in
    let _ = bind stmt in
    let rc = Sqlite3.step stmt in
    let changes = Sqlite3.changes t.db in
    let _ = Sqlite3.finalize stmt in
    match rc with
    | Sqlite3.Rc.DONE | Sqlite3.Rc.ROW -> Ok changes
    | rc ->
      Result.Error
        (Internal
           (Printf.sprintf "session delete: %s" (Sqlite3.Rc.to_string rc)))
  with
  | Sqlite3.Error msg | Sqlite3.SqliteError msg ->
    Result.Error (Internal ("session delete: " ^ msg))

let delete_session t session_id =
  if String.trim session_id = "" then
    Result.Error (Invalid_input "session_id must not be empty")
  else
    Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
      let result =
        with_transaction t (fun () ->
          let ( let* ) = Result.bind in
          let* invoke_ids =
            collect_text_column t
              "SELECT invoke_id FROM invoke_checkpoints \
               WHERE json_extract(state_json, '$.session_id') = ? \
               ORDER BY invoke_id"
              (fun stmt -> Sqlite3.bind_text stmt 1 session_id)
          in
          let* approval_run_ids =
            collect_text_column t
              "SELECT DISTINCT \
                 json_extract(state_json, '$.pending_approval.approval_id') \
               FROM invoke_checkpoints \
               WHERE json_extract(state_json, '$.session_id') = ? \
                 AND json_extract(state_json, '$.pending_approval') IS NOT NULL"
              (fun stmt -> Sqlite3.bind_text stmt 1 session_id)
          in
          let* task_states_deleted =
            exec_delete_count t
              "DELETE FROM task_states WHERE id IN \
                 (SELECT DISTINCT task_id FROM events WHERE session_id = ?)"
              (fun stmt -> Sqlite3.bind_text stmt 1 session_id)
          in
          let* approvals_deleted =
            List.fold_left
              (fun acc run_id ->
                 let* total = acc in
                 let* deleted =
                   exec_delete_count t
                     "DELETE FROM approvals WHERE run_id = ?"
                     (fun stmt -> Sqlite3.bind_text stmt 1 run_id)
                 in
                 Ok (total + deleted))
              (Ok 0) approval_run_ids
          in
          let* invoke_leases_deleted =
            List.fold_left
              (fun acc invoke_id ->
                 let* total = acc in
                 let* deleted =
                   exec_delete_count t
                     "DELETE FROM invoke_leases WHERE invoke_id = ?"
                     (fun stmt -> Sqlite3.bind_text stmt 1 invoke_id)
                 in
                 Ok (total + deleted))
              (Ok 0) invoke_ids
          in
          let* invoke_checkpoints_deleted =
            List.fold_left
              (fun acc invoke_id ->
                 let* total = acc in
                 let* deleted =
                   exec_delete_count t
                     "DELETE FROM invoke_checkpoints WHERE invoke_id = ?"
                     (fun stmt -> Sqlite3.bind_text stmt 1 invoke_id)
                 in
                 Ok (total + deleted))
              (Ok 0) invoke_ids
          in
          let* events_deleted =
            exec_delete_count t
              "DELETE FROM events WHERE session_id = ?"
              (fun stmt -> Sqlite3.bind_text stmt 1 session_id)
          in
          let* conversation_messages_deleted =
            exec_delete_count t
              "DELETE FROM conversation_messages WHERE session_id = ?"
              (fun stmt -> Sqlite3.bind_text stmt 1 session_id)
          in
          let* conversations_deleted =
            exec_delete_count t
              "DELETE FROM conversations WHERE session_id = ?"
              (fun stmt -> Sqlite3.bind_text stmt 1 session_id)
          in
          let* () =
            exec_delete_count t
              "INSERT OR REPLACE INTO deleted_sessions(session_id, deleted_at) \
               VALUES (?, ?)"
              (fun stmt ->
                 let _ = Sqlite3.bind_text stmt 1 session_id in
                 Sqlite3.bind_double stmt 2 (Unix.gettimeofday ()))
            |> Result.map (fun _ -> ())
          in
          Ok {
            session_id;
            conversation_deleted = conversations_deleted > 0;
            conversation_messages_deleted;
            events_deleted;
            task_states_deleted;
            invoke_checkpoints_deleted;
            invoke_leases_deleted;
            approvals_deleted;
            invoke_ids;
            approval_run_ids;
          })
      in
      (match result with
       | Ok _ as ok ->
         Hashtbl.remove t.saved_messages session_id;
         ok
       | Error _ as e -> e)
    )

let load_recent_events t limit =
  Eio.Mutex.use_ro t.mutex (fun () ->
    let stmt =
      Sqlite3.prepare t.db
        "SELECT payload FROM events ORDER BY timestamp DESC LIMIT ?"
    in
    let _ = Sqlite3.bind_int stmt 1 limit in
    let acc = ref [] in
    let result =
      let stop = ref false in
      let error = ref None in
      while not !stop do
        match Sqlite3.step stmt with
        | Sqlite3.Rc.ROW ->
          let payload = Sqlite3.column_text stmt 0 in
          (match event_of_yojson (Yojson.Safe.from_string payload) with
          | Ok ev -> acc := ev :: !acc
          | Error _ -> ()
          | exception Yojson.Json_error _ -> ())
        | Sqlite3.Rc.DONE -> stop := true
        | rc ->
          stop := true;
          error := Some (Result.Error (Internal (Printf.sprintf "Load recent: %s" (Sqlite3.Rc.to_string rc))))
      done;
      match !error with
      | Some e -> e
      | None -> Ok (List.rev !acc)
    in
    let _ = Sqlite3.finalize stmt in
    result
  )

let save_task_state t ts =
  Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
    upsert_task_state t.db ts
  )

let load_task_state t task_id =
  Eio.Mutex.use_ro t.mutex (fun () ->
    let tid = Task_id.to_string task_id in
    let stmt =
      Sqlite3.prepare t.db "SELECT state FROM task_states WHERE id = ?"
    in
    let _ = Sqlite3.bind_text stmt 1 tid in
    let result =
      match Sqlite3.step stmt with
      | Sqlite3.Rc.ROW ->
        let state_json = Sqlite3.column_text stmt 0 in
        (match task_state_of_yojson (Yojson.Safe.from_string state_json) with
        | Ok ts -> Ok (Some ts)
        | Error msg ->
          Result.Error (Internal (Printf.sprintf "Task state decode: %s" msg)))
      | Sqlite3.Rc.DONE -> Ok None
      | rc -> Result.Error (Internal (Printf.sprintf "Load task state: %s" (Sqlite3.Rc.to_string rc)))
    in
    let _ = Sqlite3.finalize stmt in
    result
  )

(* -------------------------------------------------------------------------- *)
(* Workflow state persistence                                             *)
(* -------------------------------------------------------------------------- *)

let upsert_workflow_state db run_id status checkpoint =
  let id = Workflow_run_id.to_string run_id in
  let status_str = match status with
    | Wf_pending -> "pending"
    | Wf_running -> "running"
    | Wf_suspended _ -> "suspended"
    | Wf_completed _ -> "completed"
    | Wf_failed _ -> "failed"
  in
  let checkpoint_json = match checkpoint with
    | Some cp -> Some (Yojson.Safe.to_string (workflow_checkpoint_to_yojson cp))
    | None -> None
  in
  let now = Unix.gettimeofday () in
  let stmt =
    Sqlite3.prepare db
      "INSERT OR REPLACE INTO workflow_states (id, workflow_id, status, checkpoint, updated_at) \
       VALUES (?, ?, ?, ?, ?)"
  in
  let _ = Sqlite3.bind_text stmt 1 id in
  let _ = Sqlite3.bind_text stmt 2 id in
  let _ = Sqlite3.bind_text stmt 3 status_str in
   (match checkpoint_json with
    | Some json ->
      (match Sqlite3.bind_text stmt 4 json with
       | Sqlite3.Rc.OK -> ()
       | rc -> Logs.err (fun m -> m "sqlite_persistence: bind_text failed: %s" (Sqlite3.Rc.to_string rc)))
    | None ->
      (match Sqlite3.bind stmt 4 Sqlite3.Data.NULL with
       | Sqlite3.Rc.OK -> ()
       | rc -> Logs.err (fun m -> m "sqlite_persistence: bind failed: %s" (Sqlite3.Rc.to_string rc))));
  let _ = Sqlite3.bind_double stmt 5 now in
  let step_result = Sqlite3.step stmt in
  let _ = Sqlite3.finalize stmt in
  match step_result with
  | Sqlite3.Rc.DONE | Sqlite3.Rc.ROW -> Ok ()
  | rc -> Result.Error (Internal (Printf.sprintf "Workflow state upsert: %s" (Sqlite3.Rc.to_string rc)))

let load_workflow_state_from_db db run_id =
  let id = Workflow_run_id.to_string run_id in
  let stmt =
    Sqlite3.prepare db "SELECT checkpoint FROM workflow_states WHERE id = ?"
  in
  let _ = Sqlite3.bind_text stmt 1 id in
  let result =
    match Sqlite3.step stmt with
    | Sqlite3.Rc.ROW ->
      (match Sqlite3.column stmt 0 with
       | Sqlite3.Data.TEXT json ->
         (match workflow_checkpoint_of_yojson (Yojson.Safe.from_string json) with
          | Ok cp -> Ok (Some cp)
          | Error msg ->
            Result.Error (Internal (Printf.sprintf "Workflow checkpoint decode: %s" msg)))
       | Sqlite3.Data.NULL -> Ok None
       | _ -> Result.Error (Internal "Workflow checkpoint: unexpected column type"))
    | Sqlite3.Rc.DONE -> Ok None
    | rc -> Result.Error (Internal (Printf.sprintf "Load workflow state: %s" (Sqlite3.Rc.to_string rc)))
  in
  let _ = Sqlite3.finalize stmt in
  result

let save_workflow_state t run_id status checkpoint =
  Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
    upsert_workflow_state t.db run_id status checkpoint
  )

let load_workflow_state t run_id =
  Eio.Mutex.use_ro t.mutex (fun () ->
    load_workflow_state_from_db t.db run_id
  )

(* Both suspended and still-running runs can be recovered: the first has a
   checkpoint written at the suspension point, the second was interrupted by a
   crash and has whatever the last completed step wrote. *)
 let load_recoverable_runs t =
  Eio.Mutex.use_ro t.mutex (fun () ->
    let stmt =
      Sqlite3.prepare t.db
        "SELECT id, status, checkpoint FROM workflow_states \
         WHERE status IN ('suspended', 'running')"
    in
    let acc = ref [] in
    let result =
      let stop = ref false in
      let error = ref None in
      while not !stop do
        match Sqlite3.step stmt with
        | Sqlite3.Rc.ROW ->
          let id_str = Sqlite3.column_text stmt 0 in
          let status_str = Sqlite3.column_text stmt 1 in
          let checkpoint_json = Sqlite3.column_text stmt 2 in
          let run_id = Workflow_run_id.of_string id_str in
          (* A running row may have no checkpoint at all: the writer died before
             the first step finished. [Wf_running] carries no payload, so there
             is nothing to decode — decoding the empty column is what turned a
             recoverable row into a startup crash. *)
          if status_str = "running" then
            acc := (run_id, Wf_running) :: !acc
          else
            (* A corrupt row must not take startup down with it. *)
            (match
               try workflow_checkpoint_of_yojson (Yojson.Safe.from_string checkpoint_json)
               with _ -> Error "invalid JSON"
             with
             | Ok cp -> acc := (run_id, Wf_suspended cp) :: !acc
             | Error msg ->
               Logs.err (fun m -> m "load_recoverable_runs: skipping run %s, decode error: %s"
                            id_str msg))
        | Sqlite3.Rc.DONE -> stop := true
        | rc ->
          stop := true;
          error := Some (Result.Error (Internal (Printf.sprintf "Load recoverable runs: %s" (Sqlite3.Rc.to_string rc))))
      done;
      match !error with
      | Some e -> e
      | None -> Ok (List.rev !acc)
    in
    let _ = Sqlite3.finalize stmt in
    result
  )

let save_workflow_def t (workflow_id : string) (def_json : Yojson.Safe.t) =
  Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
    let json = Yojson.Safe.to_string def_json in
    let now = Unix.gettimeofday () in
    let stmt =
      Sqlite3.prepare t.db
        "INSERT OR REPLACE INTO workflow_definitions (workflow_id, def_json, updated_at) \
         VALUES (?, ?, ?)"
    in
    let _ = Sqlite3.bind_text stmt 1 workflow_id in
    let _ = Sqlite3.bind_text stmt 2 json in
    let _ = Sqlite3.bind_double stmt 3 now in
    let step_result = Sqlite3.step stmt in
    let _ = Sqlite3.finalize stmt in
    match step_result with
    | Sqlite3.Rc.DONE | Sqlite3.Rc.ROW -> Ok ()
    | rc -> Result.Error (Internal (Printf.sprintf "workflow_def upsert: %s" (Sqlite3.Rc.to_string rc)))
  )

let load_all_workflow_defs t =
  Eio.Mutex.use_ro t.mutex (fun () ->
    let stmt =
      Sqlite3.prepare t.db
        "SELECT workflow_id, def_json FROM workflow_definitions"
    in
    let acc = ref [] in
    let result =
      let stop = ref false in
      let error = ref None in
      while not !stop do
        match Sqlite3.step stmt with
        | Sqlite3.Rc.ROW ->
          let id_str = Sqlite3.column_text stmt 0 in
          let def_json = Sqlite3.column_text stmt 1 in
          acc := (id_str, Yojson.Safe.from_string def_json) :: !acc
        | Sqlite3.Rc.DONE -> stop := true
        | rc ->
          stop := true;
          error := Some (Result.Error (Internal (Printf.sprintf "Load workflow defs: %s" (Sqlite3.Rc.to_string rc))))
      done;
      match !error with
      | Some e -> e
      | None -> Ok (List.rev !acc)
    in
    let _ = Sqlite3.finalize stmt in
    result
  )

(* -------------------------------------------------------------------------- *)
(* Durable workflow instance stores                                           *)
(* -------------------------------------------------------------------------- *)

let workflow_phase_to_string = function
  | Instance_active -> "active"
  | Instance_waiting -> "waiting"
  | Instance_suspended -> "suspended"
  | Instance_completed -> "completed"
  | Instance_failed -> "failed"
  | Instance_cancelled -> "cancelled"

let workflow_store_of_json json =
  match workflow_store_of_yojson json with
  | Ok store -> Ok store
  | Error msg -> Result.Error (Internal ("workflow store decode: " ^ msg))

let load_workflow_store_row db instance_id =
  let stmt =
    Sqlite3.prepare db
      "SELECT store_json FROM workflow_instances WHERE instance_id = ?"
  in
  let _ = Sqlite3.bind_text stmt 1 instance_id in
  let result =
    match Sqlite3.step stmt with
    | Sqlite3.Rc.ROW ->
      (match Sqlite3.column stmt 0 with
       | Sqlite3.Data.TEXT json ->
         (try
            match workflow_store_of_json (Yojson.Safe.from_string json) with
            | Ok store -> Ok (Some store)
            | Error _ as e -> e
          with exn ->
            Result.Error
              (Internal
                 ("workflow store JSON: " ^ Printexc.to_string exn)))
       | _ ->
         Result.Error
           (Internal "workflow store: store_json is not TEXT"))
    | Sqlite3.Rc.DONE -> Ok None
    | rc ->
      Result.Error
        (Internal
           (Printf.sprintf "load workflow store: %s"
              (Sqlite3.Rc.to_string rc)))
  in
  let _ = Sqlite3.finalize stmt in
  result

let bind_optional_text stmt index = function
  | Some value -> ignore (Sqlite3.bind_text stmt index value)
  | None -> ignore (Sqlite3.bind stmt index Sqlite3.Data.NULL)

let update_workflow_store_row db store =
  let instance = store.instance in
  let json = Yojson.Safe.to_string (workflow_store_to_yojson store) in
  let stmt =
    Sqlite3.prepare db
      "UPDATE workflow_instances SET \
         business_key = ?, definition_id = ?, definition_version = ?, \
         phase = ?, state_version = ?, fencing_token = ?, updated_at = ?, \
         store_json = ? \
       WHERE instance_id = ?"
  in
  bind_optional_text stmt 1 instance.business_key;
  let _ = Sqlite3.bind_text stmt 2 instance.definition_id in
  let _ = Sqlite3.bind_int stmt 3 instance.definition_version in
  let _ = Sqlite3.bind_text stmt 4 (workflow_phase_to_string instance.phase) in
  let _ = Sqlite3.bind_int stmt 5 instance.state_version in
  let _ = Sqlite3.bind_int stmt 6 instance.fencing_token in
  let _ = Sqlite3.bind_double stmt 7 instance.updated_at in
  let _ = Sqlite3.bind_text stmt 8 json in
  let _ = Sqlite3.bind_text stmt 9 instance.instance_id in
  let rc = Sqlite3.step stmt in
  let changes = Sqlite3.changes db in
  let _ = Sqlite3.finalize stmt in
  match rc with
  | Sqlite3.Rc.DONE when changes = 1 -> Ok ()
  | Sqlite3.Rc.DONE ->
    Result.Error (Invalid_input "workflow instance was not found")
  | rc ->
    Result.Error
      (Internal
         (Printf.sprintf "update workflow store: %s"
            (Sqlite3.Rc.to_string rc)))

let create_workflow_store t (store : workflow_store) =
  Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
    with_transaction t (fun () ->
      let instance = store.instance in
      let json = Yojson.Safe.to_string (workflow_store_to_yojson store) in
      let stmt =
        Sqlite3.prepare t.db
          "INSERT INTO workflow_instances \
             (instance_id, business_key, definition_id, definition_version, \
              phase, state_version, fencing_token, updated_at, store_json) \
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)"
      in
      let _ = Sqlite3.bind_text stmt 1 instance.instance_id in
      bind_optional_text stmt 2 instance.business_key;
      let _ = Sqlite3.bind_text stmt 3 instance.definition_id in
      let _ = Sqlite3.bind_int stmt 4 instance.definition_version in
      let _ = Sqlite3.bind_text stmt 5 (workflow_phase_to_string instance.phase) in
      let _ = Sqlite3.bind_int stmt 6 instance.state_version in
      let _ = Sqlite3.bind_int stmt 7 instance.fencing_token in
      let _ = Sqlite3.bind_double stmt 8 instance.updated_at in
      let _ = Sqlite3.bind_text stmt 9 json in
      let rc = Sqlite3.step stmt in
      let _ = Sqlite3.finalize stmt in
      match rc with
      | Sqlite3.Rc.DONE -> Ok ()
      | Sqlite3.Rc.CONSTRAINT ->
        Result.Error
          (Invalid_input
             (Printf.sprintf
                "workflow instance or business key already exists: %s"
                instance.instance_id))
      | rc ->
        Result.Error
          (Internal
             (Printf.sprintf "create workflow store: %s"
                (Sqlite3.Rc.to_string rc)))))

let load_workflow_store t instance_id =
  Eio.Mutex.use_ro t.mutex (fun () ->
    load_workflow_store_row t.db instance_id)

let list_workflow_stores t =
  Eio.Mutex.use_ro t.mutex (fun () ->
    let stmt =
      Sqlite3.prepare t.db
        "SELECT store_json FROM workflow_instances \
         ORDER BY updated_at DESC, instance_id ASC"
    in
    let acc = ref [] in
    let stop = ref false in
    let error = ref None in
    while not !stop do
      match Sqlite3.step stmt with
      | Sqlite3.Rc.ROW ->
        let json = Sqlite3.column_text stmt 0 in
        (match
           try workflow_store_of_json (Yojson.Safe.from_string json)
           with exn ->
             Result.Error
               (Internal
                  ("workflow store JSON: " ^ Printexc.to_string exn))
         with
         | Ok store -> acc := store :: !acc
         | Result.Error e ->
           stop := true;
           error := Some (Result.Error e))
      | Sqlite3.Rc.DONE -> stop := true
      | rc ->
        stop := true;
        error :=
          Some
            (Result.Error
               (Internal
                  (Printf.sprintf "list workflow stores: %s"
                     (Sqlite3.Rc.to_string rc))))
    done;
    let _ = Sqlite3.finalize stmt in
    match !error with
    | Some e -> e
    | None -> Ok (List.rev !acc))

let merge_by_id existing incoming get_id =
  let incoming_table = Hashtbl.create (List.length incoming) in
  List.iter (fun item -> Hashtbl.replace incoming_table (get_id item) item)
    incoming;
  let kept =
    List.map
      (fun item ->
         match Hashtbl.find_opt incoming_table (get_id item) with
         | Some updated -> updated
         | None -> item)
      existing
  in
  let existing_ids = Hashtbl.create (List.length existing) in
  List.iter (fun item -> Hashtbl.replace existing_ids (get_id item) ())
    existing;
  kept @
  List.filter
    (fun item -> not (Hashtbl.mem existing_ids (get_id item)))
    incoming

let commit_workflow_store t ~expected_fencing_token (store : workflow_store) =
  Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
    with_transaction t (fun () ->
      match load_workflow_store_row t.db store.instance.instance_id with
      | Error _ as e -> e
      | Ok None ->
        Result.Error
          (Invalid_input
             (Printf.sprintf "workflow instance not found: %s"
                store.instance.instance_id))
      | Ok (Some current) ->
        if current.instance.fencing_token <> expected_fencing_token then
          Result.Error
            (Invalid_input
               (Printf.sprintf
                  "workflow fencing token mismatch for %s (expected %d, current %d)"
                  store.instance.instance_id expected_fencing_token
                  current.instance.fencing_token))
        else
          let commands =
            merge_by_id current.commands store.commands
              (fun command -> command.command_id)
          in
          let inbox =
            merge_by_id current.inbox store.inbox
              (fun event -> event.event_id)
          in
          let merged = {
            store with
            commands = commands;
            inbox = inbox;
          } in
          update_workflow_store_row t.db merged))

let append_workflow_command t (command : workflow_command) =
  if String.trim command.idempotency_key = "" then
    Result.Error (Invalid_input "workflow command idempotency key is empty")
  else
    Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
      with_transaction t (fun () ->
        match load_workflow_store_row t.db command.instance_id with
        | Error _ as e -> e
        | Ok None ->
          Result.Error
            (Invalid_input
               (Printf.sprintf "workflow instance not found: %s"
                  command.instance_id))
        | Ok (Some store) ->
          match
            List.find_opt
              (fun (existing : workflow_command) ->
                 existing.idempotency_key = command.idempotency_key)
              store.commands
          with
          | Some existing -> Ok existing
          | None ->
            let max_sequence =
              List.fold_left
                (fun acc (existing : workflow_command) ->
                   max acc existing.sequence)
                0 store.commands
            in
            let sequence =
              if command.sequence = 0 then max_sequence + 1
              else if command.sequence <= max_sequence then
                -1
              else command.sequence
            in
            if sequence < 0 then
              Result.Error
                (Invalid_input
                   (Printf.sprintf
                      "workflow command sequence %d is not after %d"
                      command.sequence max_sequence))
            else
              let stored = {
                command with
                sequence;
                status = Command_pending;
                result = None;
                error = None;
                processed_at = None;
              } in
              let store = {
                store with commands = store.commands @ [stored];
              } in
              (match update_workflow_store_row t.db store with
               | Ok () -> Ok stored
               | Error _ as e -> e)))

let append_workflow_inbox_event t (event : workflow_inbox_event) =
  if String.trim event.idempotency_key = "" then
    Result.Error (Invalid_input "workflow event idempotency key is empty")
  else
    Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
      with_transaction t (fun () ->
        match load_workflow_store_row t.db event.instance_id with
        | Error _ as e -> e
        | Ok None ->
          Result.Error
            (Invalid_input
               (Printf.sprintf "workflow instance not found: %s"
                  event.instance_id))
        | Ok (Some store) ->
          match
            List.find_opt
              (fun (existing : workflow_inbox_event) ->
                 existing.idempotency_key = event.idempotency_key)
              store.inbox
          with
          | Some existing -> Ok existing
          | None ->
            let max_sequence =
              List.fold_left
                (fun acc (existing : workflow_inbox_event) ->
                   max acc existing.sequence)
                0 store.inbox
            in
            let sequence =
              if event.sequence = 0 then max_sequence + 1
              else if event.sequence <= max_sequence then -1
              else event.sequence
            in
            if sequence < 0 then
              Result.Error
                (Invalid_input
                   (Printf.sprintf
                      "workflow event sequence %d is not after %d"
                      event.sequence max_sequence))
            else
              let stored = {
                event with
                sequence;
                status = Inbox_pending;
                error = None;
                consumed_at = None;
              } in
              let store = { store with inbox = store.inbox @ [stored] } in
              (match update_workflow_store_row t.db store with
               | Ok () -> Ok stored
               | Error _ as e -> e)))

let claim_workflow_lease t ~instance_id ~owner ~pid ~ttl =
  Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
    with_transaction t (fun () ->
      match load_workflow_store_row t.db instance_id with
      | Error _ as e -> e
      | Ok None ->
        Result.Error
          (Invalid_input
             (Printf.sprintf "workflow instance not found: %s" instance_id))
      | Ok (Some store) ->
        let now = Unix.gettimeofday () in
        let lease_active =
          match store.instance.lease_expires_at with
          | Some expires_at -> expires_at > now
          | None -> false
        in
        if lease_active then
          Result.Error
            (Invalid_input
               (Printf.sprintf
                  "workflow instance %s lease is held by %s until %.3f"
                  instance_id
                  (Option.value store.instance.lease_owner ~default:"unknown")
                  (Option.value store.instance.lease_expires_at ~default:0.0)))
        else
          let token = store.instance.fencing_token + 1 in
          let instance = {
            store.instance with
            fencing_token = token;
            lease_owner = Some owner;
            lease_pid = Some pid;
            lease_expires_at = Some (now +. ttl);
            updated_at = now;
          } in
          let claimed = { store with instance } in
          (match update_workflow_store_row t.db claimed with
           | Ok () -> Ok claimed
           | Error _ as e -> e)))

let release_workflow_lease t ~instance_id ~owner =
  Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
    with_transaction t (fun () ->
      match load_workflow_store_row t.db instance_id with
      | Error _ as e -> e
      | Ok None -> Ok ()
      | Ok (Some store) ->
        if store.instance.lease_owner <> Some owner then Ok ()
        else
          let now = Unix.gettimeofday () in
          let instance = {
            store.instance with
            lease_owner = None;
            lease_pid = None;
            lease_expires_at = None;
            updated_at = now;
          } in
          update_workflow_store_row t.db { store with instance }))

(* -------------------------------------------------------------------------- *)
(* Approval persistence (HITL pending approvals)                             *)
(* -------------------------------------------------------------------------- *)

let save_pending_approval t ~run_id ~agent_id ~payload ~expires_at =
  Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
    let json = Yojson.Safe.to_string payload in
    let now = Unix.gettimeofday () in
    let stmt =
      Sqlite3.prepare t.db
        "INSERT OR REPLACE INTO approvals (run_id, agent_id, payload, created_at, expires_at) \
         VALUES (?, ?, ?, ?, ?)"
    in
    let _ = Sqlite3.bind_text stmt 1 run_id in
    let _ = Sqlite3.bind_text stmt 2 agent_id in
    let _ = Sqlite3.bind_text stmt 3 json in
    let _ = Sqlite3.bind_double stmt 4 now in
    let _ = Sqlite3.bind_double stmt 5 expires_at in
    let step_result = Sqlite3.step stmt in
    let _ = Sqlite3.finalize stmt in
    match step_result with
    | Sqlite3.Rc.DONE | Sqlite3.Rc.ROW -> Ok ()
    | rc -> Result.Error (Internal (Printf.sprintf "save_pending_approval: %s" (Sqlite3.Rc.to_string rc)))
  )

(** Load a pending approval by [run_id].
    Returns [None] if not found OR if expired (auto-expiry on read).
    Expired rows are cleaned up lazily. *)
let load_pending_approval t ~run_id =
  Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
    let now = Unix.gettimeofday () in
    let stmt =
      Sqlite3.prepare t.db
        "SELECT payload, expires_at FROM approvals WHERE run_id = ?"
    in
    let _ = Sqlite3.bind_text stmt 1 run_id in
    let result =
      match Sqlite3.step stmt with
      | Sqlite3.Rc.ROW ->
        let payload_str = Sqlite3.column_text stmt 0 in
        let expires_at = Sqlite3.column_double stmt 1 in
        if expires_at < now then begin
          (* Auto-expire: delete the stale row *)
          let _ = Sqlite3.finalize stmt in
          let del_stmt = Sqlite3.prepare t.db "DELETE FROM approvals WHERE run_id = ?" in
          let _ = Sqlite3.bind_text del_stmt 1 run_id in
          let _ = Sqlite3.step del_stmt in
          let _ = Sqlite3.finalize del_stmt in
          Ok None
        end else begin
          let _ = Sqlite3.finalize stmt in
          (match Yojson.Safe.from_string payload_str with
           | json -> Ok (Some json)
           | exception Yojson.Json_error msg ->
             Result.Error (Internal (Printf.sprintf "load_pending_approval JSON parse: %s" msg)))
        end
      | Sqlite3.Rc.DONE ->
        let _ = Sqlite3.finalize stmt in
        Ok None
      | rc ->
        let _ = Sqlite3.finalize stmt in
        Result.Error (Internal (Printf.sprintf "load_pending_approval: %s" (Sqlite3.Rc.to_string rc)))
    in
    result
  )

let delete_pending_approval t ~run_id =
  Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
    let stmt = Sqlite3.prepare t.db "DELETE FROM approvals WHERE run_id = ?" in
    let _ = Sqlite3.bind_text stmt 1 run_id in
    let step_result = Sqlite3.step stmt in
    let _ = Sqlite3.finalize stmt in
    match step_result with
    | Sqlite3.Rc.DONE | Sqlite3.Rc.ROW -> Ok ()
    | rc -> Result.Error (Internal (Printf.sprintf "delete_pending_approval: %s" (Sqlite3.Rc.to_string rc)))
  )

let list_expired_approvals t ~cutoff =
  Eio.Mutex.use_ro t.mutex (fun () ->
    let stmt =
      Sqlite3.prepare t.db
        "SELECT run_id FROM approvals WHERE expires_at < ?"
    in
    let _ = Sqlite3.bind_double stmt 1 cutoff in
    let acc = ref [] in
    let result =
      let stop = ref false in
      let error = ref None in
      while not !stop do
        match Sqlite3.step stmt with
        | Sqlite3.Rc.ROW ->
          let run_id = Sqlite3.column_text stmt 0 in
          acc := run_id :: !acc
        | Sqlite3.Rc.DONE -> stop := true
        | rc ->
          stop := true;
          error := Some (Result.Error (Internal (Printf.sprintf "list_expired_approvals: %s" (Sqlite3.Rc.to_string rc))))
      done;
      match !error with
      | Some e -> e
      | None -> Ok (List.rev !acc)
    in
    let _ = Sqlite3.finalize stmt in
    result
  )

(* -------------------------------------------------------------------------- *)
(* Durable invoke checkpoints (PAR-mrr)                                       *)
(* -------------------------------------------------------------------------- *)

let save_invoke_checkpoint t (cp : invoke_checkpoint) =
  Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
    with_transaction t (fun () ->
      if session_is_deleted t.db cp.session_id then
        Result.Error
          (Invalid_input
             (Printf.sprintf "Session was deleted: %s" cp.session_id))
      else begin
        let json = Yojson.Safe.to_string (invoke_checkpoint_to_yojson cp) in
        let stmt =
          Sqlite3.prepare t.db
            "INSERT OR REPLACE INTO invoke_checkpoints \
             (invoke_id, state_json, updated_at) VALUES (?, ?, ?)"
        in
        let _ = Sqlite3.bind_text stmt 1 cp.invoke_id in
        let _ = Sqlite3.bind_text stmt 2 json in
        let _ = Sqlite3.bind_double stmt 3 cp.updated_at in
        let step_result = Sqlite3.step stmt in
        let _ = Sqlite3.finalize stmt in
        match step_result with
        | Sqlite3.Rc.DONE | Sqlite3.Rc.ROW -> Ok ()
        | rc ->
          Result.Error
            (Internal
               (Printf.sprintf "save_invoke_checkpoint: %s"
                  (Sqlite3.Rc.to_string rc)))
      end)
  )

(** The raw schema version is readable even when the rest of the payload is
    not: a writer that bumped the schema may also have changed a shape this
    runtime cannot decode. Such a row is newer, not corrupt. *)
let raw_invoke_schema_version state_json =
  match
    try Some (Yojson.Safe.from_string state_json)
    with Yojson.Json_error _ -> None
  with
  | Some (`Assoc _ as json) ->
    (match Yojson.Safe.Util.member "schema_version" json with
     | `Int n -> Some n
     | _ -> None)
  | _ -> None

let newer_invoke_schema_error invoke_id version =
  Result.Error (Invalid_input
    (Printf.sprintf
       "Checkpoint %s was written with schema_version %d, newer than this \
        runtime understands (%d)"
       invoke_id version invoke_checkpoint_schema_version))

(** A row that cannot be decoded is reported, not guessed at: recovery must not
    resume from a checkpoint this runtime does not understand. A newer schema
    is called out as such instead of being misreported as corruption. *)
let load_invoke_checkpoint t invoke_id =
  Eio.Mutex.use_ro t.mutex (fun () ->
    let stmt =
      Sqlite3.prepare t.db
        "SELECT state_json FROM invoke_checkpoints WHERE invoke_id = ? AND state_json <> 'null'"
    in
    let _ = Sqlite3.bind_text stmt 1 invoke_id in
    let result =
      match Sqlite3.step stmt with
      | Sqlite3.Rc.ROW ->
        let state_json = Sqlite3.column_text stmt 0 in
        (match
           try invoke_checkpoint_of_yojson (Yojson.Safe.from_string state_json)
           with Yojson.Json_error msg -> Error msg
         with
         | Ok cp -> Ok (Some cp)
         | Error msg ->
           (match raw_invoke_schema_version state_json with
            | Some version when version > invoke_checkpoint_schema_version ->
              newer_invoke_schema_error invoke_id version
            | _ ->
              Result.Error (Internal
                (Printf.sprintf "load_invoke_checkpoint decode (%s): %s"
                   invoke_id msg))))
      | Sqlite3.Rc.DONE -> Ok None
      | rc ->
        Result.Error (Internal (Printf.sprintf "load_invoke_checkpoint: %s"
                                  (Sqlite3.Rc.to_string rc)))
    in
    let _ = Sqlite3.finalize stmt in
    result
  )

(** Startup scan. A corrupt row must not take the process down (the v0.14
    workflow lesson), so it is logged and skipped; the remaining rows are still
    reported. *)
let list_invoke_checkpoints t =
  Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
    let stmt =
      Sqlite3.prepare t.db
        "SELECT invoke_id, state_json FROM invoke_checkpoints ORDER BY updated_at ASC"
    in
    let acc = ref [] in
    let retired_or_corrupt = ref [] in
    let result =
      let stop = ref false in
      let error = ref None in
      while not !stop do
        match Sqlite3.step stmt with
        | Sqlite3.Rc.ROW ->
          let invoke_id = Sqlite3.column_text stmt 0 in
          let state_json = Sqlite3.column_text stmt 1 in
          if state_json = "null" then
            retired_or_corrupt := (invoke_id, state_json) :: !retired_or_corrupt
          else (match
             try invoke_checkpoint_of_yojson (Yojson.Safe.from_string state_json)
             with Yojson.Json_error msg -> Error msg
           with
           | Ok cp -> acc := cp :: !acc
           | Error msg ->
             (match raw_invoke_schema_version state_json with
              | Some version when version > invoke_checkpoint_schema_version ->
                (* Written by a newer runtime: keep the row so that runtime can
                   still recover it, and so this one can explain the refusal. *)
                Logs.warn (fun m -> m
                  "sqlite_persistence: preserving invoke checkpoint %s with \
                   newer schema_version %d"
                  invoke_id version)
              | _ ->
                retired_or_corrupt := (invoke_id, state_json) :: !retired_or_corrupt;
                Logs.err (fun m -> m
                  "sqlite_persistence: dropping undecodable invoke checkpoint %s: %s"
                  invoke_id msg)))
        | Sqlite3.Rc.DONE -> stop := true
        | rc ->
          stop := true;
          error := Some (Result.Error (Internal
            (Printf.sprintf "list_invoke_checkpoints: %s" (Sqlite3.Rc.to_string rc))))
      done;
      match !error with
      | Some e -> e
      | None -> Ok (List.rev !acc)
    in
    let _ = Sqlite3.finalize stmt in
    (* A second writer may have reused the id since the scan. *)
    List.iter (fun (id, previous) ->
      ignore (exec_delete_count t
        "DELETE FROM invoke_checkpoints WHERE invoke_id = ? AND state_json = ?"
        (fun stmt -> Sqlite3.bind_values stmt [TEXT id; TEXT previous])))
      !retired_or_corrupt;
    result
  )

let mark_checkpoint_retired t invoke_id previous =
  Result.map ignore (exec_delete_count t
    "UPDATE invoke_checkpoints SET state_json = 'null' WHERE invoke_id = ? AND state_json = ?"
    (fun stmt -> Sqlite3.bind_values stmt [TEXT invoke_id; TEXT previous]))

let delete_invoke_checkpoint t invoke_id =
  Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
    let bind_id stmt = Sqlite3.bind_text stmt 1 invoke_id in
    match exec_delete_count t "DELETE FROM invoke_checkpoints WHERE invoke_id = ?" bind_id with
    | Ok _ -> Ok ()
    | Error _ as failure ->
      (* The invoke still owns its lease. Capture the row now so a deferred
         retry cannot discard a later checkpoint that reused the id. *)
      (match collect_text_column t "SELECT state_json FROM invoke_checkpoints WHERE invoke_id = ?" bind_id with
       | Ok [previous] ->
         (match mark_checkpoint_retired t invoke_id previous with
          | Ok () -> ()
          | Error _ ->
            (* Keep retries local to the session that finished. *)
            (match Yojson.Safe.from_string previous with
             | `Assoc fields ->
               (match List.assoc_opt "session_id" fields with
                | Some (`String sid) -> Hashtbl.replace t.pending_retirements invoke_id (sid, previous)
                | _ -> ())
             | _ -> ()
             | exception Yojson.Json_error _ -> ()))
       | _ -> ());
      failure)

(** Remove every row an orphaned invoke owns, in one transaction: the
    checkpoint, the approvals row that was waiting on it, and the lease this
    runtime claimed for the discard. [Runtime] removes its in-memory orphan
    entry only after this returns [Ok], so a failure leaves the database and
    the runtime in their previous state. Deletes a row only when it is named,
    so [restore_orphaned_invoke] can reuse it without touching an approvals
    row that [resume_approval] still owns. *)
let delete_invoke_state t ~invoke_id ?approval_run_id ?lease_owner () :
    (unit, error_category) result =
  Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
    let rollback () = ignore (exec_sql t.db "ROLLBACK") in
    let exec_delete sql bind =
      let stmt = Sqlite3.prepare t.db sql in
      bind stmt;
      let rc = Sqlite3.step stmt in
      let _ = Sqlite3.finalize stmt in
      rc
    in
    let begin_result : (unit, error_category) result =
      exec_sql t.db "BEGIN IMMEDIATE" in
    match begin_result with
    | Error e -> Result.Error e
    | Ok () ->
      let checkpoint_rc =
        exec_delete "DELETE FROM invoke_checkpoints WHERE invoke_id = ?"
          (fun stmt -> ignore (Sqlite3.bind_text stmt 1 invoke_id))
      in
      let approval_rc =
        match approval_run_id with
        | None -> Sqlite3.Rc.DONE
        | Some run_id ->
          exec_delete "DELETE FROM approvals WHERE run_id = ?"
            (fun stmt -> ignore (Sqlite3.bind_text stmt 1 run_id))
      in
      let lease_rc =
        match lease_owner with
        | None -> Sqlite3.Rc.DONE
        | Some owner ->
          exec_delete
            "DELETE FROM invoke_leases WHERE invoke_id = ? AND owner = ?"
            (fun stmt ->
               ignore (Sqlite3.bind_text stmt 1 invoke_id);
               ignore (Sqlite3.bind_text stmt 2 owner))
      in
      let failed = function
        | Sqlite3.Rc.DONE | Sqlite3.Rc.ROW | Sqlite3.Rc.OK -> None
        | rc -> Some rc
      in
      match failed checkpoint_rc, failed approval_rc, failed lease_rc with
      | Some rc, _, _ | _, Some rc, _ | _, _, Some rc ->
        rollback ();
        Result.Error (Internal
          (Printf.sprintf "delete_invoke_state: %s" (Sqlite3.Rc.to_string rc)))
      | None, None, None ->
        (match exec_sql t.db "COMMIT" with
         | Ok () -> Ok ()
         | Error e ->
           rollback ();
           Result.Error e)
  )

let transaction t f =
  Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
    match exec_sql t.db "BEGIN IMMEDIATE" with
    | Result.Error e -> Result.Error e
    | Ok () ->
      match f t with
      | result ->
        (match exec_sql t.db "COMMIT" with
        | Ok () -> Ok result
        | Result.Error e -> Result.Error e)
      | exception ex ->
        (match exec_sql t.db "ROLLBACK" with
         | Ok () -> ()
         | Result.Error e ->
           Logs.err (fun m -> m "sqlite_persistence: ROLLBACK failed: %s"
               (error_category_to_yojson e |> Yojson.Safe.to_string)));
        Result.Error (Internal (Printexc.to_string ex))
  )

let conversation_metadata_to_json (md : (string * Yojson.Safe.t) list) : string =
  Yojson.Safe.to_string
    (`Assoc (List.map (fun (k, v) -> (k, v)) md))

let message_to_json (m : Types.message) : string =
  Yojson.Safe.to_string (Types.message_to_yojson m)

let json_to_messages (s : string) : (Types.message list, string) result =
  match Yojson.Safe.from_string s with
  | `List xs ->
    let rec loop = function
      | [] -> Ok []
      | x :: rest ->
        (match Types.message_of_yojson x with
         | Ok m ->
           (match loop rest with
            | Ok rest -> Ok (m :: rest)
            | Error e -> Error e)
         | Error e -> Error e)
    in
    loop xs
  | _ -> Error "expected JSON array for messages"

let json_to_metadata (s : string) : ((string * Yojson.Safe.t) list, string) result =
  match Yojson.Safe.from_string s with
  | `Assoc xs -> Ok (List.map (fun (k, v) -> (k, v)) xs)
  | _ -> Error "expected JSON object for metadata"

(* -------------------------------------------------------------------------- *)
(* Conversation storage                                               *)
(* -------------------------------------------------------------------------- *)
(* v2 layout: [conversations] holds only the metadata row, while each message
   lives in its own [conversation_messages] row ordered by [seq]. Saving a
   growing conversation writes just the suffix. [messages_json] stays in the
   schema for v1 rows and for lazy migration; a v2 row stores ''. *)

let conversation_storage_version = 2

(* Physical identity is a sufficient, never necessary, equality check: the SDK
   appends immutable message records, so a saved prefix is normally the very
   same block. A miss (compaction, a decoded conversation, a new handle) only
   means a larger rewrite, never a wrong write. *)
let common_prefix_length (fresh : Types.message list)
    (saved : Types.message list) =
  let rec go n xs ys =
    match xs, ys with
    | x :: xs', y :: ys' when x == y -> go (n + 1) xs' ys'
    | _ -> n
  in
  go 0 fresh saved

let saved_prefix t session_id =
  match Hashtbl.find_opt t.saved_messages session_id with
  | Some slot -> Weak.get slot 0
  | None -> None

let remember_saved_prefix t session_id msgs =
  let slot =
    match Hashtbl.find_opt t.saved_messages session_id with
    | Some slot -> slot
    | None ->
      let slot = Weak.create 1 in
      Hashtbl.replace t.saved_messages session_id slot;
      slot
  in
  Weak.set slot 0 (Some msgs);
  if Hashtbl.length t.saved_messages > max_saved_sessions then
    Hashtbl.filter_map_inplace
      (fun _ slot ->
         match Weak.get slot 0 with None -> None | Some _ -> Some slot)
      t.saved_messages

(* The stored row still belongs to this handle when it carries our epoch and
   the v2 layout; only then can the in-memory prefix be trusted. *)
let stored_prefix_length t session_id (messages : Types.message list) =
  let stmt =
    Sqlite3.prepare t.db
      "SELECT storage_version, writer_epoch FROM conversations \
       WHERE session_id = ?"
  in
  let _ = Sqlite3.bind_text stmt 1 session_id in
  let stored =
    match Sqlite3.step stmt with
    | Sqlite3.Rc.ROW ->
      Some (Sqlite3.column_int stmt 0, Sqlite3.column_text stmt 1)
    | _ -> None
  in
  let _ = Sqlite3.finalize stmt in
  match stored with
  | Some (v, epoch)
    when v >= conversation_storage_version && epoch = t.writer_epoch ->
    (match saved_prefix t session_id with
     | Some saved -> common_prefix_length messages saved
     | None -> 0)
  | _ -> 0

let save_conversation ?scope t session_id (conv : Types.conversation) =
  Eio.Mutex.use_rw ~protect:false t.mutex (fun () ->
    let messages = conv.Types.messages in
    let md_json = conversation_metadata_to_json conv.Types.metadata in
    let now = Unix.gettimeofday () in
    let turn_count = List.length messages in
    let rec drop n xs =
      if n <= 0 then xs
      else match xs with [] -> [] | _ :: rest -> drop (n - 1) rest
    in
    let retirements = Hashtbl.fold (fun id (sid, previous) acc ->
      if sid = session_id then (id, previous) :: acc else acc) t.pending_retirements [] in
    let result =
      with_transaction t (fun () ->
        if session_is_deleted t.db session_id then
          Result.Error
            (Invalid_input
               (Printf.sprintf "Session was deleted: %s" session_id))
        else begin
        (* Read the epoch inside the write transaction: once BEGIN IMMEDIATE
           has the lock, no other writer can swap the rows under us. *)
        let ( let* ) = Result.bind in
        let* () = List.fold_left (fun result (id, previous) ->
          let* () = result in
          mark_checkpoint_retired t id previous) (Ok ()) retirements
        in
        let prefix = stored_prefix_length t session_id messages in
        let delete_stmt =
          Sqlite3.prepare t.db
            "DELETE FROM conversation_messages \
             WHERE session_id = ? AND seq >= ?"
        in
        let _ = Sqlite3.bind_text delete_stmt 1 session_id in
        let _ = Sqlite3.bind_int delete_stmt 2 prefix in
        let delete_rc = Sqlite3.step delete_stmt in
        let _ = Sqlite3.finalize delete_stmt in
        match delete_rc with
        | Sqlite3.Rc.DONE | Sqlite3.Rc.ROW ->
          let insert_stmt =
            Sqlite3.prepare t.db
              "INSERT OR REPLACE INTO conversation_messages \
               (session_id, seq, text, message_json) VALUES (?, ?, ?, ?)"
          in
          let rec insert i = function
            | [] -> Ok ()
            | (m : Types.message) :: rest ->
              let _ = Sqlite3.bind_text insert_stmt 1 session_id in
              let _ = Sqlite3.bind_int insert_stmt 2 i in
              let _ = Sqlite3.bind_text insert_stmt 3 (Message.text_of_message m) in
              let _ = Sqlite3.bind_text insert_stmt 4 (message_to_json m) in
              let rc = Sqlite3.step insert_stmt in
              match rc with
              | Sqlite3.Rc.DONE | Sqlite3.Rc.ROW ->
                ignore (Sqlite3.reset insert_stmt);
                insert (i + 1) rest
              | rc ->
                Result.Error
                  (Internal (Printf.sprintf "Conversation message insert: %s"
                               (Sqlite3.Rc.to_string rc)))
          in
          let inserted = insert prefix (drop prefix messages) in
          let _ = Sqlite3.finalize insert_stmt in
          (match inserted with
           | Result.Error _ as e -> e
           | Ok () ->
             let stmt =
               Sqlite3.prepare t.db
                 "INSERT OR REPLACE INTO conversations \
                  (session_id, messages_json, metadata_json, updated_at, \
                   turn_count, scope, storage_version, writer_epoch) \
                  VALUES (?, '', ?, ?, ?, ?, ?, ?)"
             in
             let _ = Sqlite3.bind_text stmt 1 session_id in
             let _ = Sqlite3.bind_text stmt 2 md_json in
             let _ = Sqlite3.bind_double stmt 3 now in
             let _ = Sqlite3.bind_int stmt 4 turn_count in
             let _ = match scope with
               | Some s -> Sqlite3.bind_text stmt 5 s
               | None -> Sqlite3.bind stmt 5 Sqlite3.Data.NULL
             in
             let _ = Sqlite3.bind_int stmt 6 conversation_storage_version in
             let _ = Sqlite3.bind_text stmt 7 t.writer_epoch in
             let step_result = Sqlite3.step stmt in
             let _ = Sqlite3.finalize stmt in
             match step_result with
             | Sqlite3.Rc.DONE | Sqlite3.Rc.ROW -> Ok ()
             | rc ->
               Result.Error
                 (Internal (Printf.sprintf "Conversation save: %s"
                              (Sqlite3.Rc.to_string rc))))
        | rc ->
          Result.Error
            (Internal (Printf.sprintf "Conversation message prune: %s"
                         (Sqlite3.Rc.to_string rc)))
        end)
    in
    (match result with
     | Ok () ->
       List.iter (fun (id, _) -> Hashtbl.remove t.pending_retirements id) retirements;
       remember_saved_prefix t session_id messages;
       Ok ()
     | Result.Error _ as e -> e)
  )

(* Mutex held by the caller. *)
let load_message_rows t session_id =
  let stmt =
    Sqlite3.prepare t.db
      "SELECT message_json FROM conversation_messages \
       WHERE session_id = ? ORDER BY seq ASC"
  in
  let _ = Sqlite3.bind_text stmt 1 session_id in
  let acc = ref [] in
  let error = ref None in
  let stop = ref false in
  while not !stop do
    match Sqlite3.step stmt with
    | Sqlite3.Rc.ROW ->
      let raw = Sqlite3.column_text stmt 0 in
      (try
         match Types.message_of_yojson (Yojson.Safe.from_string raw) with
         | Ok m -> acc := m :: !acc
         | Error e ->
           error := Some e;
           stop := true
       with exn ->
         error := Some (Printf.sprintf "Conversation message decode: %s"
                          (Printexc.to_string exn));
         stop := true)
    | Sqlite3.Rc.DONE -> stop := true
    | rc ->
      error := Some (Printf.sprintf "Conversation messages load: %s"
                       (Sqlite3.Rc.to_string rc));
      stop := true
  done;
  let _ = Sqlite3.finalize stmt in
  match !error with
  | Some e -> Result.Error e
  | None -> Ok (List.rev !acc)

(* Mutex held by the caller. *)
let decode_stored_messages t session_id storage_version legacy_json =
  if storage_version >= conversation_storage_version then
    load_message_rows t session_id
  else
    json_to_messages legacy_json

let load_conversation t session_id =
  Eio.Mutex.use_ro t.mutex (fun () ->
    let stmt =
      Sqlite3.prepare t.db
        "SELECT messages_json, metadata_json, storage_version \
         FROM conversations WHERE session_id = ?"
    in
    let _ = Sqlite3.bind_text stmt 1 session_id in
    let result =
      match Sqlite3.step stmt with
      | Sqlite3.Rc.ROW ->
        let legacy_json = Sqlite3.column_text stmt 0 in
        let md_raw = Sqlite3.column_text stmt 1 in
        let storage_version = Sqlite3.column_int stmt 2 in
        (match decode_stored_messages t session_id storage_version legacy_json,
               json_to_metadata md_raw with
         | Ok msgs, Ok md -> Ok (Some { Types.messages = msgs; metadata = md })
         | Error msg, _ | _, Error msg ->
           Result.Error (Internal (Printf.sprintf "Conversation decode: %s" msg)))
      | Sqlite3.Rc.DONE -> Ok None
      | rc -> Result.Error (Internal (Printf.sprintf "Conversation load: %s" (Sqlite3.Rc.to_string rc)))
    in
    let _ = Sqlite3.finalize stmt in
    result
  )

let load_most_recent_conversation ?scope t =
  Eio.Mutex.use_ro t.mutex (fun () ->
    let sql = match scope with
      | Some _ ->
        "SELECT session_id, messages_json, metadata_json, storage_version \
         FROM conversations WHERE scope = ? ORDER BY updated_at DESC LIMIT 1"
      | None ->
        "SELECT session_id, messages_json, metadata_json, storage_version \
         FROM conversations ORDER BY updated_at DESC LIMIT 1"
    in
    let stmt = Sqlite3.prepare t.db sql in
    let _ = match scope with
      | Some s -> ignore (Sqlite3.bind_text stmt 1 s)
      | None -> ()
    in
    let result =
      match Sqlite3.step stmt with
      | Sqlite3.Rc.ROW ->
        let session_id = Sqlite3.column_text stmt 0 in
        let legacy_json = Sqlite3.column_text stmt 1 in
        let md_raw = Sqlite3.column_text stmt 2 in
        let storage_version = Sqlite3.column_int stmt 3 in
        (match decode_stored_messages t session_id storage_version legacy_json,
               json_to_metadata md_raw with
         | Ok msgs, Ok md ->
           Ok (Some (session_id, { Types.messages = msgs; metadata = md }))
         | Error msg, _ | _, Error msg ->
           Result.Error (Internal (Printf.sprintf "Conversation decode (most-recent): %s" msg)))
      | Sqlite3.Rc.DONE -> Ok None
      | rc -> Result.Error (Internal (Printf.sprintf "Conversation load-most-recent: %s" (Sqlite3.Rc.to_string rc)))
    in
    let _ = Sqlite3.finalize stmt in
    result
  )

let load_conversations ?scope t limit =
  Eio.Mutex.use_ro t.mutex (fun () ->
    let sql = match scope with
      | Some _ ->
        "SELECT session_id, updated_at, turn_count, scope \
         FROM conversations WHERE scope = ? ORDER BY updated_at DESC LIMIT ?"
      | None ->
        "SELECT session_id, updated_at, turn_count, scope \
         FROM conversations ORDER BY updated_at DESC LIMIT ?"
    in
    let stmt = Sqlite3.prepare t.db sql in
    let next_idx = match scope with
      | Some s -> ignore (Sqlite3.bind_text stmt 1 s); 2
      | None -> 1
    in
    let _ = Sqlite3.bind_int stmt next_idx limit in
    let acc = ref [] in
    let result =
      let stop = ref false in
      let error = ref None in
      while not !stop do
        match Sqlite3.step stmt with
        | Sqlite3.Rc.ROW ->
          let session_id = Sqlite3.column_text stmt 0 in
          let updated_at = Sqlite3.column_double stmt 1 in
          let turn_count = Sqlite3.column_int stmt 2 in
          let scope = match Sqlite3.column stmt 3 with
            | Sqlite3.Data.NULL -> None
            | Sqlite3.Data.TEXT s -> Some s
            | _ -> None
          in
          acc := { session_id; updated_at; turn_count; scope } :: !acc
        | Sqlite3.Rc.DONE -> stop := true
        | rc ->
          stop := true;
          error := Some (Internal (Printf.sprintf
            "Conversation list: %s" (Sqlite3.Rc.to_string rc)))
      done;
      match !error with
      | Some e -> Result.Error e
      | None -> Ok (List.rev !acc)
    in
    let _ = Sqlite3.finalize stmt in
    result
  )

let load_tool_result t session_id tool_call_id =
  Eio.Mutex.use_ro t.mutex (fun () ->
    let stmt =
      Sqlite3.prepare t.db
        "SELECT text FROM conversation_messages \
         WHERE session_id = ? AND tool_call_id = ? \
         ORDER BY seq DESC LIMIT 1"
    in
    let _ = Sqlite3.bind_text stmt 1 session_id in
    let _ = Sqlite3.bind_text stmt 2 tool_call_id in
    let result =
      match Sqlite3.step stmt with
      | Sqlite3.Rc.ROW -> Ok (Some (Sqlite3.column_text stmt 0))
      | Sqlite3.Rc.DONE -> Ok None
      | rc ->
        Result.Error
          (Internal
             (Printf.sprintf "Load tool result: %s" (Sqlite3.Rc.to_string rc)))
    in
    let _ = Sqlite3.finalize stmt in
    result)

let search_conversation_history ?scope ?session_id ?(limit = 10) t query =
  let limit = max 1 (min limit 100) in
  let fts_query = Fts_query.sanitize query in
  if fts_query = "" then Ok []
  else
    Eio.Mutex.use_ro t.mutex (fun () ->
      let conditions = ref [] in
      let binds = ref [] in
      (match scope with
       | Some s ->
         conditions := "c.scope = ?" :: !conditions;
         binds := Sqlite3.Data.TEXT s :: !binds
       | None -> ());
      (match session_id with
       | Some s ->
         conditions := "cm.session_id = ?" :: !conditions;
         binds := Sqlite3.Data.TEXT s :: !binds
       | None -> ());
      let join =
        match scope with
        | Some _ -> "JOIN conversations c ON c.session_id = cm.session_id"
        | None -> ""
      in
      let where =
        match List.rev !conditions with
        | [] -> ""
        | cs -> " AND " ^ String.concat " AND " cs
      in
      let sql =
        Printf.sprintf
          "SELECT cm.session_id, cm.seq, cm.message_json, \
           snippet(conversation_messages_fts, 0, '', '', '...', 32) \
           FROM conversation_messages_fts \
           JOIN conversation_messages cm \
             ON cm.message_id = conversation_messages_fts.rowid \
           %s \
           WHERE conversation_messages_fts MATCH ?%s \
           ORDER BY rank LIMIT ?"
          join where
      in
      let stmt = Sqlite3.prepare t.db sql in
      let _ = Sqlite3.bind_text stmt 1 fts_query in
      List.iteri
        (fun i v -> ignore (Sqlite3.bind stmt (i + 2) v))
        (List.rev !binds);
      let _ = Sqlite3.bind_int stmt (List.length !binds + 2) limit in
      let acc = ref [] in
      let error = ref None in
      let stop = ref false in
      while not !stop do
        match Sqlite3.step stmt with
        | Sqlite3.Rc.ROW ->
          let session_id = Sqlite3.column_text stmt 0 in
          let seq = Sqlite3.column_int stmt 1 in
          let json = Sqlite3.column_text stmt 2 in
          let snippet = Sqlite3.column_text stmt 3 in
          (try
             match Types.message_of_yojson (Yojson.Safe.from_string json) with
             | Ok m ->
               acc :=
                 ({ Types.session_id; seq; message_role = m.role; snippet }
                  : Types.conversation_search_hit)
                 :: !acc
             | Error _ -> ()
           with _ -> ())
        | Sqlite3.Rc.DONE -> stop := true
        | rc ->
          error :=
            Some (Internal
                    (Printf.sprintf "Conversation search: %s"
                       (Sqlite3.Rc.to_string rc)));
          stop := true
      done;
      let _ = Sqlite3.finalize stmt in
      match !error with
      | Some e -> Result.Error e
      | None -> Ok (List.rev !acc))

(* v1 sessions are still a single messages_json row, so they are not in the
   search index. Migrate them on demand: the cost is one full write per
   session, the same as the first save after an upgrade. *)
let reindex_conversation_search ?scope t =
  let sessions =
    Eio.Mutex.use_ro t.mutex (fun () ->
      let sql =
        match scope with
        | Some _ ->
          "SELECT session_id, scope FROM conversations \
           WHERE storage_version < 2 AND scope = ?"
        | None ->
          "SELECT session_id, scope FROM conversations WHERE storage_version < 2"
      in
      let stmt = Sqlite3.prepare t.db sql in
      let _ =
        match scope with
        | Some s -> ignore (Sqlite3.bind_text stmt 1 s)
        | None -> ()
      in
      let acc = ref [] in
      let error = ref None in
      let stop = ref false in
      while not !stop do
        match Sqlite3.step stmt with
        | Sqlite3.Rc.ROW ->
          let session_id = Sqlite3.column_text stmt 0 in
          let row_scope =
            match Sqlite3.column stmt 1 with
            | Sqlite3.Data.NULL -> None
            | Sqlite3.Data.TEXT s -> Some s
            | _ -> None
          in
          acc := (session_id, row_scope) :: !acc
        | Sqlite3.Rc.DONE -> stop := true
        | rc ->
          error :=
            Some (Internal
                    (Printf.sprintf "Conversation reindex list: %s"
                       (Sqlite3.Rc.to_string rc)));
          stop := true
      done;
      let _ = Sqlite3.finalize stmt in
      match !error with
      | Some e -> Result.Error e
      | None -> Ok (List.rev !acc))
  in
  match sessions with
  | Error e -> Result.Error e
  | Ok sessions ->
    let rec go count = function
      | [] -> Ok count
      | (session_id, row_scope) :: rest ->
        (match
           (try load_conversation t session_id
            with exn ->
              Result.Error
                (Internal
                   (Printf.sprintf "Conversation reindex load %s: %s"
                      session_id (Printexc.to_string exn))))
         with
         | Error e -> Result.Error e
         | Ok None -> go count rest
         | Ok (Some conv) ->
           (match save_conversation ?scope:row_scope t session_id conv with
            | Error e -> Result.Error e
            | Ok () -> go (count + 1) rest))
    in
    go 0 sessions

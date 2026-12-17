(* — Persistence: SQLite backend *)

open Types

type t

val create : ?retention_ttl:float -> string -> (t, error_category) result
val close : t -> unit

val save_events : ?scope:string -> t -> event_envelope list -> (unit, error_category) result
val load_events : t -> Task_id.t -> (event list, error_category) result
val load_events_by_session : ?scope:string -> t -> string -> (event list, error_category) result
val load_sessions : ?scope:string -> t -> int -> (session_summary list, error_category) result
val delete_session : t -> string -> (session_delete_result, error_category) result
(** Atomically delete a session's conversation, messages/search rows, events,
    task state, durable invoke checkpoints, leases, and pending approvals.
    A tombstone prevents later writes from recreating the deleted session.
    Deleting a missing session is idempotent and returns zero counts. *)
val load_recent_events : t -> int -> (event list, error_category) result
val prune_old_events : t -> ttl_seconds:float -> (unit, error_category) result
val save_task_state : t -> task_state -> (unit, error_category) result
val load_task_state : t -> Task_id.t -> (task_state option, error_category) result
val save_workflow_state : t -> Workflow_run_id.t -> workflow_status -> workflow_checkpoint option -> (unit, error_category) result
val load_workflow_state : t -> Workflow_run_id.t -> (workflow_checkpoint option, error_category) result
val load_recoverable_runs : t -> ((Workflow_run_id.t * workflow_status) list, error_category) result
val save_workflow_def : t -> string -> Yojson.Safe.t -> (unit, error_category) result
val load_all_workflow_defs : t -> ((string * Yojson.Safe.t) list, error_category) result
val create_workflow_store : t -> workflow_store -> (unit, error_category) result
val commit_workflow_store :
  t -> expected_fencing_token:int -> workflow_store ->
  (unit, error_category) result
val load_workflow_store :
  t -> string -> (workflow_store option, error_category) result
val list_workflow_stores : t -> (workflow_store list, error_category) result
val append_workflow_command :
  t -> workflow_command -> (workflow_command, error_category) result
val append_workflow_inbox_event :
  t -> workflow_inbox_event -> (workflow_inbox_event, error_category) result
val claim_workflow_lease :
  t -> instance_id:string -> owner:string -> pid:int -> ttl:float ->
  (workflow_store, error_category) result
val release_workflow_lease :
  t -> instance_id:string -> owner:string -> (unit, error_category) result
val save_pending_approval : t -> run_id:string -> agent_id:string -> payload:Yojson.Safe.t -> expires_at:float -> (unit, error_category) result
val load_pending_approval : t -> run_id:string -> (Yojson.Safe.t option, error_category) result
val delete_pending_approval : t -> run_id:string -> (unit, error_category) result
val list_expired_approvals : t -> cutoff:float -> (string list, error_category) result
val save_invoke_checkpoint : t -> invoke_checkpoint -> (unit, error_category) result
val load_invoke_checkpoint : t -> string -> (invoke_checkpoint option, error_category) result
val list_invoke_checkpoints : t -> (invoke_checkpoint list, error_category) result
val delete_invoke_checkpoint : t -> string -> (unit, error_category) result
val delete_invoke_state :
  t -> invoke_id:string -> ?approval_run_id:string -> ?lease_owner:string -> unit ->
  (unit, error_category) result
(** Remove the checkpoint, the named approvals row and the named lease in one
    transaction. Used by [Runtime.discard_orphaned_invoke] and
    [Runtime.restore_orphaned_invoke]. *)
val claim_invoke_lease : t -> invoke_id:string -> owner:string -> pid:int -> ttl:float -> (bool, error_category) result
(** Take ownership of an in-flight invoke. Succeeds when the lease is free,
    expired, already ours, or held by a process that is gone. The takeover is
    a compare-and-swap, so two runtimes cannot both win. *)
val release_invoke_lease : t -> invoke_id:string -> owner:string -> (unit, error_category) result
val list_invoke_leases : t -> (invoke_lease list, error_category) result
val save_conversation : ?scope:string -> t -> string -> conversation -> (unit, error_category) result
val load_conversation : t -> string -> (conversation option, error_category) result
val load_most_recent_conversation : ?scope:string -> t -> ((string * conversation) option, error_category) result
val load_conversations : ?scope:string -> t -> int -> (conversation_summary list, error_category) result
val search_conversation_history :
  ?scope:string -> ?session_id:string -> ?limit:int -> t -> string ->
  (conversation_search_hit list, error_category) result
(** Full-text search over stored messages, best match first. [limit] defaults
    to 10 and is clamped to 1..100. An empty or whitespace-only query yields
    [Ok []]. [scope] filters by the conversation's scope; [session_id]
    restricts the search to one conversation. *)
val reindex_conversation_search :
  ?scope:string -> t -> (int, error_category) result
(** Migrate sessions still stored in the v1 single-blob layout into
    per-message rows and the search index. Returns the number of sessions
    migrated. This is a one-time upgrade helper: a 620 MB session pays one
    full write. New and already-migrated sessions need no call. *)
val load_tool_result :
  t -> string -> string -> (string option, error_category) result
(** [load_tool_result t session_id tool_call_id] returns the stored text of a
    finished tool call, or [None] when no matching message exists. *)
val transaction : t -> (t -> 'a) -> ('a, error_category) result

val raw_sqlite3_db : t -> Sqlite3.db
(** Unrestricted access to the underlying SQLite handle.
    Bypasses the internal mutex — caller is responsible for thread safety
    if the runtime may be using [t] concurrently (e.g. via [save_events]).
    Use cases: creating FTS5 virtual tables, custom indexes, raw queries
    that the typed API above does not cover. Do NOT close the returned
    handle; use [close] on [t] instead.

    Raw writes to [conversations] or [conversation_messages] bypass the
    incremental-save bookkeeping. A later {!save_conversation} on the same
    handle may then treat rows it wrote earlier as unchanged, so edit
    conversations through {!save_conversation} rather than with SQL. *)

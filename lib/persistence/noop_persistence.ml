open Types

type t = {
  conversations : (string, conversation) Hashtbl.t;
  deleted_sessions : (string, unit) Hashtbl.t;
}

let create (_conninfo : string) =
  Ok {
    conversations = Hashtbl.create 16;
    deleted_sessions = Hashtbl.create 16;
  }

let close (_ : t) = ()

let save_events ?scope:_ (t : t) (events : event_envelope list) =
  match
    List.find_opt
      (fun (envelope : event_envelope) ->
         Hashtbl.mem t.deleted_sessions envelope.metadata.session_id)
      events
  with
  | Some envelope ->
    Result.Error
      (Invalid_input
         (Printf.sprintf "Session was deleted: %s"
            envelope.metadata.session_id))
  | None -> Ok ()

let load_events (_ : t) (_task_id : Task_id.t) = Ok []

let save_task_state (_ : t) (_ts : task_state) = Ok ()

let load_task_state (_ : t) (_task_id : Task_id.t) = Ok None

let save_workflow_state (_ : t) (_run_id : Workflow_run_id.t)
    (_status : workflow_status) (_checkpoint : workflow_checkpoint option) = Ok ()

let load_workflow_state (_ : t) (_run_id : Workflow_run_id.t) = Ok None

let transaction (t : t) (f : t -> 'a) =
  Ok (f t)

let save_conversation ?scope:_ t session_id conv =
  if Hashtbl.mem t.deleted_sessions session_id then
    Result.Error
      (Invalid_input
         (Printf.sprintf "Session was deleted: %s" session_id))
  else begin
    Hashtbl.replace t.conversations session_id conv;
    Ok ()
  end

let load_conversation t session_id =
  Ok (Hashtbl.find_opt t.conversations session_id)

let load_most_recent_conversation ?scope:_ t =
  let acc = ref None in
  let _ : unit = Hashtbl.fold (fun k v () ->
    match !acc with
    | None -> acc := Some (k, v)
    | Some _ -> ()
  ) t.conversations () in
  Ok !acc

let load_conversations ?scope:_ _t _limit = Ok []

let delete_session (t : t) session_id =
  if String.trim session_id = "" then
    Result.Error (Invalid_input "session_id must not be empty")
  else begin
    let conversation_deleted =
      Hashtbl.mem t.conversations session_id
    in
    let messages =
      match Hashtbl.find_opt t.conversations session_id with
      | Some conv -> List.length conv.messages
      | None -> 0
    in
    Hashtbl.remove t.conversations session_id;
    Hashtbl.replace t.deleted_sessions session_id ();
    Ok {
      session_id;
      conversation_deleted;
      conversation_messages_deleted = messages;
      events_deleted = 0;
      task_states_deleted = 0;
      invoke_checkpoints_deleted = 0;
      invoke_leases_deleted = 0;
      approvals_deleted = 0;
      invoke_ids = [];
      approval_run_ids = [];
    }
  end

let search_conversation_history ?scope:_ ?session_id ?(limit = 10) t query =
  let limit = max 1 (min limit 100) in
  let needle = String.lowercase_ascii (String.trim query) in
  if needle = "" then Ok []
  else begin
    let hits = ref [] in
    Hashtbl.iter
      (fun sid conv ->
         match session_id with
         | Some wanted when wanted <> sid -> ()
         | _ ->
           List.iteri
             (fun seq (m : message) ->
                let text = Message.text_of_message m in
                let haystack = String.lowercase_ascii text in
                if haystack <> ""
                   && (try
                         ignore
                           (Str.search_forward (Str.regexp_string needle)
                              haystack 0);
                         true
                       with Not_found -> false)
                then
                  hits :=
                    { session_id = sid; seq; message_role = m.role;
                      snippet =
                        (if String.length text > 160
                         then String.sub text 0 160 ^ "..."
                         else text) }
                    :: !hits)
             conv.messages)
      t.conversations;
    Ok (List.filteri (fun i _ -> i < limit) (List.rev !hits))
  end

let reindex_conversation_search ?scope:_ _t = Ok 0

let load_tool_result _t _session_id _tool_call_id = Ok None

let save_pending_approval _t ~run_id:_ ~agent_id:_ ~payload:_ ~expires_at:_ = Ok ()

let load_pending_approval _t ~run_id:_ = Ok None

let delete_pending_approval _t ~run_id:_ = Ok ()

let list_expired_approvals _t ~cutoff:_ = Ok []

(* Durability requires a real backend: [invoke ~durable:true] rejects the noop
   service rather than silently checkpointing into nothing. *)
let save_invoke_checkpoint (t : t) (cp : invoke_checkpoint) =
  if Hashtbl.mem t.deleted_sessions cp.session_id then
    Result.Error
      (Invalid_input
         (Printf.sprintf "Session was deleted: %s" cp.session_id))
  else Ok ()

let load_invoke_checkpoint (_ : t) (_invoke_id : string) = Ok None

let list_invoke_checkpoints (_ : t) = Ok []

let delete_invoke_checkpoint (_ : t) (_invoke_id : string) = Ok ()

let delete_invoke_state (_ : t) ~invoke_id:_ ?approval_run_id:_ ?lease_owner:_ () =
  Ok ()

(* The noop backend has no shared state, so there is nothing to own. *)
let claim_invoke_lease (_ : t) ~invoke_id:_ ~owner:_ ~pid:_ ~ttl:_ = Ok true

let release_invoke_lease (_ : t) ~invoke_id:_ ~owner:_ = Ok ()

let list_invoke_leases (_ : t) = Ok []

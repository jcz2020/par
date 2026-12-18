(* par_capi.ml — OCaml side of the C FFI bridge.
     Persistent Eio domain per Runtime, work-loop dispatch. *)

open Par
let () = ()
(* Force module load order: Health, Metrics, Runtime, Hook are referenced. *)

let json_escape s =
  let buf = Buffer.create (String.length s) in
  String.iter (fun c -> match c with
    | '"' -> Buffer.add_string buf "\\\""
    | '\\' -> Buffer.add_string buf "\\\\"
    | '\n' -> Buffer.add_string buf "\\n"
    | '\r' -> Buffer.add_string buf "\\r"
    | '\t' -> Buffer.add_string buf "\\t"
    | c when Char.code c < 32 ->
      Printf.bprintf buf "\\u%04x" (Char.code c)
    | c -> Buffer.add_char buf c
  ) s;
  Buffer.contents buf

let error_json msg =
  Printf.sprintf "{\"error\": \"%s\"}" (json_escape msg)

(* Direct fd write so debug output is visible from inside an Eio domain
   (Eio redirects stderr buffers per-domain). *)
let fd_log s =
  if Sys.getenv_opt "PAR_FFI_DEBUG" <> None then begin
    let msg = s ^ "\n" in
    ignore (Unix.write_substring Unix.stderr msg 0 (String.length msg))
  end

let () =
  if Sys.getenv_opt "PAR_LOG_WARNINGS" = Some "1" then begin
    Logs.set_reporter
      (Logs.format_reporter ~dst:Format.err_formatter ());
    Logs.set_level (Some Logs.Warning)
  end

(* -------------------------------------------------------------------------- *)
(* Per-runtime state. Cross-domain-safe: only stdlib primitives.              *)
(* -------------------------------------------------------------------------- *)

(* Per-call result slot: cross-domain-safe single-value channel.
   The callback allocates a slot, enqueues the work item that holds
   the slot, then waits. The work loop fills the slot and signals. *)
type 'a result_slot = {
  slot_mutex : Mutex.t;
  slot_cond : Condition.t;
  mutable slot_value : 'a option;
}

let create_slot () = {
  slot_mutex = Mutex.create ();
  slot_cond = Condition.create ();
  slot_value = None;
}

let slot_put slot v =
  Mutex.lock slot.slot_mutex;
  slot.slot_value <- Some v;
  Condition.signal slot.slot_cond;
  Mutex.unlock slot.slot_mutex

let slot_take slot =
  Mutex.lock slot.slot_mutex;
  while slot.slot_value = None do
    Condition.wait slot.slot_cond slot.slot_mutex
  done;
  let v = Option.get slot.slot_value in
  Mutex.unlock slot.slot_mutex;
  v

(* Work item: the closure is stored existentially (Obj.t) so the queue
   is monomorphic. The dispatch helper reconstructs the call by
   downcasting the closure at runtime. *)
type work_item = {
  work : Obj.t;  (* holds runtime -> env -> Obj.t closure *)
  result : Obj.t result_slot option;  (* None = fire-and-forget async (v0.7.10 PAR-7be) *)
}

type runtime_state = {
  work_queue : work_item Queue.t;
  work_mutex : Mutex.t;
  work_cond : Condition.t;
}

let states : (int, runtime_state) Hashtbl.t = Hashtbl.create 8
let domains : (int, unit Domain.t) Hashtbl.t = Hashtbl.create 8
let state_counter = ref 0

let alloc_state () =
  incr state_counter;
  let id = !state_counter in
  let state = {
    work_queue = Queue.create ();
    work_mutex = Mutex.create ();
    work_cond = Condition.create ();
  } in
  Hashtbl.add states id state;
  id

let get_state id =
  try Some (Hashtbl.find states id)
  with Not_found -> None

let free_state id =
  Hashtbl.remove states id

(* Dispatch helper: enqueue work, wait for result. *)
let dispatch state_id (work_fn : Par.Runtime.runtime -> 'e -> Obj.t) : Obj.t =
  fd_log "[dispatch] enter";
  match get_state state_id with
  | None -> fd_log "[dispatch] state not found"; Obj.repr None
  | Some state ->
    let result_slot = create_slot () in
    fd_log "[dispatch] acquiring work_mutex";
    Mutex.lock state.work_mutex;
    fd_log "[dispatch] work_mutex acquired, pushing work";
    Queue.push { work = Obj.repr work_fn; result = Some result_slot }
      state.work_queue;
    Condition.signal state.work_cond;
    Mutex.unlock state.work_mutex;
    fd_log "[dispatch] work pushed, taking slot";
    let r = slot_take result_slot in
    fd_log "[dispatch] slot taken";
    r

(* Fire-and-forget variant: enqueue work but do not wait for result.
   Used by streaming (v0.7.10 PAR-7be) so the caller (Python main thread)
   can return immediately and poll a C-side queue for chunks. *)
let dispatch_async state_id (work_fn : Par.Runtime.runtime -> 'e -> Obj.t) : unit =
  fd_log "[dispatch_async] enter";
  match get_state state_id with
  | None -> fd_log "[dispatch_async] state not found"
  | Some state ->
    Mutex.lock state.work_mutex;
    Queue.push { work = Obj.repr work_fn; result = None } state.work_queue;
    Condition.signal state.work_cond;
    Mutex.unlock state.work_mutex;
    fd_log "[dispatch_async] enqueued, returning"

(* Sentinel: when this appears at the front of the queue, the work loop
   shuts down. *)
let shutdown_sentinel : Obj.t = Obj.repr (fun (_rt : Par.Runtime.runtime) (_env : Obj.t) (_ : Obj.t) -> Obj.repr ())

(* Work loop: runs inside the persistent Eio domain. Captures rt and env
   lexically — never crosses domain boundary. *)
let rec work_loop rt env clock state =
  let rec take_work () =
    Mutex.lock state.work_mutex;
    if Queue.is_empty state.work_queue then
      if Par.Runtime.has_pending_eio_activity rt then begin
        Mutex.unlock state.work_mutex;
        None
      end else begin
        Condition.wait state.work_cond state.work_mutex;
        Mutex.unlock state.work_mutex;
        take_work ()
      end
    else begin
      let item = Queue.pop state.work_queue in
      Mutex.unlock state.work_mutex;
      Some item
    end
  in
  match take_work () with
  | None ->
    Eio.Time.sleep clock 0.001;
    work_loop rt env clock state
  | Some item ->
    if item.work == shutdown_sentinel then begin
      fd_log "[work_loop] shutdown sentinel received, exiting"
    end else begin
      if Obj.is_int item.work then begin
        fd_log "[work_loop] work item is not a closure (is_int), skipping";
        (match item.result with Some s -> slot_put s (Obj.repr None) | None -> ())
      end else begin
        (try
           let fn : Par.Runtime.runtime -> _ -> Obj.t = Obj.obj item.work in
           let result = fn rt env in
           (match item.result with Some s -> slot_put s result | None -> ())
         with ex ->
           fd_log ("[work_loop] work item raised: " ^ Printexc.to_string ex);
           (match item.result with Some s -> slot_put s (Obj.repr None) | None -> ()))
      end;
      work_loop rt env clock state
    end

(* -------------------------------------------------------------------------- *)
(* Service factories                                                          *)
(* -------------------------------------------------------------------------- *)

let default_llm_service : Par.Types.llm_service = {
  complete_fn = (fun _ _ _ -> Result.Error (Par.Types.Internal "LLM not initialized"));
  stream_fn = (fun _ _ _ _ _ -> Result.Error (Par.Types.Internal "LLM not initialized"));
  close_fn = ignore;
  complete_structured_fn = None;
  list_models_fn = None;
  supports_native_tools_fn = None;
  context_window_fn = None; cache_control_fn = None;
}

let build_llm_from_provider provider_cfg net =
  let net_gen = (net :> [ `Generic ] Eio.Net.ty Eio.Net.t) in
  match provider_cfg with
  | Par.Types.Openai { api_key; base_url; organization; embedding_model = _; prompt_cache_key = _ } ->
    (match Par.Openai_provider.create (Par.Types.Openai { api_key; base_url; organization; embedding_model = None; prompt_cache_key = None }) with
     | Ok t ->
       Par.Openai_provider.set_network t net_gen;
       Some (Par.Openai_provider.to_llm_service t)
      | Error _ -> None)
  | Par.Types.Ollama { base_url } ->
    let cfg = Par.Types.Openai { api_key = "ollama-no-auth"; base_url = Some (base_url ^ "/v1"); organization = None; embedding_model = None; prompt_cache_key = None } in
    (match Par.Openai_provider.create cfg with
     | Ok t ->
       Par.Openai_provider.set_network t net_gen;
       Some { (Par.Openai_provider.to_llm_service t) with complete_structured_fn = None }
     | Error _ -> None)
  | Par.Types.Anthropic { api_key; base_url } ->
    let cfg = Par.Types.Anthropic { api_key; base_url } in
    (match Par.Anthropic_provider.create cfg with
     | Ok t ->
       Par.Anthropic_provider.set_network t net_gen;
       Some (Par.Anthropic_provider.to_llm_service t)
      | Error _ -> None)
  | Par.Types.Custom { base_url; headers; request_format } ->
    let cfg = Par.Types.Custom { base_url; headers; request_format } in
    (match request_format with
     | `Openai_compatible ->
       (match Par.Openai_provider.create cfg with
        | Ok t ->
          Par.Openai_provider.set_network t net_gen;
          (* Custom gateways may not support OpenAI strict JSON schema; keep
             the prompt-based structured-output fallback. *)
          Some { (Par.Openai_provider.to_llm_service t)
                 with complete_structured_fn = None }
        | Error _ -> None)
     | `Anthropic_compatible ->
       (match Par.Anthropic_provider.create cfg with
        | Ok t ->
          Par.Anthropic_provider.set_network t net_gen;
          Some { (Par.Anthropic_provider.to_llm_service t)
                 with complete_structured_fn = None }
        | Error _ -> None))

type built_embedding = {
  embedding_service : Par.Types.embedding_service;
  embedding_model_identity : string option;
  embedding_dimension : int option;
}

let build_embed_from_provider provider_cfg net : built_embedding option =
  let net_gen = (net :> [ `Generic ] Eio.Net.ty Eio.Net.t) in
  match provider_cfg with
  | Par.Types.Openai { api_key; base_url; organization; embedding_model; prompt_cache_key = _ } ->
    (match Par.Openai_provider.create (Par.Types.Openai { api_key; base_url; organization; embedding_model; prompt_cache_key = None }) with
     | Ok t ->
       Par.Openai_provider.set_network t net_gen;
       let model =
         Option.value embedding_model ~default:"text-embedding-3-small"
       in
       Some {
         embedding_service = Par.Openai_provider.to_embedding_service t;
         embedding_model_identity = Some model;
         embedding_dimension = None;
       }
     | Error _ -> None)
  | Par.Types.Ollama { base_url } ->
    fd_log (Printf.sprintf "[embed] wiring Ollama (base_url=%s)" base_url);
    (* Ollama doesn't use API keys, but Openai_provider.create validates
       non-empty api_key. Pass a placeholder that Ollama will ignore. *)
    let cfg = Par.Types.Openai { api_key = "ollama-no-auth"; base_url = Some (base_url ^ "/v1"); organization = None; embedding_model = None; prompt_cache_key = None } in
    (match Par.Openai_provider.create cfg with
     | Ok t ->
       Par.Openai_provider.set_network t net_gen;
       fd_log "[embed] Ollama->Openai compat provider created OK";
       Some {
         embedding_service = Par.Openai_provider.to_embedding_service t;
         embedding_model_identity = None;
         embedding_dimension = None;
       }
     | Error e ->
       let err_str = match e with
         | Par.Types.Timeout -> "Timeout"
         | Par.Types.Invalid_input m -> "Invalid_input: " ^ m
         | _ -> "other"
       in
       fd_log ("[embed] Ollama->Openai create Error: " ^ err_str);
       None)
  | Par.Types.Anthropic _ ->
    fd_log "[embed] Anthropic not supported for embeddings";
    None
  | Par.Types.Custom _ ->
    fd_log "[embed] Custom provider not supported";
    None

let build_embedding_from_config config net =
  match config.Par.Types.embedding_provider with
  | Some cfg ->
    (match
       Par.Openai_provider.create_embedding
         ?api_key:cfg.api_key
         ~headers:cfg.headers
         ~base_url:cfg.base_url
         ~model:cfg.model
         ()
     with
     | Error e ->
       Error (Par.Types.string_of_error_category e)
     | Ok t ->
       let net_gen = (net :> [ `Generic ] Eio.Net.ty Eio.Net.t) in
       Par.Openai_provider.set_network t net_gen;
       Ok (Some {
         embedding_service = Par.Openai_provider.to_embedding_service t;
         embedding_model_identity = Some cfg.model;
         embedding_dimension = cfg.dimension;
       }))
  | None ->
    let net_gen = (net :> [ `Generic ] Eio.Net.ty Eio.Net.t) in
    (match config.Par.Types.llm_providers with
     | [] -> Ok None
     | (_, provider_cfg) :: _ ->
       Ok (build_embed_from_provider provider_cfg net_gen))

(* -------------------------------------------------------------------------- *)
(* do_init: spawns persistent Eio domain, blocks until runtime ready.         *)
(* -------------------------------------------------------------------------- *)

(* MCP server configs share one JSON shape between Runtime.create's config
   object and Runtime.reload_mcp_servers' payload. *)
let server_configs_of_list = function
  | `Null -> []
  | `List entries ->
    List.map (fun entry ->
      match Par.Mcp_types.server_config_of_yojson entry with
      | Ok server -> server
      | Error msg -> failwith ("Invalid MCP server config: " ^ msg)) entries
  | _ -> failwith "MCP servers must be a JSON list"

let do_init (config_json : string) =
  fd_log "[do_init] enter";
  let json = Yojson.Safe.from_string config_json in
  let config = match Par.Types.runtime_config_of_yojson json with
    | Ok c -> c
    | Error s ->
      fd_log (Printf.sprintf "[do_init] config parse error: %s" s);
      failwith (Printf.sprintf "Invalid config JSON: %s" s)
  in
  (* MCP servers are a create-time parameter rather than part of
     [runtime_config], so they are read from the same JSON object here. Each
     entry is the shape [Mcp_types.server_config_of_yojson] accepts, which is
     also what the OCaml docs call a server config. *)
  let mcp_servers =
    server_configs_of_list (json |> Yojson.Safe.Util.member "mcp_servers")
  in
  if mcp_servers <> [] then
    fd_log (Printf.sprintf "[do_init] mcp_servers=%d" (List.length mcp_servers));
  let state_id = alloc_state () in
  let state = Hashtbl.find states state_id in
  fd_log (Printf.sprintf "[do_init] state_id=%d allocated" state_id);
  (* Slot for init result communication *)
  let init_slot : [ `Ok of Par.Runtime.runtime | `Error of string ] result_slot =
    create_slot () in
  let dom = Domain.spawn (fun () ->
    fd_log "[do_init] domain spawned, about to call Eio_main.run";
    Eio_main.run (fun env ->
      fd_log "[do_init] inside Eio_main.run callback";
      (* Initialize the mirage-crypto RNG so TLS works. Required by
         Http_client for HTTPS connections. *)
      Mirage_crypto_rng_unix.use_default ();
      Http_client.set_clock (Eio.Stdenv.clock env);
      Par.Workflow_engine.set_clock (Eio.Stdenv.clock env);
      try
        let net = Eio.Stdenv.net env in
        let providers = config.Par.Types.llm_providers in
        fd_log (Printf.sprintf "[do_init] providers=%d" (List.length providers));
        let llm_opt =
          match providers with
          | [] -> None
          | (_, provider_cfg) :: _ ->
            build_llm_from_provider provider_cfg net
        in
        let embedding_opt =
          match build_embedding_from_config config net with
          | Ok embedding -> embedding
          | Error msg ->
            failwith ("embedding_provider configuration failed: " ^ msg)
        in
        let embed_opt =
          Option.map (fun embedded -> embedded.embedding_service)
            embedding_opt
        in
        let llm = Option.value llm_opt ~default:default_llm_service in
        let persistence_svc =
          match config.Par.Types.persistence with
          | `Sqlite path ->
            fd_log (Printf.sprintf "[do_init] creating SQLite persistence at %s" path);
            (match Par.Sqlite_persistence.create path with
             | Ok sqlt ->
               let open Par.Types in
                Some {
                  save_events_fn = (fun ?scope envs -> Par.Sqlite_persistence.save_events ?scope sqlt envs);
                  load_events_fn = (fun tid -> Par.Sqlite_persistence.load_events sqlt tid);
                  load_events_by_session_fn = (fun ?scope sid -> Par.Sqlite_persistence.load_events_by_session ?scope sqlt sid);
                  load_sessions_fn = (fun ?scope lim -> Par.Sqlite_persistence.load_sessions ?scope sqlt lim);
                  delete_session_fn = (fun sid -> Par.Sqlite_persistence.delete_session sqlt sid);
                  save_task_state_fn = (fun ts -> Par.Sqlite_persistence.save_task_state sqlt ts);
                  load_task_state_fn = (fun tid -> Par.Sqlite_persistence.load_task_state sqlt tid);
                  save_workflow_state_fn = (fun id st cp -> Par.Sqlite_persistence.save_workflow_state sqlt id st cp);
                  load_workflow_state_fn = (fun id -> Par.Sqlite_persistence.load_workflow_state sqlt id);
                  load_recoverable_runs_fn = (fun () -> Par.Sqlite_persistence.load_recoverable_runs sqlt);
                  save_workflow_def_fn = (fun id def -> Par.Sqlite_persistence.save_workflow_def sqlt id def);
                  load_all_workflow_defs_fn = (fun () -> Par.Sqlite_persistence.load_all_workflow_defs sqlt);
                  create_workflow_store_fn = (fun store ->
                    Par.Sqlite_persistence.create_workflow_store sqlt store);
                  commit_workflow_store_fn = (fun ~expected_fencing_token store ->
                    Par.Sqlite_persistence.commit_workflow_store sqlt
                      ~expected_fencing_token store);
                  load_workflow_store_fn = (fun id ->
                    Par.Sqlite_persistence.load_workflow_store sqlt id);
                  list_workflow_stores_fn = (fun () ->
                    Par.Sqlite_persistence.list_workflow_stores sqlt);
                  append_workflow_command_fn = (fun command ->
                    Par.Sqlite_persistence.append_workflow_command sqlt command);
                  append_workflow_inbox_event_fn = (fun event ->
                    Par.Sqlite_persistence.append_workflow_inbox_event sqlt event);
                  claim_workflow_lease_fn = (fun ~instance_id ~owner ~pid ~ttl ->
                    Par.Sqlite_persistence.claim_workflow_lease sqlt
                      ~instance_id ~owner ~pid ~ttl);
                  release_workflow_lease_fn = (fun ~instance_id ~owner ->
                    Par.Sqlite_persistence.release_workflow_lease sqlt
                      ~instance_id ~owner);
                  save_conversation_fn = (fun ?scope sid conv -> Par.Sqlite_persistence.save_conversation ?scope sqlt sid conv);
                  load_conversation_fn = (fun sid -> Par.Sqlite_persistence.load_conversation sqlt sid);
                  load_most_recent_conversation_fn = (fun ?scope () -> Par.Sqlite_persistence.load_most_recent_conversation ?scope sqlt);
                  load_conversations_fn = (fun ?scope limit -> Par.Sqlite_persistence.load_conversations ?scope sqlt limit);
                  search_conversation_history_fn = (fun ?scope ?session_id ?limit query ->
                    Par.Sqlite_persistence.search_conversation_history ?scope ?session_id ?limit sqlt query);
                  reindex_conversation_search_fn = (fun ?scope () ->
                    Par.Sqlite_persistence.reindex_conversation_search ?scope sqlt);
                  load_tool_result_fn = (fun session_id tool_call_id ->
                    Par.Sqlite_persistence.load_tool_result sqlt session_id tool_call_id);
                  save_pending_approval_fn = (fun ~run_id ~agent_id ~payload ~expires_at ->
                    Par.Sqlite_persistence.save_pending_approval sqlt ~run_id ~agent_id ~payload ~expires_at);
                  load_pending_approval_fn = (fun ~run_id ->
                    Par.Sqlite_persistence.load_pending_approval sqlt ~run_id);
                  delete_pending_approval_fn = (fun ~run_id ->
                    Par.Sqlite_persistence.delete_pending_approval sqlt ~run_id);
                  save_invoke_checkpoint_fn = (fun cp -> Par.Sqlite_persistence.save_invoke_checkpoint sqlt cp);
                  load_invoke_checkpoint_fn = (fun id -> Par.Sqlite_persistence.load_invoke_checkpoint sqlt id);
                  list_invoke_checkpoints_fn = (fun () -> Par.Sqlite_persistence.list_invoke_checkpoints sqlt);
                  delete_invoke_checkpoint_fn = (fun id -> Par.Sqlite_persistence.delete_invoke_checkpoint sqlt id);
                  delete_invoke_state_fn =
                    (fun ~invoke_id ?approval_run_id ?lease_owner () ->
                       Par.Sqlite_persistence.delete_invoke_state sqlt
                         ~invoke_id ?approval_run_id ?lease_owner ());
                  claim_invoke_lease_fn = (fun ~invoke_id ~owner ~pid ~ttl ->
                    Par.Sqlite_persistence.claim_invoke_lease sqlt ~invoke_id ~owner ~pid ~ttl);
                  release_invoke_lease_fn = (fun ~invoke_id ~owner ->
                    Par.Sqlite_persistence.release_invoke_lease sqlt ~invoke_id ~owner);
                  list_invoke_leases_fn = (fun () -> Par.Sqlite_persistence.list_invoke_leases sqlt);
                  close_fn = (fun () -> Par.Sqlite_persistence.close sqlt);
                }
             | Error e ->
               fd_log ("[do_init] SQLite persistence create failed: " ^
                 (match e with
                  | Par.Types.Internal m -> m
                  | _ -> "unknown error"));
                None)
        in
        let memory_svc =
          let json = Yojson.Safe.from_string config_json in
          match Yojson.Safe.Util.member "memory" json with
          | `Null | `Assoc [] -> None
          | mem_cfg ->
            let backend = Yojson.Safe.Util.(mem_cfg |> member "backend" |> to_string_option) in
            let path = Yojson.Safe.Util.(mem_cfg |> member "path" |> to_string_option) in
            match backend, path with
            | Some "sqlite", Some db_path ->
              fd_log (Printf.sprintf "[do_init] creating SQLite memory at %s" db_path);
              let configured_dimension =
                Yojson.Safe.Util.(
                  mem_cfg |> member "dimension" |> to_int_option)
              in
              let rebuild_embeddings =
                Yojson.Safe.Util.(
                  mem_cfg |> member "rebuild_embeddings" |> to_bool_option)
                |> Option.value ~default:false
              in
              let dimension, infer_dimension =
                match embedding_opt with
                | Some embedded ->
                  (match embedded.embedding_dimension, configured_dimension with
                   | Some dimension, _ -> dimension, false
                   | None, Some dimension -> dimension, false
                   | None, None -> 1536, true)
                | None ->
                  Option.value configured_dimension ~default:1536, false
              in
              let embedding_fn =
                Option.map (fun embedded messages ->
                  match embedded.embedding_service.embed_fn messages with
                  | Ok vectors -> Ok vectors
                  | Error e ->
                    Error (Par.Types.string_of_error_category e))
                  embedding_opt
              in
              let embedding_model =
                match embedding_opt with
                | Some embedded -> embedded.embedding_model_identity
                | None -> None
              in
              (match
                 Par_memory.Sqlite_memory.make_service
                   ~dimension ?embedding_model ~infer_dimension
                   ~rebuild_embeddings ?embedding_fn db_path
               with
               | Ok svc ->
                 fd_log "[do_init] memory service created OK";
                 let open Par_memory in
                 Some (Par.Types.{
                   add_fn = (fun ~content ?summary ?scope ?metadata ?categories ?source () ->
                     match svc.Memory_service.add_fn ~content ?summary ?scope ?metadata ?categories ?source () with
                     | Ok obj -> Ok (Memory_object.to_yojson obj)
                     | Error e -> Error (Par.Types.Internal (Memory_error.to_string e)));
                   search_fn = (fun ?scope ?limit query ->
                     match svc.Memory_service.search_fn ?scope ?limit query with
                     | Ok objs -> Ok (List.map Memory_object.to_yojson objs)
                     | Error e -> Error (Par.Types.Internal (Memory_error.to_string e)));
                   update_fn = (fun json ->
                     match Memory_object.of_yojson json with
                     | Ok obj ->
                       (match svc.Memory_service.update_fn obj with
                        | Ok updated -> Ok (Memory_object.to_yojson updated)
                        | Error e -> Error (Par.Types.Internal (Memory_error.to_string e)))
                     | Error msg -> Error (Par.Types.Internal msg));
                   delete_fn = (fun id ->
                     match svc.Memory_service.delete_fn id with
                     | Ok () -> Ok ()
                     | Error e -> Error (Par.Types.Internal (Memory_error.to_string e)));
                    list_all_fn = (fun ?scope ?limit () ->
                      match svc.Memory_service.list_all_fn ?scope ?limit () with
                      | Ok objs -> Ok (List.map Memory_object.to_yojson objs)
                      | Error e -> Error (Par.Types.Internal (Memory_error.to_string e)));
                    get_fn = (fun ext_id ->
                      match svc.Memory_service.get_fn ext_id with
                      | Ok None -> Ok None
                      | Ok (Some obj) -> Ok (Some (Memory_object.to_yojson obj))
                      | Error e -> Error (Par.Types.Internal (Memory_error.to_string e)));
                    upsert_fn = (fun json ->
                      match Memory_object.of_yojson json with
                      | Ok obj ->
                        (match svc.Memory_service.upsert_fn obj with
                         | Ok updated -> Ok (Memory_object.to_yojson updated)
                         | Error e -> Error (Par.Types.Internal (Memory_error.to_string e)))
                      | Error msg -> Error (Par.Types.Internal msg));
                    close_fn = svc.Memory_service.close_fn;
                   render_index_fn = svc.Memory_service.render_index_fn;
                 })
               | Error e ->
                 failwith
                   ("memory service create failed: " ^
                    Par_memory.Memory_error.to_string e))
            | Some other, _ ->
              fd_log (Printf.sprintf "[do_init] unknown memory backend: %s" other);
              None
            | _, _ ->
              fd_log "[do_init] memory config missing backend or path";
              None
        in
        let vector_store_backend =
          let open Yojson.Safe.Util in
          match member "vector_store" json with
          | `Null -> None
          | vs_json ->
            let backend_str =
              vs_json |> member "backend" |> to_string_option
              |> Option.value ~default:"sqlite_vec"
            in
            (match String.lowercase_ascii backend_str with
             | "hnsw" ->
               let dimension =
                 try vs_json |> member "dimension" |> to_int
                 with Type_error _ ->
                   failwith "vector_store.dimension is required for hnsw backend"
               in
               let m = vs_json |> member "m" |> to_int_option
                       |> Option.value ~default:16 in
               let ef_construction = vs_json |> member "ef_construction"
                                     |> to_int_option
                                     |> Option.value ~default:200 in
               let ef_search = vs_json |> member "ef_search"
                               |> to_int_option
                               |> Option.value ~default:50 in
               let persist_path =
                 match vs_json |> member "persist_path" with
                 | `Null -> None
                 | `String s -> Some s
                 | _ -> None
               in
               fd_log (Printf.sprintf "[do_init] vector_store backend=hnsw dim=%d" dimension);
               Some (Par.Types.Vs_hnsw {
                 persist_path; dimension; m; ef_construction; ef_search
               })
             | _ -> None)
        in
        fd_log "[do_init] about to call Runtime.create";
        Eio.Switch.run (fun sw ->
          (* The optional services are forwarded as options: a branch per
             present/absent combination duplicated the call eight times and
             made adding a parameter an eight-way edit. *)
          let create_result =
            Par.Runtime.create ~net ~config ~llm ?embeddings:embed_opt
              ?persistence:persistence_svc ?memory:memory_svc
              ?vector_store_backend
              ~mcp_servers
              ~mcp_clock:(Eio.Stdenv.clock env)
              ~mcp_process_mgr:(Eio.Stdenv.process_mgr env)
              ~mcp_net:net
              sw
          in
          match create_result with
          | Ok rt ->
            fd_log "[do_init] Runtime.create Ok, putting init slot";
            slot_put init_slot (`Ok rt);
            fd_log "[do_init] entering work_loop";
            work_loop rt env (Eio.Stdenv.clock env) state
          | Error e ->
            let err_str = match e with
              | Par.Types.Timeout -> "Timeout"
              | Par.Types.Invalid_input m -> "Invalid_input: " ^ m
              | Par.Types.External_failure m -> "External_failure: " ^ m
              | Par.Types.Rate_limited -> "Rate_limited"
              | Par.Types.Quota_exceeded _ -> "Quota_exceeded"
              | Par.Types.Permission_denied m -> "Permission_denied: " ^ m
              | Par.Types.Internal m -> "Internal: " ^ m
              | Par.Types.Embedding_unsupported -> "Embedding_unsupported"
              | Par.Types.Cancelled _ -> "Cancelled"
            in
            fd_log ("[do_init] Runtime.create Error: " ^ err_str);
            slot_put init_slot (`Error err_str)
        )
      with ex ->
        fd_log ("[do_init] EXCEPTION: " ^ Printexc.to_string ex);
        slot_put init_slot (`Error (Printexc.to_string ex))
    )
  ) in
  Hashtbl.replace domains state_id dom;
  fd_log "[do_init] about to take init_slot";
  match slot_take init_slot with
  | `Ok _rt -> fd_log "[do_init] init slot Ok"; Obj.repr state_id
  | `Error msg ->
    fd_log ("[do_init] init slot Error: " ^ msg);
    (match Hashtbl.find_opt domains state_id with
     | Some d -> ignore (Domain.join d)
     | None -> ());
    free_state state_id;
    Hashtbl.remove domains state_id;
    failwith ("Runtime.create failed: " ^ msg)

(* do_shutdown: dispatch Runtime.close to the work loop, then enqueue
   sentinel to terminate the work loop, then join domain. *)
let do_shutdown (state_id : int) =
  match get_state state_id with
  | None -> error_json "Invalid runtime handle"
  | Some state ->
    let result_slot = create_slot () in
    Mutex.lock state.work_mutex;
    Queue.push {
      work = Obj.repr (fun rt _env ->
        let _ = Par.Runtime.close rt in
        Obj.repr 0);
      result = Some result_slot;
    } state.work_queue;
    (* Sentinel will cause work_loop to exit after processing the close. *)
    Queue.push
      { work = shutdown_sentinel; result = Some (create_slot ()) }
      state.work_queue;
    Condition.signal state.work_cond;
    Condition.signal state.work_cond;
    Mutex.unlock state.work_mutex;
    let _ : Obj.t = slot_take result_slot in
    (match Hashtbl.find_opt domains state_id with
     | Some d -> ignore (Domain.join d)
     | None -> ());
    free_state state_id;
    Hashtbl.remove domains state_id;
    "{\"status\": \"ok\"}"

(* -------------------------------------------------------------------------- *)
(* do_register_tool                                                           *)
(* -------------------------------------------------------------------------- *)

let do_register_tool (state_id : int) (name : string) (desc : string) (schema : string) =
  match get_state state_id with
  | None -> Obj.repr (-1)
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      if String.length name = 0 then Obj.repr (-3)
      else
        (try
           let json_schema = Yojson.Safe.from_string schema in
           (match json_schema with
            | `Assoc _ ->
               (match Par.Runtime.register_tool rt
                  ~name ~description:desc
                  ~input_schema:json_schema
                  ~handler:(fun input _token ->
                    Logs.warn (fun m ->
                      m "FFI tool '%s': no-op handler invoked \
                         (Python callback not yet supported)" name);
                    Par.Types.Success input)
                  () with
                | Ok _ -> Obj.repr 0
                | Error _ -> Obj.repr (-4))
            | _ -> Obj.repr (-2))
         with
          | Yojson.Json_error _ -> Obj.repr (-2)
          | _ -> Obj.repr (-1))) in
    result

external c_invoke_python_handler : int -> string -> string = "caml_invoke_python_handler"

let do_register_tool_with_handler (state_id : int) (name : string) (desc : string)
    (schema : string) (handler_id : int) =
  match get_state state_id with
  | None -> Obj.repr (-1)
  | Some _ ->
    dispatch state_id (fun rt _env ->
      if String.length name = 0 then Obj.repr (-3)
      else
        (try
           let json_schema = Yojson.Safe.from_string schema in
           (match json_schema with
            | `Assoc _ ->
               let handler_fn input _token =
                 let input_str = Yojson.Safe.to_string input in
                 let result_str = c_invoke_python_handler handler_id input_str in
                 let open Par.Types in
                 if String.length result_str = 0 then
                   Error {
                     category = Internal "python handler returned empty";
                     message = Printf.sprintf "Python handler %d returned empty" handler_id;
                     retryable = false;
                     metadata = [];
                   }
                 else
                   (try
                       let json = Yojson.Safe.from_string result_str in
                       (* A Python tool can hand the model rich content (an
                          image, say) through the shared envelope; anything
                          else is an ordinary JSON payload. *)
                       (match Par.Types.tool_content_of_yojson json with
                        | Result.Ok blocks -> Success_content blocks
                        | Result.Error _ -> Success json)
                     with _ ->
                       Error {
                         category = Internal "invalid JSON from Python handler";
                         message = "Python handler returned invalid JSON";
                         retryable = false;
                         metadata = [];
                       })
               in
               (match Par.Runtime.register_tool rt
                  ~name ~description:desc
                  ~input_schema:json_schema
                  ~handler:handler_fn
                  () with
                 | Ok _ -> Obj.repr 0
                 | Error _ -> Obj.repr (-4))
            | _ -> Obj.repr (-2))
         with
         | Yojson.Json_error _ -> Obj.repr (-2)
         | _ -> Obj.repr (-1)))

let do_set_tool_layer (state_id : int) (name : string) (layer : string) : int =
  match get_state state_id with
  | None -> -1
  | Some _ ->
    let layer = match String.lowercase_ascii layer with
      | "searchable" -> Some Par.Tool_registry.Searchable
      | "always" -> Some Par.Tool_registry.Always
      | _ -> None
    in
    (match layer with
     | None -> -1
     | Some layer ->
       (try
          let result = dispatch state_id (fun rt _env ->
            match Par.Runtime.set_tool_layer rt ~name ~layer with
            | Ok () -> Obj.repr 0
            | Error _ -> Obj.repr (-1)) in
          (Obj.obj result : int)
        with _ -> -1))

(* -------------------------------------------------------------------------- *)
(* Config parsers (unchanged from previous code)                              *)
(* -------------------------------------------------------------------------- *)
let parse_provider (s : string) : [> `Openai | `Anthropic | `Ollama | `Custom of string ] =
  match String.lowercase_ascii s with
  | "openai" -> `Openai
  | "anthropic" -> `Anthropic
  | "ollama" -> `Ollama
  | s -> `Custom s

(* JSON has one number type: a Python int such as temperature=1 arrives as
   `Int, while Yojson's to_float_option raises on it (GitHub #40 class). Accept
   both numeric tags; keep the old raise for non-numeric values. *)
let float_option_of_json (j : Yojson.Safe.t) : float option =
  match j with
  | `Int i -> Some (float_of_int i)
  | `Float f -> Some f
  | `Null -> None
  | j -> Yojson.Safe.Util.to_float_option j

let parse_model_config (json : Yojson.Safe.t) : Par.Types.model_config =
  let open Yojson.Safe.Util in
  let provider_str = json |> member "provider" |> to_string_option |> Option.value ~default:"openai" in
  let provider = parse_provider provider_str in
  let model_name = json |> member "model_name" |> to_string in
  let api_base = json |> member "api_base" |> to_string_option in
  let temperature = json |> member "temperature" |> float_option_of_json |> Option.value ~default:0.7 in
  let max_tokens = json |> member "max_tokens" |> to_int_option in
  let top_p = json |> member "top_p" |> float_option_of_json in
  let stop_sequences =
    match json |> member "stop_sequences" with
    | `Null -> []
    | `List _ as v -> Yojson.Safe.Util.to_list v |> List.filter_map Yojson.Safe.Util.to_string_option
    | _ -> []
  in
  let thinking_budget_tokens = json |> member "thinking_budget_tokens" |> to_int_option in
  let context_window = json |> member "context_window" |> to_int_option in
  { provider; model_name; api_base; temperature; max_tokens; top_p;
    stop_sequences = Some stop_sequences; thinking_budget_tokens; context_window }

let parse_system_prompt_template (json : Yojson.Safe.t) : Par.Types.system_prompt_template =
  let open Yojson.Safe.Util in
  let template = json |> member "template" |> to_string in
  let variables = json |> member "variables" |> to_list |> List.filter_map to_string_option in
  let required = json |> member "required" |> to_list |> List.filter_map to_string_option in
  { template; variables; required }

let parse_tool_descriptor (json : Yojson.Safe.t) : Par.Types.tool_descriptor =
  let open Yojson.Safe.Util in
  let name = json |> member "name" |> to_string in
  let description = json |> member "description" |> to_string in
  let input_schema = json |> member "input_schema" in
  let permission = Par.Types.Allow in
  let timeout = json |> member "timeout" |> float_option_of_json in
  let concurrency_limit = json |> member "concurrency_limit" |> to_int_option in
  { name; description; input_schema; output_schema = None; permission; timeout; concurrency_limit; on_update = None; cache_control = None }

let parse_resource_quota (json : Yojson.Safe.t) : Par.Types.resource_quota =
  let open Yojson.Safe.Util in
  let max_concurrent_tasks = json |> member "max_concurrent_tasks" |> to_int_option |> Option.value ~default:max_int in
  let max_concurrent_tools_per_agent = json |> member "max_concurrent_tools_per_agent" |> to_int_option |> Option.value ~default:max_int in
  let max_tokens_per_turn = json |> member "max_tokens_per_turn" |> to_int_option in
  let max_total_tokens = json |> member "max_total_tokens" |> to_int_option in
  { max_concurrent_tasks; max_concurrent_tools_per_agent; max_tokens_per_turn; max_total_tokens }

let parse_context_strategy (json : Yojson.Safe.t) : Par.Types.context_strategy option =
  let open Yojson.Safe.Util in
  match json |> member "context_strategy" with
  | `Assoc fields ->
    let tag =
      try List.assoc "tag" fields |> to_string
      with Not_found | Type_error _ ->
        failwith "context_strategy object missing or invalid 'tag' field"
    in
    (match tag with
     | "Truncate_oldest" ->
       Some (Par.Types.Truncate_oldest {
         keep_system = (try List.assoc "keep_system" fields |> to_bool_option |> Option.value ~default:true with Not_found | Type_error _ -> true);
         min_messages = (try List.assoc "min_messages" fields |> to_int_option |> Option.value ~default:4 with Not_found | Type_error _ -> 4);
       })
     | "Summarize" ->
       Some (Par.Types.Summarize {
         max_tokens = (try List.assoc "max_tokens" fields |> to_int_option |> Option.value ~default:4000 with Not_found | Type_error _ -> 4000);
         summary_model = None;  (* TODO: parse model_config option when supplied *)
       })
     | "Sliding_window" ->
       Some (Par.Types.Sliding_window {
         max_messages = (try List.assoc "max_messages" fields |> to_int_option |> Option.value ~default:100 with Not_found | Type_error _ -> 100);
         max_tokens = (try List.assoc "max_tokens" fields |> to_int_option |> Option.value ~default:200000 with Not_found | Type_error _ -> 200000);
       })
     | other ->
       failwith (Printf.sprintf "Unknown context_strategy tag: %s (expected Truncate_oldest|Summarize|Sliding_window)" other))
  | _ -> Some (Par.Types.Sliding_window { max_messages = 100; max_tokens = 200000 })

let parse_cache_strategy (json : Yojson.Safe.t) : Par.Types.cache_strategy =
  match json with
  | `Null -> Par.Types.No_caching
  | `String s when String.lowercase_ascii s = "no_caching" -> Par.Types.No_caching
  | `String s when String.lowercase_ascii s = "with_cache_of" ->
    failwith "cache_strategy 'with_cache_of' requires a TTL argument. Use [\"with_cache_of\", \"five_min\"] or [\"with_cache_of\", \"one_hour\"]"
  | `List [`String tag; `String ttl_str] ->
    let is_with_cache = String.lowercase_ascii tag = "with_cache_of" in
    if not is_with_cache then
      failwith (Printf.sprintf "Unknown cache_strategy tag: %s" tag);
    let ttl = match String.lowercase_ascii ttl_str with
      | "five_min" -> `Five_min
      | "one_hour" -> `One_hour
      | _ -> failwith (Printf.sprintf "Unknown cache ttl: %s" ttl_str)
    in
    Par.Types.With_cache_of ttl
  | other ->
    failwith (Printf.sprintf "Unknown cache_strategy: %s" (Yojson.Safe.to_string other))

let parse_agent_config (json : Yojson.Safe.t) : Par.Types.agent_config =
  let open Yojson.Safe.Util in
  let id = json |> member "id" |> to_string in
  let system_prompt = Par.Types.stable_prompt (json |> member "system_prompt" |> to_string) in
  let system_prompt_template = match json |> member "system_prompt_template" with
    | `Assoc _ as v -> Some (parse_system_prompt_template v)
    | _ -> None
  in
  let model = json |> member "model" |> parse_model_config in
  let tools = json |> member "tools" |> to_list |> List.map parse_tool_descriptor in
  let max_iterations = json |> member "max_iterations" |> to_int_option |> Option.value ~default:1000000 in
  let middleware = [] in
  let retry_policy = None in
  let context_strategy = parse_context_strategy json in
  let resource_quota = match json |> member "resource_quota" with
    | `Assoc _ as v -> Some (parse_resource_quota v)
    | _ -> None
  in
  let max_execution_time = json |> member "max_execution_time" |> float_option_of_json in
  let early_stopping_method =
    match json |> member "early_stopping_method" |> to_string_option with
    | Some "generate" | Some "Generate" -> Par.Types.Generate
    | _ -> Par.Types.Force
  in
  let on_max_tokens =
    match json |> member "on_max_tokens" |> to_string_option with
    | Some "retry" | Some "Retry" ->
      Some (Par.Types.Retry : Par.Types.on_max_tokens_behavior)
    | Some "continue" | Some "Continue" -> Some Par.Types.Continue
    | Some "return_partial" | Some "Return_partial" -> Some Par.Types.Return_partial
    | None -> None  (* omitted = Auto *)
    | Some other ->
      (* fail-fast on unknown string — typed rigor, no silent fallback *)
      failwith (Printf.sprintf "Unknown on_max_tokens value: %s (expected retry|continue|return_partial)" other)
  in
  let max_continuation_chunks = json |> member "max_continuation_chunks" |> to_int_option in
  (* PAR-p70 new fields — all optional, None means "use make_agent default" *)
  let context_compression_threshold = json |> member "context_compression_threshold" |> float_option_of_json in
  let compression_cooldown_messages = json |> member "compression_cooldown_messages" |> to_int_option in
  let context_window_override = json |> member "context_window_override" |> to_int_option in
  (* omitted -> None = Auto *)
  { id; system_prompt; system_prompt_template; model; tools; max_iterations;
    middleware; retry_policy; context_strategy; resource_quota;
    max_execution_time; tool_timeout = None; early_stopping_method;
    on_max_tokens; max_continuation_chunks;
    context_compression_threshold; compression_cooldown_messages; context_window_override;
    cache_strategy = parse_cache_strategy (json |> Yojson.Safe.Util.member "cache_strategy");
    approval_handler = None }

let do_register_agent (state_id : int) (config_json : string) =
  match get_state state_id with
  | None -> Obj.repr (-1)
  | Some _ ->
    dispatch state_id (fun rt _env ->
      (try
         let json = Yojson.Safe.from_string config_json in
         let config = parse_agent_config json in
         match Par.Runtime.register_agent rt config with
         | Ok () -> Obj.repr 0
         | Error _ -> Obj.repr (-1)
       with
        | exc ->
          fd_log ("[do_register_agent] EXCEPTION: " ^ Printexc.to_string exc);
          Obj.repr (-1)))

let do_register_agent_as_tool (state_id : int) (config_json : string) =
  match get_state state_id with
  | None -> Obj.repr (-1)
  | Some _ ->
    dispatch state_id (fun rt _env ->
      (try
         let open Yojson.Safe.Util in
         let json = Yojson.Safe.from_string config_json in
         let agent_id = json |> member "agent_id" |> to_string in
         let tool_name = json |> member "tool_name" |> to_string_option in
         let description = json |> member "description" |> to_string_option in
         let max_depth = json |> member "max_depth" |> to_int_option |> Option.value ~default:3 in
         let inherit_cancellation = json |> member "inherit_cancellation" |> to_bool_option |> Option.value ~default:true in
         match Par.Runtime.register_agent_as_tool rt ~agent_id
           ?tool_name ?description ~max_depth ~inherit_cancellation () with
         | Ok () -> Obj.repr 0
         | Error _ -> Obj.repr (-1)
       with
        | exc ->
          fd_log ("[do_register_agent_as_tool] EXCEPTION: " ^ Printexc.to_string exc);
          Obj.repr (-1)))

let parse_skill_descriptor (json : Yojson.Safe.t) : Par.Types.skill_descriptor option =
  let open Yojson.Safe.Util in
  try
    let schema_version = json |> member "schema_version" |> to_int in
    let id = json |> member "id" |> to_string in
    let name =
      try json |> member "name" |> to_string
      with Type_error _ -> id
    in
    let description = json |> member "description" |> to_string in
    let system_prompt_override =
      match json |> member "system_prompt_override" with
      | `Null -> None
      | `String s -> Some (Par.Types.Stable_prompt s)
      | `Assoc fields as obj ->
        let zone = try to_string (List.assoc "zone" fields) with _ -> "stable" in
        (match String.lowercase_ascii zone with
         | "stable" ->
           let text = to_string (List.assoc "text" fields) in
           Some (Par.Types.Stable_prompt text)
         | "volatile" ->
           let text = to_string (List.assoc "text" fields) in
           Some (Par.Types.Volatile_prompt text)
         | "both" ->
           let stable = to_string (List.assoc "stable" fields) in
           let volatile = to_string (List.assoc "volatile" fields) in
           Some (Par.Types.Both_prompts { stable; volatile })
         | _ -> Some (Par.Types.Stable_prompt (to_string obj)))
      | v -> Some (Par.Types.Stable_prompt (to_string v))
    in
    let tool_filter =
      match json |> member "tool_filter" with
      | `String "All" | `Null -> Par.Types.All_tools
      | `String s when String.length s >= 5 && String.sub s 0 5 = "Only " ->
        Par.Types.Only (String.split_on_char ',' (String.sub s 5 (String.length s - 5))
                        |> List.map String.trim)
      | `String s when String.length s >= 7 && String.sub s 0 7 = "Except " ->
        Par.Types.Except (String.split_on_char ',' (String.sub s 7 (String.length s - 7))
                          |> List.map String.trim)
      | _ -> Par.Types.All_tools
    in
    let trigger =
      match json |> member "trigger" with
      | `String "Manual" -> Par.Types.Manual
      | `String s when String.length s >= 7 && String.sub s 0 7 = "Keyword" ->
        Par.Types.Keyword { keywords = []; llm_confirm = true }
      | _ -> Par.Types.Auto
    in
    let expected_output =
      match json |> member "expected_output" with
      | `Null -> None
      | v -> Some v
    in
    Some {
      Par.Types.schema_version;
      id; name; description;
      system_prompt_override;
      tool_filter;
      trigger;
      expected_output;
      body_path = "";
    }
  with
  | Type_error _ -> None
  | _ -> None

let do_register_skill (state_id : int) (json_str : string) =
  match get_state state_id with
  | None -> Obj.repr (-1)
  | Some _ ->
    dispatch state_id (fun rt _env ->
      (try
         let json = Yojson.Safe.from_string json_str in
         match parse_skill_descriptor json with
         | None -> Obj.repr (-2)
         | Some descriptor ->
           (match Par.Runtime.register_skill rt descriptor with
            | Ok _ -> Obj.repr 0
            | Error _ -> Obj.repr (-4))
       with
       | exc ->
         fd_log ("[do_register_skill] EXCEPTION: " ^ Printexc.to_string exc);
         Obj.repr (-1)))

let do_replace_skill (state_id : int) (json_str : string) =
  match get_state state_id with
  | None -> Obj.repr (-1)
  | Some _ ->
    dispatch state_id (fun rt _env ->
      (try
         let json = Yojson.Safe.from_string json_str in
         match parse_skill_descriptor json with
         | None -> Obj.repr (-2)
         | Some descriptor ->
           (match Par.Runtime.replace_skill rt descriptor with
            | Ok _ -> Obj.repr 0
            | Error _ -> Obj.repr (-4))
       with
       | exc ->
         fd_log ("[do_replace_skill] EXCEPTION: " ^ Printexc.to_string exc);
         Obj.repr (-1)))

let do_unregister_skill (state_id : int) (skill_id : string) =
  match get_state state_id with
  | None -> Obj.repr (-1)
  | Some _ ->
    dispatch state_id (fun rt _env ->
      (try
         match Par.Runtime.unregister_skill rt skill_id with
         | Ok () -> Obj.repr 0
         | Error _ -> Obj.repr (-4)
       with
       | exc ->
         fd_log ("[do_unregister_skill] EXCEPTION: " ^ Printexc.to_string exc);
         Obj.repr (-1)))

let do_list_skills (state_id : int) : string =
  match get_state state_id with
  | None -> "[]"
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      let descriptors = Par.Runtime.list_skills rt in
      let json_items = List.map (fun (d : Par.Types.skill_descriptor) ->
        `Assoc [
          ("id", `String d.Par.Types.id);
          ("name", `String d.Par.Types.name);
          ("description", `String d.Par.Types.description);
        ]
      ) descriptors in
      Obj.repr (Yojson.Safe.to_string (`List json_items))) in
    Obj.obj result

let do_set_user_activated_skills (state_id : int) (skills_json : string) =
  match get_state state_id with
  | None -> Obj.repr (-1)
  | Some _ ->
    dispatch state_id (fun rt _env ->
      (try
         let json = Yojson.Safe.from_string skills_json in
         let skills = match json with
           | `List xs -> List.filter_map (function `String s -> Some s | _ -> None) xs
           | _ -> []
         in
         Par.Runtime.set_user_activated_skills rt skills;
         Obj.repr 0
       with
       | exc ->
         fd_log ("[do_set_user_activated_skills] EXCEPTION: " ^ Printexc.to_string exc);
         Obj.repr (-1)))

let do_get_user_activated_skills (state_id : int) : string =
  match get_state state_id with
  | None -> "[]"
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      let skills = Par.Runtime.get_user_activated_skills rt in
      let json_items = List.map (fun s -> `String s) skills in
      Obj.repr (Yojson.Safe.to_string (`List json_items))) in
    Obj.obj result

let invoke_result_json ~label
    (result : (Par.Types.invoke_result, Par.Types.error_category * Par.Types.conversation) result) : string =
  match result with
  | Ok { Par.Types.response = resp; conversation = _; invoke_id; _ } ->
    Printf.sprintf "{\"status\": \"ok\", \"content\": %s, \"invoke_id\": %s}"
      (Yojson.Safe.to_string (Par.Types.llm_response_to_yojson resp))
      (match invoke_id with
       | Some id -> Yojson.Safe.to_string (`String id)
       | None -> "null")
  | Error (Par.Types.Cancelled r, conv) ->
    Printf.sprintf "{\"status\": \"cancelled\", \"reason\": %s, \"conversation\": %s}"
      (Yojson.Safe.to_string (Par.Types.cancel_reason_to_yojson r))
      (Yojson.Safe.to_string (Par.Types.conversation_to_yojson conv))
  | Error (err, _) ->
    error_json (Printf.sprintf "%s failed: %s" label
                  (Yojson.Safe.to_string (Par.Types.error_category_to_yojson err)))

let with_extra_headers headers f =
  match headers with
  | [] -> f ()
  | hs -> Par.Http_headers.with_headers hs f

(* Python sends extra_headers as a JSON object ({"name": "value"}); accept a
   list of pairs too so the C bridge stays usable from other hosts. *)
let parse_headers_json (s : string) : ((string * string) list, string) result =
  if String.trim s = "" then Ok []
  else
    try
      match Yojson.Safe.from_string s with
      | `Assoc fields ->
        Ok (List.filter_map
              (function
                | (k, `String v) -> Some (k, v)
                | _ -> None)
              fields)
      | `List pairs ->
        Ok (List.filter_map
              (function
                | `List [ `String k; `String v ] -> Some (k, v)
                | _ -> None)
              pairs)
      | _ -> Error "extra_headers must be a JSON object or a list of pairs"
    with Yojson.Json_error e ->
      Error ("invalid extra_headers JSON: " ^ e)

let do_invoke (state_id : int) (agent_id : string) (message : string)
    ?save ?update_current ?content ?durable ?invoke_id ?(extra_headers = []) () =
  match get_state state_id with
  | None -> None
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      (try
         let result =
           with_extra_headers extra_headers (fun () ->
             match content with
             | None ->
               Par.Runtime.invoke rt ~agent_id ~message ?save ?update_current
                 ?durable ?invoke_id ()
             | Some blocks ->
               Par.Runtime.invoke_content rt ~agent_id ~content:blocks ?save ?update_current
                 ?durable ?invoke_id ())
         in
         Obj.repr (Some (invoke_result_json ~label:"Invoke" result))
       with e -> Obj.repr (Some (error_json (Printexc.to_string e))))) in
    (Obj.obj result : string option)

(* Recovery of a durable invoke whose writer died (PAR-mrr). Eligibility is
   enforced in the runtime: only ids rehydrated at startup, never a live run. *)
let do_recover_invoke ?save ?update_current ?on_cancel
    (state_id : int) (invoke_id : string) =
  match get_state state_id with
  | None -> None
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      (try
         let result = Par.Runtime.recover_invoke rt ~invoke_id ?save
             ?update_current ?on_cancel () in
         Obj.repr (Some (invoke_result_json ~label:"Recovery" result))
       with e -> Obj.repr (Some (error_json (Printexc.to_string e))))) in
    (Obj.obj result : string option)

let do_recover_invoke_policy (state_id : int) (invoke_id : string)
    (save_int : int) (update_int : int) (keep_checkpoint : int) =
  do_recover_invoke state_id invoke_id
    ~save:(save_int <> 0) ~update_current:(update_int <> 0)
    ~on_cancel:(if keep_checkpoint <> 0 then `Keep_checkpoint else `Discard)

let orphaned_invoke_info_json (info : Par.Types.orphaned_invoke_info) =
  let status, pending_approval =
    match info.status with
    | Par.Types.Interrupted -> ("interrupted", `Null)
    | Par.Types.Awaiting_approval pa ->
      ("awaiting_approval", Par.Types.pending_approval_to_yojson pa)
  in
  `Assoc [
    ("invoke_id", `String info.invoke_id);
    ("agent_id", `String info.agent_id);
    ("session_id", `String info.session_id);
    ("updated_at", `Float info.updated_at);
    ("iteration", `Int info.iteration);
    ("message_count", `Int info.message_count);
    ("estimated_context_tokens", `Int info.estimated_context_tokens);
    ("status", `String status);
    ("pending_approval", pending_approval);
  ]

let orphaned_invoke_inspection_json
    (inspection : Par.Types.orphaned_invoke_inspection) =
  `Assoc [
    ("info", orphaned_invoke_info_json inspection.info);
    ("conversation",
     Par.Types.conversation_to_yojson inspection.conversation);
  ]

let do_list_orphaned_invoke_infos (state_id : int) : string =
  match get_state state_id with
  | None -> "[]"
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      let json =
        match Par.Runtime.list_orphaned_invoke_infos rt with
        | Ok infos ->
          `List (List.map orphaned_invoke_info_json infos)
        | Error e ->
          `Assoc [("error", `String
                     (Par.Types.string_of_error_category e))]
      in
      Obj.repr (Yojson.Safe.to_string json)) in
    Obj.obj result

let do_inspect_orphaned_invoke (state_id : int) (invoke_id : string) : string =
  match get_state state_id with
  | None -> error_json "invalid runtime handle"
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      let json =
        match Par.Runtime.inspect_orphaned_invoke rt ~invoke_id with
        | Ok inspection ->
          Yojson.Safe.to_string
            (orphaned_invoke_inspection_json inspection)
        | Error e -> error_json (Par.Types.string_of_error_category e)
      in
      Obj.repr json) in
    Obj.obj result

let do_restore_orphaned_invoke (state_id : int) (invoke_id : string) : string =
  match get_state state_id with
  | None -> error_json "invalid runtime handle"
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      let json =
        match Par.Runtime.restore_orphaned_invoke rt ~invoke_id with
        | Ok inspection ->
          Yojson.Safe.to_string
            (orphaned_invoke_inspection_json inspection)
        | Error e -> error_json (Par.Types.string_of_error_category e)
      in
      Obj.repr json) in
    Obj.obj result

let do_discard_orphaned_invoke (state_id : int) (invoke_id : string) : string =
  match get_state state_id with
  | None -> error_json "invalid runtime handle"
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      let json =
        match Par.Runtime.discard_orphaned_invoke rt ~invoke_id with
        | Ok () -> "{\"status\": \"ok\"}"
        | Error e -> error_json (Par.Types.string_of_error_category e)
      in
      Obj.repr json) in
    Obj.obj result

let do_list_orphaned_invokes (state_id : int) : string =
  match get_state state_id with
  | None -> "[]"
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      let items =
        List.map (fun (invoke_id, agent_id) ->
          `Assoc [("invoke_id", `String invoke_id); ("agent_id", `String agent_id)])
          (Par.Runtime.list_orphaned_invokes rt)
      in
      Obj.repr (Yojson.Safe.to_string (`List items))) in
    Obj.obj result

let do_invoke_generate (state_id : int) (agent_id : string) (message : string)
    ?save ?update_current () =
  match get_state state_id with
  | None -> None
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      (try
         let result = Par.Runtime.invoke_generate rt ~agent_id ~message
            ?save ?update_current () in
         (* Envelope uses "result" key because the response is a structured
            generate_result, not a raw llm_response. Python agent unwraps with
            json.loads(...)["result"]. See long-output-generation-mode-plan §3.1.4. *)
          let json = match result with
            | Ok gen_result ->
              Printf.sprintf "{\"status\": \"ok\", \"result\": %s}"
                (Yojson.Safe.to_string (Par.Types.generate_result_to_yojson gen_result))
            | Error (Par.Types.Cancelled r, conv) ->
              Printf.sprintf "{\"status\": \"cancelled\", \"reason\": %s, \"conversation\": %s}"
                (Yojson.Safe.to_string (Par.Types.cancel_reason_to_yojson r))
                (Yojson.Safe.to_string (Par.Types.conversation_to_yojson conv))
            | Error (err, _) ->
              error_json (Printf.sprintf "Generate failed: %s"
                (Yojson.Safe.to_string (Par.Types.error_category_to_yojson err)))
         in
         Obj.repr (Some json)
       with e -> Obj.repr (Some (error_json (Printexc.to_string e))))) in
    (Obj.obj result : string option)

let do_invoke_structured (state_id : int) (agent_id : string) (message : string) (schema_json : string) =
  match get_state state_id with
  | None -> None
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      (try
         let response_schema = Yojson.Safe.from_string schema_json in
         let result = Par.Runtime.invoke_structured rt
           ~agent_id ~message ~response_schema () in
          let json = match result with
            | Ok { Par.Types.value; raw_response; conversation = _; attempts } ->
              Printf.sprintf
                "{\"status\": \"ok\", \"value\": %s, \"raw\": %s, \"attempts\": %d}"
                (Yojson.Safe.to_string value)
                (Yojson.Safe.to_string (Par.Types.llm_response_to_yojson raw_response))
                attempts
            | Error (Par.Types.Cancelled r, conv) ->
              Printf.sprintf "{\"status\": \"cancelled\", \"reason\": %s, \"conversation\": %s}"
                (Yojson.Safe.to_string (Par.Types.cancel_reason_to_yojson r))
                (Yojson.Safe.to_string (Par.Types.conversation_to_yojson conv))
            | Error (err, _) ->
              error_json (Printf.sprintf "Invoke_structured failed: %s"
                (Yojson.Safe.to_string (Par.Types.error_category_to_yojson err)))
         in
         Obj.repr (Some json)
       with e -> Obj.repr (Some (error_json (Printexc.to_string e))))) in
    (Obj.obj result : string option)

(* Wire the C chunk-callback defined in par_ffi.c. The runtime stores
   g_chunk_callback / g_chunk_user_data globally before par_invoke_stream
   is called; we fire the closure for each chunk produced by
   Runtime.invoke. Each call happens while holding ocaml_lock, so the
   Python closure must be non-blocking and must not call back into
   par_*. The closure typically pushes the JSON chunk onto a Python
   queue.Queue for the iterator's __next__() to consume. *)
external caml_dispatch_chunk_to_c : string -> unit = "caml_dispatch_chunk_to_c"

(* Reads the C-side atomic cancel flag set by par_cancel_stream. The flag
   is process-global and lock-free; see par_ffi.c::par_cancel_stream for
   why it cannot route through ocaml_lock (held by the in-flight stream). *)
external caml_stream_cancel_requested : unit -> int = "caml_stream_cancel_requested"

(* v0.7.10 PAR-7be: per-stream-handle C bridge. Eliminates the Python daemon
   thread entirely — chunks flow via a C-side per-handle queue that
   par_stream_poll reads without entering OCaml runtime. See
   .sisyphus/plans/v0.7.10-PLAN.md for design. *)
external caml_dispatch_chunk_to_c_with_handle : nativeint -> string -> unit
  = "caml_dispatch_chunk_to_c_with_handle"
external caml_stream_finish : nativeint -> string -> int -> unit
  = "caml_stream_finish_to_c_byte" "caml_stream_finish_to_c"
external caml_stream_cancel_state : nativeint -> int = "caml_stream_cancel_state"
external caml_get_pending_stream_handle : unit -> nativeint
  = "caml_get_pending_stream_handle"

(* Raised inside the on_chunk closure to abort an in-flight stream. It
   propagates up through llm.stream_fn -> run_llm_with_optional_streaming
   -> Runtime.invoke (which has no surrounding try/with) and is caught by
   do_invoke_stream, which returns a "cancelled" envelope instead of an
   error so callers can distinguish cancellation from a real failure. *)
exception Stream_cancelled

(* v0.9.x Wave 3: async invoke trio. Mirrors streaming start/poll/cancel
   pattern. Reuses par_stream_handle_t and caml_stream_cancel_state for
   the cancel flag — identical mechanism, just no chunks flowing. *)

(* C-side pending handle slot, set by par_invoke_start before the OCaml
   callback fires. *)
external caml_get_pending_invoke_handle : unit -> nativeint
  = "caml_get_pending_invoke_handle"
external caml_invoke_finish : nativeint -> string -> int -> unit
  = "caml_stream_finish_to_c_byte" "caml_stream_finish_to_c"

let do_invoke_start (state_id : int) (agent_id : string) (message : string)
    ?(save=false) ?(update_current=false) ?(extra_headers = []) () =
  let handle : nativeint = caml_get_pending_invoke_handle () in
  match get_state state_id with
  | None ->
    caml_invoke_finish handle (error_json "Invalid runtime handle") 1
  | Some _ ->
    dispatch_async state_id (fun rt _env ->
      let cancel_flag = Par.Runtime.cancel_stream_requested rt in
      cancel_flag := false;
      (try
         let on_chunk _chunk =
           if caml_stream_cancel_state handle = 1 then begin
             cancel_flag := true;
             raise Stream_cancelled
           end
         in
         let result = with_extra_headers extra_headers (fun () ->
           Par.Runtime.invoke rt ~agent_id ~message ~on_chunk:(Some on_chunk)
             ~save ~update_current ()) in
         let json = match result with
           | Ok { Par.Types.response = resp; conversation = _; approval_pending = _; _ } ->
             Printf.sprintf "{\"status\": \"ok\", \"content\": %s}"
               (Yojson.Safe.to_string (Par.Types.llm_response_to_yojson resp))
           | Error (Par.Types.Cancelled r, conv) ->
             Printf.sprintf "{\"status\": \"cancelled\", \"reason\": %s, \"conversation\": %s}"
               (Yojson.Safe.to_string (Par.Types.cancel_reason_to_yojson r))
               (Yojson.Safe.to_string (Par.Types.conversation_to_yojson conv))
           | Error (err, _) ->
             error_json (Printf.sprintf "Invoke failed: %s"
               (Yojson.Safe.to_string (Par.Types.error_category_to_yojson err)))
         in
         caml_invoke_finish handle json 0
       with
       | Stream_cancelled ->
         cancel_flag := false;
         caml_invoke_finish handle
           "{\"status\": \"cancelled\", \"reason\": \"User_cancelled\"}" 0
       | e ->
         caml_invoke_finish handle (error_json (Printexc.to_string e)) 1);
      Obj.repr ())

let do_invoke_stream (state_id : int) (agent_id : string) (message : string) =
  match get_state state_id with
  | None -> error_json "Invalid runtime handle"
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      let cancel_flag = Par.Runtime.cancel_stream_requested rt in
      cancel_flag := false;
      let chunk_buf = ref [] in
      (try
         let on_chunk chunk =
           if !cancel_flag || caml_stream_cancel_requested () = 1 then begin
             cancel_flag := true;
             raise Stream_cancelled
           end else begin
             let json =
               Par.Types.llm_response_chunk_to_yojson chunk
               |> Yojson.Safe.to_string
             in
             (* Fire the C callback FIRST so Python sees the chunk as soon
                as the SSE parser produced it. caml_dispatch_chunk_to_c is
                a no-op when no callback is registered (g_chunk_callback
                is NULL on the C side). *)
             (try caml_dispatch_chunk_to_c json with _ -> ());
             chunk_buf := json :: !chunk_buf
           end
         in
         let result = Par.Runtime.invoke rt
           ~agent_id ~message
           ~on_chunk:(Some on_chunk)
           () in
         let chunks_json =
           `List (List.rev_map (fun s -> `Assoc [("chunk", Yojson.Safe.from_string s)]) !chunk_buf)
           |> Yojson.Safe.to_string
         in
          let json = match result with
            | Ok { Par.Types.response = resp; conversation = _; approval_pending = _; _ } ->
              Printf.sprintf "{\"status\": \"ok\", \"content\": %s, \"chunks\": %s}"
                (Yojson.Safe.to_string (Par.Types.llm_response_to_yojson resp))
                chunks_json
            | Error (Par.Types.Cancelled r, conv) ->
              Printf.sprintf "{\"status\": \"cancelled\", \"reason\": %s, \"conversation\": %s, \"chunks\": %s}"
                (Yojson.Safe.to_string (Par.Types.cancel_reason_to_yojson r))
                (Yojson.Safe.to_string (Par.Types.conversation_to_yojson conv))
                chunks_json
            | Error (err, _) ->
              error_json (Printf.sprintf "Invoke_stream failed: %s"
                (Yojson.Safe.to_string (Par.Types.error_category_to_yojson err)))
          in
          Obj.repr json
       with
       | Stream_cancelled ->
         cancel_flag := false;
         let chunks_json =
           `List (List.rev_map (fun s -> `Assoc [("chunk", Yojson.Safe.from_string s)]) !chunk_buf)
           |> Yojson.Safe.to_string
         in
         Obj.repr (Printf.sprintf "{\"status\": \"cancelled\", \"chunks\": %s}" chunks_json)
        | e -> Obj.repr (error_json (Printexc.to_string e)))) in
    (Obj.obj result : string)

(* v0.7.10 PAR-7be: async variant. Enqueues streaming work via dispatch_async
   (no slot_take — caller returns immediately and polls C-side queue).
   Reads its stream handle from the C-side TLS slot set by par_stream_start
   before invoking this callback. *)
let do_invoke_stream_start (state_id : int) (agent_id : string) (message : string)
    ~extra_headers =
  let handle : nativeint = caml_get_pending_stream_handle () in
  match get_state state_id with
  | None ->
    caml_stream_finish handle (error_json "Invalid runtime handle") 1
  | Some _ ->
    dispatch_async state_id (fun rt _env ->
      let cancel_flag = Par.Runtime.cancel_stream_requested rt in
      cancel_flag := false;
      let chunk_buf = ref [] in
      (try
         let on_chunk chunk =
           if caml_stream_cancel_state handle = 1 then begin
             cancel_flag := true;
             raise Stream_cancelled
           end else begin
             let json =
               Par.Types.llm_response_chunk_to_yojson chunk
               |> Yojson.Safe.to_string
             in
             (try caml_dispatch_chunk_to_c_with_handle handle json with _ -> ());
             chunk_buf := json :: !chunk_buf
           end
         in
         let result = with_extra_headers extra_headers (fun () ->
           Par.Runtime.invoke rt ~agent_id ~message ~on_chunk:(Some on_chunk) ()) in
         let chunks_json =
           `List (List.rev_map (fun s -> `Assoc [("chunk", Yojson.Safe.from_string s)]) !chunk_buf)
           |> Yojson.Safe.to_string
         in
          let final = match result with
            | Ok { Par.Types.response = resp; conversation = _; approval_pending = _; _ } ->
              Printf.sprintf "{\"status\": \"ok\", \"content\": %s, \"chunks\": %s}"
                (Yojson.Safe.to_string (Par.Types.llm_response_to_yojson resp)) chunks_json
            | Error (Par.Types.Cancelled r, conv) ->
              Printf.sprintf "{\"status\": \"cancelled\", \"reason\": %s, \"conversation\": %s, \"chunks\": %s}"
                (Yojson.Safe.to_string (Par.Types.cancel_reason_to_yojson r))
                (Yojson.Safe.to_string (Par.Types.conversation_to_yojson conv))
                chunks_json
            | Error (err, _) ->
              error_json (Printf.sprintf "Invoke_stream failed: %s"
                (Yojson.Safe.to_string (Par.Types.error_category_to_yojson err)))
         in
         caml_stream_finish handle final 0
       with
       | Stream_cancelled ->
         cancel_flag := false;
         let chunks_json =
           `List (List.rev_map (fun s -> `Assoc [("chunk", Yojson.Safe.from_string s)]) !chunk_buf)
           |> Yojson.Safe.to_string
         in
         caml_stream_finish handle
           (Printf.sprintf "{\"status\": \"cancelled\", \"chunks\": %s}" chunks_json) 0
       | e ->
         caml_stream_finish handle (error_json (Printexc.to_string e)) 1);
      Obj.repr ())

exception Workflow_parse_error of string

let parse_workflow (json : Yojson.Safe.t) :
    (Par.Types.workflow, Par.Types.error_category) result =
  let fail msg = raise (Workflow_parse_error msg) in
  let string_field fields key =
    match List.assoc_opt key fields with
    | Some (`String value) -> value
    | Some _ -> fail (Printf.sprintf "%s must be a string" key)
    | None -> fail (Printf.sprintf "%s is required" key)
  in
  let optional_int fields key default =
    match List.assoc_opt key fields with
    | None | Some `Null -> default
    | Some (`Int value) -> value
    | Some _ -> fail (Printf.sprintf "%s must be an integer" key)
  in
  let optional_float fields key default =
    match List.assoc_opt key fields with
    | None | Some `Null -> default
    | Some (`Float value) -> value
    | Some (`Int value) -> float_of_int value
    | Some _ -> fail (Printf.sprintf "%s must be a number" key)
  in
  let variables fields =
    match List.assoc_opt "variables" fields with
    | None | Some `Null -> []
    | Some (`Assoc entries) -> entries
    | Some (`List entries) ->
      List.map (function
        | `List [ `String key; value ] -> key, value
        | _ ->
          fail
            "variables list entries must be [name, value] pairs")
        entries
    | Some _ -> fail "variables must be an object or list of [name, value] pairs"
  in
  let failure_policy fields =
    match List.assoc_opt "failure_policy" fields with
    | None | Some `Null -> Par.Types.Fail_fast
    | Some (`String "Fail_fast") -> Par.Types.Fail_fast
    | Some (`String "Continue_on_failure") ->
      Par.Types.Continue_on_failure
    | Some policy_json ->
      (match Par.Types.failure_policy_of_yojson policy_json with
       | Ok policy -> policy
       | Error msg -> fail ("failure_policy: " ^ msg))
  in
  try
    let fields =
      match json with
      | `Assoc fields -> fields
      | _ -> fail "workflow definition must be a JSON object"
    in
    let steps_json =
      match List.assoc_opt "steps" fields with
      | Some steps -> steps
      | None -> fail "steps is required"
    in
    let steps =
      match Par.Types.workflow_step_of_yojson steps_json with
      | Ok steps -> steps
      | Error msg -> fail ("steps: " ^ msg)
    in
    let def : Par.Types.workflow_def = {
      id = string_field fields "id";
      name = string_field fields "name";
      version = optional_int fields "version" 1;
      steps;
      variables = variables fields;
      failure_policy = failure_policy fields;
      parallel_limit = optional_int fields "parallel_limit" 4;
      timeout = optional_float fields "timeout" 3600.0;
    } in
    match Par.Validation.validate_workflow_def def with
    | Ok () -> Ok ({ def; on_complete = None } : Par.Types.workflow)
    | Error msg -> Result.Error (Par.Types.Invalid_input msg)
  with Workflow_parse_error msg ->
    Result.Error (Par.Types.Invalid_input ("workflow: " ^ msg))

let do_submit_workflow (state_id : int) (workflow_json : string) =
  match get_state state_id with
  | None -> None
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      (try
         let json = Yojson.Safe.from_string workflow_json in
         let response =
           match parse_workflow json with
           | Error err ->
             error_json (Printf.sprintf "submit_workflow failed: %s"
               (Yojson.Safe.to_string
                  (Par.Types.error_category_to_yojson err)))
           | Ok wf ->
             (match Par.Runtime.submit_workflow rt wf with
              | Ok run_id ->
                Printf.sprintf
                  "{\"status\": \"ok\", \"workflow_run_id\": \"%s\"}"
                  (Par.Types.Workflow_run_id.to_string run_id)
              | Error err ->
                error_json (Printf.sprintf "submit_workflow failed: %s"
                  (Yojson.Safe.to_string
                     (Par.Types.error_category_to_yojson err))))
         in
         Obj.repr (Some response)
       with e -> Obj.repr (Some (error_json (Printexc.to_string e))))) in
    (Obj.obj result : string option)

let do_submit_workflow_async (state_id : int) (workflow_json : string) =
  match get_state state_id with
  | None -> None
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      (try
         let json = Yojson.Safe.from_string workflow_json in
         let response =
           match parse_workflow json with
           | Error err ->
             error_json (Printf.sprintf
               "submit_workflow_async failed: %s"
               (Yojson.Safe.to_string
                  (Par.Types.error_category_to_yojson err)))
           | Ok wf ->
             (match Par.Runtime.submit_workflow_async rt wf with
              | Ok run_id ->
                Printf.sprintf
                  "{\"status\": \"ok\", \"workflow_run_id\": \"%s\"}"
                  (Par.Types.Workflow_run_id.to_string run_id)
              | Error err ->
                error_json (Printf.sprintf
                  "submit_workflow_async failed: %s"
                  (Yojson.Safe.to_string
                     (Par.Types.error_category_to_yojson err))))
         in
         Obj.repr (Some response)
       with e -> Obj.repr (Some (error_json (Printexc.to_string e))))) in
    (Obj.obj result : string option)

let do_approve_workflow (state_id : int) (run_id : string) (approver : string) =
  match get_state state_id with
  | None -> -1
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      (try
         let wf_id = Par.Types.Workflow_run_id.of_string run_id in
         let result = Par.Runtime.approve_workflow rt wf_id ~approver in
         (match result with
          | Ok () -> Obj.repr 0
          | Error _ -> Obj.repr (-1))
       with _ -> Obj.repr (-1))) in
    (Obj.obj result : int)

let do_resume_workflow (state_id : int) (run_id : string) =
  match get_state state_id with
  | None -> None
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      (try
         let wf_id = Par.Types.Workflow_run_id.of_string run_id in
         let result = Par.Runtime.resume_workflow rt wf_id in
         let json = match result with
           | Ok (Some wf_result) ->
             Printf.sprintf "{\"status\": \"ok\", \"result\": %s}"
               (Yojson.Safe.to_string (Par.Types.workflow_result_to_yojson wf_result))
           | Ok None -> "{\"status\": \"ok\", \"result\": null}"
           | Error err ->
             error_json (Printf.sprintf "resume_workflow failed: %s"
               (Yojson.Safe.to_string (Par.Types.error_category_to_yojson err)))
         in
         Obj.repr (Some json)
       with e -> Obj.repr (Some (error_json (Printexc.to_string e))))) in
    (Obj.obj result : string option)

let do_recover_workflow (state_id : int) (run_id : string) =
  match get_state state_id with
  | None -> None
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      (try
         let wf_id = Par.Types.Workflow_run_id.of_string run_id in
         let json =
           match Par.Runtime.recover_workflow rt wf_id with
           | Ok (Some wf_result) ->
             Printf.sprintf "{\"status\": \"ok\", \"result\": %s}"
               (Yojson.Safe.to_string
                  (Par.Types.workflow_result_to_yojson wf_result))
           | Ok None -> "{\"status\": \"ok\", \"result\": null}"
           | Error err ->
             error_json (Printf.sprintf "recover_workflow failed: %s"
               (Yojson.Safe.to_string
                  (Par.Types.error_category_to_yojson err)))
         in
         Obj.repr (Some json)
       with e -> Obj.repr (Some (error_json (Printexc.to_string e))))) in
    (Obj.obj result : string option)

(* -------------------------------------------------------------------------- *)
(* Durable workflow instances / state machines                                *)
(* -------------------------------------------------------------------------- *)

let workflow_api state_id f =
  match get_state state_id with
  | None -> Some (error_json "Invalid runtime handle")
  | Some _ ->
    let result =
      dispatch state_id (fun rt _env ->
        try
          Obj.repr
            (Some
               (Par.Runtime.with_trace rt ~name:"workflow.api"
                  ~attributes:[] (fun () -> f rt)))
        with exn ->
          Obj.repr (Some (error_json ("workflow: " ^ Printexc.to_string exn))))
    in
    (Obj.obj result : string option)

let workflow_error label error =
  error_json
    (Printf.sprintf "%s: %s" label
       (Yojson.Safe.to_string
          (Par.Types.error_category_to_yojson error)))

let workflow_ok fields =
  Yojson.Safe.to_string (`Assoc (("status", `String "ok") :: fields))

let json_field fields key =
  match List.assoc_opt key fields with
  | Some (`String value) -> Ok value
  | Some _ -> Result.Error (key ^ " must be a string")
  | None -> Result.Error (key ^ " is required")

let optional_json_string fields key =
  match List.assoc_opt key fields with
  | None | Some `Null -> Ok None
  | Some (`String value) -> Ok (Some value)
  | Some _ -> Result.Error (key ^ " must be a string")

let optional_json_int fields key =
  match List.assoc_opt key fields with
  | None | Some `Null -> Ok None
  | Some (`Int value) -> Ok (Some value)
  | Some _ -> Result.Error (key ^ " must be an integer")

let optional_json_float fields key =
  match List.assoc_opt key fields with
  | None | Some `Null -> Ok None
  | Some (`Float value) -> Ok (Some value)
  | Some (`Int value) -> Ok (Some (float_of_int value))
  | Some _ -> Result.Error (key ^ " must be a number")

let ( let* ) result f =
  match result with
  | Ok value -> f value
  | Error _ as error -> error

let definition_info_json (info : Par.Workflow_runtime.definition_info) =
  `Assoc [
    ("id", `String info.id);
    ("name", `String info.name);
    ("version", `Int info.version);
    ("state_schema_version", `Int info.state_schema_version);
    ("transition_count", `Int info.transition_count);
  ]

let do_workflow_register_definition state_id json_text =
  workflow_api state_id (fun rt ->
    try
      let json = Yojson.Safe.from_string json_text in
      match Par.Workflow_runtime.state_machine_definition_of_yojson json with
      | Error message ->
        error_json ("register_workflow_definition: " ^ message)
      | Ok definition ->
        (match
           Par.Workflow_runtime.register_json_definition
             (Par.Runtime.workflow_runtime rt) definition
         with
         | Ok info ->
           workflow_ok [("definition", definition_info_json info)]
         | Error error ->
           workflow_error "register_workflow_definition" error)
    with Yojson.Json_error message ->
      error_json ("register_workflow_definition: invalid JSON: " ^ message))

let do_workflow_list_definitions state_id =
  workflow_api state_id (fun rt ->
    match
      Par.Workflow_runtime.list_definitions
        (Par.Runtime.workflow_runtime rt)
    with
    | Ok definitions ->
      workflow_ok [
        ("definitions",
         `List (List.map definition_info_json definitions));
      ]
    | Error error ->
      workflow_error "list_workflow_definitions" error)

let parse_workflow_definition_target fields =
  let open Result in
  let* id = json_field fields "id" in
  let* version =
    match optional_json_int fields "version" with
    | Ok (Some version) -> Ok version
    | Ok None -> Result.Error "version is required"
    | Error message -> Result.Error message
  in
  Ok (id, version)

let do_register_workflow state_id workflow_json =
  workflow_api state_id (fun rt ->
    try
      match parse_workflow (Yojson.Safe.from_string workflow_json) with
      | Error error ->
        workflow_error "register_workflow" error
      | Ok workflow ->
        (match Par.Runtime.register_workflow rt workflow with
         | Ok () -> workflow_ok []
         | Error error ->
           workflow_error "register_workflow" error)
    with Yojson.Json_error message ->
      error_json ("register_workflow: invalid JSON: " ^ message))

let do_get_workflow_definition state_id workflow_id version =
  workflow_api state_id (fun rt ->
    match
      Par.Runtime.get_workflow_definition rt ~id:workflow_id ~version
    with
    | None -> workflow_ok [("definition", `Null)]
    | Some workflow ->
      workflow_ok [
        ("definition", Par.Types.workflow_def_to_yojson workflow.def);
      ])

let do_list_workflow_definitions state_id =
  workflow_api state_id (fun rt ->
    let definitions =
      Par.Runtime.list_workflow_definitions rt
      |> List.map Par.Types.workflow_definition_info_to_yojson
    in
    workflow_ok [("definitions", `List definitions)])

let do_deprecate_workflow state_id json_text =
  workflow_api state_id (fun rt ->
    try
      match Yojson.Safe.from_string json_text with
      | `Assoc fields ->
        let parsed =
          let open Result in
          let* id, version = parse_workflow_definition_target fields in
          let* deprecated =
            match List.assoc_opt "deprecated" fields with
            | None | Some `Null -> Ok true
            | Some (`Bool value) -> Ok value
            | Some _ -> Result.Error "deprecated must be a boolean"
          in
          Ok (id, version, deprecated)
        in
        (match parsed with
         | Error message ->
           error_json ("deprecate_workflow: " ^ message)
         | Ok (id, version, deprecated) ->
           (match
              Par.Runtime.deprecate_workflow rt ~id ~version ~deprecated
            with
            | Ok () -> workflow_ok []
            | Error error ->
              workflow_error "deprecate_workflow" error))
      | _ -> error_json "deprecate_workflow: expected a JSON object"
    with Yojson.Json_error message ->
      error_json ("deprecate_workflow: invalid JSON: " ^ message))

let do_unregister_workflow state_id json_text =
  workflow_api state_id (fun rt ->
    try
      match Yojson.Safe.from_string json_text with
      | `Assoc fields ->
        (match parse_workflow_definition_target fields with
         | Error message ->
           error_json ("unregister_workflow: " ^ message)
         | Ok (id, version) ->
           (match Par.Runtime.unregister_workflow rt ~id ~version with
            | Ok () -> workflow_ok []
            | Error error ->
              workflow_error "unregister_workflow" error))
      | _ -> error_json "unregister_workflow: expected a JSON object"
    with Yojson.Json_error message ->
      error_json ("unregister_workflow: invalid JSON: " ^ message))

let do_get_workflow_runtime_definition state_id definition_id version =
  workflow_api state_id (fun rt ->
    match
      Par.Workflow_runtime.get_definition
        (Par.Runtime.workflow_runtime rt)
        ~id:definition_id ~version
    with
    | Ok None -> workflow_ok [("definition", `Null)]
    | Ok (Some definition) ->
      workflow_ok [
        ("definition",
         Par.Workflow_runtime.state_machine_definition_to_yojson definition);
      ]
    | Error error ->
      workflow_error "get_workflow_runtime_definition" error)

let do_workflow_create_instance state_id json_text =
  workflow_api state_id (fun rt ->
    try
      match Yojson.Safe.from_string json_text with
      | `Assoc fields ->
        let parsed =
          let* definition_id = json_field fields "definition_id" in
          let* definition_version =
            match optional_json_int fields "definition_version" with
            | Ok (Some version) -> Ok version
            | Ok None -> Result.Error "definition_version is required"
            | Error message -> Result.Error message
          in
          let state =
            Option.value (List.assoc_opt "state" fields) ~default:`Null
          in
          let* instance_id = optional_json_string fields "instance_id" in
          let* business_key = optional_json_string fields "business_key" in
          let* state_schema_version =
            optional_json_int fields "state_schema_version"
          in
          Ok (definition_id, definition_version, state,
              instance_id, business_key, state_schema_version)
        in
        (match parsed with
         | Error message -> error_json ("create_workflow_instance: " ^ message)
         | Ok (definition_id, definition_version, state,
               instance_id, business_key, state_schema_version) ->
           (match
              Par.Workflow_runtime.create_instance_json
                (Par.Runtime.workflow_runtime rt)
                ~definition_id ~definition_version ?instance_id ?business_key
                ?state_schema_version ~state ()
            with
            | Ok instance ->
              workflow_ok
                [("instance", Par.Types.workflow_instance_to_yojson instance)]
            | Error error -> workflow_error "create_workflow_instance" error))
      | _ -> error_json "create_workflow_instance: expected a JSON object"
    with Yojson.Json_error message ->
      error_json ("create_workflow_instance: invalid JSON: " ^ message))

let do_workflow_get_instance state_id instance_id =
  workflow_api state_id (fun rt ->
    match
      Par.Workflow_runtime.get_store
        (Par.Runtime.workflow_runtime rt) instance_id
    with
    | Ok None ->
      error_json ("workflow instance not found: " ^ instance_id)
    | Ok (Some store) ->
      workflow_ok [("store", Par.Types.workflow_store_to_yojson store)]
    | Error error -> workflow_error "get_workflow_instance" error)

let workflow_phase_of_string = function
  | "active" -> Some Par.Types.Instance_active
  | "waiting" -> Some Par.Types.Instance_waiting
  | "suspended" -> Some Par.Types.Instance_suspended
  | "completed" -> Some Par.Types.Instance_completed
  | "failed" -> Some Par.Types.Instance_failed
  | "cancelled" -> Some Par.Types.Instance_cancelled
  | _ -> None

let rec workflow_json_matches expected actual =
  match expected, actual with
  | `Assoc expected_fields, `Assoc actual_fields ->
    List.for_all
      (fun (key, expected_value) ->
         match List.assoc_opt key actual_fields with
         | Some actual_value ->
           workflow_json_matches expected_value actual_value
         | None -> false)
      expected_fields
  | `List expected_items, `List actual_items ->
    List.length expected_items = List.length actual_items
    && List.for_all2 workflow_json_matches expected_items actual_items
  | _ -> Yojson.Safe.equal expected actual

let do_workflow_list_instances state_id query_text =
  workflow_api state_id (fun rt ->
    try
      let fields =
        match Yojson.Safe.from_string query_text with
        | `Assoc fields -> fields
        | _ -> []
      in
      let parsed =
        let* business_key = optional_json_string fields "business_key" in
        let* definition_id = optional_json_string fields "definition_id" in
        let* definition_version =
          optional_json_int fields "definition_version"
        in
        let* phase =
          match optional_json_string fields "phase" with
          | Ok None -> Ok None
          | Ok (Some name) ->
            (match workflow_phase_of_string name with
             | Some phase -> Ok (Some phase)
             | None -> Result.Error ("unknown workflow phase: " ^ name))
          | Error message -> Error message
        in
        let* updated_since = optional_json_float fields "updated_since" in
        let* limit = optional_json_int fields "limit" in
        let state_filter = List.assoc_opt "state" fields in
        Ok (business_key, definition_id, definition_version,
            phase, updated_since, limit, state_filter)
      in
      (match parsed with
       | Error message ->
         error_json ("list_workflow_instances: " ^ message)
       | Ok (business_key, definition_id, definition_version,
             phase, updated_since, limit, state_filter) ->
         (match
            Par.Workflow_runtime.query_instances
              (Par.Runtime.workflow_runtime rt)
              ?business_key ?definition_id ?definition_version ?phase
              ?updated_since ?limit
              ?state_predicate:
                (Option.map
                   (fun expected state ->
                      workflow_json_matches expected state)
                   state_filter)
              ()
          with
          | Result.Error error ->
            workflow_error "list_workflow_instances" error
          | Ok stores ->
            workflow_ok [
              ("instances",
               `List
                 (List.map Par.Types.workflow_store_to_yojson stores));
            ]))
    with Yojson.Json_error message ->
      error_json ("list_workflow_instances: invalid JSON: " ^ message))

let parse_command_request json_text =
  match Yojson.Safe.from_string json_text with
  | `Assoc fields ->
    let open Result in
    let* name = json_field fields "name" in
    let payload =
      Option.value (List.assoc_opt "payload" fields) ~default:`Null
    in
    let* idempotency_key =
      optional_json_string fields "idempotency_key"
    in
    let* sequence = optional_json_int fields "sequence" in
    let* source = optional_json_string fields "source" in
    Ok (name, payload, idempotency_key, sequence, source)
  | _ -> Result.Error "expected a JSON object"

let do_workflow_send_command state_id instance_id json_text =
  workflow_api state_id (fun rt ->
    try
      match parse_command_request json_text with
      | Error message ->
        error_json ("send_workflow_command: " ^ message)
      | Ok (name, payload, idempotency_key, sequence, source) ->
        (match
           Par.Workflow_runtime.send_command
             (Par.Runtime.workflow_runtime rt)
             ~instance_id ~name ~payload ?idempotency_key ?sequence ?source ()
         with
         | Ok receipt ->
           workflow_ok [
             ("command", Par.Types.workflow_command_to_yojson receipt.command);
             ("duplicate", `Bool receipt.duplicate);
           ]
         | Error error ->
           workflow_error "send_workflow_command" error)
    with Yojson.Json_error message ->
      error_json ("send_workflow_command: invalid JSON: " ^ message))

let do_workflow_send_event state_id instance_id json_text =
  workflow_api state_id (fun rt ->
    try
      match parse_command_request json_text with
      | Error message ->
        error_json ("send_workflow_event: " ^ message)
      | Ok (name, payload, idempotency_key, sequence, source) ->
        (match
           Par.Workflow_runtime.send_event
             (Par.Runtime.workflow_runtime rt)
             ~instance_id ~name ~payload ?idempotency_key ?sequence ?source ()
         with
         | Ok receipt ->
           workflow_ok [
             ("event", Par.Types.workflow_inbox_event_to_yojson receipt.event);
             ("duplicate", `Bool receipt.duplicate);
           ]
         | Error error ->
           workflow_error "send_workflow_event" error)
    with Yojson.Json_error message ->
      error_json ("send_workflow_event: invalid JSON: " ^ message))

let command_receipt_json (receipt : Par.Workflow_runtime.command_receipt) =
  workflow_ok [
    ("command", Par.Types.workflow_command_to_yojson receipt.command);
    ("duplicate", `Bool receipt.duplicate);
  ]

let do_workflow_control state_id json_text =
  workflow_api state_id (fun rt ->
    try
      match Yojson.Safe.from_string json_text with
      | `Assoc fields ->
        let parsed =
          let* instance_id = json_field fields "instance_id" in
          let* action = json_field fields "action" in
          let* reason = optional_json_string fields "reason" in
          let* approver = optional_json_string fields "approver" in
          let* command_id = optional_json_string fields "command_id" in
          Ok (instance_id, action, reason, approver, command_id)
        in
        (match parsed with
         | Error message ->
           error_json ("control_workflow_instance: " ^ message)
         | Ok (instance_id, action, reason, approver, command_id) ->
           let workflow_runtime = Par.Runtime.workflow_runtime rt in
           let result =
             match action with
             | "cancel" ->
               Par.Workflow_runtime.cancel_instance workflow_runtime
                 ~instance_id
                 ?reason
                 ()
             | "terminate" ->
               Par.Workflow_runtime.terminate_instance workflow_runtime
                 ~instance_id
                 ?reason
                 ()
             | "resume" ->
               Par.Workflow_runtime.resume_instance workflow_runtime
                 ~instance_id
             | "approve" ->
               (match approver with
                | Some approver ->
                  Par.Workflow_runtime.approve_instance workflow_runtime
                    ~instance_id ~approver
                | None ->
                  Error (Par.Types.Invalid_input "approver is required"))
             | "reject" ->
               (match approver with
                | Some approver ->
                  Par.Workflow_runtime.reject_instance_approval workflow_runtime
                    ~instance_id ~approver
                    ~reason:(Option.value reason ~default:"rejected")
                | None ->
                  Error (Par.Types.Invalid_input "approver is required"))
             | "retry_command" ->
               (match command_id with
                | Some command_id ->
                  Par.Workflow_runtime.retry_command workflow_runtime
                    ~instance_id ~command_id
                | None ->
                  Error (Par.Types.Invalid_input "command_id is required"))
             | other ->
               Error
                 (Par.Types.Invalid_input
                    ("unknown workflow control action: " ^ other))
           in
           match result with
           | Ok receipt -> command_receipt_json receipt
           | Error error ->
             workflow_error "control_workflow_instance" error)
      | _ ->
        error_json "control_workflow_instance: expected a JSON object"
    with Yojson.Json_error message ->
      error_json ("control_workflow_instance: invalid JSON: " ^ message))

let do_workflow_run_instance state_id instance_id async_flag =
  workflow_api state_id (fun rt ->
    match
      Par.Workflow_runtime.get_instance
        (Par.Runtime.workflow_runtime rt) instance_id
    with
    | Error error -> workflow_error "run_workflow_instance" error
    | Ok None ->
      error_json ("workflow instance not found: " ^ instance_id)
    | Ok (Some _) ->
      if async_flag <> 0 then begin
        Par.Runtime.run_workflow_instance_async rt ~instance_id;
        workflow_ok [("accepted", `Bool true)]
      end else
        match
          Par.Runtime.run_workflow_instance_once rt ~instance_id
            ~owner:(Par.Runtime.runtime_id rt)
        with
        | Ok (store, progressed) ->
          workflow_ok [
            ("store", Par.Types.workflow_store_to_yojson store);
            ("progressed", `Bool progressed);
          ]
        | Error error -> workflow_error "run_workflow_instance" error)

let do_workflow_migrate_instance state_id json_text =
  workflow_api state_id (fun rt ->
    try
      match Yojson.Safe.from_string json_text with
      | `Assoc fields ->
        let parsed =
          let* instance_id = json_field fields "instance_id" in
          let* to_definition_version =
            match optional_json_int fields "to_definition_version" with
            | Ok (Some version) -> Ok version
            | Ok None -> Result.Error "to_definition_version is required"
            | Error message -> Result.Error message
          in
          Ok (instance_id, to_definition_version)
        in
        (match parsed with
         | Error message ->
           error_json ("migrate_workflow_instance: " ^ message)
         | Ok (instance_id, to_definition_version) ->
           let supplied_state = List.assoc_opt "state" fields in
           (match
              Par.Workflow_runtime.migrate_instance
                (Par.Runtime.workflow_runtime rt)
                ~instance_id ~to_definition_version
                ~migrate_state:(fun ~state_schema_version:_ current_state ->
                  Ok (Option.value supplied_state ~default:current_state))
            with
            | Ok store ->
              workflow_ok
                [("store", Par.Types.workflow_store_to_yojson store)]
            | Error error ->
              workflow_error "migrate_workflow_instance" error))
      | _ ->
        error_json "migrate_workflow_instance: expected a JSON object"
    with Yojson.Json_error message ->
      error_json
        ("migrate_workflow_instance: invalid JSON: " ^ message))

let do_mcp_server (state_id : int) (sid : string) : string option =
  match get_state state_id with
  | None -> Some (error_json "Invalid runtime handle")
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      (try
         match Par.Mcp_types.server_id_of_string sid with
         | Error e -> Obj.repr (Some (error_json (Yojson.Safe.to_string (Par.Types.error_category_to_yojson e))))
         | Ok server_id ->
           (match Par.Runtime.mcp_server rt server_id with
            | Error e -> Obj.repr (Some (error_json (Yojson.Safe.to_string (Par.Types.error_category_to_yojson e))))
            | Ok _server ->
              Obj.repr (Some "{\"status\": \"ok\", \"note\": \"mcp_server connected\"}"))
       with e ->
         Obj.repr (Some (error_json (Printexc.to_string e))))) in
    (Obj.obj result : string option)

let do_mcp_list_tools (state_id : int) (sid : string) : string option =
  match get_state state_id with
  | None -> Some (error_json "Invalid runtime handle")
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      (try
         match Par.Mcp_types.server_id_of_string sid with
         | Error e -> Obj.repr (Some (error_json (Yojson.Safe.to_string (Par.Types.error_category_to_yojson e))))
         | Ok server_id ->
           (match Par.Runtime.mcp_server rt server_id with
            | Error e -> Obj.repr (Some (error_json (Yojson.Safe.to_string (Par.Types.error_category_to_yojson e))))
            | Ok server ->
              let tools = Par.Mcp_client.list_tools (Par.Mcp_client.of_server server) in
              (match tools with
               | Error e -> Obj.repr (Some (error_json (Yojson.Safe.to_string (Par.Types.error_category_to_yojson e))))
               | Ok tl ->
                 let arr = List.map (fun (t : Par.Mcp_types.mcp_tool) ->
                   Printf.sprintf "{\"name\":\"%s\"}" (json_escape t.Par.Mcp_types.name)
                 ) tl in
                 Obj.repr (Some (Printf.sprintf "{\"tools\":[%s]}" (String.concat "," arr)))))
       with e ->
         Obj.repr (Some (error_json (Printexc.to_string e))))) in
    (Obj.obj result : string option)

(* The tool descriptor shape [parse_tool_descriptor] reads back, so the
   descriptors a caller gets here can be passed straight into register_agent.
   [on_update] is a callback and is deliberately absent; MCP tools never set
   it. *)
let mcp_descriptor_json (td : Par.Types.tool_descriptor) : Yojson.Safe.t =
  `Assoc ([
    ("name", `String td.Par.Types.name);
    ("description", `String td.Par.Types.description);
    ("input_schema", td.Par.Types.input_schema);
  ]
  @ (match td.Par.Types.timeout with
     | Some t -> [ ("timeout", `Float t) ]
     | None -> [])
  @ (match td.Par.Types.concurrency_limit with
     | Some n -> [ ("concurrency_limit", `Int n) ]
     | None -> []))

let do_mcp_tool_descriptors (state_id : int) : string option =
  match get_state state_id with
  | None -> Some (error_json "Invalid runtime handle")
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      (try
         let descriptors = Par.Runtime.mcp_tool_descriptors rt in
         let json =
           `Assoc [ ("tools", `List (List.map mcp_descriptor_json descriptors)) ]
         in
         Obj.repr (Some (Yojson.Safe.to_string json))
       with e ->
         Obj.repr (Some (error_json (Printexc.to_string e))))) in
    (Obj.obj result : string option)

let do_reload_mcp_servers (state_id : int) (configs_json : string) : string option =
  match get_state state_id with
  | None -> Some (error_json "Invalid runtime handle")
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      (try
         let servers =
           server_configs_of_list (Yojson.Safe.from_string configs_json)
         in
         match Par.Runtime.reload_mcp_servers rt ~servers with
         | Ok descriptors ->
           let json =
             `Assoc
               [ ("tools", `List (List.map mcp_descriptor_json descriptors)) ]
           in
           Obj.repr (Some (Yojson.Safe.to_string json))
         | Error e ->
           Obj.repr (Some (error_json
             ("reload_mcp_servers: " ^
              Par.Types.string_of_error_category e)))
       with e ->
         Obj.repr (Some (error_json (Printexc.to_string e))))) in
    (Obj.obj result : string option)

let do_workflow_status (state_id : int) (run_id : string) : string option =
  match get_state state_id with
  | None -> Some (error_json "Invalid runtime handle")
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      let wf_id = Par.Types.Workflow_run_id.of_string run_id in
      let status, detail =
        match Par.Runtime.get_workflow_status rt wf_id with
        | Error _ -> "not_found", `Null
        | Ok status ->
          let label =
            match status with
            | Par.Types.Wf_pending -> "pending"
            | Par.Types.Wf_running -> "running"
            | Par.Types.Wf_suspended _ -> "suspended"
            | Par.Types.Wf_completed _ -> "completed"
            | Par.Types.Wf_failed _ -> "failed"
          in
          label, Par.Types.workflow_status_to_yojson status
      in
      let definition_fields =
        match Par.Runtime.get_workflow_definition_ref rt wf_id with
        | None -> []
        | Some (workflow_id, version) ->
          [
            ("workflow_id", `String workflow_id);
            ("workflow_version", `Int version);
          ]
      in
      let json =
        `Assoc
          ([
             ("run_id", `String run_id);
             ("status", `String status);
             ("state", detail);
           ] @ definition_fields)
      in
      Obj.repr (Yojson.Safe.to_string json)) in
    Some (Obj.obj result)

let do_workflow_cancel (state_id : int) (run_id : string) : int =
  match get_state state_id with
  | None -> -1
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      let wf_id = Par.Types.Workflow_run_id.of_string run_id in
      match Par.Runtime.cancel_workflow rt wf_id with
      | Ok () -> Obj.repr 0
      | Error _ -> Obj.repr (-1)) in
    (Obj.obj result : int)

let do_delete_session (state_id : int) (session_id : string) : string =
  match get_state state_id with
  | None -> error_json "Invalid runtime handle"
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      match Par.Runtime.delete_session rt session_id with
      | Ok deleted ->
        Obj.repr
          (Yojson.Safe.to_string
             (Par.Types.session_delete_result_to_yojson deleted))
      | Error e ->
        Obj.repr
          (error_json (Par.Types.string_of_error_category e)))
    in
    Obj.obj result

let do_event_subscribe (_state_id : int) (_cb : int) : int =
  incr state_counter;
  !state_counter

let do_version () : string = Par.Version.version

let do_health (state_id : int) : string =
  match get_state state_id with
  | None -> error_json "Invalid runtime handle"
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      let h = Par.Runtime.health rt in
      let json = Printf.sprintf
        "{\"status\": \"ok\", \"runtime_alive\": %s, \"persistence_ok\": %s, \
         \"last_llm_call_at\": %s, \"last_llm_call_status\": \"%s\"}"
        (if h.runtime_alive then "true" else "false")
        (if h.persistence_ok then "true" else "false")
        (match h.last_llm_call_at with Some f -> Printf.sprintf "%f" f | None -> "null")
        (match h.last_llm_call_status with
         | `Success -> "Success" | `Never_called -> "Never_called"
         | `Error (Types.Internal _) -> "Error.Internal"
         | `Error (Types.Timeout) -> "Error.Timeout"
         | `Error (Types.Invalid_input _) -> "Error.Invalid_input"
         | `Error (Types.External_failure _) -> "Error.External_failure"
         | `Error (Types.Rate_limited) -> "Error.Rate_limited"
         | `Error (Types.Quota_exceeded _) -> "Error.Quota_exceeded"
         | `Error (Types.Permission_denied _) -> "Error.Permission_denied"
         | `Error (Types.Embedding_unsupported) -> "Error.Embedding_unsupported"
         | `Error (Types.Cancelled _) -> "Error.Cancelled")
      in
      Obj.repr json) in
    (Obj.obj result : string)

let do_metrics (state_id : int) : string =
  match get_state state_id with
  | None -> error_json "Invalid runtime handle"
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      let snap = Par.Runtime.metrics_snapshot rt in
      let pairs = List.map (fun (k, v) ->
        Printf.sprintf "\"%s\": %d" k v
      ) snap in
      let json = Printf.sprintf "{\"status\": \"ok\", \"metrics\": {%s}}"
        (String.concat ", " pairs) in
      Obj.repr json) in
    (Obj.obj result : string)

let do_quota_state (state_id : int) (agent_id : string) : string =
  match get_state state_id with
  | None -> error_json "Invalid runtime handle"
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      let agent_id = if agent_id = "" then None else Some agent_id in
      let state = Par.Runtime.quota_state rt ?agent_id () in
      Obj.repr
        (Yojson.Safe.to_string
           (Par.Types.quota_state_to_yojson state)))
    in
    (Obj.obj result : string)

let do_steer (state_id : int) (message : string) : int =
  match get_state state_id with
  | None -> -1
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      Par.Runtime.steer rt message;
      Obj.repr 0) in
    (Obj.obj result : int)

let do_follow_up (state_id : int) (message : string) : int =
  match get_state state_id with
  | None -> -1
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      Par.Runtime.follow_up rt message;
      Obj.repr 0) in
    (Obj.obj result : int)

(* -------------------------------------------------------------------------- *)
(* HITL approval + invoke_parallel (v0.8.0)                                   *)
(* -------------------------------------------------------------------------- *)

(* Per-runtime global approval handler. When set, agents that were registered
   without an approval_handler get this one injected at invoke time.
   Keyed by state_id. *)
let global_approval_handlers :
  (int, Par.Types.approval_context Par.Approval.approval_handler) Hashtbl.t =
  Hashtbl.create 8

let do_register_approval_handler (state_id : int) (config_json : string) =
  match get_state state_id with
  | None -> Obj.repr (-1)
  | Some _ ->
    dispatch state_id (fun rt _env ->
      (try
         let json = Yojson.Safe.from_string config_json in
         let open Yojson.Safe.Util in
         let mode = json |> member "mode" |> to_string in
         let handler : Par.Types.approval_context Par.Approval.approval_handler =
           match mode with
           | "sync_callback" ->
             let handler_id = json |> member "handler_id" |> to_int in
             Par.Approval.Sync_local (fun (ctx : Par.Types.approval_context) ->
               (* Serialize approval_context to JSON for the Python callback.
                  We skip conversation (too large) — the callback receives
                  the actionable fields only. *)
               let ctx_json = `Assoc [
                 ("agent_id", `String ctx.Par.Types.agent_id);
                 ("tool_name", `String ctx.Par.Types.tool_name);
                 ("tool_input", ctx.Par.Types.tool_input);
                 ("pending_action", ctx.Par.Types.pending_action);
                 ("metadata", `Assoc ctx.Par.Types.metadata);
               ] in
               let ctx_str = Yojson.Safe.to_string ctx_json in
               let result_str = c_invoke_python_handler handler_id ctx_str in
               if String.length result_str = 0 then
                 Par.Approval.Timeout
               else
                 (match Par.Approval.outcome_of_json
                         (Yojson.Safe.from_string result_str) with
                  | Ok outcome -> outcome
                  | Error _ -> Par.Approval.Timeout))
           | "webhook" ->
             let url = json |> member "url" |> to_string in
             let secret = json |> member "secret" |> to_string_option
                           |> Option.value ~default:"" in
             let timeout_sec = json |> member "timeout_sec" |> float_option_of_json
                               |> Option.value ~default:300.0 in
             Par.Approval.Webhook { url; secret; timeout_sec }
           | other ->
             failwith (Printf.sprintf
               "Unknown approval handler mode: %s (expected sync_callback|webhook)" other)
         in
         Hashtbl.replace global_approval_handlers state_id handler;
         (* Patch existing agents that have no approval_handler *)
         let agents = Par.Runtime.list_agents rt in
         List.iter (fun (agent : Par.Types.agent_config) ->
           if agent.Par.Types.approval_handler = None then begin
             let updated = { agent with Par.Types.approval_handler = Some handler } in
             ignore (Par.Runtime.register_agent rt updated)
           end
         ) agents;
         Obj.repr 0
       with exc ->
         fd_log ("[do_register_approval_handler] EXCEPTION: " ^
                 Printexc.to_string exc);
         Obj.repr (-1)))

let do_resume_approval (state_id : int) (run_id : string)
    (outcome_json : string) =
  match get_state state_id with
  | None -> Obj.repr (-1)
  | Some _ ->
    dispatch state_id (fun rt _env ->
      (try
         let outcome_yojson = Yojson.Safe.from_string outcome_json in
         match Par.Approval.outcome_of_json outcome_yojson with
         | Ok outcome ->
           (match Par.Runtime.resume_approval
                    ~rt ~run_id ~outcome ~approver:"python" with
            | Ok () -> Obj.repr 0
            | Error err ->
              fd_log ("[do_resume_approval] resume_approval error: " ^
                      Yojson.Safe.to_string
                        (Par.Types.error_category_to_yojson err));
              Obj.repr (-1))
         | Error msg ->
           fd_log ("[do_resume_approval] outcome parse error: " ^ msg);
           Obj.repr (-2)
       with exc ->
         fd_log ("[do_resume_approval] EXCEPTION: " ^
                 Printexc.to_string exc);
         Obj.repr (-1)))

let do_invoke_parallel (state_id : int) (specs_json : string) =
  match get_state state_id with
  | None -> None
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      (try
         let json = Yojson.Safe.from_string specs_json in
         let open Yojson.Safe.Util in
         let specs_list = json |> member "specs" |> to_list in
         let parallel_limit = json |> member "parallel_limit" |> to_int_option
                              |> Option.value ~default:4 in
         let failure_policy_str = json |> member "failure_policy"
                                  |> to_string_option in
         let failure_policy = match failure_policy_str with
           | Some "Fail_fast" -> Par.Types.Fail_fast
           | Some "Continue_on_failure" -> Par.Types.Continue_on_failure
           | _ -> Par.Types.Fail_fast
         in
         let specs = List.map (fun item ->
           let agent_id = item |> member "agent_id" |> to_string in
           let input = item |> member "input" |> to_string_option in
           let blocking_approval =
             item |> member "blocking_approval" |> to_bool_option
             |> Option.value ~default:false in
           let conversation =
             match item |> member "conversation" with
             | `Null -> None
             | j ->
               (match Par.Types.conversation_of_yojson j with
                | Ok c -> Some c
                | Error msg -> failwith ("invalid conversation: " ^ msg))
           in
           { Par.Runtime.agent_id; input; workspace = None;
             approval_handler = None; blocking_approval; conversation }
         ) specs_list in
         match Par.Runtime.invoke_parallel
                 ~rt ~specs ~parallel_limit ~failure_policy () with
         | Ok par_result ->
           let successes_json = List.map
             (fun (s : Par.Runtime.parallel_success) ->
                let spec = s.Par.Runtime.spec in
                `Assoc [
                  ("agent_id", `String spec.Par.Runtime.agent_id);
                  ("result", s.Par.Runtime.result);
                  ("conversation",
                   Par.Types.conversation_to_yojson s.Par.Runtime.conversation);
                ])
             par_result.Par.Runtime.successes in
           let failures_json = List.map
             (fun (spec, err) ->
                `Assoc [
                  ("agent_id", `String spec.Par.Runtime.agent_id);
                  ("error", Par.Types.error_category_to_yojson err);
                ])
             par_result.Par.Runtime.failures in
           let merged_json =
             Option.value ~default:`Null par_result.Par.Runtime.merged in
           let response = `Assoc [
             ("status", `String "ok");
             ("successes", `List successes_json);
             ("failures", `List failures_json);
             ("merged", merged_json);
           ] in
           Obj.repr (Some (Yojson.Safe.to_string response))
         | Error err ->
           Obj.repr (Some (error_json
             (Yojson.Safe.to_string (Par.Types.error_category_to_yojson err))))
       with exc ->
         Obj.repr (Some (error_json (Printexc.to_string exc))))) in
    (Obj.obj result : string option)

(* -------------------------------------------------------------------------- *)
(* Vector store lifecycle (lazy per-runtime)                                  *)
(* -------------------------------------------------------------------------- *)

(* sqlite-vec extension path resolution.
   Must work in three contexts:
   1. Source build: binary at _build/default/lib/ffi/par_capi.so,
      vec0.so copied next to it by the dune rule below.
   2. pip install par-runtime: par_capi.so + vec0.{so,dylib} both
      bundled in bindings/python/par_runtime/lib/. The Python binding
      calls par_set_vec_extension_path() to set the absolute path
      before par_init() (because Sys.executable_name in OCaml points
      at python3, not at par_capi.so).
   3. `par` CLI: binary at /usr/local/bin/par, vec0.{so,dylib} at
      /usr/local/lib/par/vec0.{so,dylib} (Makefile install-dev target).
   Resolution order: explicit override (set by par_set_vec_extension_path)
   -> /usr/local/lib/par/ (CLI) -> vendor/ relative (legacy dev). *)
let vec_extension_override : string option ref = ref None

let set_vec_extension_path_override (path : string) : int =
  if Sys.file_exists path then begin
    vec_extension_override := Some path;
    0
  end else -1

let vec_extension_path () : string =
  match !vec_extension_override with
  | Some p -> p
  | None ->
    (match Sys.getenv_opt "PAR_VEC_EXTENSION_PATH" with
     | Some p when Sys.file_exists p -> p
     | _ ->
       let so_name =
         if Sys.os_type = "Unix"
         then (match Sys.getenv_opt "PAR_OS" with
               | Some "macos" | Some "darwin" -> "vec0.dylib"
               | _ -> "vec0.so")
         else if Sys.os_type = "Win32"
         then "vec0.dll"
         else failwith "vec_extension_path: unsupported Sys.os_type"
       in
       let exe_dir = Filename.dirname Sys.executable_name in
       let cwd = Sys.getcwd () in
       let candidates = [
         Filename.concat exe_dir so_name;
         Filename.concat exe_dir "vec0.so";
         Filename.concat exe_dir "vec0.dylib";
         Filename.concat exe_dir "vec0.dll";
         Filename.concat "/usr/local/lib/par" so_name;
         Filename.concat "/usr/local/share/par" so_name;
         Filename.concat cwd ("vendor/sqlite-vec/linux-x86_64/" ^ so_name);
         Filename.concat cwd ("vendor/sqlite-vec/macos-aarch64/" ^ so_name);
         Filename.concat cwd ("vendor/sqlite-vec/windows-x86_64/" ^ so_name);
         Filename.concat cwd ("../vendor/sqlite-vec/linux-x86_64/" ^ so_name);
         Filename.concat cwd ("../vendor/sqlite-vec/windows-x86_64/" ^ so_name);
         Filename.concat cwd ("../../vendor/sqlite-vec/linux-x86_64/" ^ so_name);
         Filename.concat cwd ("../../vendor/sqlite-vec/windows-x86_64/" ^ so_name);
       ] in
       (match List.find_opt Sys.file_exists candidates with
        | Some p -> p
        | None ->
          failwith ("vec_extension_path: cannot find " ^ so_name ^ " in any known location. \
                    Tried: par_capi's directory, /usr/local/lib/par/, /usr/local/share/par/, \
                    and ./vendor/sqlite-vec/<platform>/. \
                    Call par_set_vec_extension_path() to set an absolute path.")))

let runtime_vector_stores : (int, Par.Vector_store.t) Hashtbl.t = Hashtbl.create 8

let ensure_vector_store rt state_id dim =
  match Hashtbl.find_opt runtime_vector_stores state_id with
  | Some vs -> vs
  | None ->
    (match Par.Runtime.vector_store rt with
     | Some vs ->
       Hashtbl.replace runtime_vector_stores state_id vs;
       vs
     | None ->
       (match Par.Vector_store.create
          ~db_path:":memory:"
          ~vec_extension_path:(vec_extension_path ())
          ~dimension:dim () with
        | Ok vs -> Hashtbl.add runtime_vector_stores state_id vs; vs
        | Error e -> failwith (Types.error_category_to_yojson e |> Yojson.Safe.to_string)))

(* -------------------------------------------------------------------------- *)
(* RAG operations: dispatch through work loop                                  *)
(* -------------------------------------------------------------------------- *)

let do_embed (state_id : int) (messages_json : string) : string =
  match get_state state_id with
  | None -> "{\"error\":\"runtime handle not found\"}"
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      (try
         let messages =
           match Yojson.Safe.from_string messages_json with
           | `List xs -> List.map (function `String s -> s | _ -> "") xs
           | `String s -> [s]
           | _ -> []
         in
         (match Runtime.embed rt messages with
          | Ok vecs ->
            let vec_to_json vec =
              `List (Array.to_list (Array.map (fun f -> `Float f) vec))
            in
            Obj.repr (Yojson.Safe.to_string (`List (List.map vec_to_json vecs)))
          | Error err ->
            let err_str = match err with
              | Par.Types.Timeout -> "Timeout"
              | Par.Types.Invalid_input m -> "Invalid_input: " ^ m
              | Par.Types.External_failure m -> "External_failure: " ^ m
              | Par.Types.Rate_limited -> "Rate_limited"
              | Par.Types.Quota_exceeded _ -> "Quota_exceeded"
              | Par.Types.Permission_denied m -> "Permission_denied: " ^ m
              | Par.Types.Internal m -> "Internal: " ^ json_escape m
              | Par.Types.Embedding_unsupported -> "Embedding_unsupported"
              | Par.Types.Cancelled _ -> "Cancelled"
            in
            Obj.repr (Printf.sprintf "{\"error\":\"embed failed: %s\"}" err_str))
       with exc ->
         Obj.repr (Printf.sprintf "{\"error\":\"exception: %s\"}" (Printexc.to_string exc)))) in
    (Obj.obj result : string)

let do_add_documents (state_id : int) (docs_json : string) : int =
  match get_state state_id with
  | None -> -1
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      (try
         let docs =
           match Yojson.Safe.from_string docs_json with
           | `List xs ->
             List.map (fun item ->
               match item with
               | `Assoc fields ->
                 let id = match List.assoc_opt "id" fields with Some (`String s) -> s | _ -> Printf.sprintf "doc_%d" (Random.int 1000000) in
                 let content = match List.assoc_opt "content" fields with Some (`String s) -> s | _ -> "" in
                 let metadata = List.assoc_opt "metadata" fields in
                 { Par.Vector_store.id; content; metadata }
               | `String s -> { Par.Vector_store.id = Printf.sprintf "doc_%d" (Random.int 1000000); content = s; metadata = None }
               | _ -> { Par.Vector_store.id = Printf.sprintf "doc_%d" (Random.int 1000000); content = Yojson.Safe.to_string item; metadata = None }
             ) xs
           | _ -> []
         in
         if docs = [] then Obj.repr 0
         else
           (match Runtime.embed rt (List.map (fun d -> d.Vector_store.content) docs) with
            | Error _ -> Obj.repr (-2)
            | Ok [] -> Obj.repr (-3)
            | Ok (first_vec :: _ as vecs) ->
              let dim = Array.length first_vec in
              let vs = ensure_vector_store rt state_id dim in
              let doc_vecs = List.mapi (fun i vec ->
                (List.nth docs i, vec)) vecs in
              (match Par.Vector_store.add vs doc_vecs with
               | Ok () -> Obj.repr 0
               | Error _ -> Obj.repr (-4)))
       with exn ->
         fd_log
           ("[add_documents] vector store failure: "
            ^ Printexc.to_string exn);
         Obj.repr (-5))) in
    (Obj.obj result : int)

(* -------------------------------------------------------------------------- *)
(* Document loaders — FFI entry points                                        *)
(* -------------------------------------------------------------------------- *)

(* Map a file extension to its loader function. Mirrors Directory_loader.default_map
   but accessed via the Par facade modules. *)
let loader_for_extension (ext : string)
    : (Par.Workspace.workspace -> string -> (unit -> Par.Document.t list, Par.Document.load_error) result) option =
  match ext with
  | ".txt" -> Some Par.Text_loader.make
  | ".md"  -> Some Par.Markdown_loader.make
  | ".html" | ".htm" -> Some Par.Html_loader.make
  | ".csv" -> Some Par.Csv_loader.make
  | ".pdf" -> Some Par.Pdf_loader.make
  | ".docx" -> Some Par.Docx_loader.make
  | _ -> None

(* Convert a Document.t to a Yojson.Safe.t *)
let document_to_json (doc : Par.Document.t) : Yojson.Safe.t =
  `Assoc [
    ("content", `String doc.Par.Document.content);
    ("metadata", Par.Document.Meta.to_yojson doc.Par.Document.metadata);
    ("source", `String doc.Par.Document.source);
  ]

let do_load_document (state_id : int) (path : string) : string =
  match get_state state_id with
  | None -> error_json "Invalid runtime handle"
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      (try
         let ws = Par.Runtime.workspace rt in
         let ext = String.lowercase_ascii (Filename.extension path) in
         match loader_for_extension ext with
         | None ->
           Obj.repr (error_json (Printf.sprintf "Unsupported file extension: %s" ext))
         | Some make_fn ->
           (match make_fn ws path with
            | Error e ->
              Obj.repr (error_json (Par.Document.load_error_to_string e))
            | Ok thunk ->
              let docs = thunk () in
              let json_docs = `List (List.map document_to_json docs) in
              Obj.repr (Yojson.Safe.to_string json_docs))
       with exc ->
         Obj.repr (error_json (Printexc.to_string exc)))) in
    (Obj.obj result : string)

let parse_loaders_json (json_str : string)
    : (string * (Par.Workspace.workspace -> string -> (unit -> Par.Document.t list, Par.Document.load_error) result)) list =
  match Yojson.Safe.from_string json_str with
  | `Assoc pairs ->
    List.filter_map (fun (ext, v) ->
      match v with
      | `String loader_name ->
        let fn = match String.lowercase_ascii loader_name with
          | "text" | "txt" -> Some Par.Text_loader.make
          | "markdown" | "md" -> Some Par.Markdown_loader.make
          | "html" -> Some Par.Html_loader.make
          | "csv" -> Some Par.Csv_loader.make
          | "pdf" -> Some Par.Pdf_loader.make
          | "docx" -> Some Par.Docx_loader.make
          | _ -> None
        in
        (match fn with
         | Some f -> Some ((if ext.[0] = '.' then ext else "." ^ ext), f)
         | None -> None)
      | _ -> None
    ) pairs
  | _ -> []

let do_load_directory (state_id : int) (dir_path : string) (loaders_json_opt : string option) : string =
  match get_state state_id with
  | None -> error_json "Invalid runtime handle"
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      (try
         let ws = Par.Runtime.workspace rt in
         let map = match loaders_json_opt with
           | None -> Par.Directory_loader.default_map
           | Some json_str -> parse_loaders_json json_str
         in
         (match Par.Directory_loader.load ws ~map dir_path with
          | Error e ->
            Obj.repr (error_json (Par.Document.load_error_to_string e))
          | Ok docs ->
            let json_docs = `List (List.map document_to_json docs) in
            Obj.repr (Yojson.Safe.to_string json_docs))
       with exc ->
         Obj.repr (error_json (Printexc.to_string exc)))) in
    (Obj.obj result : string)

let do_invoke_with_rag (state_id : int) (agent_id : string) (message : string) (k_str : string) : string =
  match get_state state_id with
  | None -> "{\"error\":\"runtime handle not found\"}"
  | Some _ ->
    let k = try int_of_string k_str with _ -> 4 in
    let vs = Hashtbl.find_opt runtime_vector_stores state_id in
    let result = dispatch state_id (fun rt _env ->
      (try
         (match Runtime.invoke_with_rag rt
            ~agent_id ~message ~k ?vector_store:vs () with
          | Ok (result, _docs) ->
            Obj.repr (Types.llm_response_to_yojson result.Types.response |> Yojson.Safe.to_string)
          | Error e ->
            Obj.repr (Printf.sprintf "{\"error\":\"%s\"}" (Types.error_category_to_yojson e |> Yojson.Safe.to_string)))
       with exc ->
         Obj.repr (Printf.sprintf "{\"error\":\"exception: %s\"}" (Printexc.to_string exc)))) in
    (Obj.obj result : string)

(* -------------------------------------------------------------------------- *)
(* Callback registrations                                                     *)
(* -------------------------------------------------------------------------- *)

let unwrap : string option -> Obj.t = function
  | Some v -> Obj.repr v
  | None -> Obj.repr "{\"error\": \"internal: no response from worker\"}"

let () =
  Callback.register "par_init" (fun (config_json : string) ->
    do_init config_json)

let () =
  Callback.register "par_shutdown" (fun (state_id_obj : Obj.t) ->
    let state_id : int = Obj.magic state_id_obj in
    do_shutdown state_id)

let () =
  Callback.register "par_register_tool"
    (fun (state_id_obj : Obj.t) (name : string) (desc : string) (schema : string) ->
      let state_id : int = Obj.magic state_id_obj in
      do_register_tool state_id name desc schema)

let () =
  Callback.register "par_register_tool_with_handler"
    (fun (state_id_obj : Obj.t) (name : string) (desc : string) (schema : string) (handler_id : int) ->
      let state_id : int = Obj.magic state_id_obj in
      do_register_tool_with_handler state_id name desc schema handler_id)

let () =
  Callback.register "par_set_tool_layer"
    (fun (state_id_obj : Obj.t) (name : string) (layer : string) ->
      let state_id : int = Obj.magic state_id_obj in
      do_set_tool_layer state_id name layer)

let () =
  Callback.register "par_register_agent"
    (fun (state_id_obj : Obj.t) (config_json : string) ->
      let state_id : int = Obj.magic state_id_obj in
      do_register_agent state_id config_json)

let () =
  Callback.register "par_register_agent_as_tool"
    (fun (state_id_obj : Obj.t) (config_json : string) ->
      let state_id : int = Obj.magic state_id_obj in
      do_register_agent_as_tool state_id config_json)

let () =
  Callback.register "par_register_skill"
    (fun (state_id_obj : Obj.t) (json : string) ->
      let state_id : int = Obj.magic state_id_obj in
      do_register_skill state_id json)

let () =
  Callback.register "par_replace_skill"
    (fun (state_id_obj : Obj.t) (json : string) ->
      let state_id : int = Obj.magic state_id_obj in
      do_replace_skill state_id json)

let () =
  Callback.register "par_unregister_skill"
    (fun (state_id_obj : Obj.t) (skill_id : string) ->
      let state_id : int = Obj.magic state_id_obj in
      do_unregister_skill state_id skill_id)

let () =
  Callback.register "par_list_skills"
    (fun (state_id_obj : Obj.t) ->
       let state_id : int = Obj.magic state_id_obj in
      do_list_skills state_id)

let () =
  Callback.register "par_set_user_activated_skills"
    (fun (state_id_obj : Obj.t) (skills_json_obj : Obj.t) ->
      let state_id : int = Obj.magic state_id_obj in
      let skills_json : string = Obj.magic skills_json_obj in
      do_set_user_activated_skills state_id skills_json)

let () =
  Callback.register "par_get_user_activated_skills"
    (fun (state_id_obj : Obj.t) ->
      let state_id : int = Obj.magic state_id_obj in
      do_get_user_activated_skills state_id)

let do_set_session_id (state_id : int) (sid : string) : unit =
  match get_state state_id with
  | None -> ()
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      Runtime.set_session_id rt sid;
      Obj.repr 0) in
    ignore result

let do_get_session_id (state_id : int) : string =
  match get_state state_id with
  | None -> ""
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      Obj.repr (Runtime.get_session_id rt)) in
    Obj.obj result

let do_save_conversation (state_id : int) ?(scope : string option) () : int =
  match get_state state_id with
  | None -> -1
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      match Runtime.save_conversation rt ?scope () with
      | Ok () -> Obj.repr 0
      | Error _ -> Obj.repr (-1)) in
    match Obj.obj result with
    | rc when Obj.magic rc = 0 -> 0
    | _ -> -1

let do_load_conversation (state_id : int) (sid : string) : int =
  match get_state state_id with
  | None -> -1
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      match Runtime.load_conversation rt sid with
      | Ok (Some _) -> Obj.repr 0
      | Ok None -> Obj.repr 1
      | Error _ -> Obj.repr (-1)) in
    match Obj.obj result with
    | rc when Obj.magic rc = 0 -> 0
    | rc when Obj.magic rc = 1 -> 1
    | _ -> -1

let do_load_conversations (state_id : int) (scope : string) (limit : int) : string =
  match get_state state_id with
  | None -> error_json "Invalid runtime handle"
  | Some _ ->
    let scope_opt = if scope = "" then None else Some scope in
    let result = dispatch state_id (fun rt _env ->
      match Runtime.list_conversations rt ?scope:scope_opt ~limit () with
      | Ok summaries ->
        Obj.repr (Yojson.Safe.to_string (`Assoc [
          ("status", `String "ok");
          ("conversations",
           `List (List.map Par.Types.conversation_summary_to_yojson summaries));
        ]))
      | Error e ->
        Obj.repr (error_json (Par.Types.string_of_error_category e))) in
    Obj.obj result

let do_search_conversation_history (state_id : int) (query : string)
    (scope : string) (session_id : string) (limit : int) : string =
  match get_state state_id with
  | None -> error_json "Invalid runtime handle"
  | Some _ ->
    let scope_opt = if scope = "" then None else Some scope in
    let session_opt = if session_id = "" then None else Some session_id in
    let result = dispatch state_id (fun rt _env ->
      match
        Runtime.search_conversation_history rt ?scope:scope_opt
          ?session_id:session_opt ~limit query
      with
      | Ok hits ->
        let role_string (r : Par.Types.message_role) = match r with
          | Par.Types.System -> "system"
          | Par.Types.User -> "user"
          | Par.Types.Assistant -> "assistant"
          | Par.Types.Tool -> "tool"
        in
        let hit_json (h : Par.Types.conversation_search_hit) =
          `Assoc [
            ("session_id", `String h.session_id);
            ("seq", `Int h.seq);
            ("role", `String (role_string h.message_role));
            ("snippet", `String h.snippet);
          ]
        in
        Obj.repr (Yojson.Safe.to_string (`Assoc [
          ("status", `String "ok");
          ("results", `List (List.map hit_json hits));
        ]))
      | Error e ->
        Obj.repr (error_json (Par.Types.string_of_error_category e))) in
    Obj.obj result

let do_reindex_conversation_search (state_id : int) (scope : string) : string =
  match get_state state_id with
  | None -> error_json "Invalid runtime handle"
  | Some _ ->
    let scope_opt = if scope = "" then None else Some scope in
    let result = dispatch state_id (fun rt _env ->
      match Runtime.reindex_conversation_search rt ?scope:scope_opt () with
      | Ok reindexed ->
        Obj.repr (Yojson.Safe.to_string (`Assoc [
          ("status", `String "ok");
          ("reindexed", `Int reindexed);
        ]))
      | Error e ->
        Obj.repr (error_json (Par.Types.string_of_error_category e))) in
    Obj.obj result

let do_load_tool_result (state_id : int) (session_id : string)
    (tool_call_id : string) : string =
  match get_state state_id with
  | None -> error_json "Invalid runtime handle"
  | Some _ ->
    let session_opt = if session_id = "" then None else Some session_id in
    let result = dispatch state_id (fun rt _env ->
      match
        Runtime.load_tool_result rt ?session_id:session_opt ~tool_call_id ()
      with
      | Ok (Some text) ->
        Obj.repr (Yojson.Safe.to_string (`Assoc [
          ("status", `String "ok");
          ("result", `String text);
        ]))
      | Ok None ->
        Obj.repr (Yojson.Safe.to_string (`Assoc [
          ("status", `String "ok");
          ("result", `Null);
        ]))
      | Error e ->
        Obj.repr (error_json (Par.Types.string_of_error_category e))) in
    Obj.obj result

let do_list_llm_providers (state_id : int) : string =
  match get_state state_id with
  | None -> "[]"
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      let ids = Runtime.list_llm_providers rt in
      Obj.repr (Yojson.Safe.to_string (`List (List.map (fun id -> `String id) ids)))
    ) in
    Obj.obj result

let do_load_most_recent_conversation (state_id : int) (scope : string) : string =
  match get_state state_id with
  | None -> error_json "Invalid runtime handle"
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      try
        let scope = if scope = "" then None else Some scope in
        match Par.Runtime.load_most_recent_conversation rt ?scope () with
        | Ok None -> Obj.repr "null"
        | Ok (Some (session_id, conversation)) ->
          Obj.repr (Yojson.Safe.to_string (`Assoc [
            "session_id", `String session_id;
            "conversation", Par.Types.conversation_to_yojson conversation;
          ]))
        | Error e ->
          Obj.repr (error_json (Par.Types.string_of_error_category e))
      with exn -> Obj.repr (error_json (Printexc.to_string exn)))
    in
    Obj.obj result

let do_list_models (state_id : int) (provider_id : string) : string =
  match get_state state_id with
  | None -> error_json "Invalid runtime handle"
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      try
        let id = if provider_id = "" then None else Some provider_id in
        match Par.Runtime.list_models rt ?id () with
        | Ok models ->
          Obj.repr (Yojson.Safe.to_string
                      (`List (List.map (fun model -> `String model) models)))
        | Error e ->
          Obj.repr (error_json (Par.Types.string_of_error_category e))
      with exn -> Obj.repr (error_json (Printexc.to_string exn)))
    in
    Obj.obj result

let do_set_default_llm_provider (state_id : int) (provider_id : string) : int =
  match get_state state_id with
  | None -> -1
  | Some _ ->
    let result = dispatch state_id (fun rt _env ->
      match Runtime.set_default_provider rt provider_id with
      | Ok () -> Obj.repr 0
      | Error _ -> Obj.repr (-1)
    ) in
    match Obj.obj result with
    | rc when Obj.magic rc = 0 -> 0
    | _ -> -1

let () =
  Callback.register "par_set_session_id"
    (fun (state_id_obj : Obj.t) (sid : string) ->
      let state_id : int = Obj.magic state_id_obj in
      do_set_session_id state_id sid)

let () =
  Callback.register "par_get_session_id"
    (fun (state_id_obj : Obj.t) ->
      let state_id : int = Obj.magic state_id_obj in
      do_get_session_id state_id)

let () =
  Callback.register "par_save_conversation"
    (fun (state_id_obj : Obj.t) (scope_opt : Obj.t) ->
      let state_id : int = Obj.magic state_id_obj in
      let scope : string option = Obj.magic scope_opt in
      do_save_conversation state_id ?scope ())

let () =
  Callback.register "par_load_conversation"
    (fun (state_id_obj : Obj.t) (sid : string) ->
      let state_id : int = Obj.magic state_id_obj in
      do_load_conversation state_id sid)

let () =
  Callback.register "par_load_conversations"
    (fun (state_id_obj : Obj.t) (scope : string) (limit_obj : Obj.t) ->
      let state_id : int = Obj.magic state_id_obj in
      let limit : int = Obj.magic limit_obj in
      do_load_conversations state_id scope limit)

let () =
  Callback.register "par_search_conversation_history"
    (fun (state_id_obj : Obj.t) (query : string) (scope : string)
         (session_id : string) (limit_obj : Obj.t) ->
      let state_id : int = Obj.magic state_id_obj in
      let limit : int = Obj.magic limit_obj in
      do_search_conversation_history state_id query scope session_id limit)

let () =
  Callback.register "par_reindex_conversation_search"
    (fun (state_id_obj : Obj.t) (scope : string) ->
      let state_id : int = Obj.magic state_id_obj in
      do_reindex_conversation_search state_id scope)

let () =
  Callback.register "par_load_tool_result"
    (fun (state_id_obj : Obj.t) (session_id : string) (tool_call_id : string) ->
      let state_id : int = Obj.magic state_id_obj in
      do_load_tool_result state_id session_id tool_call_id)

let () =
  Callback.register "par_list_llm_providers"
    (fun (state_id_obj : Obj.t) ->
      let state_id : int = Obj.magic state_id_obj in
      do_list_llm_providers state_id)

let () =
  Callback.register "par_load_most_recent_conversation"
    (fun (state_id_obj : Obj.t) (scope : string) ->
      let state_id : int = Obj.magic state_id_obj in
      do_load_most_recent_conversation state_id scope)

let () =
  Callback.register "par_list_models"
    (fun (state_id_obj : Obj.t) (provider_id : string) ->
      let state_id : int = Obj.magic state_id_obj in
      do_list_models state_id provider_id)

let () =
  Callback.register "par_set_default_llm_provider"
    (fun (state_id_obj : Obj.t) (provider_id : string) ->
      let state_id : int = Obj.magic state_id_obj in
      do_set_default_llm_provider state_id provider_id)

let () =
  Callback.register "par_invoke"
    (fun (state_id_obj : Obj.t) (agent_id : string) (message : string) ->
       let state_id : int = Obj.magic state_id_obj in
       unwrap (do_invoke state_id agent_id message ()))

let () =
  Callback.register "par_invoke_ext"
    (fun (state_id_obj : Obj.t) (agent_id : string) (message : string)
         (save_int : int) (update_int : int) (headers_json : string) ->
       let state_id : int = Obj.magic state_id_obj in
       match parse_headers_json headers_json with
       | Error message -> Obj.repr (error_json message)
       | Ok extra_headers ->
         unwrap (do_invoke state_id agent_id message
                   ~save:(save_int <> 0) ~update_current:(update_int <> 0)
                   ~extra_headers ()))

let () =
  Callback.register "par_invoke_content"
    (fun (state_id : int) (agent_id : string) (content_json : string)
         (save_int : int) (update_int : int) (headers_json : string) ->
      let parse () =
        match Yojson.Safe.from_string content_json with
        | `List blocks ->
          let rec decode i acc = function
            | [] -> Ok (List.rev acc)
            | json :: rest ->
              (match Types.content_block_of_yojson json with
               | Ok block -> decode (i + 1) (block :: acc) rest
               | Error _ -> Error (Printf.sprintf "Invalid content block at index %d" i))
          in
          decode 0 [] blocks
        | _ -> Error "content must be a JSON list of content blocks"
      in
      match parse_headers_json headers_json with
      | Error message -> Obj.repr (error_json message)
      | Ok extra_headers ->
        (match (try parse () with Yojson.Json_error _ -> Error "Invalid content JSON") with
         | Error message -> Obj.repr (error_json message)
         | Ok content ->
           unwrap (do_invoke state_id agent_id "" ~content
                     ~save:(save_int <> 0) ~update_current:(update_int <> 0)
                     ~extra_headers ())))

(* Durable invoke (PAR-mrr). An empty invoke_id means "mint one". *)
let () =
  Callback.register "par_invoke_durable"
    (fun (state_id_obj : Obj.t) (agent_id : string) (message : string)
         (invoke_id : string) (headers_json : string) ->
       let state_id : int = Obj.magic state_id_obj in
       let invoke_id = if invoke_id = "" then None else Some invoke_id in
       match parse_headers_json headers_json with
       | Error message -> Obj.repr (error_json message)
       | Ok extra_headers ->
         unwrap (do_invoke state_id agent_id message ~durable:true ?invoke_id
                   ~extra_headers ()))

let () =
  Callback.register "par_invoke_durable_ext"
    (fun (state_id_obj : Obj.t) (agent_id : string) (message : string)
         (invoke_id : string) (save_int : int) (update_int : int)
         (headers_json : string) ->
       let state_id : int = Obj.magic state_id_obj in
       let invoke_id = if invoke_id = "" then None else Some invoke_id in
       match parse_headers_json headers_json with
       | Error message -> Obj.repr (error_json message)
       | Ok extra_headers ->
         unwrap (do_invoke state_id agent_id message ~durable:true ?invoke_id
                   ~save:(save_int <> 0) ~update_current:(update_int <> 0)
                   ~extra_headers ()))

let () =
  Callback.register "par_recover_invoke"
    (fun (state_id_obj : Obj.t) (invoke_id : string) ->
       let state_id : int = Obj.magic state_id_obj in
       unwrap (do_recover_invoke state_id invoke_id))

let () =
  Callback.register "par_recover_invoke_ext"
    (fun (state_id_obj : Obj.t) (invoke_id : string)
         (save_int : int) (update_int : int) ->
       let state_id : int = Obj.magic state_id_obj in
       unwrap (do_recover_invoke state_id invoke_id
                 ~save:(save_int <> 0) ~update_current:(update_int <> 0)))

let () =
  Callback.register "par_list_orphaned_invokes"
    (fun (state_id_obj : Obj.t) ->
       let state_id : int = Obj.magic state_id_obj in
       do_list_orphaned_invokes state_id)

let () =
  Callback.register "par_list_orphaned_invoke_infos"
    (fun (state_id_obj : Obj.t) ->
       let state_id : int = Obj.magic state_id_obj in
       do_list_orphaned_invoke_infos state_id)

let () =
  Callback.register "par_inspect_orphaned_invoke"
    (fun (state_id_obj : Obj.t) (invoke_id : string) ->
       let state_id : int = Obj.magic state_id_obj in
       do_inspect_orphaned_invoke state_id invoke_id)

let () =
  Callback.register "par_restore_orphaned_invoke"
    (fun (state_id_obj : Obj.t) (invoke_id : string) ->
       let state_id : int = Obj.magic state_id_obj in
       do_restore_orphaned_invoke state_id invoke_id)

let () =
  Callback.register "par_discard_orphaned_invoke"
    (fun (state_id_obj : Obj.t) (invoke_id : string) ->
       let state_id : int = Obj.magic state_id_obj in
       do_discard_orphaned_invoke state_id invoke_id)

let () =
  Callback.register "par_recover_invoke_policy"
    (fun (state_id_obj : Obj.t) (invoke_id : string)
         (save_int : int) (update_int : int) (keep_checkpoint : int) ->
       let state_id : int = Obj.magic state_id_obj in
       unwrap (do_recover_invoke_policy state_id invoke_id
                 save_int update_int keep_checkpoint))

(* Long-output generation mode (plan §3.1.4) *)
let () =
  Callback.register "par_generate"
    (fun (state_id_obj : Obj.t) (agent_id : string) (message : string) ->
       let state_id : int = Obj.magic state_id_obj in
       unwrap (do_invoke_generate state_id agent_id message ()))

let () =
  Callback.register "par_generate_ext"
    (fun (state_id_obj : Obj.t) (agent_id : string) (message : string)
         (save_int : int) (update_int : int) ->
       let state_id : int = Obj.magic state_id_obj in
       unwrap (do_invoke_generate state_id agent_id message
                 ~save:(save_int <> 0) ~update_current:(update_int <> 0) ()))

let () =
  Callback.register "par_embed"

    (fun (state_id_obj : Obj.t) (messages_json : string) ->
      let state_id : int = Obj.magic state_id_obj in
      do_embed state_id messages_json)

let () =
  Callback.register "par_invoke_structured"
    (fun (state_id_obj : Obj.t) (agent_id : string) (message : string) (schema_json : string) ->
      let state_id : int = Obj.magic state_id_obj in
      unwrap (do_invoke_structured state_id agent_id message schema_json))

let () =
  Callback.register "par_invoke_stream"
    (fun (state_id_obj : Obj.t) (agent_id : string) (message : string) ->
      let state_id : int = Obj.magic state_id_obj in
      do_invoke_stream state_id agent_id message)

let () =
  Callback.register "par_invoke_start"
    (fun (state_id_obj : Obj.t) (agent_id : string) (message : string)
         (save_int : int) (update_int : int) (headers_json : string) ->
      let state_id : int = Obj.magic state_id_obj in
      match parse_headers_json headers_json with
      | Error message ->
        let handle : nativeint = caml_get_pending_invoke_handle () in
        caml_invoke_finish handle (error_json message) 1
      | Ok extra_headers ->
        do_invoke_start state_id agent_id message
          ~save:(save_int <> 0) ~update_current:(update_int <> 0)
          ~extra_headers ())

let () =
  Callback.register "par_invoke_stream_start"
    (fun (state_id_obj : Obj.t) (agent_id : string) (message : string)
         (headers_json : string) ->
      let state_id : int = Obj.magic state_id_obj in
      match parse_headers_json headers_json with
      | Error message ->
        let handle : nativeint = caml_get_pending_stream_handle () in
        caml_stream_finish handle (error_json message) 1
      | Ok extra_headers ->
        do_invoke_stream_start state_id agent_id message ~extra_headers)

let () =
  Callback.register "par_submit_workflow"
    (fun (state_id_obj : Obj.t) (workflow_json : string) ->
      let state_id : int = Obj.magic state_id_obj in
      unwrap (do_submit_workflow state_id workflow_json))

let () =
  Callback.register "par_submit_workflow_async"
    (fun (state_id_obj : Obj.t) (workflow_json : string) ->
      let state_id : int = Obj.magic state_id_obj in
      unwrap (do_submit_workflow_async state_id workflow_json))

let () =
  Callback.register "par_register_workflow"
    (fun (state_id_obj : Obj.t) (workflow_json : string) ->
      let state_id : int = Obj.magic state_id_obj in
      unwrap (do_register_workflow state_id workflow_json))

let () =
  Callback.register "par_get_workflow_definition"
    (fun (state_id_obj : Obj.t) (workflow_id : string) (version : int) ->
      let state_id : int = Obj.magic state_id_obj in
      unwrap (do_get_workflow_definition state_id workflow_id version))

let () =
  Callback.register "par_list_workflow_definitions"
    (fun (state_id_obj : Obj.t) ->
      let state_id : int = Obj.magic state_id_obj in
      unwrap (do_list_workflow_definitions state_id))

let () =
  Callback.register "par_deprecate_workflow"
    (fun (state_id_obj : Obj.t) (json : string) ->
      let state_id : int = Obj.magic state_id_obj in
      unwrap (do_deprecate_workflow state_id json))

let () =
  Callback.register "par_unregister_workflow"
    (fun (state_id_obj : Obj.t) (json : string) ->
      let state_id : int = Obj.magic state_id_obj in
      unwrap (do_unregister_workflow state_id json))

let () =
  Callback.register "par_get_workflow_runtime_definition"
    (fun (state_id_obj : Obj.t) (definition_id : string) (version : int) ->
      let state_id : int = Obj.magic state_id_obj in
      unwrap
        (do_get_workflow_runtime_definition state_id definition_id version))

let () =
  Callback.register "par_approve_workflow"
    (fun (state_id_obj : Obj.t) (run_id : string) (approver : string) ->
      let state_id : int = Obj.magic state_id_obj in
      do_approve_workflow state_id run_id approver)

let () =
  Callback.register "par_resume_workflow"
    (fun (state_id_obj : Obj.t) (run_id : string) ->
      let state_id : int = Obj.magic state_id_obj in
      unwrap (do_resume_workflow state_id run_id))

let () =
  Callback.register "par_recover_workflow"
    (fun (state_id_obj : Obj.t) (run_id : string) ->
      let state_id : int = Obj.magic state_id_obj in
      unwrap (do_recover_workflow state_id run_id))

let () =
  Callback.register "par_health"
    (fun (state_id_obj : Obj.t) ->
      let state_id : int = Obj.magic state_id_obj in
      do_health state_id)

let () =
  Callback.register "par_metrics"
    (fun (state_id_obj : Obj.t) ->
      let state_id : int = Obj.magic state_id_obj in
      do_metrics state_id)

let () =
  Callback.register "par_steer"
    (fun (state_id_obj : Obj.t) (message : string) ->
      let state_id : int = Obj.magic state_id_obj in
      do_steer state_id message)

let () =
  Callback.register "par_follow_up"
    (fun (state_id_obj : Obj.t) (message : string) ->
      let state_id : int = Obj.magic state_id_obj in
      do_follow_up state_id message)

let () =
  Callback.register "par_mcp_server"
    (fun (state_id_obj : Obj.t) (server_id : string) ->
      let state_id : int = Obj.magic state_id_obj in
      unwrap (do_mcp_server state_id server_id))

let () =
  Callback.register "par_mcp_list_tools"
    (fun (state_id_obj : Obj.t) (server_id : string) ->
      let state_id : int = Obj.magic state_id_obj in
      unwrap (do_mcp_list_tools state_id server_id))

let () =
  Callback.register "par_mcp_tool_descriptors"
    (fun (state_id_obj : Obj.t) ->
      let state_id : int = Obj.magic state_id_obj in
      unwrap (do_mcp_tool_descriptors state_id))

let () =
  Callback.register "par_reload_mcp_servers"
    (fun (state_id_obj : Obj.t) (configs_json : string) ->
      let state_id : int = Obj.magic state_id_obj in
      unwrap (do_reload_mcp_servers state_id configs_json))

let () =
  Callback.register "par_workflow_status"
    (fun (state_id_obj : Obj.t) (run_id : string) ->
      let state_id : int = Obj.magic state_id_obj in
      unwrap (do_workflow_status state_id run_id))

let () =
  Callback.register "par_workflow_cancel"
    (fun (state_id_obj : Obj.t) (run_id : string) ->
      let state_id : int = Obj.magic state_id_obj in
      do_workflow_cancel state_id run_id)

let () =
  Callback.register "par_workflow_register_definition"
    (fun (state_id_obj : Obj.t) (json : string) ->
      let state_id : int = Obj.magic state_id_obj in
      unwrap (do_workflow_register_definition state_id json))

let () =
  Callback.register "par_workflow_list_definitions"
    (fun (state_id_obj : Obj.t) ->
      let state_id : int = Obj.magic state_id_obj in
      unwrap (do_workflow_list_definitions state_id))

let () =
  Callback.register "par_workflow_create_instance"
    (fun (state_id_obj : Obj.t) (json : string) ->
      let state_id : int = Obj.magic state_id_obj in
      unwrap (do_workflow_create_instance state_id json))

let () =
  Callback.register "par_workflow_get_instance"
    (fun (state_id_obj : Obj.t) (instance_id : string) ->
      let state_id : int = Obj.magic state_id_obj in
      unwrap (do_workflow_get_instance state_id instance_id))

let () =
  Callback.register "par_workflow_list_instances"
    (fun (state_id_obj : Obj.t) (query_json : string) ->
      let state_id : int = Obj.magic state_id_obj in
      unwrap (do_workflow_list_instances state_id query_json))

let () =
  Callback.register "par_workflow_send_command"
    (fun (state_id_obj : Obj.t) (instance_id : string) (json : string) ->
      let state_id : int = Obj.magic state_id_obj in
      unwrap (do_workflow_send_command state_id instance_id json))

let () =
  Callback.register "par_workflow_send_event"
    (fun (state_id_obj : Obj.t) (instance_id : string) (json : string) ->
      let state_id : int = Obj.magic state_id_obj in
      unwrap (do_workflow_send_event state_id instance_id json))

let () =
  Callback.register "par_workflow_control"
    (fun (state_id_obj : Obj.t) (json : string) ->
      let state_id : int = Obj.magic state_id_obj in
      unwrap (do_workflow_control state_id json))

let () =
  Callback.register "par_workflow_run_instance"
    (fun (state_id_obj : Obj.t) (instance_id : string) (async_flag : int) ->
      let state_id : int = Obj.magic state_id_obj in
      unwrap (do_workflow_run_instance state_id instance_id async_flag))

let () =
  Callback.register "par_workflow_migrate_instance"
    (fun (state_id_obj : Obj.t) (json : string) ->
      let state_id : int = Obj.magic state_id_obj in
      unwrap (do_workflow_migrate_instance state_id json))

let () =
  Callback.register "par_quota_state"
    (fun (state_id_obj : Obj.t) (agent_id : string) ->
      let state_id : int = Obj.magic state_id_obj in
      do_quota_state state_id agent_id)

let () =
  Callback.register "par_delete_session"
    (fun (state_id_obj : Obj.t) (session_id : string) ->
      let state_id : int = Obj.magic state_id_obj in
      do_delete_session state_id session_id)

let () =
  Callback.register "par_event_subscribe"
    (fun (state_id_obj : Obj.t) (cb_val : Obj.t) ->
      let state_id : int = Obj.magic state_id_obj in
      let cb = Obj.magic cb_val in
      do_event_subscribe state_id cb)

let () =
  Callback.register "par_version"
    (fun (_unit : Obj.t) ->
      Obj.repr (do_version ()))

let () =
  Callback.register "par_set_request_timeout"
    (fun (seconds : float) ->
      Http_client.set_request_timeout seconds;
      Obj.repr 0)

let () =
  Callback.register "par_set_vec_extension_path"
    (fun (path : string) ->
      Obj.repr (set_vec_extension_path_override path))

let () =
  Callback.register "par_add_documents"
    (fun (state_id_obj : Obj.t) (docs_json : string) ->
      let state_id : int = Obj.magic state_id_obj in
      Obj.repr (do_add_documents state_id docs_json))

let () =
  Callback.register "par_invoke_with_rag"
    (fun (state_id_obj : Obj.t) (agent_id : string) (message : string) (k_str : string) ->
      let state_id : int = Obj.magic state_id_obj in
      do_invoke_with_rag state_id agent_id message k_str)

let () =
  Callback.register "par_load_document"
    (fun (state_id_obj : Obj.t) (path : string) ->
      let state_id : int = Obj.magic state_id_obj in
      do_load_document state_id path)

let () =
  Callback.register "par_load_directory"
    (fun (state_id_obj : Obj.t) (dir_path : string) (loaders_json : string) ->
      let state_id : int = Obj.magic state_id_obj in
      let loaders_opt = if String.length loaders_json = 0 then None else Some loaders_json in
      do_load_directory state_id dir_path loaders_opt)

let () =
  Callback.register "par_register_approval_handler"
    (fun (state_id_obj : Obj.t) (config_json : string) ->
      let state_id : int = Obj.magic state_id_obj in
      do_register_approval_handler state_id config_json)

let () =
  Callback.register "par_resume_approval"
    (fun (state_id_obj : Obj.t) (run_id : string) (outcome_json : string) ->
      let state_id : int = Obj.magic state_id_obj in
      do_resume_approval state_id run_id outcome_json)

let () =
  Callback.register "par_invoke_parallel"
    (fun (state_id_obj : Obj.t) (specs_json : string) ->
      let state_id : int = Obj.magic state_id_obj in
      unwrap (do_invoke_parallel state_id specs_json))

(* v0.18 W2-S4: install a Python tracer after par_init. The callbacks are
   stored in the C bridge by id; each span is serialized with
   [Tracing.span_to_yojson] and delivered as (json, status). *)
external caml_trace_emit : int -> string -> string -> unit = "caml_par_trace_emit"

let () =
  Callback.register "par_set_tracer_callbacks"
    (fun (state_id_obj : Obj.t) (start_id : int) (end_id : int) ->
      let state_id : int = Obj.magic state_id_obj in
      let _ = dispatch state_id (fun rt _env ->
        let emit id span status =
          caml_trace_emit id
            (Yojson.Safe.to_string (Par.Tracing.span_to_yojson span))
            status
        in
        Par.Runtime.set_tracer rt {
          Par.Tracing.on_start = (fun span -> emit start_id span "");
          on_end = (fun span ~status -> emit end_id span status);
        };
        Obj.repr 0)
      in
      Obj.repr 0)

open Types

(* -------------------------------------------------------------------------- *)
(* HITL approval pending exception.
   Raised by [execute_approval] when an async handler ([Async_callback]) is
   configured and the engine cannot resolve the approval synchronously.
   Caught at the [Runtime.invoke] boundary (runtime.ml), [invoke_parallel]
   fiber body, and [submit_workflow] / [submit_workflow_async] via
   [parallel_approval_cb]. Persisted to SQLite [approvals] table for
   cross-process resumption via [Runtime.resume_approval]. *)
exception Approval_pending of {
  run_id : string;
  agent_id : string;
  tool_name : string;
  tool_input : Yojson.Safe.t;
  conv_snapshot : conversation;
  pending_payload : Yojson.Safe.t;
  expires_at : float;
}

exception Compression_quota_exceeded of quota_rejection * conversation

(* Wave 2B: per-chunk cancellation exception.
   Raised inside the streaming accumulator when Cancellation.is_cancelled
   fires true AFTER the user's on_chunk callback has observed the chunk.
   Caught inside run_llm_with_optional_streaming and converted to
   Error (Cancelled reason) — same shape the loop-top check returns.
   The exception lives in [Cancellation] so providers can re-raise it
   instead of swallowing it in their per-event parse handlers. *)

(* -------------------------------------------------------------------------- *)
(* Middleware chain — Russian Doll composition                           *)
(* -------------------------------------------------------------------------- *)

let apply_before_llm hooks conv next =
  List.fold_right (fun hook acc ->
    fun c ->
      match hook.on_before_llm with
      | Some f ->
        (match f c with Some c' -> acc c' | None -> acc c)
      | None -> acc c
  ) hooks next conv

let apply_after_llm hooks resp next =
  List.fold_right (fun hook acc ->
    fun r ->
      match hook.on_after_llm with
      | Some f ->
        (match f r with Some r' -> acc r' | None -> acc r)
      | None -> acc r
  ) hooks next resp

let apply_before_tool hooks call next =
  List.fold_right (fun hook acc ->
    fun c ->
      match hook.on_before_tool with
      | Some f ->
        (match f c with Some c' -> acc c' | None -> acc c)
      | None -> acc c
  ) hooks next call

let apply_after_tool hooks (call, result) next =
  List.fold_right (fun hook acc ->
    fun (c, r) ->
      match hook.on_after_tool with
      | Some f ->
        (match f (c, r) with Some r' -> acc (c, r') | None -> acc (c, r))
      | None -> acc (c, r)
  ) hooks next (call, result)

let apply_on_error hooks conv err next =
  List.fold_right (fun hook acc ->
    fun e ->
      match hook.on_error with
      | Some f ->
        (match f conv e with Some r -> r | None -> acc e)
      | None -> acc e
  ) hooks next err

(* -------------------------------------------------------------------------- *)
(* Tool pipeline                                                         *)
(* -------------------------------------------------------------------------- *)

let find_tool (agent : agent_config) tool_name =
  List.find_opt (fun (td : tool_descriptor) -> td.name = tool_name) agent.tools

let execute_tool_impl (token : cancellation_token) (descriptor : tool_descriptor)
    handler input middleware on_progress ~tool_call_id ~tool_timeout =
  match Validation.validate_tool_input_result descriptor.input_schema input with
  | Error category ->
    let message = match category with
      | Types.Invalid_input msg -> "Schema mismatch: " ^ msg
      | _ -> "Schema validation failed"
    in
    Error {
      category;
      message;
      retryable = false;
      metadata = [];
    }
  | Ok () ->
    let (call : tool_call) = {
      id = tool_call_id;
      name = descriptor.name;
      arguments = input
    } in
    let progress msg =
      (match descriptor.on_update with
       | Some cb -> cb msg
       | None -> ());
      (match on_progress with
       | Some pub -> pub msg
       | None -> ())
    in
    progress (Printf.sprintf "Starting tool %s" descriptor.name);
     apply_before_tool middleware call (fun (call' : tool_call) ->
      let result =
        try
          match tool_timeout with
          | Some seconds ->
            (match Cancellation.with_timeout seconds token (fun tok -> handler input tok) with
             | Ok r -> r
             | Error `Timeout ->
               Logs.warn (fun m -> m
                 "[engine] tool %s timed out after %gs"
                 descriptor.name seconds);
               Error {
                 category = Timeout;
                 message = Printf.sprintf
                   "Tool '%s' exceeded tool_timeout of %gs" descriptor.name seconds;
                 retryable = true;
                 metadata = [
                   ("tool_timeout_seconds", `Float seconds);
                   ("tool", `String descriptor.name);
                 ];
               }
             | Error `Cancelled ->
               Error {
                 category = Cancelled (Option.value (Cancellation.reason token) ~default:User_cancelled);
                 message = Printf.sprintf "Tool '%s' cancelled" descriptor.name;
                 retryable = false;
                 metadata = [];
               })
          | None ->
            handler input token
        with ex ->
          Logs.err (fun m -> m "[engine] tool %s raised: %s"
                       descriptor.name (Printexc.to_string ex));
          Error {
            category = Internal (Printf.sprintf "tool %s raised: %s"
                        descriptor.name (Printexc.to_string ex));
            message = Printf.sprintf "Tool handler crashed: %s" (Printexc.to_string ex);
            retryable = false;
            metadata = [];
          }
      in
      let result = match result with
       | Success output ->
        (match descriptor.output_schema with
         | Some schema ->
          (match Validation.validate_tool_input_result schema output with
           | Ok () -> result
           | Error category ->
            Error {
             category;
             message = Printf.sprintf
               "Tool '%s' output failed schema validation" descriptor.name;
             retryable = false;
             metadata = [("output_schema_violation", `Bool true)];
            })
         | None -> result)
       | Success_content _ ->
         (* An output schema describes a JSON payload. Rich content has no
            payload to validate, so say so instead of pretending it passed. *)
         (match descriptor.output_schema with
          | Some _ ->
            Logs.warn (fun m ->
              m "[engine] tool %s returned rich content; its output_schema was not validated"
              descriptor.name);
            result
          | None -> result)
       | Error _ -> result
       | Handoff _ -> result
       | Approval_required _ -> result
      in
      (match result with
       | Success _ -> progress (Printf.sprintf "Tool %s succeeded" descriptor.name)
       | Success_content _ ->
         progress (Printf.sprintf "Tool %s succeeded with rich content" descriptor.name)
       | Error _ -> progress (Printf.sprintf "Tool %s failed" descriptor.name)
       | Handoff _ -> progress (Printf.sprintf "Tool %s handoff" descriptor.name)
       | Approval_required _ -> progress (Printf.sprintf "Tool %s approval required" descriptor.name));
      apply_after_tool middleware (call', result) (fun ((_:tool_call), res) ->
        res
      )
    )

(* v0.18 W2: one span per tool handler invocation. MCP-backed tools also
   carry [mcp.call] from [Mcp_client.call_tool] as a child, so a host sees the
   local dispatch and the remote call separately. *)
let execute_tool (token : cancellation_token) (descriptor : tool_descriptor)
    handler input middleware on_progress ~tool_call_id ~tool_timeout =
  Tracing.with_span ~kind:`Internal ~name:"tool.call"
    ~attributes:[
      ("tool.name", descriptor.name);
      ("par.tool.call_id", tool_call_id);
    ]
    ~status:(function
      | Error _ -> `Error
      | Success _ | Success_content _ | Handoff _ | Approval_required _ -> `Ok)
    (fun () ->
       execute_tool_impl token descriptor handler input middleware on_progress
         ~tool_call_id ~tool_timeout)

(* -------------------------------------------------------------------------- *)
(* Agent executor — ReAct loop                                           *)
(* -------------------------------------------------------------------------- *)

let run_llm_with_optional_streaming_impl ?token llm agent_model agent_tools conv user_cb =
  let conv = Conversation_repair.normalize_arguments conv in
  match Conversation_repair.validate conv with
  | Error msg -> Result.Error (Invalid_input msg)
  | Ok () ->
  match user_cb with
  | None -> llm.complete_fn agent_model agent_tools conv
  | Some user_chunk ->
    let text_buf = Buffer.create 256 in
    let reasoning_buf = Buffer.create 256 in
    (* Anthropic signs the thinking block last. Streaming aggregates the
       thinking text into one block, so the last signature is the one that
       belongs to it. *)
    let reasoning_signature = ref None in
    let tc_state : (string, (string * Buffer.t)) Hashtbl.t = Hashtbl.create 4 in
    let tc_order : string list ref = ref [] in
    let acc chunk =
      user_chunk chunk;
      (match token with
       | Some tok when Cancellation.is_cancelled tok ->
         raise Cancellation.Stream_cancelled_by_token
       | _ -> ());
      match chunk with
      | Text_delta { text } -> Buffer.add_string text_buf text
      | Tool_call_start { tool_call_id; name } ->
        if not (Hashtbl.mem tc_state tool_call_id) then
          tc_order := tool_call_id :: !tc_order;
        Hashtbl.replace tc_state tool_call_id (name, Buffer.create 64)
      | Tool_call_delta { tool_call_id; args_json } ->
        (match Hashtbl.find_opt tc_state tool_call_id with
         | Some (_, buf) -> Buffer.add_string buf args_json
         | None ->
           if Hashtbl.length tc_state = 1 then begin
             let buf = ref (Buffer.create 0) in
             Hashtbl.iter (fun _ (_, b) -> buf := b) tc_state;
             Buffer.add_string !buf args_json
           end)
      | Reasoning_delta { text } -> Buffer.add_string reasoning_buf text
      | Reasoning_signature { signature } -> reasoning_signature := Some signature
      | Usage_update _ | Done _ -> ()
    in
    let parse_tool_arguments ~id ~name args_str =
      if String.trim args_str = "" then `Assoc []
      else
        try
          match Yojson.Safe.from_string args_str with
          | `Assoc _ as obj -> obj
          | other ->
            Logs.warn (fun m -> m
              "[engine] tool_call %s (%s) arguments are not a JSON object (%s); \
               using {}" id name (Yojson.Safe.to_string other));
            `Assoc []
        with exn ->
          Logs.warn (fun m -> m
            "[engine] tool_call %s (%s) arguments are not valid JSON (%s); \
             using {}" id name (Printexc.to_string exn));
          `Assoc []
    in
    let stream_cfg : stream_config = { chunk_timeout = 30.0; total_timeout = None; buffer_size = 4096 } in
    (try
       match llm.stream_fn agent_model agent_tools conv stream_cfg acc with
       | Error _ as e -> e
       | Ok stream_complete ->
         let entries = List.rev_map (fun id ->
           let (name, buf) = Hashtbl.find tc_state id in
           (id, name, Buffer.contents buf)) !tc_order in
         let tool_calls = if entries = [] then None else
           Some (List.map (fun (id, name, args_str) ->
             let arguments = parse_tool_arguments ~id ~name args_str in
             { id; name; arguments }) entries) in
         let text = if Buffer.length text_buf = 0 then None else Some (Buffer.contents text_buf) in
         let reasoning =
           if Buffer.length reasoning_buf = 0 then []
           else [ Reasoning_block {
               text = Buffer.contents reasoning_buf;
               signature = !reasoning_signature;
               cache_control = None } ] in
         Ok { text; reasoning; tool_calls; finish_reason = stream_complete.finish_reason;
              usage = stream_complete.final_usage; model = agent_model.model_name }
     with Cancellation.Stream_cancelled_by_token ->
       let reason = match token with
         | Some tok -> Option.value (Cancellation.reason tok) ~default:User_cancelled
         | None -> User_cancelled
       in
       Error (Cancelled reason))

let provider_label (p : [ `Openai | `Anthropic | `Ollama | `Custom of string ]) =
  match p with
  | `Openai -> "openai"
  | `Anthropic -> "anthropic"
  | `Ollama -> "ollama"
  | `Custom name -> name

(* v0.18 W2: one client span per LLM call, with the frozen attribute subset
   [gen_ai.system] / [gen_ai.request.model]. Streaming and non-streaming share
   the span name; the provider only decides how the response arrives. *)
let run_llm_with_optional_streaming ?token llm (agent_model : model_config) agent_tools conv user_cb =
  Tracing.with_span ~kind:`Client ~name:"llm.complete"
    ~attributes:[
      ("gen_ai.system", provider_label agent_model.provider);
      ("gen_ai.request.model", agent_model.model_name);
    ]
    ~status:(fun (r : (llm_response, error_category) result) ->
      match r with
      | Ok _ -> `Ok
      | Error (Cancelled _) -> `Cancelled
      | Error _ -> `Error)
    (fun () ->
       (* Check again at dispatch: a retry hook or a fiber yield may have
          cancelled us. A socket shutdown during the call also wins over
          any transport error or partial response returned by the provider. *)
       let unless_cancelled f : (llm_response, error_category) result =
         match token with
         | Some tok when Cancellation.is_cancelled tok ->
           Result.Error
             (Cancelled (Option.value (Cancellation.reason tok)
                           ~default:User_cancelled))
         | _ -> f ()
       in
       unless_cancelled (fun () ->
         let result = run_llm_with_optional_streaming_impl ?token llm
             agent_model agent_tools conv user_cb in
         unless_cancelled (fun () -> result)))

let make_conversation ?(user_content = []) system_prompt user_message =
  let sys = { role = System; content_blocks = Message.content_of_string system_prompt; tool_calls = None; tool_call_id = None; name = None } in
  let usr = { role = User; content_blocks = (if user_content = [] then Message.content_of_string user_message else user_content); tool_calls = None; tool_call_id = None; name = None } in
  let appendix = Invoke_context.appendix_text () in
  let metadata =
    if appendix = "" then []
    else [Invoke_context.appendix_metadata_key, `String appendix]
  in
  { messages = [ sys; usr ]; metadata }

let add_assistant_message conv (resp : llm_response) =
  let msg = {
    role = Assistant;
    (* Reasoning first: Anthropic expects the thinking blocks to precede the
       text and tool_use they led to, and replays them for signature checks. *)
    content_blocks = resp.reasoning @ (match resp.text with
        | Some t -> [Text_block { text = t; cache_control = None }]
        | None -> []);
    tool_calls = resp.tool_calls;
    tool_call_id = None;
    name = None;
  } in
  { conv with messages = conv.messages @ [ msg ] }

let response_has_content (resp : llm_response) =
  resp.tool_calls <> None || resp.reasoning <> [] ||
  (match resp.text with Some t -> String.trim t <> "" | None -> false)

(* An empty assistant message is not replayable by OpenAI or Anthropic.  This
   is used after stripping hallucinated tool_calls from a tool-less agent. *)
let add_assistant_message_if_nonempty conv resp =
  if response_has_content resp then add_assistant_message conv resp else conv

(* GitHub #44: a single tool result must not be able to fill the context
   window (or the host's memory) by itself. The engine caps the text it puts
   into the conversation; the original result still reaches middleware and
   progress callbacks. *)
let tool_result_truncation_marker original kept =
  Printf.sprintf
    "\n\n[par: tool result truncated: %d chars total, kept %d]" original kept

let cap_tool_text ~max_chars text =
  if max_chars <= 0 || String.length text <= max_chars then text
  else
    String.sub text 0 max_chars
    ^ tool_result_truncation_marker (String.length text) max_chars

let cap_tool_blocks ~max_chars blocks =
  if max_chars <= 0 then blocks
  else begin
    let remaining = ref max_chars in
    List.map (fun block ->
      match block with
      | Text_block b ->
        let allowed = max 0 !remaining in
        let text = cap_tool_text ~max_chars:allowed b.text in
        remaining := !remaining - min allowed (String.length b.text);
        Text_block { b with text }
      | other -> other) blocks
  end

let add_tool_result_message ?(max_chars = 100_000) conv (call : tool_call) result =
  (* Rich content goes into the conversation as blocks, so the model can look
     at what the tool produced instead of reading a flattened string. *)
  let content_blocks =
    match result with
    | Success json ->
      Message.content_of_string
        (cap_tool_text ~max_chars (Yojson.Safe.to_string json))
    | Success_content blocks ->
      (match cap_tool_blocks ~max_chars blocks with
       | [] -> Message.content_of_string ""
       | blocks -> blocks)
    | Error e -> Message.content_of_string (cap_tool_text ~max_chars e.message)
    | Handoff _ -> Message.content_of_string "<handoff>"
    | Approval_required _ -> Message.content_of_string "<approval_required>"
  in
  let msg = {
    role = Tool;
    content_blocks;
    tool_calls = None;
    tool_call_id = Some call.id;
    name = Some call.name;
  } in
  { conv with messages = conv.messages @ [ msg ] }

(* Fix 7: Structured error classification — classify LLM errors before retry decision. *)
let classify_engine_error (err : error_category) =
  let msg = match err with
    | External_failure m | Invalid_input m | Internal m -> m
    | _ -> ""
  in
  let lower = String.lowercase_ascii msg in
  let has_sub s =
    try let _ = Str.search_forward (Str.regexp_string s) lower 0 in true
    with Not_found -> false
  in
  if has_sub "context length" || has_sub "context window" 
     || has_sub "maximum context" || has_sub "too many tokens"
     || has_sub "token limit" || has_sub "context_length_exceeded" then
    `Context_length_exceeded
  else
    `Other err

(* -------------------------------------------------------------------------- *)
(* Schema-driven structured output with repair-on-failure loop.               *)
(* See docs/v0.4.8-ROADMAP.md §Feedback Retry Loop.                           *)
(* -------------------------------------------------------------------------- *)

let add_user_feedback conv feedback_message =
  let msg = {
    role = User;
    content_blocks = Message.content_of_string feedback_message;
    tool_calls = None;
    tool_call_id = None;
    name = None;
  } in
  { conv with messages = conv.messages @ [ msg ] }

(* Local pretty-printer for error_category. Cannot call
   Runtime.string_of_error_category here because Runtime depends on Engine
   (Runtime.invoke calls Engine.run_agent) — a module cycle would form.
   Mirrors Runtime.string_of_error_category verbatim. *)
let error_category_to_string (e : error_category) =
  match e with
  | Timeout -> "Timeout"
  | Invalid_input msg -> Printf.sprintf "Invalid_input: %s" msg
  | External_failure msg -> Printf.sprintf "External_failure: %s" msg
  | Rate_limited -> "Rate_limited"
  | Quota_exceeded _ as e -> Types.string_of_error_category e
  | Permission_denied msg -> Printf.sprintf "Permission_denied: %s" msg
  | Internal msg -> Printf.sprintf "Internal: %s" msg
  | Embedding_unsupported -> "Embedding_unsupported"
  | Cancelled _ -> "Cancelled"

(* Schema-driven structured output. Calls the LLM (native structured endpoint
   when available, else a fallback that prepends a JSON-schema directive to
   the system prompt), extracts JSON from the response via Json_extract,
   validates against [response_schema], and on failure appends an assistant
   reply + user feedback message to the conversation and retries, up to
   [max_repair_attempts] times. *)
let run_structured_inner
    ?(max_repair_attempts = 3)
    ?(on_before_llm : (conversation -> conversation option) option = None)
    ?(on_after_llm : (llm_response -> llm_response option) option = None)
    ?on_repair_attempt
    ?conversation
    ?(user_content : Types.content_block list = [])
    ~response_schema
    (llm : llm_service)
    token (agent : agent_config) user_message =
  (* System prompt construction mirrors run_agent (engine.ml L205-216). *)
  let sys_prompt =
    let sys_prompt_sp = match Template.effective_system_prompt agent ~runtime_id:"structured" with
      | Ok sp -> sp
      | Error e ->
        let msg = match e with
          | Invalid_input m -> m
          | Internal m -> m
          | _ -> "render failed"
        in
        Logs.warn (fun m ->
          m "[engine] Template render failed (structured), falling back to plain system_prompt: %s" msg);
        agent.system_prompt
    in
    Types.prompt_text sys_prompt_sp ^ Invoke_context.appendix_text ()
  in
  let conv0 = match conversation with
    | Some existing ->
      let usr = { role = User; content_blocks = (if user_content = [] then Message.content_of_string user_message else user_content); tool_calls = None;
                  tool_call_id = None; name = None } in
      { existing with messages = existing.messages @ [ usr ] }
    | None -> make_conversation sys_prompt user_message ~user_content
  in
  let conv0 = Conversation_repair.normalize_arguments conv0 in

  (* Dispatch: native when llm.complete_structured_fn = Some _, otherwise
     fallback that injects the schema directive into the system message text.
     The fallback does NOT add a separate User message before user_message —
     the existing user_message is preserved as the second conversation
     message, and the system message gains the schema instruction. *)
  let dispatch (model : model_config) tools conv (schema : Yojson.Safe.t) =
    match Conversation_repair.validate conv with
    | Error msg -> Result.Error (Invalid_input msg)
    | Ok () ->
    match llm.complete_structured_fn with
    | Some fn -> fn model tools conv schema
    | None ->
      let directive = Printf.sprintf
        "You MUST respond with a valid JSON object matching this exact schema: %s\nDo not include any text outside the JSON object."
        (Yojson.Safe.to_string schema) in
      let messages = match conv.messages with
        | [] -> conv.messages
        | first :: rest ->
          let first_text =
            let base = Message.text_of_message first in
            base ^ "\n\n" ^ directive
          in
          { first with content_blocks = Message.content_of_string first_text } :: rest
      in
      llm.complete_fn model tools { conv with messages }
  in

  let rec loop (attempt : int) (conv : conversation)
      : (structured_invoke_result, error_category * conversation) result =
    (* BS-1: cancellation check at top of each iteration. Prevents unbounded
       LLM calls when the caller signals cancel between repair attempts. *)
    if Cancellation.is_cancelled token then
      Result.Error ((Cancelled (Option.value (Cancellation.reason token) ~default:User_cancelled) : error_category), conv)
    else begin
      (* D2: fire on_before_llm if set — conversation-aware but non-mutating
         observability hook (e.g. Logging middleware captures structured
         calls). *)
      let conv_after_before = match on_before_llm with
        | Some fn -> (match fn conv with Some c -> c | None -> conv)
        | None -> conv
      in
      let result = dispatch agent.model agent.tools conv_after_before response_schema in
      match result with
      | Error cat ->
        (* LLM/network error — propagate, no repair. HTTP retry is the
           existing Retry middleware's responsibility (it wraps on_error),
           and the structured loop only owns post-LLM parse/schema
           failures — see ROADMAP §Bypassing middleware. *)
        Result.Error (cat, conv_after_before)
      | Ok llm_resp ->
        (* D2: fire on_after_llm if set. *)
        let llm_resp_after = match on_after_llm with
          | Some fn -> (match fn llm_resp with Some r -> r | None -> llm_resp)
          | None -> llm_resp
        in
        (* The structured path never executes tools.  Keeping a model-emitted
           tool_call in the conversation would leave a dangling call that the
           next repair attempt cannot replay.  The raw_response still carries
           it for debugging. *)
        let conv_resp = { llm_resp_after with tool_calls = None } in
        let conv_with_assistant = add_assistant_message_if_nonempty conv_after_before conv_resp in
        let text = match llm_resp_after.text with
          | Some t -> t
          | None -> ""
        in
        (match Json_extract.extract_json_from_text text with
         | Error msg ->
           (* Parse failure — feedback + retry. *)
           (match on_repair_attempt with
            | Some cb ->
              cb attempt (Invalid_input ("JSON parse: " ^ msg)) conv_with_assistant
            | None -> ());
           if attempt >= max_repair_attempts then
             Result.Error
               (Invalid_input
                  (Printf.sprintf "JSON parse failed after %d attempt(s): %s" attempt msg),
                conv_with_assistant)
           else
             let conv' = add_user_feedback conv_with_assistant
               (Printf.sprintf
                  "Your previous response was not valid JSON: %s. Please respond with valid JSON matching the schema."
                  msg) in
             loop (attempt + 1) conv'
         | Ok json ->
           (match Validation.validate_tool_input_result response_schema json with
            | Ok () ->
              Ok ({ value = json; raw_response = llm_resp_after;
                    conversation = conv_with_assistant; attempts = attempt }
                 : structured_invoke_result)
            | Error cat ->
              (match on_repair_attempt with
               | Some cb -> cb attempt cat conv_with_assistant
               | None -> ());
              if attempt >= max_repair_attempts then
                Result.Error (cat, conv_with_assistant)
              else
                let conv' = add_user_feedback conv_with_assistant
                  (Printf.sprintf
                     "Schema violation: %s. Please respond with JSON matching the schema."
                     (error_category_to_string cat)) in
                loop (attempt + 1) conv'))
    end
  in
  loop 1 conv0

(* Long-output generation mode (plan §2.1.2, §2.1.5).
   Resolve the on_max_tokens policy and continuation cap from the agent
   config, accounting for the EFFECTIVE tool set after skill overlay and
   provider-mode adjustment. [None] in the config means Auto:
   - tool-less agents get Continue with effectively unbounded chunks
     (suitable for long-output generation: PRDs, mockups, plans, docs)
   - tool-bearing agents get Return_partial with cap 3 (backwards compat) *)
let resolve_on_max_tokens ~effective_tools (agent : Types.agent_config) : Types.on_max_tokens_behavior =
  match agent.Types.on_max_tokens with
  | Some policy -> policy
  | None -> if effective_tools = [] then Types.Continue else Types.Return_partial

let resolve_max_continuation_chunks ~effective_tools (agent : Types.agent_config) : int =
  match agent.Types.max_continuation_chunks with
  | Some n -> n
  | None -> if effective_tools = [] then max_int else 3

(* v0.6.4 prompt caching: set cache_control on a content_block. *)
let set_cache_control (cc : Types.cache_control option) (block : Types.content_block) : Types.content_block =
  match block with
  | Types.Text_block tb -> Types.Text_block { tb with cache_control = cc }
  | Types.Tool_use_block tb -> Types.Tool_use_block { tb with cache_control = cc }
  | Types.Tool_result_block tb -> Types.Tool_result_block { tb with cache_control = cc }
  | Types.Image_block ib -> Types.Image_block { ib with cache_control = cc }
  | (Types.Reasoning_block _ | Types.Redacted_reasoning_block _) as b ->
    (* Anthropic rejects cache_control on thinking blocks. *)
    b

(* v0.6.4 prompt caching: build breakpoint candidates from current request state.
   Pri 100 = System message, pri 60 = pre-marked tool (mark_tool), pri 10 = last user block.
   Tool caching is ONLY via explicit mark_tool — no auto-guessing. *)
let build_breakpoint_candidates ~ttl ~tools ~conv : Cache_breakpoint.breakpoint list =
  let candidates = ref [] in
  let has_system = List.exists (fun (m : Types.message) -> m.role = System) conv.Types.messages in
  if has_system then
    candidates := Cache_breakpoint.{ location = `System; ttl; estimated_tokens = 1000; priority = 100 } :: !candidates;
  let last_user_idx =
    List.fold_left (fun acc (i, (m : Types.message)) ->
      if m.role = User then Some i else acc
    ) None (List.mapi (fun i m -> (i, m)) conv.Types.messages)
  in
  (match last_user_idx with
   | Some msg_idx ->
     let msg = List.nth conv.Types.messages msg_idx in
     if msg.content_blocks <> [] then begin
       let last_block_idx = List.length msg.content_blocks - 1 in
       candidates := Cache_breakpoint.{ location = `Message (msg_idx, last_block_idx); ttl; estimated_tokens = 200; priority = 10 } :: !candidates
     end
   | None -> ());
  (* Scan for pre-marked tools (user called mark_tool or set cache_control). *)
  let marked_tool_candidates =
    tools
    |> List.mapi (fun i (td : Types.tool_descriptor) ->
      match td.cache_control with
      | Some { ttl = Some tool_ttl; _ } ->
        [Cache_breakpoint.{ location = `Tool i; ttl = tool_ttl; estimated_tokens = 500; priority = 60 }]
      | _ -> [])
    |> List.concat
  in
  !candidates @ marked_tool_candidates

(* v0.6.4 prompt caching: apply cache_control markers to content_blocks
   addressed by each breakpoint. Returns a new conversation with marked blocks. *)
let apply_breakpoints ~ttl (breakpoints : Cache_breakpoint.breakpoint list) (conv : Types.conversation) :
  Types.conversation =
  if breakpoints = [] then conv
  else
    let cc = Some { Types.type_ = `Ephemeral; ttl = Some ttl } in
    let messages = List.mapi (fun i (msg : Types.message) ->
      let system_bp = List.find_opt (fun (bp : Cache_breakpoint.breakpoint) -> bp.location = `System) breakpoints in
      let msg_bps = List.filter (fun (bp : Cache_breakpoint.breakpoint) ->
        match bp.location with
        | `Message (mi, _) when mi = i -> true
        | _ -> false) breakpoints in
      let is_system_msg = (msg.role = System) in
      let blocks = List.mapi (fun j block ->
        let block = match system_bp, is_system_msg with
          | Some _bp, true when j = List.length msg.content_blocks - 1 ->
            set_cache_control cc block
          | _ -> block in
        let block =
          let targeted = List.find_opt (fun (bp : Cache_breakpoint.breakpoint) ->
            match bp.location with
            | `Message (_, bj) when bj = j -> true
            | _ -> false) msg_bps in
          match targeted with
          | Some _ -> set_cache_control cc block
          | None -> block in
        block) msg.content_blocks in
      { msg with content_blocks = blocks }
    ) conv.Types.messages in
    { conv with Types.messages = messages }

let run_structured
    ?max_repair_attempts ?on_before_llm ?on_after_llm ?on_repair_attempt
    ?conversation ?user_content ~response_schema llm token
    (agent : agent_config) user_message =
  Quota.with_agent ~agent_id:agent.id agent.resource_quota (fun () ->
    run_structured_inner
      ?max_repair_attempts ?on_before_llm ?on_after_llm ?on_repair_attempt
      ?conversation ?user_content ~response_schema llm token agent user_message)

let ends_with s suffix =
  let slen = String.length s and suflen = String.length suffix in
  slen >= suflen && String.sub s (slen - suflen) suflen = suffix

(** Error-path conversation recovery for cancellation.
    Scans the trailing Assistant message(s) for tool_calls that have NO
    following Tool message with matching tool_call_id. Appends one synthetic
    Tool message per dangling call so the conversation is provider-replay
    valid (no orphaned tool_calls).

    [~dispatched]: tool_call ids that were dispatched to tool handlers before
    cancellation. When known, dangling calls that WERE dispatched get the
    "mid-execution" text; those that were NOT dispatched get the
    "not-dispatched" text. When unknown (e.g. loop-top cancel), all dangling
    calls get the "not-dispatched" text.

    This function is called ONLY on the Error path — the Ok-path egress
    wrap (v0.7.9 invariant) is untouched. *)
let recover_on_cancel (conv : conversation) ~(dispatched : string list) : conversation =
  let collected_ids = ref [] in
  let seen_tool_ids = Hashtbl.create 8 in
  List.iter (fun (msg : message) ->
    match msg.role with
    | Tool ->
      (match msg.tool_call_id with
       | Some tcid -> Hashtbl.replace seen_tool_ids tcid ()
       | None -> ())
    | Assistant ->
      (match msg.tool_calls with
       | Some calls ->
         List.iter (fun (tc : tool_call) ->
           if not (Hashtbl.mem seen_tool_ids tc.id) then
             collected_ids := tc.id :: !collected_ids
         ) calls
       | None -> ())
    | _ -> ()
  ) conv.messages;
  let dangling = List.rev !collected_ids in
  if dangling = [] then conv
  else
    let synth_msgs = List.map (fun tc_id ->
      let text =
        if List.mem tc_id dispatched then
          "[cancelled] Tool call aborted mid-execution \xe2\x80\x94 it may have partially completed; verify the effect (e.g. read the file) before retrying. The run was cancelled."
        else
          "[cancelled] Tool call aborted before dispatch \xe2\x80\x94 not executed. The run was cancelled."
      in
      { role = Tool;
        content_blocks = Message.content_of_string text;
        tool_calls = None;
        tool_call_id = Some tc_id;
        name = None;
        }
    ) dangling in
    { conv with messages = conv.messages @ synth_msgs }

let run_agent_inner ?(tool_mode : Types.tool_mode = `Auto)
    ?(runtime_id = "unknown") ?(steering = None) ?(followup = None)
    ?(tool_call_hooks = None) ?(quota = None) ?(parallel = false)
    ?(max_tool_result_chars = 100_000)
    ?(tool_result_preview_chars = 500)
    ?(on_progress = None) ?(on_tool_event = None) ?(on_chunk = None)
    ?(on_step_complete = None)
    ?(resume = false) ?(resume_iteration = 0) ?(resume_elapsed = 0.0)
    ?conversation ?agent_resolver ?(enable_handoff = false)
    ?(net : _ Eio.Net.t option)
    ?(budget_threshold : int option)
    ?(user_content : Types.content_block list = [])
    token agent user_message llm registry =
  let add_tool_result_message conv call result =
    add_tool_result_message ~max_chars:max_tool_result_chars conv call result
  in
  (* The event preview never exceeds what the store keeps. 0 disables it. *)
  let preview_limit =
    let n =
      if max_tool_result_chars > 0
      then min tool_result_preview_chars max_tool_result_chars
      else tool_result_preview_chars
    in
    max 0 n
  in
  (* PAR-k38 T3.1: resolve effective tool mode.
     - `Auto (default): consult [llm.supports_native_tools_fn].
       [Some true] or [None] → `Native (backwards compat: every provider
       PAR ships with today sends native tools, so None assumes native).
       [Some false] → `Synthesized.
     - `Native / `Synthesized / `Json_mode: used as-is (caller's explicit choice). *)
  let effective_mode : Types.tool_mode =
    match tool_mode with
    | `Auto ->
      (match llm.Types.supports_native_tools_fn with
       | Some f when not (f ()) -> `Synthesized
       | _ -> `Native)
    | explicit -> explicit
  in
  (* When effective_mode = `Synthesized, inject tool descriptors into the
     system prompt and parse synthesised JSON tool calls out of the model's
     text response. The provider receives an EMPTY tools list so it doesn't
     double-send native tools metadata the upstream endpoint may reject. *)
  let tools_for_provider =
    if effective_mode = `Synthesized then []
    else
      match budget_threshold with
      | None -> agent.tools
      | Some threshold ->
        let estimated = Tool_budget.estimate_tokens agent.tools in
        if estimated <= threshold then agent.tools
        else begin
          let registry_searchable = Tool_registry.searchable_descriptors registry in
          let tool_search_desc : Types.tool_descriptor = {
            name = "tool_search";
            description = "Search available tools by keyword. Returns matching tool descriptors and makes them available for invocation in this session.";
            input_schema = `Assoc [
              ("type", `String "object");
              ("properties", `Assoc [
                ("query", `Assoc [("type", `String "string"); ("description", `String "Search query (keywords)")]);
                ("category", `Assoc [("type", `String "string"); ("description", `String "Optional category filter")]);
              ]);
              ("required", `List [`String "query"]);
            ];
            output_schema = None;
            permission = Types.Allow;
            timeout = None;
            concurrency_limit = None;
            on_update = None;
            cache_control = None;
          } in
          let always_descs = List.filter (fun (d : Types.tool_descriptor) ->
            List.exists (fun (rd : Types.tool_descriptor) -> rd.name = d.name) registry_searchable |> not
          ) agent.tools in
          let floor_estimate = Tool_budget.estimate_tokens (tool_search_desc :: always_descs) in
          if floor_estimate > threshold then
            Logs.warn (fun m -> m
              "[engine] Always-layer tools alone (%d tokens) exceed budget threshold (%d); sending all anyway"
              floor_estimate threshold);
          tool_search_desc :: always_descs
        end
  in
  (match budget_threshold with
   | Some _threshold ->
     let estimate = Tool_budget.estimate_tokens agent.tools in
     let visible_count = List.length tools_for_provider in
     let deferred_count = max 0 (List.length agent.tools - visible_count) in
     (match Invoke_context.get_current () with
      | Some ctx ->
        Metrics.set_tool_schema_stats ctx.Invoke_context.metrics_accumulator
          ~estimate ~visible:visible_count ~deferred:deferred_count
      | None -> ())
   | None -> ());
  (* Long-output mode (plan §2.1.5): compute resolved policy/cap ONCE from
     effective_tools so skill overlay and provider-mode adjustments are
     accounted for. The Max_tokens branch below reads these locals instead
     of the raw agent fields. *)
  let resolved_on_max_tokens = resolve_on_max_tokens ~effective_tools:tools_for_provider agent in
  let resolved_max_continuation_chunks = resolve_max_continuation_chunks ~effective_tools:tools_for_provider agent in
  let synthesized_prompt_suffix =
    if effective_mode = `Synthesized && agent.tools <> [] then
      "\n\n" ^ Tool_prompt.descriptors_to_prompt_text agent.tools
    else ""
  in
  let sys_prompt_sp = match Template.effective_system_prompt agent ~runtime_id with
    | Ok sp -> sp
    | Error e ->
      let msg = match e with
        | Types.Invalid_input m -> m
        | Types.Internal m -> m
        | _ -> "render failed"
      in
      Logs.warn (fun m ->
        m "Template render failed, falling back to plain system_prompt: %s" msg);
      agent.system_prompt
  in
  let sys_prompt_text = (Types.prompt_text sys_prompt_sp) ^ synthesized_prompt_suffix
                        ^ Invoke_context.appendix_text () in
  let drain_into_conv conv queue =
    match queue with
    | None -> conv
    | Some q ->
      let msgs = Steering_queue.drain_all q in
      List.fold_left (fun c msg ->
        let usr = { role = User; content_blocks = Message.content_of_string msg; tool_calls = None;
                    tool_call_id = None; name = None } in
        { c with messages = c.messages @ [usr] }
      ) conv msgs
  in
  let log_message i msg =
    let role_str = match msg.role with
      | System -> "system" | User -> "user" | Assistant -> "assistant" | Tool -> "tool"
    in
    Logs.debug (fun m -> m "[engine]   msg[%d]: role=%s content=%s"
      i role_str
      (let c = Message.text_of_message msg in
       if c = "" then "<none>" else c))
  in
  let start_time = Unix.gettimeofday () -. resume_elapsed in
  let last_compress_iter = ref (-1_000_000) in
  let reactive_attempts = ref 0 in
  let warned_no_window = ref false in
  (* LOOP INVARIANT (root-cause fix for v0.7.8):
     conv passed around inside [loop] MUST NOT contain the final assistant
     message derived from the terminal response. Every Ok-bearing terminal
     branch returns (resp, conv_without_final_append); [run_agent]'s egress
     (single wrap below) does the one and only [add_assistant_message] for
     the terminal response. Mid-iteration appends (Tool_calls at L790,
     Continue sub-chunks at L1009) are NOT terminal — they feed the next
     LLM call's context and remain inside [loop].
     This eliminates the "remember-to-call-add_assistant_message" pattern
     that caused the original bug (Stop/Content_filter path forgot). *)
  (* Durable invoke checkpoint boundary (PAR-mrr): a step is one completed
     tool batch, after its results are folded into the conversation. Parallel
     batches report once — a crash inside one re-runs the same iteration, since
     the assistant turn was never persisted. [step_agent] is the agent that
     actually runs the batch: after a handoff it is the target, and recovery
     must re-enter as that agent, not as the one the caller named. *)
  let report_step conv step_agent iteration =
    match on_step_complete with
    | Some f -> f conv step_agent iteration
    | None -> ()
  in
  let terminal_agent = ref agent in
  let rec loop ~agent ~global_max conv iterations =
    terminal_agent := agent;
    let global_max = max global_max agent.max_iterations in
    let continue_loop conv =
      loop ~agent ~global_max (drain_into_conv conv steering) (iterations + 1)
    in
    let elapsed = Unix.gettimeofday () -. start_time in
    let max_time = Option.value agent.max_execution_time ~default:infinity in
    if elapsed > max_time then
      Result.Error ((Timeout : error_category), conv)
    else if iterations >= global_max then (
      match (agent.early_stopping_method : Types.early_stopping_method) with
      | Types.Force -> Result.Error ((Internal "Max iterations exceeded" : error_category), conv)
      | Types.Generate ->
        let conv' = add_user_feedback conv
          "Based on the work done so far, provide your best final answer." in
        (* v0.6.4: apply cache marks before final Generate call *)
        let conv' =
          match agent.cache_strategy with
          | Types.No_caching -> conv'
          | Types.With_cache_of ttl ->
            let candidates = build_breakpoint_candidates ~ttl ~tools:tools_for_provider ~conv:conv' in
            let plan = Cache_breakpoint.plan_breakpoints llm candidates in
            let fire_evt evt = match on_tool_event with Some pub -> pub evt | None -> () in
            List.iter (fun (bp, reason) ->
              fire_evt (Types.Cache_breakpoint_dropped {
                location = bp.Cache_breakpoint.location;
                reason;
              })
            ) plan.dropped;
            apply_breakpoints ~ttl plan.used conv'
        in
        (match run_llm_with_optional_streaming ~token llm agent.model tools_for_provider conv' on_chunk with
         | Ok resp ->
           (* Loop invariant: do not append — run_agent's egress wrap does it once. *)
           Ok (resp, conv')
         | Error (Cancelled _ as c) -> Result.Error (c, conv')
         | Error err when Option.is_some on_chunk -> Result.Error (err, conv)
         | Error _ -> Result.Error ((Internal "Max iterations exceeded" : error_category), conv))
    )
    else begin
      (* Cancel check — value semantics instead of raising Eio.Cancel.Cancelled.
         This ensures the Error path carries the conversation for recovery. *)
      if Cancellation.is_cancelled token then
        let recovered = recover_on_cancel conv ~dispatched:[] in
        Result.Error ((Cancelled (Option.value (Cancellation.reason token) ~default:User_cancelled) : error_category), recovered)
      else begin
      Eio.Fiber.yield ();
      (* PAR-p70: ratio-based auto-compression gate.
         - threshold=None means manual mode: apply strategy unconditionally (current behavior).
         - threshold=Some r means auto mode: apply strategy only when ratio crosses r AND cooldown elapsed.
         - When strategy=None and threshold fires, fall back to default Summarize. *)
      let conv =
        let tokens_before = Context_manager.estimate_tokens conv in
        let messages_before = List.length conv.messages in
        let should_fire, skip_reason =
          Context_manager.should_compress
            ~threshold:agent.context_compression_threshold
            ~cooldown:agent.compression_cooldown_messages
            ~llm ~model:agent.model ~conv
            ~iterations_since_last_compress:(iterations - !last_compress_iter)
            ~window_override:agent.context_window_override
        in
        let fire_evt evt = match on_tool_event with Some pub -> pub evt | None -> () in
        (match skip_reason with
         | Some `No_window_size when not !warned_no_window ->
           warned_no_window := true;
           Logs.warn (fun m -> m
             "[engine] context window unknown for model %s; proactive \
              compression disabled. Declare model_config.context_window, set \
              agent.context_window_override, or provide \
              llm_service.context_window_fn."
             agent.model.model_name)
         | _ -> ());
        (match skip_reason with
         | Some `No_window_size when agent.context_strategy <> None ->
           (* An explicit strategy is applied below even without a window;
              emitting "skipped" here would contradict "compressed". *)
           ()
         | Some r -> fire_evt (Context_compression_skipped { reason = r })
         | None -> ());
        let apply_explicit_strategy ?(fire_on_noop = false) strategy =
          let compress_start = Unix.gettimeofday () in
          (match Context_manager.apply_strategy ~default_model:agent.model strategy conv (Some llm) ~on_event:on_tool_event with
           | Ok conv' ->
             let tokens_after = Context_manager.estimate_tokens conv' in
             let messages_after = List.length conv'.messages in
             if not fire_on_noop
                && tokens_after = tokens_before
                && messages_after = messages_before then
               conv
             else begin
               let elapsed_ms =
                 int_of_float ((Unix.gettimeofday () -. compress_start) *. 1000.0)
               in
               fire_evt (Context_compressed {
                 trigger = Option.value agent.context_compression_threshold ~default:0.0;
                 tokens_before;
                 tokens_after;
                 messages_before;
                 messages_after;
                 strategy_used = strategy;
                 elapsed_ms;
               });
               last_compress_iter := iterations;
               conv'
             end
           | Error (Quota_exceeded rejection) ->
             raise (Compression_quota_exceeded (rejection, conv))
           | Error _ -> conv)
        in
        match agent.context_strategy, agent.context_compression_threshold, should_fire with
        | None, None, _ -> conv
        | None, Some _, false -> conv
        | None, Some _, true ->
          let resolved_window =
            Context_manager.resolve_context_window
              ~llm ~model:agent.model ~user_override:agent.context_window_override
          in
          let budget = max 8000 (resolved_window / 8) in
          let compress_start = Unix.gettimeofday () in
          (match Context_manager.apply_default_summarize
             ~llm ~model:agent.model ~window:resolved_window ~on_event:on_tool_event conv with
           | Ok conv' ->
             let elapsed_ms =
               int_of_float ((Unix.gettimeofday () -. compress_start) *. 1000.0)
             in
             fire_evt (Context_compressed {
               trigger = Option.value agent.context_compression_threshold ~default:0.8;
               tokens_before;
               tokens_after = Context_manager.estimate_tokens conv';
               messages_before;
               messages_after = List.length conv'.messages;
               strategy_used = Summarize { max_tokens = budget; summary_model = Some agent.model };
               elapsed_ms;
             });
             last_compress_iter := iterations;
             conv'
           | Error (Quota_exceeded rejection) ->
             raise (Compression_quota_exceeded (rejection, conv))
           | Error _ -> conv)
        | Some strategy, None, _ ->
          (* manual mode: apply unconditionally (preserves pre-p70 behavior) *)
          apply_explicit_strategy strategy
        | Some strategy, Some _, false ->
          (match skip_reason with
           | Some `No_window_size ->
             (* An explicit strategy is a user decision.  A missing window must
                not silently disable Sliding_window/Truncate_oldest, which do
                not need one.  Respect the cooldown so a summarizer is not
                called on every iteration. *)
             let cooldown_ok = match agent.compression_cooldown_messages with
               | Some cd -> iterations - !last_compress_iter >= cd
               | None -> true
             in
             if cooldown_ok then apply_explicit_strategy strategy else conv
           | _ -> conv)
        | Some strategy, Some _, true ->
          apply_explicit_strategy ~fire_on_noop:true strategy
      in
      let conv = apply_before_llm agent.middleware conv (fun c -> c) in
      let conv = Conversation_repair.normalize_arguments conv in
      (* v0.6.4 prompt caching: plan breakpoints and apply cache_control markers *)
      let conv =
        match agent.cache_strategy with
        | Types.No_caching -> conv
        | Types.With_cache_of ttl ->
          let candidates = build_breakpoint_candidates
            ~ttl ~tools:tools_for_provider ~conv in
          let plan = Cache_breakpoint.plan_breakpoints llm candidates in
          let fire_evt evt = match on_tool_event with Some pub -> pub evt | None -> () in
          List.iter (fun (bp, reason) ->
            fire_evt (Types.Cache_breakpoint_dropped {
              location = bp.Cache_breakpoint.location;
              reason;
            })
          ) plan.dropped;
          apply_breakpoints ~ttl plan.used conv
      in
      Logs.info (fun m -> m "[engine] LLM call iter=%d: %d messages, agent=%s model=%s"
        iterations (List.length conv.messages) agent.id agent.model.model_name);
      List.iteri log_message conv.messages;
      let llm_task_id = Task_id.create () in
      let fire_llm evt = match on_tool_event with
        | Some pub -> pub evt
        | None -> ()
      in
      fire_llm (Llm_request_sent { task_id = llm_task_id; model = agent.model.model_name });
      (* Limit replay to the current model request. Prior tool results are
         already in conv; once a callback has seen a delta we cannot undo it. *)
      let delivered = ref false in
      let request_callback = Option.map (fun send chunk ->
        delivered := true;
        send chunk) on_chunk in
      match run_llm_with_optional_streaming ~token llm agent.model tools_for_provider conv request_callback with
      | Result.Error (Cancelled _ as err) -> Result.Error (err, conv)
      | Result.Error err when !delivered -> Result.Error (err, conv)
      | Result.Error err ->
        (match classify_engine_error err with
         | `Context_length_exceeded ->
            incr reactive_attempts;
            if !reactive_attempts > 2 then
              Result.Error ((Internal "Context length exceeded after compression attempts" : error_category), conv)
            else begin
              Logs.warn (fun m -> m "[engine] Context length exceeded (reactive attempt %d/2), applying context strategy" !reactive_attempts);
              let conv = match agent.context_strategy with
                | Some strategy ->
                  (match Context_manager.apply_strategy ~default_model:agent.model strategy conv (Some llm) ~on_event:on_tool_event with
                   | Ok conv' -> conv'
                   | Error (Quota_exceeded rejection) ->
                     raise (Compression_quota_exceeded (rejection, conv))
                   | Error _ -> conv)
                | None when agent.context_compression_threshold <> None ->
                  let resolved_w =
                    Context_manager.resolve_context_window
                      ~llm ~model:agent.model ~user_override:agent.context_window_override
                  in
                  (match Context_manager.apply_default_summarize
                     ~llm ~model:agent.model ~window:resolved_w ~on_event:on_tool_event conv with
                   | Ok conv' -> conv'
                   | Error (Quota_exceeded rejection) ->
                     raise (Compression_quota_exceeded (rejection, conv))
                   | Error _ -> conv)
                | None ->
                  Context_manager.truncate_conversation ~keep_system:true ~min_messages:2
                    ~max_tokens:8000 conv
              in
              last_compress_iter := iterations;
              continue_loop conv
            end
          | `Other err_classified ->
           let err_classified : error_category = err_classified in
           let action = apply_on_error agent.middleware conv err_classified
             (fun e -> Error { category = e; message = "LLM error"; retryable = false; metadata = [] })
           in
           (match action with
            | Error { retryable = true; _ } -> continue_loop conv
            | Handoff _ -> Result.Error ((Internal "Handoff reached retry path" : error_category), conv)
            | _ -> Result.Error (err_classified, conv)))
        | Ok resp ->
        reactive_attempts := 0;
        fire_llm (Llm_response_received { task_id = llm_task_id; usage = resp.usage });
        let resp = apply_after_llm agent.middleware resp (fun r -> r) in
        (* PAR-k38 T3.1: in Synthesized mode, extract tool calls from the
           model's text response when the provider didn't return native ones. *)
        let resp =
          if effective_mode = `Synthesized then
            match resp.tool_calls with
            | Some calls when calls <> [] -> resp
            | _ ->
              let text = match resp.text with Some t -> t | None -> "" in
              let parsed = Tool_prompt.parse_tool_calls_from_text text in
              if parsed <> [] then
                { resp with tool_calls = Some parsed;
                            finish_reason = (match resp.finish_reason with
                                             | Stop -> Tool_calls | fr -> fr) }
              else resp
          else resp
        in
        Logs.info (fun m -> m "[engine] LLM response iter=%d: finish=%s text_len=%d tool_calls=%s"
          iterations
          (match resp.finish_reason with Stop -> "stop" | Tool_calls -> "tool_calls"
           | Max_tokens -> "max_tokens" | Content_filter -> "content_filter")
          (match resp.text with Some t -> String.length t | None -> 0)
          (match resp.tool_calls with Some tcs -> string_of_int (List.length tcs) | None -> "none"));
        match resp.tool_calls with
        | Some calls when calls <> [] && agent.tools <> [] ->
          let conv = add_assistant_message conv resp in
          (* 3-phase execution: preflight (serial) → execute → finalize (serial).
             When parallel_tool_execution is enabled, tools in a batch run via
             Eio.Fiber.fork_promise. One tool failure does NOT cancel others.
             With current sequential implementation, behavior is identical but
             slower. The parallel path requires a per-batch Eio.Switch which
             is set up by the runtime on invoke. *)
          (* Acquire/track per-tool semaphore to enforce max_concurrent_tasks quota.
             When parallel=true, the outer forking gives every tool a chance to run
             concurrently; the semaphore caps how many can be in-flight at once. *)
          let invoke_one (call : tool_call) : (tool_call * handler_result) =
            if Cancellation.is_cancelled token then
              (call, Error {
                category = Cancelled (Option.value (Cancellation.reason token) ~default:User_cancelled);
                message = "[cancelled] Tool call aborted before dispatch \xe2\x80\x94 not executed. The run was cancelled.";
                retryable = false;
                metadata = [("code", `String "aborted_before_dispatch")];
              })
            else begin
            let event_task_id = Task_id.create () in
            let event_tool_name = call.name in
            let fire evt = match on_tool_event with
              | Some pub -> pub evt
              | None -> ()
            in
            try
              fire (Tool_invoked { task_id = event_task_id; tool_name = event_tool_name;
                                   tool_call_id = Some call.id });
              let start_t = Unix.gettimeofday () in
              let hook_result = (match tool_call_hooks with
                | Some hooks ->
                  let ctx = { Hook.tool_name = call.name;
                              tool_call_id = call.id;
                              input = call.arguments;
                              has_ui = false } in
                  Hook.run_chain hooks ctx
                | None -> Hook.Final_allow) in
              let invoke_allow original_input =
                let resolved_desc =
                  match find_tool agent call.name with
                  | Some _ as d -> d
                  | None ->
                    match Invoke_context.get_current () with
                    | Some ctx ->
                      List.find_opt (fun (d : Types.tool_descriptor) ->
                        d.name = call.name) !(ctx.Invoke_context.promoted_tools)
                    | None -> None
                in
                match resolved_desc with
                | None -> (call, Error {
                    category = Types.Invalid_input (Printf.sprintf "Tool not found: %s" call.name);
                    message = "Tool not found";
                    retryable = false;
                    metadata = []; })
                | Some descriptor -> (match Tool_registry.resolve registry call.name with
                    | None -> (call, Error {
                        category = Types.Internal (Printf.sprintf "Tool handler not registered: %s" call.name);
                        message = "Handler not registered";
                        retryable = false;
                        metadata = []; })
                    | Some handler -> (call, execute_tool token descriptor handler original_input agent.middleware on_progress ~tool_call_id:call.id ~tool_timeout:agent.tool_timeout))
              in
              let invoke_with_quota body =
                match quota with
                | Some sem ->
                  Eio.Semaphore.acquire sem;
                  Fun.protect body ~finally:(fun () -> Eio.Semaphore.release sem)
                | None -> body ()
              in
              let result = match hook_result with
                | Hook.Final_block reason -> (call, Error {
                    category = Types.Permission_denied (Printf.sprintf "tool '%s'" call.name);
                    message = Printf.sprintf "Blocked by hook: %s" reason;
                    retryable = false;
                    metadata = []; })
                | Hook.Final_modify modified_input ->
                  invoke_with_quota (fun () -> invoke_allow modified_input)
                | Hook.Final_allow ->
                  invoke_with_quota (fun () -> invoke_allow call.arguments) in
              let duration_ms = (Unix.gettimeofday () -. start_t) *. 1000.0 in
              (match result with
               | _, Success output ->
                 let preview =
                   if preview_limit <= 0 then None
                   else
                     let s = Yojson.Safe.to_string output in
                     if String.length s > preview_limit then
                       Some (String.sub s 0 preview_limit ^
                             Printf.sprintf "... (%d bytes total)" (String.length s))
                     else Some s
                 in
                 fire (Tool_completed { task_id = event_task_id;
                                        tool_name = event_tool_name;
                                        duration_ms;
                                        result_preview = preview;
                                        tool_call_id = Some call.id })
               | _, Success_content _ ->
                 (* Rich content has no JSON payload to preview. *)
                 fire (Tool_completed { task_id = event_task_id;
                                        tool_name = event_tool_name;
                                        duration_ms;
                                        result_preview = None;
                                        tool_call_id = Some call.id })
               | _, Error { category; _ } ->
                 fire (Tool_failed { task_id = event_task_id;
                                     tool_name = event_tool_name;
                                     error = category })
               | _, Handoff _ ->
                 fire (Tool_completed { task_id = event_task_id;
                                        tool_name = event_tool_name;
                                        duration_ms;
                                        result_preview = None;
                                        tool_call_id = Some call.id })
               | _, Approval_required _ ->
                 fire (Tool_completed { task_id = event_task_id;
                                        tool_name = event_tool_name;
                                        duration_ms;
                                        result_preview = None;
                                        tool_call_id = Some call.id }));
              result
            with
            | Eio.Cancel.Cancelled _ as ex -> raise ex
            | exn ->
              Logs.warn (fun m -> m "[engine] invoke_one crashed for tool %s (id=%s): %s"
                            call.name call.id (Printexc.to_string exn));
              let error_category = Internal (Printf.sprintf "tool invocation crashed: %s"
                                             (Printexc.to_string exn)) in
              fire (Tool_failed { task_id = event_task_id;
                                  tool_name = event_tool_name;
                                  error = error_category });
              (call, Error {
                 category = error_category;
                 message = Printf.sprintf "Tool '%s' invocation crashed: %s" call.name (Printexc.to_string exn);
                 retryable = false;
                 metadata = [];
               })
            end in
          let results : (tool_call * handler_result) list =
            if parallel then
              Eio.Switch.run @@ fun batch_sw ->
              let promises = List.map (fun (call : tool_call) ->
                Eio.Fiber.fork_promise ~sw:batch_sw
                  (fun () -> invoke_one call)
              ) calls in
              List.map Eio.Promise.await_exn promises
            else
              List.map invoke_one calls
          in
          let (non_special, handoffs, approvals) =
            List.fold_right
              (fun (call, r) (ns, hf, ap) ->
                 match r with
                 | Handoff _ -> (ns, (call, r) :: hf, ap)
                 | Approval_required _ -> (ns, hf, (call, r) :: ap)
                 | _ -> ((call, r) :: ns, hf, ap))
              results ([], [], []) in
          let conv = List.fold_left (fun conv (c, r) ->
            add_tool_result_message conv c r) conv non_special in
          let execute_handoff (call : tool_call) target_agent_id carry_context task =
            let resolver = match agent_resolver with
              | Some r -> r
              | None -> (fun _ -> None)
            in
            let handoff_error reason =
              let conv = add_tool_result_message conv call (Error {
                category = Invalid_input reason;
                message = reason;
                retryable = false;
                metadata = [];
              }) in
              Result.Error (Invalid_input reason, conv)
            in
            match resolver target_agent_id with
            | None ->
              handoff_error (Printf.sprintf "Handoff target not found: %s" target_agent_id)
            | Some target_agent ->
              (match on_tool_event with
               | Some pub ->
                 let task_id = match Task_id.of_string call.id with
                   | Ok tid -> tid
                   | Error _ -> Task_id.create ()
                 in
                 pub (Agent_handoff {
                   from_agent = agent.id;
                   to_agent = target_agent_id;
                   task_id;
                 })
               | None -> ());
              let target_sys_prompt =
                let sp = match Template.effective_system_prompt target_agent ~runtime_id with
                  | Ok sp -> sp
                  | Error _ -> target_agent.system_prompt
                in
                Types.prompt_text sp ^ Invoke_context.appendix_text ()
              in
              (match carry_context with
               | true ->
                 (* A handoff is a control-flow tool call, but it still needs a
                    result before the target agent sees the conversation. *)
                 let conv = add_tool_result_message conv call
                     (Handoff { target_agent_id; carry_context; task }) in
                 let non_sys = List.filter
                   (fun (m : message) -> m.role <> System) conv.messages in
                 let sys_msg = {
                   role = System; content_blocks = Message.content_of_string target_sys_prompt;
                   tool_calls = None; tool_call_id = None; name = None
                 } in
                 let new_conv = { conv with messages = sys_msg :: non_sys } in
                 let new_conv = drain_into_conv new_conv steering in
                 report_step new_conv target_agent (iterations + 1);
                 Quota.with_agent
                   ~agent_id:target_agent.id
                   target_agent.resource_quota
                   (fun () ->
                     loop ~agent:target_agent ~global_max new_conv
                       (iterations + 1))
               | false ->
                 (match task with
                  | Some t ->
                    let sys_msg = {
                      role = System; content_blocks = Message.content_of_string target_sys_prompt;
                      tool_calls = None; tool_call_id = None; name = None
                    } in
                    let user_msg = {
                      role = User; content_blocks = Message.content_of_string t;
                      tool_calls = None; tool_call_id = None; name = None
                    } in
                    let new_conv = { messages = [sys_msg; user_msg]; metadata = [] } in
                    report_step new_conv target_agent (iterations + 1);
                    Quota.with_agent
                      ~agent_id:target_agent.id
                      target_agent.resource_quota
                      (fun () ->
                        loop ~agent:target_agent ~global_max new_conv
                          (iterations + 1))
                  | None ->
                    handoff_error "Handoff with carry_context=false requires a task"))
          in
          let execute_approval (call : tool_call) (ar : handler_result) =
            let fire evt = match on_tool_event with
              | Some pub -> pub evt
              | None -> ()
            in
            let continue_after_approval conv =
              report_step conv agent (iterations + 1);
              continue_loop conv
            in
            match ar with
            | Approval_required
              { tool_name; tool_input; prompt; timeout; allowed_roles } ->
              (* SECURITY: agent returned Approval_required but no handler
                 configured. Never execute the tool — abort with Internal
                 error so the failure is visible to the caller. *)
              (match agent.approval_handler with
               | None ->
                 fire (Approval_handler_missing {
                   agent_id = agent.id;
                   tool_name;
                 });
                 let conv = add_tool_result_message conv call (Error {
                   category = Internal (Printf.sprintf
                     "Approval_handler_missing for agent %s on tool %s"
                     agent.id tool_name);
                   message = "Approval handler missing";
                   retryable = false;
                   metadata = [];
                 }) in
                 Result.Error (Internal (Printf.sprintf
                   "Approval_handler_missing for agent %s on tool %s"
                   agent.id tool_name), conv)
               | Some handler ->
                 let ctx : approval_context = {
                   agent_id = agent.id;
                   tool_name;
                   tool_input;
                   conversation = conv;
                   pending_action = `Assoc [
                     ("tool_call_id", `String call.id);
                     ("tool_name", `String call.name);
                     ("tool_input", tool_input);
                     ("prompt", `String prompt);
                   ];
                   metadata = [];
                 } in
                 (match handler with
                  | Sync_local f ->
                    let approver = "sync_local" in
                    (match f ctx with
                     | Approved ->
                       fire (Approval_granted { approver });
                       let synth = Success (`Assoc [
                         ("status", `String "approved");
                         ("message", `String (Printf.sprintf
                           "approval granted for %s" tool_name));
                       ]) in
                       let conv = add_tool_result_message conv call synth in
                       continue_after_approval conv
                     | Rejected { reason } ->
                       fire (Approval_rejected { reason; approver });
                       let synth = (Error {
                         category = Permission_denied "approval rejected";
                         message = reason;
                         retryable = false;
                         metadata = [];
                       } : handler_result) in
                       let conv = add_tool_result_message conv call synth in
                       continue_after_approval conv
                     | Modified { new_input } ->
                       fire (Approval_modified { new_input; approver });
                       let modified_call = { call with arguments = new_input } in
                       let (_, result) = invoke_one modified_call in
                       let conv = add_tool_result_message conv modified_call result in
                       continue_after_approval conv
                     | Escalated { target } ->
                       fire (Approval_escalated { target; approver });
                       execute_handoff call target true None
                     | Timeout ->
                       fire Approval_timeout;
                       let synth = (Error {
                         category = (Timeout : error_category);
                         message = "approval timed out";
                         retryable = false;
                         metadata = [];
                       } : handler_result) in
                       let conv = add_tool_result_message conv call synth in
                       continue_after_approval conv)
                   | Async_callback _ ->
                     let pending_payload = `Assoc [
                       ("tool_call_id", `String call.id);
                       ("tool_name", `String tool_name);
                       ("tool_input", tool_input);
                       ("prompt", `String prompt);
                       ("allowed_roles",
                        `List (List.map (fun r -> `String r) allowed_roles));
                     ] in
                     let timeout_secs = Option.value timeout
                       ~default:Approval.default_timeout in
                     let expires_at = Unix.gettimeofday () +. timeout_secs in
                     raise (Approval_pending {
                       run_id = runtime_id;
                       agent_id = agent.id;
                       tool_name;
                       tool_input;
                       conv_snapshot = conv;
                       pending_payload;
                       expires_at;
                     })
                   | Webhook { url; secret; timeout_sec } ->
                     (match net with
                      | None ->
                        let pending_payload = `Assoc [
                          ("tool_call_id", `String call.id);
                          ("tool_name", `String tool_name);
                          ("tool_input", tool_input);
                          ("prompt", `String prompt);
                          ("allowed_roles",
                           `List (List.map (fun r -> `String r) allowed_roles));
                        ] in
                        let timeout_secs = Option.value timeout
                          ~default:Approval.default_timeout in
                        let expires_at = Unix.gettimeofday () +. timeout_secs in
                        raise (Approval_pending {
                          run_id = runtime_id;
                          agent_id = agent.id;
                          tool_name;
                          tool_input;
                          conv_snapshot = conv;
                          pending_payload;
                          expires_at;
                        })
                      | Some net ->
                        let approver = "webhook" in
                        let outcome = Webhook.send_webhook_approval
                          ~net ~url ~secret ~timeout_sec ~ctx in
                        (match outcome with
                         | Approval.Approved ->
                           fire (Approval_granted { approver });
                           let synth = Success (`Assoc [
                             ("status", `String "approved");
                             ("message", `String (Printf.sprintf
                               "approval granted for %s" tool_name));
                           ]) in
                           let conv = add_tool_result_message conv call synth in
                           continue_after_approval conv
                         | Approval.Rejected { reason } ->
                           fire (Approval_rejected { reason; approver });
                           let synth = (Error {
                             category = Permission_denied "approval rejected";
                             message = reason;
                             retryable = false;
                             metadata = [];
                           } : handler_result) in
                           let conv = add_tool_result_message conv call synth in
                           continue_after_approval conv
                         | Approval.Modified { new_input } ->
                           fire (Approval_modified { new_input; approver });
                           let modified_call = { call with arguments = new_input } in
                           let (_, result) = invoke_one modified_call in
                           let conv = add_tool_result_message conv modified_call result in
                           continue_after_approval conv
                         | Approval.Escalated { target } ->
                           fire (Approval_escalated { target; approver });
                           execute_handoff call target true None
                         | Approval.Timeout ->
                           fire Approval_timeout;
                           let synth = (Error {
                             category = (Timeout : error_category);
                             message = "webhook approval timed out";
                             retryable = false;
                             metadata = [];
                           } : handler_result) in
                           let conv = add_tool_result_message conv call synth in
                           continue_after_approval conv))))
            | _ ->
              Result.Error (Internal
                "execute_approval: non-Approval_required input", conv)
          in
          let synthetic_error conv (call, _) reason =
            add_tool_result_message conv call (Error {
              category = Invalid_input reason;
              message = reason;
              retryable = false;
              metadata = [];
            })
          in
          (match handoffs with
           | [] ->
             (match approvals with
              | [] ->
                report_step conv agent (iterations + 1);
                continue_loop conv
              | [(call, (Approval_required _ as ar))] ->
                execute_approval call ar
              | [_] as one ->
                let conv = List.fold_left (fun c item ->
                  synthetic_error c item "Non-Approval_required result in approvals partition") conv one in
                Result.Error (Internal
                  "Non-Approval_required result in approvals partition", conv)
              | many ->
                let conv = List.fold_left (fun c item ->
                  synthetic_error c item "Multiple approvals in one tool batch are not supported") conv many in
                Result.Error (Invalid_input
                  "Multiple approvals in one tool batch not supported in v0.8.0", conv))
           | [(call, Handoff { target_agent_id; carry_context; task })] ->
             if not enable_handoff then
               let conv = synthetic_error conv (call, Success `Null)
                 "Tool returned Handoff but enable_handoff=false" in
               Result.Error (Invalid_input
                 "Tool returned Handoff but enable_handoff=false", conv)
             else
               (match approvals with
               | [] ->
                 execute_handoff call target_agent_id carry_context task
               | many ->
                 let conv = synthetic_error conv (call, Success `Null)
                   "Cannot mix Handoff and Approval_required in same batch" in
                 let conv = List.fold_left (fun c item ->
                   synthetic_error c item "Cannot mix Handoff and Approval_required in same batch") conv many in
                 Result.Error (Invalid_input
                   "Cannot mix Handoff and Approval_required in same batch", conv))
           | one ->
             let reason =
               match one with
               | [_] -> "Non-Handoff result in handoffs partition"
               | _ -> "Multiple handoffs in one tool batch"
             in
             let conv = List.fold_left (fun c item -> synthetic_error c item reason) conv one in
             let err =
               match one with
               | [_] -> Internal reason
               | _ -> Invalid_input reason
             in
             Result.Error (err, conv))
        | _ ->
          match resp.finish_reason with
          | Max_tokens ->
            let has_content = match resp.text with
              | Some t when String.length (String.trim t) > 0 -> true
              | _ -> false
            in
            fire_llm (Llm_response_truncated {
              task_id = llm_task_id; model = agent.model.model_name;
              finish_reason = Max_tokens });
            (match (resolved_on_max_tokens : Types.on_max_tokens_behavior) with
             | Types.Return_partial ->
               if has_content then begin
                 (* Loop invariant: do not append — run_agent's egress wrap does it once. *)
                 let conv = drain_into_conv conv followup in
                 Ok (resp, conv)
               end else
                 if iterations + 1 >= global_max then Result.Error (Internal "Max iterations exceeded", conv)
                 else continue_loop conv
             | (Types.Retry : Types.on_max_tokens_behavior) ->
               (* Loop invariant: do not append the truncated partial here —
                  if the next iteration succeeds, that response gets appended
                  by the egress wrap. If next iteration also fails, the error
                  path discards conv anyway. *)
               let conv = drain_into_conv conv followup in
               if iterations + 1 >= global_max then Result.Error (Internal "Max iterations exceeded with truncated output", conv)
               else continue_loop conv
             | Types.Continue when not has_content ->
               if iterations + 1 >= global_max then Result.Error (Internal "Max iterations exceeded", conv)
               else continue_loop conv
              | Types.Continue ->
                let before_continuation = conv in
                (* Temporary mid-iteration append — feeds initial chunk into the
                   continue_chunks sub-loop's LLM context. This message (plus all
                   user_feedback and chunk_assistant messages added inside
                   continue_chunks) is collapsed into a single combined_msg by
                   the compact below before returning. See compact at line ~1048. *)
                let conv = add_assistant_message conv resp in
                let pre_continue_len = List.length conv.messages in
                (* Branch 6 normalize (root-cause fix for v0.7.8): on termination,
                   collapse the entire continue-session trail (initial resp above + user
                   feedbacks + intermediate chunk responses) into a single combined
                   Assistant message. This (a) keeps the loop invariant by treating the
                   combined message as the terminal response, and (b) fixes a pre-existing
                   latent bug where final_resp.text (combined) disagreed with
                   final_conv.messages' last entry (last chunk only). *)
                let initial_text = Option.value resp.text ~default:"" in
                (* R1 mitigation (plan §2.5): wall-clock sub-cap on the Continue
                   sub-loop, set to 50% of max_execution_time. Guards against
                   runaway models that always emit >500 chars per chunk and
                   would otherwise slip past the diminishing-returns guard. *)
                let continue_start = Unix.gettimeofday () in
                let sub_cap = (Option.value agent.max_execution_time ~default:infinity) *. 0.5 in
                let rec continue_chunks ~start ~cap conv accumulated chunks =
                  if chunks >= resolved_max_continuation_chunks ||
                     Unix.gettimeofday () -. start > cap then
                    Ok ({ resp with text = Some accumulated; finish_reason = Max_tokens }, conv)
                  else
                    let conv = add_user_feedback conv
                      "Continue from where your previous response stopped. Do not repeat previous content." in
                    (match run_llm_with_optional_streaming ~token llm agent.model tools_for_provider conv on_chunk with
                     | Error (Cancelled _ as err) -> Result.Error (err, before_continuation)
                     | Error err when Option.is_some on_chunk ->
                       (* Neither a partial answer nor the synthetic continue
                          prompt belongs in the recoverable conversation. *)
                       Result.Error (err, before_continuation)
                     | Error _ ->
                       Ok ({ resp with text = Some accumulated; finish_reason = Max_tokens }, conv)
                     | Ok cont_resp ->
                       let new_text = Option.value cont_resp.text ~default:"" in
                       let conv = add_assistant_message conv cont_resp in
                       let combined = accumulated ^ new_text in
                       (match cont_resp.finish_reason with
                        | Stop | Content_filter ->
                          Ok ({ cont_resp with text = Some combined; finish_reason = Stop }, conv)
                        | _ ->
                          if String.length (String.trim new_text) < 500 then
                            Ok ({ cont_resp with text = Some combined; finish_reason = Max_tokens }, conv)
                          else
                            continue_chunks ~start ~cap conv combined (chunks + 1)))
                in
                let ( let* ) = Result.bind in
                let* final_resp, final_conv =
                  continue_chunks ~start:continue_start ~cap:sub_cap conv initial_text 1 in
                (* Compact: replace [initial_resp; user_feedback_1; cont_resp_1; ...; user_feedback_N; cont_resp_N]
                   (everything from index pre_continue_len - 1 onwards) with a single combined Assistant message.
                   The combined message's text equals final_resp.text, so the egress wrap's
                   idempotency check will detect it and skip the redundant append. *)
                let combined_text = Option.value final_resp.text ~default:"" in
                let pre_msgs =
                  List.filteri (fun i _ -> i < pre_continue_len - 1) final_conv.messages in
                let combined_msg =
                  { role = Assistant;
                    content_blocks = (if combined_text = "" then []
                                      else [Text_block { text = combined_text; cache_control = None }]);
                    tool_calls = None; tool_call_id = None; name = None } in
                let final_conv = { final_conv with messages = pre_msgs @ [combined_msg] } in
                let final_conv = drain_into_conv final_conv followup in
                Ok (final_resp, final_conv)
             )
          | _ ->
            let conv = drain_into_conv conv followup in
            if Steering_queue.has_items (Option.value followup ~default:(Steering_queue.create ())) then
              continue_loop conv
            else
               Ok (resp, conv)
     end
     end
   in
  let conv = match conversation with
    | Some existing when resume ->
      (* Recovery continues from the checkpoint verbatim: the system prompt and
         any invoke appendix are already materialized in it, so re-applying
         them would drift from what the interrupted run actually saw. *)
      existing
    | Some existing ->
      Logs.info (fun m -> m "[engine] Resuming conversation: %d existing messages, appending user message (%d chars)"
        (List.length existing.messages) (String.length user_message));
      let current_appendix = Invoke_context.appendix_text () in
      let stored_appendix_text =
        match List.assoc_opt Invoke_context.appendix_metadata_key existing.metadata with
        | Some (`String ap) when ap <> "" -> Some ap
        | _ -> None
      in
      let bare_messages =
        match stored_appendix_text with
        | Some ap ->
          List.map (fun (m : message) ->
            if m.role = System then
              let text = Message.text_of_message m in
              let stripped =
                if ends_with text ap then
                  String.sub text 0 (String.length text - String.length ap)
                else text
              in
              { m with content_blocks = Message.content_of_string stripped }
            else m
          ) existing.messages
        | None -> existing.messages
      in
      let messages =
        if current_appendix = "" then bare_messages
        else
          List.map (fun (m : message) ->
            if m.role = System then
              let text = Message.text_of_message m ^ current_appendix in
              { m with content_blocks = Message.content_of_string text }
            else m
          ) bare_messages
      in
      let updated_metadata =
        let key = Invoke_context.appendix_metadata_key in
        (key, `String current_appendix) ::
        (List.filter (fun (k, _) -> k <> key) existing.metadata)
      in
      let usr = { role = User; content_blocks = (if user_content = [] then Message.content_of_string user_message else user_content); tool_calls = None;
                  tool_call_id = None; name = None } in
      { messages = messages @ [ usr ]; metadata = updated_metadata }
    | None ->
      Logs.info (fun m -> m "[engine] New conversation: system_prompt=%d chars, user_message=%d chars"
        (String.length sys_prompt_text) (String.length user_message));
      make_conversation sys_prompt_text user_message ~user_content
  in
  (* Heal conversations written before tool arguments were validated (or by a
     caller that built them by hand): non-object arguments become {} before
     they can reach a provider.  Pairing is validated separately at request
     time so corruption is reported instead of silently rewritten. *)
  let conv = Conversation_repair.normalize_arguments conv in
  (* EGRESS WRAP (root-cause fix for v0.7.8): single point of authority for
     materializing the terminal assistant message into the returned conversation.
     The loop's contract is "conv does NOT contain the terminal response"; this
     wrap is the only place that appends it. A new terminal branch added to
     [loop] cannot cause the original bug (missing assistant message) because
     the maintainer writes `Ok (resp, conv)` and gets the append for free —
     no explicit `add_assistant_message` call required.

     SCOPE OF THE IDEMPOTENCY CHECK BELOW: it is narrowly scoped to the
     Branch 6 Continue compact case, where the loop legitimately puts the
     combined message into conv before returning. The check compares role +
     text + tool_calls + tool_call_id to detect that case and skip the
     redundant append. It is NOT a general violation detector — two failure
     modes remain by design:
       (a) Silent DUPLICATE: a future maintainer appends an Assistant with
           DIFFERENT text inside `loop` → wrap cannot detect, produces two
           trailing Assistants.
       (b) Silent SKIP: in Handoff carry_context=true, the source agent's
           mid-iteration tool_calls Assistant message survives in carried
           context. If the target agent returns an empty terminal Stop
           (text=None), a naive role-only check would false-match on
           text_of_message="" and skip the target's terminal append.
     The (b) case is closed by also requiring `tool_calls = None` and
     `tool_call_id = None` — only "terminal-shaped" Assistant messages can
     trigger the skip. Case (a) is enforced by code review + the structural
     default (`Ok (resp, conv)` gets the append for free). *)
  (* Iteration zero is a checkpoint too: a crash before the first tool batch
     would otherwise leave a run with nothing to resume from. Recovery skips
     this write, because the row it loaded is already the same state. *)
  if not resume then report_step conv agent 0;
  match loop ~agent ~global_max:0 conv resume_iteration with
  | Result.Error e -> Result.Error e
  | Result.Ok (resp, conv_pre) ->
     let needs_append =
       match List.rev conv_pre.messages with
       | { role = Assistant; tool_calls = None; tool_call_id = None; _ } as last :: _ ->
         (* Only "terminal-shaped" Assistant messages (no tool_calls, no
            tool_call_id) can match here. Without the tool_calls/tool_call_id
            filter, a mid-iteration tool_calls-bearing Assistant (e.g. the
            source agent's handoff tool_call message surviving in carried
            context) would false-match on empty-text collision: its
            content_blocks=[] yields text_of_message="" which equals
            Option.value resp.text ~default:"" when resp.text is None or "".
            That false-match would silently skip the terminal append. *)
         let last_text = Message.text_of_message last in
         let resp_text = Option.value resp.text ~default:"" in
         not (last_text = resp_text)
       | _ -> true
     in
    (* A model with no tools can still hallucinate a tool_call.  Keep it in the
       returned response (workflow callers may inspect it), but never persist a
       dangling call into the conversation: the next request cannot replay it. *)
    let conv_resp, stripped =
      let terminal = !terminal_agent in
      if terminal.tools = [] && resp.tool_calls <> None then begin
        Logs.warn (fun m -> m
          "[engine] dropping hallucinated tool_calls from conversation for agent %s (tools=[])" terminal.id);
        ({ resp with tool_calls = None }, true)
      end else (resp, false)
    in
    let conv_final =
      if needs_append then
        if stripped then add_assistant_message_if_nonempty conv_pre conv_resp
        else add_assistant_message conv_pre conv_resp
      else conv_pre
    in
    Result.Ok (resp, conv_final)

let run_agent
    ?tool_mode ?runtime_id ?steering ?followup ?tool_call_hooks ?quota
    ?parallel ?max_tool_result_chars ?tool_result_preview_chars ?on_progress
    ?on_tool_event ?on_chunk ?on_step_complete ?resume ?resume_iteration
    ?resume_elapsed ?conversation ?agent_resolver ?enable_handoff ?net
    ?budget_threshold ?user_content token (agent : agent_config)
    user_message llm registry =
  Quota.with_agent ~agent_id:agent.id agent.resource_quota (fun () ->
    try
      run_agent_inner
        ?tool_mode ?runtime_id ?steering ?followup ?tool_call_hooks ?quota
        ?parallel ?max_tool_result_chars ?tool_result_preview_chars ?on_progress
        ?on_tool_event ?on_chunk ?on_step_complete ?resume ?resume_iteration
        ?resume_elapsed ?conversation ?agent_resolver ?enable_handoff ?net
        ?budget_threshold ?user_content token agent user_message llm registry
    with Compression_quota_exceeded (rejection, conv) ->
      Result.Error (Quota_exceeded rejection, conv))

(* Two-phase structured output: ReAct loop with tools, then structured call.
   Composes run_agent (Phase 1) and run_structured (Phase 2).
   Use when the agent has tools AND needs structured JSON output. *)
let run_agent_structured
    ?(max_repair_attempts = 3)
    ?on_repair_attempt
    ?(on_before_llm : (conversation -> conversation option) option = None)
    ?(on_after_llm : (llm_response -> llm_response option) option = None)
    ?tool_call_hooks ?quota ?parallel
    ?(max_tool_result_chars = 100_000)
    ?(tool_result_preview_chars = 500)
    ?on_progress ?on_tool_event
    ?conversation ?agent_resolver ?enable_handoff
    ?net
    ?budget_threshold
    ?user_content
    ~response_schema
    (llm : llm_service) token (agent : agent_config) message
    (registry : Tool_registry.t) =
  match run_agent
    ?tool_call_hooks ?quota ?parallel ~max_tool_result_chars
    ~tool_result_preview_chars
    ?on_progress ?on_tool_event
    ?conversation ?agent_resolver ?enable_handoff
    ?net
    ?budget_threshold
    ?user_content
    token agent message llm registry with
  | Error (err, conv) -> Result.Error (err, conv)
  | Ok (_resp, conv) ->
    let agent_no_tools = { agent with tools = [] } in
    let structured_msg =
      "Based on the conversation above, provide your final response as valid JSON matching the response schema."
    in
    run_structured
      ~max_repair_attempts
      ~on_before_llm ~on_after_llm
      ?on_repair_attempt
      ~conversation:conv
      ~response_schema
      llm token agent_no_tools structured_msg

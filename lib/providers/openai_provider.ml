open Types

(* A callback exception is not a malformed SSE event.  Wrap it so the parse
   handler can re-raise it instead of logging-and-continuing. *)
exception Callback_raised of exn

let invoke_callback cb chunk =
  try cb chunk with
  | Cancellation.Stream_cancelled_by_token as exn -> raise exn
  | Eio.Cancel.Cancelled _ as exn -> raise exn
  | exn -> raise (Callback_raised exn)

let default_embedding_model = "text-embedding-3-small"

type t = {
  api_key : string;
  base_url : string;
  organization : string option;
  embedding_model : string;
  prompt_cache_key : string option;
  extra_headers : (string * string) list;
  (* OpenAI supports strict json_schema; a Custom gateway may not, so it keeps
     the prompt-based structured-output fallback. *)
  strict_json : bool;
  mutable net : [ `Generic] Eio.Net.ty Eio.Net.t option;
}

let set_network t net = t.net <- Some net

let create = function
  | Openai { api_key; base_url; organization; embedding_model; prompt_cache_key } ->
    if String.length api_key = 0 then
      Result.Error (Invalid_input "api_key must not be empty")
    else
      Ok {
        api_key;
        base_url = Option.value base_url ~default:"https://api.openai.com/v1";
        organization;
        embedding_model = Option.value embedding_model ~default:default_embedding_model;
        prompt_cache_key;
        extra_headers = [];
        strict_json = true;
        net = None;
      }
  | Custom { base_url; headers; request_format = `Openai_compatible } ->
    (* A custom gateway supplies its own auth through [headers] (for example
       Authorization: Bearer ...). There is no api_key field in [Custom], so
       no default Authorization header is emitted. *)
    Ok {
      api_key = "";
      base_url;
      organization = None;
      embedding_model = default_embedding_model;
      prompt_cache_key = None;
      extra_headers = headers;
      strict_json = false;
      net = None;
    }
  | Custom { request_format = `Anthropic_compatible; _ } ->
    Result.Error
      (Invalid_input
         "OpenAI-compatible provider requires request_format = `Openai_compatible`")
  | _ -> Result.Error (Invalid_input "OpenAI provider requires Openai configuration")

let create_embedding ?api_key ?(headers = []) ~base_url ~model () =
  if String.trim base_url = "" then
    Result.Error (Invalid_input "embedding base_url must not be empty")
  else if String.trim model = "" then
    Result.Error (Invalid_input "embedding model must not be empty")
  else
    Ok {
      api_key = Option.value api_key ~default:"";
      base_url = String.trim base_url;
      organization = None;
      embedding_model = String.trim model;
      prompt_cache_key = None;
      extra_headers = headers;
      strict_json = false;
      net = None;
    }

(* -------------------------------------------------------------------------- *)
(* Error conversion                                                      *)
(* -------------------------------------------------------------------------- *)

let http_error_to_error_category = function
  | Http_client.Invalid_input s -> Types.Invalid_input s
  | Http_client.Permission_denied s -> Types.Permission_denied s
  | Http_client.Rate_limited -> Types.Rate_limited
  | Http_client.Timeout -> Types.Timeout
  | Http_client.External_failure s -> Types.External_failure s

(* -------------------------------------------------------------------------- *)
(* Schema normalization for OpenAI strict mode                          *)
(* -------------------------------------------------------------------------- *)

(* OpenAI strict mode silently rewrites user-supplied JSON Schemas:
     1. Forces additionalProperties:false on every object subschema
     2. Forces all properties into the `required` array
     3. Converts const:X into enum:[X]
   Without local normalization + warning, users get semantically wrong
   output while PAR reports success. We pre-normalize here so the user
   sees what we're sending. See Oracle D5 / v0.4.8 WU-3.

   Returns (normalized_schema, transformation_descriptions). The list is
   empty when the schema is already strict-mode-compatible. *)
let normalize_for_openai_strict (schema : Yojson.Safe.t) :
    Yojson.Safe.t * string list =
  let ap_forced = ref 0 in
  let props_marked_required = ref 0 in
  let const_converted = ref 0 in

  let rec convert_const node =
    match node with
    | `Assoc fields ->
      let keep = ref [] in
      let had_const = ref false in
      let const_value = ref `Null in
      List.iter
        (fun (k, v) ->
          if k = "const" then begin
            had_const := true;
            const_value := v
          end else
            keep := (k, convert_const v) :: !keep)
        fields;
      if !had_const then begin
        incr const_converted;
        let without_enum =
          List.filter (fun (k, _) -> k <> "enum") (List.rev !keep)
        in
        `Assoc (("enum", `List [!const_value]) :: without_enum)
      end else
        `Assoc (List.rev !keep)
    | `List items -> `List (List.map convert_const items)
    | other -> other
  in

  let rec normalize_object node =
    match node with
    | `Assoc fields ->
      (* Recurse first so nested objects are normalized before we read them. *)
      let fields = List.map (fun (k, v) -> (k, normalize_object v)) fields in
      let is_object_type =
        List.exists
          (fun (k, v) -> k = "type" && v = `String "object")
          fields
      in
      if not is_object_type then `Assoc fields
      else begin
        let assoc_opt k = List.assoc_opt k fields in
        let properties = assoc_opt "properties" in
        let existing_required = assoc_opt "required" in
        let existing_ap = assoc_opt "additionalProperties" in

        let other_fields =
          List.filter
            (fun (k, _) ->
              k <> "properties" && k <> "required"
              && k <> "additionalProperties")
            fields
        in

        let existing_names =
          match existing_required with
          | Some (`List reqs) ->
            List.filter_map
              (function `String s -> Some s | _ -> None)
              reqs
          | _ -> []
        in
        let property_names =
          match properties with
          | Some (`Assoc props) -> List.map fst props
          | _ -> []
        in
        let combined_rev =
          List.fold_left
            (fun acc name ->
              if List.mem name acc then acc
              else begin
                incr props_marked_required;
                name :: acc
              end)
            existing_names
            property_names
        in
        let required_json =
          `List (List.rev_map (fun s -> `String s) combined_rev)
        in

        let ap_json =
          match existing_ap with
          | Some (`Bool false) -> `Bool false
          | Some _ -> incr ap_forced; `Bool false
          | None -> incr ap_forced; `Bool false
        in

        let properties_json =
          match properties with Some p -> p | None -> `Assoc []
        in
        `Assoc
          ([ ("type", `String "object")
           ; ("properties", properties_json)
           ; ("required", required_json)
           ; ("additionalProperties", ap_json)
           ]
           @ other_fields)
      end
    | `List items -> `List (List.map normalize_object items)
    | other -> other
  in

  let normalized = normalize_object (convert_const schema) in

  let transformations = ref [] in
  if !ap_forced > 0 then
    transformations :=
      Printf.sprintf "added additionalProperties:false to %d object subschema(s)"
        !ap_forced
      :: !transformations;
  if !props_marked_required > 0 then
    transformations :=
      Printf.sprintf "marked %d propert(ies) as required (was missing)"
        !props_marked_required
      :: !transformations;
  if !const_converted > 0 then
    transformations :=
      Printf.sprintf "converted %d const -> enum"
        !const_converted
      :: !transformations;

  (normalized, List.rev !transformations)

(* -------------------------------------------------------------------------- *)
(* JSON request building                                                 *)
(* -------------------------------------------------------------------------- *)

let role_to_string = function
  | System -> "system"
  | User -> "user"
  | Assistant -> "assistant"
  | Tool -> "tool"

(* OpenAI multimodal wire format.
   OpenAI accepts a message "content" as either a plain string or an array of
   typed parts. The array form is the only way to send an image, so it is
   used exactly when the message carries image blocks; every other message
   keeps the string form so existing request payloads are unchanged. *)
let image_part_json (b : Types.content_block) : Yojson.Safe.t =
  match b with
  | Types.Image_block { source; media_type; detail; _ } ->
    let url =
      match source with
      | Types.Url u -> u
      | Types.Base64 encoded -> Printf.sprintf "data:%s;base64,%s" media_type encoded
    in
    let img_fields = [ ("url", `String url) ] in
    let img_fields =
      match detail with
      | Some d -> ("detail", `String d) :: img_fields
      | None -> img_fields
    in
    `Assoc [ ("type", `String "image_url"); ("image_url", `Assoc img_fields) ]
  | _ -> `Assoc [ ("type", `String "text"); ("text", `String "") ]

let has_image_block (msg : Types.message) =
  List.exists
    (function Types.Image_block _ -> true | _ -> false)
    msg.content_blocks

(* Parts of the array form. Text and image blocks map directly. Any other
   block kind (tool use / tool result) has no place in OpenAI's multimodal
   content array — OpenAI carries those in "tool_calls" and in separate
   role=tool messages, which this provider already emits separately. *)
let content_parts_json (msg : Types.message) : Yojson.Safe.t list =
  List.filter_map
    (fun (b : Types.content_block) ->
      match b with
      | Types.Text_block { text; _ } ->
        Some (`Assoc [ ("type", `String "text"); ("text", `String text) ])
      | Types.Image_block _ -> Some (image_part_json b)
      | _ -> None)
    msg.content_blocks

let build_message_json msg =
  (* NOTE: reasoning blocks are intentionally NOT serialized into the outbound
     request body. OpenAI o1/o3 and most OpenAI-compatible APIs reject
     reasoning on input. Reasoning is captured on response but not echoed
     back. *)
  let fields = [ ("role", `String (role_to_string msg.role)) ] in
  let fields =
    if has_image_block msg then
      let parts = content_parts_json msg in
      (* Preserve any non-image text (e.g. a tool result payload) that the
         string form would have carried, so switching to the array form never
         loses content. *)
      let extra =
        msg.content_blocks
        |> List.filter_map (function
             | Types.Tool_result_block { content; _ } -> Some content
             | _ -> None)
        |> String.concat ""
      in
      let parts =
        if extra = "" then parts
        else `Assoc [ ("type", `String "text"); ("text", `String extra) ] :: parts
      in
      ("content", `List parts) :: fields
    else
      let content_str = Message.text_of_message msg in
      if content_str <> "" then ("content", `String content_str) :: fields else fields
  in
  let fields =
    match msg.tool_calls with
    | Some tcs ->
      let tc_json =
        List.map
          (fun (tc:tool_call) ->
            `Assoc
              [ ("id", `String tc.id)
              ; ("type", `String "function")
              ; ( "function",
                  `Assoc
                    [ ("name", `String tc.name)
                    ; ("arguments", `String (Yojson.Safe.to_string tc.arguments))
                    ] )
              ])
          tcs
      in
      ("tool_calls", `List tc_json) :: fields
    | None -> fields
  in
  let fields =
    match msg.tool_call_id with Some id -> ("tool_call_id", `String id) :: fields | None -> fields
  in
  let fields = match msg.name with Some n -> ("name", `String n) :: fields | None -> fields in
  `Assoc fields

let tool_descriptor_to_json (td : tool_descriptor) =
  `Assoc [
    ("type", `String "function");
    ("function", `Assoc [
      ("name", `String td.name);
      ("description", `String td.description);
      ("parameters", td.input_schema);
    ])
  ]

let build_request_body ~model_config ~tools ~conversation ~stream ?response_schema ?prompt_cache_key () =
  let fields =
    [ ("model", `String model_config.model_name)
    ; ("messages", `List (List.map build_message_json conversation.messages))
    ; ("temperature", `Float model_config.temperature)
    ]
  in
  let fields =
    match prompt_cache_key with
    | Some k -> ("prompt_cache_key", `String k) :: fields
    | None -> fields
  in
  let fields =
    match model_config.max_tokens with Some mt -> ("max_tokens", `Int mt) :: fields | None -> fields
  in
  let fields =
    match model_config.top_p with Some tp -> ("top_p", `Float tp) :: fields | None -> fields
  in
  let fields =
    match model_config.stop_sequences with
    | Some ss -> ("stop", `List (List.map (fun s -> `String s) ss)) :: fields
    | None -> fields
  in
  let fields = if stream then
    ("stream", `Bool true)
    :: ("stream_options", `Assoc [("include_usage", `Bool true)])
    :: fields
  else fields in
  let fields = if tools <> [] then
    ("tools", `List (List.map tool_descriptor_to_json tools)) :: fields
  else fields
  in
  let fields =
    match response_schema with
    | None -> fields
    | Some schema ->
      let normalized, transformations = normalize_for_openai_strict schema in
      (match transformations with
       | [] -> ()
       | _ :: _ ->
         Logs.warn (fun m ->
           m "OpenAI strict-mode schema normalization: %s"
             (String.concat "; " transformations)));
      let response_format =
        `Assoc
          [ ("type", `String "json_schema")
          ; ( "json_schema",
              `Assoc
                [ ("name", `String "structured_output")
                ; ("schema", normalized)
                ; ("strict", `Bool true)
                ] )
          ]
      in
      ("response_format", response_format) :: fields
  in
  Yojson.Safe.to_string (`Assoc fields)

(* -------------------------------------------------------------------------- *)
(* HTTP helpers                                                          *)
(* -------------------------------------------------------------------------- *)

let build_auth_headers t =
  let defaults =
    (if t.api_key = "" then []
     else [ ("Authorization", "Bearer " ^ t.api_key) ])
    @
    (match t.organization with
     | Some o -> [ ("OpenAI-Organization", o) ]
     | None -> [])
  in
  Http_headers.merge [ defaults; t.extra_headers ]

(* -------------------------------------------------------------------------- *)
(* JSON response parsing                                                 *)
(* -------------------------------------------------------------------------- *)

let parse_finish_reason = function
  | "stop" -> Stop
  | "tool_calls" -> Tool_calls
  | "length" -> Max_tokens
  | "content_filter" -> Content_filter
  | _ -> Stop

let parse_usage json =
  let open Yojson.Safe.Util in
  { prompt_tokens = json |> member "prompt_tokens" |> to_int
  ; completion_tokens = json |> member "completion_tokens" |> to_int
  ; total_tokens = json |> member "total_tokens" |> to_int
  ; cached_tokens = (try json |> member "prompt_tokens_details" |> member "cached_tokens" |> to_int with _ -> 0)
  ; cache_creation_input_tokens = 0
  ; cache_read_input_tokens = 0
  }

let parse_tool_arguments ~id ~name (raw : Yojson.Safe.t) : Yojson.Safe.t =
  match raw with
  | `Assoc _ as obj -> obj
  | `String s ->
    (try
       match Yojson.Safe.from_string s with
       | `Assoc _ as obj -> obj
       | other ->
         Logs.warn (fun m -> m
           "openai_provider: tool_call %s (%s) arguments are not an object (%s); using {}"
           id name (Yojson.Safe.to_string other));
         `Assoc []
     with exn ->
       Logs.warn (fun m -> m
         "openai_provider: tool_call %s (%s) arguments are not valid JSON (%s); using {}"
         id name (Printexc.to_string exn));
       `Assoc [])
  | other ->
    Logs.warn (fun m -> m
      "openai_provider: tool_call %s (%s) arguments are not an object (%s); using {}"
      id name (Yojson.Safe.to_string other));
    `Assoc []

let parse_tool_calls json =
  let open Yojson.Safe.Util in
  List.filter_map
    (fun tc ->
      try
        let fn = tc |> member "function" in
        let id = tc |> member "id" |> to_string in
        let name = fn |> member "name" |> to_string in
        let arguments = parse_tool_arguments ~id ~name (fn |> member "arguments") in
        Some { id; name; arguments }
      with exn ->
        Logs.warn (fun m -> m
          "openai_provider: dropping malformed tool_call: %s"
          (Printexc.to_string exn));
        None)
    (json |> to_list)

let parse_llm_response json : (llm_response, error_category) result =
  let open Yojson.Safe.Util in
  let choices = json |> member "choices" |> to_list in
  let model = json |> member "model" |> to_string in
  let usage =
    try parse_usage (json |> member "usage")
    with _ -> { prompt_tokens = 0; completion_tokens = 0; total_tokens = 0 ; cached_tokens = 0; cache_creation_input_tokens = 0; cache_read_input_tokens = 0 }
  in
  match choices with
  | first :: _ ->
    let message = first |> member "message" in
    let finish =
      first |> member "finish_reason" |> to_string_option
      |> Option.map parse_finish_reason
      |> Option.value ~default:Stop
    in
    let text =
      try match message |> member "content" with `String s -> Some s | _ -> None
      with _ -> None
    in
    let reasoning =
      match (try message |> member "reasoning_content" with _ -> `Null) with
      | `String text ->
        [Reasoning_block { text; signature = None; cache_control = None }]
      | _ -> []
    in
    let tool_calls =
      try Some (parse_tool_calls (message |> member "tool_calls")) with _ -> None
    in
    Ok { text; reasoning; tool_calls; finish_reason = finish; usage; model }
  | [] -> Result.Error (External_failure "No choices in OpenAI response")

(* -------------------------------------------------------------------------- *)
(* SSE parsing                                                           *)
(* -------------------------------------------------------------------------- *)

let parse_stream_delta ?tc_id_map json =
  let open Yojson.Safe.Util in
  let log_exn ctx _exn =
    Logs.warn (fun m -> m "openai_provider: stream %s parse error" ctx)
  in
  let choices =
    try json |> member "choices" |> to_list
    with exn -> log_exn "choices" exn; []
  in
  let usage_opt =
    try Some (parse_usage (json |> member "usage"))
    with exn -> log_exn "usage" exn; None
  in
  match choices with
  | first :: _ ->
    let delta = first |> member "delta" in
    let finish_opt =
      try
        let fr = first |> member "finish_reason" |> to_string_option in
        Option.map parse_finish_reason fr
      with exn -> log_exn "finish_reason" exn; None
    in
    let text_chunk =
      try
        match delta |> member "content" with
        | `String s -> Some (Text_delta { text = s })
        | _ -> None
      with exn -> log_exn "content" exn; None
    in
    let reasoning_chunk =
      try
        match delta |> member "reasoning_content" with
        | `String s -> Some (Reasoning_delta { text = s })
        | _ -> None
      with exn -> log_exn "reasoning_content" exn; None
    in
    let tool_chunks =
      try
        let tcs = delta |> member "tool_calls" |> to_list in
        ( match tcs with
        | tc :: _ ->
          let fn = tc |> member "function" in
          let idx = tc |> member "index" |> to_int in
          let real_id =
            try
              let id = tc |> member "id" |> to_string in
              if id = "" || id = "null" then None else Some id
            with exn -> log_exn "tool_id" exn; None
          in
          let idx_str = string_of_int idx in
          (* Store index→id mapping when we see a real id *)
          (match real_id, tc_id_map with
           | Some id, Some m -> Hashtbl.replace m idx_str id
           | _ -> ());
          let key =
            match real_id with
            | Some id -> id
            | None ->
              (match tc_id_map with
               | Some m ->
                 (match Hashtbl.find_opt m idx_str with
                  | Some id -> id
                  | None -> idx_str)
               | None -> idx_str)
          in
          let name = try fn |> member "name" |> to_string with exn -> log_exn "tool_name" exn; "" in
          let args = try fn |> member "arguments" |> to_string with exn -> log_exn "tool_args" exn; "" in
          if name <> "" then begin
            let start = Tool_call_start { tool_call_id = key; name } in
            if args <> "" && args <> "null" then
              [ start; Tool_call_delta { tool_call_id = key; args_json = args } ]
            else
              [ start ]
          end else if args <> "" && args <> "null" then
            [ Tool_call_delta { tool_call_id = key; args_json = args } ]
          else []
        | [] -> [] )
      with exn -> log_exn "tool_calls" exn; []
    in
    (text_chunk, reasoning_chunk, tool_chunks, finish_opt, usage_opt)
  | [] -> (None, None, [], None, usage_opt)

(* -------------------------------------------------------------------------- *)
(* LLM_SERVICE implementation                                            *)
(* -------------------------------------------------------------------------- *)

let complete t model_config tools conversation =
  match t.net with
  | None -> Result.Error (Internal "Network not initialized; call set_network first")
  | Some net ->
    let url = Http_client.parse_url t.base_url in
    let body = build_request_body ~model_config ~tools ~conversation ~stream:false ?prompt_cache_key:t.prompt_cache_key () in
    let headers = build_auth_headers t in
    let request =
      Http_client.build_http_request
        ~host:url.Http_client.host
        ~path:(url.Http_client.path ^ "chat/completions")
        ~headers ~body
    in
    ( try
        let raw = Http_client.do_request net url request in
        let headers, raw_body = Http_client.split_response raw in
        let status = Http_client.parse_status_line headers in
        let resp_body = Http_client.decode_body headers raw_body in
        if status <> 200 then Result.Error (http_error_to_error_category (Http_client.map_http_status status resp_body))
        else
          let json = Yojson.Safe.from_string resp_body in
          parse_llm_response json
      with
      | Eio.Io _ -> Result.Error (External_failure "Network error during OpenAI request")
      | Failure msg when (try Str.search_forward (Str.regexp "timed out") msg 0 >= 0 with _ -> false) -> Result.Error Timeout
     | Failure msg -> Result.Error (Invalid_input msg)
      | exn -> Result.Error (Internal (Printexc.to_string exn)) )

let complete_structured t model_config tools conversation response_schema =
  match t.net with
  | None -> Result.Error (Internal "Network not initialized; call set_network first")
  | Some net ->
    let url = Http_client.parse_url t.base_url in
    let body =
      build_request_body ~model_config ~tools ~conversation ~stream:false ?prompt_cache_key:t.prompt_cache_key
        ~response_schema:response_schema ()
    in
    let headers = build_auth_headers t in
    let request =
      Http_client.build_http_request
        ~host:url.Http_client.host
        ~path:(url.Http_client.path ^ "chat/completions")
        ~headers ~body
    in
    ( try
        let raw = Http_client.do_request net url request in
        let headers, raw_body = Http_client.split_response raw in
        let status = Http_client.parse_status_line headers in
        let resp_body = Http_client.decode_body headers raw_body in
        if status <> 200 then
          Result.Error
            (http_error_to_error_category
               (Http_client.map_http_status status resp_body))
        else
          let json = Yojson.Safe.from_string resp_body in
          parse_llm_response json
      with
      | Eio.Io _ -> Result.Error (External_failure "Network error during OpenAI structured request")
      | Failure msg when (try Str.search_forward (Str.regexp "timed out") msg 0 >= 0 with _ -> false) -> Result.Error Timeout
     | Failure msg -> Result.Error (Invalid_input msg)
      | exn -> Result.Error (Internal (Printexc.to_string exn)) )

let stream t model_config tools conversation _stream_config callback =
  match t.net with
  | None -> Result.Error (Internal "Network not initialized; call set_network first")
  | Some net ->
    let callback = invoke_callback callback in
    let chunks = ref 0 in
    let url = Http_client.parse_url t.base_url in
    let body = build_request_body ~model_config ~tools ~conversation ~stream:true ?prompt_cache_key:t.prompt_cache_key () in
    let headers = build_auth_headers t in
    let request =
      Http_client.build_http_request
        ~host:url.Http_client.host
        ~path:(url.Http_client.path ^ "chat/completions")
        ~headers ~body
    in
    ( try
        Http_client.do_request_streaming net url request
          (fun ~status:_ ~headers:_ ~read_line ->
            let usage =
              ref { prompt_tokens = 0; completion_tokens = 0; total_tokens = 0 ; cached_tokens = 0; cache_creation_input_tokens = 0; cache_read_input_tokens = 0 }
            in
            let finish = ref Stop in
            let finish_seen = ref false in
            let done_seen = ref false in
            let tc_id_map = Hashtbl.create 4 in
             let stop = ref false in
             let rec process_lines () =
               if !stop then ()
               else
                 match read_line () with
                 | None -> ()
                 | Some line ->
                   if String.starts_with ~prefix:"data: " line then begin
                     let data =
                       String.sub line 6 (String.length line - 6) |> String.trim
                     in
                     if data = "[DONE]" then
                       begin
                         done_seen := true;
                         stop := true
                       end
                     else begin
                        (* Parse inside the try; invoke the callback outside it.
                           A callback exception (notably cancellation) must not
                           be mistaken for a malformed SSE chunk. *)
                        let parsed =
                          try
                            let json = Yojson.Safe.from_string data in
                            Some (parse_stream_delta ~tc_id_map json)
                          with _ ->
                            Logs.warn (fun m -> m "openai_provider: malformed stream chunk dropped");
                            None
                        in
                        (match parsed with
                         | None -> ()
                         | Some (text_c, reasoning_c, tool_c, finish_opt, usage_opt) ->
                           (match text_c with
                            | Some chunk ->
                              callback chunk;
                              incr chunks
                            | None -> ());
                           (match reasoning_c with
                            | Some chunk ->
                              callback chunk;
                              incr chunks
                            | None -> ());
                           (match tool_c with
                            | chunk :: rest ->
                              List.iter (fun c -> callback c; incr chunks) (chunk :: rest)
                            | [] -> ());
                           (match finish_opt with
                            | Some f ->
                              finish := f;
                              finish_seen := true
                            | None -> ());
                           (match usage_opt with
                            | Some u -> usage := u
                            | None -> ()))
                      end
                   end;
                   process_lines ()
            in
            process_lines ();
            let result : (stream_complete, error_category) result =
              if not (!finish_seen || !done_seen) then
                Result.Error
                  (External_failure
                     (Http_client.stream_interruption_message ~phase:"sse" ~chunks:!chunks
                      ^ ": missing finish_reason or [DONE] marker"))
              else
                Ok
                  { final_usage = !usage
                  ; finish_reason = !finish
                  ; chunks_received = !chunks
                  }
            in
            result)
      with
      | Http_client.Http_status_error (status, body) ->
        Result.Error
          (http_error_to_error_category
             (Http_client.map_http_status status body))
      | Http_client.Stream_interrupted phase ->
        Result.Error (External_failure
          (Http_client.stream_interruption_message ~phase ~chunks:!chunks))
      | Eio.Io _ -> Result.Error (External_failure "Network error during OpenAI stream")
      | Cancellation.Stream_cancelled_by_token as exn -> raise exn
      | Eio.Cancel.Cancelled _ as exn -> raise exn
      | Callback_raised exn -> Result.Error (Internal (Printexc.to_string exn))
      | Failure msg when (try Str.search_forward (Str.regexp "timed out") msg 0 >= 0 with _ -> false) -> Result.Error Timeout
     | Failure msg -> Result.Error (Invalid_input msg)
      | exn -> Result.Error (Internal (Printexc.to_string exn)) )

(* -------------------------------------------------------------------------- *)
(* Embedding parsing                                                       *)
(* -------------------------------------------------------------------------- *)

 let parse_embeddings_response (json : Yojson.Safe.t) :
     (float array list, error_category) result =
   let open Yojson.Safe.Util in
   let data_opt =
     try Some (json |> member "data" |> to_list) with _ -> None
   in
   match data_opt with
   | None ->
     (match json |> member "error" |> member "message" |> to_string_option with
      | Some msg -> Error (External_failure msg)
      | None -> Error (Invalid_input "OpenAI embeddings response missing 'data' field"))
   | Some items ->
     let indexed =
       List.filter_map
         (fun item ->
           let idx =
             try Some (item |> member "index" |> to_int)
             with _ -> None
           in
           let vec_opt =
             try
               let arr = item |> member "embedding" |> to_list in
               let to_num v = match v with
                 | `Float f -> f
                 | `Int i -> float_of_int i
                 | _ -> failwith "expected number in embedding"
               in
               Some (Array.of_list (List.map to_num arr))
             with _ -> None
           in
           match idx, vec_opt with
           | Some i, Some v -> Some (i, v)
           | _ -> None)
         items
     in
     if List.length indexed <> List.length items then
       Error (Invalid_input "OpenAI embeddings response had malformed entries")
     else
       let sorted = List.sort (fun (a, _) (b, _) -> compare a b) indexed in
       Ok (List.map snd sorted)

(* [GET {base_url}/models] — used by Runtime.list_models so hosts can build a
   model picker. Works for OpenAI and any OpenAI-compatible endpoint (Ollama's
   /v1/models, gateways, etc.). *)
let parse_models_response json =
  let open Yojson.Safe.Util in
  match json |> member "data" with
  | `List items ->
    Ok
      (List.filter_map
         (fun item ->
           match item |> member "id" with
           | `String id -> Some id
           | _ -> None)
         items)
  | _ -> Result.Error (Invalid_input "OpenAI models response is missing the data array")

let list_models t =
  match t.net with
  | None -> Result.Error (Internal "Network not initialized; call set_network first")
  | Some net ->
    let url = Http_client.parse_url t.base_url in
    let headers = build_auth_headers t in
    let request =
      Http_client.build_http_get
        ~host:url.Http_client.host
        ~path:(url.Http_client.path ^ "models")
        ~headers
    in
    ( try
        let raw = Http_client.do_request net url request in
        let headers, raw_body = Http_client.split_response raw in
        let status = Http_client.parse_status_line headers in
        let resp_body = Http_client.decode_body headers raw_body in
        if status <> 200 then
          Result.Error
            (http_error_to_error_category
               (Http_client.map_http_status status resp_body))
        else parse_models_response (Yojson.Safe.from_string resp_body)
      with
      | Eio.Io _ -> Result.Error (External_failure "Network error during OpenAI models request")
      | Failure msg when (try Str.search_forward (Str.regexp "timed out") msg 0 >= 0 with _ -> false) -> Result.Error Timeout
      | Failure msg -> Result.Error (Invalid_input msg)
      | exn -> Result.Error (Internal (Printexc.to_string exn)) )

let embed t messages =
  match t.net with
  | None -> Result.Error (Internal "Network not initialized; call set_network first")
  | Some net ->
    let url = Http_client.parse_url t.base_url in
    let body =
      let input_json = `List (List.map (fun s -> `String s) messages) in
      let fields = [
        ("model", `String t.embedding_model);
        ("input", input_json);
      ] in
      Yojson.Safe.to_string (`Assoc fields)
    in
    let headers = build_auth_headers t in
    let request =
      Http_client.build_http_request
        ~host:url.Http_client.host
        ~path:(url.Http_client.path ^ "embeddings")
        ~headers ~body
    in
    ( try
        let raw = Http_client.do_request net url request in
        let headers, raw_body = Http_client.split_response raw in
        let status = Http_client.parse_status_line headers in
        let resp_body = Http_client.decode_body headers raw_body in
        if status <> 200 then
          Result.Error
            (http_error_to_error_category
               (Http_client.map_http_status status resp_body))
        else
          let json = Yojson.Safe.from_string resp_body in
          parse_embeddings_response json
      with
      | Eio.Io _ -> Result.Error (External_failure "Network error during OpenAI embedding request")
      | Failure msg when (try Str.search_forward (Str.regexp "timed out") msg 0 >= 0 with _ -> false) -> Result.Error Timeout
     | Failure msg -> Result.Error (Invalid_input msg)
      | exn -> Result.Error (Internal (Printexc.to_string exn)) )

let close _t = ()

(* One complete [llm_service] for [Runtime.create] / [register_llm_provider].
   Keeping this next to the provider avoids the capability drift that caused
   GitHub #42: every caller previously hand-built the record and forgot
   [list_models_fn]. *)
let to_llm_service t : llm_service = {
  complete_fn = (fun mc tools conv -> complete t mc tools conv);
  stream_fn = (fun mc tools conv sc cb -> stream t mc tools conv sc cb);
  close_fn = (fun () -> close t);
  complete_structured_fn =
    if t.strict_json then
      Some (fun mc tools conv schema -> complete_structured t mc tools conv schema)
    else None;
  list_models_fn = Some (fun () -> list_models t);
  supports_native_tools_fn = None;
  context_window_fn = None;
  cache_control_fn = None;
}

let to_embedding_service t : embedding_service = {
  embed_fn = (fun messages -> embed t messages);
  close_fn = (fun () -> close t);
}

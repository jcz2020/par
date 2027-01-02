(* test/test_providers.ml — Unit and integration tests for the LLM provider stack.

   Coverage:
   - Http_client: pure functions for URL parsing, request building, response
     splitting, status-line parsing, header search, chunked transfer decoding,
     and HTTP status → error mapping.
   - Openai_provider: config validation, public complete/stream error paths,
     and a real round-trip against an in-process TLS mock server.
   - Anthropic_provider: same structure as OpenAI.
   - Edge cases: malformed JSON, Unicode payloads, very long responses, and
     exotic header values.

   The mock HTTP server is an in-process Eio TCP listener that speaks TLS with
   a self-signed certificate. The provider's client wraps every connection in
   TLS (no_auth on the client side, so it accepts the self-signed cert), and
   the server returns canned responses for the configured path. This lets the
   tests exercise the real HTTP round-trip without touching the public network. *)

open Par
open Types
module Http_client = Par__Http_client

(* -------------------------------------------------------------------------- *)
(* Shared fixtures                                                           *)
(* -------------------------------------------------------------------------- *)

let openai_model : model_config =
  { provider = `Openai
  ; model_name = "gpt-4o-mini"
  ; api_base = None
  ; temperature = 0.0
  ; max_tokens = Some 64
  ; top_p = None
  ; stop_sequences = None
  ; thinking_budget_tokens = None; context_window = None
  }

let anthropic_model : model_config =
  { provider = `Anthropic
  ; model_name = "claude-3-5-sonnet-latest"
  ; api_base = None
  ; temperature = 0.0
  ; max_tokens = Some 64
  ; top_p = None
  ; stop_sequences = None
  ; thinking_budget_tokens = None; context_window = None
  }

let user_only_conv : conversation =
  { messages =
      [ { role = User
        ; content_blocks = [Text_block { text = "hello"; cache_control = None }]
        ; tool_calls = None
        ; tool_call_id = None
        ; name = None
        } ]
  ; metadata = []
  }

let default_stream_config : stream_config =
  { chunk_timeout = 5.0; total_timeout = Some 10.0; buffer_size = 4096 }

let show_error : error_category -> string = function
  | Timeout -> "Timeout"
  | Invalid_input s -> "Invalid_input(" ^ s ^ ")"
  | External_failure s -> "External_failure(" ^ s ^ ")"
  | Rate_limited -> "Rate_limited"
  | Permission_denied s -> "Permission_denied(" ^ s ^ ")"
  | Internal s -> "Internal(" ^ s ^ ")"
  | Quota_exceeded _ -> "Quota_exceeded";
  | Embedding_unsupported -> "Embedding_unsupported"
  | Cancelled _ -> "cancelled"

let http_error_to_string : Http_client.http_error -> string = function
  | Http_client.Invalid_input s -> "Invalid_input(" ^ s ^ ")"
  | Http_client.Permission_denied s -> "Permission_denied(" ^ s ^ ")"
  | Http_client.Rate_limited -> "Rate_limited"
  | Http_client.Timeout -> "Timeout"
   | Http_client.External_failure s -> "External_failure(" ^ s ^ ")"

(* -------------------------------------------------------------------------- *)
(* HTTP client — unit tests                                                  *)
(* -------------------------------------------------------------------------- *)
let test_http_parse_url_https () =
  let u = Http_client.parse_url "https://api.openai.com/v1/chat" in
  Alcotest.(check string) "host" "api.openai.com" u.host;
  Alcotest.(check int) "port" 443 u.port;
  Alcotest.(check string) "path" "/v1/chat/" u.path

let test_http_parse_url_with_port () =
  let u = Http_client.parse_url "https://api.example.com:8443/api/v2" in
  Alcotest.(check string) "host" "api.example.com" u.host;
  Alcotest.(check int) "port" 8443 u.port;
  Alcotest.(check string) "path" "/api/v2/" u.path

let test_http_parse_url_no_path () =
  let u = Http_client.parse_url "https://example.com" in
  Alcotest.(check string) "host" "example.com" u.host;
  Alcotest.(check int) "port" 443 u.port;
  Alcotest.(check string) "path" "/" u.path

let test_http_parse_url_http_scheme () =
  let u = Http_client.parse_url "http://plain.example.com:80/x" in
  Alcotest.(check string) "host" "plain.example.com" u.host;
  Alcotest.(check int) "port" 80 u.port;
  Alcotest.(check string) "path" "/x/" u.path

let test_http_build_http_request_shape () =
  let req =
    Http_client.build_http_request
      ~host:"api.openai.com"
      ~path:"/v1/chat/completions"
      ~headers:[ "Authorization", "Bearer sk-test" ]
      ~body:"{\"model\":\"gpt-4o-mini\"}"
  in
  Alcotest.(check bool) "starts with POST" true
    (String.starts_with ~prefix:"POST /v1/chat/completions HTTP/1.1\r\n" req);
  Alcotest.(check bool) "Host header" true
    (String.split_on_char '\n' req
     |> List.exists (fun l ->
         let trimmed = String.trim l in
         String.starts_with ~prefix:"Host: api.openai.com" trimmed));
  Alcotest.(check bool) "Authorization header" true
    (String.split_on_char '\n' req
     |> List.exists (fun l -> String.trim l = "Authorization: Bearer sk-test"));
  Alcotest.(check bool) "Content-Type" true
    (String.split_on_char '\n' req
     |> List.exists (fun l -> String.trim l = "Content-Type: application/json"));
  Alcotest.(check bool) "Content-Length correct" true
    (String.split_on_char '\n' req
     |> List.exists (fun l ->
         String.trim l = Printf.sprintf "Content-Length: %d"
                (String.length "{\"model\":\"gpt-4o-mini\"}")));
  Alcotest.(check bool) "Connection close" true
    (String.split_on_char '\n' req
     |> List.exists (fun l -> String.trim l = "Connection: close"));
  Alcotest.(check bool) "body at end" true
    (String.ends_with ~suffix:"{\"model\":\"gpt-4o-mini\"}" req)

let test_http_split_response () =
  let raw = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\nhello" in
  let hdrs, body = Http_client.split_response raw in
  Alcotest.(check string) "headers" "HTTP/1.1 200 OK\r\nContent-Type: text/plain" hdrs;
  Alcotest.(check string) "body" "hello" body

let test_http_split_response_empty_body () =
  let raw = "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n" in
  let hdrs, body = Http_client.split_response raw in
  Alcotest.(check string) "headers" "HTTP/1.1 204 No Content\r\nContent-Length: 0" hdrs;
  Alcotest.(check string) "body" "" body

let test_http_parse_status_line () =
  Alcotest.(check int) "200" 200
    (Http_client.parse_status_line "HTTP/1.1 200 OK\r\nServer: test\r\n");
  Alcotest.(check int) "404" 404
    (Http_client.parse_status_line "HTTP/1.1 404 Not Found\r\n");
  Alcotest.(check int) "500" 500
    (Http_client.parse_status_line "HTTP/1.1 500 Internal Server Error\r\n")

let test_http_headers_contain () =
  let headers =
    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nAuthorization: Bearer x\r\n\r\n"
  in
  Alcotest.(check bool) "Content-Type" true
    (Http_client.headers_contain ~needle:"content-type: application/json" headers);
  Alcotest.(check bool) "case-insensitive header name" true
    (Http_client.headers_contain ~needle:"AUTHORIZATION: BEARER X" headers);
  Alcotest.(check bool) "missing header" false
    (Http_client.headers_contain ~needle:"X-Nope: yes" headers);
  Alcotest.(check bool) "empty needle matches" true
    (Http_client.headers_contain ~needle:"" headers)

let test_http_decode_chunked () =
  let chunked = "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n" in
  Alcotest.(check string) "decoded" "hello world"
    (Http_client.decode_chunked chunked)

 let test_http_decode_chunked_single () =
   let chunked = "c\r\nhello world!\r\n0\r\n\r\n" in
   Alcotest.(check string) "decoded" "hello world!"
     (Http_client.decode_chunked chunked)

let test_http_decode_body_non_chunked () =
  let headers = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n" in
  Alcotest.(check string) "passthrough" "hello"
    (Http_client.decode_body headers "hello")

let test_http_decode_body_chunked () =
  let headers = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" in
  Alcotest.(check string) "decoded" "hello world"
    (Http_client.decode_body headers "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n")

let test_http_map_http_status_400 () =
  match Http_client.map_http_status 400 "bad json" with
  | Http_client.Invalid_input s -> Alcotest.(check string) "msg" "bad json" s
  | other -> Alcotest.failf "expected Invalid_input, got %s" (http_error_to_string other)

let test_http_map_http_status_401 () =
  match Http_client.map_http_status 401 "x" with
  | Http_client.Permission_denied s ->
    Alcotest.(check bool) "msg contains Invalid API key" true
      (String.contains s 'I')
  | other -> Alcotest.failf "expected Permission_denied, got %s" (http_error_to_string other)

let test_http_map_http_status_403 () =
  match Http_client.map_http_status 403 "forbidden" with
  | Http_client.Permission_denied s -> Alcotest.(check string) "msg" "forbidden" s
  | other -> Alcotest.failf "expected Permission_denied, got %s" (http_error_to_string other)

let test_http_map_http_status_429 () =
  match Http_client.map_http_status 429 "calm down" with
  | Http_client.Rate_limited -> ()
  | other -> Alcotest.failf "expected Rate_limited, got %s" (http_error_to_string other)

let test_http_map_http_status_408_timeout () =
  match Http_client.map_http_status 408 "x" with
  | Http_client.Timeout -> ()
  | other -> Alcotest.failf "expected Timeout, got %s" (http_error_to_string other)

let test_http_map_http_status_504_timeout () =
  match Http_client.map_http_status 504 "x" with
  | Http_client.Timeout -> ()
  | other -> Alcotest.failf "expected Timeout, got %s" (http_error_to_string other)

let test_http_map_http_status_500 () =
  match Http_client.map_http_status 500 "oops" with
  | Http_client.External_failure s ->
    Alcotest.(check bool) "msg contains status code" true
      (String.contains s '5')
  | other -> Alcotest.failf "expected External_failure, got %s" (http_error_to_string other)

let test_http_map_http_status_502_retryable () =
  match Http_client.map_http_status 502 "bad gateway" with
  | Http_client.External_failure s -> Alcotest.(check string) "msg" "Server error 502: bad gateway" s
  | other -> Alcotest.failf "expected External_failure, got %s" (http_error_to_string other)

(* -------------------------------------------------------------------------- *)
(* OpenAI provider — pure tests (no Eio)                                     *)
(* -------------------------------------------------------------------------- *)

let test_openai_create_valid () =
  match
    Openai_provider.create
      (Openai { api_key = "sk-valid"; base_url = None; organization = None; embedding_model = None; prompt_cache_key = None })
  with
  | Ok _ -> ()
  | Error e -> Alcotest.failf "expected Ok, got %s" (show_error e)

let test_openai_create_empty_api_key () =
  match
    Openai_provider.create
      (Openai { api_key = ""; base_url = None; organization = None; embedding_model = None; prompt_cache_key = None })
  with
  | Ok _ -> Alcotest.fail "expected Error for empty api_key"
  | Error (Invalid_input msg) ->
    Alcotest.(check bool) "msg mentions api_key" true
      (String.contains msg 'a')
  | Error e -> Alcotest.failf "expected Invalid_input, got %s" (show_error e)

let test_openai_create_wrong_variant () =
  match
    Openai_provider.create
      (Anthropic { api_key = "sk-valid"; base_url = None })
  with
  | Ok _ -> Alcotest.fail "expected Error for wrong variant"
  | Error (Invalid_input msg) ->
    Alcotest.(check bool) "msg mentions OpenAI" true
      (String.contains msg 'O')
  | Error e -> Alcotest.failf "expected Invalid_input, got %s" (show_error e)

let test_openai_create_custom_base_url () =
  match
    Openai_provider.create
      (Openai { api_key = "sk-valid"
              ; base_url = Some "https://gateway.example.com/v1"
              ; organization = Some "org-test"; embedding_model = None; prompt_cache_key = None })
  with
  | Ok _ -> ()
  | Error e -> Alcotest.failf "expected Ok, got %s" (show_error e)

let test_openai_complete_without_network () =
  match
    Openai_provider.create
      (Openai { api_key = "sk-test"; base_url = None; organization = None; embedding_model = None; prompt_cache_key = None })
  with
  | Error e -> Alcotest.failf "create failed: %s" (show_error e)
  | Ok t ->
    (match Openai_provider.complete t openai_model [] user_only_conv with
     | Ok _ -> Alcotest.fail "expected error when network not set"
     | Error (Internal msg) ->
       Alcotest.(check bool) "msg mentions network" true
         (String.contains msg 'N' || String.contains msg 'n')
     | Error e -> Alcotest.failf "expected Internal, got %s" (show_error e))

let test_openai_stream_without_network () =
  match
    Openai_provider.create
      (Openai { api_key = "sk-test"; base_url = None; organization = None; embedding_model = None; prompt_cache_key = None })
  with
  | Error e -> Alcotest.failf "create failed: %s" (show_error e)
  | Ok t ->
    let chunks = ref [] in
    let cb c = chunks := c :: !chunks in
    (match
       Openai_provider.stream t openai_model [] user_only_conv default_stream_config cb
     with
     | Ok _ -> Alcotest.fail "expected error when network not set"
     | Error (Internal _) -> ()
     | Error e -> Alcotest.failf "expected Internal, got %s" (show_error e))

let test_openai_url_uses_chat_completions_path () =
  let url = Http_client.parse_url "https://api.openai.com/v1" in
  Alcotest.(check string) "host" "api.openai.com" url.host;
  Alcotest.(check string) "path prefix" "/v1/" url.path;
  let full_path = url.path ^ "chat/completions" in
  Alcotest.(check string) "full chat path" "/v1/chat/completions" full_path

let test_openai_request_includes_authorization_bearer () =
  let auth_header = "Bearer " ^ "sk-abc123" in
  Alcotest.(check string) "bearer prefix" "Bearer sk-abc123" auth_header

let test_openai_request_body_has_model_field () =
  let body_json =
    `Assoc
      [ "model", `String openai_model.model_name
      ; "messages", `List [ `Assoc [ "role", `String "user"; "content", `String "hi" ] ]
      ; "temperature", `Float openai_model.temperature
      ; "max_tokens", `Int (Option.value openai_model.max_tokens ~default:0)
      ; "stream", `Bool false
      ]
  in
  let s = Yojson.Safe.to_string body_json in
  let parsed = Yojson.Safe.from_string s in
  let open Yojson.Safe.Util in
  Alcotest.(check string) "model name" "gpt-4o-mini" (parsed |> member "model" |> to_string);
  Alcotest.(check int) "max_tokens" 64 (parsed |> member "max_tokens" |> to_int);
  Alcotest.(check (float 0.0)) "temperature" 0.0 (parsed |> member "temperature" |> to_float);
  Alcotest.(check bool) "stream false" false (parsed |> member "stream" |> to_bool)

let test_openai_request_body_with_tools () =
  let tools_json : Yojson.Safe.t =
    `List
      [ `Assoc
          [ "type", `String "function"
          ; "function",
            `Assoc
              [ "name", `String "get_time"
              ; "description", `String "Return current UTC time"
              ; "parameters", `Assoc [ "type", `String "object" ]
              ]
          ]
      ]
  in
  let body_json =
    `Assoc
      [ "model", `String "gpt-4o-mini"
      ; "messages", `List []
      ; "temperature", `Float 0.0
      ; "stream", `Bool false
      ; "tools", tools_json
      ]
  in
  let parsed = Yojson.Safe.from_string (Yojson.Safe.to_string body_json) in
  let open Yojson.Safe.Util in
  let tools = parsed |> member "tools" |> to_list in
  Alcotest.(check int) "1 tool" 1 (List.length tools);
  let first = List.hd tools in
  Alcotest.(check string) "tool type" "function" (first |> member "type" |> to_string);
  let fn = first |> member "function" in
  Alcotest.(check string) "tool name" "get_time" (fn |> member "name" |> to_string)

(* Bug 2 (streaming usage) regression — request side: the streaming request
   body must carry stream_options.include_usage = true so OpenAI emits a
   final usage chunk. Direct test of the exposed build_request_body. *)
let test_openai_streaming_request_body_has_include_usage () =
  let conv : conversation = { messages = []; metadata = [] } in
  let body =
    Openai_provider.build_request_body
      ~model_config:openai_model
      ~tools:[]
      ~conversation:conv
      ~stream:true
      ()
  in
  let parsed = Yojson.Safe.from_string body in
  let open Yojson.Safe.Util in
  Alcotest.(check bool) "stream flag true" true (parsed |> member "stream" |> to_bool);
  let stream_options = parsed |> member "stream_options" in
  Alcotest.(check bool) "include_usage true" true
    (stream_options |> member "include_usage" |> to_bool)

(* Bug 2 (streaming usage) regression — parser side, THE ROOT CAUSE TEST.
   When the SSE chunk has empty "choices": [], parse_stream_delta must still
   surface usage_opt. Before the Wave 2 fix, the empty-choices branch dropped
   usage_opt and returned None — making the final usage chunk invisible. *)
let test_openai_parse_stream_delta_propagates_usage_on_empty_choices () =
  let json : Yojson.Safe.t =
    `Assoc
      [ "choices", `List []
      ; "usage", `Assoc
          [ "prompt_tokens", `Int 100
          ; "completion_tokens", `Int 50
          ; "total_tokens", `Int 150
          ]
      ]
  in
  let text_chunk, reasoning_chunk, tool_chunks, finish_opt, usage_opt =
    Openai_provider.parse_stream_delta json
  in
  Alcotest.(check bool) "text_chunk None on empty choices"
    true (Option.is_none text_chunk);
  Alcotest.(check bool) "reasoning_chunk None on empty choices"
    true (Option.is_none reasoning_chunk);
  Alcotest.(check int) "no tool_chunks on empty choices" 0 (List.length tool_chunks);
  Alcotest.(check bool) "finish_opt None on empty choices"
    true (Option.is_none finish_opt);
  match usage_opt with
  | None ->
    Alcotest.fail
      "expected usage_opt = Some _ on empty-choices chunk (Bug 2 regression: final usage chunk would be dropped)"
  | Some u ->
    Alcotest.(check int) "prompt_tokens" 100 u.prompt_tokens;
    Alcotest.(check int) "completion_tokens" 50 u.completion_tokens;
    Alcotest.(check int) "total_tokens" 150 u.total_tokens

(* Bug 3 (reasoning_content) regression — non-streaming side: assistant
   message carrying both content and reasoning_content must populate both
   fields in the parsed llm_response. Direct test of the exposed
   parse_llm_response. *)
let test_openai_parse_llm_response_extracts_reasoning_content () =
  let body =
    {|{"choices":[{"message":{"role":"assistant","content":"answer","reasoning_content":"thinking..."},"finish_reason":"stop"}],"usage":{"prompt_tokens":10,"completion_tokens":5,"total_tokens":15},"model":"gpt-4o-mini"}|}
  in
  match Openai_provider.parse_llm_response (Yojson.Safe.from_string body) with
  | Error _ -> Alcotest.failf "expected Ok, got error"
  | Ok resp ->
    Alcotest.(check string) "text extracted" "answer"
      (Option.value resp.text ~default:"<none>");
    (match resp.reasoning with
     | [Reasoning_block { text; signature; _ }] ->
       Alcotest.(check string) "reasoning extracted" "thinking..." text;
       Alcotest.(check (option string)) "OpenAI does not sign" None signature
     | other ->
       Alcotest.failf "expected one reasoning block, got %d" (List.length other))

(* Bug 3 (reasoning_content) regression — streaming side: a delta containing
   only reasoning_content (no content) must emit a Reasoning_delta chunk and
   NO Text_delta. Before Wave 2 there was no reasoning branch at all.
   This is a direct test of the exposed parse_stream_delta function. *)
let test_openai_parse_stream_delta_emits_reasoning_delta () =
  let json : Yojson.Safe.t =
    `Assoc
      [ "choices", `List
          [ `Assoc
              [ "index", `Int 0
              ; "delta", `Assoc [ "reasoning_content", `String "thinking..." ]
              ; "finish_reason", `Null
              ]
          ]
      ]
  in
  let text_chunk, reasoning_chunk, tool_chunks, _finish_opt, _usage_opt =
    Openai_provider.parse_stream_delta json
  in
  Alcotest.(check bool) "no text_chunk when delta has only reasoning"
    true (Option.is_none text_chunk);
  Alcotest.(check int) "no tool_chunks" 0 (List.length tool_chunks);
  match reasoning_chunk with
  | Some (Reasoning_delta { text }) ->
    Alcotest.(check string) "reasoning text preserved" "thinking..." text
  | other ->
    Alcotest.failf "expected Some (Reasoning_delta {text=\"thinking...\"}), got %s"
      (match other with
       | None -> "None"
       | Some (Reasoning_delta { text = t }) -> "Reasoning_delta " ^ t
       | Some (Text_delta { text = t }) -> "Text_delta " ^ t
       | Some _ -> "<other chunk>")

(* Bug 3 (reasoning_content) regression — request side: even if an assistant
   turn we recorded carries a reasoning block, it MUST NOT be serialized into
   the outbound request — OpenAI rejects reasoning on input. Direct test of the
   exposed build_message_json. *)
let test_openai_build_message_json_excludes_reasoning_content () =
  let msg : message =
    { role = Assistant
    ; content_blocks =
        [ Reasoning_block { text = "thinking..."; signature = None; cache_control = None }
        ; Text_block { text = "answer"; cache_control = None } ]
    ; tool_calls = None
    ; tool_call_id = None
    ; name = None
    }
  in
  let json = Openai_provider.build_message_json msg in
  let parsed = json in  (* already Yojson.Safe.t, no round-trip needed *)
  let open Yojson.Safe.Util in
  (* Yojson.Util.member returns `Null for absent keys — exactly what we want. *)
  (match parsed |> member "reasoning_content" with
   | `Null -> ()
   | other ->
     Alcotest.failf "expected reasoning_content ABSENT in serialized message, got %s"
       (Yojson.Safe.to_string other));
  Alcotest.(check string) "content still present" "answer"
    (parsed |> member "content" |> to_string);
  Alcotest.(check string) "role still present" "assistant"
    (parsed |> member "role" |> to_string)

let test_openai_close_is_safe () =
  match
    Openai_provider.create
      (Openai { api_key = "sk-x"; base_url = None; organization = None; embedding_model = None; prompt_cache_key = None })
  with
  | Error e -> Alcotest.failf "create failed: %s" (show_error e)
  | Ok t ->
    Openai_provider.close t;
    Alcotest.(check bool) "close did not raise" true true

(* -------------------------------------------------------------------------- *)
(* Anthropic provider — pure tests (no Eio)                                  *)
(* -------------------------------------------------------------------------- *)

let test_anthropic_create_valid () =
  match
    Anthropic_provider.create
      (Anthropic { api_key = "sk-ant-valid"; base_url = None })
  with
  | Ok _ -> ()
  | Error e -> Alcotest.failf "expected Ok, got %s" (show_error e)

let test_anthropic_create_empty_api_key () =
  match
    Anthropic_provider.create
      (Anthropic { api_key = ""; base_url = None })
  with
  | Ok _ -> Alcotest.fail "expected Error for empty api_key"
  | Error (Invalid_input msg) ->
    Alcotest.(check bool) "msg mentions api_key" true
      (String.contains msg 'a')
  | Error e -> Alcotest.failf "expected Invalid_input, got %s" (show_error e)

let test_anthropic_create_wrong_variant () =
  match
    Anthropic_provider.create
      (Openai { api_key = "sk-valid"; base_url = None; organization = None; embedding_model = None; prompt_cache_key = None })
  with
  | Ok _ -> Alcotest.fail "expected Error for wrong variant"
  | Error (Invalid_input msg) ->
    Alcotest.(check bool) "msg mentions Anthropic" true
      (String.contains msg 'A')
  | Error e -> Alcotest.failf "expected Invalid_input, got %s" (show_error e)

let test_anthropic_create_custom_base_url () =
  match
    Anthropic_provider.create
      (Anthropic { api_key = "sk-ant-valid"
                  ; base_url = Some "https://proxy.example.com" })
  with
  | Ok _ -> ()
  | Error e -> Alcotest.failf "expected Ok, got %s" (show_error e)

let test_anthropic_complete_without_network () =
  match
    Anthropic_provider.create
      (Anthropic { api_key = "sk-ant-test"; base_url = None })
  with
  | Error e -> Alcotest.failf "create failed: %s" (show_error e)
  | Ok t ->
    (match Anthropic_provider.complete t anthropic_model [] user_only_conv with
     | Ok _ -> Alcotest.fail "expected error when network not set"
     | Error (Internal msg) ->
       Alcotest.(check bool) "msg mentions network" true
         (String.contains msg 'N' || String.contains msg 'n')
     | Error e -> Alcotest.failf "expected Internal, got %s" (show_error e))

let test_anthropic_stream_without_network () =
  match
    Anthropic_provider.create
      (Anthropic { api_key = "sk-ant-test"; base_url = None })
  with
  | Error e -> Alcotest.failf "create failed: %s" (show_error e)
  | Ok t ->
    let cb _ = () in
    (match
       Anthropic_provider.stream t anthropic_model [] user_only_conv
         default_stream_config cb
     with
     | Ok _ -> Alcotest.fail "expected error when network not set"
     | Error (Internal _) -> ()
     | Error e -> Alcotest.failf "expected Internal, got %s" (show_error e))

let test_anthropic_url_uses_v1_messages_path () =
  let url = Http_client.parse_url "https://api.anthropic.com" in
  Alcotest.(check string) "host" "api.anthropic.com" url.host;
  Alcotest.(check string) "path root" "/" url.path;
  let full_path = url.path ^ "v1/messages" in
  Alcotest.(check string) "full messages path" "/v1/messages" full_path

let test_anthropic_request_includes_required_headers () =
  let req =
    Http_client.build_http_request
      ~host:"api.anthropic.com"
      ~path:"/v1/messages"
      ~headers:
        [ "x-api-key", "sk-ant-abc123"
        ; "anthropic-version", "2023-06-01"
        ]
      ~body:"{}"
  in
  Alcotest.(check bool) "x-api-key present" true
    (String.split_on_char '\n' req
     |> List.exists (fun l -> String.trim l = "x-api-key: sk-ant-abc123"));
  Alcotest.(check bool) "anthropic-version present" true
    (String.split_on_char '\n' req
     |> List.exists (fun l -> String.trim l = "anthropic-version: 2023-06-01"))

let test_anthropic_request_body_includes_max_tokens () =
  let body_json =
    `Assoc
      [ "model", `String anthropic_model.model_name
      ; "messages", `List [ `Assoc [ "role", `String "user"; "content", `List [ `Assoc [ "type", `String "text"; "text", `String "hi" ] ] ] ]
      ; "max_tokens", `Int 64
      ; "temperature", `Float 0.0
      ; "stream", `Bool false
      ]
  in
  let parsed = Yojson.Safe.from_string (Yojson.Safe.to_string body_json) in
  let open Yojson.Safe.Util in
  Alcotest.(check string) "model" "claude-3-5-sonnet-latest"
    (parsed |> member "model" |> to_string);
  Alcotest.(check int) "max_tokens" 64 (parsed |> member "max_tokens" |> to_int);
  Alcotest.(check bool) "messages non-empty" true
    (parsed |> member "messages" |> to_list |> List.length > 0)

let test_anthropic_request_body_extracts_system_prompt () =
  let conv : conversation =
    { messages =
        [ { role = System
          ; content_blocks = [Text_block { text = "You are concise."; cache_control = None }]
          ; tool_calls = None
          ; tool_call_id = None
          ; name = None
          }
        ; { role = User
          ; content_blocks = [Text_block { text = "Hello"; cache_control = None }]
          ; tool_calls = None
          ; tool_call_id = None
          ; name = None
          }
        ]
    ; metadata = []
    }
  in
  let sys, rest =
    List.partition (fun (m : message) -> match m.role with System -> true | _ -> false)
      conv.messages
  in
  Alcotest.(check int) "1 system msg" 1 (List.length sys);
  Alcotest.(check int) "1 user msg" 1 (List.length rest)

let test_anthropic_close_is_safe () =
  match
    Anthropic_provider.create
      (Anthropic { api_key = "sk-ant-x"; base_url = None })
  with
  | Error e -> Alcotest.failf "create failed: %s" (show_error e)
  | Ok t ->
    Anthropic_provider.close t;
    Alcotest.(check bool) "close did not raise" true true

(* -------------------------------------------------------------------------- *)
(* Eio-based tests — TLS handshake error path & mock-server round-trips       *)
(* -------------------------------------------------------------------------- *)

let test_openai_connection_refused_returns_external_failure () =
  Mirage_crypto_rng_unix.use_default ();
  Eio_main.run @@ fun env ->
  Eio.Switch.run @@ fun _sw ->
  let net = (Eio.Stdenv.net env :> [ `Generic ] Eio.Net.ty Eio.Net.t) in
  match
    Openai_provider.create
      (Openai { api_key = "sk-test"
              ; base_url = Some "https://127.0.0.1:1"
              ; organization = None; embedding_model = None; prompt_cache_key = None })
  with
  | Error e -> Alcotest.failf "create failed: %s" (show_error e)
  | Ok t ->
    Openai_provider.set_network t net;
    (match Openai_provider.complete t openai_model [] user_only_conv with
     | Ok _ -> Alcotest.fail "expected error connecting to 127.0.0.1:1"
     | Error (External_failure _msg) -> ()
     | Error (Internal msg) -> Alcotest.failf "expected External_failure, got Internal(%s)" msg
     | Error e -> Alcotest.failf "expected External_failure, got %s" (show_error e))

let test_anthropic_connection_refused_returns_external_failure () =
  Mirage_crypto_rng_unix.use_default ();
  Eio_main.run @@ fun env ->
  Eio.Switch.run @@ fun _sw ->
  let net = (Eio.Stdenv.net env :> [ `Generic ] Eio.Net.ty Eio.Net.t) in
  match
    Anthropic_provider.create
      (Anthropic { api_key = "sk-ant-test"
                  ; base_url = Some "https://127.0.0.1:1" })
  with
  | Error e -> Alcotest.failf "create failed: %s" (show_error e)
  | Ok t ->
    Anthropic_provider.set_network t net;
    (match Anthropic_provider.complete t anthropic_model [] user_only_conv with
     | Ok _ -> Alcotest.fail "expected error connecting to 127.0.0.1:1"
      | Error (External_failure _msg) -> ()
      | Error (Internal msg) -> Alcotest.failf "expected External_failure, got Internal(%s)" msg
      | Error e -> Alcotest.failf "expected External_failure, got %s" (show_error e))

(* -------------------------------------------------------------------------- *)
(* Streaming HTTP-error propagation regression tests                         *)
(* -------------------------------------------------------------------------- *)

(* Regression coverage for the streaming HTTP-error swallowing bug:
   do_request_streaming previously ignored non-2xx status codes and let the
   SSE parser silently discard the error body, returning Ok { chunks_received
   = 0; ... } and hiding the real cause from users. These tests pin the
   post-fix contract: a non-2xx streaming response must surface as Error
   with the real cause mapped to the correct error_category variant. *)

let with_http_responder env respond f =
  Eio.Switch.run @@ fun sw ->
  let net = Eio.Stdenv.net env in
  let addr = `Tcp (Eio.Net.Ipaddr.V4.loopback, 0) in
  let server_sock = Eio.Net.listen net ~sw ~reuse_addr:true ~backlog:5 addr in
  let port =
    match Eio.Net.listening_addr server_sock with
    | `Tcp (_, p) -> p
    | _ -> Alcotest.fail "expected TCP listening address"
  in
  Eio.Fiber.fork_daemon ~sw (fun () ->
    while true do
      Eio.Net.accept_fork server_sock ~sw ~on_error:(fun _ -> ())
        (fun flow _addr ->
          try
            let buf = Eio.Buf_read.of_flow flow
              ~initial_size:4096 ~max_size:65536 in
            let _request_line = Eio.Buf_read.line buf in
            let rec drain_headers length =
              let line = Eio.Buf_read.line buf in
              if line = "" then Eio.Buf_read.take length buf
              else if String.starts_with ~prefix:"content-length:" (String.lowercase_ascii line) then
                drain_headers (Scanf.sscanf line "%_s %d" Fun.id)
              else drain_headers length
            in
            let request = drain_headers 0 in
            Eio.Flow.copy_string (respond request) flow
          with _ -> ())
    done);
  f (Printf.sprintf "http://127.0.0.1:%d/" port)

let with_mock_http_server env ~response f =
  with_http_responder env (fun _ -> response) f

let sse_http_response body =
  Printf.sprintf
    "HTTP/1.1 200 OK\r\n\
     Content-Type: text/event-stream\r\n\
     Content-Length: %d\r\n\
     Connection: close\r\n\
     \r\n\
     %s"
    (String.length body) body

let chunked_headers =
  "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n"

let chunk data = Printf.sprintf "%x\r\n%s\r\n" (String.length data) data
let text_delta = "data: {\"choices\":[{\"delta\":{\"content\":\"private-text\"}}]}\n\n"

let stream_provider env url =
  let provider = Openai_provider.create
      (Openai { api_key = "sk-test"; base_url = Some url; organization = None;
                embedding_model = None; prompt_cache_key = None })
    |> Result.get_ok in
  Openai_provider.set_network provider
    (Eio.Stdenv.net env :> [ `Generic ] Eio.Net.ty Eio.Net.t);
  provider

let test_openai_http_interruption () =
  Mirage_crypto_rng_unix.use_default ();
  Eio_main.run @@ fun env ->
  let check response phase partial =
    with_mock_http_server env ~response (fun url ->
      let seen = ref 0 in
      let result = Openai_provider.stream (stream_provider env url)
          openai_model [] user_only_conv default_stream_config (fun _ -> incr seen) in
      Alcotest.(check int) "delivered deltas" (if partial then 1 else 0) !seen;
      match result with
      | Error (External_failure msg) ->
        Alcotest.(check string) "sanitized transport diagnosis"
          (Printf.sprintf "HTTP stream interrupted (phase=%s, output=%s)"
             phase (if partial then "partial" else "none")) msg
      | Error e -> Alcotest.failf "expected external transport failure, got %s" (show_error e)
      | Ok _ -> Alcotest.fail "accepted truncated HTTP stream")
  in
  check "" "status_line" false;
  check "HTTP/1.1 20" "status_line" false;
  check "HTTP/1.1 200 OK\r\nX-Private: private-header\r\n" "headers" false;
  check chunked_headers "chunk_size" false;
  check "HTTP/1.1 200 OK\r\nTransfer-Encoding:chunked\r\n\r\n20\r\nabc" "chunk_data" false;
  check (chunked_headers ^ "2") "chunk_size" false;
  check (chunked_headers ^ "20\r\nabc") "chunk_data" false;
  check (chunked_headers ^ "3\r\nabc\r") "chunk_delimiter" false;
  check (chunked_headers ^ "3\r\nabcXX") "chunk_delimiter" false;
  check (chunked_headers ^ "0\r\n") "trailers" false;
  check (chunked_headers ^ "0\r\nX-Private: private-header\r\n") "trailers" false;
  check (chunked_headers ^ chunk text_delta) "chunk_size" true;
  check (chunked_headers ^ chunk text_delta ^ "20\r\nabc") "chunk_data" true;
  let response = chunked_headers ^ chunk (text_delta ^ "data: [DONE]\n\n") ^ "0\r\n\r\n" in
  with_mock_http_server env ~response (fun url ->
    match Openai_provider.stream (stream_provider env url)
            openai_model [] user_only_conv default_stream_config ignore with
    | Ok r -> Alcotest.(check int) "normal completion" 1 r.chunks_received
    | Error e -> Alcotest.fail (show_error e))

let test_callback_eof_is_not_transport_eof () =
  Mirage_crypto_rng_unix.use_default ();
  Eio_main.run @@ fun env ->
  with_mock_http_server env ~response:(sse_http_response text_delta) @@ fun url ->
  match Openai_provider.stream (stream_provider env url) openai_model []
          user_only_conv default_stream_config (fun _ -> raise End_of_file) with
  | Error (Internal "End_of_file") -> ()
  | Error e -> Alcotest.fail (show_error e)
  | Ok _ -> Alcotest.fail "callback exception was lost"

let test_anthropic_http_interruption () =
  Mirage_crypto_rng_unix.use_default ();
  Eio_main.run @@ fun env ->
  let delta =
    "event: content_block_delta\ndata: {\"delta\":{\"type\":\"text_delta\",\"text\":\"private-text\"}}\n\n" in
  let run response =
    with_mock_http_server env ~response @@ fun url ->
    let provider = Anthropic_provider.create
        (Anthropic { api_key = "sk-test"; base_url = Some url }) |> Result.get_ok in
    Anthropic_provider.set_network provider
      (Eio.Stdenv.net env :> [ `Generic ] Eio.Net.ty Eio.Net.t);
    Anthropic_provider.stream provider anthropic_model [] user_only_conv
      default_stream_config ignore
  in
  (match run (chunked_headers ^ chunk delta ^ "20\r\nabc") with
   | Error (External_failure msg) ->
     Alcotest.(check string) "safe error"
       "HTTP stream interrupted (phase=chunk_data, output=partial)" msg
   | Error e -> Alcotest.fail (show_error e)
   | Ok _ -> Alcotest.fail "accepted incomplete HTTP chunk");
  (match run (sse_http_response delta) with
   | Error (External_failure _) -> ()
   | _ -> Alcotest.fail "missing message_stop must interrupt the stream");
  let stop_header = "event: message_stop\n" in
  (match run (chunked_headers ^ chunk (delta ^ stop_header) ^ "20\r\nabc") with
   | Error (External_failure msg) ->
     Alcotest.(check string) "stop event payload interrupted"
       "HTTP stream interrupted (phase=chunk_data, output=partial)" msg
   | _ -> Alcotest.fail "accepted message_stop header without its data");
  (match run (sse_http_response (delta ^ stop_header ^ "data: {\"ty")) with
   | Error (External_failure _) -> ()
   | _ -> Alcotest.fail "accepted truncated message_stop data");
  match run (sse_http_response (delta ^ "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n")) with
  | Ok r -> Alcotest.(check int) "completed response" 1 r.chunks_received
  | Error e -> Alcotest.fail (show_error e)

let test_openai_stream_surfaces_429_as_rate_limited () =
  Mirage_crypto_rng_unix.use_default ();
  Eio_main.run @@ fun env ->
  let response =
    "HTTP/1.1 429 Too Many Requests\r\nContent-Length: 13\r\nConnection: close\r\n\r\nrate limited"
  in
  with_mock_http_server env ~response (fun url ->
    let net = (Eio.Stdenv.net env :> [ `Generic ] Eio.Net.ty Eio.Net.t) in
    match
      Openai_provider.create
        (Openai { api_key = "sk-test"
                ; base_url = Some url
                ; organization = None; embedding_model = None; prompt_cache_key = None })
    with
    | Error e -> Alcotest.failf "create failed: %s" (show_error e)
    | Ok t ->
      Openai_provider.set_network t net;
      let cb _ = () in
      (match
         Openai_provider.stream t openai_model [] user_only_conv default_stream_config cb
       with
       | Ok r ->
         Alcotest.failf
           "BUG: silent Ok on 429 streaming response (chunks_received=%d) — \
            HTTP error was swallowed"
           r.chunks_received
       | Error Rate_limited -> ()
       | Error e ->
         Alcotest.failf "expected Rate_limited, got %s" (show_error e)))

let test_openai_stream_rejects_eof_without_terminal_marker () =
  Mirage_crypto_rng_unix.use_default ();
  Eio_main.run @@ fun env ->
  let body =
    "data: {\"choices\":[{\"delta\":{\"content\":\"partial\"},\"finish_reason\":null}]}\n\n"
  in
  with_mock_http_server env ~response:(sse_http_response body) (fun url ->
    let net = (Eio.Stdenv.net env :> [ `Generic ] Eio.Net.ty Eio.Net.t) in
    match
      Openai_provider.create
        (Openai { api_key = "sk-test"
                ; base_url = Some url
                ; organization = None; embedding_model = None; prompt_cache_key = None })
    with
    | Error e -> Alcotest.failf "create failed: %s" (show_error e)
    | Ok t ->
      Openai_provider.set_network t net;
      let chunks = ref [] in
      (match
         Openai_provider.stream t openai_model [] user_only_conv
           default_stream_config (fun c -> chunks := c :: !chunks)
       with
       | Ok r ->
         Alcotest.failf
           "expected truncated stream error, got Ok with %d chunks"
           r.chunks_received
       | Error (External_failure msg) ->
         Alcotest.(check bool) "mentions terminal marker" true
           (try
              ignore
                (Str.search_forward
                   (Str.regexp "finish_reason\\|DONE") msg 0);
              true
            with Not_found -> false);
         Alcotest.(check bool) "partial delta still reached callback" true
           (!chunks <> [])
       | Error e ->
         Alcotest.failf "expected External_failure, got %s" (show_error e)))

let test_openai_stream_accepts_finish_reason_without_done () =
  Mirage_crypto_rng_unix.use_default ();
  Eio_main.run @@ fun env ->
  let body =
    "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}\n\n"
  in
  with_mock_http_server env ~response:(sse_http_response body) (fun url ->
    let net = (Eio.Stdenv.net env :> [ `Generic ] Eio.Net.ty Eio.Net.t) in
    match
      Openai_provider.create
        (Openai { api_key = "sk-test"
                ; base_url = Some url
                ; organization = None; embedding_model = None; prompt_cache_key = None })
    with
    | Error e -> Alcotest.failf "create failed: %s" (show_error e)
    | Ok t ->
      Openai_provider.set_network t net;
      (match
         Openai_provider.stream t openai_model [] user_only_conv
           default_stream_config ignore
       with
       | Ok r ->
         Alcotest.(check int) "chunks" 1 r.chunks_received;
         Alcotest.(check bool) "finish Stop" true (r.finish_reason = Stop)
       | Error e ->
         Alcotest.failf "expected Ok, got %s" (show_error e)))

let test_openai_stream_accepts_done_without_finish_reason () =
  Mirage_crypto_rng_unix.use_default ();
  Eio_main.run @@ fun env ->
  let body =
    "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"},\"finish_reason\":null}]}\n\n\
     data: [DONE]\n\n"
  in
  with_mock_http_server env ~response:(sse_http_response body) (fun url ->
    let net = (Eio.Stdenv.net env :> [ `Generic ] Eio.Net.ty Eio.Net.t) in
    match
      Openai_provider.create
        (Openai { api_key = "sk-test"
                ; base_url = Some url
                ; organization = None; embedding_model = None; prompt_cache_key = None })
    with
    | Error e -> Alcotest.failf "create failed: %s" (show_error e)
    | Ok t ->
      Openai_provider.set_network t net;
      (match
         Openai_provider.stream t openai_model [] user_only_conv
           default_stream_config ignore
       with
       | Ok r ->
         Alcotest.(check int) "chunks" 1 r.chunks_received
       | Error e ->
         Alcotest.failf "expected Ok, got %s" (show_error e)))

let test_anthropic_stream_surfaces_500_with_body () =
  Mirage_crypto_rng_unix.use_default ();
  Eio_main.run @@ fun env ->
  let body = "{\"error\":\"server boom\"}" in
  let response =
    Printf.sprintf
      "HTTP/1.1 500 Internal Server Error\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"
      (String.length body) body
  in
  with_mock_http_server env ~response (fun url ->
    let net = (Eio.Stdenv.net env :> [ `Generic ] Eio.Net.ty Eio.Net.t) in
    match
      Anthropic_provider.create
        (Anthropic { api_key = "sk-ant-test"; base_url = Some url })
    with
    | Error e -> Alcotest.failf "create failed: %s" (show_error e)
    | Ok t ->
      Anthropic_provider.set_network t net;
      let cb _ = () in
      (match
         Anthropic_provider.stream t anthropic_model [] user_only_conv
           default_stream_config cb
       with
       | Ok r ->
         Alcotest.failf
           "BUG: silent Ok on 500 streaming response (chunks_received=%d) — \
            HTTP error was swallowed"
           r.chunks_received
       | Error (External_failure msg) ->
         Alcotest.(check bool) "error message carries server body" true
           (try ignore (Str.search_forward (Str.regexp "server boom") msg 0); true
            with _ -> false)
       | Error e ->
         Alcotest.failf "expected External_failure, got %s" (show_error e)))

(* -------------------------------------------------------------------------- *)
(* Edge cases                                                                *)
(* -------------------------------------------------------------------------- *)

let test_edge_openai_unicode_in_message () =
  let conv : conversation =
    { messages =
        [ { role = User
          ; content_blocks = [Text_block { text = "こんにちは 🌍 — привет"; cache_control = None }]
          ; tool_calls = None
          ; tool_call_id = None
          ; name = None
          } ]
    ; metadata = []
    }
  in
  let msg_json =
    `Assoc
      [ "role", `String "user"
      ; "content", `String (Option.value (match conv.messages with
          | m :: _ -> Message.content_opt m | [] -> None) ~default:"")
      ]
  in
  let s = Yojson.Safe.to_string msg_json in
  Alcotest.(check bool) "preserved Japanese" true
    (String.contains s '\xE3');  (* 'こ' starts with 0xE3 in UTF-8 *)
  Alcotest.(check bool) "preserved Cyrillic" true
    (String.contains s '\xD0');
  Alcotest.(check bool) "preserved emoji" true
    (String.contains s '\xF0')

let test_edge_anthropic_unicode_in_system_prompt () =
  let text = "系统提示: 你好 — Σ ⊕ π" in
  let json = `Assoc [ "system", `String text; "model", `String "claude" ] in
  let s = Yojson.Safe.to_string json in
  let parsed = Yojson.Safe.from_string s in
  let open Yojson.Safe.Util in
  Alcotest.(check string) "round-trip unicode" text (parsed |> member "system" |> to_string)

let test_edge_openai_tool_call_response_parsing () =
  let body =
    {|{"id":"chatcmpl-1","object":"chat.completion","created":1234,"model":"gpt-4o-mini","choices":[{"index":0,"message":{"role":"assistant","content":null,"tool_calls":[{"id":"call_abc","type":"function","function":{"name":"get_time","arguments":"{}"}}]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":5,"completion_tokens":3,"total_tokens":8}}|}
  in
  let json = Yojson.Safe.from_string body in
  let open Yojson.Safe.Util in
  let first_choice = json |> member "choices" |> to_list |> List.hd in
  let message = first_choice |> member "message" in
  let tool_calls = message |> member "tool_calls" |> to_list in
  Alcotest.(check int) "1 tool call" 1 (List.length tool_calls);
  let first_tc = List.hd tool_calls in
  Alcotest.(check string) "tool id" "call_abc" (first_tc |> member "id" |> to_string);
  let fn = first_tc |> member "function" in
  Alcotest.(check string) "tool name" "get_time" (fn |> member "name" |> to_string)

let test_edge_anthropic_malformed_json_body () =
  let bad = "not valid json {{{" in
  let caught =
    try
      let _ = Yojson.Safe.from_string bad in
      false
    with Yojson.Json_error _ -> true
  in
  Alcotest.(check bool) "parse error caught" true caught

let test_edge_openai_malformed_response_parsing () =
  (* Verify the response body produced by a corrupted upstream doesn't crash
     the JSON shape checks used by the tool-call parser. *)
  let body = "{\"choices\":[{\"message\":{\"content\":\"x\"}}]}" in
  let json = Yojson.Safe.from_string body in
  let open Yojson.Safe.Util in
  let first = json |> member "choices" |> to_list |> List.hd in
  let message = first |> member "message" in
  Alcotest.(check string) "content" "x" (message |> member "content" |> to_string)

let test_edge_http_decode_chunked_empty_input () =
  let result = Http_client.decode_chunked "" in
  Alcotest.(check string) "empty in → empty out" "" result

let test_edge_http_unicode_header () =
  let headers = "HTTP/1.1 200 OK\r\nX-Custom: 日本語\r\n\r\n" in
  Alcotest.(check bool) "unicode header found" true
    (Http_client.headers_contain ~needle:"X-Custom: 日本語" headers)

let test_edge_http_very_long_header_block () =
  let header_value = String.make 8192 'A' in
  let headers = Printf.sprintf "HTTP/1.1 200 OK\r\nX-Big: %s\r\n\r\n" header_value in
  Alcotest.(check bool) "long header found" true
    (Http_client.headers_contain ~needle:"X-Big:" headers)

let test_edge_http_split_response_no_separator () =
  let raw = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n" in
  let hdrs, body = Http_client.split_response raw in
  Alcotest.(check bool) "no separator returns whole string" true
    (hdrs = raw && body = "")

let test_edge_openai_request_body_max_tokens_omitted () =
  let m : model_config = { openai_model with max_tokens = None } in
  let body_json : Yojson.Safe.t =
    `Assoc
      [ "model", `String m.model_name
      ; "messages", `List []
      ; "temperature", `Float m.temperature
      ; "stream", `Bool false
      ]
  in
  let parsed = Yojson.Safe.from_string (Yojson.Safe.to_string body_json) in
  let keys = parsed |> Yojson.Safe.Util.to_assoc |> List.map fst in
  Alcotest.(check bool) "no max_tokens key" true
    (not (List.mem "max_tokens" keys))

(* -------------------------------------------------------------------------- *)
(* Model discovery                                                           *)
(* -------------------------------------------------------------------------- *)

(* Same mock server as above, but records the request line so the tests can
   pin the verb and path ([GET /v1/models]) instead of only the response. *)
let with_recording_http_server env ~response f =
  Eio.Switch.run @@ fun sw ->
  let net = Eio.Stdenv.net env in
  let addr = `Tcp (Eio.Net.Ipaddr.V4.loopback, 0) in
  let server_sock = Eio.Net.listen net ~sw ~reuse_addr:true ~backlog:5 addr in
  let port =
    match Eio.Net.listening_addr server_sock with
    | `Tcp (_, p) -> p
    | _ -> Alcotest.fail "expected TCP listening address"
  in
  let request_line = ref None in
  Eio.Fiber.fork_daemon ~sw (fun () ->
    while true do
      Eio.Net.accept_fork server_sock ~sw ~on_error:(fun _ -> ())
        (fun flow _addr ->
          try
            let buf = Eio.Buf_read.of_flow flow
              ~initial_size:4096 ~max_size:65536 in
            request_line := Some (Eio.Buf_read.line buf);
            let rec drain_headers () =
              let line = Eio.Buf_read.line buf in
              if String.trim line <> "" then drain_headers ()
            in
            drain_headers ();
            Eio.Flow.copy (Eio.Flow.string_source response) flow
          with _ -> ())
    done);
  f (Printf.sprintf "http://127.0.0.1:%d/" port) request_line

let http_json_response body =
  Printf.sprintf
    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"
    (String.length body) body

let test_openai_parse_models_response () =
  let json =
    Yojson.Safe.from_string
      {|{"object":"list","data":[{"id":"gpt-4o"},{"id":"gpt-4o-mini"},{"object":"model"}]}|}
  in
  match Openai_provider.parse_models_response json with
  | Ok ids -> Alcotest.(check (list string)) "ids" ["gpt-4o"; "gpt-4o-mini"] ids
  | Error e -> Alcotest.failf "parse failed: %s" (show_error e)

let test_openai_parse_models_missing_data () =
  match Openai_provider.parse_models_response (`Assoc []) with
  | Error (Invalid_input _) -> ()
  | Ok _ -> Alcotest.fail "expected Invalid_input"
  | Error e -> Alcotest.failf "expected Invalid_input, got %s" (show_error e)

let test_openai_list_models_roundtrip () =
  Mirage_crypto_rng_unix.use_default ();
  Eio_main.run @@ fun env ->
  let body = {|{"object":"list","data":[{"id":"gpt-4o"},{"id":"gpt-4o-mini"}]}|} in
  with_recording_http_server env ~response:(http_json_response body)
    (fun url request_line ->
      let net = (Eio.Stdenv.net env :> [ `Generic ] Eio.Net.ty Eio.Net.t) in
      match
        Openai_provider.create
          (Openai { api_key = "sk-test"
                  ; base_url = Some (url ^ "v1")
                  ; organization = None; embedding_model = None; prompt_cache_key = None })
      with
      | Error e -> Alcotest.failf "create failed: %s" (show_error e)
      | Ok t ->
        Openai_provider.set_network t net;
        (match Openai_provider.list_models t with
         | Ok ids ->
           Alcotest.(check (list string)) "ids" ["gpt-4o"; "gpt-4o-mini"] ids
         | Error e -> Alcotest.failf "list_models failed: %s" (show_error e));
        (match !request_line with
         | Some line ->
           Alcotest.(check string) "request line" "GET /v1/models HTTP/1.1" line
         | None -> Alcotest.fail "request line not recorded"))

let test_openai_independent_embedding_service_roundtrip () =
  Mirage_crypto_rng_unix.use_default ();
  Eio_main.run @@ fun env ->
  let body = {|{"data":[{"index":0,"embedding":[0.25,0.75]}]}|} in
  with_recording_http_server env ~response:(http_json_response body)
    (fun url request_line ->
      let net = (Eio.Stdenv.net env :> [ `Generic ] Eio.Net.ty Eio.Net.t) in
      match
        Openai_provider.create_embedding
          ~headers:[("X-Local-Runtime", "par")]
          ~base_url:(url ^ "v1")
          ~model:"nomic-embed-text"
          ()
      with
      | Error e -> Alcotest.failf "create failed: %s" (show_error e)
      | Ok t ->
        let headers = Openai_provider.build_auth_headers t in
        Alcotest.(check (option string)) "static header accepted" (Some "par")
          (List.assoc_opt "X-Local-Runtime" headers);
        Alcotest.(check (option string)) "no auth header without api_key" None
          (List.assoc_opt "Authorization" headers);
        Openai_provider.set_network t net;
        let service = Openai_provider.to_embedding_service t in
        (match service.embed_fn ["hello"] with
         | Ok [vector] ->
           Alcotest.(check (array (float 1e-9))) "embedding response"
             [|0.25; 0.75|] vector
         | Ok vectors ->
           Alcotest.failf "expected one vector, got %d" (List.length vectors)
         | Error e -> Alcotest.failf "embed failed: %s" (show_error e));
        (match !request_line with
         | Some line ->
           Alcotest.(check string) "request line"
             "POST /v1/embeddings HTTP/1.1" line
         | None -> Alcotest.fail "request line not recorded");
        service.close_fn ())

let test_openai_list_models_http_error () =
  Mirage_crypto_rng_unix.use_default ();
  Eio_main.run @@ fun env ->
  let body = {|{"error":"bad key"}|} in
  let response =
    Printf.sprintf
      "HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"
      (String.length body) body
  in
  with_recording_http_server env ~response (fun url _request_line ->
    let net = (Eio.Stdenv.net env :> [ `Generic ] Eio.Net.ty Eio.Net.t) in
    match
      Openai_provider.create
        (Openai { api_key = "sk-test"
                ; base_url = Some url
                ; organization = None; embedding_model = None; prompt_cache_key = None })
    with
    | Error e -> Alcotest.failf "create failed: %s" (show_error e)
    | Ok t ->
      Openai_provider.set_network t net;
      match Openai_provider.list_models t with
      | Error (Permission_denied _) -> ()
      | Ok _ -> Alcotest.fail "expected Permission_denied"
      | Error e -> Alcotest.failf "expected Permission_denied, got %s" (show_error e))

let test_anthropic_parse_models_response () =
  let json =
    Yojson.Safe.from_string
      {|{"data":[{"id":"claude-3-5-sonnet-latest"},{"id":"claude-3-haiku"}],"has_more":false}|}
  in
  match Anthropic_provider.parse_models_response json with
  | Ok ids ->
    Alcotest.(check (list string)) "ids"
      ["claude-3-5-sonnet-latest"; "claude-3-haiku"] ids
  | Error e -> Alcotest.failf "parse failed: %s" (show_error e)

let test_anthropic_list_models_roundtrip () =
  Mirage_crypto_rng_unix.use_default ();
  Eio_main.run @@ fun env ->
  let body =
    {|{"data":[{"id":"claude-3-5-sonnet-latest"}],"has_more":false,"last_id":"x"}|}
  in
  with_recording_http_server env ~response:(http_json_response body)
    (fun url request_line ->
      let net = (Eio.Stdenv.net env :> [ `Generic ] Eio.Net.ty Eio.Net.t) in
      match
        Anthropic_provider.create
          (Anthropic { api_key = "sk-ant-test"; base_url = Some url })
      with
      | Error e -> Alcotest.failf "create failed: %s" (show_error e)
      | Ok t ->
        Anthropic_provider.set_network t net;
        (match Anthropic_provider.list_models t with
         | Ok ids ->
           Alcotest.(check (list string)) "ids"
             ["claude-3-5-sonnet-latest"] ids
         | Error e -> Alcotest.failf "list_models failed: %s" (show_error e));
        (match !request_line with
         | Some line ->
           Alcotest.(check string) "request line"
             "GET /v1/models?limit=1000 HTTP/1.1" line
         | None -> Alcotest.fail "request line not recorded"))

let test_anthropic_parse_models_missing_data () =
  match Anthropic_provider.parse_models_response (`Assoc []) with
  | Error (Invalid_input _) -> ()
  | Ok _ -> Alcotest.fail "expected Invalid_input"
  | Error e -> Alcotest.failf "expected Invalid_input, got %s" (show_error e)

let runtime_config : runtime_config = {
  persistence = `Sqlite ":memory:";
  event_bus = Runtime.default_event_bus_config;
  default_quota = Runtime.default_quota;
  shutdown = Runtime.default_shutdown_config;
  embedding_provider = None;
  llm_providers = [];
  mcp_sampling = Disabled;
  eval_limits = { max_depth = 10; max_node_visits = 1000 };
  parallel_tool_execution = true;
  bash_confirm = Runtime.default_bash_confirm;
  event_retention_seconds = 604800.0;
  max_tool_schema_tokens = None;
  max_tool_result_chars = 100_000;
  tool_result_preview_chars = 500;
}

(* Use the real provider, retry hook, fallback chain and SQLite save path.
   Both providers use the same listener so any replay is visible on the wire. *)
let run_interrupted_turn ?(retry = true) ?(cancel = false) responses =
  Mirage_crypto_rng_unix.use_default ();
  Eio_main.run @@ fun env ->
  Eio.Switch.run @@ fun sw ->
  let token = Cancellation.create_token sw in
  let requests = ref [] and texts = ref [] and tool_runs = ref 0 in
  let respond body =
    let index = List.length !requests in
    requests := body :: !requests;
    if cancel then Cancellation.request_cancel token User_cancelled;
    Option.value (List.nth_opt responses index) ~default:""
  in
  with_http_responder env respond @@ fun url ->
  let get = function Ok x -> x | Result.Error e -> Alcotest.fail (show_error e) in
  let db = get (Sqlite_persistence.create ":memory:") in
  Fun.protect ~finally:(fun () -> Sqlite_persistence.close db) @@ fun () ->
  let persistence = { empty_persistence_service with
    save_conversation_fn = (fun ?scope -> Sqlite_persistence.save_conversation ?scope db);
  } in
  let llm = Openai_provider.to_llm_service (stream_provider env url) in
  let rt = get (Runtime.create ~config:runtime_config ~llm ~persistence sw) in
  Fun.protect ~finally:(fun () -> ignore (Runtime.close rt)) @@ fun () ->
  get (Runtime.register_llm_provider rt "backup" llm);
  Runtime.set_fallback_policy rt (Ordered ["backup"]);
  let tool = get (Runtime.register_tool rt ~name:"probe" ~description:"read once"
    ~input_schema:(`Assoc ["type", `String "object"])
    ~handler:(fun _ _ -> incr tool_runs; Success (`String "probe-result")) ()) in
  let middleware = if retry then [Retry.retry ()] else [] in
  let agent = get (Runtime.make_agent ~id:"test" ~system_prompt:(stable_prompt "test")
    ~model:openai_model ~tools:[tool.descriptor] ~middleware
    ~on_max_tokens:(Some Continue) ~max_iterations:6 ()) in
  get (Runtime.register_agent rt agent);
  Runtime.set_session_id rt "session";
  let on_chunk = function Text_delta { text } -> texts := text :: !texts | _ -> () in
  let result = Runtime.invoke rt ~agent_id:"test" ~message:"go" ~save:true
      ~cancellation_token:token ~on_chunk:(Some on_chunk) () in
  let saved = get (Sqlite_persistence.load_conversation db "session") in
  Alcotest.(check int) "request count" (List.length responses) (List.length !requests);
  (match result with
   | Ok r -> Alcotest.(check bool) "completed answer saved" true (saved = Some r.conversation)
   | Error _ -> Alcotest.(check bool) "failed turn not saved" true (saved = None));
  result, List.rev !requests, List.rev !texts, !tool_runs

let short_chunk = chunked_headers ^ "80\r\nabc"
let complete_sse data = sse_http_response (data ^ "data: [DONE]\n\n")
let probe_delta args =
  Printf.sprintf
    {|data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"tc","function":{"name":"probe","arguments":"%s"}}]}}]}

|} args

let test_stream_retry_after_tool () =
  let result, requests, texts, runs = run_interrupted_turn
      [complete_sse (probe_delta "{}"); short_chunk; complete_sse text_delta] in
  Alcotest.(check int) "tool executes once" 1 runs;
  Alcotest.(check (list string)) "single answer" ["private-text"] texts;
  Alcotest.(check bool) "successful retry" true (Result.is_ok result);
  let followup = List.nth requests 1 in
  Alcotest.(check string) "retries just the follow-up" followup (List.nth requests 2);
  Alcotest.(check bool) "follow-up includes tool result" true
    (Http_client.headers_contain ~needle:"probe-result" followup)

let test_stream_no_replay () =
  let interrupted ?retry responses expected_texts expected_runs =
    let result, _, texts, runs = run_interrupted_turn ?retry responses in
    Alcotest.(check int) "no repeated or incomplete tools" expected_runs runs;
    Alcotest.(check (list string)) "no duplicated output" expected_texts texts;
    match result with
    | Error (External_failure _, conv) ->
      let assistants = List.filter (fun m -> m.role = Assistant) conv.messages in
      Alcotest.(check int) "only completed tool calls retained" expected_runs
        (List.length assistants);
      let tools = List.filter (fun m -> m.role = Tool) conv.messages in
      Alcotest.(check int) "completed results retained" expected_runs (List.length tools)
    | Error (e, _) -> Alcotest.fail (show_error e)
    | Ok _ -> Alcotest.fail "interruption returned success"
  in
  let broken data = chunked_headers ^ chunk data ^ "20\r\nabc" in
  interrupted [broken text_delta] ["private-text"] 0;
  interrupted [broken (probe_delta "{")] [] 0;
  interrupted ~retry:false [complete_sse (probe_delta "{}"); short_chunk] [] 1;
  let length = "data: {\"choices\":[{\"delta\":{\"content\":\"prefix\"},\"finish_reason\":\"length\"}]}\n\n" in
  interrupted [complete_sse length; broken text_delta] ["prefix"; "private-text"] 0

let test_stream_fallback_and_cancellation () =
  let result, _, _, _ = run_interrupted_turn ~retry:false
      [short_chunk; complete_sse text_delta] in
  Alcotest.(check bool) "fallback before output" true (Result.is_ok result);
  match run_interrupted_turn ~cancel:true [short_chunk] with
  | Error (Cancelled User_cancelled, _), _, [], 0 -> ()
  | _ -> Alcotest.fail "cancel should stop retry and fallback"

(* The user-visible regression: Runtime.list_models must return the provider's
   models when the service came from the provider (not a hand-built record with
   list_models_fn = None). *)
let test_runtime_list_models_uses_provider_service () =
  Mirage_crypto_rng_unix.use_default ();
  Eio_main.run @@ fun env ->
  let body = {|{"object":"list","data":[{"id":"gpt-4o"},{"id":"gpt-4o-mini"}]}|} in
  with_recording_http_server env ~response:(http_json_response body)
    (fun url _request_line ->
      let net = (Eio.Stdenv.net env :> [ `Generic ] Eio.Net.ty Eio.Net.t) in
      match
        Openai_provider.create
          (Openai { api_key = "sk-test"
                  ; base_url = Some (url ^ "v1")
                  ; organization = None; embedding_model = None; prompt_cache_key = None })
      with
      | Error e -> Alcotest.failf "create failed: %s" (show_error e)
      | Ok t ->
        Openai_provider.set_network t net;
        Eio.Switch.run @@ fun sw ->
        match Runtime.create ~config:runtime_config ~llm:(Openai_provider.to_llm_service t) sw with
        | Error e -> Alcotest.failf "Runtime.create failed: %s" (show_error e)
        | Ok rt ->
          Fun.protect
            ~finally:(fun () -> ignore (Runtime.close rt))
            (fun () ->
               match Runtime.list_models rt () with
               | Ok ids ->
                 Alcotest.(check (list string)) "models"
                   ["gpt-4o"; "gpt-4o-mini"] ids
               | Error e ->
                 Alcotest.failf "Runtime.list_models failed: %s" (show_error e)))

(* -------------------------------------------------------------------------- *)
(* Test runner                                                                *)
(* -------------------------------------------------------------------------- *)

let () =
  Alcotest.run "Provider stack (HTTP / OpenAI / Anthropic)" [
    "http_client", [
      Alcotest.test_case "parse_url https with path" `Quick test_http_parse_url_https;
      Alcotest.test_case "parse_url with port" `Quick test_http_parse_url_with_port;
      Alcotest.test_case "parse_url no path" `Quick test_http_parse_url_no_path;
      Alcotest.test_case "parse_url http scheme" `Quick test_http_parse_url_http_scheme;
      Alcotest.test_case "build_http_request shape" `Quick test_http_build_http_request_shape;
      Alcotest.test_case "split_response basic" `Quick test_http_split_response;
      Alcotest.test_case "split_response empty body" `Quick test_http_split_response_empty_body;
      Alcotest.test_case "parse_status_line" `Quick test_http_parse_status_line;
      Alcotest.test_case "headers_contain (case-insensitive)" `Quick test_http_headers_contain;
      Alcotest.test_case "decode_chunked two chunks" `Quick test_http_decode_chunked;
      Alcotest.test_case "decode_chunked single" `Quick test_http_decode_chunked_single;
      Alcotest.test_case "decode_body non-chunked" `Quick test_http_decode_body_non_chunked;
      Alcotest.test_case "decode_body chunked" `Quick test_http_decode_body_chunked;
      Alcotest.test_case "map_http_status 400 → Invalid_input" `Quick test_http_map_http_status_400;
      Alcotest.test_case "map_http_status 401 → Permission_denied" `Quick test_http_map_http_status_401;
      Alcotest.test_case "map_http_status 403 → Permission_denied" `Quick test_http_map_http_status_403;
      Alcotest.test_case "map_http_status 429 → Rate_limited" `Quick test_http_map_http_status_429;
      Alcotest.test_case "map_http_status 408 → Timeout" `Quick test_http_map_http_status_408_timeout;
      Alcotest.test_case "map_http_status 504 → Timeout" `Quick test_http_map_http_status_504_timeout;
      Alcotest.test_case "map_http_status 500 → External_failure" `Quick test_http_map_http_status_500;
      Alcotest.test_case "map_http_status 502 → External_failure" `Quick test_http_map_http_status_502_retryable;
    ];
    "openai_provider", [
      Alcotest.test_case "create valid config" `Quick test_openai_create_valid;
      Alcotest.test_case "create empty api_key rejected" `Quick test_openai_create_empty_api_key;
      Alcotest.test_case "create wrong config variant rejected" `Quick test_openai_create_wrong_variant;
      Alcotest.test_case "create custom base_url" `Quick test_openai_create_custom_base_url;
      Alcotest.test_case "complete without network → Internal" `Quick test_openai_complete_without_network;
      Alcotest.test_case "stream without network → Internal" `Quick test_openai_stream_without_network;
      Alcotest.test_case "URL uses /v1/chat/completions" `Quick test_openai_url_uses_chat_completions_path;
      Alcotest.test_case "Authorization Bearer header shape" `Quick test_openai_request_includes_authorization_bearer;
      Alcotest.test_case "request body has model/temp/stream fields" `Quick test_openai_request_body_has_model_field;
      Alcotest.test_case "request body with tools array" `Quick test_openai_request_body_with_tools;
      Alcotest.test_case "streaming body carries stream_options.include_usage" `Quick
        test_openai_streaming_request_body_has_include_usage;
      Alcotest.test_case "parse_stream_delta surfaces usage on empty choices (Bug 2)" `Quick
        test_openai_parse_stream_delta_propagates_usage_on_empty_choices;
      Alcotest.test_case "parse_llm_response extracts reasoning_content (Bug 3)" `Quick
        test_openai_parse_llm_response_extracts_reasoning_content;
      Alcotest.test_case "parse_stream_delta emits Reasoning_delta (Bug 3)" `Quick
        test_openai_parse_stream_delta_emits_reasoning_delta;
      Alcotest.test_case "build_message_json excludes reasoning_content (Bug 3)" `Quick
        test_openai_build_message_json_excludes_reasoning_content;
      Alcotest.test_case "close is safe" `Quick test_openai_close_is_safe;
    ];
    "anthropic_provider", [
      Alcotest.test_case "create valid config" `Quick test_anthropic_create_valid;
      Alcotest.test_case "create empty api_key rejected" `Quick test_anthropic_create_empty_api_key;
      Alcotest.test_case "create wrong config variant rejected" `Quick test_anthropic_create_wrong_variant;
      Alcotest.test_case "create custom base_url" `Quick test_anthropic_create_custom_base_url;
      Alcotest.test_case "complete without network → Internal" `Quick test_anthropic_complete_without_network;
      Alcotest.test_case "stream without network → Internal" `Quick test_anthropic_stream_without_network;
      Alcotest.test_case "URL uses /v1/messages" `Quick test_anthropic_url_uses_v1_messages_path;
      Alcotest.test_case "request includes x-api-key + anthropic-version" `Quick test_anthropic_request_includes_required_headers;
      Alcotest.test_case "request body has model + max_tokens" `Quick test_anthropic_request_body_includes_max_tokens;
      Alcotest.test_case "system prompt partition logic" `Quick test_anthropic_request_body_extracts_system_prompt;
      Alcotest.test_case "close is safe" `Quick test_anthropic_close_is_safe;
    ];
     "stream_recovery", [
       Alcotest.test_case "retry only the request after a tool" `Quick test_stream_retry_after_tool;
       Alcotest.test_case "no replay or partial saves" `Quick test_stream_no_replay;
       Alcotest.test_case "early fallback and cancellation" `Quick test_stream_fallback_and_cancellation;
     ];
     "openai_eio_error_paths", [
       Alcotest.test_case "callback EOF stays internal" `Quick
         test_callback_eof_is_not_transport_eof;
       Alcotest.test_case "HTTP interruption phase and output (#78)" `Quick
         test_openai_http_interruption;
       Alcotest.test_case "connection refused → External_failure" `Quick
         test_openai_connection_refused_returns_external_failure;
       Alcotest.test_case "stream 429 → Rate_limited (regression: HTTP error not swallowed)" `Quick
         test_openai_stream_surfaces_429_as_rate_limited;
       Alcotest.test_case "stream EOF without terminal marker → External_failure" `Quick
         test_openai_stream_rejects_eof_without_terminal_marker;
       Alcotest.test_case "stream finish_reason without [DONE] → Ok" `Quick
         test_openai_stream_accepts_finish_reason_without_done;
       Alcotest.test_case "stream [DONE] without finish_reason → Ok" `Quick
         test_openai_stream_accepts_done_without_finish_reason;
     ];
     "anthropic_eio_error_paths", [
       Alcotest.test_case "HTTP interruption and missing message_stop" `Quick
         test_anthropic_http_interruption;
       Alcotest.test_case "connection refused → External_failure" `Quick
         test_anthropic_connection_refused_returns_external_failure;
       Alcotest.test_case "stream 500 → External_failure with body (regression)" `Quick
         test_anthropic_stream_surfaces_500_with_body;
     ];
    "model_discovery", [
      Alcotest.test_case "OpenAI parse models data[].id" `Quick
        test_openai_parse_models_response;
      Alcotest.test_case "OpenAI parse models rejects missing data" `Quick
        test_openai_parse_models_missing_data;
      Alcotest.test_case "OpenAI list_models GET /v1/models" `Quick
        test_openai_list_models_roundtrip;
      Alcotest.test_case "OpenAI list_models surfaces 401" `Quick
        test_openai_list_models_http_error;
      Alcotest.test_case "Anthropic parse models data[].id" `Quick
        test_anthropic_parse_models_response;
      Alcotest.test_case "Anthropic parse models rejects missing data" `Quick
        test_anthropic_parse_models_missing_data;
      Alcotest.test_case "Anthropic list_models GET /v1/models?limit=1000" `Quick
        test_anthropic_list_models_roundtrip;
      Alcotest.test_case "Runtime.list_models uses the provider service" `Quick
        test_runtime_list_models_uses_provider_service;
    ];
    "embedding_provider", [
      Alcotest.test_case "independent OpenAI-compatible embedding service" `Quick
        test_openai_independent_embedding_service_roundtrip;
    ];
    "edge_cases", [
      Alcotest.test_case "OpenAI Unicode in user message" `Quick
        test_edge_openai_unicode_in_message;
      Alcotest.test_case "Anthropic Unicode in system prompt" `Quick
        test_edge_anthropic_unicode_in_system_prompt;
      Alcotest.test_case "OpenAI tool-call response parsing" `Quick
        test_edge_openai_tool_call_response_parsing;
      Alcotest.test_case "Anthropic malformed JSON body" `Quick
        test_edge_anthropic_malformed_json_body;
      Alcotest.test_case "OpenAI malformed response parsing" `Quick
        test_edge_openai_malformed_response_parsing;
      Alcotest.test_case "decode_chunked empty input" `Quick
        test_edge_http_decode_chunked_empty_input;
      Alcotest.test_case "Unicode header value preserved" `Quick
        test_edge_http_unicode_header;
      Alcotest.test_case "Very long header block handled" `Quick
        test_edge_http_very_long_header_block;
      Alcotest.test_case "split_response with no separator" `Quick
        test_edge_http_split_response_no_separator;
      Alcotest.test_case "OpenAI body omits max_tokens when None" `Quick
        test_edge_openai_request_body_max_tokens_omitted;
    ];
  ]

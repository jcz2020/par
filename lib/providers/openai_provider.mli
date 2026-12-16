open Types

type t

val create : llm_provider_config -> (t, error_category) result

val create_embedding :
  ?api_key:string ->
  ?headers:(string * string) list ->
  base_url:string ->
  model:string ->
  unit ->
  (t, error_category) result
(** Construct an embedding client independent of any chat provider. The
    endpoint must expose the OpenAI-compatible [POST embeddings] route at
    [base_url], including any [/v1] suffix. [api_key] is optional so local
    services can use static headers or no authentication. Call
    {!set_network} before use. *)

val complete :
  t -> model_config -> tool_descriptor list -> conversation ->
  (llm_response, error_category) result

val embed :
  t -> string list -> (float array list, error_category) result

val list_models : t -> (string list, error_category) result
(** [GET {base_url}/models]. Works for OpenAI and OpenAI-compatible endpoints
    (including Ollama's [/v1/models]). Model discovery for
    {!Runtime.list_models}. *)

(** Parse an OpenAI /models response body. Exposed for unit testing. *)
val parse_models_response : Yojson.Safe.t -> (string list, error_category) result

(** Parse an OpenAI /embeddings response body. Exposed for unit testing. *)
val parse_embeddings_response : Yojson.Safe.t -> (float array list, error_category) result

val complete_structured :
  t -> model_config -> tool_descriptor list -> conversation ->
  Yojson.Safe.t ->
  (llm_response, error_category) result

val stream :
  t -> model_config -> tool_descriptor list -> conversation -> stream_config ->
  (llm_response_chunk -> unit) ->
  (stream_complete, error_category) result

val close : t -> unit

val to_llm_service : t -> llm_service
(** Complete [llm_service] for [Runtime.create] / [Runtime.register_llm_provider].
    Includes [list_models_fn] and [complete_structured_fn], so a host does not
    have to hand-build the record (GitHub #42). *)

val to_embedding_service : t -> embedding_service
(** Complete [embedding_service] for [Runtime.create ~embeddings] or
    [Sqlite_memory]. Call {!set_network} on the provider first. *)

val set_network : t -> [ `Generic] Eio.Net.ty Eio.Net.t -> unit

val build_auth_headers : t -> (string * string) list
(** The auth/static header layer for a request. Exposed for unit testing:
    custom headers from [Custom] override the default Authorization /
    organization entries case-insensitively. *)

(** Parse a single OpenAI streaming chunk (one entry from the `data:` lines of
    the SSE stream). Returns the optional text delta, the optional reasoning
    delta, the list of tool-call chunks (start and/or delta), the optional
    finish reason, and the optional usage update. Exposed for unit testing;
    production callers go through [stream]. *)
val parse_stream_delta : ?tc_id_map:(string, string) Hashtbl.t -> Yojson.Safe.t ->
  (llm_response_chunk option * llm_response_chunk option *
   llm_response_chunk list *
   finish_reason option * usage_stats option)

(** Normalize a JSON Schema for OpenAI strict mode. OpenAI strict mode silently
    forces: (1) `additionalProperties:false` on every object subschema,
    (2) all properties into the `required` array, (3) `const:X` → `enum:[X]`.
    This function applies the same transformations locally so the user can see
    what is being sent via the second return value (list of transformation
    descriptions). Returns `(normalized_schema, transformations)` where the
    list is empty when no changes were needed.

    Local to OpenAI — Anthropic strict mode does not rewrite schemas the same
    way. See Oracle D5 / v0.4.8 WU-3. *)
val normalize_for_openai_strict : Yojson.Safe.t -> Yojson.Safe.t * string list

(** Build the JSON request body for an OpenAI chat completion call. Exposed
    for unit testing the request-body contract (e.g., stream_options.include_usage
    presence, prompt_cache_key handling, tools serialization). Production
    callers go through [complete] / [stream]. *)
val build_request_body :
  model_config:model_config ->
  tools:tool_descriptor list ->
  conversation:conversation ->
  stream:bool ->
  ?response_schema:Yojson.Safe.t ->
  ?prompt_cache_key:string ->
  unit ->
  string

(** Parse an OpenAI chat completion response body (non-streaming) into an
    [llm_response]. Exposed for unit testing the response-parsing contract
    (e.g., reasoning_content extraction, tool_calls extraction, usage parsing).
    Production callers go through [complete]. *)
val parse_llm_response : Yojson.Safe.t -> (llm_response, error_category) result

(** Serialize a single [message] to its OpenAI JSON representation for the
    [messages] array of a chat completion request. Exposed for unit testing
    the message-serialization contract (e.g., verifying that
    reasoning_content is deliberately omitted from the outbound request —
    o1/o3 reject it on input). Production callers go through
    [build_request_body]. *)
val build_message_json : message -> Yojson.Safe.t

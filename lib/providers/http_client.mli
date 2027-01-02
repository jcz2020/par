type parsed_url = { host : string; port : int; path : string; use_tls : bool }

type http_error =
  | Invalid_input of string
  | Permission_denied of string
  | Rate_limited
  | Timeout
  | External_failure of string

val parse_url : string -> parsed_url

val parsed_url_of_uri : Uri.t -> parsed_url
(** Exact host/port/path form, without [parse_url]'s trailing-slash
    normalization. *)

val build_http_request :
  host:string -> path:string -> headers:(string * string) list -> body:string -> string

val build_http_get :
  host:string -> path:string -> headers:(string * string) list -> string
(** Build a bodyless GET request. Used by model discovery ([GET /models]). *)

val split_response : string -> string * string

val parse_status_line : string -> int

val headers_contain : needle:string -> string -> bool

val decode_chunked : string -> string

val decode_body : string -> string -> string

val map_http_status : int -> string -> http_error

val tls_config : Tls.Config.client lazy_t

type owned_response = {
  status : int;
  headers : (string * string) list;
  body : string;
}

val do_request_to_buffer :
  ?resolved_addr:Eio.Net.Sockaddr.stream ->
  [ `Generic ] Eio.Net.ty Eio.Net.t ->
  parsed_url ->
  string ->
  timeout:float ->
  owned_response
(** One owned-socket exchange. Returns the decoded body (Content-Length or
    chunked), the header list, and the status. Registers the invoke's
    cancellation hook. Raises [Failure "HTTP request timed out..."] on the
    timeout. If [resolved_addr] is supplied, the socket connects directly to
    that validated address without resolving [parsed_url.host] again; the URL
    host is still used for Host and TLS SNI. *)

val do_stream :
  ?resolved_addr:Eio.Net.Sockaddr.stream ->
  ?max_line_bytes:int ->
  ?max_chunk_bytes:int ->
  ?max_body_bytes:int ->
  [ `Generic ] Eio.Net.ty Eio.Net.t ->
  parsed_url ->
  string ->
  idle_timeout:float ->
  (status:int ->
   headers:(string * string) list ->
   read_line:(unit -> string option) ->
   'a) ->
  'a
(** Streaming variant: status and headers are parsed before the body; the
    callback pulls decoded lines. Used by MCP HTTP for JSON and SSE bodies.
    [resolved_addr] pins the connection to a previously validated address
    without re-running DNS. Line and chunk limits default to 1 MiB and are
    enforced before growing or allocating their buffers. [max_body_bytes]
    optionally caps decoded body bytes across the whole stream. *)

val do_request :
  ?resolved_addr:Eio.Net.Sockaddr.stream ->
  [ `Generic] Eio.Net.ty Eio.Net.t -> parsed_url -> string -> string

exception Http_status_error of int * string
exception Stream_interrupted of string
(** An HTTP stream read failed before the frame was complete. The payload
    names the read phase and never includes wire data. *)

val stream_interruption_message : phase:string -> chunks:int -> string
(** Describe a transport interruption using the number of deltas already
    delivered to the provider's callback. *)

val do_request_streaming :
  ?resolved_addr:Eio.Net.Sockaddr.stream ->
  ?max_line_bytes:int ->
  ?max_chunk_bytes:int ->
  ?max_body_bytes:int ->
  [ `Generic] Eio.Net.ty Eio.Net.t ->
  parsed_url ->
  string ->
  (status:int ->
   headers:string ->
   read_line:(unit -> string option) ->
   'a) ->
  'a

val do_request_streaming_with_flow :
  ?max_line_bytes:int ->
  ?max_chunk_bytes:int ->
  ?max_body_bytes:int ->
  _ Eio.Flow.source ->
  (status:int ->
   headers:string ->
   read_line:(unit -> string option) ->
   'a) ->
  'a

val set_clock : 'a -> unit
val set_request_timeout : float -> unit

val with_timeout_for :
  timeout:float -> Eio.Switch.t -> (unit -> 'a) -> 'a

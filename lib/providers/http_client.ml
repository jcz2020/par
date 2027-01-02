(* HTTP client utilities shared across LLM providers.
   Self-contained — no dependency on Types. *)

(* -------------------------------------------------------------------------- *)
(* URL parsing                                                                *)
(* -------------------------------------------------------------------------- *)

type parsed_url = { host : string; port : int; path : string; use_tls : bool }

let parse_url url =
  let use_tls, without_proto =
    if String.starts_with ~prefix:"https://" url then
      (true, String.sub url 8 (String.length url - 8))
    else if String.starts_with ~prefix:"http://" url then
      (false, String.sub url 7 (String.length url - 7))
    else (true, url)
  in
  let host_part, path =
    match String.index_opt without_proto '/' with
    | Some i ->
      (String.sub without_proto 0 i,
       String.sub without_proto i (String.length without_proto - i))
    | None -> (without_proto, "/")
  in
  let host, port =
    match String.rindex_opt host_part ':' with
    | Some i ->
      ( String.sub host_part 0 i,
        int_of_string
          (String.sub host_part (i + 1) (String.length host_part - i - 1)) )
    | None -> (host_part, if use_tls then 443 else 80)
  in
  let path = if String.ends_with ~suffix:"/" path then path else path ^ "/" in
  { host; port; path; use_tls }

(* -------------------------------------------------------------------------- *)
(* HTTP request building                                                      *)
(* -------------------------------------------------------------------------- *)

(* Exact URL form: unlike [parse_url], [path_and_query] is not normalized
   with a trailing slash. User-supplied endpoints (MCP, webhooks) need this. *)
let parsed_url_of_uri (uri : Uri.t) : parsed_url =
  let use_tls = match Uri.scheme uri with Some "https" -> true | _ -> false in
  let host = Option.value (Uri.host uri) ~default:"" in
  let port = match Uri.port uri with
    | Some port -> port
    | None -> if use_tls then 443 else 80
  in
  let path = match Uri.path_and_query uri with "" -> "/" | path -> path in
  { host; port; path; use_tls }

(* Headers owned by the HTTP framing. A caller-supplied value for one of these
   would produce a duplicate line, so they are dropped from the custom layers. *)
let transport_managed_headers = ["host"; "content-length"; "connection"]

let build_http_request ~host ~path ~headers ~body =
  (* W3C propagation: every provider request carries the active span. Absent
     (empty list) when the host injected no tracer. Per-invoke headers sit
     between the provider's static headers and tracing. *)
  let headers =
    Http_headers.merge
      [ headers; Http_headers.current (); Tracing.outgoing_headers () ]
    |> List.filter (fun (name, _) ->
           not (List.mem (String.lowercase_ascii name)
                  transport_managed_headers))
  in
  let has_header wanted =
    List.exists
      (fun (name, _) -> String.lowercase_ascii name = wanted)
      headers
  in
  let content_type =
    if has_header "content-type" then ""
    else "Content-Type: application/json\r\n"
  in
  let custom_headers =
    List.map (fun (k, v) -> Printf.sprintf "%s: %s\r\n" k v) headers
    |> String.concat ""
  in
  Printf.sprintf
    "POST %s HTTP/1.1\r\n\
     Host: %s\r\n\
     %s\
     %s\
     Content-Length: %d\r\n\
     Connection: close\r\n\
     \r\n\
     %s"
    path host custom_headers content_type (String.length body) body

let build_http_get ~host ~path ~headers =
  let headers =
    Http_headers.merge
      [ headers; Http_headers.current (); Tracing.outgoing_headers () ]
    |> List.filter (fun (name, _) ->
           not (List.mem (String.lowercase_ascii name)
                  transport_managed_headers))
  in
  let has_accept =
    List.exists
      (fun (name, _) -> String.lowercase_ascii name = "accept")
      headers
  in
  let accept =
    if has_accept then "" else "Accept: application/json\r\n"
  in
  let custom_headers =
    List.map (fun (k, v) -> Printf.sprintf "%s: %s\r\n" k v) headers
    |> String.concat ""
  in
  Printf.sprintf
    "GET %s HTTP/1.1\r\n\
     Host: %s\r\n\
     %s\
     %s\
     Connection: close\r\n\
     \r\n"
    path host custom_headers accept

(* -------------------------------------------------------------------------- *)
(* HTTP response parsing                                                      *)
(* -------------------------------------------------------------------------- *)

let split_response data =
  let sep = "\r\n\r\n" in
  let sep_len = String.length sep in
  let data_len = String.length data in
  let rec find i =
    if i + sep_len > data_len then data_len
    else if String.sub data i sep_len = sep then i
    else find (i + 1)
  in
  let header_end = find 0 in
  let headers = String.sub data 0 header_end in
  let body =
    if header_end + sep_len < data_len then
      String.sub data (header_end + sep_len) (data_len - header_end - sep_len)
    else ""
  in
  (headers, body)

let parse_status_line header_data =
  let line_end =
    match String.index_opt header_data '\r' with Some i -> i | None -> String.length header_data
  in
  let status_line = String.sub header_data 0 line_end in
  match String.split_on_char ' ' status_line with
  | _ :: code :: _ -> int_of_string code
  | _ -> 0

let headers_contain ~needle headers =
  let lower = String.lowercase_ascii headers in
  let lneedle = String.lowercase_ascii needle in
  let nlen = String.length lneedle in
  let hlen = String.length lower in
  let rec search i =
    if i + nlen > hlen then false
    else String.sub lower i nlen = lneedle || search (i + 1)
  in
  nlen = 0 || search 0

let decode_chunked data =
  let buf = Buffer.create 4096 in
  let pos = ref 0 in
  let len = String.length data in
  let skip_crlf () =
    if !pos < len && Char.equal (String.get data !pos) '\r' then incr pos;
    if !pos < len && Char.equal (String.get data !pos) '\n' then incr pos
  in
  let read_chunk_size () =
    let start = !pos in
    while !pos < len && not (Char.equal (String.get data !pos) '\r') do incr pos done;
    let hex = String.sub data start (!pos - start) in
    skip_crlf ();
    int_of_string ("0x" ^ hex)
  in
  ( try
      while !pos < len do
        let size = read_chunk_size () in
        if size = 0 then raise Exit;
        if !pos + size > len then raise Exit;
        Buffer.add_substring buf data !pos size;
        pos := !pos + size;
        skip_crlf ()
      done
    with Exit -> () );
  Buffer.contents buf

let decode_body headers raw_body =
  if headers_contain ~needle:"transfer-encoding: chunked" headers then
    decode_chunked raw_body
  else raw_body

(* -------------------------------------------------------------------------- *)
(* HTTP status → error mapping                                                *)
(* -------------------------------------------------------------------------- *)

type http_error =
  | Invalid_input of string
  | Permission_denied of string
  | Rate_limited
  | Timeout
  | External_failure of string

let map_http_status status body =
  match status with
  | 400 -> Invalid_input body
  | 401 -> Permission_denied "Invalid API key"
  | 403 -> Permission_denied body
  | 429 -> Rate_limited
  | 408 | 504 -> Timeout
  | s when s >= 500 -> External_failure (Printf.sprintf "Server error %d: %s" s body)
  | s -> External_failure (Printf.sprintf "Unexpected HTTP %d: %s" s body)

(* -------------------------------------------------------------------------- *)
(* TLS setup                                                                  *)
(* -------------------------------------------------------------------------- *)

(* The trust store is loaded by [Tls_client.config], which fails closed: a
   missing or unreadable CA bundle aborts the connection instead of silently
   accepting any certificate. *)
let tls_config = Tls_client.config

let clock_ref : Obj.t option ref = ref None

let set_clock (c : 'a) =
  clock_ref := Some (Obj.repr c);
  Http_timeout.set_clock c

let request_timeout = ref 60.0

let set_request_timeout s = request_timeout := s

(* Per-call total timeout. Same cancellation mechanism as [with_timeout], but
   the timeout is supplied by the caller instead of the global
   [request_timeout]. This lets modules that don't own the global setting
   (MCP transport, fetch_url builtin) apply their own per-call budget.
   If [clock_ref] is [None], the timeout is a no-op (request proceeds without
   a deadline), matching the existing [with_timeout] behavior. *)
let with_timeout_for ~timeout sw f =
  match !clock_ref with
  | None -> f ()
  | Some clock_obj ->
    let clock = (Obj.obj clock_obj : _ Eio.Time.clock_ty Eio.Resource.t) in
    Eio.Fiber.fork_daemon ~sw (fun () ->
      Eio.Time.sleep clock timeout;
      Eio.Switch.fail sw
        (Failure (Printf.sprintf "HTTP request timed out after %.0fs" timeout));
      `Stop_daemon);
    f ()

(* -------------------------------------------------------------------------- *)
(* Owned-socket HTTP transport (PAR-9km)                                      *)
(*                                                                            *)
(* cohttp-eio's wrapped socket read ignores Eio cancellation, so a stalled    *)
(* provider cannot be interrupted. We own the socket here: cancellation and   *)
(* timeouts call [Eio.Flow.shutdown flow `All], which wakes the blocked read. *)
(* Requests already send [Connection: close], so one exchange per socket is   *)
(* all the providers need; no pool is kept.                                   *)
(* -------------------------------------------------------------------------- *)

let uri_of_url url path =
  let scheme = if url.use_tls then "https" else "http" in
  Uri.of_string (Printf.sprintf "%s://%s:%d%s" scheme url.host url.port path)

let connect_tcp ?resolved_addr ~sw net url =
  match resolved_addr with
  | Some addr ->
    (* The caller already performed DNS resolution and policy checks. Do not
       resolve [url.host] again: connecting to the validated address while
       keeping [url.host] for Host/SNI closes the DNS-rebinding window. *)
    Eio.Net.connect ~sw net addr
  | None ->
    let service = string_of_int url.port in
    let addrs = Eio.Net.getaddrinfo_stream net url.host ~service in
    let addr = match addrs with
      | addr :: _ -> addr
      | [] -> failwith (Printf.sprintf "HTTP: no address for %s:%d" url.host url.port)
    in
    Eio.Net.connect ~sw net addr

let shutdown_quietly flow =
  try Eio.Flow.shutdown flow `All with _ -> ()

(* Run one request/response exchange on a socket we own. [timeout] shuts the
   socket down when it expires; a registered cancel hook does the same when
   the invoke token is cancelled. *)
let with_owned_exchange ?resolved_addr ~sw ~net ~url ~request ~timeout f =
  let raw_socket = connect_tcp ?resolved_addr ~sw net url in
  let token =
    match Invoke_context.get_current () with
    | Some ctx -> ctx.Invoke_context.cancellation_token
    | None -> None
  in
  let unregister =
    match token with
    | Some tok ->
      Some (Cancellation.register_cancel_hook tok (fun () -> shutdown_quietly raw_socket))
    | None -> None
  in
  let timed_out = ref false in
  (match !clock_ref, timeout with
   | Some clock_obj, Some seconds ->
     let clock = (Obj.obj clock_obj : _ Eio.Time.clock_ty Eio.Resource.t) in
     ignore (Eio.Fiber.fork_daemon ~sw (fun () ->
       Eio.Time.sleep clock seconds;
       timed_out := true;
       shutdown_quietly raw_socket;
       `Stop_daemon))
   | _ -> ());
  let flow = ref None in
  Fun.protect
    ~finally:(fun () ->
      (match unregister with Some f -> f () | None -> ());
      (match !flow with
       | Some flow -> (try Eio.Flow.close flow with _ -> ())
       | None -> ());
      (try Eio.Flow.close raw_socket with _ -> ()))
    (fun () ->
       (* TLS handshake is itself a blocking read; register cancellation and the
          timeout before it. *)
       let connection =
         if url.use_tls then
           (Tls_client.connect ~cfg:(Lazy.force tls_config)
              (uri_of_url url "/") raw_socket
            :> [ Eio.Flow.two_way_ty | `Close ] Eio.Resource.t)
         else
           (raw_socket :> [ Eio.Flow.two_way_ty | `Close ] Eio.Resource.t)
       in
       flow := Some connection;
       Eio.Flow.copy_string request connection;
       let timeout_message () =
         match timeout with
         | Some seconds ->
           Printf.sprintf "HTTP request timed out after %.0fs" seconds
         | None -> "HTTP request timed out"
       in
       let result =
         try f connection with exn ->
           if !timed_out then failwith (timeout_message ()) else raise exn
       in
       if !timed_out then failwith (timeout_message ()) else result)

type owned_response = {
  status : int;
  headers : (string * string) list;
  body : string;
}

let strip_cr s =
  let n = String.length s in
  if n > 0 && s.[n - 1] = '\r' then String.sub s 0 (n - 1) else s

let read_header_list buf =
  let rec loop acc =
    let line = strip_cr (Eio.Buf_read.line buf) in
    if line = "" then List.rev acc
    else
      match String.index_opt line ':' with
      | Some i ->
        let k = String.trim (String.sub line 0 i) in
        let v = String.trim (String.sub line (i + 1) (String.length line - i - 1)) in
        if k = "" then loop acc else loop ((k, v) :: acc)
      | None -> loop acc
  in
  loop []

let header_value headers name =
  let name = String.lowercase_ascii name in
  List.find_map (fun (k, v) ->
    if String.lowercase_ascii k = name then Some v else None) headers

let read_owned_response flow =
  let buf = Eio.Buf_read.of_flow ~initial_size:65536
      ~max_size:(100 * 1024 * 1024) flow in
  let status = parse_status_line (strip_cr (Eio.Buf_read.line buf)) in
  let headers = read_header_list buf in
  let chunked =
    match header_value headers "transfer-encoding" with
    | Some v -> String.lowercase_ascii v |> fun v ->
      (try ignore (Str.search_forward (Str.regexp_string "chunked") v 0); true
       with Not_found -> false)
    | None -> false
  in
  let body =
    if status = 204 || status = 304 then ""
    else if chunked then decode_chunked (Eio.Buf_read.take_all buf)
    else match header_value headers "content-length" with
      | Some v ->
        (match int_of_string_opt (String.trim v) with
         | Some n when n >= 0 -> Eio.Buf_read.take n buf
         | _ -> Eio.Buf_read.take_all buf)
      | None -> Eio.Buf_read.take_all buf
  in
  { status; headers; body }

let do_request_to_buffer ?resolved_addr net url request ~timeout =
  Eio.Switch.run (fun sw ->
    with_owned_exchange ?resolved_addr ~sw ~net ~url ~request
      ~timeout:(Some timeout)
      read_owned_response)

(* -------------------------------------------------------------------------- *)

exception Http_status_error of int * string
exception Stream_interrupted of string

let stream_interruption_message ~phase ~chunks =
  Printf.sprintf "HTTP stream interrupted (phase=%s, output=%s)"
    phase (if chunks = 0 then "none" else "partial")

(* Only wrap reads. The caller's callback may itself raise End_of_file. *)
let read_frame phase f =
  try f () with
  | End_of_file | Eio.Io _ -> raise (Stream_interrupted phase)

let default_max_line_bytes = 1024 * 1024
let default_max_chunk_bytes = 1024 * 1024

let validate_stream_limits ~max_line_bytes ~max_chunk_bytes ~max_body_bytes =
  if max_line_bytes <= 0 then
    invalid_arg "max_line_bytes must be positive";
  if max_chunk_bytes <= 0 then
    invalid_arg "max_chunk_bytes must be positive";
  (match max_body_bytes with
   | Some limit when limit <= 0 ->
     invalid_arg "max_body_bytes must be positive"
   | _ -> ())

let stream_limit_exceeded resource limit =
  failwith
    (Printf.sprintf "HTTP stream %s exceeded limit of %d bytes"
       resource limit)

let account_stream_bytes max_body_bytes consumed count =
  match max_body_bytes with
  | Some limit when count > limit - !consumed ->
    stream_limit_exceeded "body" limit
  | Some _ -> consumed := !consumed + count
  | None -> consumed := !consumed + count

let buffer_limit max_line_bytes =
  if max_line_bytes > max_int - 2 then
    invalid_arg "max_line_bytes is too large";
  max_line_bytes + 2

let read_bounded_line buf ~max_line_bytes =
  match Eio.Buf_read.line buf with
  | exception Eio.Buf_read.Buffer_limit_exceeded ->
    stream_limit_exceeded "line" max_line_bytes
  | line ->
    if String.length line > max_line_bytes then
      stream_limit_exceeded "line" max_line_bytes;
    line

(* Buf_read.line returns the final unterminated fragment on EOF. This is
   valid for a close-delimited body, but never for HTTP framing. *)
let read_frame_line ?max_line_bytes phase buf =
  read_frame phase (fun () ->
    let line = match max_line_bytes with
      | None -> Eio.Buf_read.line buf
      | Some max_line_bytes -> read_bounded_line buf ~max_line_bytes
    in
    if Eio.Buf_read.eof_seen buf then raise End_of_file;
    line)

(* State-machine reader for chunked transfer-encoded SSE bodies.
   The [pending] buffer accumulates chunk data across boundaries so that
   a single SSE line split between two chunks is reassembled before
   being surfaced to the caller. *)
let read_chunked_line buf pending done_ref ~max_line_bytes
    ~max_chunk_bytes ~account_bytes : string option =
  let pending_line_length i =
    let content_length =
      if i > 0 && Buffer.nth pending (i - 1) = '\r' then i - 1 else i
    in
    if content_length > max_line_bytes then
      stream_limit_exceeded "line" max_line_bytes;
    content_length
  in
  let find_newline () =
    let length = Buffer.length pending in
    let rec loop i =
      if i = length then None
      else if Char.equal (Buffer.nth pending i) '\n' then Some i
      else loop (i + 1)
    in
    loop 0
  in
  let pop_line_from_pending () =
    match find_newline () with
    | Some i ->
      ignore (pending_line_length i);
      let line = Buffer.sub pending 0 i in
      let remaining = Buffer.length pending - i - 1 in
      let rest = Buffer.sub pending (i + 1) remaining in
      Buffer.clear pending;
      Buffer.add_string pending rest;
      let stripped =
        let n = String.length line in
        if n > 0 && line.[n - 1] = '\r' then String.sub line 0 (n - 1)
        else line
      in
      Some stripped
    | None ->
      ignore (pending_line_length (Buffer.length pending));
      None
  in
  let rec loop () =
    match pop_line_from_pending () with
    | Some _ as r -> r
    | None ->
      if !done_ref then
        if Buffer.length pending = 0 then None
        else begin
          let rest = Buffer.contents pending in
          Buffer.clear pending;
          let n = String.length rest in
          let content_length = if n > 0 && rest.[n - 1] = '\r' then n - 1 else n in
          if content_length > max_line_bytes then
            stream_limit_exceeded "line" max_line_bytes;
          let stripped =
            if n > 0 && rest.[n - 1] = '\r' then String.sub rest 0 (n - 1)
            else rest
          in
          Some stripped
        end
      else begin
        let raw_size_line = read_frame_line ~max_line_bytes "chunk_size" buf in
        let size_line =
          let line = match String.index_opt raw_size_line ';' with
            | Some i -> String.sub raw_size_line 0 i
            | None -> raw_size_line
          in
          let n = String.length line in
          if n > 0 && line.[n - 1] = '\r' then String.sub line 0 (n - 1)
          else line
        in
        let size =
          match int_of_string_opt ("0x" ^ String.trim size_line) with
          | Some size when size >= 0 -> size
          | _ -> failwith "HTTP stream contained an invalid chunk size"
        in
        if size = 0 then begin
          let rec read_trailers () =
            if read_frame_line ~max_line_bytes "trailers" buf <> "" then
              read_trailers ()
          in
          read_trailers ();
          done_ref := true;
          loop ()
        end else begin
          if size > max_chunk_bytes then
            stream_limit_exceeded "chunk" max_chunk_bytes;
          account_bytes size;
          let flow = Eio.Buf_read.as_flow buf in
          let cs = Cstruct.create size in
          read_frame "chunk_data" (fun () -> Eio.Flow.read_exact flow cs);
          let delimiter = read_frame "chunk_delimiter" (fun () -> Eio.Buf_read.take 2 buf) in
          if delimiter <> "\r\n" then raise (Stream_interrupted "chunk_delimiter");
          Buffer.add_string pending (Cstruct.to_string cs);
          loop ()
        end
      end
  in
  loop ()

let read_unchunked_line buf ~max_line_bytes : string option =
  try
    let line = read_bounded_line buf ~max_line_bytes in
    let n = String.length line in
    let stripped =
      if n > 0 && line.[n - 1] = '\r' then String.sub line 0 (n - 1)
      else line
    in
    Some stripped
  with
  | End_of_file -> None
  | Eio.Io _ -> raise (Stream_interrupted "body")

let make_stream_line_reader ~buf ~chunked ~max_line_bytes
    ~max_chunk_bytes ~max_body_bytes =
  let consumed = ref 0 in
  let account_bytes = account_stream_bytes max_body_bytes consumed in
  let pending = Buffer.create 4096 in
  let done_ref = ref false in
  if chunked then
    (fun () ->
       read_chunked_line buf pending done_ref ~max_line_bytes
         ~max_chunk_bytes ~account_bytes)
  else
    (fun () ->
       let before = Eio.Buf_read.consumed_bytes buf in
       match read_unchunked_line buf ~max_line_bytes with
       | None -> None
       | Some line ->
         let after = Eio.Buf_read.consumed_bytes buf in
         account_bytes (max 0 (after - before));
         Some line)

(* Streaming variant for MCP HTTP: the caller gets the parsed status and header
   list before the body is consumed. Non-2xx is not special-cased; the caller
   decides. *)
let do_stream ?resolved_addr ?(max_line_bytes = default_max_line_bytes)
    ?(max_chunk_bytes = default_max_chunk_bytes) ?max_body_bytes
    net url request ~idle_timeout k =
  validate_stream_limits ~max_line_bytes ~max_chunk_bytes ~max_body_bytes;
  Eio.Switch.run (fun sw ->
    with_owned_exchange ?resolved_addr ~sw ~net ~url ~request
      ~timeout:None (fun flow ->
      let buf = Eio.Buf_read.of_flow ~initial_size:4096
          ~max_size:(buffer_limit max_line_bytes) flow in
      let activity = ref false in
      let idle_fired = ref false in
      let timed_out_message () =
        Printf.sprintf "HTTP stream timed out after %.0fs of inactivity" idle_timeout
      in
      (* Arm the idle timeout before the status line: a silent server never
         reaches the body read. *)
      (match !clock_ref with
       | Some clock_obj ->
         let clock = (Obj.obj clock_obj : _ Eio.Time.clock_ty Eio.Resource.t) in
         ignore (Eio.Fiber.fork_daemon ~sw (fun () ->
           let rec loop () =
             Eio.Time.sleep clock idle_timeout;
             if !activity then begin activity := false; loop () end
             else begin
               idle_fired := true;
               shutdown_quietly flow;
               `Stop_daemon
             end
           in
           loop ()))
       | None -> ());
      let finish result =
        if !idle_fired then failwith (timed_out_message ());
        result
      in
      try
        let status = parse_status_line (strip_cr (Eio.Buf_read.line buf)) in
        let headers = read_header_list buf in
        (* A stream that produced headers has shown liveness; start the idle
           window from here. *)
        activity := true;
        let chunked =
          match header_value headers "transfer-encoding" with
          | Some v -> String.lowercase_ascii v |> fun v ->
            (try ignore (Str.search_forward (Str.regexp_string "chunked") v 0); true
             with Not_found -> false)
          | None -> false
        in
        let read_line =
          make_stream_line_reader ~buf ~chunked ~max_line_bytes
            ~max_chunk_bytes ~max_body_bytes
        in
        let result =
          k ~status ~headers
            ~read_line:(fun () ->
              let line = read_line () in
              activity := true;
              line)
        in
        finish result
      with exn ->
        if !idle_fired then failwith (timed_out_message ()) else raise exn))

let do_request ?resolved_addr net url request =
  Eio.Switch.run (fun sw ->
    with_owned_exchange ?resolved_addr ~sw ~net ~url ~request
      ~timeout:(Some !request_timeout) (fun flow ->
        let buf = Eio.Buf_read.of_flow ~initial_size:65536
            ~max_size:(100 * 1024 * 1024) flow in
        Eio.Buf_read.take_all buf))

let read_response_headers buf =
  let status_line = read_frame_line "status_line" buf in
  let status = parse_status_line status_line in
  let header_buf = Buffer.create 256 in
  Buffer.add_string header_buf status_line;
  Buffer.add_string header_buf "\r\n";
  let rec collect chunked =
    let line = read_frame_line "headers" buf in
    Buffer.add_string header_buf line;
    Buffer.add_string header_buf "\r\n";
    if line = "" then chunked
    else
      let is_chunked =
        match String.split_on_char ':' (String.lowercase_ascii line) with
        | ["transfer-encoding"; value] ->
          String.split_on_char ',' value
          |> List.exists (fun coding -> String.trim coding = "chunked")
        | _ -> false
      in
      collect (chunked || is_chunked)
  in
  let chunked = collect false in
  (status, Buffer.contents header_buf, chunked)

let do_request_streaming_with_flow ?(max_line_bytes = default_max_line_bytes)
    ?(max_chunk_bytes = default_max_chunk_bytes) ?max_body_bytes flow k =
  validate_stream_limits ~max_line_bytes ~max_chunk_bytes ~max_body_bytes;
  let buf =
    Eio.Buf_read.of_flow ~initial_size:4096
      ~max_size:(buffer_limit max_line_bytes) flow
  in
  let status, headers, chunked = read_response_headers buf in
  if status < 200 || status >= 300 then begin
    let body =
      try Eio.Buf_read.line buf with End_of_file | Eio.Io _ -> ""
    in
    raise (Http_status_error (status, body))
  end;
  let read_line =
    make_stream_line_reader ~buf ~chunked ~max_line_bytes
      ~max_chunk_bytes ~max_body_bytes
  in
  k ~status ~headers ~read_line

let do_request_streaming ?resolved_addr
    ?(max_line_bytes = default_max_line_bytes)
    ?(max_chunk_bytes = default_max_chunk_bytes) ?max_body_bytes
    net url request k =
  validate_stream_limits ~max_line_bytes ~max_chunk_bytes ~max_body_bytes;
  Eio.Switch.run (fun sw ->
    with_owned_exchange ?resolved_addr ~sw ~net ~url ~request
      ~timeout:None (fun flow ->
      let idle = !request_timeout in
      let activity = ref true in
      let idle_fired = ref false in
      (match !clock_ref with
       | Some clock_obj ->
         let clock = (Obj.obj clock_obj : _ Eio.Time.clock_ty Eio.Resource.t) in
         ignore (Eio.Fiber.fork_daemon ~sw (fun () ->
           let rec loop () =
             Eio.Time.sleep clock idle;
             if !activity then begin
               activity := false;
               loop ()
             end else begin
               idle_fired := true;
               shutdown_quietly flow;
               `Stop_daemon
             end
           in
           loop ()))
       | None -> ());
      let timed_out_message () =
        Printf.sprintf "HTTP stream timed out after %.0fs of inactivity" idle
      in
      let result =
        try
          do_request_streaming_with_flow ~max_line_bytes ~max_chunk_bytes
            ?max_body_bytes flow
            (fun ~status ~headers ~read_line ->
               k ~status ~headers
                 ~read_line:(fun () ->
                   let line = read_line () in
                   activity := true;
                   line))
        with exn ->
          (* The idle daemon shuts the socket down, which surfaces as
             End_of_file/again in the middle of the status line, headers or a
             body read. Report the timeout, not the shutdown artefact. *)
          if !idle_fired then failwith (timed_out_message ()) else raise exn
      in
      if !idle_fired then failwith (timed_out_message ());
      result))

type _exec_result = {
  status : int;
  headers : string;
  body : string;
}

let _exec_request ~net ~url ~request =
  try
    let raw = do_request net url request in
    let hdrs, raw_body = split_response raw in
    let status = parse_status_line hdrs in
    let body = decode_body hdrs raw_body in
    Ok { status; headers = hdrs; body }
  with
  | Eio.Io _ -> Error (External_failure "Network error")
  | Failure msg -> Error (Invalid_input msg)
  | exn -> Error (External_failure (Printexc.to_string exn))

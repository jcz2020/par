open Par

let contains haystack needle =
  let h = String.length haystack and n = String.length needle in
  let rec loop i =
    i + n <= h
    && (String.sub haystack i n = needle || loop (i + 1))
  in
  n = 0 || loop 0

let expect_failure_substring expected f =
  match f () with
  | _ -> Alcotest.failf "expected Failure containing %S" expected
  | exception Failure message when contains message expected -> ()
  | exception Failure message ->
    Alcotest.failf "expected Failure containing %S, got %S" expected message
  | exception exn ->
    Alcotest.failf "expected Failure containing %S, got %s"
      expected (Printexc.to_string exn)

let drain_lines read_line =
  let rec loop acc =
    match read_line () with
    | None -> List.rev acc
    | Some line -> loop (line :: acc)
  in
  loop []

let headers =
  "HTTP/1.1 200 OK\r\nConnection: close\r\n"

let response_with_chunked raw =
  headers ^ "Transfer-Encoding: chunked\r\n\r\n" ^ raw

let test_unchunked_line_limit () =
  Eio_main.run @@ fun _env ->
  let raw = headers ^ "\r\n" ^ String.make 17 'x' ^ "\n" in
  let flow = Eio.Flow.string_source raw in
  expect_failure_substring "HTTP stream line exceeded limit of 16 bytes"
    (fun () ->
       Http_client.do_request_streaming_with_flow
         ~max_line_bytes:16 ~max_chunk_bytes:16
         flow
         (fun ~status:_ ~headers:_ ~read_line -> drain_lines read_line))

let test_chunk_limit_before_payload_read () =
  Eio_main.run @@ fun _env ->
  let raw = response_with_chunked "10\r\n" in
  let flow = Eio.Flow.string_source raw in
  expect_failure_substring "HTTP stream chunk exceeded limit of 8 bytes"
    (fun () ->
       Http_client.do_request_streaming_with_flow
         ~max_line_bytes:32 ~max_chunk_bytes:8
         flow
         (fun ~status:_ ~headers:_ ~read_line -> drain_lines read_line))

let test_chunked_logical_line_limit () =
  Eio_main.run @@ fun _env ->
  let raw =
    response_with_chunked
      "4\r\naaaa\r\n4\r\nbbbb\r\n4\r\ncccc\r\n4\r\ndddd\r\n1\r\nx\r\n0\r\n\r\n"
  in
  let flow = Eio.Flow.string_source raw in
  expect_failure_substring "HTTP stream line exceeded limit of 16 bytes"
    (fun () ->
       Http_client.do_request_streaming_with_flow
         ~max_line_bytes:16 ~max_chunk_bytes:8
         flow
         (fun ~status:_ ~headers:_ ~read_line -> drain_lines read_line))

let test_unchunked_body_limit () =
  Eio_main.run @@ fun _env ->
  let raw = headers ^ "\r\n123456\nabcdef\n" in
  let flow = Eio.Flow.string_source raw in
  expect_failure_substring "HTTP stream body exceeded limit of 10 bytes"
    (fun () ->
       Http_client.do_request_streaming_with_flow
         ~max_line_bytes:32 ~max_chunk_bytes:32 ~max_body_bytes:10
         flow
         (fun ~status:_ ~headers:_ ~read_line -> drain_lines read_line))

let test_chunked_body_limit () =
  Eio_main.run @@ fun _env ->
  let raw = response_with_chunked "6\r\n12345\n\r\n6\r\nabcdef\r\n0\r\n\r\n" in
  let flow = Eio.Flow.string_source raw in
  expect_failure_substring "HTTP stream body exceeded limit of 10 bytes"
    (fun () ->
       Http_client.do_request_streaming_with_flow
         ~max_line_bytes:32 ~max_chunk_bytes:8 ~max_body_bytes:10
         flow
         (fun ~status:_ ~headers:_ ~read_line -> drain_lines read_line))

let with_recording_server env f =
  Eio.Switch.run @@ fun sw ->
  let net = Eio.Stdenv.net env in
  let server =
    Eio.Net.listen net ~sw ~reuse_addr:true ~backlog:5
      (`Tcp (Eio.Net.Ipaddr.V4.loopback, 0))
  in
  let port =
    match Eio.Net.listening_addr server with
    | `Tcp (_, port) -> port
    | _ -> Alcotest.fail "expected TCP listening address"
  in
  let host_header = ref None in
  Eio.Fiber.fork ~sw (fun () ->
    let flow, _ = Eio.Net.accept ~sw server in
    let reader =
      Eio.Buf_read.of_flow ~initial_size:4096 ~max_size:65536 flow
    in
    ignore (Eio.Buf_read.line reader);
    let rec read_headers () =
      let line = Eio.Buf_read.line reader in
      if line = "" then ()
      else begin
        let lower = String.lowercase_ascii line in
        if String.starts_with ~prefix:"host:" lower then
          host_header :=
            Some (String.trim
                    (String.sub line 5 (String.length line - 5)));
        read_headers ()
      end
    in
    read_headers ();
    Eio.Flow.copy_string
      "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello"
      flow;
    Eio.Flow.close flow);
  f net port host_header

let test_pinned_address_skips_dns_and_keeps_host () =
  Eio_main.run @@ fun env ->
  with_recording_server env @@ fun net port host_header ->
  let url : Http_client.parsed_url = {
    host = "host-that-must-not-be-resolved.invalid";
    port;
    path = "/";
    use_tls = false;
  } in
  let request =
    Http_client.build_http_get ~host:url.host ~path:"/"
      ~headers:[]
  in
  let resolved_addr : Eio.Net.Sockaddr.stream =
    `Tcp (Eio.Net.Ipaddr.V4.loopback, port)
  in
  let status, lines =
    Http_client.do_stream
      ~resolved_addr
      (net :> [ `Generic ] Eio.Net.ty Eio.Net.t)
      url request ~idle_timeout:2.0
      (fun ~status ~headers:_ ~read_line ->
         status, drain_lines read_line)
  in
  Alcotest.(check int) "status" 200 status;
  Alcotest.(check (list string)) "body" ["hello"] lines;
  Alcotest.(check (option string)) "Host header" (Some url.host) !host_header

let test_pinned_address_buffer_api () =
  Eio_main.run @@ fun env ->
  with_recording_server env @@ fun net port host_header ->
  let url : Http_client.parsed_url = {
    host = "also-unresolvable.invalid";
    port;
    path = "/";
    use_tls = false;
  } in
  let request =
    Http_client.build_http_get ~host:url.host ~path:"/" ~headers:[]
  in
  let resolved_addr : Eio.Net.Sockaddr.stream =
    `Tcp (Eio.Net.Ipaddr.V4.loopback, port)
  in
  let response =
    Http_client.do_request_to_buffer
      ~resolved_addr
      (net :> [ `Generic ] Eio.Net.ty Eio.Net.t)
      url request ~timeout:2.0
  in
  Alcotest.(check int) "status" 200 response.status;
  Alcotest.(check string) "body" "hello" response.body;
  Alcotest.(check (option string)) "Host header" (Some url.host) !host_header

let () =
  Alcotest.run "http_client_hardening" [
    "bounds", [
      Alcotest.test_case "unchunked line limit" `Quick
        test_unchunked_line_limit;
      Alcotest.test_case "chunk limit checked before allocation" `Quick
        test_chunk_limit_before_payload_read;
      Alcotest.test_case "chunked logical line limit" `Quick
        test_chunked_logical_line_limit;
      Alcotest.test_case "unchunked body limit" `Quick
        test_unchunked_body_limit;
      Alcotest.test_case "chunked body limit" `Quick
        test_chunked_body_limit;
    ];
    "dns pinning", [
      Alcotest.test_case "do_stream connects to validated address" `Quick
        test_pinned_address_skips_dns_and_keeps_host;
      Alcotest.test_case "do_request_to_buffer connects to validated address" `Quick
        test_pinned_address_buffer_api;
    ];
  ]

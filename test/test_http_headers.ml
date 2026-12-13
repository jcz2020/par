open Par

let lower_headers headers =
  List.map (fun (k, v) -> (String.lowercase_ascii k, v)) headers

let get name headers =
  List.assoc_opt (String.lowercase_ascii name) (lower_headers headers)

let contains haystack needle =
  try
    ignore (Str.search_forward (Str.regexp_string needle) haystack 0);
    true
  with Not_found -> false

let test_merge_case_insensitive () =
  let merged =
    Http_headers.merge
      [ [ ("Authorization", "Bearer a"); ("X-A", "1") ];
        [ ("authorization", "Bearer b"); ("x-b", "2") ] ]
  in
  Alcotest.(check (option string)) "override" (Some "Bearer b")
    (get "authorization" merged);
  Alcotest.(check (option string)) "kept" (Some "1") (get "x-a" merged);
  Alcotest.(check (option string)) "added" (Some "2") (get "x-b" merged);
  Alcotest.(check int) "no duplicates" 3 (List.length merged)

let test_build_request_content_type_override () =
  let req =
    Http_client.build_http_request ~host:"example.test" ~path:"/v1/chat"
      ~headers:[ ("Content-Type", "application/vnd.api+json"); ("X-A", "1") ]
      ~body:"{}"
  in
  Alcotest.(check bool) "custom content type" true
    (contains req "Content-Type: application/vnd.api+json\r\n");
  Alcotest.(check bool) "no default content type" false
    (contains req "Content-Type: application/json\r\n");
  Alcotest.(check bool) "transport host" true
    (contains req "Host: example.test\r\n");
  Alcotest.(check bool) "custom header" true (contains req "X-A: 1\r\n")

let test_per_invoke_headers () =
  Eio_main.run (fun _env ->
    Http_headers.with_headers
      [ ("X-Session", "sess-1"); ("Content-Type", "text/plain") ]
      (fun () ->
         let req =
           Http_client.build_http_request ~host:"h" ~path:"/x"
             ~headers:[ ("Authorization", "Bearer k") ] ~body:"{}"
         in
         Alcotest.(check bool) "per-invoke header" true
           (contains req "X-Session: sess-1\r\n");
         Alcotest.(check bool) "per-invoke content type wins" true
           (contains req "Content-Type: text/plain\r\n");
         Alcotest.(check bool) "provider auth kept" true
           (contains req "Authorization: Bearer k\r\n")))

let test_transport_managed_headers_ignored () =
  let req =
    Http_client.build_http_request ~host:"h" ~path:"/x"
      ~headers:
        [ ("Host", "evil"); ("Content-Length", "999");
          ("Connection", "keep-alive"); ("X-Ok", "1") ]
      ~body:"{}"
  in
  Alcotest.(check bool) "host fixed" true (contains req "Host: h\r\n");
  Alcotest.(check bool) "host not evil" false (contains req "Host: evil\r\n");
  Alcotest.(check bool) "content-length fixed" false
    (contains req "Content-Length: 999\r\n");
  Alcotest.(check bool) "connection fixed" false
    (contains req "Connection: keep-alive\r\n");
  Alcotest.(check bool) "other header kept" true (contains req "X-Ok: 1\r\n")

let () =
  Alcotest.run "http_headers" [
    "merge", [
      Alcotest.test_case "case-insensitive, later wins" `Quick
        test_merge_case_insensitive;
    ];
    "request", [
      Alcotest.test_case "Content-Type override" `Quick
        test_build_request_content_type_override;
      Alcotest.test_case "per-invoke headers" `Quick
        test_per_invoke_headers;
      Alcotest.test_case "transport-managed headers ignored" `Quick
        test_transport_managed_headers_ignored;
    ];
  ]

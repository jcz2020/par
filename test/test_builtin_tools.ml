open Par
open Types

let find_tool name (tools : tool_binding list) =
  let rec go (lst : tool_binding list) = match lst with
    | [] -> failwith (Printf.sprintf "tool '%s' not found" name)
    | tb :: rest ->
        if tb.descriptor.name = name then tb.handler else go rest
  in
  go tools

let with_tools f =
  Eio_main.run (fun env ->
    Eio.Switch.run (fun sw ->
      let net = (Eio.Stdenv.net env :> [ `Generic ] Eio.Net.ty Eio.Net.t) in
      let ws = match Workspace.of_cwd () with Ok w -> w | Error _ -> failwith "ws" in
      let tools = Builtin_tools.builtin_tools ~switch:sw ~net ~workspace:ws in
      let token = Cancellation.create_token sw in
      f tools token))

let with_tools_in dir f =
  Eio_main.run (fun env ->
    Eio.Switch.run (fun sw ->
      let net = (Eio.Stdenv.net env :> [ `Generic ] Eio.Net.ty Eio.Net.t) in
      let ws = match Workspace.of_dir dir with Ok w -> w | Error _ -> failwith "ws" in
      let tools = Builtin_tools.builtin_tools ~switch:sw ~net ~workspace:ws in
      let token = Cancellation.create_token sw in
      f tools token))

let rec rm_rf path =
  match Unix.lstat path with
  | { Unix.st_kind = Unix.S_DIR; _ } ->
    Array.iter (fun name -> rm_rf (Filename.concat path name)) (Sys.readdir path);
    Unix.rmdir path
  | _ -> Unix.unlink path
  | exception Unix.Unix_error _ -> ()

let write_file_at dir rel content =
  let path = Filename.concat dir rel in
  let rec mkdirs d =
    if not (Sys.file_exists d) then begin
      mkdirs (Filename.dirname d);
      Unix.mkdir d 0o755
    end
  in
  mkdirs (Filename.dirname path);
  let oc = open_out path in
  Fun.protect ~finally:(fun () -> close_out_noerr oc) (fun () ->
    output_string oc content)

(* A small tree with one file at the root, one in a subdirectory and one in a
   nested directory, so glob depth semantics are observable. *)
let with_temp_tree f =
  let dir = Filename.temp_file "par_builtin_tools" "" in
  Sys.remove dir;
  Unix.mkdir dir 0o755;
  let write rel content =
    let path = Filename.concat dir rel in
    let rec mkdirs d =
      if not (Sys.file_exists d) then begin
        mkdirs (Filename.dirname d);
        Unix.mkdir d 0o755
      end
    in
    mkdirs (Filename.dirname path);
    let oc = open_out path in
    output_string oc content;
    close_out oc
  in
  Fun.protect
    ~finally:(fun () -> rm_rf dir)
    (fun () ->
       write "a.ml" "needle root\n";
       write "b.txt" "needle text\n";
       write "sub/c.ml" "needle sub\n";
       write "sub/deep/d.ml" "no match here\n";
       (* The token starts mid-line: a grep that anchors at offset 0 cannot see it. *)
       write "sub/deep/tokens.md" "# prefix mid_line_token suffix\n";
       f dir)

let list_of_success = function
  | Success (`List items) ->
    List.map (function `String s -> s | _ -> failwith "expected a string") items
  | Success _ -> failwith "expected a JSON list"
  | Error { message; _ } -> failwith ("expected Success, got Error: " ^ message)
  | _ -> failwith "unexpected handler result"

let is_success = function
  | Success _ -> true
  | Success_content _ | Error _ | Handoff _ | Approval_required _ -> false
let is_error = function
  | Error _ -> true
  | Success _ | Success_content _ | Handoff _ | Approval_required _ -> false

let get_success_json = function
  | Success j -> j
  | Error { message; _ } -> failwith ("expected Success, got Error: " ^ message)
  | Handoff _ -> failwith "expected Success, got Handoff"
  | Approval_required _ -> failwith "expected Success, got Approval_required"
  | Success_content _ -> failwith "expected Success, got rich content"

let str_field json key =
  match json with
  | `Assoc fields ->
      (match List.assoc_opt key fields with
       | Some (`String s) -> s
       | _ -> failwith (Printf.sprintf "expected string field '%s'" key))
  | _ -> failwith "expected JSON object"

let float_field json key =
  match json with
  | `Assoc fields ->
      (match List.assoc_opt key fields with
       | Some (`Float f) -> f
       | Some (`Int n) -> float_of_int n
       | _ -> failwith (Printf.sprintf "expected numeric field '%s'" key))
  | _ -> failwith "expected JSON object"

let int_field json key =
  match json with
  | `Assoc fields ->
      (match List.assoc_opt key fields with
       | Some (`Int n) -> n
       | _ -> failwith (Printf.sprintf "expected int field '%s'" key))
  | _ -> failwith "expected JSON object"

let string_contains haystack needle =
  try let _ = Str.search_forward (Str.regexp_string needle) haystack 0 in true
  with Not_found -> false

let calculator_suite =
  ("calculator", [
    Alcotest.test_case "adds two numbers" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "calculator" tools in
        let result = handler (`Assoc [("expression", `String "2+3")]) token in
        match result with
        | Success (`Float f) -> Alcotest.(check (float 0.001)) "2+3=5" 5.0 f
        | Success (`Int n) -> Alcotest.(check (float 0.001)) "2+3=5" 5.0 (float_of_int n)
        | _ -> Alcotest.fail "expected float"));

    Alcotest.test_case "empty expression returns error" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "calculator" tools in
        let result = handler (`Assoc [("expression", `String "")]) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result)));

    Alcotest.test_case "division left-to-right" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "calculator" tools in
        let result = handler (`Assoc [("expression", `String "8 / 2 / 2")]) token in
        match result with
        | Success (`Float f) -> Alcotest.(check (float 0.001)) "8/2/2=2" 2.0 f
        | Success (`Int n) -> Alcotest.(check (float 0.001)) "8/2/2=2" 2.0 (float_of_int n)
        | _ -> Alcotest.fail "expected float"));
  ])

let get_time_suite =
  ("get_time", [
    Alcotest.test_case "returns ISO format string" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "get_time" tools in
        let result = handler (`Assoc []) token in
        let json = get_success_json result in
        Alcotest.check Alcotest.bool "is string" true
          (match json with `String _ -> true | _ -> false)));

    Alcotest.test_case "contains T separator" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "get_time" tools in
        let result = handler (`Assoc []) token in
        let json = get_success_json result in
        let s = match json with `String s -> s | _ -> "" in
        Alcotest.check Alcotest.bool "has T separator" true (String.contains s 'T')));

    Alcotest.test_case "ignores extra input gracefully" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "get_time" tools in
        let result = handler (`Assoc [("extra", `Int 42)]) token in
        Alcotest.check Alcotest.bool "is success" true (is_success result)));
  ])

let echo_suite =
  ("echo", [
    Alcotest.test_case "echoes back text" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "echo" tools in
        let result = handler (`Assoc [("text", `String "hello")]) token in
        let json = get_success_json result in
        Alcotest.check Alcotest.string "echo" "hello"
          (match json with `String s -> s | _ -> failwith "expected string")));

    Alcotest.test_case "empty text returns empty string" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "echo" tools in
        let result = handler (`Assoc [("text", `String "")]) token in
        let json = get_success_json result in
        Alcotest.check Alcotest.string "empty" ""
          (match json with `String s -> s | _ -> failwith "expected string")));

    Alcotest.test_case "missing text field returns JSON representation" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "echo" tools in
        let result = handler (`Assoc []) token in
        Alcotest.check Alcotest.bool "is success" true (is_success result)));
  ])

let generate_uuid_suite =
  ("generate_uuid", [
    Alcotest.test_case "produces non-empty string" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "generate_uuid" tools in
        let result = handler (`Assoc []) token in
        let json = get_success_json result in
        Alcotest.check Alcotest.bool "non-empty" true
          (match json with `String s -> String.length s > 0 | _ -> false)));

    Alcotest.test_case "contains hyphens (v4 format)" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "generate_uuid" tools in
        let result = handler (`Assoc []) token in
        let json = get_success_json result in
        Alcotest.check Alcotest.bool "has hyphens" true
          (String.contains (match json with `String s -> s | _ -> "") '-')));

    Alcotest.test_case "two calls produce different UUIDs" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "generate_uuid" tools in
        let r1 = get_success_json (handler (`Assoc []) token) in
        let r2 = get_success_json (handler (`Assoc []) token) in
        let s1 = match r1 with `String s -> s | _ -> "" in
        let s2 = match r2 with `String s -> s | _ -> "" in
        Alcotest.check Alcotest.bool "unique" true (s1 <> s2)));
  ])

let hash_text_suite =
  ("hash_text", [
    Alcotest.test_case "sha256 default produces 64-char hex" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "hash_text" tools in
        let result = handler (`Assoc [("text", `String "hello")]) token in
        let json = get_success_json result in
        Alcotest.check Alcotest.string "algorithm" "sha256" (str_field json "algorithm");
        Alcotest.check Alcotest.int "sha256 length" 64 (String.length (str_field json "hash"))));

    Alcotest.test_case "empty text produces known sha256" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "hash_text" tools in
        let result = handler (`Assoc [("text", `String "")]) token in
        let json = get_success_json result in
        Alcotest.check Alcotest.string "sha256 empty"
          "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
          (str_field json "hash")));

    Alcotest.test_case "md5 algorithm produces 32-char hash" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "hash_text" tools in
        let result = handler (`Assoc [("text", `String "test"); ("algorithm", `String "md5")]) token in
        let json = get_success_json result in
        Alcotest.check Alcotest.string "algorithm" "md5" (str_field json "algorithm");
        Alcotest.check Alcotest.int "md5 length" 32 (String.length (str_field json "hash"))));
  ])

let generate_password_suite =
  ("generate_password", [
    Alcotest.test_case "default length 16" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "generate_password" tools in
        let result = handler (`Assoc []) token in
        let json = get_success_json result in
        Alcotest.check Alcotest.int "length" 16
          (String.length (match json with `String s -> s | _ -> failwith "expected string"))));

    Alcotest.test_case "custom length 8" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "generate_password" tools in
        let result = handler (`Assoc [("length", `Int 8)]) token in
        let json = get_success_json result in
        Alcotest.check Alcotest.int "length 8" 8
          (String.length (match json with `String s -> s | _ -> failwith "expected string"))));

    Alcotest.test_case "length clamped to minimum 4" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "generate_password" tools in
        let result = handler (`Assoc [("length", `Int 2)]) token in
        let json = get_success_json result in
        Alcotest.check Alcotest.bool "min length" true
          (let s = match json with `String s -> s | _ -> "" in String.length s >= 4)));
  ])

let string_stats_suite =
  ("string_stats", [
    Alcotest.test_case "counts chars words lines" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "string_stats" tools in
        let result = handler (`Assoc [("text", `String "hello world")]) token in
        let json = get_success_json result in
        Alcotest.check Alcotest.int "chars" 11 (int_field json "characters");
        Alcotest.check Alcotest.int "words" 2 (int_field json "words");
        Alcotest.check Alcotest.int "lines" 1 (int_field json "lines")));

    Alcotest.test_case "empty string returns zeros" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "string_stats" tools in
        let result = handler (`Assoc [("text", `String "")]) token in
        let json = get_success_json result in
        Alcotest.check Alcotest.int "chars 0" 0 (int_field json "characters");
        Alcotest.check Alcotest.int "words 0" 0 (int_field json "words")));

    Alcotest.test_case "multiline text counts lines" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "string_stats" tools in
        let result = handler (`Assoc [("text", `String "a\nb\nc")]) token in
        let json = get_success_json result in
        Alcotest.check Alcotest.int "lines 3" 3 (int_field json "lines")));
  ])

let json_format_suite =
  ("json_format", [
    Alcotest.test_case "formats valid JSON" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "json_format" tools in
        let result = handler (`Assoc [("json", `String "{\"a\":1}")]) token in
        let json = get_success_json result in
        Alcotest.check Alcotest.bool "contains key" true
          (String.contains (match json with `String s -> s | _ -> "") 'a')));

    Alcotest.test_case "invalid JSON returns error" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "json_format" tools in
        let result = handler (`Assoc [("json", `String "{bad")]) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result)));

    Alcotest.test_case "missing json field uses default empty" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "json_format" tools in
        let result = handler (`Assoc []) token in
        let json = get_success_json result in
        Alcotest.check Alcotest.string "default {}" "{}"
          (match json with `String s -> s | _ -> failwith "expected string")));
  ])

let convert_temperature_suite =
  ("convert_temperature", [
    Alcotest.test_case "Celsius to Fahrenheit" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "convert_temperature" tools in
        let result = handler (`Assoc [("value", `Int 100); ("from", `String "C"); ("to", `String "F")]) token in
        let json = get_success_json result in
        Alcotest.check Alcotest.string "unit" "F" (str_field json "unit");
        Alcotest.(check (float 0.001)) "100C=212F" 212.0 (float_field json "value")));

    Alcotest.test_case "Fahrenheit to Celsius" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "convert_temperature" tools in
        let result = handler (`Assoc [("value", `Int 32); ("from", `String "F"); ("to", `String "C")]) token in
        let json = get_success_json result in
        Alcotest.(check (float 0.001)) "32F=0C" 0.0 (float_field json "value")));

    Alcotest.test_case "same unit returns same value" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "convert_temperature" tools in
        let result = handler (`Assoc [("value", `Int 100); ("from", `String "K"); ("to", `String "K")]) token in
        let json = get_success_json result in
        Alcotest.(check (float 0.001)) "100K=100K" 100.0 (float_field json "value")));
  ])

let url_encode_suite =
  ("url_encode", [
    Alcotest.test_case "encodes spaces as %20" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "url_encode" tools in
        let result = handler (`Assoc [("text", `String "hello world")]) token in
        let json = get_success_json result in
        Alcotest.check Alcotest.bool "contains %" true
          (String.contains (match json with `String s -> s | _ -> "") '%')));

    Alcotest.test_case "decodes percent-encoded string" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "url_encode" tools in
        let result = handler (`Assoc [("text", `String "hello%20world"); ("decode", `Bool true)]) token in
        let json = get_success_json result in
        Alcotest.check Alcotest.string "decoded" "hello world"
          (match json with `String s -> s | _ -> failwith "expected string")));

    Alcotest.test_case "empty text returns empty" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "url_encode" tools in
        let result = handler (`Assoc [("text", `String "")]) token in
        let json = get_success_json result in
        Alcotest.check Alcotest.string "empty" ""
          (match json with `String s -> s | _ -> failwith "expected string")));
  ])

let fetch_url_suite =
  ("fetch_url", [
    Alcotest.test_case "missing url returns error" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "fetch_url" tools in
        let result = handler (`Assoc []) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result)));

    Alcotest.test_case "empty url returns error" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "fetch_url" tools in
        let result = handler (`Assoc [("url", `String "")]) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result)));

    Alcotest.test_case "unsupported scheme returns error" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "fetch_url" tools in
        let result = handler (`Assoc [("url", `String "ftp://example.com")]) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result)));
  ])

let read_webpage_suite =
  ("read_webpage", [
    Alcotest.test_case "missing url returns error" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "read_webpage" tools in
        let result = handler (`Assoc []) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result)));

    Alcotest.test_case "empty url returns error" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "read_webpage" tools in
        let result = handler (`Assoc [("url", `String "")]) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result)));

    Alcotest.test_case "unsupported scheme returns error" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "read_webpage" tools in
        let result = handler (`Assoc [("url", `String "file:///etc/passwd")]) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result)));
  ])

let web_search_suite =
  ("web_search", [
    Alcotest.test_case "missing query returns error" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "web_search" tools in
        let result = handler (`Assoc []) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result)));

    Alcotest.test_case "empty query returns error" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "web_search" tools in
        let result = handler (`Assoc [("query", `String "")]) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result)));

    Alcotest.test_case "valid query does not crash" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "web_search" tools in
        let result = handler (`Assoc [("query", `String "test")]) token in
        Alcotest.check Alcotest.bool "result valid" true
          (match result with
             Success _ | Success_content _ | Error _ | Handoff _ | Approval_required _ -> true)));
  ])

let read_suite =
  ("read", [
  Alcotest.test_case "read existing file" `Quick (fun () ->
    let tmp = Filename.temp_file "par_read_test" ".txt" in
    let rel_name = Filename.basename tmp in
    let dir = Filename.dirname tmp in
    let oc = open_out tmp in
    output_string oc "line one\nline two\nline three\n";
    close_out oc;
    let cleanup () = (try Unix.unlink tmp with _ -> ()) in
    let run () =
      with_tools_in dir (fun tools token ->
        let handler = find_tool "read" tools in
        let result = handler (`Assoc [("path", `String rel_name)]) token in
        match result with
        | Success (`String s) ->
          let _ = String.contains s 'l' in
          let _ = String.contains s '\t' in
          ()
        | _ -> Alcotest.fail "expected Success")
    in
    Fun.protect ~finally:cleanup run);

  Alcotest.test_case "empty path rejected" `Quick (fun () ->
    with_tools (fun tools token ->
      let handler = find_tool "read" tools in
      let result = handler (`Assoc [("path", `String "")]) token in
      Alcotest.check Alcotest.bool "is error" true (is_error result)));

  Alcotest.test_case "absolute path rejected" `Quick (fun () ->
    with_tools (fun tools token ->
      let handler = find_tool "read" tools in
      let result = handler (`Assoc [("path", `String "/etc/passwd")]) token in
      Alcotest.check Alcotest.bool "is error" true (is_error result)));

  Alcotest.test_case "nonexistent file error" `Quick (fun () ->
    with_tools (fun tools token ->
      let handler = find_tool "read" tools in
      let result = handler (`Assoc [("path", `String "no_such_file_xyz.txt")]) token in
      Alcotest.check Alcotest.bool "is error" true (is_error result)));

  Alcotest.test_case "offset and limit" `Quick (fun () ->
    let tmp = Filename.temp_file "par_read_test" ".txt" in
    let rel_name = Filename.basename tmp in
    let dir = Filename.dirname tmp in
    let oc = open_out tmp in
    output_string oc "a\nb\nc\nd\ne\n";
    close_out oc;
    let cleanup () = (try Unix.unlink tmp with _ -> ()) in
    let run () =
      with_tools_in dir (fun tools token ->
        let handler = find_tool "read" tools in
        let result = handler (`Assoc [
          ("path", `String rel_name);
          ("offset", `Int 1);
          ("limit", `Int 2);
        ]) token in
        match result with
        | Success _ -> ()
        | _ -> Alcotest.fail "expected Success")
    in
    Fun.protect ~finally:cleanup run);
  ])

let ls_suite =
  ("ls", [
    Alcotest.test_case "list current directory" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "ls" tools in
        let result = handler (`Assoc [("path", `String ".")]) token in
        match result with
        | Success _ -> ()
        | _ -> Alcotest.fail "expected Success"));

    Alcotest.test_case "empty path rejected" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "ls" tools in
        let result = handler (`Assoc [("path", `String "")]) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result)));

    Alcotest.test_case "absolute path rejected" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "ls" tools in
        let result = handler (`Assoc [("path", `String "/etc")]) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result)));
  ])

let find_suite =
  ("find", [
    Alcotest.test_case "find existing files" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "find" tools in
        let result = handler (`Assoc [
          ("pattern", `String "*.ml");
          ("path", `String "lib/core");
        ]) token in
        match result with
        | Success _ -> ()
        | _ -> Alcotest.fail "expected Success"));

    Alcotest.test_case "empty pattern rejected" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "find" tools in
        let result = handler (`Assoc [
          ("pattern", `String "");
          ("path", `String ".");
        ]) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result)));

    Alcotest.test_case "double-star pattern" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "find" tools in
        let result = handler (`Assoc [
          ("pattern", `String "**/*.ml");
          ("path", `String "lib");
        ]) token in
        match result with
        | Success _ -> ()
        | _ -> Alcotest.fail "expected Success"));

    Alcotest.test_case "double star matches every depth" `Quick (fun () ->
      with_temp_tree @@ fun dir ->
      with_tools_in dir @@ fun tools token ->
      let handler = find_tool "find" tools in
      let result = handler (`Assoc [
        ("pattern", `String "**/*.ml");
        ("path", `String ".");
      ]) token in
      Alcotest.(check (list string)) "all .ml files"
        ["a.ml"; "sub/c.ml"; "sub/deep/d.ml"] (list_of_success result));

    Alcotest.test_case "single star stays in one component" `Quick (fun () ->
      with_temp_tree @@ fun dir ->
      with_tools_in dir @@ fun tools token ->
      let handler = find_tool "find" tools in
      let result = handler (`Assoc [
        ("pattern", `String "*.ml");
        ("path", `String ".");
      ]) token in
      Alcotest.(check (list string)) "root-level .ml only"
        ["a.ml"] (list_of_success result));

    Alcotest.test_case "directory component in the pattern" `Quick (fun () ->
      with_temp_tree @@ fun dir ->
      with_tools_in dir @@ fun tools token ->
      let handler = find_tool "find" tools in
      let result = handler (`Assoc [
        ("pattern", `String "sub/*.ml");
        ("path", `String ".");
      ]) token in
      Alcotest.(check (list string)) "sub/*.ml matches sub/c.ml"
        ["sub/c.ml"] (list_of_success result));

    Alcotest.test_case "skips .gitignore matches and common build trees" `Quick (fun () ->
      with_temp_tree @@ fun dir ->
      write_file_at dir ".gitignore"
        "ignored.log\ndrop.tmp\n!keep.tmp\nignored-dir/\n/root-only.ml\n";
      write_file_at dir ".venv/hidden.ml" "hidden\n";
      write_file_at dir "target/hidden.ml" "hidden\n";
      write_file_at dir "dist/hidden.ml" "hidden\n";
      write_file_at dir "vendor/hidden.ml" "hidden\n";
      write_file_at dir ".next/hidden.ml" "hidden\n";
      write_file_at dir "out/hidden.ml" "hidden\n";
      write_file_at dir "__pycache__/hidden.ml" "hidden\n";
      write_file_at dir "ignored-dir/hidden.ml" "hidden\n";
      write_file_at dir "drop.tmp" "drop\n";
      write_file_at dir "keep.tmp" "keep\n";
      write_file_at dir "root-only.ml" "ignored root\n";
      write_file_at dir "sub/root-only.ml" "kept nested\n";
      write_file_at dir "sub/local.ml" "ignored locally\n";
      write_file_at dir "sub/.gitignore" "local.ml\n";
      with_tools_in dir @@ fun tools token ->
      let handler = find_tool "find" tools in
      let ml = handler (`Assoc [
        ("pattern", `String "**/*.ml");
        ("path", `String ".");
      ]) token in
      Alcotest.(check (list string)) "only non-ignored .ml files"
        ["a.ml"; "sub/c.ml"; "sub/deep/d.ml"; "sub/root-only.ml"]
        (list_of_success ml);
      let tmp = handler (`Assoc [
        ("pattern", `String "*.tmp");
        ("path", `String ".");
      ]) token in
      Alcotest.(check (list string)) "negation re-includes keep.tmp"
        ["keep.tmp"] (list_of_success tmp))
  ])

let grep_suite =
  ("grep", [
    Alcotest.test_case "search for pattern" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "grep" tools in
        let result = handler (`Assoc [
          ("pattern", `String "let");
          ("path", `String "lib/core");
          ("glob", `String "types.ml");
        ]) token in
        match result with
        | Success _ -> ()
        | _ -> Alcotest.fail "expected Success"));

    Alcotest.test_case "empty pattern rejected" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "grep" tools in
        let result = handler (`Assoc [
          ("pattern", `String "");
          ("path", `String ".");
        ]) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result)));

    Alcotest.test_case "no match returns empty list" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "grep" tools in
        let result = handler (`Assoc [
          ("pattern", `String "no_such_pattern_xyz_123");
          ("path", `String "lib");
        ]) token in
        match result with
        | Success (`List l) -> Alcotest.(check int) "no matches" 0 (List.length l)
        | _ -> Alcotest.fail "expected Success with empty list"));

    Alcotest.test_case "default glob searches every file" `Quick (fun () ->
      with_temp_tree @@ fun dir ->
      with_tools_in dir @@ fun tools token ->
      let handler = find_tool "grep" tools in
      let result = handler (`Assoc [
        ("pattern", `String "needle");
        ("path", `String ".");
      ]) token in
      Alcotest.(check int) "three files matched" 3
        (List.length (list_of_success result)));

    Alcotest.test_case "empty glob behaves like the default" `Quick (fun () ->
      with_temp_tree @@ fun dir ->
      with_tools_in dir @@ fun tools token ->
      let handler = find_tool "grep" tools in
      let result = handler (`Assoc [
        ("pattern", `String "needle");
        ("path", `String ".");
        ("glob", `String "");
      ]) token in
      Alcotest.(check int) "three files matched" 3
        (List.length (list_of_success result)));

    Alcotest.test_case "glob filters by filename" `Quick (fun () ->
      with_temp_tree @@ fun dir ->
      with_tools_in dir @@ fun tools token ->
      let handler = find_tool "grep" tools in
      let result = handler (`Assoc [
        ("pattern", `String "needle");
        ("path", `String ".");
        ("glob", `String "*.ml");
      ]) token in
      let lines = list_of_success result in
      Alcotest.(check int) "only .ml files" 2 (List.length lines);
      Alcotest.(check bool) "a.ml is present" true
        (List.exists (fun l -> String.length l >= 4 && String.sub l 0 4 = "a.ml") lines));

    Alcotest.test_case "txt glob excludes .ml" `Quick (fun () ->
      with_temp_tree @@ fun dir ->
      with_tools_in dir @@ fun tools token ->
      let handler = find_tool "grep" tools in
      let result = handler (`Assoc [
        ("pattern", `String "needle");
        ("path", `String ".");
        ("glob", `String "*.txt");
      ]) token in
      Alcotest.(check (list string)) "only b.txt"
        ["b.txt:1:needle text"] (list_of_success result));

    Alcotest.test_case "matches a token that starts mid-line" `Quick (fun () ->
      with_temp_tree @@ fun dir ->
      with_tools_in dir @@ fun tools token ->
      let handler = find_tool "grep" tools in
      let result = handler (`Assoc [
        ("pattern", `String "mid_line_token");
        ("path", `String ".");
      ]) token in
      Alcotest.(check (list string)) "one mid-line hit"
        ["sub/deep/tokens.md:1:# prefix mid_line_token suffix"]
        (list_of_success result));

    Alcotest.test_case "glob with a directory component matches the relative path"
      `Quick (fun () ->
      with_temp_tree @@ fun dir ->
      with_tools_in dir @@ fun tools token ->
      let handler = find_tool "grep" tools in
      let result = handler (`Assoc [
        ("pattern", `String "needle");
        ("path", `String ".");
        ("glob", `String "sub/*.ml");
      ]) token in
      Alcotest.(check (list string)) "only sub/c.ml"
        ["sub/c.ml:1:needle sub"] (list_of_success result));

    Alcotest.test_case "skips binary files" `Quick (fun () ->
      with_temp_tree @@ fun dir ->
      let path = Filename.concat dir "blob.bin" in
      let oc = open_out_bin path in
      output_string oc "needle\000binary payload";
      close_out oc;
      with_tools_in dir @@ fun tools token ->
      let handler = find_tool "grep" tools in
      let result = handler (`Assoc [
        ("pattern", `String "needle");
        ("path", `String ".");
        ("glob", `String "*.bin");
      ]) token in
      Alcotest.(check (list string)) "binary file skipped" []
        (list_of_success result));

    Alcotest.test_case "truncates oversized matching lines" `Quick (fun () ->
      with_temp_tree @@ fun dir ->
      let path = Filename.concat dir "long.txt" in
      let oc = open_out path in
      output_string oc ("needle " ^ String.make 5000 'x' ^ "\n");
      close_out oc;
      with_tools_in dir @@ fun tools token ->
      let handler = find_tool "grep" tools in
      let result = handler (`Assoc [
        ("pattern", `String "needle");
        ("path", `String ".");
        ("glob", `String "long.txt");
      ]) token in
      match list_of_success result with
      | [line] ->
        Alcotest.(check bool) "line marker" true
          (let needle = "[truncated line]" in
           let n = String.length needle in
           let rec go i =
             i + n <= String.length line
             && (String.sub line i n = needle || go (i + 1))
           in go 0);
        Alcotest.(check bool) "bounded length" true
          (String.length line < 2100)
      | other -> Alcotest.failf "expected one line, got %d" (List.length other));

    Alcotest.test_case "double-star glob matches at every depth" `Quick (fun () ->
      with_temp_tree @@ fun dir ->
      with_tools_in dir @@ fun tools token ->
      let handler = find_tool "grep" tools in
      let result = handler (`Assoc [
        ("pattern", `String "needle");
        ("path", `String ".");
        ("glob", `String "**/*.ml");
      ]) token in
      Alcotest.(check (list string)) ".ml files at any depth"
        ["a.ml:1:needle root"; "sub/c.ml:1:needle sub"]
        (List.sort String.compare (list_of_success result)));

    Alcotest.test_case "respects .gitignore, negation, and common skipped dirs" `Quick (fun () ->
      with_temp_tree @@ fun dir ->
      write_file_at dir ".gitignore"
        "ignored.log\ndrop.tmp\n!keep.tmp\nignored-dir/\n";
      write_file_at dir "ignored.log" "needle ignored log\n";
      write_file_at dir "drop.tmp" "needle dropped\n";
      write_file_at dir "keep.tmp" "needle kept\n";
      write_file_at dir "ignored-dir/hidden.txt" "needle hidden dir\n";
      write_file_at dir ".venv/hidden.txt" "needle venv\n";
      write_file_at dir "target/hidden.txt" "needle target\n";
      write_file_at dir "out/hidden.txt" "needle out\n";
      write_file_at dir "__pycache__/hidden.txt" "needle cache\n";
      with_tools_in dir @@ fun tools token ->
      let handler = find_tool "grep" tools in
      let result = handler (`Assoc [
        ("pattern", `String "needle");
        ("path", `String ".");
      ]) token in
      Alcotest.(check (list string)) "baseline plus negated keep.tmp"
        ["a.ml:1:needle root"; "b.txt:1:needle text"; "keep.tmp:1:needle kept";
         "sub/c.ml:1:needle sub"]
        (List.sort String.compare (list_of_success result)))
  ])

let write_suite =
  ("write", [
    Alcotest.test_case "write new file" `Quick (fun () ->
      with_tools (fun tools token ->
        let rel_name = "par_test_write.txt" in
        let cwd = Sys.getcwd () in
        let cleanup () = (try Unix.unlink rel_name with _ -> ()); Sys.chdir cwd in
        let run () =
          let handler = find_tool "write" tools in
          let result = handler (`Assoc [
            ("path", `String rel_name);
            ("content", `String "hello world");
          ]) token in
          match result with
          | Success _ -> ()
          | _ -> Alcotest.fail "expected Success"
        in
        Fun.protect ~finally:cleanup run));

    Alcotest.test_case "empty path rejected" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "write" tools in
        let result = handler (`Assoc [
          ("path", `String "");
          ("content", `String "x");
        ]) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result)));

    Alcotest.test_case "absolute path rejected" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "write" tools in
        let result = handler (`Assoc [
          ("path", `String "/etc/passwd");
          ("content", `String "x");
        ]) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result)));
  ])

let edit_suite =
  ("edit", [
    Alcotest.test_case "apply single edit" `Quick (fun () ->
      with_tools (fun tools token ->
        let rel_name = "par_test_edit.txt" in
        let cwd = Sys.getcwd () in
        let oc = open_out rel_name in
        output_string oc "hello world";
        close_out oc;
        let cleanup () = (try Unix.unlink rel_name with _ -> ()); Sys.chdir cwd in
        let run () =
          let handler = find_tool "edit" tools in
          let result = handler (`Assoc [
            ("path", `String rel_name);
            ("edits", `List [`Assoc [
              ("old", `String "world");
              ("new", `String "OCaml");
            ]]);
          ]) token in
          match result with
          | Success _ -> ()
          | _ -> Alcotest.fail "expected Success"
        in
        Fun.protect ~finally:cleanup run));

    Alcotest.test_case "empty path rejected" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "edit" tools in
        let result = handler (`Assoc [
          ("path", `String "");
          ("edits", `List []);
        ]) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result)));

    Alcotest.test_case "old_text not found returns error" `Quick (fun () ->
      with_tools (fun tools token ->
        let rel_name = "par_test_edit_missing.txt" in
        let cwd = Sys.getcwd () in
        let oc = open_out rel_name in
        output_string oc "hello world";
        close_out oc;
        let cleanup () = (try Unix.unlink rel_name with _ -> ()); Sys.chdir cwd in
        let run () =
          let handler = find_tool "edit" tools in
          let result = handler (`Assoc [
            ("path", `String rel_name);
            ("edits", `List [`Assoc [
              ("old", `String "nonexistent text");
              ("new", `String "replacement");
            ]]);
          ]) token in
          Alcotest.check Alcotest.bool "is error" true (is_error result);
          let msg = match result with
            | Error { message; _ } -> message
            | _ -> Alcotest.fail "expected Error"
          in
          Alcotest.(check bool "contains old_text not found"
            true (string_contains msg "old_text was not found"));
          Alcotest.(check bool "contains Read the file first"
            true (string_contains msg "Read the file first"))
        in
        Fun.protect ~finally:cleanup run));
  ])

(* ------------------------------------------------------------------ *)
(* Wave 2A: actionable tool-error feedback — message-content tests     *)
(* ------------------------------------------------------------------ *)

let get_error_msg = function
  | Error { message; _ } -> message
  | _ -> Alcotest.fail "expected Error"

let error_contains result needle =
  string_contains (get_error_msg result) needle

let error_metadata_code = function
  | Error { metadata; _ } ->
    (match List.assoc_opt "code" metadata with
     | Some (`String s) -> s
     | _ -> "")
  | _ -> ""

let wave2a_file_tools_suite =
  ("wave2a_file_tool_errors", [
    (* ---- read ---- *)
    Alcotest.test_case "read: .. path → [workspace] + traversal" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "read" tools in
        let result = handler (`Assoc [("path", `String "../secret.txt")]) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result);
        Alcotest.check Alcotest.bool "has [workspace]" true (error_contains result "[workspace]");
        Alcotest.check Alcotest.bool "mentions .." true (error_contains result "contains '..'")));

    Alcotest.test_case "read: colon path → [workspace] + colon" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "read" tools in
        let result = handler (`Assoc [("path", `String "file:name.txt")]) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result);
        Alcotest.check Alcotest.bool "has [workspace]" true (error_contains result "[workspace]");
        Alcotest.check Alcotest.bool "mentions :" true (error_contains result "contains ':'")));

    Alcotest.test_case "read: absolute outside → [workspace] + outside" `Quick (fun () ->
      let tmp = Sys.getcwd () in
      let test_dir = Filename.concat tmp "par_ws_test_read_abs" in
      (try Unix.mkdir test_dir 0o755 with _ -> ());
      let cleanup () = (try Unix.rmdir test_dir with _ -> ()); Sys.chdir tmp in
      Fun.protect ~finally:cleanup (fun () ->
        with_tools_in test_dir (fun tools token ->
          let handler = find_tool "read" tools in
          let result = handler (`Assoc [("path", `String "/definitely/outside/file.txt")]) token in
          Alcotest.check Alcotest.bool "is error" true (is_error result);
          Alcotest.check Alcotest.bool "has [workspace]" true (error_contains result "[workspace]");
          Alcotest.check Alcotest.bool "mentions outside" true
            (error_contains result "absolute path outside the workspace"))));

    Alcotest.test_case "read: sensitive prefix → [workspace] + protected" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "read" tools in
        let result = handler (`Assoc [("path", `String "/etc/passwd")]) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result);
        Alcotest.check Alcotest.bool "has [workspace]" true (error_contains result "[workspace]");
        (* /etc/passwd hits sensitive-prefix check when /etc is in the sensitive list *)
        Alcotest.check Alcotest.bool "mentions protected or outside" true
          (error_contains result "protected location" || error_contains result "outside the workspace")));

    Alcotest.test_case "read: empty path → Path is required" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "read" tools in
        let result = handler (`Assoc [("path", `String "")]) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result);
        Alcotest.check Alcotest.bool "has [workspace]" true (error_contains result "[workspace]");
        Alcotest.check Alcotest.bool "says Path is required" true (error_contains result "Path is required")));

    (* ---- write ---- *)
    Alcotest.test_case "write: .. path → [workspace] + traversal" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "write" tools in
        let result = handler (`Assoc [("path", `String "../secret.txt"); ("content", `String "x")]) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result);
        Alcotest.check Alcotest.bool "has [workspace]" true (error_contains result "[workspace]");
        Alcotest.check Alcotest.bool "mentions .." true (error_contains result "contains '..'")));

    Alcotest.test_case "write: colon path → [workspace] + colon" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "write" tools in
        let result = handler (`Assoc [("path", `String "a:b.txt"); ("content", `String "x")]) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result);
        Alcotest.check Alcotest.bool "has [workspace]" true (error_contains result "[workspace]");
        Alcotest.check Alcotest.bool "mentions :" true (error_contains result "contains ':'")));

    Alcotest.test_case "write: empty path → Path is required" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "write" tools in
        let result = handler (`Assoc [("path", `String ""); ("content", `String "x")]) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result);
        Alcotest.check Alcotest.bool "has [workspace]" true (error_contains result "[workspace]");
        Alcotest.check Alcotest.bool "says Path is required" true (error_contains result "Path is required")));

    (* ---- edit ---- *)
    Alcotest.test_case "edit: .. path → [workspace] + traversal" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "edit" tools in
        let result = handler (`Assoc [("path", `String "../x.txt"); ("edits", `List [])]) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result);
        Alcotest.check Alcotest.bool "has [workspace]" true (error_contains result "[workspace]");
        Alcotest.check Alcotest.bool "mentions .." true (error_contains result "contains '..'")));

    Alcotest.test_case "edit: colon path → [workspace] + colon" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "edit" tools in
        let result = handler (`Assoc [("path", `String "a:b.txt"); ("edits", `List [])]) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result);
        Alcotest.check Alcotest.bool "has [workspace]" true (error_contains result "[workspace]");
        Alcotest.check Alcotest.bool "mentions :" true (error_contains result "contains ':'")));

    Alcotest.test_case "edit: empty path → Path is required" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "edit" tools in
        let result = handler (`Assoc [("path", `String ""); ("edits", `List [])]) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result);
        Alcotest.check Alcotest.bool "has [workspace]" true (error_contains result "[workspace]");
        Alcotest.check Alcotest.bool "says Path is required" true (error_contains result "Path is required")));

    (* ---- metadata code assertions ---- *)
    Alcotest.test_case "read: .. path → code workspace_parent_traversal" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "read" tools in
        let result = handler (`Assoc [("path", `String "../x")]) token in
        Alcotest.check Alcotest.string "code" "workspace_parent_traversal"
          (error_metadata_code result)));

    Alcotest.test_case "read: colon path → code workspace_colon" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "read" tools in
        let result = handler (`Assoc [("path", `String "a:b")]) token in
        Alcotest.check Alcotest.string "code" "workspace_colon"
          (error_metadata_code result)));
  ])

(* Check both the public staging API and the actual bytes written by the tool. *)
let check_patch_bytes ~before ~after diff =
  let read_file path = List.assoc_opt path before in
  let file_exists path = List.mem_assoc path before in
  let patches = match Apply_patch.parse_diff diff with
    | Ok patches -> patches
    | Error e -> Alcotest.failf "line %d: %s" e.line_num e.message
  in
  let staged = match Apply_patch.apply ~read_file ~file_exists patches with
    | Ok result -> result.staged
    | Error e -> Alcotest.fail (Apply_patch.string_of_apply_error e)
  in
  with_temp_tree (fun dir ->
    let path name = Filename.concat dir name in
    List.iter (fun (name, bytes) ->
      Out_channel.with_open_bin (path name) (fun oc -> output_string oc bytes)) before;
    with_tools_in dir (fun tools token ->
      match find_tool "apply_patch" tools (`Assoc ["patch", `String diff]) token with
      | Success _ -> ()
      | Error e -> Alcotest.fail e.message
      | _ -> Alcotest.fail "unexpected apply_patch result");
    Alcotest.(check int) "staged files" (List.length after) (List.length staged);
    List.iter (fun (name, bytes) ->
      Alcotest.(check string) ("staged " ^ name) bytes (List.assoc name staged);
      Alcotest.(check string) ("written " ^ name) bytes
        (In_channel.with_open_bin (path name) In_channel.input_all)) after)

let apply_patch_suite =
  ("apply_patch", [
    Alcotest.test_case "empty patch rejected by handler" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "apply_patch" tools in
        let result = handler (`Assoc [("patch", `String "")]) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result);
        Alcotest.check Alcotest.bool "has [patch]" true
          (error_contains result "[patch]")));

    Alcotest.test_case "malformed hunk header rejected" `Quick (fun () ->
      let diff = "--- a/test.txt\n+++ b/test.txt\n@@ bad header @@\n line\n" in
      match Apply_patch.parse_diff diff with
      | Error { message; _ } ->
        Alcotest.check Alcotest.bool "mentions malformed" true
          (string_contains message "Malformed")
      | Ok _ -> Alcotest.fail "expected parse error");

    Alcotest.test_case "empty diff rejected" `Quick (fun () ->
      match Apply_patch.parse_diff "" with
      | Error { message; _ } ->
        Alcotest.check Alcotest.bool "mentions empty" true
          (string_contains message "Empty")
      | Ok _ -> Alcotest.fail "expected parse error");

    Alcotest.test_case "adjacent files keep their own hunks" `Quick (fun () ->
      List.iter (fun boundary ->
        let diff = String.concat "\n" ([
          "--- a/b.txt"; "+++ b/b.txt"; "@@ -1 +1 @@"; "-old"; "+new"
        ] @ boundary @ [
          "--- a/a.txt"; "+++ b/a.txt"; "@@ -1,1 +1,1 @@"; "-one"; "+ONE";
          "@@ -6,1 +6,1 @@"; "-two"; "+TWO"
        ]) in
        match Apply_patch.parse_diff diff with
        | Ok [b; a] ->
          Alcotest.(check (list (pair string int))) "files and hunk counts"
            ["b.txt", 1; "a.txt", 2]
            [b.new_path, List.length b.hunks; a.new_path, List.length a.hunks]
        | Ok files -> Alcotest.failf "expected two files, got %d" (List.length files)
        | Error e -> Alcotest.fail e.message)
        [[]; ["diff --git a/a.txt b/a.txt"; "index 1234567..7654321 100644"]]);

    Alcotest.test_case "header-shaped body lines are edits" `Quick (fun () ->
      let diff = "--- a/x\n+++ b/x\n@@ -1 +1 @@\n--- old\n+++ new\n" in
      match Apply_patch.parse_diff diff with
      | Ok [{ hunks = [{ lines = [Removed "-- old"; Added "++ new"]; _ }]; _ }] -> ()
      | _ -> Alcotest.fail "expected literal removal and addition");

    Alcotest.test_case "reject mismatched hunk counts at the offending line" `Quick (fun () ->
      List.iter (fun (body, expected_line) ->
        let diff = "--- a/x\n+++ b/x\n" ^ body in
        match Apply_patch.parse_diff diff with
        | Error e -> Alcotest.(check int) "line" expected_line e.line_num
        | Ok _ -> Alcotest.fail "expected a hunk count error")
        ["@@ -1,2 +1 @@\n-old\n+new\n", 6;
         "@@ -1 +1 @@\n-old\n-extra\n+new\n", 5;
         "@@ -1 +1 @@\n-old\n+new\n+extra\n", 6;
         "@@ -1 +1,2 @@\n-old\n+new\n@@ -3 +3 @@\n", 6]);

    Alcotest.test_case "reject misplaced EOF markers at the offending line" `Quick (fun () ->
      let marker = "\\ No newline at end of file\n" in
      List.iter (fun (body, line) ->
        match Apply_patch.parse_diff ("--- a/x\n+++ b/x\n" ^ body) with
        | Error e -> Alcotest.(check int) "line" line e.line_num
        | Ok _ -> Alcotest.fail "accepted misplaced EOF marker")
        [("@@ -1 +1 @@\n" ^ marker ^ "-a\n+b\n", 4);
         ("@@ -1 +1,2 @@\n-a\n+b\n" ^ marker ^ "+c\n", 6);
         ("@@ -1 +1 @@\n-a\n+b\n" ^ marker ^ marker, 7);
         ("@@ -1 +1 @@\n-a\n+b\n" ^ marker ^ "@@ -2 +2 @@\n-c\n+d\n", 7)]);

    Alcotest.test_case "EOF mismatch prevents all writes" `Quick (fun () ->
      let diff =
        "--- /dev/null\n+++ b/new.txt\n@@ -0,0 +1 @@\n+done\n" ^
        "--- a/old.txt\n+++ b/old.txt\n@@ -1 +1 @@\n-old\n+new\n"
      in
      with_temp_tree (fun dir ->
        write_file_at dir "old.txt" "old";
        with_tools_in dir (fun tools token ->
          let result = find_tool "apply_patch" tools (`Assoc ["patch", `String diff]) token in
          Alcotest.(check string) "error" "patch_context_mismatch" (error_metadata_code result);
          Alcotest.(check bool) "mentions newline" true (error_contains result "newline"));
        Alcotest.(check bool) "no creation" false (Sys.file_exists (Filename.concat dir "new.txt"));
        Alcotest.(check string) "no edit" "old"
          (In_channel.with_open_bin (Filename.concat dir "old.txt") In_channel.input_all)));

    Alcotest.test_case "single hunk parse + apply" `Quick (fun () ->
      let diff = "--- a/test.txt\n+++ b/test.txt\n@@ -1,3 +1,3 @@\n line1\n-line2\n+line2_modified\n line3\n" in
      match Apply_patch.parse_diff diff with
      | Error e -> Alcotest.failf "parse error: %s" e.message
      | Ok patches ->
        let read_file _ = Some "line1\nline2\nline3\n" in
        let file_exists _ = true in
        (match Apply_patch.apply ~read_file ~file_exists patches with
         | Error e -> Alcotest.failf "apply error: %s" (Apply_patch.string_of_apply_error e)
         | Ok { report; staged } ->
           Alcotest.check Alcotest.int "files_changed" 1 report.files_changed;
           Alcotest.check Alcotest.int "hunks_applied" 1 report.hunks_applied;
           Alcotest.check Alcotest.int "insertions" 1 report.insertions;
           Alcotest.check Alcotest.int "deletions" 1 report.deletions;
           let content = List.assoc "test.txt" staged in
           Alcotest.(check string) "complete file" "line1\nline2_modified\nline3\n" content));

    Alcotest.test_case "new files with independent EOF markers (#76)" `Quick (fun () ->
      check_patch_bytes ~before:[]
        ~after:["new.txt", "done\n"; "raw.txt", "done"; "blank", "\n"; "crlf", "ok\r\n\n"]
        ("--- /dev/null\n+++ b/new.txt\n@@ -0,0 +1 @@\n+done\n" ^
         "--- /dev/null\n+++ b/raw.txt\n@@ -0,0 +1 @@\n+done\n\\ No newline at end of file\n" ^
         "--- /dev/null\n+++ b/blank\n@@ -0,0 +1 @@\n+\n" ^
         "--- /dev/null\n+++ b/crlf\n@@ -0,0 +1,2 @@\n+ok\r\n+\n"));

    Alcotest.test_case "old and new EOF markers are independent" `Quick (fun () ->
      let marker = "\\ No newline at end of file\n" in
      check_patch_bytes
        ~before:["add", "same"; "drop", "same\n"; "both", "old"; "empty", "last\n"]
        ~after:["add", "same\n"; "drop", "same"; "both", "new"; "empty", ""]
        ("--- a/add\n+++ b/add\n@@ -1 +1 @@\n-same\n" ^ marker ^ "+same\n" ^
         "--- a/drop\n+++ b/drop\n@@ -1 +1 @@\n-same\n+same\n" ^ marker ^
         "--- a/both\n+++ b/both\n@@ -1 +1 @@\n-old\n" ^ marker ^ "+new\n" ^ marker ^
         "--- a/empty\n+++ b/empty\n@@ -1 +0,0 @@\n-last\n"));

    Alcotest.test_case "preserve prefix, suffix and unterminated context" `Quick (fun () ->
      check_patch_bytes
        ~before:["mid", "keep\r\nold\ntail"; "eof", "keep\nold\ntail"; "noop", "x\n\n"]
        ~after:["mid", "keep\r\nnew\ntail"; "eof", "keep\nnew\ntail"; "noop", "x\n\n"]
        ("--- a/mid\n+++ b/mid\n@@ -2 +2 @@\n-old\n+new\n" ^
         "--- a/eof\n+++ b/eof\n@@ -2,2 +2,2 @@\n-old\n+new\n tail\n\\ No newline at end of file\n" ^
         "--- a/noop\n+++ b/noop\n"));

    Alcotest.test_case "multiple hunks use original positions after insertions" `Quick (fun () ->
      check_patch_bytes
        ~before:["many", "first\nrepeat\nrepeat\nlast\n"]
        ~after:["many", "first\ninsert\nrepeat\nchanged\nlast\nend\n"]
        ("--- a/many\n+++ b/many\n@@ -1,0 +2 @@\n+insert\n" ^
         "@@ -3 +4 @@\n-repeat\n+changed\n@@ -4,0 +6 @@\n+end\n"));

    Alcotest.test_case "multi-file patch" `Quick (fun () ->
      let diff = "--- a/a.txt\n+++ b/a.txt\n@@ -1,2 +1,2 @@\n hello\n-world\n+ocaml\n\n--- a/b.txt\n+++ b/b.txt\n@@ -1,2 +1,2 @@\n foo\n-bar\n+baz\n" in
      match Apply_patch.parse_diff diff with
      | Error e -> Alcotest.failf "parse error: %s" e.message
      | Ok patches ->
        Alcotest.check Alcotest.int "2 files" 2 (List.length patches);
        let files = Hashtbl.create 2 in
        Hashtbl.replace files "a.txt" "hello\nworld\n";
        Hashtbl.replace files "b.txt" "foo\nbar\n";
        let read_file p = Hashtbl.find_opt files p in
        let file_exists p = Hashtbl.mem files p in
        (match Apply_patch.apply ~read_file ~file_exists patches with
         | Error e -> Alcotest.failf "apply error: %s" (Apply_patch.string_of_apply_error e)
         | Ok { report; _ } ->
           Alcotest.check Alcotest.int "files_changed" 2 report.files_changed;
           Alcotest.check Alcotest.int "hunks_applied" 2 report.hunks_applied));

    Alcotest.test_case "offset recovery when context shifted" `Quick (fun () ->
      let diff = "--- a/test.txt\n+++ b/test.txt\n@@ -5,3 +5,3 @@\n context_before\n-old_line\n+new_line\n context_after\n" in
      match Apply_patch.parse_diff diff with
      | Error e -> Alcotest.failf "parse error: %s" e.message
      | Ok patches ->
        let original =
          "line1\nline2\nline3\nline4\nshift\n\
           context_before\nold_line\ncontext_after\nline8\n"
        in
        let read_file _ = Some original in
        let file_exists _ = true in
        (match Apply_patch.apply ~read_file ~file_exists patches with
         | Error e -> Alcotest.failf "offset recovery failed: %s"
                        (Apply_patch.string_of_apply_error e)
         | Ok { report; staged } ->
           Alcotest.check Alcotest.int "hunks_applied" 1 report.hunks_applied;
           let content = List.assoc "test.txt" staged in
           Alcotest.(check string) "preserve both sides of shifted hunk"
             "line1\nline2\nline3\nline4\nshift\ncontext_before\nnew_line\ncontext_after\nline8\n"
             content));

    Alcotest.test_case "context mismatch error reports details" `Quick (fun () ->
      let diff = "--- a/test.txt\n+++ b/test.txt\n@@ -1,3 +1,3 @@\n line1\n-line2\n+line2_mod\n line3\n" in
      match Apply_patch.parse_diff diff with
      | Error e -> Alcotest.failf "parse error: %s" e.message
      | Ok patches ->
        let read_file _ = Some "completely\ndifferent\ncontent\n" in
        let file_exists _ = true in
        (match Apply_patch.apply ~read_file ~file_exists patches with
         | Ok _ -> Alcotest.fail "expected context mismatch"
         | Error e ->
           let msg = Apply_patch.string_of_apply_error e in
           Alcotest.check Alcotest.bool "has [patch]" true
             (string_contains msg "[patch]");
           Alcotest.check Alcotest.bool "has file name" true
             (string_contains msg "test.txt");
           Alcotest.check Alcotest.bool "mentions context mismatch" true
             (string_contains msg "Context mismatch")));

    Alcotest.test_case "binary files skipped" `Quick (fun () ->
      let diff = "Binary files a/image.png and b/image.png differ\n--- a/text.txt\n+++ b/text.txt\n@@ -1,1 +1,1 @@\n-old\n+new\n" in
      match Apply_patch.parse_diff diff with
      | Error e -> Alcotest.failf "parse error: %s" e.message
      | Ok patches ->
        let binary_p = List.find (fun p -> p.Apply_patch.is_binary) patches in
        let text_p = List.find (fun p -> not p.Apply_patch.is_binary) patches in
        Alcotest.check Alcotest.string "binary path" "image.png"
          binary_p.new_path;
        Alcotest.check Alcotest.string "text path" "text.txt"
          text_p.new_path);

    Alcotest.test_case "file not found error" `Quick (fun () ->
      let diff = "--- a/missing.txt\n+++ b/missing.txt\n@@ -1,1 +1,1 @@\n-old\n+new\n" in
      match Apply_patch.parse_diff diff with
      | Error e -> Alcotest.failf "parse error: %s" e.message
      | Ok patches ->
        let read_file _ = None in
        let file_exists _ = false in
        (match Apply_patch.apply ~read_file ~file_exists patches with
         | Ok _ -> Alcotest.fail "expected file not found"
         | Error (Apply_patch.File_not_found p) ->
           Alcotest.check Alcotest.string "path" "missing.txt" p
         | Error e -> Alcotest.failf "wrong error: %s"
                        (Apply_patch.string_of_apply_error e)));

    Alcotest.test_case "new file creation" `Quick (fun () ->
      let diff = "--- /dev/null\n+++ b/new.txt\n@@ -0,0 +1,2 @@\n+hello\n+world\n" in
      match Apply_patch.parse_diff diff with
      | Error e -> Alcotest.failf "parse error: %s" e.message
      | Ok patches ->
        Alcotest.check Alcotest.bool "is_new" true
          (List.hd patches).Apply_patch.is_new;
        let read_file _ = None in
        let file_exists _ = false in
        (match Apply_patch.apply ~read_file ~file_exists patches with
         | Error e -> Alcotest.failf "apply error: %s"
                        (Apply_patch.string_of_apply_error e)
         | Ok { staged; _ } ->
           let content = List.assoc "new.txt" staged in
           Alcotest.(check string) "new file" "hello\nworld\n" content));

    Alcotest.test_case "new file already exists rejected" `Quick (fun () ->
      let diff = "--- /dev/null\n+++ b/existing.txt\n@@ -0,0 +1,1 @@\n+content\n" in
      match Apply_patch.parse_diff diff with
      | Error e -> Alcotest.failf "parse error: %s" e.message
      | Ok patches ->
        let read_file _ = Some "old content" in
        let file_exists _ = true in
        (match Apply_patch.apply ~read_file ~file_exists patches with
         | Ok _ -> Alcotest.fail "expected already exists error"
         | Error (Apply_patch.File_already_exists p) ->
           Alcotest.check Alcotest.string "path" "existing.txt" p
         | Error e -> Alcotest.failf "wrong error: %s"
                        (Apply_patch.string_of_apply_error e)));

    Alcotest.test_case "deletion hunk" `Quick (fun () ->
      let diff = "--- a/deleteme.txt\n+++ /dev/null\n@@ -1,2 +0,0 @@\n-line1\n-line2\n" in
      match Apply_patch.parse_diff diff with
      | Error e -> Alcotest.failf "parse error: %s" e.message
      | Ok patches ->
        Alcotest.check Alcotest.bool "is_deleted" true
          (List.hd patches).Apply_patch.is_deleted);

    Alcotest.test_case "handler dry_run writes nothing" `Quick (fun () ->
      let rel_name = "par_test_dry_run.txt" in
      let oc = open_out rel_name in
      output_string oc "original content\n";
      close_out oc;
      let cleanup () = (try Unix.unlink rel_name with _ -> ()) in
      let run () =
        with_tools (fun tools token ->
          let handler = find_tool "apply_patch" tools in
          let diff = Printf.sprintf
            "--- a/%s\n\
             +++ b/%s\n\
             @@ -1,1 +1,1 @@\n\
             -original content\n\
             +modified content\n"
            rel_name rel_name
          in
          let result = handler (`Assoc [
            ("patch", `String diff);
            ("dry_run", `Bool true);
          ]) token in
          match result with
          | Success json ->
            Alcotest.check Alcotest.bool "dry_run flag" true
              (Yojson.Safe.Util.(json |> member "dry_run" |> to_bool));
            let ic = open_in rel_name in
            let actual = input_line ic in
            close_in ic;
            Alcotest.check Alcotest.bool "file unchanged" true
              (string_contains actual "original content")
          | Error { message; _ } -> Alcotest.failf "handler error: %s" message
          | _ -> Alcotest.fail "unexpected result")
      in
      Fun.protect ~finally:cleanup run);

    Alcotest.test_case "handler workspace path-traversal rejected" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "apply_patch" tools in
        let diff = "--- a/../secret.txt\n+++ b/../secret.txt\n@@ -1,1 +1,1 @@\n-x\n+y\n" in
        let result = handler (`Assoc [("patch", `String diff)]) token in
        Alcotest.check Alcotest.bool "is error" true (is_error result);
        Alcotest.check Alcotest.bool "has [workspace]" true
          (error_contains result "[workspace]")));

    Alcotest.test_case "handler applies and writes file" `Quick (fun () ->
      let rel_name = "par_test_apply_write.txt" in
      let oc = open_out rel_name in
      output_string oc "hello world\n";
      close_out oc;
      let cleanup () = (try Unix.unlink rel_name with _ -> ()) in
      let run () =
        with_tools (fun tools token ->
          let handler = find_tool "apply_patch" tools in
          let diff = Printf.sprintf
            "--- a/%s\n\
             +++ b/%s\n\
             @@ -1,1 +1,1 @@\n\
             -hello world\n\
             +hello ocaml\n"
            rel_name rel_name
          in
          let result = handler (`Assoc [("patch", `String diff)]) token in
          match result with
          | Success json ->
            Alcotest.check Alcotest.int "files_changed" 1
              (int_field json "files_changed");
            let actual = In_channel.with_open_bin rel_name In_channel.input_all in
            Alcotest.check Alcotest.string "written" "hello ocaml\n" actual
          | Error { message; _ } -> Alcotest.failf "handler error: %s" message
          | _ -> Alcotest.fail "unexpected result")
      in
      Fun.protect ~finally:cleanup run);
  ])

(* GitHub #40: the builtin bash handler is a placeholder replaced by
   Runtime.install_bash_tool, but it still parses the arguments first. An
   integer timeout must reach the placeholder error instead of raising. *)
let bash_argument_suite =
  ("bash arguments", [
    Alcotest.test_case "integer timeout reaches the placeholder error" `Quick (fun () ->
      with_tools (fun tools token ->
        let handler = find_tool "bash" tools in
        let result = handler
          (`Assoc [
            ("argv", `List [`String "echo"; `String "x"]);
            ("timeout", `Int 30);
          ]) token in
        match result with
        | Error { category = Internal _; _ } ->
          Alcotest.check Alcotest.bool "mentions install_bash_tool" true
            (error_contains result "install_bash_tool")
        | Error { category; message; _ } ->
          Alcotest.failf "expected Internal placeholder error, got %s: %s"
            (match category with
             | Invalid_input s -> "Invalid_input " ^ s
             | External_failure s -> "External_failure " ^ s
             | Permission_denied s -> "Permission_denied " ^ s
             | Rate_limited -> "Rate_limited"
             | Timeout -> "Timeout"
             | Internal s -> "Internal " ^ s
             | Quota_exceeded _ -> "Quota_exceeded";
             | Embedding_unsupported -> "Embedding_unsupported"
             | Cancelled _ -> "cancelled")
            message
        | _ -> Alcotest.fail "expected an Error result"));
  ])

let () =
  Alcotest.run "Builtin Tools" [
    calculator_suite;
    get_time_suite;
    echo_suite;
    bash_argument_suite;
    generate_uuid_suite;
    hash_text_suite;
    generate_password_suite;
    string_stats_suite;
    json_format_suite;
    convert_temperature_suite;
    url_encode_suite;
    fetch_url_suite;
    read_webpage_suite;
    web_search_suite;
    read_suite;
    ls_suite;
    find_suite;
    grep_suite;
    write_suite;
    edit_suite;
    wave2a_file_tools_suite;
    apply_patch_suite;
  ]

open Par

let is_windows = Sys.os_type = "Win32"

let contains haystack needle =
  let h = String.length haystack and n = String.length needle in
  let rec loop i =
    i + n <= h
    && (String.sub haystack i n = needle || loop (i + 1))
  in
  n = 0 || loop 0

let error_to_string (e : Types.error_category) =
  match e with
  | Types.Timeout -> "Timeout"
  | Types.Invalid_input s -> "Invalid_input: " ^ s
  | Types.External_failure s -> "External_failure: " ^ s
  | Types.Rate_limited -> "Rate_limited"
  | Types.Quota_exceeded q ->
    Printf.sprintf "Quota_exceeded(limit=%d)" q.limit
  | Types.Permission_denied s -> "Permission_denied: " ^ s
  | Types.Internal s -> "Internal: " ^ s
  | Types.Embedding_unsupported -> "Embedding_unsupported"
  | Types.Cancelled _ -> "Cancelled"

let test_config : Types.runtime_config = {
  Types.persistence = `Sqlite ":memory:";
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

let recording_manager (type tag)
    (base : [> tag Eio.Process.mgr_ty] Eio.Resource.t) pid_ref =
  let Eio.Resource.T (state, ops) = base in
  let module Manager = (val Eio.Resource.get ops Eio.Process.Pi.Mgr) in
  let module Recording = struct
    include Manager

    let spawn t ~sw ?cwd ?stdin ?stdout ?stderr ?env ?executable argv =
      let child =
        Manager.spawn t ~sw ?cwd ?stdin ?stdout ?stderr ?env ?executable argv
      in
      let Eio.Resource.T (child_state, child_ops) = child in
      let module Process =
        (val Eio.Resource.get child_ops Eio.Process.Pi.Process)
      in
      pid_ref := Some (Process.pid child_state);
      Eio.Resource.T (child_state, child_ops)
  end in
  Eio.Resource.T (state, Eio.Process.Pi.mgr (module Recording))

let with_bash_tool ?wrap_manager f =
  Eio_main.run @@ fun env ->
  Eio.Switch.run @@ fun sw ->
  let mgr =
    let base = Eio.Stdenv.process_mgr env in
    match wrap_manager with
    | Some wrap -> wrap base
    | None -> base
  in
  let clock = Eio.Stdenv.clock env in
  let fs = Eio.Stdenv.fs env in
  match Runtime.create ~config:test_config sw with
  | Error e -> Alcotest.failf "Runtime.create: %s" (error_to_string e)
  | Ok rt ->
    Fun.protect ~finally:(fun () -> ignore (Runtime.close rt)) (fun () ->
      match Runtime.install_bash_tool ~process_mgr:mgr ~clock ~fs rt with
      | Error e -> Alcotest.failf "install_bash_tool: %s" (error_to_string e)
      | Ok () ->
        let handler =
          match Tool_registry.resolve (Runtime.tool_registry rt) "bash" with
          | Some h -> h
          | None -> Alcotest.fail "bash handler missing"
        in
        f env sw rt handler)

let bash_input ?(timeout = 5.0) argv =
  `Assoc [
    ("argv", `List (List.map (fun s -> `String s) argv));
    ("timeout", `Float timeout);
  ]

let output_argv =
  if is_windows then
    ["cmd.exe"; "/d"; "/c"; "echo"; "par-native-process"]
  else
    ["sh"; "-c"; "printf par-native-process"]

let long_running_argv =
  if is_windows then
    ["ping.exe"; "-n"; "30"; "127.0.0.1"]
  else
    ["sleep"; "30"]

let test_pipe_roundtrip () =
  with_bash_tool (fun _env sw _rt handler ->
    let token = Cancellation.create_token sw in
    match handler (bash_input output_argv) token with
    | Success output ->
      let stdout =
        Yojson.Safe.Util.(output |> member "stdout" |> to_string)
      in
      Alcotest.(check bool) "stdout captured over pipe" true
        (contains stdout "par-native-process")
    | Error { category; message; _ } ->
      Alcotest.failf "bash failed: %s: %s" (error_to_string category) message
    | Handoff _ | Approval_required _ | Success_content _ ->
      Alcotest.fail "unexpected non-execution result")

let test_portable_pipe_roundtrip () =
  Eio_main.run @@ fun env ->
  Eio.Switch.run @@ fun sw ->
  let source, sink =
    Par__Portable_process_pipe.pipe ~sw
      (Eio.Stdenv.process_mgr env)
  in
  Eio.Fiber.fork ~sw (fun () ->
    Eio.Flow.copy_string "portable-pipe-data" sink;
    Eio.Flow.close sink);
  let got =
    Eio.Buf_read.parse_exn ~max_size:1024 Eio.Buf_read.take_all source
  in
  Eio.Flow.close source;
  Alcotest.(check string) "portable pipe data" "portable-pipe-data" got

let test_timeout_terminates_child () =
  let pid_ref = ref None in
  with_bash_tool
    ~wrap_manager:(fun mgr -> recording_manager mgr pid_ref)
    (fun _env sw _rt handler ->
    let token = Cancellation.create_token sw in
    let input = bash_input ~timeout:0.2 long_running_argv in
    (match handler input token with
     | Error { category = Timeout; _ } -> ()
     | Error { category; message; _ } ->
       Alcotest.failf "expected Timeout, got %s: %s"
         (error_to_string category) message
     | Success _ -> Alcotest.fail "long-running process returned success"
     | Handoff _ | Approval_required _ | Success_content _ ->
       Alcotest.fail "unexpected non-execution result");
    match !pid_ref with
    | None -> Alcotest.fail "timeout test never spawned a child"
    | Some pid ->
      Alcotest.(check bool) "timed-out child was terminated" false
        (Par__Invoke_lease.process_alive pid))

let test_cancel_terminates_child () =
  let pid_ref = ref None in
  with_bash_tool
    ~wrap_manager:(fun mgr -> recording_manager mgr pid_ref)
    (fun env sw _rt handler ->
    let token = Cancellation.create_token sw in
    let promise, resolver = Eio.Promise.create () in
    Eio.Fiber.fork ~sw (fun () ->
      Eio.Promise.resolve resolver
        (handler (bash_input ~timeout:10.0 long_running_argv) token));
    Eio.Time.sleep (Eio.Stdenv.clock env) 0.2;
    Cancellation.request_cancel token User_cancelled;
    (match Eio.Promise.await promise with
     | Error { category = Cancelled _; _ } -> ()
     | Error { category; message; _ } ->
       Alcotest.failf "expected Cancelled, got %s: %s"
         (error_to_string category) message
     | Success _ -> Alcotest.fail "cancelled process returned success"
     | Handoff _ | Approval_required _ | Success_content _ ->
       Alcotest.fail "unexpected non-execution result");
    match !pid_ref with
    | None -> Alcotest.fail "cancel test never spawned a child"
    | Some pid ->
      Alcotest.(check bool) "cancelled child was terminated" false
        (Par__Invoke_lease.process_alive pid))

let () =
  Alcotest.run "native_process" [
    ("process", [
       Alcotest.test_case "portable pipe round-trips" `Quick
         test_portable_pipe_roundtrip;
       Alcotest.test_case "stdout round-trips over child pipes" `Quick
         test_pipe_roundtrip;
       Alcotest.test_case "timeout terminates the child" `Quick
         test_timeout_terminates_child;
       Alcotest.test_case "cancellation terminates the child" `Quick
         test_cancel_terminates_child;
    ]);
  ]

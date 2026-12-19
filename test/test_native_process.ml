open Par

let is_windows = Sys.os_type = "Win32"

let self_exe () =
  let path = Sys.executable_name in
  if Filename.is_relative path then Filename.concat (Sys.getcwd ()) path
  else path

let drain_source flow =
  let buf = Buffer.create 256 in
  let chunk = Cstruct.create 4096 in
  let rec loop () =
    match Eio.Flow.single_read flow chunk with
    | 0 -> ()
    | n ->
      Buffer.add_string buf (Cstruct.to_string chunk ~off:0 ~len:n);
      loop ()
    | exception End_of_file -> ()
  in
  loop ();
  Buffer.contents buf

let run_echo_helper () =
  Eio_main.run @@ fun env ->
  let reader =
    Eio.Buf_read.of_flow (Eio.Stdenv.stdin env)
      ~initial_size:4096 ~max_size:1_048_576
  in
  let data = Eio.Buf_read.take_all reader in
  Eio.Flow.copy_string data (Eio.Stdenv.stdout env);
  exit 0

let run_stdio_helper () =
  Eio_main.run @@ fun env ->
  Eio.Flow.copy_string "stdout-data" (Eio.Stdenv.stdout env);
  Eio.Flow.copy_string "stderr-data" (Eio.Stdenv.stderr env);
  exit 7

let run_sleeper_helper () =
  Eio_main.run @@ fun env ->
  Eio.Time.sleep (Eio.Stdenv.clock env) 60.0;
  exit 0

let run_tree_parent_helper () =
  Eio_main.run @@ fun env ->
  Eio.Switch.run @@ fun sw ->
  let mgr = Eio.Stdenv.process_mgr env in
  let child = Eio.Process.spawn ~sw mgr [self_exe (); "--sleeper"] in
  Printf.printf "%d\n%!" (Eio.Process.pid child);
  match Eio.Process.await child with
  | `Exited n -> exit n
  | `Signaled _ -> exit 1

let maybe_run_helper () =
  if Array.length Sys.argv > 1 then
    match Sys.argv.(1) with
    | "--echo" -> run_echo_helper ()
    | "--stdio" -> run_stdio_helper ()
    | "--sleeper" -> run_sleeper_helper ()
    | "--tree-parent" -> run_tree_parent_helper ()
    | _ -> ()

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

let with_process_transport ?cancellation_token argv f =
  Eio_main.run @@ fun env ->
  Eio.Switch.run @@ fun sw ->
  let mgr = Eio.Stdenv.process_mgr env in
  let pipes = Process_transport.create_pipes ~sw mgr in
  match Process_transport.spawn ~sw ~process_mgr:mgr ~pipes
          ?cancellation_token argv with
  | Result.Error e ->
    Alcotest.failf "Process_transport.spawn failed: %s" (error_to_string e)
  | Ok proc ->
    Fun.protect
      ~finally:(fun () ->
        Process_transport.terminate proc;
        Process_transport.close_pipes pipes)
      (fun () -> f env sw proc pipes)

let test_process_transport_roundtrip () =
  with_process_transport [self_exe (); "--echo"]
    (fun _env _sw proc pipes ->
      Eio.Flow.copy_string "host-process-data"
        (Process_transport.stdin pipes);
      Eio.Flow.close (Process_transport.stdin pipes);
      let out, err =
        Eio.Fiber.pair
          (fun () -> drain_source (Process_transport.stdout pipes))
          (fun () -> drain_source (Process_transport.stderr pipes))
      in
      let status = Process_transport.await proc in
      Alcotest.(check string) "stdout streamed" "host-process-data" out;
      Alcotest.(check string) "stderr empty" "" err;
      match status with
      | `Exited 0 -> ()
      | `Exited n -> Alcotest.failf "expected exit 0, got %d" n
      | `Signaled s -> Alcotest.failf "expected exit 0, got signal %d" s)

let test_process_transport_streams_both () =
  with_process_transport [self_exe (); "--stdio"]
    (fun _env _sw proc pipes ->
      let out, err =
        Eio.Fiber.pair
          (fun () -> drain_source (Process_transport.stdout pipes))
          (fun () -> drain_source (Process_transport.stderr pipes))
      in
      let status = Process_transport.await proc in
      Alcotest.(check string) "stdout streamed" "stdout-data" out;
      Alcotest.(check string) "stderr streamed" "stderr-data" err;
      match status with
      | `Exited 7 -> ()
      | `Exited n -> Alcotest.failf "expected exit 7, got %d" n
      | `Signaled s -> Alcotest.failf "expected exit 7, got signal %d" s)

let wait_until_dead clock label pid =
  let deadline = Unix.gettimeofday () +. 5.0 in
  while Par__Invoke_lease.process_alive pid
        && Unix.gettimeofday () < deadline do
    Eio.Time.sleep clock 0.05
  done;
  Alcotest.(check bool) (label ^ " process exited") false
    (Par__Invoke_lease.process_alive pid)

let read_pid_and_reader pipes =
  let reader =
    Eio.Buf_read.of_flow (Process_transport.stdout pipes)
      ~initial_size:64 ~max_size:256
  in
  let pid = int_of_string (String.trim (Eio.Buf_read.line reader)) in
  (pid, reader)

let test_process_transport_cancel_tree () =
  Eio_main.run @@ fun env ->
  Eio.Switch.run @@ fun sw ->
  let mgr = Eio.Stdenv.process_mgr env in
  let clock = Eio.Stdenv.clock env in
  let pipes = Process_transport.create_pipes ~sw mgr in
  let token = Cancellation.create_token sw in
  match Process_transport.spawn ~sw ~process_mgr:mgr ~pipes
          ~cancellation_token:token [self_exe (); "--tree-parent"] with
  | Result.Error e ->
    Alcotest.failf "spawn failed: %s" (error_to_string e)
  | Ok proc ->
    Fun.protect
      ~finally:(fun () ->
        Process_transport.terminate proc;
        Process_transport.close_pipes pipes)
      (fun () ->
        let child_pid = Process_transport.pid proc in
        let descendant_pid, reader = read_pid_and_reader pipes in
        Alcotest.(check bool) "descendant started" true
          (Par__Invoke_lease.process_alive descendant_pid);
        Cancellation.request_cancel token User_cancelled;
        ignore (Process_transport.await proc);
        wait_until_dead clock "child" child_pid;
        wait_until_dead clock "descendant" descendant_pid;
        Alcotest.(check string) "stdout EOF after cancel" ""
          (Eio.Buf_read.take_all reader);
        Alcotest.(check string) "stderr EOF after cancel" ""
          (drain_source (Process_transport.stderr pipes)))

let test_process_transport_timeout_tree () =
  Eio_main.run @@ fun env ->
  Eio.Switch.run @@ fun sw ->
  let mgr = Eio.Stdenv.process_mgr env in
  let clock = Eio.Stdenv.clock env in
  let pipes = Process_transport.create_pipes ~sw mgr in
  match Process_transport.spawn ~sw ~process_mgr:mgr ~pipes
          [self_exe (); "--tree-parent"] with
  | Result.Error e ->
    Alcotest.failf "spawn failed: %s" (error_to_string e)
  | Ok proc ->
    Fun.protect
      ~finally:(fun () ->
        Process_transport.terminate proc;
        Process_transport.close_pipes pipes)
      (fun () ->
        let child_pid = Process_transport.pid proc in
        let descendant_pid, reader = read_pid_and_reader pipes in
        (match Process_transport.await_with_timeout ~clock 0.2 proc with
         | Result.Error `Timeout -> ()
         | Ok status ->
           Alcotest.failf "expected timeout, got status %s"
             (match status with
              | `Exited n -> Printf.sprintf "Exited %d" n
              | `Signaled s -> Printf.sprintf "Signaled %d" s));
        wait_until_dead clock "child" child_pid;
        wait_until_dead clock "descendant" descendant_pid;
        Alcotest.(check string) "stdout EOF after timeout" ""
          (Eio.Buf_read.take_all reader);
        Alcotest.(check string) "stderr EOF after timeout" ""
          (drain_source (Process_transport.stderr pipes)))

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
  maybe_run_helper ();
  Alcotest.run "native_process" [
    ("process", [
       Alcotest.test_case "portable pipe round-trips" `Quick
         test_portable_pipe_roundtrip;
       Alcotest.test_case "Process_transport streams stdin/stdout" `Quick
         test_process_transport_roundtrip;
       Alcotest.test_case "Process_transport streams stdout/stderr" `Quick
         test_process_transport_streams_both;
       Alcotest.test_case "Process_transport cancellation kills tree" `Quick
         test_process_transport_cancel_tree;
       Alcotest.test_case "Process_transport timeout kills tree" `Quick
         test_process_transport_timeout_tree;
       Alcotest.test_case "stdout round-trips over child pipes" `Quick
         test_pipe_roundtrip;
       Alcotest.test_case "timeout terminates the child" `Quick
         test_timeout_terminates_child;
       Alcotest.test_case "cancellation terminates the child" `Quick
         test_cancel_terminates_child;
    ]);
  ]

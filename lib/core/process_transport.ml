open Types

type source = Portable_process_pipe.source
type sink = Portable_process_pipe.sink

type pipes = {
  stdin : sink;
  stdout : source;
  stderr : source;
  stdin_child : Portable_process_pipe.source;
  stdout_child : Portable_process_pipe.sink;
  stderr_child : Portable_process_pipe.sink;
  mutable consumed : bool;
  mutable child_ends_closed : bool;
  mutable closed : bool;
}

let stdin t = t.stdin
let stdout t = t.stdout
let stderr t = t.stderr

let close_quietly flow =
  try Eio.Flow.close flow with _ -> ()

let close_child_ends t =
  if not t.child_ends_closed then begin
    t.child_ends_closed <- true;
    close_quietly t.stdin_child;
    close_quietly t.stdout_child;
    close_quietly t.stderr_child
  end

let close_pipes t =
  close_child_ends t;
  if not t.closed then begin
    t.closed <- true;
    close_quietly t.stdin;
    close_quietly t.stdout;
    close_quietly t.stderr
  end

let create_pipes ~sw process_mgr =
  let stdin_child, stdin = Portable_process_pipe.pipe ~sw process_mgr in
  let stdout, stdout_child = Portable_process_pipe.pipe ~sw process_mgr in
  let stderr, stderr_child = Portable_process_pipe.pipe ~sw process_mgr in
  {
    stdin;
    stdout;
    stderr;
    stdin_child;
    stdout_child;
    stderr_child;
    consumed = false;
    child_ends_closed = false;
    closed = false;
  }

type live = {
  proc : Eio_unix.Process.ty Eio.Resource.t;
  pid : int;
  exited : bool ref;
}

type t = {
  live : live;
  pipes : pipes;
  unregister_cancel : unit -> unit;
}

external win32_terminate_descendants : int -> unit
  = "par_win32_terminate_descendants"

let terminate_live live =
  if not !(live.exited) then begin
    if Sys.os_type = "Win32" then
      (try win32_terminate_descendants live.pid with _ -> ());
    if Sys.os_type <> "Win32" then
      (try Unix.kill (-live.pid) Sys.sigkill with Unix.Unix_error _ -> ());
    (try Eio.Process.signal live.proc Sys.sigkill with _ -> ())
  end

let terminate t = terminate_live t.live

let pid t = t.live.pid
let stdio t = t.pipes

let signal t signum =
  try Eio.Process.signal t.live.proc signum with _ -> ()

let await t =
  match Eio.Process.await t.live.proc with
  | status ->
    t.live.exited := true;
    t.unregister_cancel ();
    status
  | exception ex ->
    t.unregister_cancel ();
    raise ex

let await_with_timeout ~clock seconds t =
  let wait () =
    match await t with
    | status -> Ok status
  in
  match Eio.Time.with_timeout clock seconds wait with
  | Ok status -> Ok status
  | Result.Error `Timeout ->
    terminate t;
    t.unregister_cancel ();
    (try ignore (Eio.Process.await t.live.proc) with _ -> ());
    t.live.exited := true;
    Result.Error `Timeout

let spawn ~sw ~process_mgr ~pipes ?cwd ?env ?cancellation_token ?executable argv =
  match Capability.detect () `Process_spawning with
  | `Unavailable reason ->
    Result.Error (Internal ("Process_transport unavailable: " ^ reason))
  | `Available ->
    if pipes.consumed then
      Result.Error
        (Invalid_input "Process_transport.spawn: pipes already consumed")
    else if pipes.closed || pipes.child_ends_closed then
      Result.Error
        (Invalid_input "Process_transport.spawn: pipes already closed")
    else if argv = [] then
      Result.Error
        (Invalid_input "Process_transport.spawn: argv must not be empty")
    else
      match cancellation_token with
      | Some tok when Cancellation.is_cancelled tok ->
        let reason =
          Option.value (Cancellation.reason tok) ~default:User_cancelled
        in
        Result.Error (Cancelled reason)
      | _ ->
        pipes.consumed <- true;
        let spawned =
          try
            let proc =
              if Sys.os_type = "Win32" then
                let executable =
                  match executable with
                  | Some _ -> executable
                  | None -> Some (List.hd argv)
                in
                Eio.Process.spawn ~sw process_mgr ?cwd ?env ?executable
                  ~stdin:pipes.stdin_child
                  ~stdout:pipes.stdout_child
                  ~stderr:pipes.stderr_child
                  argv
              else
                let fd flow =
                  match Eio_unix.Resource.fd_opt flow with
                  | Some fd -> fd
                  | None ->
                    failwith
                      "Process_transport.spawn: portable pipe has no Unix FD"
                in
                let fds = [
                  0, fd pipes.stdin_child, `Blocking;
                  1, fd pipes.stdout_child, `Blocking;
                  2, fd pipes.stderr_child, `Blocking;
                ] in
                Eio_unix.Process.spawn_unix ~sw process_mgr ?cwd ~pgid:0 ~fds
                  ?env ?executable argv
            in
            Ok proc
          with ex -> Result.Error ex
        in
        (match spawned with
         | Result.Error ex ->
           close_pipes pipes;
           let err =
             match ex with
             | Invalid_argument msg -> Invalid_input msg
             | _ -> External_failure (Printexc.to_string ex)
           in
           Result.Error err
         | Ok proc ->
           close_child_ends pipes;
           let live = {
             proc;
             pid = Eio.Process.pid proc;
             exited = ref false;
           } in
           let unregister_cancel =
             match cancellation_token with
             | None -> fun () -> ()
             | Some tok ->
               Cancellation.register_cancel_hook tok
                 (fun () -> terminate_live live)
           in
           let t = { live; pipes; unregister_cancel } in
           (match cancellation_token with
            | Some tok when Cancellation.is_cancelled tok ->
              terminate_live live
            | _ -> ());
           Ok t)

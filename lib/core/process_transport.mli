(** Portable host-facing child-process transport.

    Hosts that need to run user-requested commands with streamed stdio can use
    this module on POSIX and native Windows. It builds on PAR's portable
    anonymous-pipe layer because Eio 1.7's [Eio.Process.pipe] calls
    [Unix.set_nonblock] on Windows anonymous pipes, which fails with
    [ENOTSOCK].

    [spawn] also owns process-tree cleanup. On POSIX the child starts as its own
    process group and {!terminate} signals the whole group. On Windows
    {!terminate} walks the process snapshot, terminates every descendant, and
    then stops the direct child through Eio. *)

type source = [ Eio.Flow.source_ty | Eio.Resource.close_ty ] Eio.Resource.t
type sink = [ Eio.Flow.sink_ty | Eio.Resource.close_ty ] Eio.Resource.t

(** Three anonymous stdio pipes prepared for one child process.
    The exposed flows face the parent: {!stdin} is the write end connected to
    the child's stdin, while {!stdout} and {!stderr} are the read ends
    connected to the child's stdout and stderr. *)
type pipes

val create_pipes :
  sw:Eio.Switch.t ->
  _ Eio.Process.mgr ->
  pipes
(** [create_pipes ~sw mgr] allocates [stdin], [stdout], and [stderr] pipes
    attached to [sw]. Pass the result to {!spawn}. *)

val stdin : pipes -> sink
(** Write end connected to the child's stdin. Close it to send EOF. *)

val stdout : pipes -> source
(** Read end connected to the child's stdout. *)

val stderr : pipes -> source
(** Read end connected to the child's stderr. *)

val close_pipes : pipes -> unit
(** Close the parent-side flows, and any child-side ends that were not already
    consumed by {!spawn}. Idempotent; flows may also be closed individually. *)

(** A spawned child process. *)
type t

val spawn :
  sw:Eio.Switch.t ->
  process_mgr:_ Eio_unix.Process.mgr ->
  pipes:pipes ->
  ?cwd:Eio.Fs.dir_ty Eio.Path.t ->
  ?env:Eio.Process.Env.t ->
  ?cancellation_token:Types.cancellation_token ->
  ?executable:string ->
  string list ->
  (t, Types.error_category) result
(** [spawn ~sw ~process_mgr ~pipes argv] starts [argv] connected to [pipes].

    The child ends of [pipes] are closed in the parent after spawn. [cwd] sets
    the child's working directory. [env] replaces the child environment; when
    omitted, the process environment is inherited. On Windows the first argv
    element is used as the executable when [executable] is omitted. On POSIX a
    bare name is resolved through [PATH].

    When [cancellation_token] is supplied, cancelling it calls {!terminate} on
    the child and its descendants. The hook is removed when {!await} finishes.

    [pipes] is consumed at most once. A second {!spawn}, an empty [argv], or an
    unusable pipe yields [Error (Invalid_input _)]. Other spawn failures yield
    [Error (External_failure _)] and close all pipe ends.

    Callers must drain [stdout] and [stderr] concurrently to avoid pipe
    backpressure deadlocks and should close [stdin] when no more input is
    needed. Use [Eio.Flow] / [Eio.Buf_read] directly on the returned flows. *)

val pid : t -> int
(** Operating-system process id of the direct child. *)

val stdio : t -> pipes
(** The pipes supplied to {!spawn}. *)

val signal : t -> int -> unit
(** Send [signal] to the direct child via [Eio.Process.signal]. On Windows every
    signal maps to [TerminateProcess], which stops only the direct child; use
    {!terminate} for process-tree cleanup. *)

val terminate : t -> unit
(** Immediately terminate the child and its descendants. On POSIX this sends
    [SIGKILL] to the child's process group; on Windows it terminates all
    descendant processes and then the direct child. Safe to call repeatedly and
    after exit. It does not wait for reaping; call {!await} for that. Closing
    the child's pipe handles wakes blocked stdout/stderr readers with EOF. *)

val await : t -> Eio.Process.exit_status
(** Wait for the direct child to exit, remove the cancellation hook, and return
    its exit status. *)

val await_with_timeout :
  clock:_ Eio.Time.clock ->
  float ->
  t ->
  (Eio.Process.exit_status, [> `Timeout ]) result
(** [await_with_timeout ~clock seconds t] waits up to [seconds]. On timeout it
    calls {!terminate}, waits for the direct child to be reaped, and returns
    [Error `Timeout]. *)

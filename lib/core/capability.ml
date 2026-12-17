(* Capability — runtime platform feature detection.
   See [capability.mli] for the contract.

   Pure module: no mutable state, no Eio dependency, safe to call from
   any domain without synchronization. Every platform-dependent check
   in the runtime should route through [Capability.detect] so there is
   exactly one detection point.

   Eio 1.7 provides native Windows process spawning, pipe-backed flows,
   termination and automatic child cleanup, so the three capabilities
   are available on both Windows and Unix-like systems. *)

type capability = [
  | `Process_spawning
  | `Pipe_io
  | `Signal_based_kill
]

type capability_status = [
  | `Available
  | `Unavailable of string
]

let is_windows () = Sys.os_type = "Win32"

let platform_name () =
  match Sys.os_type with
  | "Win32" -> "Windows"
  | "Unix" ->
    (* Distinguish macOS from Linux when possible. *)
    if Sys.file_exists "/System/Library" then "macOS"
    else "Linux"
  | "Cygwin" -> "Cygwin"
  | other -> other

(* ------------------------------------------------------------------ *)
(* Detection                                                           *)
(* ------------------------------------------------------------------ *)

let detect () (_cap : capability) : capability_status = `Available

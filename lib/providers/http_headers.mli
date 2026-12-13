(** Per-invoke HTTP headers for provider requests. *)

val with_headers : (string * string) list -> (unit -> 'a) -> 'a
(** Bind [headers] to the current fiber for the duration of [f]. Forked
    fibers inherit the binding. These override provider-level static headers;
    an active tracing span's [traceparent] still wins. Headers set here are
    never persisted. *)

val current : unit -> (string * string) list
(** The headers bound to the current fiber, or [[]]. *)

val merge : (string * string) list list -> (string * string) list
(** Merge layers case-insensitively; later layers win. The first occurrence
    of a name determines its position. *)

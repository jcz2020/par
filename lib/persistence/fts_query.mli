(** Shared FTS5 query sanitizer. *)

val sanitize : string -> string
(** [sanitize query] quotes every whitespace-separated token and joins them
    with [AND]. Operators and unbalanced quotes become literal text. Returns
    [""] for empty or whitespace-only input; do not pass that to [MATCH]. *)

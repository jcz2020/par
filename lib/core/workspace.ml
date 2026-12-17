(* Workspace — path-admission authority. Wave 1 (purely additive).

   NOTE: deliberately NOT `open Types`. Doing so imports the [Types.Error]
   record constructor, which shadows stdlib's polymorphic [Result.Error] and
   makes every [Error (Types.Invalid_input ...)] below fail to type-check.
   The same trap is documented in bash_safe_command.ml; we follow that
   discipline and fully qualify [Types.*].

   The [private] modifiers live ONLY in workspace.mli. Here the types are
   concrete so this module can construct them; clients see them as private
   through the interface, which is the load-bearing type-level guarantee
   (a [sandboxed_path] can only originate here, i.e. via a passing [admit]). *)

type workspace_policy = {
  sensitive_prefixes : string list;
}

type workspace = {
  roots : string list;
  policy : workspace_policy;
}

type sandboxed_path = Path of string

(* ----------------- cross-platform path helpers (Wave 2) ---------------- *)

let is_windows = Sys.os_type = "Win32"

let normalize_separators p =
  String.map (fun c -> if c = '\\' then '/' else c) p

(* Windows paths are case-insensitive (including drive letters). Compare
   normalized slash-separated keys so drive, UNC and sensitive-prefix checks
   agree with the filesystem rather than the spelling used by the caller. *)
let comparison_key p =
  let normalized = normalize_separators p in
  if is_windows then String.lowercase_ascii normalized else normalized

let is_ascii_letter c =
  (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')

(* Home directory resolution with Windows fallback chain:
   HOME → USERPROFILE → HOMEDRIVE+HOMEPATH. Empty strings are treated as
   unset so that [HOME=""] on a misconfigured shell falls through to the
   next variable rather than producing empty sensitive prefixes. *)
let get_home_dir () =
  let non_empty name =
    match Sys.getenv_opt name with
    | Some s when s <> "" -> Some s
    | _ -> None
  in
  match non_empty "HOME" with
  | Some h -> Some h
  | None ->
    match non_empty "USERPROFILE" with
    | Some u -> Some u
    | None ->
      match (Sys.getenv_opt "HOMEDRIVE", Sys.getenv_opt "HOMEPATH") with
      | (Some d, Some p) -> Some (d ^ p)
      | _ -> None

(* Cross-platform absolute path detection:
   - Unix absolute: starts with ["/"]
   - Windows drive letter: ["C:\\..."] or ["C:/..."]
   - Windows UNC: ["\\\\server\\share..."] *)
let is_absolute_path s =
  if String.length s >= 1 && s.[0] = '/' then true
  else if String.length s >= 3
       && is_ascii_letter s.[0]
       && s.[1] = ':'
       && (s.[2] = '\\' || s.[2] = '/')
    then true
  else if String.length s >= 2 && s.[0] = '\\' && s.[1] = '\\'
    then true
  else false

(* Windows-aware colon rejection. The original check rejected ALL colons
   to block shell injection. On Windows, drive letters ([C:\...]) use a
   colon, so we allow it ONLY at position 1 followed by [\] or [/]. Any
   other colon (foo:bar, C:\foo:bar) is still suspicious. *)
let has_suspicious_colon s =
  try
    let idx = String.index s ':' in
    (* Allow drive letter: exactly position 1, followed by \ or / *)
    if idx = 1
       && is_ascii_letter s.[0]
       && String.length s > 2
       && (s.[2] = '\\' || s.[2] = '/')
    then begin
      (* Drive letter is fine — but scan the rest for additional colons. *)
      try
        let _ = String.index_from s 2 ':' in
        true  (* found another colon — suspicious *)
      with Not_found -> false
    end
    else true  (* colon not at drive-letter position — suspicious *)
  with Not_found -> false

(* --------------------------- canonicalization --------------------------- *)

let strip_windows_verbatim p =
  if not is_windows then p
  else if String.starts_with ~prefix:"\\\\?\\UNC\\" p then
    "\\\\" ^ String.sub p 8 (String.length p - 8)
  else if String.starts_with ~prefix:"\\\\?\\" p then
    String.sub p 4 (String.length p - 4)
  else p

(* Split an absolute path into its root and mutable components. Keeping the
   root separate lets the resolver collapse [..] without ever walking above
   the filesystem root. *)
let split_absolute p =
  let p = normalize_separators p in
  let length = String.length p in
  if length >= 2 && p.[0] = '/' && p.[1] = '/' then
    let parts =
      String.split_on_char '/' p |> List.filter (fun part -> part <> "")
    in
    match parts with
    | server :: share :: rest ->
      ("//" ^ server ^ "/" ^ share, rest)
    | [server] -> ("//" ^ server, [])
    | [] -> ("//", [])
  else if length >= 3 && is_ascii_letter p.[0] && p.[1] = ':' && p.[2] = '/'
  then
    let root = String.sub p 0 3 in
    let tail = String.sub p 3 (length - 3) in
    (root, String.split_on_char '/' tail)
  else if length > 0 && p.[0] = '/' then
    ("/", String.split_on_char '/' (String.sub p 1 (length - 1)))
  else
    (".", String.split_on_char '/' p)

let join_components root reversed_parts =
  match List.rev reversed_parts with
  | [] -> root
  | parts ->
    let rec append path = function
      | [] -> path
      | part :: rest ->
        let path =
          if path = "/" then "/" ^ part
          else if String.ends_with ~suffix:"/" path then path ^ part
          else path ^ "/" ^ part
        in
        append path rest
    in
    append root parts

let collapse_components root initial_reversed remaining =
  let rec loop stack = function
    | [] -> join_components root stack
    | ("" | ".") :: rest -> loop stack rest
    | ".." :: rest ->
      let stack = match stack with [] -> [] | _ :: parent -> parent in
      loop stack rest
    | part :: rest -> loop (part :: stack) rest
  in
  loop initial_reversed remaining

(* Resolve the longest existing prefix with [Unix.realpath], while also
   following symlinks whose target does not exist yet. This is the important
   distinction from a bare [realpath]: [root/out/new.txt] may not exist, but
   [root/out] is an existing symlink and must still be resolved before the
   containment check. *)
let resolve_canonical p =
  let max_symlinks = 40 in
  let rec loop depth root reversed_parts = function
    | [] -> Ok (join_components root reversed_parts)
    | ("" | ".") :: rest -> loop depth root reversed_parts rest
    | ".." :: rest ->
      let reversed_parts =
        match reversed_parts with
        | [] -> []
        | _ :: parent -> parent
      in
      loop depth root reversed_parts rest
    | part :: rest ->
      let candidate =
        join_components root (part :: reversed_parts)
      in
      match Unix.lstat candidate with
      | exception Unix.Unix_error (Unix.ENOENT, _, _)
      | exception Unix.Unix_error (Unix.ENOTDIR, _, _)
      | exception Not_found ->
        Ok (collapse_components root (part :: reversed_parts) rest)
      | exception Unix.Unix_error (error, _, _) ->
        Error (Unix.error_message error)
      | stat ->
        if stat.Unix.st_kind = Unix.S_LNK then
          if depth >= max_symlinks then
            Error "too many symbolic links"
          else
            (match Unix.readlink candidate with
             | exception Unix.Unix_error (error, _, _) ->
               Error (Unix.error_message error)
             | target ->
               let parent = join_components root reversed_parts in
               let resolved_target =
                 if is_absolute_path target then target
                 else
                   if parent = "/" then "/" ^ target
                   else parent ^ "/" ^ target
               in
               let combined =
                 match rest with
                 | [] -> resolved_target
                 | _ ->
                   let suffix = String.concat "/" rest in
                   if String.ends_with ~suffix:"/" resolved_target then
                     resolved_target ^ suffix
                   else
                     resolved_target ^ "/" ^ suffix
               in
               let root, parts = split_absolute combined in
               loop (depth + 1) root [] parts)
        else
          (* [Unix.realpath] also resolves Windows junctions, which may be
             reported by [lstat] as ordinary directories. *)
          (match Unix.realpath candidate with
           | exception Unix.Unix_error (Unix.ENOENT, _, _)
           | exception Unix.Unix_error (Unix.ENOTDIR, _, _)
           | exception Not_found ->
             loop depth root (part :: reversed_parts) rest
           | exception Unix.Unix_error (error, _, _) ->
             Error (Unix.error_message error)
           | real_candidate ->
             let real_candidate =
               strip_windows_verbatim real_candidate
             in
             if comparison_key real_candidate
                = comparison_key candidate
             then
               loop depth root (part :: reversed_parts) rest
             else
               let combined =
                 match rest with
                 | [] -> real_candidate
                 | _ ->
                   let suffix = String.concat "/" rest in
                   if String.ends_with ~suffix:"/" real_candidate then
                     real_candidate ^ suffix
                   else
                     real_candidate ^ "/" ^ suffix
               in
               let root, parts = split_absolute combined in
               loop depth root [] parts)
  in
  let root, parts = split_absolute p in
  loop 0 root [] parts

let canonicalize_result p =
  let p = strip_windows_verbatim p in
  if not (is_absolute_path p) then
    Error ("path is not absolute: " ^ p)
  else
    resolve_canonical p

(* ------------------------------- policy -------------------------------- *)

let absolute_sensitive_prefixes = ["/etc"; "/var"; "/proc"; "/sys"; "/dev"]
let home_sensitive_suffixes = [".ssh"; ".aws"; ".gnupg"]

(* Faithful port of Bash_safe_command.sensitive_prefixes: the absolute list
   plus, when a home directory is resolved and non-empty, [home/<suffix>]
   for each entry. Trailing slash (or backslash) on home is trimmed.
   Wave 2: home resolution now follows the Windows fallback chain
   (HOME → USERPROFILE → HOMEDRIVE+HOMEPATH) via [get_home_dir]. *)
let default_policy () =
  let abs = absolute_sensitive_prefixes in
  let prefixes =
    match get_home_dir () with
    | None | Some "" -> abs
    | Some home ->
      let home =
        let len = String.length home in
        if len > 0 && (home.[len - 1] = '/' || home.[len - 1] = '\\') then
          String.sub home 0 (len - 1)
        else home
      in
      abs @ List.map (Filename.concat home) home_sensitive_suffixes
  in
  { sensitive_prefixes = prefixes }

let make_policy ~sensitive_prefixes = { sensitive_prefixes }

(* ------------------------------ accessors ------------------------------- *)

let root ws =
  match ws.roots with
  | [] -> assert false
  | r :: _ -> r

let to_string (Path s) = s

(* --------------------------- admit helpers ------------------------------ *)

(* Detects [".."] as a path component on either separator. Backslashes are
   normalized to ["/"] before splitting so that [foo\..] is caught just like
   [foo/..]. This is a security primitive — it must not be bypassable by
   switching separators. *)
let has_parent_component s =
  let normalized = String.map (fun c -> if c = '\\' then '/' else c) s in
  List.exists (fun part -> part = "..") (String.split_on_char '/' normalized)

(* A drive-letter root like ["C:\\"] or ["C:/"] — the Windows equivalent of
   the Unix ["/"] special-case in [is_under]. Used to admit any path on the
   same drive. *)
let is_drive_root s =
  String.length s >= 3
  && String.length s <= 4
  && is_ascii_letter s.[0]
  && s.[1] = ':'
  && s.[2] = '/'

(* Boundary-aware containment: [path] is under [root] iff it equals root or
   begins with [root ^ "/"]. The [root = "/"] case admits any absolute path.
   This is the NEW under-root check — boundary-aware so a workspace rooted at
   ["/tmp"] does NOT admit ["/tmp_evil"]. Contrast hits_sensitive_prefix
   below, which is deliberately a bare [starts_with] to match the legacy
   checker's semantics (no semantic drift).

   Wave 2: also handles Windows drive roots ([C:\]) and checks both [/] and
   [\] as boundary separators so that mixed-separator comparisons work. *)
let is_under ~root path =
  let root_key = comparison_key root in
  let path_key = comparison_key path in
  if root_key = "/" then
    String.length path_key > 0 && path_key.[0] = '/'
  else if is_drive_root root_key then
    (* Windows drive root: admit anything starting with the same drive letter. *)
    String.length path_key >= 2
    && path_key.[0] = root_key.[0]
    && path_key.[1] = ':'
  else
    path_key = root_key
    || String.starts_with ~prefix:(root_key ^ "/") path_key

let hits_sensitive_prefix policy path =
  let path_key = comparison_key path in
  List.exists
    (fun p -> String.starts_with ~prefix:(comparison_key p) path_key)
    policy.sensitive_prefixes

let canonical_temp_roots =
  match canonicalize_result (Filename.get_temp_dir_name ()) with
  | Ok temp -> [temp]
  | Error _ -> []

let is_under_system_temp path =
  List.exists (fun root -> is_under ~root path) canonical_temp_roots

(* ----------------------------- constructors ----------------------------- *)

let of_cwd ?(policy = default_policy ()) () =
  match canonicalize_result (Sys.getcwd ()) with
  | Ok root -> Ok { roots = [root]; policy }
  | Error reason ->
    Error (Types.Invalid_input ("cannot resolve workspace root: " ^ reason))

let of_dir ?(policy = default_policy ()) dir =
  if dir = "" then
    Error (Types.Invalid_input "workspace root must not be empty")
  else if not (is_absolute_path dir) then
    Error (Types.Invalid_input
             ("workspace root must be absolute (got: " ^ dir ^ ")"))
  else if not (Sys.file_exists dir) then
    Error (Types.Invalid_input
             ("workspace root does not exist: " ^ dir))
  else
    (match canonicalize_result dir with
     | Ok root -> Ok { roots = [root]; policy }
     | Error reason ->
       Error (Types.Invalid_input ("cannot resolve workspace root: " ^ reason)))

let of_dirs ?(policy = default_policy ()) dirs =
  match dirs with
  | [] -> Error (Types.Invalid_input "workspace must have at least one root")
  | _ ->
    let rec walk acc = function
      | [] -> Ok (List.rev acc)
      | d :: rest ->
        (match of_dir ~policy d with
         | Error _ as e -> e
         | Ok w ->
           let canonical =
             match w.roots with [x] -> x | _ -> assert false
           in
           let canonical_key = comparison_key canonical in
           if List.exists
                (fun existing -> comparison_key existing = canonical_key)
                acc
           then walk acc rest
           else walk (canonical :: acc) rest)
    in
    match walk [] dirs with
    | Error e -> Error e
    | Ok roots -> Ok { roots; policy }

(* -------------------------------- admit -------------------------------- *)

let admit ws s =
  if has_parent_component s then
    Error (Types.Invalid_input "path contains ..")
  else if has_suspicious_colon s then
    Error (Types.Invalid_input "path contains :")
  else
    let primary = root ws in
    let resolved =
      if is_absolute_path s then s
      else if s = "" then primary
      else Filename.concat primary s
    in
    match canonicalize_result resolved with
    | Error reason ->
      Error (Types.Invalid_input ("cannot resolve path: " ^ reason))
    | Ok canonical ->
      let under_root =
        List.exists (fun r -> is_under ~root:r canonical) ws.roots
      in
      if not under_root then
        Error (Types.Invalid_input "absolute path not under any workspace root")
      else if hits_sensitive_prefix ws.policy canonical
              || (not (is_under_system_temp canonical)
                  && hits_sensitive_prefix ws.policy resolved) then
        Error (Types.Permission_denied canonical)
      else
        Ok (Path canonical)

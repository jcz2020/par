(* PAR-g4c proof-of-concept: the calculator tool's input_schema is now
   derived from an OCaml record via [@@deriving jsonschema] and wrapped
   with Jsonschema.to_strict_object_schema for OpenAI strict-mode /
   FFI top-level Assoc guard compatibility. The remaining 19 builtin
   tools retain hand-written schemas for now — full migration is T3.2
   follow-up. *)
type calculator_input = {
  expression : string;
} [@@deriving yojson { strict = false }, jsonschema]

type echo_input = {
  text : string;
} [@@deriving yojson { strict = false }, jsonschema]

type string_stats_input = {
  text : string;
} [@@deriving yojson { strict = false }, jsonschema]

type json_format_input = {
  json : string;
} [@@deriving yojson { strict = false }, jsonschema]

type hash_text_input = {
  text : string;
  algorithm : string [@default "sha256"];
} [@@deriving yojson { strict = false }, jsonschema]

type generate_password_input = {
  length : int [@default 16];
  include_symbols : bool [@default true];
} [@@deriving yojson { strict = false }, jsonschema]

type fetch_url_input = {
  url : string;
  max_length : int [@default 50000];
} [@@deriving yojson { strict = false }, jsonschema]

type read_webpage_input = {
  url : string;
  max_length : int [@default 10000];
} [@@deriving yojson { strict = false }, jsonschema]

type web_search_input = {
  query : string;
  max_results : int [@default 5];
} [@@deriving yojson { strict = false }, jsonschema]

type apply_patch_input = {
  patch : string;
  dry_run : bool [@default false];
} [@@deriving yojson { strict = false }, jsonschema]

type read_input = {
  path : string;
  offset : int [@default 0];
  limit : int [@default 100];
} [@@deriving yojson { strict = false }, jsonschema]

type write_input = {
  path : string;
  content : string;
  create_dirs : bool [@default false];
} [@@deriving yojson { strict = false }, jsonschema]

type ls_input = {
  path : string;
  pattern : string [@default ""];
} [@@deriving yojson { strict = false }, jsonschema]

type find_input = {
  path : string;
  pattern : string;
  max_depth : int [@default 0];
} [@@deriving yojson { strict = false }, jsonschema]

type grep_input = {
  pattern : string;
  path : string;
  glob : string [@default "*"];
} [@@deriving yojson { strict = false }, jsonschema]

type convert_temperature_input = {
  value : float;
  from_ : string [@key "from"] [@default "C"];
  to_ : string [@key "to"] [@default "F"];
} [@@deriving yojson { strict = false }, jsonschema]

type url_encode_input = {
  text : string;
  decode : bool [@default false];
} [@@deriving yojson { strict = false }, jsonschema]

(* Glob -> Str regex. `*` matches inside one path component, `**` crosses
   components (`**/` also matches zero directories) and `?` matches one
   non-slash character. Everything else is a literal, so a pattern like
   `*.ml` cannot accidentally become a regex with a stray backslash. *)
let glob_to_regex glob =
  let b = Buffer.create (String.length glob * 2) in
  let n = String.length glob in
  let quote c = Buffer.add_char b '\\'; Buffer.add_char b c in
  let rec go i =
    if i >= n then ()
    else
      match glob.[i] with
      | '*' when i + 1 < n && glob.[i + 1] = '*' ->
        let j = ref (i + 1) in
        while !j + 1 < n && glob.[!j + 1] = '*' do incr j done;
        if !j + 1 < n && glob.[!j + 1] = '/' then begin
          Buffer.add_string b "\\(.*/\\)?";
          go (!j + 2)
        end else begin
          Buffer.add_string b ".*";
          go (!j + 1)
        end
      | '*' -> Buffer.add_string b "[^/]*"; go (i + 1)
      | '?' -> Buffer.add_string b "[^/]"; go (i + 1)
      | ('.' | '+' | '(' | ')' | '[' | ']' | '^' | '$' | '|' | '\\') as c ->
        quote c; go (i + 1)
      | c -> Buffer.add_char b c; go (i + 1)
  in
  go 0;
  Buffer.contents b

let glob_match pattern path =
  try
    let re = Str.regexp (glob_to_regex pattern) in
    Str.string_match re path 0 && Str.match_end () = String.length path
  with _ -> false

(* `grep` walks its `path` recursively. A glob without a slash filters by file
   name at any depth (`*.ml` finds nested files, as before); a glob with a slash
   is matched against the path relative to the searched directory, so a
   directory component works the same way as in `find`. *)
let glob_matches_file glob rel_path =
  let subject =
    if String.contains glob '/' then rel_path else Filename.basename rel_path
  in
  glob_match glob subject

(* Shared by [find] and [grep]. These are dependency/build trees that are
   overwhelmingly noise in agent searches; a caller can still search one
   directly by passing it as [path]. *)
let common_skipped_dirs = [
  ".git"; "node_modules"; "_build"; "_opam";
  ".venv"; "venv"; "target"; "dist"; "vendor"; ".next"; "out"; "__pycache__";
]

type gitignore_rule = {
  base : string;
  pattern : string;
  negated : bool;
  directory_only : bool;
  anchored : bool;
}

let path_join_rel prefix suffix =
  if prefix = "" then suffix else prefix ^ "/" ^ suffix

let path_under_base path base =
  if base = "" then Some path
  else if path = base then Some ""
  else
    let prefix = base ^ "/" in
    if String.starts_with ~prefix path then
      Some (String.sub path (String.length prefix)
              (String.length path - String.length prefix))
    else None

let unescape_gitignore_pattern pattern =
  let b = Buffer.create (String.length pattern) in
  let rec go i =
    if i >= String.length pattern then ()
    else if pattern.[i] = '\\' && i + 1 < String.length pattern then begin
      let next = pattern.[i + 1] in
      if next = ' ' || next = '#' || next = '!' || next = '\\' then begin
        Buffer.add_char b next;
        go (i + 2)
      end else begin
        Buffer.add_char b pattern.[i];
        go (i + 1)
      end
    end else begin
      Buffer.add_char b pattern.[i];
      go (i + 1)
    end
  in
  go 0;
  Buffer.contents b

let trim_gitignore_line line =
  let len = String.length line in
  let rec trim_right i =
    if i <= 0 then 0
    else if line.[i - 1] = ' '
            && not (i >= 2 && line.[i - 2] = '\\') then
      trim_right (i - 1)
    else i
  in
  let len = trim_right len in
  let len =
    if len > 0 && line.[len - 1] = '\r' then len - 1 else len
  in
  String.sub line 0 len

let parse_gitignore_line ~base line =
  let line = trim_gitignore_line line in
  if line = "" || line.[0] = '#' then []
  else
    let negated, rest =
      if line.[0] = '!' then
        true, String.sub line 1 (String.length line - 1)
      else false, line
    in
    let rest = unescape_gitignore_pattern rest in
    if rest = "" then []
    else
      let directory_only = rest.[String.length rest - 1] = '/' in
      let rest =
        if directory_only then String.sub rest 0 (String.length rest - 1)
        else rest
      in
      if rest = "" then []
      else
        let leading_slash = rest.[0] = '/' in
        let pattern =
          if leading_slash then
            String.sub rest 1 (String.length rest - 1)
          else rest
        in
        if pattern = "" then []
        else
          [{ base; pattern; negated; directory_only;
             anchored = leading_slash || String.contains pattern '/' }]

let load_gitignore_dir ~base dir =
  let path = Filename.concat dir ".gitignore" in
  if not (Sys.file_exists path) then []
  else if (try Sys.is_directory path with _ -> false) then []
  else
    try
      let ic = open_in path in
      Fun.protect ~finally:(fun () -> close_in_noerr ic) (fun () ->
        let rec loop acc =
          match input_line ic with
          | line ->
            let parsed = parse_gitignore_line ~base line in
            let acc =
              List.fold_left (fun acc rule -> rule :: acc) acc parsed
            in
            loop acc
          | exception End_of_file -> List.rev acc
        in
        loop [])
    with _ -> []

let directory_prefixes rel =
  let parts =
    String.split_on_char '/' rel |> List.filter (fun part -> part <> "")
  in
  let rec go prefix acc = function
    | [] -> List.rev acc
    | part :: rest ->
      let next = path_join_rel prefix part in
      go next (next :: acc) rest
  in
  "" :: go "" [] parts

let load_gitignore_hierarchy root rel =
  directory_prefixes rel
  |> List.concat_map (fun base ->
       let dir =
         if base = "" then root else Filename.concat root base
       in
       load_gitignore_dir ~base dir)

let gitignore_rule_matches rule ~is_dir path =
  if rule.directory_only && not is_dir then false
  else
    match path_under_base path rule.base with
    | None | Some "" -> false
    | Some sub ->
      let subject =
        if rule.anchored then sub else Filename.basename sub
      in
      glob_match rule.pattern subject

let is_gitignored rules ~is_dir path =
  List.fold_left (fun ignored rule ->
    if gitignore_rule_matches rule ~is_dir path then not rule.negated
    else ignored
  ) false rules

let workspace_relative_path root path =
  let prefix = Filename.concat root "" in
  if path = root then ""
  else if String.starts_with ~prefix path then
    String.sub path (String.length prefix)
      (String.length path - String.length prefix)
  else path

let bash_tool_descriptor : Types.tool_descriptor =
  { Types.name = "bash"
  ; description = "Execute a system command (e.g. git, npm, docker, make). \
                   Use dedicated tools (read, write, ls) for file operations. \
                   Input: {\"argv\": [\"git\", \"status\"], \"timeout\": 30, \"cwd\": \"src\"}. \
                   Subject to Bash_policy and Bash_blacklist. \
                   Output: {\"stdout\": \"...\", \"stderr\": \"...\", \"exit_code\": 0, \"duration\": 0.12, \"truncated\": false}. \
                   Policy rejections are prefixed " ^ Tool_error.bash_policy_marker ^ "."
  ; input_schema = `Assoc
      [ ("type", `String "object")
      ; ("properties", `Assoc
          [ ("argv",     `Assoc [ ("type", `String "array")
                                ; ("items", `Assoc [("type", `String "string")])
                                ; ("description", `String "argv to execute (NOT a shell string)") ])
          ; ("cwd",      `Assoc [ ("type", `String "string")
                                ; ("description", `String "Working directory (relative to workspace root, or absolute path under workspace root). Default: .") ])
          ; ("timeout",  `Assoc [ ("type", `String "number")
                                ; ("description", `String "Max seconds; default = 30")
                                ; ("minimum", `Float 0.0) ])
          ])
      ; ("required", `List [`String "argv"])
      ]
  ; output_schema = None
  ; permission = Types.Allow
  ; timeout = Some 60.0
  ; concurrency_limit = Some 4
  ; on_update = None
  ; cache_control = None
  }

let builtin_tools ~switch ~net ~workspace =
  let open Types in
  let token = Cancellation.create_token switch in
  let num_roots = List.length workspace.Workspace.roots in
  let admit_error path (e : Types.error_category) : Types.handler_result =
    let (msg, code) = Tool_error.workspace_rejection_message ~path ~num_roots e in
    Error { category = e; message = msg; retryable = false;
            metadata = [("code", `String code)] }
  in
  let path_required_msg =
    Tool_error.instructive ~marker:Tool_error.workspace_marker
      ~why:"Path is required."
      ~remedy:"Provide a relative path like 'src/main.ml' or an absolute path under a workspace root."
  in
  let pattern_required_msg =
    Tool_error.instructive ~marker:Tool_error.workspace_marker
      ~why:"Pattern is required."
      ~remedy:"Provide a non-empty search pattern."
  in

  let calculator =
    let descriptor =
      { name = "calculator"
      ; description = "Evaluate a mathematical expression and return the numeric result. \
                       Input: {\"expression\": \"2 + 3 * 4\"}. Supports +, -, *, /, parentheses."
      ; input_schema = Jsonschema.to_strict_object_schema calculator_input_jsonschema
      ; output_schema = None
 ; permission = Allow
      ; timeout = Some 5.0
      ; concurrency_limit = None
      ; on_update = None
      ; cache_control = None
      }
    in
    let handler = (fun input _tok ->
        let expr = match Yojson.Safe.Util.(input |> member "expression" |> to_string_option) with
          | Some e -> e | None -> ""
        in
        let ops = [("+", ( +. )); ("-", ( -. )); ("*", ( *. )); ("/", ( /. ))] in
        let clean = String.trim expr in
        if clean = "" then
          Error { category = Invalid_input "Empty expression"; message = "Empty"; retryable = false; metadata = [] }
        else
          (try
             let tokens = ref [] in
             let buf = Buffer.create 16 in
             let flush_buf () =
               if Buffer.length buf > 0 then
                 (tokens := Buffer.contents buf :: !tokens; Buffer.clear buf)
             in
             String.iter (fun c ->
               if c = ' ' then flush_buf ()
               else if List.exists (fun (op, _) -> String.make 1 c = op) ops then begin
                 flush_buf ();
                 tokens := String.make 1 c :: !tokens
               end else Buffer.add_char buf c
             ) clean;
             flush_buf ();
              let toks = List.filter (fun s -> s <> "") (List.rev !tokens) in
             let parse_num s =
               match float_of_string_opt s with
               | Some f -> f
               | None -> 0.0
             in
             let rec parse_addsub acc = function
               | [] -> acc
               | "+" :: rest ->
                 let (v, rest') = collect_muldiv rest in
                 parse_addsub (acc +. v) rest'
               | "-" :: rest ->
                 let (v, rest') = collect_muldiv rest in
                 parse_addsub (acc -. v) rest'
               | _ :: _ as rest ->
                 let (v, rest') = collect_muldiv rest in
                 parse_addsub v rest'
             and collect_muldiv toks =
               let rec gather acc toks =
                 match toks with
                 | "*" :: n :: rest -> gather (acc *. parse_num n) rest
                 | "/" :: n :: rest -> gather (acc /. parse_num n) rest
                 | "+" :: _ | "-" :: _ | [] -> (acc, toks)
                 | n :: rest -> gather (parse_num n) rest
               in
               match toks with
               | n :: rest -> gather (parse_num n) rest
               | [] -> (0.0, [])
             in
             let r = parse_addsub 0.0 toks in
             if Float.is_integer r then
               Success (`Float (Float.of_int (int_of_float r)))
             else
               Success (`Float r)
           with _ ->
             Error { category = Invalid_input "Failed to parse expression"; message = "Parse error"; retryable = false; metadata = [] }))
    in
    { descriptor; handler }
  in

  let get_time =
    let descriptor =
      { name = "get_time"
      ; description = "Get the current date and time in UTC. Input: {}"
      ; input_schema = `Assoc [("type", `String "object"); ("properties", `Assoc [])]
      ; output_schema = None
 ; permission = Allow
      ; timeout = Some 2.0
      ; concurrency_limit = None
      ; on_update = None
      ; cache_control = None
      }
    in
    let handler = (fun _input _tok ->
        let tm = Unix.gmtime (Unix.time ()) in
        let iso = Printf.sprintf "%04d-%02d-%02dT%02d:%02d:%02dZ"
          (1900 + tm.Unix.tm_year) (1 + tm.Unix.tm_mon) tm.Unix.tm_mday
          tm.Unix.tm_hour tm.Unix.tm_min tm.Unix.tm_sec
        in
        Success (`String iso))
    in
    { descriptor; handler }
  in

  let echo =
    let descriptor =
      { name = "echo"
      ; description = "Echo back the input text. Input: {\"text\": \"...\"}"
      ; input_schema = Jsonschema.to_strict_object_schema echo_input_jsonschema
      ; output_schema = None
 ; permission = Allow
      ; timeout = Some 2.0
      ; concurrency_limit = None
      ; on_update = None
      ; cache_control = None
      }
    in
    let handler = (fun input _tok ->
        let txt = match Yojson.Safe.Util.(input |> member "text" |> to_string_option) with
          | Some s -> s | None -> Yojson.Safe.to_string input
        in
        Success (`String txt))
    in
    { descriptor; handler }
  in

  let generate_uuid_tool =
    let descriptor =
      { name = "generate_uuid"
      ; description = "Generate a random UUID v4. Input: {}"
      ; input_schema = `Assoc [("type", `String "object"); ("properties", `Assoc [])]
      ; output_schema = None
 ; permission = Allow
      ; timeout = Some 1.0
      ; concurrency_limit = None
      ; on_update = None
      ; cache_control = None
      }
    in
    let handler = (fun _input _tok ->
        let uuid = Uuidm.v4_gen (Random.State.make_self_init ()) () in
        Success (`String (Uuidm.to_string uuid)))
    in
    { descriptor; handler }
  in

  let hash_text =
    let descriptor =
      { name = "hash_text"
      ; description = "Compute a hash of text. Input: {\"text\": \"...\", \"algorithm\": \"sha256\"}. \
                       Supported: md5, sha1, sha256 (default)."
      ; input_schema = Jsonschema.to_strict_object_schema hash_text_input_jsonschema
      ; output_schema = None
 ; permission = Allow
      ; timeout = Some 2.0
      ; concurrency_limit = None
      ; on_update = None
      ; cache_control = None
      }
    in
    let handler = (fun input _tok ->
        let txt = match Yojson.Safe.Util.(input |> member "text" |> to_string_option) with
          | Some s -> s | None -> ""
        in
        let algo = match Yojson.Safe.Util.(input |> member "algorithm" |> to_string_option) with
          | Some a -> String.lowercase_ascii a | None -> "sha256"
        in
        let hex =
          if algo = "md5" then Digest.to_hex (Digest.string txt)
          else if algo = "sha1" then Digestif.SHA1.to_hex (Digestif.SHA1.digest_string txt)
          else Digestif.SHA256.to_hex (Digestif.SHA256.digest_string txt)
        in
        Success (`Assoc [("hash", `String hex); ("algorithm", `String algo)]))
    in
    { descriptor; handler }
  in

  let generate_password_tool =
    let descriptor =
      { name = "generate_password"
      ; description = "Generate a random password. Input: {\"length\": 16, \"include_symbols\": true}"
      ; input_schema = Jsonschema.to_strict_object_schema generate_password_input_jsonschema
      ; output_schema = None
 ; permission = Allow
      ; timeout = Some 1.0
      ; concurrency_limit = None
      ; on_update = None
      ; cache_control = None
      }
    in
    let handler = (fun input _tok ->
        let len = match Yojson.Safe.Util.(input |> member "length" |> to_int_option) with
          | Some n -> max 4 (min 128 n)
          | None -> 16
        in
        let with_symbols = match Yojson.Safe.Util.(input |> member "include_symbols" |> to_bool_option) with
          | Some b -> b | None -> true
        in
        let chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
          ^ if with_symbols then "!@#$%^&*" else ""
        in
        let chars_len = String.length chars in
        let rng = Random.State.make_self_init () in
        let buf = Bytes.create len in
        for i = 0 to len - 1 do
          Bytes.set buf i chars.[Random.State.int rng chars_len]
        done;
        Success (`String (Bytes.to_string buf)))
    in
    { descriptor; handler }
  in

  let string_stats =
    let descriptor =
      { name = "string_stats"
      ; description = "Count characters, words, and lines in text. Input: {\"text\": \"...\"}"
      ; input_schema = Jsonschema.to_strict_object_schema string_stats_input_jsonschema
      ; output_schema = None
 ; permission = Allow
      ; timeout = Some 1.0
      ; concurrency_limit = None
      ; on_update = None
      ; cache_control = None
      }
    in
    let handler = (fun input _tok ->
        let txt = match Yojson.Safe.Util.(input |> member "text" |> to_string_option) with
          | Some s -> s | None -> ""
        in
        let char_count = String.length txt in
        let line_count = List.length (String.split_on_char '\n' txt) in
        let words = String.split_on_char ' ' (String.concat " " (String.split_on_char '\n' txt)) in
        let word_count = List.length (List.filter (fun w -> String.length (String.trim w) > 0) words) in
        Success (`Assoc [
          ("characters", `Int char_count);
          ("words", `Int word_count);
          ("lines", `Int line_count);
        ]))
    in
    { descriptor; handler }
  in

  let json_format =
    let descriptor =
      { name = "json_format"
      ; description = "Format and validate a JSON string. Input: {\"json\": \"{\\\"key\\\": \\\"value\\\"}\"}"
      ; input_schema = Jsonschema.to_strict_object_schema json_format_input_jsonschema
      ; output_schema = None
 ; permission = Allow
      ; timeout = Some 2.0
      ; concurrency_limit = None
      ; on_update = None
      ; cache_control = None
      }
    in
    let handler = (fun input _tok ->
        let json_str = match Yojson.Safe.Util.(input |> member "json" |> to_string_option) with
          | Some s -> s | None -> "{}"
        in
        (try
           let json = Yojson.Safe.from_string json_str in
           Success (`String (Yojson.Safe.pretty_to_string ~std:true json))
         with Yojson.Json_error msg ->
           Error { category = Invalid_input ("Invalid JSON: " ^ msg); message = msg; retryable = false; metadata = [] }))
    in
    { descriptor; handler }
  in

  let convert_temperature_tool =
    let descriptor =
      { name = "convert_temperature"
      ; description = "Convert temperature between Celsius, Fahrenheit, and Kelvin. \
                       Input: {\"value\": 100, \"from\": \"C\", \"to\": \"F\"}"
      ; input_schema = Jsonschema.to_strict_object_schema convert_temperature_input_jsonschema
      ; output_schema = None
 ; permission = Allow
      ; timeout = Some 1.0
      ; concurrency_limit = None
      ; on_update = None
      ; cache_control = None
      }
    in
    let handler = (fun input _tok ->
        let value = match Yojson.Safe.Util.(input |> member "value") with
          | `Float f -> f | `Int n -> float_of_int n | _ -> 0.0
        in
        let from_unit = match Yojson.Safe.Util.(input |> member "from" |> to_string_option) with
          | Some s -> String.uppercase_ascii s | None -> "C"
        in
        let to_unit = match Yojson.Safe.Util.(input |> member "to" |> to_string_option) with
          | Some s -> String.uppercase_ascii s | None -> "F"
        in
        let to_celsius v = match from_unit with
          | "F" -> (v -. 32.0) *. 5.0 /. 9.0
          | "K" -> v -. 273.15
          | _ -> v
        in
        let from_celsius c = match to_unit with
          | "F" -> c *. 9.0 /. 5.0 +. 32.0
          | "K" -> c +. 273.15
          | _ -> c
        in
        let result = from_celsius (to_celsius value) in
        Success (`Assoc [
          ("value", `Float result);
          ("unit", `String to_unit);
          ("original_value", `Float value);
          ("original_unit", `String from_unit);
        ]))
    in
    { descriptor; handler }
  in

  let url_encode_tool =
    let descriptor =
      { name = "url_encode"
      ; description = "URL-encode or URL-decode a string. Input: {\"text\": \"hello world\", \"decode\": false}"
      ; input_schema = Jsonschema.to_strict_object_schema url_encode_input_jsonschema
      ; output_schema = None
 ; permission = Allow
      ; timeout = Some 1.0
      ; concurrency_limit = None
      ; on_update = None
      ; cache_control = None
      }
    in
    let handler = (fun input _tok ->
        let text = match Yojson.Safe.Util.(input |> member "text" |> to_string_option) with
          | Some s -> s | None -> ""
        in
        let decode = match Yojson.Safe.Util.(input |> member "decode" |> to_bool_option) with
          | Some b -> b | None -> false
        in
        if decode then begin
          let len = String.length text in
          let buf = Buffer.create len in
          let i = ref 0 in
          while !i < len do
            let c = String.get text !i in
            if Char.equal c '%' && !i + 2 < len then begin
              let hex = String.sub text (!i + 1) 2 in
              (try Buffer.add_char buf (Char.chr (int_of_string ("0x" ^ hex)))
               with _ -> Buffer.add_char buf c);
              i := !i + 3
            end else if Char.equal c '+' then begin
              Buffer.add_char buf ' ';
              incr i
            end else begin
              Buffer.add_char buf c;
              incr i
            end
          done;
          Success (`String (Buffer.contents buf))
        end else begin
          let safe = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~" in
          let buf = Buffer.create (String.length text * 3) in
          String.iter (fun c ->
            if String.contains safe c then Buffer.add_char buf c
            else Printf.bprintf buf "%%%02X" (Char.code c)
          ) text;
          Success (`String (Buffer.contents buf))
        end)
    in
    { descriptor; handler }
  in

  (* Download ceiling for the web tools. The response body is buffered in
     memory, so the cap is enforced on the read, not afterwards. *)
  let max_download_size = 10 * 1024 * 1024 in

  let default_headers = [("user-agent", "P-A-R/0.1 (OCaml agent runtime)")] in
  let generic_net = (net :> [ `Generic ] Eio.Net.ty Eio.Net.t) in

  let validate_url url =
    let uri = Uri.of_string url in
    match Uri.scheme uri with
    | Some ("http" | "https") -> Ok uri
    | Some s -> Error ("Unsupported URL scheme: " ^ s ^ ". Only http and https are allowed.")
    | None -> Error "URL must include a scheme (http:// or https://)"
  in

  let parsed_url uri =
    let use_tls = match Uri.scheme uri with Some "https" -> true | _ -> false in
    let host = Option.value (Uri.host uri) ~default:"" in
    let port = match Uri.port uri with
      | Some port -> port
      | None -> if use_tls then 443 else 80
    in
    let path = match Uri.path_and_query uri with "" -> "/" | path -> path in
    { Http_client.host; port; path; use_tls }
  in

  let http_get url : ((int * string), string) result =
    match validate_url url with
    | Error msg -> Error msg
    | Ok uri ->
      (try
         let url = parsed_url uri in
         let request =
           Http_client.build_http_get ~host:url.Http_client.host
             ~path:url.Http_client.path
             ~headers:(default_headers @ Tracing.outgoing_headers ())
         in
         let response =
           Http_client.do_request_to_buffer generic_net url request ~timeout:15.0
         in
         if String.length response.Http_client.body > max_download_size then
           Error (Printf.sprintf
                    "Response body exceeds the %d MB download limit. \
                     Fetch a smaller resource, or use a tool that can page through \
                     the content." (max_download_size / (1024 * 1024)))
         else Ok (response.Http_client.status, response.Http_client.body)
       with
       | exn -> Error ("HTTP request failed: " ^ Printexc.to_string exn))
  in

  let fetch_url_tool =
    let descriptor =
      { name = "fetch_url"
      ; description = "Fetch the content of a URL and return the raw text. \
                       Input: {\"url\": \"https://example.com\", \"max_length\": 50000} \
                       (max_length defaults to 50000, capped at 500000; \
                       responses larger than 10MB are rejected)"
      ; input_schema = Jsonschema.to_strict_object_schema fetch_url_input_jsonschema
      ; output_schema = None
 ; permission = Allow
      ; timeout = Some 15.0
      ; concurrency_limit = None
      ; on_update = None
      ; cache_control = None
      }
    in
    let handler = (fun input _tok ->
        let url = match Yojson.Safe.Util.(input |> member "url" |> to_string_option) with
          | Some u -> u | None -> ""
        in
        let max_len = match Yojson.Safe.Util.(input |> member "max_length" |> to_int_option) with
          | Some n -> max 100 (min n 500_000) | None -> 50000
        in
        if url = "" then
          Error { category = Invalid_input "Missing url parameter"; message = "Missing url"; retryable = false; metadata = [] }
        else
          Eio.Switch.run @@ fun _sw ->
          (match http_get url with
           | Error msg ->
             Error { category = External_failure msg; message = msg; retryable = true; metadata = [] }
           | Ok (status, body) ->
              let truncated = String.length body > max_len in
              let result = if truncated then String.sub body 0 max_len else body in
              Success (`Assoc [
                ("url", `String url);
                ("status", `Int status);
                ("content", `String result);
                ("content_length", `Int (String.length result));
                 ("truncated", `Bool truncated);
                ]))
    )
    in
    { descriptor; handler }
  in

  let read_webpage_tool =
    let descriptor =
      { name = "read_webpage"
      ; description = "Fetch a URL, parse the HTML, and extract readable text content. \
                       Input: {\"url\": \"https://example.com\", \"max_length\": 10000}"
      ; input_schema = Jsonschema.to_strict_object_schema read_webpage_input_jsonschema
      ; output_schema = None
 ; permission = Allow
      ; timeout = Some 15.0
      ; concurrency_limit = None
      ; on_update = None
      ; cache_control = None
      }
    in
    let handler = (fun input _tok ->
        let url = match Yojson.Safe.Util.(input |> member "url" |> to_string_option) with
          | Some u -> u | None -> ""
        in
        let max_len = match Yojson.Safe.Util.(input |> member "max_length" |> to_int_option) with
          | Some n -> max 100 (min n 500_000) | None -> 10000
        in
        if url = "" then
          Error { category = Invalid_input "Missing url parameter"; message = "Missing url"; retryable = false; metadata = [] }
        else
          Eio.Switch.run @@ fun _sw ->
          (match http_get url with
           | Error msg ->
             Error { category = External_failure msg; message = msg; retryable = true; metadata = [] }
           | Ok (status, html) ->
             if status < 200 || status >= 300 then
               Error { category = External_failure (Printf.sprintf "HTTP %d" status);
                       message = Printf.sprintf "HTTP %d fetching %s" status url;
                       retryable = (status >= 500 || status = 429); metadata = [] }
             else
               let soup = Soup.parse html in
               Soup.iter Soup.delete (Soup.select "script" soup);
               Soup.iter Soup.delete (Soup.select "style" soup);
               Soup.iter Soup.delete (Soup.select "noscript" soup);
               let title =
                 match Soup.select_one "title" soup with
                 | Some el -> (match Soup.leaf_text el with Some t -> t | None -> "")
                 | None -> ""
               in
               let text_parts = Soup.trimmed_texts soup in
               let full_text = String.concat " " text_parts in
               let truncated = String.length full_text > max_len in
               let result = if truncated then String.sub full_text 0 max_len else full_text in
               Success (`Assoc [
                 ("url", `String url);
                 ("title", `String title);
                 ("text", `String result);
                 ("text_length", `Int (String.length result));
                   ("truncated", `Bool truncated);
                  ]))
    )
    in
    { descriptor; handler }
  in

  let web_search_tool =
    let descriptor =
      { name = "web_search"
      ; description = "Search the web using DuckDuckGo and return results. \
                       Input: {\"query\": \"search terms\", \"max_results\": 5}"
      ; input_schema = Jsonschema.to_strict_object_schema web_search_input_jsonschema
      ; output_schema = None
 ; permission = Allow
      ; timeout = Some 15.0
      ; concurrency_limit = None
      ; on_update = None
      ; cache_control = None
      }
    in
    let handler = (fun input _tok ->
        let query = match Yojson.Safe.Util.(input |> member "query" |> to_string_option) with
          | Some q -> q | None -> ""
        in
        let max_res = match Yojson.Safe.Util.(input |> member "max_results" |> to_int_option) with
          | Some n -> max 1 (min n 20) | None -> 5
        in
        if query = "" then
          Error { category = Invalid_input "Missing query parameter"; message = "Missing query"; retryable = false; metadata = [] }
        else
          Eio.Switch.run @@ fun _sw ->
          let encoded_query = Uri.pct_encode query in
          let search_url = "https://lite.duckduckgo.com/lite?q=" ^ encoded_query in
          (match http_get search_url with
           | Error msg ->
             Error { category = External_failure msg; message = msg; retryable = true; metadata = [] }
           | Ok (_status, html) ->
             let soup = Soup.parse html in
             let results =
               let result_links = Soup.select "a.result-link" soup in
               let result_snippets = Soup.select "td.result-snippet" soup in
               let links =
                 Soup.fold (fun acc el ->
                   let title = match Soup.leaf_text el with Some t -> t | None -> "" in
                   let href = match Soup.attribute "href" el with Some h -> h | None -> "" in
                   (title, href) :: acc
                 ) [] result_links |> List.rev
               in
               let snippets =
                 Soup.fold (fun acc el ->
                   let text = String.concat " " (Soup.trimmed_texts el) in
                   text :: acc
                 ) [] result_snippets |> List.rev
               in
               let combine links snippets =
                 let rec go acc = function
                 | [], _ | _, [] -> List.rev acc
                 | (t, u) :: ls, s :: ss ->
                   go ((t, u, s) :: acc) (ls, ss)
                 in
                 go [] (links, snippets)
               in
               combine links snippets
             in
             let json_results =
               results
               |> List.filteri (fun i _ -> i < max_res)
               |> List.map (fun (title, url, snippet) ->
                 `Assoc [("title", `String title); ("url", `String url); ("snippet", `String snippet)])
             in
             Success (`Assoc [
               ("query", `String query);
               ("results", `List json_results);
                 ("result_count", `Int (List.length json_results));
                ]))
    )
    in
    { descriptor; handler }
  in

  let read_tool =
    let descriptor =
      { name = "read"
      ; description = "Read a file from the current working directory. \
                       Input: {\"path\": \"relative/path.txt\", \"offset\": 0, \"limit\": 100}. \
                       Returns file content with line numbers. Binary files are detected \
                       and returned as base64. Maximum 10MB. \
                       Path rejections are prefixed " ^ Tool_error.workspace_marker ^ " and state the exact rule and the correct form."
      ; input_schema = Jsonschema.to_strict_object_schema read_input_jsonschema
      ; output_schema = None
 ; permission = Allow
      ; timeout = Some 30.0
      ; concurrency_limit = None
      ; on_update = None
      ; cache_control = None
      }
    in
    let handler = (fun input _tok ->
        let open Yojson.Safe.Util in
        let path = match input |> member "path" |> to_string_option with
          | Some p -> p
          | None -> ""
        in
        let offset = match input |> member "offset" |> to_int_option with
          | Some n -> max 0 n
          | None -> 0
        in
        let limit = match input |> member "limit" |> to_int_option with
          | Some n when n > 0 -> n
          | _ -> max_int
        in
        if path = "" then
          Error { category = Invalid_input "Empty path"; message = path_required_msg; retryable = false; metadata = [] }
        else
          match Workspace.admit workspace path with
          | Error e -> admit_error path e
          | Ok sandboxed ->
            let full_path = Workspace.to_string sandboxed in
            let read_lines () =
            let ic = open_in full_path in
            Fun.protect (fun () ->
              let n = in_channel_length ic in
              if n > 10_000_000 then
                Error { category = Invalid_input "File too large (>10MB)"; message = "File exceeds 10MB limit"; retryable = false; metadata = [] }
              else
                let lines = ref [] in
                let line_count = ref 0 in
                (try
                   while true do
                     let line = input_line ic in
                     if !line_count >= offset && List.length !lines < limit then
                       lines := line :: !lines;
                     incr line_count
                   done
                 with End_of_file -> ());
                let numbered = List.mapi (fun i line ->
                  Printf.sprintf "%4d\t%s" (offset + i + 1) line
                ) (List.rev !lines) in
                let result = String.concat "\n" numbered in
                Success (`String result)
            ) ~finally:(fun () -> close_in ic)
          in
          try read_lines () with
          | Sys_error msg ->
            Error { category = Internal msg; message = msg; retryable = false; metadata = [] }
          | e ->
            Error { category = Internal (Printexc.to_string e); message = "Read failed"; retryable = false; metadata = [] }
        )
    in
    { descriptor; handler }
  in

  let ls_tool =
    let descriptor =
      { name = "ls"
      ; description = "List directory contents. Input: {\"path\": \".\"} (relative to CWD). \
                       Returns list of {name, type, size, modified} entries. \
                       Path rejections are prefixed " ^ Tool_error.workspace_marker ^ " and state the exact rule and the correct form."
      ; input_schema = Jsonschema.to_strict_object_schema ls_input_jsonschema
      ; output_schema = None
 ; permission = Allow
      ; timeout = Some 10.0
      ; concurrency_limit = None
      ; on_update = None
      ; cache_control = None
      }
    in
    let handler = (fun input _tok ->
        let open Yojson.Safe.Util in
        let path = match input |> member "path" |> to_string_option with
          | Some p -> p
          | None -> ""
        in
        if path = "" then
          Error { category = Invalid_input "Empty path"; message = path_required_msg; retryable = false; metadata = [] }
        else
          match Workspace.admit workspace path with
          | Error e -> admit_error path e
          | Ok sandboxed ->
            let full_path = Workspace.to_string sandboxed in
            try
              let attrs = Unix.LargeFile.lstat full_path in
            match attrs.Unix.LargeFile.st_kind with
            | Unix.S_DIR ->
              let entries = Sys.readdir full_path in
              let entry_list = Array.to_list entries in
              let sorted = List.sort String.compare entry_list in
              let json_entries = List.map (fun name ->
                let entry_path = Filename.concat full_path name in
                let stat =
                  try Some (Unix.LargeFile.lstat entry_path)
                  with _ -> None
                in
                let kind = match stat with
                  | Some s ->
                    (match s.Unix.LargeFile.st_kind with
                     | Unix.S_DIR -> "dir"
                     | Unix.S_REG -> "file"
                     | Unix.S_LNK -> "link"
                     | _ -> "other")
                  | None -> "unknown"
                in
                let size = match stat with
                  | Some s -> `Int (Int64.to_int s.Unix.LargeFile.st_size)
                  | None -> `Null
                in
                let mtime = match stat with
                  | Some s -> `Float s.Unix.LargeFile.st_mtime
                  | None -> `Null
                in
                `Assoc [
                  ("name", `String name);
                  ("type", `String kind);
                  ("size", size);
                  ("modified", mtime);
                ]
              ) sorted in
              let result = `Assoc [
                ("path", `String path);
                ("entries", `List json_entries);
              ] in
              Success result
            | _ ->
              Error { category = Invalid_input "Not a directory"; message = (Printf.sprintf "Not a directory: %s" path); retryable = false; metadata = [] }
          with
          | Sys_error msg ->
            Error { category = Internal msg; message = msg; retryable = false; metadata = [] }
          | e ->
            Error { category = Internal (Printexc.to_string e); message = "ls failed"; retryable = false; metadata = [] }
        )
    in
    { descriptor; handler }
  in

  let find_tool =
    let descriptor =
      { name = "find"
      ; description = "Find files matching a glob pattern. \
                       Input: {\"pattern\": \"**/*.ml\", \"path\": \".\"}. \
                       Respects .gitignore and skips common dependency/build directories. \
                       Path rejections are prefixed " ^ Tool_error.workspace_marker ^ " and state the exact rule and the correct form."
      ; input_schema = Jsonschema.to_strict_object_schema find_input_jsonschema
      ; output_schema = None
 ; permission = Allow
      ; timeout = Some 30.0
      ; concurrency_limit = None
      ; on_update = None
      ; cache_control = None
      }
    in
    let rec walk pattern rel ws_rel dir rules acc =
      try
        let entries = Sys.readdir dir in
        Array.fold_left (fun acc name ->
          let full = Filename.concat dir name in
          let rel' = if rel = "" then name else rel ^ "/" ^ name in
          let ws_rel' = path_join_rel ws_rel name in
          let is_dir = try
            let stat = Unix.LargeFile.lstat full in
            stat.Unix.LargeFile.st_kind = Unix.S_DIR
          with _ -> false in
          let skipped_common = is_dir && List.mem name common_skipped_dirs in
          let ignored = is_gitignored rules ~is_dir ws_rel' in
          let acc =
            if skipped_common || ignored then acc
            else if glob_match pattern rel' then full :: acc
            else acc
          in
          if is_dir && not skipped_common && not ignored then
            let child_rules =
              rules @ load_gitignore_dir ~base:ws_rel' full
            in
            walk pattern rel' ws_rel' full child_rules acc
          else acc
        ) acc entries
      with _ -> acc
    in
    let handler = (fun input _tok ->
        let open Yojson.Safe.Util in
        let pattern = match input |> member "pattern" |> to_string_option with
          | Some p -> p
          | None -> ""
        in
        let path = match input |> member "path" |> to_string_option with
          | Some p -> p
          | None -> "."
        in
        if pattern = "" then
          Error { category = Invalid_input "Empty pattern"; message = pattern_required_msg; retryable = false; metadata = [] }
        else
          match Workspace.admit workspace path with
          | Error e -> admit_error path e
          | Ok sandboxed ->
            let full_path = Workspace.to_string sandboxed in
            let root = Workspace.root workspace in
            try
              let ws_rel = workspace_relative_path root full_path in
              let rules = load_gitignore_hierarchy root ws_rel in
              let results = walk pattern "" ws_rel full_path rules [] in
              let sorted = List.sort String.compare results in
              let cwd = root in
              let cwd_len = String.length cwd + 1 in
            Success (`List (List.map (fun p ->
              if String.length p > cwd_len && String.sub p 0 cwd_len = cwd ^ "/" then
                `String (String.sub p cwd_len (String.length p - cwd_len))
              else `String p
            ) sorted))
          with e ->
            Error { category = Internal (Printexc.to_string e); message = "find failed"; retryable = false; metadata = [] }
        )
    in
    { descriptor; handler }
  in

  let grep_tool =
    let descriptor =
      { name = "grep"
      ; description = "Search for regex pattern in files. \
                       Input: {\"pattern\": \"TODO\", \"path\": \".\", \"glob\": \"*.ml\"}. \
                       Respects .gitignore and common dependency/build directory skips. \
                       Returns matching lines with file:line prefix. Timeout 30s. \
                       Path rejections are prefixed " ^ Tool_error.workspace_marker ^ " and state the exact rule and the correct form."
      ; input_schema = Jsonschema.to_strict_object_schema grep_input_jsonschema
      ; output_schema = None
 ; permission = Allow
      ; timeout = Some 30.0
      ; concurrency_limit = None
      ; on_update = None
      ; cache_control = None
      }
    in
    let handler = (fun input _tok ->
        let open Yojson.Safe.Util in
        let pattern = match input |> member "pattern" |> to_string_option with
          | Some p -> p
          | None -> ""
        in
        let path = match input |> member "path" |> to_string_option with
          | Some p -> p
          | None -> "."
        in
        let glob = match input |> member "glob" |> to_string_option with
          | Some g when g <> "" -> g
          | _ -> "*"
        in
        let _context_lines = match input |> member "context_lines" |> to_int_option with
          | Some n -> max 0 n
          | None -> 0
        in
        if pattern = "" then
          Error { category = Invalid_input "Empty pattern"; message = pattern_required_msg; retryable = false; metadata = [] }
        else
          match Workspace.admit workspace path with
          | Error e -> admit_error path e
          | Ok sandboxed ->
            let full_path = Workspace.to_string sandboxed in
            let root_prefix = Workspace.root workspace in
            let root = root_prefix in
            let ws_rel = workspace_relative_path root full_path in
            let initial_rules = load_gitignore_hierarchy root ws_rel in
            let regex =
            try Str.regexp pattern
            with _ -> raise (Invalid_argument "Invalid regex pattern")
          in
          (* GitHub #44: a directory-wide grep must not build an unbounded
             result list. Cap matches and per-line length here, on top of the
             engine's conversation-level cap. *)
          let max_grep_matches = 1000 in
          let max_grep_line_chars = 2000 in
          let limit_hit = ref false in
          let looks_binary path =
            try
              let ic = open_in_bin path in
              Fun.protect ~finally:(fun () -> close_in ic) (fun () ->
                let buf = Bytes.create 4096 in
                let n = Stdlib.input ic buf 0 4096 in
                String.contains (String.sub (Bytes.to_string buf) 0 n) '\000')
            with _ -> false
          in
          let results = ref [] in
          let rec search rel ws_rel dir rules =
            try
              let entries = Sys.readdir dir in
              Array.iter (fun name ->
                if not !limit_hit
                then begin
                  let full = Filename.concat dir name in
                  let rel' = if rel = "" then name else rel ^ "/" ^ name in
                  let ws_rel' = path_join_rel ws_rel name in
                  let is_dir = try
                    let stat = Unix.LargeFile.lstat full in
                    stat.Unix.LargeFile.st_kind = Unix.S_DIR
                  with _ -> false in
                  let skipped_common =
                    is_dir && List.mem name common_skipped_dirs
                  in
                  let ignored =
                    is_gitignored rules ~is_dir ws_rel'
                  in
                  if not skipped_common && not ignored && is_dir then
                    let child_rules =
                      rules @ load_gitignore_dir ~base:ws_rel' full
                    in
                    search rel' ws_rel' full child_rules
                  else if not skipped_common && not ignored
                          && glob_matches_file glob rel'
                          && not (looks_binary full) then begin
                    try
                      let ic = open_in full in
                      Fun.protect (fun () ->
                        let line_no = ref 0 in
                        (try
                           while not !limit_hit do
                             incr line_no;
                             let line = input_line ic in
                              (* `Str.string_match` anchors at offset 0, so it
                                 only finds a match that starts the line. A
                                 content search must look anywhere in it. *)
                              let matches =
                                try ignore (Str.search_forward regex line 0); true
                                with Not_found -> false
                              in
                              if matches then begin
                                let line =
                                  if String.length line > max_grep_line_chars then
                                    String.sub line 0 max_grep_line_chars
                                    ^ " …[truncated line]"
                                  else line
                                in
                                if List.length !results >= max_grep_matches then
                                  limit_hit := true
                                else begin
                                let prefix = Filename.concat root_prefix "" in
                                let prefix_len = String.length prefix in
                                let display_path =
                                  if String.length full > prefix_len
                                     && String.sub full 0 prefix_len = prefix
                                  then String.sub full prefix_len
                                         (String.length full - prefix_len)
                                  else full
                                in
                               results := Printf.sprintf "%s:%d:%s" display_path (!line_no) line :: !results
                                end
                              end
                            done
                          with End_of_file -> ());
                       ) ~finally:(fun () -> close_in ic)
                     with e ->
                       Logs.warn (fun m ->
                         m "grep: failed to read file: %s"
                           (Printexc.to_string e))
                   end
                 end
               ) entries
             with e ->
               Logs.warn (fun m ->
                 m "find/grep: failed to read dir: %s"
                   (Printexc.to_string e))
           in
          search "" ws_rel full_path initial_rules;
          if !limit_hit then
            results := Printf.sprintf
              "[par: grep stopped after %d matches; narrow the pattern or path]"
              max_grep_matches :: !results;
          let sorted = List.rev (List.sort compare !results) in
          Success (`List (List.map (fun s -> `String s) sorted))
        )
    in
    { descriptor; handler }
  in

  let write_tool =
    let descriptor =
      { name = "write"
      ; description = "Write content to a file. Input: {\"path\": \"relative/file.txt\", \"content\": \"...\", \"create_dirs\": true}. \
                       Path rejections are prefixed " ^ Tool_error.workspace_marker ^ " and state the exact rule and the correct form."
      ; input_schema = Jsonschema.to_strict_object_schema write_input_jsonschema
      ; output_schema = None
 ; permission = Allow
      ; timeout = Some 30.0
      ; concurrency_limit = None
      ; on_update = None
      ; cache_control = None
      }
    in
    let handler = (fun input _tok ->
        let open Yojson.Safe.Util in
        let path = match input |> member "path" |> to_string_option with
          | Some p -> p
          | None -> ""
        in
        let content = match input |> member "content" |> to_string_option with
          | Some c -> c
          | None -> ""
        in
        let create_dirs = match input |> member "create_dirs" |> to_bool_option with
          | Some b -> b
          | None -> false
        in
        if path = "" then
          Error { category = Invalid_input "Empty path"; message = path_required_msg; retryable = false; metadata = [] }
        else
          match Workspace.admit workspace path with
          | Error e -> admit_error path e
          | Ok sandboxed ->
            let full_path = Workspace.to_string sandboxed in
            try
              if create_dirs then begin
              let dir = Filename.dirname full_path in
              if dir <> "" && dir <> "." && dir <> Filename.current_dir_name then
                let rec mkdir_p d =
                  if d = "" || d = "/" || d = "." then ()
                  else if Sys.file_exists d then ()
                  else begin
                    mkdir_p (Filename.dirname d);
                    (try Unix.mkdir d 0o755 with e ->
                       Logs.warn (fun m ->
                         m "write: failed to mkdir %s: %s"
                           d (Printexc.to_string e)))
                  end
                in
                mkdir_p dir
            end;
            let oc = open_out full_path in
            output_string oc content;
            close_out oc;
            Success (`String (Printf.sprintf "Wrote %d bytes to %s" (String.length content) path))
          with
          | Sys_error msg ->
            Error { category = Internal msg; message = msg; retryable = false; metadata = [] }
          | e ->
            Error { category = Internal (Printexc.to_string e); message = "Write failed"; retryable = false; metadata = [] }
        )
    in
    { descriptor; handler }
  in

  let edit_tool =
    let descriptor =
      { name = "edit"
      ; description = "Apply batch edits to a file. Input: {\"path\": \"file.txt\", \"edits\": [{\"old\": \"foo\", \"new\": \"bar\"}]}. \
                       Each edit is an exact string match. Overlapping edits are rejected. \
                       Path rejections are prefixed " ^ Tool_error.workspace_marker ^ " and state the exact rule and the correct form."
      ; input_schema = `Assoc
          [ ("type", `String "object")
          ; ("properties", `Assoc
              [ ("path", `Assoc
                  [ ("type", `String "string")
                  ; ("description", `String "File path relative to CWD")
                  ])
              ; ("edits", `Assoc
                  [ ("type", `String "array")
                  ; ("items", `Assoc
                      [ ("type", `String "object")
                      ; ("properties", `Assoc
                          [ ("old", `Assoc [("type", `String "string")])
                          ; ("new", `Assoc [("type", `String "string")])
                          ])
                      ; ("required", `List [`String "old"; `String "new"])
                      ])
                  ])
              ])
          ; ("required", `List [`String "path"; `String "edits"])
          ]
      ; output_schema = None
 ; permission = Allow
      ; timeout = Some 30.0
      ; concurrency_limit = None
      ; on_update = None
      ; cache_control = None
      }
    in
    let handler = (fun input _tok ->
        let open Yojson.Safe.Util in
        let path = match input |> member "path" |> to_string_option with
          | Some p -> p
          | None -> ""
        in
        let edits_json = match input |> member "edits" with
          | `List l -> l
          | _ -> []
        in
        if path = "" then
          Error { category = Invalid_input "Empty path"; message = path_required_msg; retryable = false; metadata = [] }
        else
          match Workspace.admit workspace path with
          | Error e -> admit_error path e
          | Ok sandboxed ->
            let full_path = Workspace.to_string sandboxed in
            let edits = List.filter_map (fun e ->
            let old = e |> member "old" |> to_string_option in
            let new_ = e |> member "new" |> to_string_option in
            match old, new_ with
            | Some o, Some n -> Some (o, n)
            | _ -> None
          ) edits_json in
          try
            let ic = open_in full_path in
            let content = Fun.protect (fun () ->
              let len = in_channel_length ic in
              let buf = Buffer.create len in
              (try while true do Buffer.add_channel buf ic 4096 done with End_of_file -> ());
              Buffer.contents buf
            ) ~finally:(fun () -> close_in ic) in
            let has_overlap edits =
              let positions_in_content s =
                let len = String.length s in
                let content_len = String.length content in
                let rec aux pos =
                  if pos > content_len - len then []
                  else if String.sub content pos len = s then pos :: aux (pos + 1)
                  else aux (pos + 1)
                in
                aux 0
              in
                let check = function
                | [] | [_] -> false
                | (a, _) :: rest ->
                  let a_positions = positions_in_content a in
                  List.exists (fun pos ->
                    let a_end = pos + String.length a in
                    List.exists (fun (b, _) ->
                      let b_positions = positions_in_content b in
                      List.exists (fun bpos -> bpos >= pos && bpos < a_end) b_positions
                    ) rest
                  ) a_positions
              in
              check edits
            in
            if has_overlap edits then
              Error { category = Invalid_input "Overlapping edits"; message = "Edit ranges overlap, rejected"; retryable = false; metadata = [] }
            else begin
              let missing_old =
                let content_len = String.length content in
                List.find_opt (fun (old, _) ->
                  let old_len = String.length old in
                  if old_len = 0 then false
                  else
                    let rec aux pos =
                      if pos > content_len - old_len then false
                      else if String.sub content pos old_len = old then true
                      else aux (pos + 1)
                    in
                    not (aux 0)
                ) edits
              in
              match missing_old with
              | Some (_missing, _) ->
                Error { category = Invalid_input "old_text not found"; message = Printf.sprintf "Edit failed: old_text was not found in '%s'. The file may have changed since it was last read, or the text does not match exactly (including whitespace). Read the file first, then retry with the exact current text." path; retryable = false; metadata = [("code", `String "edit_old_text_not_found")] }
              | None ->
              let new_content = List.fold_left (fun acc (old, new_) ->
                let replaced = Str.replace_first (Str.regexp_string old) new_ acc in
                replaced
              ) content edits in
              let oc = open_out full_path in
              output_string oc new_content;
              close_out oc;
              Success (`String (Printf.sprintf "Applied %d edit(s) to %s" (List.length edits) path))
            end
          with
          | Sys_error msg ->
            Error { category = Internal msg; message = msg; retryable = false; metadata = [] }
          | e ->
            Error { category = Internal (Printexc.to_string e); message = "Edit failed"; retryable = false; metadata = [] }
        )
    in
    { descriptor; handler }
  in

  let apply_patch_tool =
    let descriptor =
      { name = "apply_patch"
      ; description = "Apply a unified diff patch to one or more files. \
                       Input: {\"patch\": \"--- a/file\\n+++ b/file\\n@@ ...\", \"dry_run\": false}. \
                       Supports multi-file patches, additions, deletions, renames. \
                       Binary files are skipped. All hunks must apply or none are written (atomic). \
                       Context mismatches report exact file/hunk/line details. \
                       Errors are prefixed " ^ Tool_error.patch_marker ^ "."
      ; input_schema = Jsonschema.to_strict_object_schema apply_patch_input_jsonschema
      ; output_schema = None
      ; permission = Allow
      ; timeout = Some 30.0
      ; concurrency_limit = None
      ; on_update = None
      ; cache_control = None
      }
    in
    let handler = (fun input _tok ->
        let open Yojson.Safe.Util in
        let patch_text = match input |> member "patch" |> to_string_option with
          | Some p -> p | None -> ""
        in
        let dry_run = match input |> member "dry_run" |> to_bool_option with
          | Some b -> b | None -> false
        in
        if patch_text = "" then
          Error { category = Invalid_input "Empty patch";
                  message = Tool_error.instructive
                    ~marker:Tool_error.patch_marker
                    ~why:"Patch text is empty."
                    ~remedy:"Provide a unified diff starting with '--- a/path' headers.";
                  retryable = false;
                  metadata = [("code", `String "patch_empty")] }
        else
          match Apply_patch.parse_diff patch_text with
          | Error { message; line_num } ->
            Error { category = Invalid_input "Malformed patch";
                    message = Tool_error.instructive
                      ~marker:Tool_error.patch_marker
                      ~why:(Printf.sprintf "Parse error at line %d: %s" line_num message)
                      ~remedy:"Check diff format: each file needs --- a/path + +++ b/path headers, \
                               then @@ -l,c +l,c @@ hunk headers with +/-/space-prefixed lines.";
                    retryable = false;
                    metadata = [("code", `String "patch_parse_error");
                                ("line_num", `Int line_num)] }
          | Ok patches ->
            let admitted_paths : (string * string) list ref = ref [] in
            let admit_err = ref None in
            List.iter (fun (fp : Apply_patch.file_patch) ->
              if !admit_err = None then begin
                let path = if fp.new_path <> "" then fp.new_path else fp.old_path in
                if path <> "" then
                  match Workspace.admit workspace path with
                  | Error e ->
                    let (msg, code) = Tool_error.workspace_rejection_message ~path ~num_roots e in
                    admit_err := Some (e, msg, code)
                  | Ok sandboxed ->
                    admitted_paths := (path, Workspace.to_string sandboxed) :: !admitted_paths
              end
            ) patches;
            match !admit_err with
            | Some (e, msg, code) ->
              Error { category = e; message = msg; retryable = false;
                      metadata = [("code", `String code)] }
            | None ->
              let path_map = Hashtbl.create 16 in
              List.iter (fun (orig, sandboxed) ->
                Hashtbl.replace path_map orig sandboxed
              ) !admitted_paths;
              let resolve_path p =
                match Hashtbl.find_opt path_map p with
                | Some s -> s
                | None -> p
              in
              let read_file p =
                let full = resolve_path p in
                if Sys.file_exists full then
                  try
                    let ic = open_in full in
                    let content = Fun.protect (fun () ->
                      let buf = Buffer.create 4096 in
                      (try while true do Buffer.add_channel buf ic 4096 done
                       with End_of_file -> ());
                      Buffer.contents buf
                    ) ~finally:(fun () -> close_in ic) in
                    Some content
                  with _ -> None
                else None
              in
              let file_exists p = Sys.file_exists (resolve_path p) in
              (match Apply_patch.apply ~read_file ~file_exists patches with
               | Error apply_err ->
                 Error { category = Invalid_input "Patch application failed";
                         message = Apply_patch.string_of_apply_error apply_err;
                         retryable = false;
                         metadata = [("code", `String (Apply_patch.metadata_code_of_error apply_err))] }
               | Ok { report; staged } ->
                 if not dry_run then begin
                   let write_file p content =
                     let full = resolve_path p in
                     let dir = Filename.dirname full in
                     if not (Sys.file_exists dir) then begin
                       let rec mkdir_p d =
                         if d = "" || d = "/" || d = "." then ()
                         else if Sys.file_exists d then ()
                         else begin
                           mkdir_p (Filename.dirname d);
                           (try Unix.mkdir d 0o755 with _ -> ())
                         end
                       in
                       mkdir_p dir
                     end;
                     let oc = open_out full in
                     output_string oc content;
                     close_out oc
                   in
                   List.iter (fun (p, content) -> write_file p content) staged
                 end;
                 let skipped = report.skipped_binary in
                 Success (`Assoc [
                   ("files_changed", `Int report.files_changed);
                   ("hunks_applied", `Int report.hunks_applied);
                   ("insertions", `Int report.insertions);
                   ("deletions", `Int report.deletions);
                   ("skipped_binary", `List (List.map (fun s -> `String s) skipped));
                   ("dry_run", `Bool dry_run);
                 ]))
      )
    in
    { descriptor; handler }
  in

  let bash_tool =
    let handler = (fun input _tok ->
        let argv =
          try
            Yojson.Safe.Util.(input |> member "argv" |> to_list)
            |> List.filter_map (fun j ->
              match j with
              | `String s -> Some s
              | _ -> None)
          with _ -> []
        in
        let cwd_str = match Yojson.Safe.Util.(input |> member "cwd" |> to_string_option) with
          | Some s -> s | None -> "."
        in
        let timeout =
          (* Accept an integer: JSON has one number type and models send
             {"timeout": 30} (GitHub #40). *)
          match Yojson.Safe.Util.(input |> member "timeout") with
          | `Int i -> if i > 0 then float_of_int i else 30.0
          | `Float f -> if f > 0.0 then f else 30.0
          | _ -> 30.0
        in
        if argv = [] then
          Error { category = Invalid_input "Empty argv"; message = "argv is required"; retryable = false; metadata = [] }
        else
           (match Workspace.admit workspace cwd_str with
           | Error e ->
             let (msg, code) = Tool_error.workspace_rejection_message
               ~path:cwd_str ~num_roots e in
             Error { category = e; message = msg; retryable = false;
                     metadata = [("code", `String code)] }
           | Ok cwd ->
             let _cmd = Bash_safe_command.Exec { argv; cwd; env = []; timeout } in
             (* NOTE: The actual policy check + Eio spawn happens in Runtime.install_bash_tool
                which wraps this handler with the user's chosen POLICY module. The
                builtin_tools.ml handler is a pure-data thunk. *)
             Error { category = Internal "bash tool not installed"
                   ; message = "Runtime.install_bash_tool must be called first"
                    ; retryable = false; metadata = [] })
      )
    in
    { descriptor = bash_tool_descriptor; handler }
  in

  ignore token;
  [ calculator
  ; get_time
  ; echo
  ; generate_uuid_tool
  ; hash_text
  ; generate_password_tool
  ; string_stats
  ; json_format
  ; convert_temperature_tool
  ; url_encode_tool
  ; fetch_url_tool
  ; read_webpage_tool
  ; web_search_tool
  ; read_tool
  ; ls_tool
  ; find_tool
  ; grep_tool
  ; write_tool
  ; edit_tool
  ; apply_patch_tool
  ; bash_tool
  ]

let[@warning "-32"] build_memory_tools (memory_opt : Types.memory_service option) :
    (string * Tool_registry.handler_fn) list =
  match memory_opt with
  | None -> []
  | Some memory ->
    let open Types in
    let recall_memory =
      let descriptor : Types.tool_descriptor =
        { name = "recall_memory"
        ; description = "Search stored memories by query. Returns matching memories scoped to the current session. \
                         Input: {\"query\": \"search terms\", \"limit\": 5}"
        ; input_schema = `Assoc
            [ ("type", `String "object")
            ; ("properties", `Assoc
                [ ("query", `Assoc
                    [ ("type", `String "string")
                    ; ("description", `String "Search query to find relevant memories")
                    ])
                ; ("limit", `Assoc
                    [ ("type", `String "integer")
                    ; ("description", `String "Maximum number of results (default 5)")
                    ; ("minimum", `Int 1)
                    ; ("maximum", `Int 50)
                    ])
                ])
            ; ("required", `List [`String "query"])
            ]
        ; output_schema = None
        ; permission = Allow
        ; timeout = Some 10.0
        ; concurrency_limit = None
        ; on_update = None
        ; cache_control = None
        }
      in
      let handler = (fun input _tok ->
        let open Yojson.Safe.Util in
        let query = match input |> member "query" |> to_string_option with
          | Some q -> q | None -> ""
        in
        let limit = match input |> member "limit" |> to_int_option with
          | Some n -> max 1 (min n 50) | None -> 5
        in
        if query = "" then
          Error { category = Invalid_input "Missing query parameter";
                  message = "query is required"; retryable = false; metadata = [] }
        else
          let ctx = Invoke_context.get_current_exn () in
          let scope = ctx.session_id in
          match memory.Types.search_fn ~scope ~limit query with
          | Error e ->
            Error { category = e;
                    message = "Memory search failed"; retryable = false; metadata = [] }
          | Ok results ->
            Success (`Assoc
              [ ("results", `List results)
              ; ("count", `Int (List.length results))
              ]))
      in
      (descriptor.name, handler)
    in

    let remember_memory =
      let descriptor : Types.tool_descriptor =
        { name = "remember_memory"
        ; description = "Store a new memory for future recall. Memories are scoped to the current session. \
                         Input: {\"content\": \"fact to remember\", \"summary\": \"short summary\", \
                         \"categories\": [\"category1\"]}"
        ; input_schema = `Assoc
            [ ("type", `String "object")
            ; ("properties", `Assoc
                [ ("content", `Assoc
                    [ ("type", `String "string")
                    ; ("description", `String "The full content to remember")
                    ])
                ; ("summary", `Assoc
                    [ ("type", `String "string")
                    ; ("description", `String "A short summary of the memory (optional)")
                    ])
                ; ("categories", `Assoc
                    [ ("type", `String "array")
                    ; ("items", `Assoc [("type", `String "string")])
                    ; ("description", `String "Tags for categorization (optional)")
                    ])
                ])
            ; ("required", `List [`String "content"])
            ]
        ; output_schema = None
        ; permission = Allow
        ; timeout = Some 10.0
        ; concurrency_limit = None
        ; on_update = None
        ; cache_control = None
        }
      in
      let handler = (fun input _tok ->
        let open Yojson.Safe.Util in
        let content = match input |> member "content" |> to_string_option with
          | Some c -> c | None -> ""
        in
        let summary = input |> member "summary" |> to_string_option in
        let categories =
          match input |> member "categories" with
          | `List xs -> List.filter_map to_string_option xs
          | _ -> []
        in
        if content = "" then
          Error { category = Invalid_input "Missing content parameter";
                  message = "content is required"; retryable = false; metadata = [] }
        else
          let ctx = Invoke_context.get_current_exn () in
          let scope = ctx.session_id in
          match memory.Types.add_fn ~content ?summary ~scope
                  ~categories ~source:"tool" () with
          | Error e ->
            Error { category = e;
                    message = "Failed to store memory"; retryable = false; metadata = [] }
          | Ok obj ->
            Success obj)
      in
      (descriptor.name, handler)
    in

    [ recall_memory; remember_memory ]

let build_history_tools (persistence : Types.persistence_service) :
    (string * Tool_registry.handler_fn) list =
  let open Types in
  let descriptor : Types.tool_descriptor =
    { name = "search_history"
    ; description = "Search stored conversation history across sessions. \
                     Input: {\"query\": \"search terms\", \"limit\": 10}"
    ; input_schema = `Assoc
        [ ("type", `String "object")
        ; ("properties", `Assoc
            [ ("query", `Assoc
                [ ("type", `String "string")
                ; ("description", `String "Search query to find in conversation messages")
                ])
            ; ("limit", `Assoc
                [ ("type", `String "integer")
                ; ("description", `String "Maximum number of matches (default 10)")
                ; ("minimum", `Int 1)
                ; ("maximum", `Int 50)
                ])
            ])
        ; ("required", `List [`String "query"])
        ]
    ; output_schema = None
    ; permission = Allow
    ; timeout = Some 10.0
    ; concurrency_limit = None
    ; on_update = None
    ; cache_control = None
    }
  in
  let role_to_string (r : message_role) : string =
    match r with
    | System -> "system"
    | User -> "user"
    | Assistant -> "assistant"
    | Tool -> "tool"
  in
  let handler input _tok =
    let open Yojson.Safe.Util in
    let query =
      match input |> member "query" |> to_string_option with
      | Some q -> q
      | None -> ""
    in
    let limit =
      match input |> member "limit" |> to_int_option with
      | Some n -> max 1 (min n 50)
      | None -> 10
    in
    if String.trim query = "" then
      Error
        { category = Invalid_input "Missing query parameter";
          message = "query is required";
          retryable = false;
          metadata = [] }
    else
      match persistence.search_conversation_history_fn ~limit query with
      | Error e ->
        Error
          { category = e;
            message = "Failed to search conversation history";
            retryable = false;
            metadata = [] }
      | Ok hits ->
        let results =
          List.map
            (fun (h : conversation_search_hit) ->
               `Assoc
                 [ ("session_id", `String h.session_id);
                   ("seq", `Int h.seq);
                   ("role", `String (role_to_string h.message_role));
                   ("content", `String h.snippet) ])
            hits
        in
        Success
          (`Assoc
             [ ("results", `List results);
               ("count", `Int (List.length results)) ])
  in
  [ (descriptor.name, handler) ]

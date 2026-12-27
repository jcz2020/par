type diff_line =
  | Context of string
  | Added   of string
  | Removed of string

type hunk = {
  old_start  : int;
  old_count  : int;
  new_start  : int;
  new_count  : int;
  lines      : diff_line list;
  old_no_newline : bool;
  new_no_newline : bool;
}

type file_patch = {
  old_path   : string;
  new_path   : string;
  hunks      : hunk list;
  is_binary  : bool;
  is_new     : bool;
  is_deleted : bool;
}

type patch_ast = file_patch list

type parse_error = {
  message  : string;
  line_num : int;
}

type parse_result = (patch_ast, parse_error) result

type apply_error =
  | Context_mismatch of {
      file     : string;
      hunk_idx : int;
      expected : string;
      got      : string option;
      declared : int;
    }
  | File_not_found of string
  | File_already_exists of string

type apply_report = {
  files_changed : int;
  hunks_applied : int;
  insertions    : int;
  deletions     : int;
  skipped_binary : string list;
}

type apply_result = {
  report  : apply_report;
  staged  : (string * string) list;
}

let starts_with_prefix s prefix =
  let sl = String.length s and pl = String.length prefix in
  sl >= pl && String.sub s 0 pl = prefix

let strip_timestamp path =
  match String.index_opt path '\t' with
  | Some i -> String.sub path 0 i
  | None   -> path

let parse_file_path line prefix =
  let pl = String.length prefix in
  let rest = String.sub line pl (String.length line - pl) |> strip_timestamp |> String.trim in
  if rest = "/dev/null" then ""
  else if String.length rest >= 2 && rest.[0] = '"' && rest.[String.length rest - 1] = '"' then
    String.sub rest 1 (String.length rest - 2)
  else if String.length rest >= 2 && rest.[0] = 'a' && rest.[1] = '/' then
    String.sub rest 2 (String.length rest - 2)
  else if String.length rest >= 2 && rest.[0] = 'b' && rest.[1] = '/' then
    String.sub rest 2 (String.length rest - 2)
  else rest

let split_lines text =
  if text = "" then []
  else
    match List.rev (String.split_on_char '\n' text) with
    | "" :: rest -> List.rev rest
    | parts      -> List.rev parts

let parse_hunk_header line =
  try
    let i = ref 0 in
    let s = line in
    let len = String.length s in
    while !i < len && s.[!i] <> '-' do incr i done;
    if !i >= len then None
    else begin
      incr i;
      let os = ref "" in
      while !i < len && s.[!i] >= '0' && s.[!i] <= '9' do
        os := !os ^ String.make 1 s.[!i]; incr i
      done;
      let oc = ref "1" in
      if !i < len && s.[!i] = ',' then begin
        incr i; oc := "";
        while !i < len && s.[!i] >= '0' && s.[!i] <= '9' do
          oc := !oc ^ String.make 1 s.[!i]; incr i
        done
      end;
      while !i < len && s.[!i] <> '+' do incr i done;
      if !i >= len then None
      else begin
        incr i;
        let ns = ref "" in
        while !i < len && s.[!i] >= '0' && s.[!i] <= '9' do
          ns := !ns ^ String.make 1 s.[!i]; incr i
        done;
        let nc = ref "1" in
        if !i < len && s.[!i] = ',' then begin
          incr i; nc := "";
          while !i < len && s.[!i] >= '0' && s.[!i] <= '9' do
            nc := !nc ^ String.make 1 s.[!i]; incr i
          done
        end;
        if !os = "" || !ns = "" then None
        else
          Some (int_of_string !os, int_of_string !oc,
                int_of_string !ns, int_of_string !nc)
      end
    end
  with _ -> None

let no_newline_marker = "\\ No newline at end of file"

(* A deleted or added line can look exactly like a file header. Only the
   counts in the hunk header determine when the next file can begin. *)
let parse_hunk_body lines first (old_start, old_count, new_start, new_count) =
  let old_no_newline = ref false and new_no_newline = ref false in
  let rec read i old_left new_left acc =
    (* The marker belongs to the preceding line, even after both counts
       have reached zero. It never consumes a line on either side. *)
    if i < Array.length lines && lines.(i) = no_newline_marker then
      let next () = read (i + 1) old_left new_left acc in
      let old_end = old_left = 0 && not !old_no_newline in
      let new_end = new_left = 0 && not !new_no_newline in
      (match acc with
       | Removed _ :: _ when old_end -> old_no_newline := true; next ()
       | Added _ :: _ when new_end -> new_no_newline := true; next ()
       | Context _ :: _ when old_end && new_end ->
         old_no_newline := true; new_no_newline := true; next ()
       | _ -> Error { message = "Misplaced no-newline marker"; line_num = i + 1 })
    else if old_left = 0 && new_left = 0 then
      Ok ({ old_start; old_count; new_start; new_count; lines = List.rev acc;
            old_no_newline = !old_no_newline; new_no_newline = !new_no_newline }, i)
    else
      let mismatch () = Error {
        message = Printf.sprintf "Hunk count mismatch: expected %d more old and %d more new lines"
                    old_left new_left;
        line_num = i + 1;
      } in
      if i = Array.length lines then mismatch ()
      else
        let line = lines.(i) in
        if line = "" then mismatch ()
        else
          let body () = String.sub line 1 (String.length line - 1) in
          match line.[0] with
          | ' ' when old_left > 0 && new_left > 0 ->
            read (i + 1) (old_left - 1) (new_left - 1) (Context (body ()) :: acc)
          | '-' when old_left > 0 ->
            read (i + 1) (old_left - 1) new_left (Removed (body ()) :: acc)
          | '+' when new_left > 0 ->
            read (i + 1) old_left (new_left - 1) (Added (body ()) :: acc)
          | _ -> mismatch ()
  in
  read first old_count new_count []

let parse_diff text : parse_result =
  let lines = Array.of_list (split_lines text) in
  if Array.length lines = 0 then
    Error { message = "Empty patch: no diff content found"; line_num = 0 }
  else
    let len = Array.length lines in
    let result_files = ref [] in
    let parse_err = ref None in
    let i = ref 0 in
    while !i < len && !parse_err = None do
      let line = lines.(!i) in
      if starts_with_prefix line "Binary files " then begin
        let rest = String.sub line 13 (String.length line - 13) in
        let path = (match String.index_opt rest ' ' with
          | Some j -> String.sub rest 0 j
          | None -> rest) in
        let path = if String.length path >= 2 && path.[0] = 'a' && path.[1] = '/'
          then String.sub path 2 (String.length path - 2) else path in
        result_files := {
          old_path = path; new_path = path;
          hunks = []; is_binary = true; is_new = false; is_deleted = false;
        } :: !result_files;
        incr i
      end else if starts_with_prefix line "--- " then begin
        if !i + 1 >= len then
          parse_err := Some { message = "Missing '+++ ' after '--- '"; line_num = !i + 2 }
        else begin
          let next = lines.(!i + 1) in
          if not (starts_with_prefix next "+++ ") then
            parse_err := Some { message = "Expected '+++ ' after '--- '"; line_num = !i + 2 }
          else begin
            let old_path = parse_file_path line "--- " in
            let new_path = parse_file_path next "+++ " in
            let is_new = old_path = "" in
            let is_deleted = new_path = "" in
            let actual_path = if new_path <> "" then new_path else old_path in
            let hunks = ref [] in
            let is_binary = ref false in
            i := !i + 2;
            let file_done = ref false in
            while !i < len && not !file_done && !parse_err = None do
              let hline = lines.(!i) in
              if starts_with_prefix hline "--- " || starts_with_prefix hline "diff --git " then
                file_done := true
              else if starts_with_prefix hline "Binary files" ||
                      starts_with_prefix hline "GIT binary patch" then begin
                is_binary := true;
                incr i;
                while !i < len && not (starts_with_prefix (lines.(!i)) "--- ") do
                  incr i
                done;
                file_done := true
              end else if starts_with_prefix hline "@@" then begin
                match !hunks, parse_hunk_header hline with
                | last :: _, _ when last.old_no_newline || last.new_no_newline ->
                  parse_err := Some {
                    message = "Unexpected hunk after end-of-file marker";
                    line_num = !i + 1
                  }
                | _, None ->
                  parse_err := Some {
                    message = Printf.sprintf "Malformed hunk header: %s" hline;
                    line_num = !i + 1
                  }
                | _, Some header ->
                  (match parse_hunk_body lines (!i + 1) header with
                   | Error e -> parse_err := Some e
                   | Ok (hunk, next) ->
                     i := next;
                     hunks := hunk :: !hunks)
              end else if hline = no_newline_marker then begin
                parse_err := Some { message = "Misplaced no-newline marker"; line_num = !i + 1 }
              end else if !hunks <> [] && hline <> "" &&
                          (hline.[0] = '+' || hline.[0] = '-' || hline.[0] = ' ') then begin
                parse_err := Some {
                  message = "Unexpected hunk line after declared counts were satisfied";
                  line_num = !i + 1;
                }
              end else
                incr i
            done;
            if !parse_err = None then
              result_files := {
                old_path; new_path = actual_path;
                hunks = List.rev !hunks;
                is_binary = !is_binary; is_new; is_deleted;
              } :: !result_files
          end
        end
      end else
        incr i
    done;
    match !parse_err with
    | Some e -> Error e
    | None   -> Ok (List.rev !result_files)

(* Work in the original file's zero-based coordinates. A zero-length old
   range denotes an insertion after the stated number of lines. *)
let find_hunk_start ~path ~idx ~cursor ~no_newline file_lines hunk =
  let total = Array.length file_lines in
  let expected = List.filter_map (function
    | Context s | Removed s -> Some s
    | Added _ -> None) hunk.lines |> Array.of_list in
  let count = Array.length expected in
  let declared = if count = 0 then hunk.old_start else hunk.old_start - 1 in
  let match_at pos =
    let rec same i =
      i = count || (file_lines.(pos + i) = expected.(i) && same (i + 1))
    in
    pos >= cursor && pos <= total - count &&
    (hunk.old_no_newline = (no_newline && pos + count = total)) &&
    (not hunk.new_no_newline || pos + count = total) &&
    same 0
  in
  (* Only try nearby positions when there is text to anchor the hunk. *)
  let rec search delta =
    if delta > 60 then None
    else if match_at (declared + delta) then Some (declared + delta)
    else if delta > 0 && match_at (declared - delta) then Some (declared - delta)
    else if count = 0 then None
    else search (delta + 1)
  in
  match search 0 with
  | Some pos -> Ok (pos, pos + count)
  | None ->
    let expected, got =
      if count > 0 && declared >= 0 && declared = total - count &&
         hunk.old_no_newline <> no_newline then
        let ending missing = if missing then "no final newline" else "final newline" in
        ending hunk.old_no_newline, Some (ending no_newline)
      else
        (if count = 0 then "valid insertion position" else expected.(0)),
        (if declared >= 0 && declared < total then Some file_lines.(declared) else None)
    in
    Error (Context_mismatch {
      file = path; hunk_idx = idx; declared = hunk.old_start; expected; got;
    })

(* Each hunk consumes a disjoint range of the original file. Copy the gaps
   once, so earlier insertions and deletions cannot shift later matches. *)
let apply_hunks ~path content hunks =
  let lines = Array.of_list (split_lines content) in
  let total = Array.length lines in
  let no_newline = total > 0 && not (String.ends_with ~suffix:"\n" content) in
  let output = Buffer.create (String.length content) in
  let emit line terminated =
    Buffer.add_string output line;
    if terminated then Buffer.add_char output '\n'
  in
  let copy first stop =
    for i = first to stop - 1 do
      emit lines.(i) (i + 1 < total || not no_newline)
    done
  in
  let ins = ref 0 and del = ref 0 in
  let rec apply cursor idx = function
    | [] ->
      copy cursor total;
      Ok (Buffer.contents output, idx, !ins, !del)
    | hunk :: rest ->
      match find_hunk_start ~path ~idx ~cursor ~no_newline lines hunk with
      | Error e -> Error e
      | Ok (start, stop) ->
        copy cursor start;
        let left = ref hunk.new_count in
        let write line =
          decr left;
          emit line (!left <> 0 || not hunk.new_no_newline)
        in
        List.iter (function
          | Context s -> write s
          | Added s -> incr ins; write s
          | Removed _ -> incr del
        ) hunk.lines;
        apply stop (idx + 1) rest
  in
  apply 0 0 hunks

let apply
    ~(read_file : string -> string option)
    ~(file_exists : string -> bool)
    (patches : patch_ast) : (apply_result, apply_error) result =
  let binary_skipped = ref [] in
  let file_data : (string * string * file_patch) list ref = ref [] in
  let stop = ref false in
  let stop_err = ref None in
  List.iter (fun fp ->
    if not !stop then begin
      let path = if fp.new_path <> "" then fp.new_path else fp.old_path in
      if fp.is_binary then
        binary_skipped := path :: !binary_skipped
      else if fp.is_new then begin
        if file_exists path then begin
          stop := true;
          stop_err := Some (File_already_exists path)
        end else
          file_data := (path, "", fp) :: !file_data
      end else begin
        match read_file path with
        | None ->
          stop := true;
          stop_err := Some (File_not_found path)
        | Some content ->
          file_data := (path, content, fp) :: !file_data
      end
    end
  ) patches;
  if !stop then
    Error (match !stop_err with Some e -> e | None -> assert false)
  else begin
    let results : (string * string) list ref = ref [] in
    let total_hunks = ref 0 in
    let total_ins = ref 0 in
    let total_del = ref 0 in
    let apply_ok = ref true in
    let apply_err = ref None in
    List.iter (fun (path, content, fp) ->
      if !apply_ok then begin
        if fp.hunks = [] then
          results := (path, content) :: !results
        else begin
          match apply_hunks ~path content fp.hunks with
          | Ok (new_content, applied, ins, del) ->
            total_hunks := !total_hunks + applied;
            total_ins := !total_ins + ins;
            total_del := !total_del + del;
            results := (path, new_content) :: !results
          | Error e ->
            apply_ok := false;
            apply_err := Some e
        end
      end
    ) (List.rev !file_data);
    if not !apply_ok then
      Error (match !apply_err with Some e -> e | None -> assert false)
    else begin
      let n_files =
        List.length !results +
        List.length (List.filter (fun fp -> fp.is_deleted && not fp.is_binary) patches)
      in
      Ok {
        report = {
          files_changed = n_files;
          hunks_applied = !total_hunks;
          insertions = !total_ins;
          deletions = !total_del;
          skipped_binary = List.rev !binary_skipped;
        };
        staged = !results;
      }
    end
  end

let write_results ~(write_file : string -> string -> unit) results =
  List.iter (fun (path, content) -> write_file path content) results

let string_of_apply_error = function
  | Context_mismatch { file; hunk_idx; expected; got; declared } ->
    let got_s = match got with Some s -> Printf.sprintf "'%s'" s | None -> "end of file" in
    Printf.sprintf
      "%s Context mismatch in '%s' at hunk %d (declared line %d): \
       expected '%s', got %s. \
       The file may have changed. Read the file first, then generate a fresh patch."
      Tool_error.patch_marker file (hunk_idx + 1) declared expected got_s
  | File_not_found path ->
    Printf.sprintf
      "%s File not found: '%s'. \
       Check the path in your --- header matches an existing file."
      Tool_error.patch_marker path
  | File_already_exists path ->
    Printf.sprintf
      "%s File already exists: '%s'. \
       Cannot create a new file that already exists. \
       Use a modification patch (--- a/path) instead."
      Tool_error.patch_marker path

let metadata_code_of_error = function
  | Context_mismatch _ -> "patch_context_mismatch"
  | File_not_found _   -> "patch_file_not_found"
  | File_already_exists _ -> "patch_file_already_exists"

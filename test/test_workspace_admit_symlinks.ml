open Par

let counter = ref 0

let error_to_string (e : Types.error_category) =
  match e with
  | Types.Timeout -> "Timeout"
  | Types.Invalid_input message -> "Invalid_input: " ^ message
  | Types.External_failure message -> "External_failure: " ^ message
  | Types.Rate_limited -> "Rate_limited"
  | Types.Permission_denied message -> "Permission_denied: " ^ message
  | Types.Internal message -> "Internal: " ^ message
  | Types.Quota_exceeded _ -> "Quota_exceeded"
  | Types.Embedding_unsupported -> "Embedding_unsupported"
  | Types.Cancelled _ -> "Cancelled"

let rec remove_tree path =
  match Unix.lstat path with
  | { Unix.st_kind = Unix.S_DIR; _ } ->
    Array.iter (fun name -> remove_tree (Filename.concat path name))
      (Sys.readdir path);
    Unix.rmdir path
  | _ -> Unix.unlink path
  | exception Unix.Unix_error _ -> ()

let with_sandbox f =
  incr counter;
  let stamp =
    Printf.sprintf "%.0f" (Unix.gettimeofday () *. 1_000_000.)
  in
  let temp_parent =
    if Sys.os_type = "Win32" then Filename.get_temp_dir_name () else "/tmp"
  in
  let base =
    Filename.concat temp_parent
      (Printf.sprintf "par_ws_symlink_%d_%d_%s"
         (Unix.getpid ()) !counter stamp)
  in
  Unix.mkdir base 0o755;
  let root = Filename.concat base "root" in
  let outside = Filename.concat base "outside" in
  let second = Filename.concat base "second" in
  Unix.mkdir root 0o755;
  Unix.mkdir outside 0o755;
  Unix.mkdir second 0o755;
  Fun.protect ~finally:(fun () -> remove_tree base) (fun () ->
    f ~root ~outside ~second)

let make_workspace path =
  match Workspace.of_dir path with
  | Ok workspace -> workspace
  | Error error ->
    Alcotest.failf "Workspace.of_dir %s: %s" path (error_to_string error)

let expect_rejected path result =
  match result with
  | Error (Types.Invalid_input _) -> ()
  | Error (Types.Permission_denied _) -> ()
  | Error error ->
    Alcotest.failf "expected rejection for %s, got %s"
      path (error_to_string error)
  | Ok admitted ->
    Alcotest.failf "expected rejection for %s, got Ok %s"
      path (Workspace.to_string admitted)

let expect_admitted_substring path expected result =
  match result with
  | Ok admitted ->
    let actual = Workspace.to_string admitted in
    Alcotest.(check bool)
      (Printf.sprintf "%s resolves through %s (got %s)" path expected actual)
      true (String.ends_with ~suffix:expected actual)
  | Error error ->
    Alcotest.failf "expected admission for %s, got %s"
      path (error_to_string error)

let test_relative_directory_symlink_escape () =
  with_sandbox @@ fun ~root ~outside:_ ~second:_ ->
  Unix.symlink ~to_dir:true "../outside" (Filename.concat root "out");
  let workspace = make_workspace root in
  expect_rejected "out/new.txt"
    (Workspace.admit workspace "out/new.txt");
  expect_rejected "out/deep/new.txt"
    (Workspace.admit workspace "out/deep/new.txt")

let test_existing_absolute_file_symlink_escape () =
  with_sandbox @@ fun ~root ~outside ~second:_ ->
  let target = Filename.concat outside "leak.txt" in
  let oc = open_out_bin target in
  close_out oc;
  Unix.symlink ~to_dir:false target (Filename.concat root "leak");
  let workspace = make_workspace root in
  expect_rejected "leak" (Workspace.admit workspace "leak")

let test_dangling_relative_symlink_escape () =
  with_sandbox @@ fun ~root ~outside:_ ~second:_ ->
  Unix.symlink ~to_dir:false "../outside/new.txt"
    (Filename.concat root "dangling");
  let workspace = make_workspace root in
  expect_rejected "dangling" (Workspace.admit workspace "dangling")

let test_internal_relative_symlink_is_admitted () =
  with_sandbox @@ fun ~root ~outside:_ ~second:_ ->
  let sub = Filename.concat root "sub" in
  Unix.mkdir sub 0o755;
  Unix.symlink ~to_dir:true "sub" (Filename.concat root "alias");
  let workspace = make_workspace root in
  expect_admitted_substring "alias/new.txt" "sub/new.txt"
    (Workspace.admit workspace "alias/new.txt")

let test_symlink_to_secondary_root_is_admitted () =
  with_sandbox @@ fun ~root ~outside:_ ~second ->
  Unix.symlink ~to_dir:true second (Filename.concat root "shared");
  let workspace =
    match Workspace.of_dirs [root; second] with
    | Ok workspace -> workspace
    | Error error ->
      Alcotest.failf "Workspace.of_dirs: %s" (error_to_string error)
  in
  expect_admitted_substring "shared/new.txt" "second/new.txt"
    (Workspace.admit workspace "shared/new.txt")

let test_symlink_loop_fails_closed () =
  with_sandbox @@ fun ~root ~outside:_ ~second:_ ->
  Unix.symlink ~to_dir:true "loop-b" (Filename.concat root "loop-a");
  Unix.symlink ~to_dir:true "loop-a" (Filename.concat root "loop-b");
  let workspace = make_workspace root in
  expect_rejected "loop-a/file" (Workspace.admit workspace "loop-a/file")

let test_nonexistent_leaf_inside_root () =
  with_sandbox @@ fun ~root ~outside:_ ~second:_ ->
  let workspace = make_workspace root in
  expect_admitted_substring "missing/deep/file.txt" "missing/deep/file.txt"
    (Workspace.admit workspace "missing/deep/file.txt")

let () =
  Alcotest.run "workspace admit symlinks" [
    "symlink containment", [
      Alcotest.test_case "relative directory symlink escape" `Quick
        test_relative_directory_symlink_escape;
      Alcotest.test_case "existing absolute file symlink escape" `Quick
        test_existing_absolute_file_symlink_escape;
      Alcotest.test_case "dangling relative symlink escape" `Quick
        test_dangling_relative_symlink_escape;
      Alcotest.test_case "internal relative symlink" `Quick
        test_internal_relative_symlink_is_admitted;
      Alcotest.test_case "symlink into secondary root" `Quick
        test_symlink_to_secondary_root_is_admitted;
      Alcotest.test_case "symlink loop fails closed" `Quick
        test_symlink_loop_fails_closed;
      Alcotest.test_case "nonexistent leaf inside root" `Quick
        test_nonexistent_leaf_inside_root;
    ];
  ]

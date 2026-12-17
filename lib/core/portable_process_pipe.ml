(* Eio 1.7's Windows [Eio.Process.pipe] calls [Unix.set_nonblock] on anonymous
   pipes. OCaml's Windows Unix module only supports that on sockets, so spawn
   fails with ENOTSOCK before the child starts. The Eio Windows scheduler can
   already wait on pipe handles; we only need to avoid the non-blocking flag
   and perform I/O after an Eio readiness wait. *)

type source = [Eio.Flow.source_ty | Eio.Resource.close_ty] Eio.Resource.t
type sink = [Eio.Flow.sink_ty | Eio.Resource.close_ty] Eio.Resource.t

external create_win32_pipe :
  int -> Unix.file_descr * Unix.file_descr = "par_win32_create_pipe"

module Pipe_flow = struct
  type t = Eio_unix.Fd.t

  let with_fd op t f = Eio_unix.Fd.use_exn op t f

  let await_readable t =
    with_fd "await_readable" t Eio_unix.await_readable

  let await_writable t =
    with_fd "await_writable" t Eio_unix.await_writable

  let fd t = t
  let close = Eio_unix.Fd.close

  let single_read t buf =
    let len = Cstruct.length buf in
    if len = 0 then 0
    else begin
      let bytes = Bytes.create len in
      let rec read () =
        await_readable t;
        try with_fd "read" t (fun fd -> Unix.read fd bytes 0 len)
        with
        | Unix.Unix_error (Unix.EINTR, _, _) -> read ()
        | Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK), _, _) ->
          read ()
      in
      let got = read () in
      if got = 0 then raise End_of_file;
      Cstruct.blit_from_bytes bytes 0 buf 0 got;
      got
    end

  let write_all t bytes off len =
    if Sys.os_type = "Win32" then
      (* Windows anonymous pipes do not support [Unix.set_nonblock]. A large
         WriteFile would otherwise block the only Eio thread and prevent the
         consumer fiber from draining the pipe. *)
      let rec write_in_thread off =
        if off < len then
          let n =
            Eio_unix.run_in_systhread ~label:"win32-pipe-write"
              (fun () ->
                 with_fd "write" t
                   (fun fd -> Unix.write fd bytes off (len - off)))
          in
          if n <= 0 then
            failwith "portable_process_pipe: write returned 0"
          else write_in_thread (off + n)
      in
      write_in_thread off
    else
      let rec loop off =
        if off < len then begin
          await_writable t;
          match
            try
              Ok
                (with_fd "write" t
                   (fun fd -> Unix.write fd bytes off (len - off)))
            with
            | Unix.Unix_error (Unix.EINTR, _, _) -> Error ()
            | Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK), _, _) ->
              Error ()
          with
          | Ok n when n > 0 -> loop (off + n)
          | Ok _ -> failwith "portable_process_pipe: write returned 0"
          | Error () -> loop off
        end
      in
      loop off

  let single_write t bufs =
    List.iter
      (fun buf ->
         let bytes = Cstruct.to_bytes buf in
         write_all t bytes 0 (Bytes.length bytes))
      bufs;
    Cstruct.lenv bufs

  let copy t ~src =
    Eio.Flow.Pi.simple_copy ~single_write t ~src

  let read_methods = []

  let read_into t ~file_offset bufs =
    let total = Cstruct.lenv bufs in
    if total = 0 then 0
    else begin
      let bytes = Bytes.create total in
      let got =
        with_fd "pread" t (fun fd ->
          ignore
            (Unix.LargeFile.lseek fd
               (Optint.Int63.to_int64 file_offset) Unix.SEEK_SET);
          Unix.read fd bytes 0 total)
      in
      let rec copy_at off = function
        | [] -> ()
        | buf :: rest when off < got ->
          let n = min (Cstruct.length buf) (got - off) in
          Cstruct.blit_from_bytes bytes off buf 0 n;
          copy_at (off + n) rest
        | _ -> ()
      in
      copy_at 0 bufs;
      got
    end

  let pread t ~file_offset bufs = read_into t ~file_offset bufs

  let pwrite t ~file_offset bufs =
    with_fd "pwrite" t (fun fd ->
      ignore
        (Unix.LargeFile.lseek fd
           (Optint.Int63.to_int64 file_offset) Unix.SEEK_SET);
      List.fold_left
        (fun total buf ->
           let bytes = Cstruct.to_bytes buf in
           total + Unix.write fd bytes 0 (Bytes.length bytes))
        0 bufs)

  let stat t =
    with_fd "fstat" t (fun fd ->
      let st = Unix.LargeFile.fstat fd in
      let kind : Eio.File.Stat.kind =
        match st.st_kind with
        | Unix.S_REG -> `Regular_file
        | Unix.S_DIR -> `Directory
        | Unix.S_CHR -> `Character_special
        | Unix.S_BLK -> `Block_device
        | Unix.S_LNK -> `Symbolic_link
        | Unix.S_FIFO -> `Fifo
        | Unix.S_SOCK -> `Socket
      in
      Eio.File.Stat.{
        dev = Int64.of_int st.st_dev;
        ino = Int64.of_int st.st_ino;
        kind;
        perm = st.st_perm;
        nlink = Int64.of_int st.st_nlink;
        uid = Int64.of_int st.st_uid;
        gid = Int64.of_int st.st_gid;
        rdev = Int64.of_int st.st_rdev;
        size = Optint.Int63.of_int64 st.st_size;
        blksize = 0L;
        blocks = 0L;
        atime = st.st_atime;
        mtime = st.st_mtime;
        ctime = st.st_ctime;
      })

  let seek t offset cmd =
    with_fd "lseek" t (fun fd ->
      let cmd =
        match cmd with
        | `Set -> Unix.SEEK_SET
        | `Cur -> Unix.SEEK_CUR
        | `End -> Unix.SEEK_END
      in
      Unix.LargeFile.lseek fd (Optint.Int63.to_int64 offset) cmd
      |> Optint.Int63.of_int64)

  let sync t =
    with_fd "fsync" t Unix.fsync

  let truncate t len =
    with_fd "ftruncate" t (fun fd ->
      Unix.LargeFile.ftruncate fd (Optint.Int63.to_int64 len))
end

let handler = Eio_unix.Pi.file_handler (module Pipe_flow)

let create ~sw =
  let read_fd, write_fd =
    if Sys.os_type = "Win32" then
      create_win32_pipe (4 * 1024 * 1024)
    else
      Unix.pipe ~cloexec:true ()
  in
  if Sys.os_type <> "Win32" then begin
    Unix.set_nonblock read_fd;
    Unix.set_nonblock write_fd
  end;
  let make fd =
    let wrapped =
      Eio_unix.Fd.of_unix ~sw ~blocking:false ~close_unix:true fd
    in
    Eio.Resource.T (wrapped, handler)
  in
  let read_end = make read_fd in
  let write_end = make write_fd in
  (match Eio_unix.Resource.fd_opt read_end with
   | Some _ -> ()
   | None -> failwith "portable_process_pipe: read end has no Unix fd");
  (match Eio_unix.Resource.fd_opt write_end with
   | Some _ -> ()
   | None -> failwith "portable_process_pipe: write end has no Unix fd");
  ((read_end :> source), (write_end :> sink))

let pipe ~sw _process_mgr = create ~sw

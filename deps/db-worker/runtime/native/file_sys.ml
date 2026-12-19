let wrap f =
  try Db_worker_effect.pure (f ()) with exn -> Db_worker_effect.error exn

let read_text path =
  wrap (fun () ->
      let ic = open_in_bin path in
      let n = in_channel_length ic in
      let s = really_input_string ic n in
      close_in ic;
      s)

let read_binary = read_text

let write_text path contents =
  wrap (fun () ->
      let oc = open_out_bin path in
      output_string oc contents;
      close_out oc)

let write_binary = write_text

let exists path = wrap (fun () -> Sys.file_exists path)

let rec ensure_dir path =
  if path <> "" && path <> "/" && not (Sys.file_exists path) then begin
    ensure_dir (Filename.dirname path);
    try Unix.mkdir path 0o755 with
    | Unix.Unix_error (Unix.EEXIST, _, _) when Sys.is_directory path -> ()
  end else if path <> "" && not (Sys.is_directory path) then
    raise (Sys_error (path ^ ": not a directory"))

let mkdir_p path =
  wrap (fun () -> ensure_dir path)

let readdir path = wrap (fun () -> Array.to_list (Sys.readdir path))

let remove path =
  wrap (fun () ->
      let rec rm path =
        match Unix.lstat path with
        | { st_kind = Unix.S_DIR; _ } ->
            Array.iter (fun f -> rm (Filename.concat path f)) (Sys.readdir path);
            Unix.rmdir path
        | _ -> Sys.remove path
        | exception Unix.Unix_error (Unix.ENOENT, _, _) -> ()
      in
      rm path)

let write_text_atomic path contents =
  wrap (fun () ->
      (* cljs write-text-atomic!: ensure-dir + .<base>.tmp-<uuid> + rename *)
      let dir = Filename.dirname path in
      let tmp =
        Filename.concat dir
          ("." ^ Filename.basename path ^ ".tmp-" ^ Uuid_gen.uuid ())
      in
      ensure_dir dir;
      Fun.protect ~finally:(fun () ->
          try Sys.remove tmp with Sys_error _ -> ()) (fun () ->
          let oc = open_out_bin tmp in
          Fun.protect ~finally:(fun () -> close_out_noerr oc) (fun () ->
              output_string oc contents;
              close_out oc);
          Unix.rename tmp path))

type file_stat = {
  mtime_ms : Time.epoch_ms option;
  birthtime_ms : Time.epoch_ms option;
}

external birthtime : string -> float option = "logseq_file_birthtime"

let stat path =
  wrap (fun () ->
    try
      let metadata = Unix.stat path in
      let epoch seconds = Time.epoch_ms (Int64.of_float (seconds *. 1000.)) in
      Some { mtime_ms = Some (epoch metadata.Unix.st_mtime)
           ; birthtime_ms = Option.map epoch (birthtime path) }
    with Unix.Unix_error ((Unix.ENOENT | Unix.ENOTDIR), _, _) -> None)

let append_text path contents =
  wrap (fun () ->
      let oc =
        open_out_gen [ Open_wronly; Open_append; Open_creat; Open_text ] 0o644 path
      in
      output_string oc contents;
      close_out oc)

let write_file_exclusive path contents =
  wrap (fun () ->
      let oc =
        open_out_gen [ Open_wronly; Open_creat; Open_excl; Open_text ] 0o644 path
      in
      output_string oc contents;
      close_out oc)

let rename src dst =
  wrap (fun () ->
      let start = Time.monotonic_now () in
      let rec replace () =
        try Unix.rename src dst with
        | Unix.Unix_error (Unix.EACCES, _, _)
          when Sys.win32
               && Time.diff_monotonic_ms start (Time.monotonic_now ()) < 250. ->
            (* Windows can deny replacement while another process reads the
               destination. Give that reader time to close its handle. *)
            Unix.sleepf 0.01;
            replace ()
      in
      replace ())
let is_directory path = wrap (fun () -> Sys.is_directory path)
let is_file path =
  wrap (fun () -> (Unix.stat path).Unix.st_kind = Unix.S_REG)

let copy_file src dst =
  wrap (fun () ->
      let ic = open_in_bin src in
      let oc = open_out_bin dst in
      let buf = Bytes.create 65536 in
      let rec loop () =
        match input ic buf 0 65536 with
        | 0 -> ()
        | n ->
          output oc buf 0 n;
          loop ()
      in
      loop ();
      close_in ic;
      close_out oc)

let symlink ~target ~link = wrap (fun () -> Unix.symlink target link)

let check_read_write path =
  wrap (fun () -> Unix.access path [ Unix.R_OK; Unix.W_OK ])

let realpath path = wrap (fun () -> Unix.realpath path)

let is_symbolic_link path =
  wrap (fun () -> (Unix.lstat path).Unix.st_kind = Unix.S_LNK)

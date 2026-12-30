(* Shared by the native UI and the desktop WebView command handlers. *)
let occupied dir =
  match Sys.readdir dir with
  | files -> Array.exists ((<>) "log") files
  | exception Sys_error _ when not (Sys.file_exists dir) -> false

(* lifecycle createGraph can leave its just-created directory behind when
   worker startup then fails. Remove it only while it is still a tree of
   empty directories; any file (database, asset, or even a log file) makes
   cleanup conservative so a concurrently claimed target is preserved. *)
let remove_unoccupied dir =
  let rec empty_tree path =
    match (Unix.lstat path).Unix.st_kind with
    | Unix.S_DIR ->
        Array.for_all
          (fun entry -> empty_tree (Filename.concat path entry))
          (Sys.readdir path)
    | _ -> false
  in
  let rec remove_dirs path =
    Array.iter
      (fun entry -> remove_dirs (Filename.concat path entry))
      (Sys.readdir path);
    Unix.rmdir path
  in
  try
    if Sys.file_exists dir && empty_tree dir then remove_dirs dir
  with Unix.Unix_error _ | Sys_error _ -> ()

let backup_files dir =
  let rec collect rel =
    let full = if rel = "" then dir else Filename.concat dir rel in
    let names = Sys.readdir full in
    Array.sort String.compare names;
    Array.to_list names |> List.concat_map (fun name ->
        let child_rel = if rel = "" then name else rel ^ "/" ^ name in
        let path = Filename.concat full name in
        match (Unix.lstat path).Unix.st_kind with
        | Unix.S_REG ->
            if String.starts_with ~prefix:"." name
               && (String.ends_with ~suffix:".repair-copying" name
                   || String.ends_with ~suffix:".repair-complete" name)
            then []
            else ["assets/" ^ child_rel, path]
        | Unix.S_DIR -> collect child_rel
        | _ -> [])
  in
  match Unix.lstat dir with
  | { Unix.st_kind = Unix.S_DIR; _ } -> collect ""
  | _ -> failwith "Graph assets path is not a directory"
  | exception Unix.Unix_error (Unix.ENOENT, _, _) -> []

let backup dir =
  backup_files dir |> List.map (fun (name, path) ->
    name, In_channel.with_open_bin path In_channel.input_all)

let components path =
  let parts = String.split_on_char '/' path in
  if List.exists (fun part ->
      part = "" || part = "." || part = ".."
      || String.exists (function '\\' | '\000' -> true | ':' -> Sys.win32 | _ -> false) part)
      parts then invalid_arg "Invalid graph asset path";
  parts

let read dir path =
  let rec walk dir parts =
    if (Unix.lstat dir).Unix.st_kind <> Unix.S_DIR then failwith "Invalid graph asset directory";
    match parts with
    | [] -> invalid_arg "Missing graph asset filename"
    | [name] ->
        let file = Filename.concat dir name in
        if (Unix.lstat file).Unix.st_kind <> Unix.S_REG then failwith "Invalid graph asset file";
        In_channel.with_open_bin file In_channel.input_all
    | name :: rest -> walk (Filename.concat dir name) rest
  in
  walk dir (components path)

let ensure_directory dir =
  match Unix.lstat dir with
  | { Unix.st_kind = Unix.S_DIR; _ } -> ()
  | _ -> failwith "Invalid graph asset directory"
  | exception Unix.Unix_error (Unix.ENOENT, _, _) -> Unix.mkdir dir 0o755

let copying_marker_path target =
  Filename.concat (Filename.dirname target)
    ("." ^ Filename.basename target ^ ".repair-copying")

let complete_marker_path target =
  Filename.concat (Filename.dirname target)
    ("." ^ Filename.basename target ^ ".repair-complete")

let write_marker path =
  Out_channel.with_open_gen [Open_wronly; Open_creat; Open_excl; Open_binary]
    0o600 path (fun output ->
      flush output;
      Unix.fsync (Unix.descr_of_out_channel output))

let remove_file_if_exists path =
  try Sys.remove path with Sys_error _ -> ()

let input_prefix input buffer length =
  let rec loop offset =
    if offset >= length then offset
    else
      let count = In_channel.input input buffer offset (length - offset) in
      if count = 0 then offset else loop (offset + count)
  in
  loop 0

let bytes_equal_prefix left right length =
  let rec loop index =
    index >= length
    || (Bytes.unsafe_get left index = Bytes.unsafe_get right index && loop (index + 1))
  in
  loop 0

(* A copying marker alone is not enough ownership evidence: after a crash a
   user may independently restore or edit the final path. Only a strict prefix
   of the staged payload can be the interrupted copy, so only that shape is
   recoverable. A completion marker means publication finished; after that,
   mismatched bytes are an independent local edit and must remain untouched. *)
let file_is_staged_prefix path staged =
  let left = open_in_bin path in
  let right = open_in_bin staged in
  Fun.protect
    ~finally:(fun () ->
      close_in_noerr left;
      close_in_noerr right)
    (fun () ->
       let length = 64 * 1024 in
       let left_buffer = Bytes.create length in
       let right_buffer = Bytes.create length in
       let rec loop () =
         let left_count = input_prefix left left_buffer length in
         if left_count = 0 then true
         else
           let right_count = input_prefix right right_buffer left_count in
           right_count = left_count
           && bytes_equal_prefix left_buffer right_buffer left_count
           && loop ()
       in
       loop ())

let remove_repair_markers target =
  remove_file_if_exists (copying_marker_path target);
  remove_file_if_exists (complete_marker_path target)

let recover_interrupted_copy staged target matches =
  let copying = copying_marker_path target in
  let complete = complete_marker_path target in
  if not (Sys.file_exists target) then begin
    remove_repair_markers target;
    `Proceed
  end
  else if Sys.file_exists complete then begin
    let result = matches () in
    remove_repair_markers target;
    `Finished result
  end
  else if Sys.file_exists copying then begin
    if matches () then begin
      remove_repair_markers target;
      `Finished true
    end
    else if file_is_staged_prefix target staged then begin
      remove_file_if_exists target;
      remove_file_if_exists copying;
      `Proceed
    end
    else begin
      remove_repair_markers target;
      `Finished false
    end
  end
  else `Proceed

let copy_staged_asset staged target =
  let input = open_in_bin staged in
  match Unix.openfile target [Unix.O_WRONLY; Unix.O_CREAT; Unix.O_EXCL; Unix.O_CLOEXEC] 0o644 with
  | exception error ->
      close_in_noerr input;
      raise error
  | fd ->
      let output = Unix.out_channel_of_descr fd in
      (try
         let buffer = Bytes.create (64 * 1024) in
         let rec copy () =
           let count = In_channel.input input buffer 0 (Bytes.length buffer) in
           if count > 0 then (
             Out_channel.output output buffer 0 count;
             copy ())
         in
         copy ();
         flush output;
         Unix.fsync (Unix.descr_of_out_channel output);
         close_out output;
         close_in input
       with error ->
         close_out_noerr output;
         close_in_noerr input;
         (try Sys.remove target with Sys_error _ -> ());
         raise error)

(* Some graph volumes, notably exFAT, do not support hard links. The fallback
   creates the destination exclusively so a concurrently appearing local file
   is still never overwritten. *)
let publish_staged_repair staged target matches =
  match recover_interrupted_copy staged target matches with
  | `Finished result -> result
  | `Proceed ->
      try Unix.link staged target; true with
       | Unix.Unix_error (Unix.EEXIST, _, _) -> matches ()
       | Unix.Unix_error (error, _, _) when error = Unix.EPERM || error = Unix.ENOSYS ->
           write_marker (copying_marker_path target);
           (match copy_staged_asset staged target with
            | () ->
                write_marker (complete_marker_path target);
                remove_file_if_exists (copying_marker_path target);
                remove_file_if_exists (complete_marker_path target);
                true
            | exception Unix.Unix_error (Unix.EEXIST, _, _) ->
                remove_file_if_exists (copying_marker_path target);
                matches ())

let repair dir name payload =
  (match components name with
   | [_] -> ()
   | _ -> invalid_arg "Expected an asset filename");
  ensure_directory dir;
  let matches () = read dir name = payload in
  let target = Filename.concat dir name in
  let state =
    try
      if matches () then `Matches else `Different
    with Unix.Unix_error (Unix.ENOENT, _, _) -> `Missing
  in
  match state with
  | `Matches ->
      remove_repair_markers target;
      true
  | `Different when not (Sys.file_exists (copying_marker_path target)
                         || Sys.file_exists (complete_marker_path target)) ->
      false
  | `Different | `Missing ->
      let staged, output = Filename.open_temp_file ~temp_dir:dir ~mode:[Open_binary] ".asset-" ".tmp" in
      Fun.protect ~finally:(fun () -> close_out_noerr output; Sys.remove staged) (fun () ->
        output_string output payload;
        close_out output;
        publish_staged_repair staged target matches)

let restore dir path payload =
  let rec write dir = function
    | [] -> invalid_arg "Missing graph asset filename"
    | [name] ->
        ensure_directory dir;
        Out_channel.with_open_gen [Open_wronly; Open_creat; Open_excl; Open_binary]
          0o644 (Filename.concat dir name) (fun output -> output_string output payload)
    | name :: rest ->
        ensure_directory dir;
        write (Filename.concat dir name) rest
  in
  write dir (components path)

(* Probe names on the actual destination volume. Case folding and Unicode
   equivalence vary by volume, even on the same operating system. Empty
   directories stand in for files so no asset payloads need to be copied. *)
let validate_paths root paths =
  if paths <> [] then begin
    let probe = Filename.temp_dir ~temp_dir:root ".asset-names-" "" in
    let created = ref [probe] and dirs = Hashtbl.create 32 in
    let rec check dir = function
      | [] -> ()
      | part :: rest ->
          let path = Filename.concat dir part in
          if rest = [] || not (Hashtbl.mem dirs path) then (
            Unix.mkdir path 0o700;
            created := path :: !created;
            if rest <> [] then Hashtbl.add dirs path ());
          check path rest
    in
    Fun.protect ~finally:(fun () -> List.iter Unix.rmdir !created) (fun () ->
        List.iter (fun path -> check probe (components path)) paths)
  end

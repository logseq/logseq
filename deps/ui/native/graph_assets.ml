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
            ["assets/" ^ child_rel, path]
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

type entry = { name : string; ctime_ms : float }

let entries dir =
  backup_files dir |> List.filter_map (fun (name, path) ->
    match String.length name > 7 with
    | false -> None
    | true ->
        let relative = String.sub name 7 (String.length name - 7) in
        (try Some { name = relative; ctime_ms = (Unix.stat path).Unix.st_ctime *. 1000. }
         with Unix.Unix_error _ -> None))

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

let delete dir path =
  let rec walk dir parts =
    if (Unix.lstat dir).Unix.st_kind <> Unix.S_DIR then failwith "Invalid graph asset directory";
    match parts with
    | [] -> invalid_arg "Missing graph asset filename"
    | [name] ->
        let file = Filename.concat dir name in
        if (Unix.lstat file).Unix.st_kind <> Unix.S_REG then failwith "Invalid graph asset file";
        Sys.remove file
    | name :: rest -> walk (Filename.concat dir name) rest
  in
  walk dir (components path)

let restore dir path payload =
  (* Restore only into real directories and never replace an existing file. *)
  let ensure_directory dir =
    match Unix.lstat dir with
    | { Unix.st_kind = Unix.S_DIR; _ } -> ()
    | _ -> failwith "Invalid graph asset directory"
    | exception Unix.Unix_error (Unix.ENOENT, _, _) -> Unix.mkdir dir 0o755
  in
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

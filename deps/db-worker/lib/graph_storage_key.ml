(* Before the UTF-8 encoder, Node applied %02X to individual UTF-16
   units. This is a probe for existing storage only, never a write path. *)
let legacy_key name =
  let b = Buffer.create (String.length name) in
  Array.iter (fun unit ->
      if unit < 128 then
        Buffer.add_string b (Uri_codec.encode_component (String.make 1 (Char.chr unit)))
      else Printf.bprintf b "%%%02X" unit)
    (Unicode.utf16_units name);
  Graph_dir.str_replace_all (Buffer.contents b) "%20" " "
  |> fun s -> Graph_dir.str_replace_all s "~" "%7E"
  |> fun s -> Graph_dir.str_replace_all s "%" "~"

(* A literal space followed by hex can also come from a %20xx unit.
   Likewise ~25A can mean a percent followed by A, or U+025A. *)
let ambiguous key =
  let hex i =
    i < String.length key &&
    match key.[i] with '0' .. '9' | 'A' .. 'F' -> true | _ -> false
  in
  let rec loop i =
    i < String.length key &&
    (match key.[i] with
     | ' ' when hex (i + 1) -> true
     | '~' when i + 2 < String.length key ->
         key.[i + 1] >= '8' || hex (i + 3) || loop (i + 3)
     | _ -> loop (i + 1))
  in
  loop 0

let marker = ".logseq-utf8-key"

(* Admission replaces the previous registration. For a plain directory
   predating the marker, check that the last worker actually published a
   port for this graph and closed after the database was last written. *)
let previous_owner (storage : Graph_lifecycle.storage) key =
  let open Db_worker_effect in
  let open Infix in
  let dir = Filename.concat storage.lifecycle_dir key in
  let db = Filename.concat (Filename.concat storage.graphs_dir key) "db.sqlite" in
  let regular path =
    File_sys.exists path >>= fun exists ->
    if not exists then pure false else
    File_sys.is_symbolic_link path >>= fun link ->
    if link then pure false else File_sys.is_file path
  in
  let read path =
    regular path >>= fun ok ->
    if ok then map Json.parse (File_sys.read_text path) else pure Wire.Nil
  in
  let has obj field value = Wire.get field obj = Some (Wire.String value) in
  let positive obj field =
    match Option.bind (Wire.get field obj) Wire.as_int with
    | Some n -> n > 0
    | None -> false
  in
  let closed worker generation ticket =
    let path = Filename.concat dir ("runtime-" ^ ticket ^ ".json") in
    read path >>= fun runtime ->
    let same field =
      match Wire.get field worker with
      | Some value -> Wire.get field runtime = Some value
      | None -> false
    in
    if not (has runtime "phase" "closed" && positive runtime "port"
            && has runtime "repo" key && has runtime "generation" generation
            && has runtime "graphsDir" storage.graphs_dir
            && has runtime "lifecycleDir" storage.lifecycle_dir
            && has runtime "ownership-protocol" "sqlite-v1"
            && List.for_all same ["ticket"; "generation"; "repo"; "graphsDir";
                                  "lifecycleDir"; "root"; "pid"; "owner"; "ownership-protocol"])
    then pure false else
    regular db >>= fun ok ->
    if not ok then pure false else
    File_sys.stat db >>= fun db_stat ->
    File_sys.stat path >>= fun runtime_stat ->
    pure (match db_stat, runtime_stat with
      | Some {mtime_ms = Some modified; _}, Some {mtime_ms = Some stopped; _} ->
          Time.compare_epoch_ms modified stopped <= 0
      | _ -> false)
  in
  File_sys.is_symbolic_link dir >>= fun link ->
  if link then pure false else
  read (Filename.concat dir "state.json") >>= fun state ->
  match Wire.get "generation" state, Wire.get "workers" state with
  | Some (Wire.String generation), Some (Wire.Array [worker])
    when has state "phase" "available" && Common_util.uuid_string generation ->
      (match Wire.get "ticket" worker with
       | Some (Wire.String ticket) when Common_util.uuid_string ticket ->
           closed worker generation ticket
       | _ -> pure false)
  | _ -> pure false

type access =
  | Admission of Graph_lifecycle.storage
  | Local of { graphs_dir : string; create : bool }

let check ~repo access =
  let graphs_dir = match access with
    | Admission storage -> storage.graphs_dir
    | Local local -> local.graphs_dir
  in
  let open Db_worker_effect in
  let open Infix in
  let refuse dir =
    error (Failure ("Ambiguous graph storage at " ^ dir
                    ^ ". Verify the original graph and restore from a verified copy."))
  in
  let inspect key ~canonical =
    let dir = Filename.concat graphs_dir key in
    File_sys.exists dir >>= fun exists ->
    if not exists then pure ()
    else
      File_sys.is_symbolic_link dir >>= fun link ->
      if link then refuse dir else
      File_sys.readdir dir >>= fun files ->
      let path = Filename.concat dir marker in
      if List.mem marker files then
        File_sys.is_symbolic_link path >>= fun link ->
        if link then refuse dir else
        File_sys.read_text path >>= fun owner ->
        if owner = key then pure () else refuse dir
      else if List.exists ((<>) "log") files then
        (match access with
         | Admission storage when canonical && not (String.contains key '~') ->
             let ctx = Graph_lifecycle.context ~storage ~repo in
             let lock = Graph_lifecycle.acquire_ownership ctx in
             finally
               (previous_owner storage key >>= fun verified ->
                if verified then File_sys.write_file_exclusive path key else refuse dir)
               (fun () -> Graph_lifecycle.release lock; pure ())
         | _ -> refuse dir)
      else match access with
        | Local {create = true; _} when canonical -> File_sys.write_file_exclusive path key
        | _ -> pure ()
  in
  match Graph_dir.repo_to_graph_dir_key repo with
  | None | Some ("." | "..") -> error (Invalid_argument "Invalid graph directory")
  | Some name ->
      let key = Graph_dir.encode_graph_dir_name name in
      let old = legacy_key name in
      (if old = key || String.length old > 255 then pure ()
       else inspect old ~canonical:false) >>= fun () ->
      if ambiguous key then inspect key ~canonical:true else pure ()

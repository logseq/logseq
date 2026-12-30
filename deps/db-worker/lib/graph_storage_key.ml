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

type access = Admission | Open | Create

let check ~graphs_dir ~repo access =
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
        (* Only admission can verify the last worker under the lifecycle lease. *)
        if access = Admission && canonical && not (String.contains key '~')
           && List.mem "db.sqlite" files then pure ()
        else refuse dir
      else if canonical && access = Create then File_sys.write_file_exclusive path key
      else pure ()
  in
  match Graph_dir.repo_to_graph_dir_key repo with
  | None | Some ("." | "..") -> error (Invalid_argument "Invalid graph directory")
  | Some name ->
      let key = Graph_dir.encode_graph_dir_name name in
      let old = legacy_key name in
      (if old = key || String.length old > 255 then pure ()
       else inspect old ~canonical:false) >>= fun () ->
      if ambiguous key then inspect key ~canonical:true else pure ()

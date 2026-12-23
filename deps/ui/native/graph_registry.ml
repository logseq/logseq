(* Electron also reads this file when resolving graph links. Local copies
   can share a sync UUID, but have distinct local graph identities. *)
let path () = Global_files.dot_path "graphs.edn"

let parse text =
  if String.trim text = "" then []
  else
    match Edn.parse_exact text with
    | Wire.Array entries -> entries
    | _ -> invalid_arg "Expected a vector in graphs.edn"

(* Only the latest outstanding lookup may publish an identity. Deletion
   cancels the lookup even if the worker replies after the unlink. *)
let pending = Hashtbl.create 4

let lookup key value field =
  try
    match Global_files.read (path ()) with
    | None -> None
    | Some text ->
        List.find_map (fun entry ->
          if Wire.map_get_string entry key = Some value
          then Wire.map_get_string entry field
          else None) (parse text)
  with error ->
    Ui_services.log_error ("Failed to read graphs.edn", error);
    None

let remember repo local_id graph_id =
  let entry = Wire.Map
    [ Wire.kw "repo", Wire.String repo
    ; Wire.kw "graph-name", Wire.String (Graphs_ops.short_name repo)
    ; Wire.kw "local-graph-id", Wire.String local_id
    ; Wire.kw "graph-id", Wire.String graph_id
    ; Wire.kw "updated-at", Wire.Int64 (Int64.of_float (Js.Date.now ())) ] in
  let unrelated other =
    List.for_all (fun key -> Wire.get entry key <> Wire.get other key)
      ["repo"; "local-graph-id"; "graph-id"]
  in
  Global_files.update_file (path ()) (fun () -> "[]") (fun text ->
    let remaining = List.filter unrelated (parse text) in
    Edn.to_string (Wire.Array (entry :: remaining)), ())

let drop repo =
  Hashtbl.remove pending repo;
  Global_files.update_file (path ()) (fun () -> "[]") (fun text ->
    let entries = parse text in
    let remaining = List.filter (fun entry ->
      Wire.map_get_string entry "repo" <> Some repo) entries in
    if remaining = entries then text, ()
    else Edn.to_string (Wire.Array remaining), ())

let register ?uuid repo =
  let open Promise_ext in
  let token = ref () in
  Hashtbl.replace pending repo token;
  let finish () =
    match Hashtbl.find_opt pending repo with
    | Some current when current == token -> Hashtbl.remove pending repo; true
    | _ -> false
  in
  let update =
    let* local = Runtime.invoke1 "thread-api/ensure-local-graph-uuid" (Wire.String repo) in
    let* graph = match uuid with
      | Some id -> Js.Promise.resolve (Wire.String id)
      | None -> Runtime.invoke1 "thread-api/get-graph-uuid" (Wire.String repo)
    in
    if finish () then
      Option.iter (fun local_id ->
        remember repo local_id (Option.value (Wire.as_uuid graph) ~default:local_id))
        (Wire.as_uuid local);
    Js.Promise.resolve ()
  in
  ignore (update |> Js.Promise.catch (fun error ->
    ignore (finish ());
    Ui_services.log_error ("Failed to update graphs.edn", error);
    Js.Promise.resolve ()))

let install () =
  Graphs_ops.on_cloud_graph := (fun ~repo ~uuid ->
    Graphs_ops.remember_graph_uuid repo uuid;
    register ~uuid repo);
  Graphs_meta.registry_uuid := (fun repo -> lookup "repo" repo "graph-id");
  Graphs_meta.registry_repo := (fun id -> lookup "graph-id" id "repo");
  Graphs_meta.registry_drop := drop

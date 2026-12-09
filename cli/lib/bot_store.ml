type t = { directory : string }

let graph_directory config repo =
  Filename.concat (Server_runtime.resolve_root_dir config)
    (Filename.concat "graphs" (Graph_dir.graph_dir_name_of_repo repo))

let make config repo name =
  let directory = Filename.concat (graph_directory config repo) ".journal-bots" in
  let directory = Filename.concat directory ("bot-" ^ name) in
  Cli_unix.mkdir_p directory;
  Cli_unix.chmod directory 0o700;
  { directory }

let lock store =
  let path = Filename.concat store.directory "listener.lock" in
  let owner_prefix = "pid-" in
  let rec acquire () =
    match Cli_unix.mkdir_exclusive path 0o700 with
    | Cli_unix.Created ->
        let owner =
          Filename.concat path (owner_prefix ^ string_of_int (Cli_unix.getpid ()))
        in
        Cli_unix.write_text_file owner "";
        fun () ->
          Cli_unix.remove_tree owner;
          Cli_unix.rmdir path
    | Cli_unix.Already_exists ->
        let stale_owner =
          match Cli_unix.readdir path with
          | [| file |] when String.starts_with ~prefix:owner_prefix file ->
              let pid = String.sub file 4 (String.length file - 4) in
              (match int_of_string_opt pid with
              | Some pid when not (Cli_unix.process_running pid) -> Some file
              | _ -> None)
          | _ -> None
        in
        match stale_owner with
        | None -> failwith ("Bot listener already holds " ^ path)
        | Some owner ->
            let stale = Filename.concat store.directory ("stale-" ^ Add.generate_uuid ()) in
            Cli_unix.rename (Filename.concat path owner) stale;
            Cli_unix.rmdir path;
            Cli_unix.remove_tree stale;
            acquire ()
  in
  acquire ()

let filename (key : Bot_session.key) =
  if not (Cli_primitive.is_uuid_string key.root && Cli_primitive.is_uuid_string key.bot_page) then
    invalid_arg "Invalid Journal Bot session UUID";
  key.root ^ ".edn"

let read path = Cli_unix.read_text_file path |> Melange_edn_melange.of_edn_string

let load store (key : Bot_session.key) =
  let filename = filename key in
  let scoped_path = Filename.concat (Filename.concat store.directory key.bot_page) filename in
  let destination =
    if Cli_unix.file_exists scoped_path then scoped_path
    else Filename.concat store.directory filename
  in
  if not (Cli_unix.file_exists destination) then None
  else
    let legacy_path = Filename.concat store.directory (key.root ^ ".inputs.edn") in
    let value = read destination in
    let legacy_inputs =
      if Edn_util.get value "version" = None && Cli_unix.file_exists legacy_path then
        Bot_graph.values (read legacy_path) |> List.map (fun value -> Option.get (Edn_util.as_string value))
      else []
    in
    match Bot_session.decode key ~legacy_inputs value with
    | Ok snapshot -> Some snapshot
    | Error Invalid_snapshot -> failwith ("Invalid Journal Bot state at " ^ destination)

let save store key snapshot =
  let filename = filename key in
  let directory = Filename.concat store.directory key.Bot_session.bot_page in
  Cli_unix.mkdir_p directory;
  let destination = Filename.concat directory filename in
  let temporary = destination ^ ".tmp" in
  let text = Bot_session.encode snapshot |> Melange_edn_melange.to_edn_string in
  Cli_unix.write_text_file temporary text;
  Cli_unix.rename temporary destination

let claimed store (key : Bot_session.key) =
  match load store key with
  | None -> []
  | Some snapshot ->
      let value = Bot_session.encode snapshot in
      match Bot_graph.values (Option.get (Edn_util.get value "phase")) with
      | phase :: _ when Edn_util.as_string phase <> Some "idle" ->
          Option.bind (Edn_util.get value "latest") (fun input ->
            match Edn_util.get_string input "legacy-digest" with
            | Some digest when Option.is_some (Bot_task_input.root_digest digest) ->
                Edn_util.get_string input "outline"
            | _ -> None)
          |> Option.map (fun outline ->
            let children node =
              Option.fold ~none:[] ~some:Bot_graph.values (Edn_util.get node "children")
            in
            let rec collect result node =
              let uuid = Option.get (Edn_util.get_string node "block/uuid") in
              List.fold_left collect ((uuid, node) :: result) (children node)
            in
            match Bot_graph.values (Melange_edn_melange.of_edn_string outline) with
            | [ root ] -> List.fold_left collect [] (children root)
            | _ -> [])
          |> Option.value ~default:[]
      | _ -> []

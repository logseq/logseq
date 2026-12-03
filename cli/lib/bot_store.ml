open Bot_state

type t = { directory : string; authored_directory : string }

let graph_directory config repo =
  Filename.concat (Server_runtime.resolve_root_dir config)
    (Filename.concat "graphs" (Graph_dir.graph_dir_name_of_repo repo))

let make config repo name =
  let directory = Filename.concat (graph_directory config repo) ".journal-bots" in
  let authored_directory = Filename.concat directory "authored" in
  let directory = Filename.concat directory ("bot-" ^ name) in
  List.iter Cli_unix.mkdir_p [ directory; authored_directory ];
  List.iter (fun path -> Cli_unix.chmod path 0o700) [ directory; authored_directory ];
  { directory; authored_directory }

let authored store uuid =
  Cli_unix.file_exists (Filename.concat store.authored_directory uuid)

let remember_authored store uuid =
  Cli_unix.write_text_file (Filename.concat store.authored_directory uuid) ""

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

let str = Edn_util.string
let list values = Edn_util.vector (List.map str values)
let map fields = Edn_util.map (List.map (fun (key, value) -> (Edn_util.keyword key, value)) fields)
let optional encode = function Some value -> encode value | None -> Edn_util.nil
let field value key = Option.get (Edn_util.get value key)
let text value = Option.get (Edn_util.as_string value)
let strings value = Bot_graph.values value |> List.map text
let option decode value = if Edn_util.is_null value then None else Some (decode value)

let encode_reply reply =
  map [ ("conclusion", str reply.conclusion); ("details", list reply.details);
        ("tasks", list reply.tasks) ]

let decode_reply value =
  { conclusion = text (field value "conclusion");
    details = strings (field value "details");
    tasks = strings (field value "tasks") }

let encode_result (result : turn_result) =
  map [ ("session", str result.session); ("reply", optional encode_reply result.reply);
        ("memory", list result.memory); ("memory-revision", str result.memory_revision);
        ("response-id", str result.response_id); ("memory-id", str result.memory_id) ]

let decode_result value =
  { session = text (field value "session"); reply = option decode_reply (field value "reply");
    memory = strings (field value "memory"); memory_revision = text (field value "memory-revision");
    response_id = text (field value "response-id"); memory_id = text (field value "memory-id") }

let encode_phase phase =
  Edn_util.vector
    (match phase with
    | Idle -> [ str "idle" ]
    | Running revision -> [ str "running"; str revision ]
    | Ready (revision, result) -> [ str "ready"; str revision; encode_result result ]
    | Uncertain revision -> [ str "uncertain"; str revision ])

let decode_phase value =
  match Bot_graph.values value with
  | [ label ] when text label = "idle" -> Idle
  | [ label; revision ] when text label = "running" -> Running (text revision)
  | [ label; revision; result ] when text label = "ready" ->
      Ready (text revision, decode_result result)
  | [ label; revision ] when text label = "uncertain" -> Uncertain (text revision)
  | _ -> failwith "Invalid Journal bot state"

let path store uuid = Filename.concat store.directory (uuid ^ ".edn")

module Input_ids = Set.Make (String)

let input_path store uuid =
  Filename.concat store.directory (uuid ^ ".inputs.edn")

let inputs_recorded store uuid = Cli_unix.file_exists (input_path store uuid)

let load_inputs store uuid =
  let path = input_path store uuid in
  if Cli_unix.file_exists path then
    let value = Cli_unix.read_text_file path |> Melange_edn_melange.of_edn_string in
    Some (strings value |> Input_ids.of_list)
  else None

let write_atomic destination text =
  let temporary = destination ^ ".tmp" in
  Cli_unix.write_text_file temporary text;
  Cli_unix.rename temporary destination

let save_inputs store uuid ids =
  let value = list (Input_ids.elements ids) |> Melange_edn_melange.to_edn_string in
  write_atomic (input_path store uuid) value

let load store uuid =
  let path = path store uuid in
  let snapshot =
    if Cli_unix.file_exists path then
      let value = Cli_unix.read_text_file path |> Melange_edn_melange.of_edn_string in
      { session = option text (field value "session");
        processed = option text (field value "processed");
        phase = decode_phase (field value "phase") }
    else empty
  in
  match initial snapshot with
  | Ok state -> state
  | Error Invalid_snapshot -> failwith ("Invalid Journal bot state at " ^ path)

let save store uuid state =
  let snapshot = snapshot state in
  let value =
    map [ ("session", optional str snapshot.session);
          ("processed", optional str snapshot.processed);
          ("phase", encode_phase snapshot.phase) ]
    |> Melange_edn_melange.to_edn_string
  in
  write_atomic (path store uuid) value

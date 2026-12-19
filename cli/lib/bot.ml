type scheduled_command = List_tasks | Create_task | Update_task of string option | Cancel_task of string option

type parsed =
  | Parsed_listen of { name : string option; workspace : string option; agent : string option }
  | Parsed_scheduled of {
      command : scheduled_command;
      name : string option;
      content : string option;
      scheduled : string option;
      repeat : string option;
      no_repeat : bool;
    }

type operation = Listen of string option | Scheduled of Bot_scheduled.action

type action = {
  name : string;
  repo : Cli_primitive.repo;
  command : Command_id.t;
  operation : operation;
}

let command_id = function
  | Parsed_listen _ -> Command_id.Bot_listen
  | Parsed_scheduled { command; _ } ->
      match command with
      | List_tasks -> Command_id.Bot_scheduled_list
      | Create_task -> Command_id.Bot_scheduled_create
      | Update_task _ -> Command_id.Bot_scheduled_update
      | Cancel_task _ -> Command_id.Bot_scheduled_cancel

let validate_name name =
  let valid_name name =
    let letter = function 'a' .. 'z' -> true | _ -> false in
    let valid = function 'a' .. 'z' | '0' .. '9' | '-' | '_' -> true | _ -> false in
    let name = String.lowercase_ascii name in
    String.length name > 0 && String.length name <= 64
    && letter name.[0] && String.for_all valid name
  in
  match name with
  | None -> Error (Error.invalid_options "--bot is required")
  | Some name when not (valid_name name) ->
      Error
        (Error.invalid_options
           "--bot must start with a letter and contain at most 64 letters, digits, hyphens or underscores")
  | Some name -> Ok (String.lowercase_ascii name)

let operation = function
  | Parsed_listen { workspace; agent; _ } ->
      if workspace = Some "" then invalid_arg "--workspace must be a directory";
      if agent <> None && agent <> Some "codex" then invalid_arg "--agent must be codex";
      Listen workspace
  | Parsed_scheduled { command; content; scheduled; repeat; no_repeat; _ } ->
      let open Bot_scheduled in
      let required flag = function
        | Some value -> value
        | None -> invalid_arg ("--" ^ flag ^ " is required")
      in
      let action = match command with
        | List_tasks -> List_tasks
        | Cancel_task uuid -> Cancel (parse_uuid uuid)
        | Create_task ->
            Create (Bot_session.make_schedule ~title:(required "content" content)
              ~scheduled_ms:(parse_time (required "scheduled" scheduled))
              ~repeat:(Option.map parse_repeat repeat))
        | Update_task uuid ->
            let uuid = parse_uuid uuid in
            let repeat = match repeat, no_repeat with
              | Some _, true -> invalid_arg "--repeat and --no-repeat are mutually exclusive"
              | Some text, false -> Set (parse_repeat text)
              | None, true -> Clear
              | None, false -> Keep
            in
            if content = None && scheduled = None && repeat = Keep then
              invalid_arg "Provide --content, --scheduled, --repeat or --no-repeat";
            Update { uuid; title = Option.map Bot_session.schedule_title content;
                     scheduled_ms = Option.map parse_time scheduled; repeat }
      in
      Scheduled action

let validate parsed =
  let name = match parsed with
    | Parsed_listen { name; _ } | Parsed_scheduled { name; _ } -> name
  in
  Error.bind (validate_name name) (fun name ->
    try Ok (name, operation parsed)
    with Invalid_argument message -> Error (Error.invalid_options message))

let validate_parsed parsed = Result.map ignore (validate parsed)

let build ?registry:_ config globals parsed =
  Error.bind (validate parsed) (fun (name, operation) ->
    match Cli_config.pick_graph config globals with
    | None -> Error (Error.make Error.Missing_graph "graph is required")
    | Some graph ->
        Ok { name; repo = Cli_config.graph_to_repo graph; command = command_id parsed; operation })

let listen config action workspace =
  let store = Bot_store.make config action.repo action.name in
  let workspace =
    match workspace with
    | None ->
        let path = Filename.concat store.directory "workspace" in
        Cli_unix.mkdir_p path;
        path
    | Some path when Filename.is_relative path -> Filename.concat (Sys.getcwd ()) path
    | Some path -> path
  in
  if not (Cli_unix.is_directory workspace) then
    Cli_effect.pure (Error (Error.invalid_options "--workspace must be a directory"))
  else
    let release = Bot_store.lock store in
    Cli_effect.finally
      (Bot_runtime.listen config Bot_runtime.{ repo = action.repo; name = action.name; store; workspace }
       |> Cli_effect.map (Result.map (fun () -> Cli_result.Empty)))
      (fun () -> release (); Cli_effect.pure ())

let execute action config =
  let (Output.Mode.Packed mode) = Output_mode.for_config config in
  let command = action.command in
  let finish = function
    | Ok data -> Cli_result.ok ~command mode data
    | Error error -> Cli_result.error ~command mode error
  in
  let open Cli_effect.Infix in
  let run () =
    if Option.is_none config.Cli_config.base_url
       && not (Cli_unix.is_directory (Bot_store.graph_directory config action.repo))
    then Cli_effect.pure (Error (Error.make Error.Graph_not_exists "graph not exists"))
    else
      match action.operation with
      | Listen workspace -> listen config action workspace
      | Scheduled op ->
          Server_runtime.ensure_server config action.repo ~create_empty_db:false >>= function
          | Error error -> Cli_effect.pure (Error error)
          | Ok runtime -> Bot_scheduled.execute runtime action.repo action.name op
  in
  Cli_effect.catch
    (Cli_effect.pure () >>= run |> Cli_effect.map finish)
    (fun exn -> Cli_effect.pure (finish (Error (Error.make Error.Exception (Printexc.to_string exn)))))

let metadata () =
  let command id doc example =
    { Command_registry.id; path = Command_id.to_path id; doc; long_doc = None;
      examples = Vec.singleton ("logseq " ^ Vec.string_concat " " (Command_id.to_path id)
                                ^ " --graph work --bot review" ^ example);
      options = Vec.empty; category = Command_registry.Utilities;
      requires_graph = true; requires_auth = false; write_command = Command_id.is_write id;
      human_table_headers_order = Vec.empty }
  in
  Vec.of_array
    [| command Bot_listen "Listen for Journal references and run scheduled tasks" "";
       command Bot_scheduled_list "List scheduled tasks in every status" " --output json";
       command Bot_scheduled_create "Create a scheduled TODO on the bot's schedule page"
         " --content 'Review open issues' --scheduled 2027-01-01T09:00:00Z --repeat ++1d";
       command Bot_scheduled_update "Edit a scheduled task. Setting a time resets its status to TODO"
         " --uuid <uuid> --no-repeat";
       command Bot_scheduled_cancel "Clear the schedule and repetition while keeping the task block"
         " --uuid <uuid>" |]

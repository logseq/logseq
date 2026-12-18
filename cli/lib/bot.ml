type parsed = Parsed_listen of {
  name : string option;
  workspace : string option;
  agent : string option;
}
type action = {
  name : string;
  workspace : string option;
  repo : Cli_primitive.repo;
  agent : Bot_runtime.agent;
}

let command_id _ = Command_id.Bot_listen

let validate (Parsed_listen { name; workspace; agent }) =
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
  | Some _ when workspace = Some "" ->
      Error (Error.invalid_options "--workspace must be a directory")
  | Some _ ->
      (match agent with
      | None | Some "codex" -> Ok Bot_runtime.Codex
      | Some "devin" -> Ok Bot_runtime.Devin
      | Some _ -> Error (Error.invalid_options "--agent must be codex or devin"))

let validate_parsed parsed = Result.map ignore (validate parsed)

let build ?registry:_ config globals (Parsed_listen { name; workspace; _ } as parsed) =
  Error.bind (validate parsed) (fun agent ->
      match Cli_config.pick_graph config globals with
      | None -> Error (Error.make Error.Missing_graph "graph is required")
      | Some graph ->
          Ok { name = Option.get name |> String.lowercase_ascii;
               workspace; repo = Cli_config.graph_to_repo graph; agent })

let execute action config =
  let (Output.Mode.Packed mode) = Output_mode.for_config config in
  let command = Command_id.Bot_listen in
  let finish = function
    | Ok () -> Cli_result.ok ~command mode Empty
    | Error error -> Cli_result.error ~command mode error
  in
  let open Cli_effect.Infix in
  Cli_effect.catch
    (Cli_effect.pure () >>= fun () ->
     if Option.is_none config.Cli_config.base_url
        && not (Cli_unix.is_directory (Bot_store.graph_directory config action.repo))
     then Cli_effect.pure (finish (Error (Error.make Error.Graph_not_exists "graph not exists")))
     else
     let store = Bot_store.make config action.repo action.name in
     let workspace =
       match action.workspace with
       | None ->
           let path = Filename.concat store.directory "workspace" in
           Cli_unix.mkdir_p path;
           path
       | Some path when Filename.is_relative path -> Filename.concat (Sys.getcwd ()) path
       | Some path -> path
     in
     if not (Cli_unix.is_directory workspace) then
       Cli_effect.pure (finish (Error (Error.invalid_options "--workspace must be a directory")))
     else
       let release = Bot_store.lock store in
       Cli_effect.finally
         (Bot_runtime.listen config
            Bot_runtime.{ repo = action.repo; name = action.name; store; workspace; agent = action.agent }
          |> Cli_effect.map finish)
         (fun () -> release (); Cli_effect.pure ()))
    (fun exn ->
      Cli_effect.pure
        (finish (Error (Error.make Error.Exception (Printexc.to_string exn)))))

let metadata () =
  let id = Command_id.Bot_listen in
  Vec.singleton
    { Command_registry.id; path = Command_id.to_path id;
      doc = "Listen for references to a named bot page in today's Journal";
      long_doc = None;
      examples = Vec.singleton "logseq bot listen --graph work --bot review";
      options = Vec.empty; category = Command_registry.Utilities;
      requires_graph = true; requires_auth = false; write_command = true;
      human_table_headers_order = Vec.empty }

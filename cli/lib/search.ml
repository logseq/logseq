type scope = Block | Page | Property | Tag
type opts = { content : string; include_hidden : bool }

type parsed =
  | Parsed_block of opts
  | Parsed_page of opts
  | Parsed_property of opts
  | Parsed_tag of opts

type action = {
  scope : scope;
  command : Command_id.t;
  repo : Cli_primitive.repo;
  graph : Cli_primitive.graph;
  query : string;
  include_hidden : bool;
}

let scope_of_parsed = function
  | Parsed_block _ -> Block
  | Parsed_page _ -> Page
  | Parsed_property _ -> Property
  | Parsed_tag _ -> Tag

let command_id = function
  | Parsed_block _ -> Command_id.Search_block
  | Parsed_page _ -> Search_page
  | Parsed_property _ -> Search_property
  | Parsed_tag _ -> Search_tag

let validate_parsed _ = Ok ()

let opts_of_parsed = function
  | Parsed_block opts
  | Parsed_page opts
  | Parsed_property opts
  | Parsed_tag opts ->
      opts

let trim_query parsed = (opts_of_parsed parsed).content |> String.trim

let build ?registry:_ config _globals parsed =
  match config.Cli_config.repo with
  | None -> Error (Error.missing_repo "repo is required for search")
  | Some repo ->
      let query = trim_query parsed in
      if query = "" then
        Error
          (Error.make
             ~hint:
               "Use: logseq search <block|page|property|tag> --content <query>"
             Error.Missing_query_text "query text is required")
      else
        Ok
          {
            scope = scope_of_parsed parsed;
            command = command_id parsed;
            repo;
            graph = Cli_config.repo_to_graph repo;
            query;
            include_hidden = (opts_of_parsed parsed).include_hidden;
          }

let items_value items =
  Edn_util.map_vec
    (Vec.of_array [| (Edn_util.keyword "items", Edn_util.vector_vec items) |])

let scope_name = function
  | Block -> "block"
  | Page -> "page"
  | Tag -> "tag"
  | Property -> "property"

let compare_search_item a b =
  let title item =
    Edn_util.get_string item "block/title"
    |> Option.value ~default:"" |> Cli_text.title_sort_key
  in
  let id item =
    Edn_util.get_int64 item "db/id" |> Option.value ~default:Int64.max_int
  in
  let title_cmp =
    String.compare (Moji.Utf16.to_js_string (title a)) (Moji.Utf16.to_js_string (title b))
  in
  if title_cmp <> 0 then title_cmp else Int64.compare (id a) (id b)

let normalize_uuid_refs invoke_config repo items =
  let entities = Vec.map Entity.of_value items in
  let uuids =
    Uuid_refs_types.collect_uuid_refs_from_items entities
      (Vec.singleton (Edn_util.keyword_t "block/title"))
  in
  if Vec.is_empty uuids then Cli_effect.pure items
  else
    Cli_effect.map
      (fun labels ->
        Uuid_refs_types.normalize_item_string_fields entities
          (Vec.singleton (Edn_util.keyword_t "block/title"))
          labels
        |> Vec.map (fun item -> item.Entity.raw))
      (Uuid_refs_types.fetch_uuid_labels invoke_config repo uuids)

let execute_with_mode action config mode =
  let open Cli_effect in
  bind (Server_runtime.ensure_server config action.repo ~create_empty_db:false)
    (function
    | Error err -> pure (Output_mode.error ~command:action.command mode err)
    | Ok invoke_config ->
        bind
          (Transport.thread_api_cli_search invoke_config ~repo:action.repo
             ~scope:(scope_name action.scope) ~query:action.query
             ~include_hidden:action.include_hidden)
          (fun value ->
            let items =
              match Edn_util.as_seq value with
              | Some items -> Vec.sort compare_search_item items
              | None -> invalid_arg "invalid search results"
            in
            bind (normalize_uuid_refs invoke_config action.repo items) (fun items ->
                pure
                  (Cli_result.ok ~command:action.command mode
                     (Raw (items_value items))))))

let meta ?(examples = Vec.empty) id doc =
  {
    Command_registry.id;
    path = Command_id.to_path id;
    doc;
    long_doc = None;
    examples;
    options = Vec.empty;
    category = Command_registry.Graph_inspect_and_edit;
    requires_graph = Command_id.requires_graph id;
    requires_auth = Command_id.requires_auth id;
    write_command = Command_id.is_write id;
    human_table_headers_order = Vec.empty;
  }

let metadata () =
  Vec.of_array
    [|
      meta
        ~examples:
          (Vec.singleton
             "logseq search block --content \"task\" --graph my-graph")
        Command_id.Search_block "Search blocks by title";
      meta
        ~examples:
          (Vec.singleton
             "logseq search page --content \"home\" --graph my-graph")
        Search_page "Search pages by name";
      meta
        ~examples:
          (Vec.singleton
             "logseq search property --content \"owner\" --graph my-graph")
        Search_property "Search properties by title";
      meta
        ~examples:
          (Vec.singleton
             "logseq search tag --content \"quote\" --graph my-graph")
        Search_tag "Search tags by title";
    |]

let execute action config =
  let (Output.Mode.Packed mode) = Output_mode.for_config config in
  execute_with_mode action config mode

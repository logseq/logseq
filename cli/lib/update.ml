type opts = {
  id : Cli_primitive.db_id option;
  uuid : Cli_primitive.uuid option;
  target_id : Cli_primitive.db_id option;
  target_uuid : Cli_primitive.uuid option;
  target_page : string option;
  pos : Block.position option;
  status : string option;
  content : string option;
  update_tags_edn : string option;
  update_properties_edn : string option;
  remove_tags_edn : string option;
  remove_properties_edn : string option;
  blocks_markdown : string option;
  blocks_file : Cli_primitive.path option;
}

type parsed = Parsed_update_block of opts

type action = {
  repo : Cli_primitive.repo;
  graph : Cli_primitive.graph;
  id : Cli_primitive.db_id option;
  uuid : Cli_primitive.uuid option;
  target_id : Cli_primitive.db_id option;
  target_uuid : Cli_primitive.uuid option;
  target_page : string option;
  pos : Block.position option;
  update_tags : Selector.tag Rrbvec.t;
  update_properties : Property.assignment Rrbvec.t;
  remove_tags : Selector.tag Rrbvec.t;
  remove_properties : Property.key Rrbvec.t;
  content : string option;
  source_label : string option;
  target_label : string option;
}

let kw value = Edn_util.keyword value
let vector_vec values = Edn_util.vector_vec values
let vector values = vector_vec values

let trim_non_empty = function
  | None -> None
  | Some value ->
      let value = String.trim value in
      if value = "" then None else Some value

let count_present values =
  Vec.fold_left
    (fun count -> function Some _ -> count + 1 | None -> count)
    0 values

let has_text value = Option.is_some (trim_non_empty value)

let invalid_uuid_option option_name = function
  | Some value when not (Cli_primitive.is_uuid_string value) ->
      Some ("Option " ^ option_name ^ " must be a valid UUID string")
  | _ -> None

let invalid_options (opts : opts) =
  let source_selectors =
    Vec.of_array
      [| Option.map Int64.to_string opts.id; trim_non_empty opts.uuid |]
  in
  let target_page = trim_non_empty opts.target_page in
  let target_selectors =
    Vec.of_array
      [|
        Option.map Int64.to_string opts.target_id;
        trim_non_empty opts.target_uuid;
        target_page;
      |]
  in
  let has_target = count_present target_selectors > 0 in
  let has_updates =
    has_text opts.update_tags_edn
    || has_text opts.update_properties_edn
    || has_text opts.remove_tags_edn
    || has_text opts.remove_properties_edn
    || Option.is_some opts.status
    || Option.is_some opts.content
  in
  match invalid_uuid_option "uuid" opts.uuid with
  | Some message -> Some message
  | None -> (
      match invalid_uuid_option "target-uuid" opts.target_uuid with
      | Some message -> Some message
      | None ->
          if count_present source_selectors > 1 then
            Some "only one of --id or --uuid is allowed"
          else if count_present target_selectors > 1 then
            Some
              "only one of --target-id, --target-uuid, or --target-page is \
               allowed"
          else if opts.pos = Some Block.Sibling && Option.is_some target_page
          then Some "--pos sibling is only valid for block targets"
          else if Option.is_some opts.pos && not has_target then
            Some "--pos is only valid when a target option is provided"
          else if (not has_target) && not has_updates then
            Some "target or update/remove options are required"
          else if
            Option.is_some opts.blocks_markdown || Option.is_some opts.blocks_file
          then Some "--blocks and --blocks-file are only for create mode"
          else None)

let command_id _ = Command_id.Upsert_block

let validate_parsed (Parsed_update_block opts) =
  match invalid_options opts with
  | Some message -> Error (Error.invalid_options message)
  | None -> Ok ()

let edn_value_of_string ~label text =
  try Ok (Edn_util.of_edn_string text)
  with Melange_edn_melange.Parse_error _ ->
    Error (Error.invalid_options ("invalid " ^ label ^ " edn"))

let parse_vector_edn ~label text =
  Error.bind (edn_value_of_string ~label text) (fun parsed ->
      match Edn_util.as_vector parsed with
      | Some values -> Ok values
      | _ -> Error (Error.invalid_options (label ^ " must be a vector")))

let parse_tags_edn ~label = function
  | None -> Ok Vec.empty
  | Some text ->
      Error.bind (parse_vector_edn ~label text) (fun values ->
          let rec loop acc remaining =
            match Vec.pop_front remaining with
            | None -> Ok acc
            | Some (value, rest) -> (
                match Add.tag_of_value value with
                | Some (Selector.Tag_uuid uuid) when not (Cli_primitive.is_uuid_string uuid) ->
                    Error (Error.invalid_options (label ^ " invalid tag UUID: " ^ uuid))
                | Some tag -> loop (Vec.push_back acc tag) rest
                | None ->
                    Error
                      (Error.invalid_options
                         (label
                        ^ " must contain strings, keywords, uuids, or ids")))
          in
          loop Vec.empty values)

let parse_property_keys_edn ~label = function
  | None -> Ok Vec.empty
  | Some text ->
      Error.bind (parse_vector_edn ~label text) (fun values ->
          let rec loop acc remaining =
            match Vec.pop_front remaining with
            | None -> Ok acc
            | Some (value, rest) -> (
                match Property.parse_key value with
                | Some key -> loop (Vec.push_back acc key) rest
                | None ->
                    Error
                      (Error.invalid_options
                         (label ^ " must contain property keys")))
          in
          loop Vec.empty values)

let parse_property_assignments_edn ~label = function
  | None -> Ok Vec.empty
  | Some text ->
      Error.bind (edn_value_of_string ~label text) (fun parsed ->
          match Edn_util.as_map parsed with
          | Some fields ->
              let rec loop acc remaining =
                match Vec.pop_front remaining with
                | None -> Ok acc
                | Some ((key, value), rest) -> (
                    match Property.parse_key key with
                    | Some key ->
                        loop (Vec.push_back acc { Property.key; value }) rest
                    | None ->
                        Error
                          (Error.invalid_options
                             (label ^ " must contain property keys")))
              in
              loop Vec.empty fields
          | _ -> Error (Error.invalid_options (label ^ " must be a map")))

let parse_update_plan ~update_tags_edn ~remove_tags_edn ~update_properties_edn
    ~remove_properties_edn =
  Error.bind (parse_tags_edn ~label:"update-tags" update_tags_edn)
    (fun update_tags ->
      Error.bind (parse_tags_edn ~label:"remove-tags" remove_tags_edn)
        (fun remove_tags ->
          Error.bind
            (parse_property_assignments_edn ~label:"update-properties"
               update_properties_edn) (fun update_properties ->
              Error.bind
                (parse_property_keys_edn ~label:"remove-properties"
                   remove_properties_edn) (fun remove_properties ->
                  Ok
                    {
                      Property.update_tags;
                      remove_tags;
                      update_properties;
                      remove_properties;
                    }))))

let status_assignment = function
  | None -> Ok Vec.empty
  | Some status -> (
      match Add.normalize_status status with
      | Some ident ->
          Ok
            (Vec.singleton
               {
                 Property.key =
                   Property.Key_ident
                     (Edn_util.keyword_t "logseq.property/status");
                 value = Edn_util.any ident;
               })
      | None -> Error (Error.invalid_options ("invalid status: " ^ status)))

let source_label (opts : opts) =
  match (trim_non_empty opts.uuid, opts.id) with
  | Some uuid, _ -> Some uuid
  | None, Some id -> Some (Int64.to_string id)
  | None, None -> None

let target_label (opts : opts) =
  match
    ( trim_non_empty opts.target_page,
      trim_non_empty opts.target_uuid,
      opts.target_id )
  with
  | Some page, _, _ -> Some ("page:" ^ page)
  | None, Some uuid, _ -> Some uuid
  | None, None, Some id -> Some (Int64.to_string id)
  | None, None, None -> None

let opts_has_target (opts : opts) =
  Option.is_some opts.target_id
  || Option.is_some (trim_non_empty opts.target_uuid)
  || Option.is_some (trim_non_empty opts.target_page)

let action_has_target (action : action) =
  Option.is_some action.target_id
  || Option.is_some action.target_uuid
  || Option.is_some action.target_page

let build_action_with_plan (opts : opts) repo (plan : Property.update_plan) =
  let ( let* ) = Error.bind in
  match invalid_options opts with
  | Some message -> Error (Error.invalid_options message)
  | None when Option.is_none opts.id && Option.is_none (trim_non_empty opts.uuid) ->
      Error (Error.make Error.Missing_source "source block is required")
  | None ->
      let* status_properties = status_assignment opts.status in
      Ok
        {
          repo;
          graph = Cli_config.repo_to_graph repo;
          id = opts.id;
          uuid = trim_non_empty opts.uuid;
          target_id = opts.target_id;
          target_uuid = trim_non_empty opts.target_uuid;
          target_page = trim_non_empty opts.target_page;
          pos = (if opts_has_target opts then
                   Some (Option.value opts.pos ~default:Block.First_child)
                 else None);
          update_tags = plan.update_tags;
          update_properties = Vec.append status_properties plan.update_properties;
          remove_tags = plan.remove_tags;
          remove_properties = plan.remove_properties;
          content = opts.content;
          source_label = source_label opts;
          target_label = target_label opts;
        }

let build_action (opts : opts) repo =
  Error.bind
    (parse_update_plan ~update_tags_edn:opts.update_tags_edn
       ~remove_tags_edn:opts.remove_tags_edn
       ~update_properties_edn:opts.update_properties_edn
       ~remove_properties_edn:opts.remove_properties_edn)
    (build_action_with_plan opts repo)

let build ?registry:_ config _globals (Parsed_update_block opts) =
  match config.Cli_config.repo with
  | None -> Error (Error.missing_repo "repo is required for update")
  | Some repo -> build_action opts repo

let block_selector =
  vector_vec
    (Vec.of_array
       [|
         kw "db/id";
         kw "block/uuid";
         kw "block/name";
         kw "block/title";
         kw "block/page";
       |])

let page_selector =
  vector_vec
    (Vec.of_array
       [|
         kw "db/id";
         kw "block/uuid";
         kw "block/name";
         kw "block/title";
         kw "logseq.property/deleted-at";
       |])

let id_of_entity value = Edn_util.get_int64 value "db/id"

let uuid_of_entity value =
  Option.bind (Edn_util.get value "block/uuid") Edn_util.as_string_like

let page_entity value = Option.is_some (Edn_util.get_string value "block/name")

let ordinary_block_entity value =
  (not (page_entity value)) && Option.is_some (Edn_util.get value "block/page")

let recycled_entity value =
  Option.is_some (Edn_util.get value "logseq.property/deleted-at")

let page_not_found () = Error.make Error.Page_not_found "page not found"
let recycled_page_error () = Error.make Error.Recycled_page "page is recycled"

let pull invoke_config repo selector lookup =
  Transport.thread_api_pull invoke_config ~repo
    ~selector:(Edn_util.expect_vector_t "update pull selector" selector)
    ~lookup

let pull_by_id invoke_config repo selector id =
  pull invoke_config repo selector (Edn_util.int64 id)

let pull_by_uuid invoke_config repo selector uuid =
  pull invoke_config repo selector
    (vector_vec (Vec.of_array [| kw "block/uuid"; Edn_util.uuid uuid |]))

let source_not_found () =
  Error.make Error.Source_not_found "source block not found"

let target_not_found () =
  Error.make Error.Target_not_found "target block not found"

let ensure_ordinary_block entity message code =
  if ordinary_block_entity entity then Ok entity
  else Error (Error.make code message)

let resolve_source invoke_config repo action =
  let open Cli_effect in
  match (action.id, action.uuid) with
  | Some id, _ ->
      bind (pull_by_id invoke_config repo block_selector id) (fun entity ->
          match id_of_entity entity with
          | None -> pure (Error (source_not_found ()))
          | Some _ ->
              pure
                (ensure_ordinary_block entity "source must be a non-page block"
                   Error.Invalid_source))
  | None, Some uuid ->
      bind (pull_by_uuid invoke_config repo block_selector uuid) (fun entity ->
          match id_of_entity entity with
          | None -> pure (Error (source_not_found ()))
          | Some _ ->
              pure
                (ensure_ordinary_block entity "source must be a non-page block"
                   Error.Invalid_source))
  | None, None ->
      pure (Error (Error.make Error.Missing_source "source is required"))

let resolve_target invoke_config repo action =
  let open Cli_effect in
  match (action.target_id, action.target_uuid, action.target_page) with
  | Some id, _, _ ->
      bind (pull_by_id invoke_config repo block_selector id) (fun entity ->
          match id_of_entity entity with
          | None -> pure (Error (target_not_found ()))
          | Some _ ->
              pure
                (ensure_ordinary_block entity "target must be a block"
                   Error.Invalid_target))
  | None, Some uuid, _ ->
      bind (pull_by_uuid invoke_config repo block_selector uuid) (fun entity ->
          match id_of_entity entity with
          | None -> pure (Error (target_not_found ()))
          | Some _ ->
              pure
                (ensure_ordinary_block entity "target must be a block"
                   Error.Invalid_target))
  | None, None, Some page ->
      bind
        (pull invoke_config repo page_selector
           (vector_vec
              (Vec.of_array
                 [|
                   kw "block/name"; Edn_util.string (Cli_text.lookup_name page);
                 |])))
        (fun entity ->
          match id_of_entity entity with
          | None -> pure (Error (page_not_found ()))
          | Some _ when recycled_entity entity ->
              pure (Error (recycled_page_error ()))
          | Some _ -> pure (Ok entity))
  | None, None, None ->
      pure (Error (Error.make Error.Missing_target "target is required"))

let pos_opts pos =
  let position = Block.relative_position (Option.value pos ~default:Block.First_child) in
  Edn_util.map_vec (Vec.singleton (kw "relative-position", Edn_util.string position))

let property_ops ?(preserve_task_tag = false) block_uuids ~update_tag_ids
    ~remove_tag_ids ~update_properties ~remove_properties =
  let uuid_values =
    Edn_util.vector_vec (block_uuids |> Vec.map (fun uuid -> Edn_util.uuid uuid))
  in
  let remove_tag_ops =
    Vec.map
      (fun tag_id ->
        Edn_util.vector_vec
          (Vec.of_array
             [|
               kw "batch-delete-property-value";
               Edn_util.vector_vec
                 (Vec.of_array
                    [| uuid_values; kw "block/tags"; Edn_util.int64 tag_id |]);
             |]))
      remove_tag_ids
  in
  let remove_property_ops =
    Vec.map
      (fun ident ->
        Edn_util.vector_vec
          (Vec.of_array
             [|
               kw "batch-remove-property";
               Edn_util.vector_vec
                 (Vec.of_array [| uuid_values; Edn_util.any ident |]);
             |]))
      remove_properties
  in
  let update_tag_ops =
    Vec.map
      (fun tag_id ->
        Edn_util.vector_vec
          (Vec.of_array
             [|
               kw "batch-set-property";
               Edn_util.vector_vec
                 (Vec.of_array
                    [|
                      uuid_values;
                      kw "block/tags";
                      Edn_util.int64 tag_id;
                      Edn_util.map_vec Vec.empty;
                    |]);
             |]))
      update_tag_ids
  in
  let update_property_ops =
    Vec.map
      (fun (ident, value) ->
        let opts =
          if preserve_task_tag && Edn_util.is_null value
             && Edn_util.keyword_to_string ident = "logseq.property/status"
          then
            Edn_util.map_vec
              (Vec.singleton (kw "preserve-task-tag?", Edn_util.bool true))
          else if Edn_util.keyword_to_string ident = "logseq.property.repeat/recur-frequency" then
            Edn_util.map_vec (Vec.singleton (kw "entity-id?", Edn_util.bool false))
          else Edn_util.map_vec Vec.empty
        in
        Edn_util.vector_vec
          (Vec.of_array
             [|
               kw "batch-set-property";
               Edn_util.vector_vec
                 (Vec.of_array
                    [|
                      uuid_values;
                      Edn_util.any ident;
                      value;
                      opts;
                    |]);
             |]))
      update_properties
  in
  Vec.append remove_tag_ops
    (Vec.append remove_property_ops
       (Vec.append update_tag_ops update_property_ops))

let apply_outliner_ops config repo ops =
  Add.apply_outliner_ops config repo (Add.resolve_named_inputs ops)

let save_ops source_uuid = function
  | Some content ->
      Vec.singleton
        (Edn_util.vector_vec
           (Vec.of_array
              [|
                kw "logseq.outliner/save-block-input";
                Edn_util.vector_vec
                  (Vec.of_array
                     [|
                       Edn_util.map_vec
                         (Vec.of_array
                            [|
                              (kw "block/uuid", Edn_util.uuid source_uuid);
                              (kw "block/title", Edn_util.string content);
                            |]);
                       Edn_util.map_vec Vec.empty;
                     |]);
              |]))
  | None -> Vec.empty

let move_ops source_uuid pos = function
  | Some target_uuid ->
      Vec.singleton
        (Edn_util.vector_vec
           (Vec.of_array
              [|
                kw "move-blocks";
                Edn_util.vector_vec
                  (Vec.of_array
                     [|
                       Edn_util.vector_vec
                         (Vec.of_array [| Edn_util.uuid source_uuid |]);
                       Edn_util.uuid target_uuid;
                       pos_opts pos;
                     |]);
              |]))
  | None -> Vec.empty

let execute_ops ~resolve_update_ops mode invoke_config action source_uuid target_uuid =
  let open Cli_effect in
  bind
    (resolve_update_ops invoke_config action.repo
       { Property.update_tags = action.update_tags; remove_tags = action.remove_tags;
         update_properties = action.update_properties; remove_properties = action.remove_properties }
       (Vec.singleton source_uuid))
    (function
      | Error err ->
          pure (Cli_result.error ~command:Command_id.Upsert_block mode err)
      | Ok property_ops ->
          let ops =
            Vec.append
              (save_ops source_uuid action.content)
              (Vec.append
                 (move_ops source_uuid action.pos target_uuid)
                 property_ops)
          in
          if Vec.is_empty ops then
            pure
              (Cli_result.ok ~command:Command_id.Upsert_block mode
                 (Raw
                    (Edn_util.map_vec
                       (Vec.of_array [| (kw "result", Edn_util.nil) |]))))
          else
            catch
              (bind (apply_outliner_ops invoke_config action.repo ops)
                 (fun result ->
                   pure
                     (Cli_result.ok ~command:Command_id.Upsert_block mode
                        (Raw
                           (Edn_util.map_vec
                              (Vec.of_array [| (kw "result", result) |]))))))
              (function
                | Failure message
                  when message = "Block source does not exist"
                       || message = "save-block-input source does not exist" ->
                    pure
                      (Cli_result.error ~command:Command_id.Upsert_block mode
                         (Error.make Error.Source_not_found message))
                | Failure message
                  when message = "insert-blocks-input target does not exist" ->
                    pure
                      (Cli_result.error ~command:Command_id.Upsert_block mode
                         (Error.make Error.Target_not_found message))
                | exn -> error exn))

let resolve_optional_target_uuid invoke_config action =
  let open Cli_effect in
  if action_has_target action then
    bind (resolve_target invoke_config action.repo action) (function
      | Error err -> pure (Error err)
      | Ok target -> (
          match uuid_of_entity target with
          | Some target_uuid -> pure (Ok (Some target_uuid))
          | None ->
              pure
                (Error
                   (Error.make Error.Target_not_found
                      "target block uuid not found"))))
  else pure (Ok None)

let execute ~resolve_update_ops action config mode =
  let open Cli_effect in
  bind (Server_runtime.ensure_server config action.repo ~create_empty_db:false)
    (function
    | Error err ->
        pure (Cli_result.error ~command:Command_id.Upsert_block mode err)
    | Ok invoke_config ->
        bind (resolve_source invoke_config action.repo action) (function
          | Error err ->
              pure (Cli_result.error ~command:Command_id.Upsert_block mode err)
          | Ok source -> (
              match uuid_of_entity source with
              | None ->
                  pure
                    (Cli_result.error ~command:Command_id.Upsert_block mode
                       (Error.make Error.Source_not_found
                          "source block uuid not found"))
              | Some source_uuid ->
                  bind (resolve_optional_target_uuid invoke_config action)
                    (function
                    | Error err ->
                        pure
                          (Cli_result.error ~command:Command_id.Upsert_block
                             mode err)
                    | Ok target_uuid ->
                        execute_ops ~resolve_update_ops mode invoke_config action source_uuid
                          target_uuid))))

let metadata () =
  Vec.singleton
    {
      Command_registry.id = Command_id.Upsert_block;
      path = Command_id.to_path Command_id.Upsert_block;
      doc = "Upsert block";
      long_doc = None;
      examples =
        Vec.of_array
          [|
            "logseq upsert block --graph my-graph --id 123 --content \"Updated \
             content\"";
            "logseq upsert block --graph my-graph --id 123 --target-page Home \
             --pos last-child";
            "logseq upsert block --graph my-graph --uuid \
             11111111-1111-1111-1111-111111111111 --status done";
          |];
      options = Vec.empty;
      category = Command_registry.Graph_inspect_and_edit;
      requires_graph = Command_id.requires_graph Command_id.Upsert_block;
      requires_auth = Command_id.requires_auth Command_id.Upsert_block;
      write_command = Command_id.is_write Command_id.Upsert_block;
      human_table_headers_order = Vec.empty;
    }

type block_opts = { id_raw : string option; uuid : Cli_primitive.uuid option }
type page_opts = {
  id : Cli_primitive.db_id option;
  page : string option;
  force : bool;
}

type named_entity_opts = {
  id : Cli_primitive.db_id option;
  name : string option;
}

type parsed =
  | Parsed_block of block_opts
  | Parsed_asset of block_opts
  | Parsed_page of page_opts
  | Parsed_tag of named_entity_opts
  | Parsed_property of named_entity_opts

type action =
  | Remove_block of {
      repo : Cli_primitive.repo;
      graph : Cli_primitive.graph;
      id : Cli_primitive.db_id option;
      ids : Cli_primitive.db_id Rrbvec.t;
      multi_id : bool;
      uuid : Cli_primitive.uuid option;
    }
  | Remove_asset of {
      repo : Cli_primitive.repo;
      graph : Cli_primitive.graph;
      target : Selector.block;
    }
  | Remove_page of {
      repo : Cli_primitive.repo;
      graph : Cli_primitive.graph;
      id : Cli_primitive.db_id option;
      page : string option;
      force : bool;
    }
  | Remove_tag of {
      repo : Cli_primitive.repo;
      graph : Cli_primitive.graph;
      id : Cli_primitive.db_id option;
      name : string option;
    }
  | Remove_property of {
      repo : Cli_primitive.repo;
      graph : Cli_primitive.graph;
      id : Cli_primitive.db_id option;
      name : string option;
    }

let command_id = function
  | Parsed_block _ -> Command_id.Remove_block
  | Parsed_asset _ -> Remove_asset
  | Parsed_page _ -> Remove_page
  | Parsed_tag _ -> Remove_tag
  | Parsed_property _ -> Remove_property

let count_some values =
  Vec.fold_left
    (fun count -> function Some _ -> count + 1 | None -> count)
    0 values

let invalid_options = function
  | Parsed_block opts
  | Parsed_asset opts
    when count_some (Vec.of_array [| opts.id_raw; opts.uuid |]) > 1 ->
      Some "only one of --id or --uuid is allowed"
  | Parsed_page opts
    when count_some
           (Vec.of_array [| Option.map Int64.to_string opts.id; opts.page |])
         > 1 ->
      Some "only one of --id or --page is allowed"
  | Parsed_page { page = Some page; _ } when String.trim page = "" ->
      Some "page must be non-empty"
  | (Parsed_tag opts | Parsed_property opts)
    when count_some
           (Vec.of_array [| Option.map Int64.to_string opts.id; opts.name |])
         > 1 ->
      Some "only one of --id or --name is allowed"
  | Parsed_tag { name = Some name; _ }
  | Parsed_property { name = Some name; _ }
    when String.trim name = "" ->
      Some "name must be non-empty"
  | _ -> None

let validate_parsed parsed =
  match invalid_options parsed with
  | Some message -> Error (Error.invalid_options message)
  | None -> Ok ()

let repo_or_error config =
  match config.Cli_config.repo with
  | Some repo -> Ok (repo, Cli_config.repo_to_graph repo)
  | None -> Error (Error.missing_repo "repo is required for remove")

let build_block repo graph (opts : block_opts) =
  match (opts.id_raw, opts.uuid) with
  | None, None -> Error (Error.make Error.Missing_target "block is required")
  | Some id_raw, None -> (
      match Id_parse.parse_id_string id_raw with
      | Ok ids ->
          Ok
            (Remove_block
               {
                 repo;
                 graph;
                 id = Id_parse.to_single ids;
                 ids = ids.ids;
                 multi_id = ids.multi;
                 uuid = None;
               })
      | Error err -> Error err)
  | None, Some uuid ->
      let uuid = String.trim uuid in
      if Cli_primitive.is_uuid_string uuid then
        Ok
          (Remove_block
             {
               repo;
               graph;
               id = None;
               ids = Vec.empty;
               multi_id = false;
               uuid = Some uuid;
             })
      else
        Error (Error.invalid_options "Option uuid must be a valid UUID string")
  | Some _, Some _ ->
      Error (Error.invalid_options "only one of --id or --uuid is allowed")

let build_asset repo graph (opts : block_opts) =
  let action target = Ok (Remove_asset { repo; graph; target }) in
  match (opts.id_raw, opts.uuid) with
  | Some raw, None -> (
      match Int64.of_string_opt raw with
      | Some id when Id_parse.valid_id id -> action (Selector.Block_id id)
      | _ -> Error (Error.invalid_options "asset id must be a positive integer"))
  | None, Some uuid when Cli_primitive.is_uuid_string uuid ->
      action (Selector.Block_uuid (String.trim uuid))
  | None, Some _ ->
      Error (Error.invalid_options "Option uuid must be a valid UUID string")
  | None, None ->
      Error
        (Error.make Error.Missing_asset_selector "asset id or uuid is required")
  | Some _, Some _ ->
      Error (Error.invalid_options "only one of --id or --uuid is allowed")

let build_page repo graph (opts : page_opts) =
  match (opts.id, Option.map String.trim opts.page) with
  | None, None ->
      Error (Error.make Error.Missing_page_name "page name or id is required")
  | Some id, None ->
      Ok
        (Remove_page { repo; graph; id = Some id; page = None; force = opts.force })
  | None, Some page when page <> "" ->
      Ok
        (Remove_page
           { repo; graph; id = None; page = Some page; force = opts.force })
  | None, Some _ -> Error (Error.invalid_options "page must be non-empty")
  | Some _, Some _ ->
      Error (Error.invalid_options "only one of --id or --page is allowed")

let build_named make repo graph (opts : named_entity_opts) =
  match (opts.id, Option.map String.trim opts.name) with
  | None, None ->
      Error (Error.make Error.Missing_target "name or id is required")
  | Some id, None -> Ok (make repo graph (Some id) None)
  | None, Some name when name <> "" -> Ok (make repo graph None (Some name))
  | None, Some _ -> Error (Error.invalid_options "name must be non-empty")
  | Some _, Some _ ->
      Error (Error.invalid_options "only one of --id or --name is allowed")

let build ?registry:_ config _globals parsed =
  Error.bind (validate_parsed parsed) (fun () ->
      Error.bind (repo_or_error config) (fun (repo, graph) ->
          match parsed with
          | Parsed_block opts -> build_block repo graph opts
          | Parsed_asset opts -> build_asset repo graph opts
          | Parsed_page opts -> build_page repo graph opts
          | Parsed_tag opts ->
              build_named
                (fun repo graph id name -> Remove_tag { repo; graph; id; name })
                repo graph opts
          | Parsed_property opts ->
              build_named
                (fun repo graph id name ->
                  Remove_property { repo; graph; id; name })
                repo graph opts))

let kw value = Edn_util.keyword value
let vector_vec values = Edn_util.vector_vec values

let block_selector =
  vector_vec (Vec.of_array [| kw "db/id"; kw "block/uuid"; kw "block/name" |])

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

let asset_selector =
  let nested key fields =
    Edn_util.map_vec (Vec.singleton (kw key, vector_vec (Vec.of_array fields)))
  in
  vector_vec
    (Vec.of_array
       [|
         kw "db/id";
         kw "block/uuid";
         kw "block/name";
         kw "logseq.property/deleted-at";
         nested "block/tags" [| kw "db/ident" |];
         nested "block/page" [| kw "db/id"; kw "logseq.property/deleted-at" |];
       |])

let entity_selector =
  vector_vec
    (Vec.of_array
       [|
         kw "db/id";
         kw "db/ident";
         kw "block/uuid";
         kw "block/name";
         kw "block/title";
         kw "logseq.property/type";
         kw "logseq.property/public?";
         kw "logseq.property/built-in?";
         Edn_util.map_vec
           (Vec.of_array
              [|
                ( kw "block/tags",
                  vector_vec
                    (Vec.of_array
                       [|
                         kw "db/id";
                         kw "db/ident";
                         kw "block/title";
                         kw "block/name";
                       |]) );
              |]);
       |])

let result_value value =
  Edn_util.map_vec (Vec.of_array [| (kw "result", value) |])

let page_result_value ~force value =
  Edn_util.map_vec
    (Vec.of_array
       [| (kw "result", value); (kw "permanently-deleted?", Edn_util.bool force) |])

let entity_result_value result id name =
  Edn_util.map_vec
    (Vec.of_array
       [|
         (kw "result", result);
         (kw "id", Edn_util.int64 id);
         (kw "name", Edn_util.string name);
       |])

let multi_block_result ~deleted_ids ~missing_ids ~result ~page_ids =
  let fields =
    Vec.of_array
      [|
        ( kw "deleted-ids",
          Edn_util.vector_vec
            (deleted_ids |> Vec.map (fun id -> Edn_util.int64 id)) );
        ( kw "missing-ids",
          Edn_util.vector_vec
            (missing_ids |> Vec.map (fun id -> Edn_util.int64 id)) );
        (kw "result", result);
      |]
  in
  let fields =
    if Vec.is_empty page_ids then fields
    else
      let ids = page_ids in
      Vec.push_back fields
        ( kw "page-ids",
          Edn_util.vector_vec (ids |> Vec.map (fun id -> Edn_util.int64 id)) )
  in
  Edn_util.map_vec fields

let uuid_of_entity value =
  Option.bind (Edn_util.get value "block/uuid") Edn_util.as_string_like

let id_of_entity value = Edn_util.get_int64 value "db/id"
let has_name value = Option.is_some (Edn_util.get_string value "block/name")
let has_id value = Option.is_some (Edn_util.get_int64 value "db/id")

let pull config repo selector lookup =
  Transport.thread_api_pull config ~repo
    ~selector:(Edn_util.expect_vector_t "remove pull selector" selector)
    ~lookup

let list_named_entities config repo method_ =
  let options =
    Edn_util.map_t_vec
      (Vec.of_array
         [|
           (kw "include-built-in", Edn_util.bool true);
           (kw "expand", Edn_util.bool true);
         |])
  in
  match Edn_util.keyword_to_string method_ with
  | "thread-api/cli-list-pages" ->
      Transport.thread_api_cli_list_pages config ~repo ~options
  | "thread-api/cli-list-tags" ->
      Transport.thread_api_cli_list_tags config ~repo ~options
  | "thread-api/cli-list-properties" ->
      Transport.thread_api_cli_list_properties config ~repo ~options
  | method_name -> invalid_arg ("unsupported list method: " ^ method_name)

let list_pages config repo =
  list_named_entities config repo
    (Edn_util.keyword_t "thread-api/cli-list-pages")

let apply_outliner_ops config repo ops =
  Transport.thread_api_apply_outliner_ops config ~repo
    ~ops:(Edn_util.vector_t_vec ops)
    ~options:(Edn_util.map_t_vec Vec.empty)

let apply_delete_ops config repo ops =
  let open Cli_effect in
  bind (apply_outliner_ops config repo ops) (fun response ->
      let result =
        if Edn_util.is_null response then Edn_util.bool true
        else
          match Edn_util.get response "result" with
          | Some result -> result
          | None -> response
      in
      pure result)

let apply_delete_op config repo op =
  apply_delete_ops config repo (Vec.singleton op)

let delete_block_uuids config repo uuids =
  let op =
    Edn_util.vector_vec
      (Vec.of_array
         [|
           kw "delete-blocks";
           Edn_util.vector_vec
             (Vec.of_array
                [|
                  Edn_util.vector_vec
                    (uuids |> Vec.map (fun uuid -> Edn_util.uuid uuid));
                  Edn_util.map_vec Vec.empty;
                |]);
         |])
  in
  apply_delete_op config repo op

let delete_page_uuid ?(force = false) config repo uuid =
  let delete_op =
    Edn_util.vector_vec
      (Vec.of_array
         [|
           kw "delete-page";
           Edn_util.vector_vec
             (Vec.of_array [| Edn_util.uuid uuid; Edn_util.map_vec Vec.empty |]);
         |])
  in
  let ops =
    if force then
      Vec.of_array
        [|
          delete_op;
          Edn_util.vector_vec
            (Vec.of_array
               [|
                 kw "recycle-delete-permanently";
                 Edn_util.vector_vec (Vec.singleton (Edn_util.uuid uuid));
               |]);
        |]
    else Vec.singleton delete_op
  in
  apply_delete_ops config repo ops

let entities_of_value value =
  match
    (Edn_util.as_list value, Edn_util.as_vector value, Edn_util.as_map value)
  with
  | Some pages, _, _ | _, Some pages, _ -> pages
  | _, _, Some _ -> Vec.singleton value
  | _ -> Vec.empty

let entity_name value =
  match Edn_util.get_string value "block/title" with
  | Some title -> Some title
  | None -> (
      match Edn_util.get_string value "block/name" with
      | Some name -> Some name
      | None -> (
          match Edn_util.get_string value "title" with
          | Some title -> Some title
          | None -> Edn_util.get_string value "name"))

let name_matches target entity =
  let target = Cli_text.lookup_name target in
  let candidates =
    Vec.of_array
      [|
        entity_name entity;
        Edn_util.get_string entity "block/name";
        Edn_util.get_string entity "block/title";
        Edn_util.get_string entity "name";
        Edn_util.get_string entity "title";
      |]
  in
  Vec.exists
    (function
      | Some candidate -> String.equal target (Cli_text.lookup_name candidate)
      | None -> false)
    candidates

let candidate_of_entity entity =
  match id_of_entity entity with
  | Some id -> Some { Error.id = Some id; name = entity_name entity }
  | None -> None

let plural_label = function "property" -> "properties" | label -> label ^ "s"

let ambiguous_error code label name matches =
  Error.make
    ~candidates:(Vec.filter_map candidate_of_entity matches)
    code
    ("multiple " ^ plural_label label ^ " match name: " ^ name
   ^ "; rerun with --id")

let has_tag ident value =
  match Option.bind (Edn_util.get value "block/tags") Edn_util.as_seq with
  | Some tags ->
      Vec.exists
        (fun tag -> Edn_util.get_string tag "db/ident" = Some ident)
        tags
  | None -> false

let property_entity value =
  Option.is_some (Edn_util.get value "logseq.property/type")

let validate_tag_target entity =
  if not (has_id entity) then
    Error (Error.make Error.Tag_not_found "tag not found")
  else if not (has_tag "logseq.class/Tag" entity) then
    Error (Error.make Error.Invalid_tag_target "target is not a tag")
  else if Edn_util.get_bool entity "logseq.property/built-in?" = Some true then
    Error (Error.make Error.Tag_built_in "built-in tag cannot be removed")
  else if Edn_util.get_bool entity "logseq.property/public?" = Some false then
    Error (Error.make Error.Tag_hidden "hidden tag cannot be removed")
  else
    match uuid_of_entity entity with
    | Some _ -> Ok entity
    | None -> Error (Error.make Error.Tag_not_found "tag uuid not found")

let validate_property_target entity =
  if not (has_id entity) then
    Error (Error.make Error.Property_not_found "property not found")
  else if not (property_entity entity) then
    Error (Error.make Error.Invalid_property_target "target is not a property")
  else if Edn_util.get_bool entity "logseq.property/built-in?" = Some true then
    Error
      (Error.make Error.Property_built_in "built-in property cannot be removed")
  else if Edn_util.get_bool entity "logseq.property/public?" = Some false then
    Error (Error.make Error.Property_hidden "hidden property cannot be removed")
  else
    match uuid_of_entity entity with
    | Some _ -> Ok entity
    | None ->
        Error (Error.make Error.Property_not_found "property uuid not found")

let target_name label action_name entity =
  match action_name with
  | Some name -> name
  | None -> ( match entity_name entity with Some name -> name | None -> label)

let delete_one_block command mode invoke_config repo uuid =
  let open Cli_effect in
  bind (delete_block_uuids invoke_config repo (Vec.singleton uuid)) (fun result ->
      pure (Cli_result.ok ~command mode (Raw (result_value result))))

let execute_remove_asset mode invoke_config repo target =
  let open Cli_effect in
  let command = Command_id.Remove_asset in
  let fail code message =
    pure (Cli_result.error ~command mode (Error.make code message))
  in
  let lookup =
    match target with
    | Selector.Block_id id -> Edn_util.int64 id
    | Block_uuid uuid ->
        vector_vec (Vec.of_array [| kw "block/uuid"; Edn_util.uuid uuid |])
  in
  let recycled entity =
    Option.is_some (Edn_util.get entity "logseq.property/deleted-at")
  in
  bind (pull invoke_config repo asset_selector lookup) (fun entity ->
      match uuid_of_entity entity with
      | None -> fail Error.Asset_not_found "asset not found"
      | Some _ when not (has_id entity) || recycled entity ->
          fail Error.Asset_not_found "asset not found"
      | Some _
        when has_name entity || not (has_tag "logseq.class/Asset" entity) ->
          fail Error.Not_asset "selected entity is not an asset"
      | Some _
        when Option.fold ~none:false ~some:recycled
               (Edn_util.get entity "block/page") ->
          fail Error.Recycled_page "page is recycled"
      | Some uuid ->
          (* As on desktop, leave the file for undo and graph cleanup. *)
          delete_one_block command mode invoke_config repo uuid)

let delete_resolved_block mode invoke_config repo entity =
  let open Cli_effect in
  if not (has_id entity) then
    pure
      (Cli_result.error ~command:Command_id.Remove_block mode
         (Error.make Error.Block_not_found "block not found"))
  else if has_name entity then
    pure
      (Cli_result.error ~command:Command_id.Remove_block mode
         (Error.make Error.Invalid_target
            "target is not a block, use 'remove page' instead"))
  else
    match uuid_of_entity entity with
    | None ->
        pure
          (Cli_result.error ~command:Command_id.Remove_block mode
             (Error.make Error.Block_not_found "block uuid not found"))
    | Some uuid ->
        delete_one_block Command_id.Remove_block mode invoke_config repo uuid

let execute_remove_block_id mode invoke_config repo id =
  let open Cli_effect in
  bind
    (pull invoke_config repo block_selector (Edn_util.int64 id))
    (delete_resolved_block mode invoke_config repo)

let execute_remove_block_uuid mode invoke_config repo uuid =
  let open Cli_effect in
  let lookup =
    vector_vec (Vec.of_array [| kw "block/uuid"; Edn_util.uuid uuid |])
  in
  bind (pull invoke_config repo block_selector lookup) (fun entity ->
      if has_id entity then delete_resolved_block mode invoke_config repo entity
      else
        let string_lookup =
          vector_vec (Vec.of_array [| kw "block/uuid"; Edn_util.string uuid |])
        in
        bind
          (pull invoke_config repo block_selector string_lookup)
          (delete_resolved_block mode invoke_config repo))

let execute_remove_block_ids mode invoke_config repo ids =
  let open Cli_effect in
  let entity_effects =
    map_s
      (fun id -> pull invoke_config repo block_selector (Edn_util.int64 id))
      ids
  in
  bind entity_effects (fun entities ->
      let id_entities = Vec.combine ids entities in
      let deleted_ids =
        id_entities
        |> Vec.filter_map (fun (id, entity) ->
            if has_id entity && not (has_name entity) then Some id else None)
      in
      let deleted_uuids =
        id_entities
        |> Vec.filter_map (fun (_, entity) ->
            if has_id entity && not (has_name entity) then uuid_of_entity entity
            else None)
      in
      let missing_ids =
        id_entities
        |> Vec.filter_map (fun (id, entity) ->
            if has_id entity then None else Some id)
      in
      let page_ids =
        id_entities
        |> Vec.filter_map (fun (id, entity) ->
            if has_id entity && has_name entity then Some id else None)
      in
      if Vec.is_empty deleted_ids && not (Vec.is_empty page_ids) then
        pure
          (Cli_result.error ~command:Command_id.Remove_block mode
             (Error.make Error.Invalid_target
                "target is not a block, use 'remove page' instead"))
      else
        let delete_effect =
          if Vec.is_empty deleted_uuids then pure Edn_util.nil
          else delete_block_uuids invoke_config repo deleted_uuids
        in
        bind delete_effect (fun result ->
            pure
              (Cli_result.ok ~command:Command_id.Remove_block mode
                 (Raw
                    (multi_block_result ~deleted_ids ~missing_ids ~result
                       ~page_ids)))))

let execute_remove_page_id mode invoke_config repo ~force id =
  let open Cli_effect in
  bind
    (pull invoke_config repo page_selector (Edn_util.int64 id))
    (fun entity ->
      if not (has_id entity && has_name entity) then
        pure
          (Cli_result.error ~command:Command_id.Remove_page mode
             (Error.make Error.Page_not_found "page not found"))
      else
        match uuid_of_entity entity with
        | None ->
            pure
              (Cli_result.error ~command:Command_id.Remove_page mode
                 (Error.make Error.Page_not_found "page not found"))
        | Some uuid ->
            bind (delete_page_uuid ~force invoke_config repo uuid) (fun result ->
                pure
                  (Cli_result.ok ~command:Command_id.Remove_page mode
                     (Raw (page_result_value ~force result)))))

let execute_remove_page_name mode invoke_config repo ~force name =
  let open Cli_effect in
  bind (list_pages invoke_config repo) (fun pages_value ->
      let matches =
        pages_value |> entities_of_value |> Vec.filter (name_matches name)
      in
      if Vec.is_empty matches then
        pure
          (Cli_result.error ~command:Command_id.Remove_page mode
             (Error.make Error.Page_not_found "page not found"))
      else if Vec.length matches > 1 then
        pure
          (Cli_result.error ~command:Command_id.Remove_page mode
             (ambiguous_error Error.Ambiguous_page_name "page" name matches))
      else
        let page = Vec.nth matches 0 in
        match uuid_of_entity page with
        | None ->
            pure
              (Cli_result.error ~command:Command_id.Remove_page mode
                 (Error.make Error.Page_not_found "page not found"))
        | Some uuid ->
            bind (delete_page_uuid ~force invoke_config repo uuid) (fun result ->
                pure
                  (Cli_result.ok ~command:Command_id.Remove_page mode
                     (Raw (page_result_value ~force result)))))

let execute_remove_entity mode invoke_config repo ~command ~list_method
    ~not_found_code ~ambiguous_code ~label ~validate ~id ~name =
  let open Cli_effect in
  let delete entity resolved_name =
    match validate entity with
    | Error err -> pure (Cli_result.error ~command mode err)
    | Ok entity -> (
        match (id_of_entity entity, uuid_of_entity entity) with
        | Some id, Some uuid ->
            bind (delete_page_uuid invoke_config repo uuid) (fun result ->
                pure
                  (Cli_result.ok ~command mode
                     (Raw
                        (entity_result_value result id
                           (target_name label resolved_name entity)))))
        | _ ->
            pure
              (Cli_result.error ~command mode
                 (Error.make not_found_code (label ^ " not found"))))
  in
  match (id, name) with
  | Some id, _ ->
      bind
        (pull invoke_config repo entity_selector (Edn_util.int64 id))
        (fun entity -> delete entity None)
  | None, Some name ->
      bind (list_named_entities invoke_config repo list_method)
        (fun items_value ->
          let matches =
            items_value |> entities_of_value |> Vec.filter (name_matches name)
          in
          if Vec.is_empty matches then
            pure
              (Cli_result.error ~command mode
                 (Error.make not_found_code (label ^ " not found")))
          else if Vec.length matches > 1 then
            pure
              (Cli_result.error ~command mode
                 (ambiguous_error ambiguous_code label name matches))
          else
            let item = Vec.nth matches 0 in
            let lookup_name =
              Option.value
                (Option.map Cli_text.lookup_name (entity_name item))
                ~default:(Cli_text.lookup_name name)
            in
            let lookup =
              vector_vec
                (Vec.of_array
                   [| kw "block/name"; Edn_util.string lookup_name |])
            in
            let resolved_name = entity_name item in
            bind (pull invoke_config repo entity_selector lookup) (fun entity ->
                delete entity resolved_name))
  | None, None ->
      pure
        (Cli_result.error ~command mode
           (Error.make Error.Missing_target (label ^ " name or id is required")))

let execute_with_mode action config mode =
  let open Cli_effect in
  match action with
  | Remove_block { repo; id = Some id; _ } ->
      bind (Server_runtime.ensure_server config repo ~create_empty_db:false)
        (function
        | Error err ->
            pure (Cli_result.error ~command:Command_id.Remove_block mode err)
        | Ok invoke_config -> execute_remove_block_id mode invoke_config repo id)
  | Remove_block { repo; ids; multi_id = true; _ } when not (Vec.is_empty ids)
    ->
      bind (Server_runtime.ensure_server config repo ~create_empty_db:false)
        (function
        | Error err ->
            pure (Cli_result.error ~command:Command_id.Remove_block mode err)
        | Ok invoke_config ->
            execute_remove_block_ids mode invoke_config repo ids)
  | Remove_block { repo; uuid = Some uuid; _ } ->
      bind (Server_runtime.ensure_server config repo ~create_empty_db:false)
        (function
        | Error err ->
            pure (Cli_result.error ~command:Command_id.Remove_block mode err)
        | Ok invoke_config ->
            execute_remove_block_uuid mode invoke_config repo uuid)
  | Remove_block _ ->
      pure
        (Cli_result.error ~command:Command_id.Remove_block mode
           (Error.make Error.Missing_target "block is required"))
  | Remove_asset { repo; target; _ } ->
      bind (Server_runtime.ensure_server config repo ~create_empty_db:false)
        (function
        | Error err ->
            pure (Cli_result.error ~command:Command_id.Remove_asset mode err)
        | Ok invoke_config -> execute_remove_asset mode invoke_config repo target)
  | Remove_page { repo; id = Some id; force; _ } ->
      bind (Server_runtime.ensure_server config repo ~create_empty_db:false)
        (function
        | Error err ->
            pure (Cli_result.error ~command:Command_id.Remove_page mode err)
        | Ok invoke_config ->
            execute_remove_page_id mode invoke_config repo ~force id)
  | Remove_page { repo; page = Some page; force; _ } ->
      bind (Server_runtime.ensure_server config repo ~create_empty_db:false)
        (function
        | Error err ->
            pure (Cli_result.error ~command:Command_id.Remove_page mode err)
        | Ok invoke_config ->
            execute_remove_page_name mode invoke_config repo ~force page)
  | Remove_page _ ->
      pure
        (Cli_result.error ~command:Command_id.Remove_page mode
           (Error.make Error.Missing_page_name "page name or id is required"))
  | Remove_tag { repo; id; name; _ } ->
      bind (Server_runtime.ensure_server config repo ~create_empty_db:false)
        (function
        | Error err ->
            pure (Cli_result.error ~command:Command_id.Remove_tag mode err)
        | Ok invoke_config ->
            execute_remove_entity mode invoke_config repo
              ~command:Command_id.Remove_tag
              ~list_method:(Edn_util.keyword_t "thread-api/cli-list-tags")
              ~not_found_code:Error.Tag_not_found
              ~ambiguous_code:Error.Ambiguous_tag_name ~label:"tag"
              ~validate:validate_tag_target ~id ~name)
  | Remove_property { repo; id; name; _ } ->
      bind (Server_runtime.ensure_server config repo ~create_empty_db:false)
        (function
        | Error err ->
            pure (Cli_result.error ~command:Command_id.Remove_property mode err)
        | Ok invoke_config ->
            execute_remove_entity mode invoke_config repo
              ~command:Command_id.Remove_property
              ~list_method:(Edn_util.keyword_t "thread-api/cli-list-properties")
              ~not_found_code:Error.Property_not_found
              ~ambiguous_code:Error.Ambiguous_property_name ~label:"property"
              ~validate:validate_property_target ~id ~name)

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
          (Vec.of_array
             [|
               "logseq remove block --graph my-graph --id 123";
               "logseq remove block --graph my-graph --id '[123,456]'";
               "logseq remove block --graph my-graph --uuid \
                7f0f4bb3-2e48-4b46-ae0f-18f52ef0f8be";
             |])
        Command_id.Remove_block "Remove blocks";
      meta
        ~examples:
          (Vec.of_array
             [|
               "logseq remove asset --graph my-graph --id 123";
               "logseq remove asset --graph my-graph --uuid \
                7f0f4bb3-2e48-4b46-ae0f-18f52ef0f8be";
             |])
        Remove_asset "Remove an asset from the graph and keep its file for undo";
      meta
        ~examples:
          (Vec.of_array
             [|
               "logseq remove page --graph my-graph --page Home";
               "logseq remove page --graph my-graph --id 123";
               "logseq remove page --graph my-graph --page Home --force";
             |])
        Remove_page "Remove page";
      meta
        ~examples:
          (Vec.singleton "logseq remove tag --graph my-graph --name project")
        Remove_tag "Remove tag";
      meta
        ~examples:
          (Vec.of_array
             [|
               "logseq remove property --graph my-graph --name owner";
               "logseq remove property --graph my-graph --id 321";
             |])
        Remove_property "Remove property";
    |]

let execute action config =
  let (Output.Mode.Packed mode) = Output_mode.for_config config in
  execute_with_mode action config mode

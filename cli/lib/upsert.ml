type mode = Create | Update | Page

type block_opts = {
  id : Cli_primitive.db_id option;
  uuid : Cli_primitive.uuid option;
  target_id : Cli_primitive.db_id option;
  target_uuid : Cli_primitive.uuid option;
  target_page : string option;
  pos : Block.position option;
  content : string option;
  blocks_markdown : string option;
  blocks_file : Cli_primitive.path option;
  dry_run : bool;
  update_tags_edn : string option;
  update_properties_edn : string option;
  remove_tags_edn : string option;
  remove_properties_edn : string option;
}

type page_opts = {
  id : Cli_primitive.db_id option;
  page : string option;
  rename : string option;
  restore : bool;
  update_tags_edn : string option;
  update_properties_edn : string option;
  remove_tags_edn : string option;
  remove_properties_edn : string option;
}

type task_opts = {
  id : Cli_primitive.db_id option;
  uuid : Cli_primitive.uuid option;
  page : string option;
  content : string option;
  target_id : Cli_primitive.db_id option;
  target_uuid : Cli_primitive.uuid option;
  target_page : string option;
  pos : Block.position option;
  status : string option;
  priority : string option;
  scheduled : Js.Date.t option;
  deadline : Js.Date.t option;
  no_status : bool;
  no_priority : bool;
  no_scheduled : bool;
  no_deadline : bool;
  repeat : string option;
  repeat_when : string option;
  no_repeat : bool;
  assignees : string Rrbvec.t;
  no_assignee : bool;
  update_tags_edn : string option;
  update_properties_edn : string option;
  remove_tags_edn : string option;
  remove_properties_edn : string option;
}

type asset_opts = {
  id : Cli_primitive.db_id option;
  uuid : Cli_primitive.uuid option;
  path : Cli_primitive.path option;
  target_id : Cli_primitive.db_id option;
  target_uuid : Cli_primitive.uuid option;
  target_page : string option;
  pos : Block.position option;
  content : string option;
}

type tag_opts = {
  id : Cli_primitive.db_id option;
  name : string option;
  add_properties_edn : string option;
  remove_properties_edn : string option;
  extends_edn : string option;
  remove_extends_edn : string option;
}

type property_opts = {
  id : Cli_primitive.db_id option;
  name : string option;
  kind : Property.kind option;
  cardinality : Property.cardinality option;
  classes_edn : string option;
  ui_position : Property.ui_position option;
  hide : bool option;
  public : bool option;
}

type settings = {
  icon : string option;
  favorite : bool option;
  hide_empty : bool option;
  history : bool option;
  choices : string option;
}

type parsed =
  | Parsed_settings of parsed * settings
  | Parsed_block of block_opts
  | Parsed_page of page_opts
  | Parsed_task of task_opts
  | Parsed_asset of asset_opts
  | Parsed_tag of tag_opts
  | Parsed_property of property_opts

type block_target =
  | Target_id of Cli_primitive.db_id
  | Target_uuid of Cli_primitive.uuid
  | Target_page of string

type block_source =
  | Source_id of Cli_primitive.db_id
  | Source_uuid of Cli_primitive.uuid

type block_create = {
  repo : Cli_primitive.repo;
  graph : Cli_primitive.graph;
  target : block_target;
  pos : Block.position;
  status : Cli_primitive.keyword option;
  tags : Selector.tag Rrbvec.t;
  properties : Property.assignment Rrbvec.t;
  blocks : Block.t Rrbvec.t;
  markdown_blocks : string option;
  update_plan : Property.update_plan;
  dry_run : bool;
}

type block_update = {
  repo : Cli_primitive.repo;
  graph : Cli_primitive.graph;
  source : block_source;
  target : block_target option;
  pos : Block.position option;
  update_tags : Selector.tag Rrbvec.t;
  update_properties : Property.assignment Rrbvec.t;
  remove_tags : Selector.tag Rrbvec.t;
  remove_properties : Property.key Rrbvec.t;
  content : string option;
  source_label : string option;
  target_label : string option;
}

type block_action =
  | Block_create of block_create
  | Block_update of block_update

type choice = Put of string option * string | Drop of string

type changes = {
  properties : (string * Melange_edn_melange.any) Rrbvec.t;
  pin : bool option;
  edits : choice Rrbvec.t;
}

type action =
  | With_settings of action * changes
  | Upsert_block of block_action
  | Upsert_page of {
      repo : Cli_primitive.repo;
      graph : Cli_primitive.graph;
      mode : mode;
      id : Cli_primitive.db_id option;
      page : string option;
      rename : string option;
      restore : bool;
      plan : Property.update_plan;
    }
  | Upsert_task of {
      repo : Cli_primitive.repo;
      graph : Cli_primitive.graph;
      mode : mode;
      id : Cli_primitive.db_id option;
      uuid : Cli_primitive.uuid option;
      page : string option;
      create_action : block_create option;
      update_properties : Property.assignment Rrbvec.t;
      clear_properties : Property.key Rrbvec.t;
      status_input : string option;
      repeat_when : string option;
      assignees : string Rrbvec.t;
      plan : Property.update_plan;
    }
  | Upsert_asset of {
      repo : Cli_primitive.repo;
      graph : Cli_primitive.graph;
      mode : mode;
      id : Cli_primitive.db_id option;
      uuid : Cli_primitive.uuid option;
      path : Cli_primitive.path option;
      content : string option;
      create_action : block_create option;
    }
  | Upsert_tag of {
      repo : Cli_primitive.repo;
      graph : Cli_primitive.graph;
      mode : mode;
      id : Cli_primitive.db_id option;
      name : string option;
      add_properties : Property.key Rrbvec.t;
      remove_properties : Property.key Rrbvec.t;
      extends : Selector.tag Rrbvec.t;
      remove_extends : Selector.tag Rrbvec.t;
    }
  | Upsert_property of {
      repo : Cli_primitive.repo;
      graph : Cli_primitive.graph;
      mode : mode;
      id : Cli_primitive.db_id option;
      name : string option;
      schema : Property.schema;
      classes : Selector.tag Rrbvec.t option;
    }

let update_mode (opts : block_opts) =
  Option.is_some opts.id || Option.is_some opts.uuid

let normalize_tag_name value =
  let value = String.trim value in
  let rec drop_hash idx =
    if idx < String.length value && value.[idx] = '#' then drop_hash (idx + 1)
    else idx
  in
  let start = drop_hash 0 in
  let value =
    String.sub value start (String.length value - start) |> String.trim
  in
  if value = "" then None else Some value

let strip_keyword_prefix value =
  if String.length value > 0 && value.[0] = ':' then
    String.sub value 1 (String.length value - 1)
  else value

let nonempty_trimmed = function
  | Some value ->
      let value = String.trim value in
      if value = "" then None else Some value
  | None -> None

let count_present values =
  Vec.fold_left
    (fun count -> function Some _ -> count + 1 | None -> count)
    0 values

let invalid_uuid_option option_name = function
  | Some value when not (Cli_primitive.is_uuid_string (String.trim value)) ->
      Some ("Option " ^ option_name ^ " must be a valid UUID string")
  | _ -> None

let first_error values = Vec.find_map Fun.id values

let invalid_uuid_options = function
  | Parsed_block opts ->
      first_error
        (Vec.of_array
           [|
             invalid_uuid_option "uuid" opts.uuid;
             invalid_uuid_option "target-uuid" opts.target_uuid;
           |])
  | Parsed_task opts ->
      first_error
        (Vec.of_array
           [|
             invalid_uuid_option "uuid" opts.uuid;
             invalid_uuid_option "target-uuid" opts.target_uuid;
           |])
  | Parsed_asset opts ->
      first_error
        (Vec.of_array
           [|
             invalid_uuid_option "uuid" opts.uuid;
             invalid_uuid_option "target-uuid" opts.target_uuid;
           |])
  | _ -> None

let update_opts_of_block_opts (opts : block_opts) : Update.opts =
  {
    id = opts.id;
    uuid = opts.uuid;
    target_id = opts.target_id;
    target_uuid = opts.target_uuid;
    target_page = opts.target_page;
    pos = opts.pos;
    status = None;
    content = opts.content;
    update_tags_edn = opts.update_tags_edn;
    update_properties_edn = opts.update_properties_edn;
    remove_tags_edn = opts.remove_tags_edn;
    remove_properties_edn = opts.remove_properties_edn;
    blocks_markdown = opts.blocks_markdown;
    blocks_file = opts.blocks_file;
  }

let classes_only_valid_for_node_message =
  "--classes is only valid for node properties"

let is_node_kind kind =
  strip_keyword_prefix (Property.string_of_kind kind) = "node"

let invalid_options = function
  | Parsed_block opts when update_mode opts ->
      if opts.dry_run then Some "--dry-run is only for create mode"
      else Update.invalid_options (update_opts_of_block_opts opts)
  | Parsed_block opts
    when (not (update_mode opts))
         && (Option.is_some opts.remove_tags_edn
            || Option.is_some opts.remove_properties_edn) ->
      Some "--remove-tags and --remove-properties are only for update mode"
  | Parsed_page opts
    when count_present
           (Vec.of_array
              [|
                Option.map Int64.to_string opts.id; nonempty_trimmed opts.page;
              |])
         > 1 ->
      Some "only one of --id or --page is allowed"
  | Parsed_page { page = Some page; _ } when String.trim page = "" ->
      Some "page must be non-empty"
  | Parsed_page { rename = Some rename; _ } when String.trim rename = "" ->
      Some "rename must be non-empty"
  | Parsed_page { id = None; page = None; rename = Some _; _ } ->
      Some "--rename requires --id or --page"
  | Parsed_tag { name = Some name; _ } when normalize_tag_name name = None ->
      Some "tag name must not be blank"
  | Parsed_property { name = Some name; _ } when String.trim name = "" ->
      Some "name must be non-empty"
  | Parsed_property { classes_edn = Some _; kind = Some kind; _ }
    when not (is_node_kind kind) ->
      Some classes_only_valid_for_node_message
  | Parsed_asset opts ->
      let path = nonempty_trimmed opts.path in
      let target_page = nonempty_trimmed opts.target_page in
      let target_selectors =
        Vec.of_array
          [|
            Option.map Int64.to_string opts.target_id;
            opts.target_uuid;
            target_page;
          |]
      in
      let update_mode = Option.is_some opts.id || Option.is_some opts.uuid in
      if Option.is_some opts.id && Option.is_some opts.uuid then
        Some "only one of --id or --uuid is allowed"
      else if update_mode && Option.is_some path then
        Some "--path is only valid in create mode"
      else if (not update_mode) && Option.is_none path then
        Some "--path is required in create mode"
      else if count_present target_selectors > 1 then
        Some
          "only one of --target-id, --target-uuid, or --target-page is allowed"
      else if
        update_mode
        && (count_present target_selectors > 0 || Option.is_some opts.pos)
      then Some "--target-* and --pos are only valid in create mode"
      else if Option.is_some opts.pos && count_present target_selectors = 0 then
        Some "--pos is only valid when a target option is provided"
      else if opts.pos = Some Block.Sibling && Option.is_some target_page then
        Some "--pos sibling is only valid for block targets"
      else None
  | Parsed_task opts ->
      let uuid = nonempty_trimmed opts.uuid in
      let page = nonempty_trimmed opts.page in
      let content = nonempty_trimmed opts.content in
      let target_page = nonempty_trimmed opts.target_page in
      let status = nonempty_trimmed opts.status in
      let priority = nonempty_trimmed opts.priority in
      let selectors =
        Vec.of_array [| Option.map Int64.to_string opts.id; uuid; page |]
      in
      let target_selectors =
        Vec.of_array
          [|
            Option.map Int64.to_string opts.target_id;
            opts.target_uuid;
            target_page;
          |]
      in
      let selector_mode = count_present selectors > 0 in
      if count_present selectors > 1 then
        Some "only one of --id, --uuid, or --page is allowed"
      else if Option.is_some page && Option.is_some content then
        Some "--content and --page are mutually exclusive"
      else if
        (Option.is_some opts.id || Option.is_some uuid)
        && Option.is_some content
      then Some "--content is only valid when creating a block task"
      else if count_present target_selectors > 1 then
        Some
          "only one of --target-id, --target-uuid, or --target-page is allowed"
      else if
        selector_mode
        && (count_present target_selectors > 0 || Option.is_some opts.pos)
      then
        Some
          "--target-* and --pos are only valid when creating a block task with \
           --content"
      else if Option.is_some opts.pos && count_present target_selectors = 0 then
        Some "--pos is only valid when a target option is provided"
      else if opts.pos = Some Block.Sibling && Option.is_some target_page then
        Some "--pos sibling is only valid for block targets"
      else if Option.is_some status && opts.no_status then
        Some "--status and --no-status are mutually exclusive"
      else if Option.is_some priority && opts.no_priority then
        Some "--priority and --no-priority are mutually exclusive"
      else if Option.is_some opts.scheduled && opts.no_scheduled then
        Some "--scheduled and --no-scheduled are mutually exclusive"
      else if Option.is_some opts.deadline && opts.no_deadline then
        Some "--deadline and --no-deadline are mutually exclusive"
      else if opts.no_assignee && not (Vec.is_empty opts.assignees) then
        Some "--assignee and --no-assignee are mutually exclusive"
      else if opts.no_repeat && List.exists Option.is_some
          [opts.repeat; opts.repeat_when] then
        Some "--no-repeat conflicts with repeat settings"
      else None
  | _ -> None

let rec command_id = function
  | Parsed_settings (base, _) -> command_id base
  | Parsed_block _ -> Command_id.Upsert_block
  | Parsed_page _ -> Upsert_page
  | Parsed_task _ -> Upsert_task
  | Parsed_asset _ -> Upsert_asset
  | Parsed_tag _ -> Upsert_tag
  | Parsed_property _ -> Upsert_property

let validate_parsed parsed =
  match invalid_uuid_options parsed with
  | Some message -> Error (Error.invalid_options message)
  | None -> (
      match invalid_options parsed with
      | Some message -> Error (Error.invalid_options message)
      | None -> Ok ())

let repo_or_error config =
  match config.Cli_config.repo with
  | Some repo -> Ok (repo, Cli_config.repo_to_graph repo)
  | None -> Error (Error.missing_repo "repo is required for upsert")

let default_journal_title () =
  let year, month, day = Time.local_date (Time.now ()) in
  Add.journal_title year month day

let block_target_of_parts target_id target_uuid target_page =
  match
    (target_id, nonempty_trimmed target_uuid, nonempty_trimmed target_page)
  with
  | Some id, None, None -> Ok (Target_id id)
  | None, Some uuid, None -> Ok (Target_uuid uuid)
  | None, None, Some page -> Ok (Target_page page)
  | None, None, None ->
      Error (Error.make Error.Missing_target "target page or block is required")
  | _ ->
      Error
        (Error.invalid_options
           "only one of --target-id, --target-uuid, or --target-page is allowed")

let optional_block_target_of_parts target_id target_uuid target_page =
  match
    (target_id, nonempty_trimmed target_uuid, nonempty_trimmed target_page)
  with
  | None, None, None -> Ok None
  | Some id, None, None -> Ok (Some (Target_id id))
  | None, Some uuid, None -> Ok (Some (Target_uuid uuid))
  | None, None, Some page -> Ok (Some (Target_page page))
  | _ ->
      Error
        (Error.invalid_options
           "only one of --target-id, --target-uuid, or --target-page is allowed")

let add_action_of_block_create (action : block_create) : Add.action =
  let target_id, target_uuid, target_page_name =
    match action.target with
    | Target_id id -> (Some id, None, None)
    | Target_uuid uuid -> (None, Some uuid, None)
    | Target_page page -> (None, None, Some page)
  in
  {
    Add.repo = action.repo;
    graph = action.graph;
    target_id;
    target_uuid;
    target_page_name;
    pos = action.pos;
    status = action.status;
    tags = action.tags;
    properties = action.properties;
    blocks = action.blocks;
    markdown_blocks = action.markdown_blocks;
  }

let block_create_of_add_action ~update_plan ~dry_run (action : Add.action) =
  Error.map
    (fun target ->
      {
        repo = action.repo;
        graph = action.graph;
        target;
        pos = action.pos;
        status = action.status;
        tags = action.tags;
        properties = action.properties;
        blocks = action.blocks;
        markdown_blocks = action.Add.markdown_blocks;
        update_plan;
        dry_run;
      })
    (block_target_of_parts action.target_id action.target_uuid
       action.target_page_name)

let block_update_of_update_action (action : Update.action) =
  let source =
    match (action.id, action.uuid) with
    | Some id, None -> Ok (Source_id id)
    | None, Some uuid -> Ok (Source_uuid uuid)
    | _ -> Error (Error.make Error.Missing_source "source block is required")
  in
  Error.bind source (fun source ->
      Error.map
        (fun target ->
          {
            repo = action.repo;
            graph = action.graph;
            source;
            target;
            pos = action.pos;
            update_tags = action.update_tags;
            update_properties = action.update_properties;
            remove_tags = action.remove_tags;
            remove_properties = action.remove_properties;
            content = action.content;
            source_label = action.source_label;
            target_label = action.target_label;
          })
        (optional_block_target_of_parts action.target_id action.target_uuid
           action.target_page))

let update_action_of_block_update (action : block_update) : Update.action =
  let id, uuid =
    match action.source with
    | Source_id id -> (Some id, None)
    | Source_uuid uuid -> (None, Some uuid)
  in
  let target_id, target_uuid, target_page =
    match action.target with
    | None -> (None, None, None)
    | Some (Target_id id) -> (Some id, None, None)
    | Some (Target_uuid uuid) -> (None, Some uuid, None)
    | Some (Target_page page) -> (None, None, Some page)
  in
  {
    Update.repo = action.repo;
    graph = action.graph;
    id;
    uuid;
    target_id;
    target_uuid;
    target_page;
    pos = action.pos;
    update_tags = action.update_tags;
    update_properties = action.update_properties;
    remove_tags = action.remove_tags;
    remove_properties = action.remove_properties;
    content = action.content;
    source_label = action.source_label;
    target_label = action.target_label;
  }

let normalize_page_name_input value =
  let value = String.trim value in
  if value = "" then None else Some value

let parse_tag_schema_properties opts =
  Error.bind
    (Update.parse_property_keys_edn ~label:"add-properties" opts.add_properties_edn)
    (fun add_properties ->
      Error.bind
        (Update.parse_property_keys_edn ~label:"remove-properties"
           opts.remove_properties_edn) (fun remove_properties ->
          Error.bind (Update.parse_tags_edn ~label:"extends" opts.extends_edn)
            (fun extends ->
              Error.map
                (fun remove_extends ->
                  (add_properties, remove_properties, extends, remove_extends))
                (Update.parse_tags_edn ~label:"remove-extends" opts.remove_extends_edn))))

let build_tag repo graph (opts : tag_opts) =
  Error.bind (parse_tag_schema_properties opts)
    (fun (add_properties, remove_properties, extends, remove_extends) ->
      match (opts.id, Option.bind opts.name normalize_tag_name) with
      | Some id, name ->
          Ok
            (Upsert_tag
               {
                 repo;
                 graph;
                 mode = Update;
                 id = Some id;
                 name;
                 add_properties;
                 remove_properties;
                 extends;
                 remove_extends;
               })
      | None, Some name ->
          Ok
            (Upsert_tag
               {
                 repo;
                 graph;
                 mode = Create;
                 id = None;
                 name = Some name;
                 add_properties;
                 remove_properties;
                 extends;
                 remove_extends;
               })
      | None, None ->
          Error (Error.make Error.Missing_tag_name "tag name is required"))

let build_page repo graph (opts : page_opts) =
  Error.bind
    (Update.parse_update_plan ~update_tags_edn:opts.update_tags_edn
       ~remove_tags_edn:opts.remove_tags_edn
       ~update_properties_edn:opts.update_properties_edn
       ~remove_properties_edn:opts.remove_properties_edn)
    (fun plan ->
      match (opts.id, Option.bind opts.page normalize_page_name_input) with
      | Some id, page ->
          Ok
            (Upsert_page
               {
                 repo;
                 graph;
                 mode = Update;
                 id = Some id;
                 page;
                 rename = opts.rename;
                 restore = opts.restore;
                 plan;
               })
      | None, Some page ->
          Ok
            (Upsert_page
               {
                 repo;
                 graph;
                 mode = (if Option.is_some opts.rename then Update else Create);
                 id = None;
                 page = Some page;
                 rename = opts.rename;
                 restore = opts.restore;
                 plan;
               })
      | None, None ->
          Error (Error.make Error.Missing_page_name "page name is required"))

let schema_of_property_opts (opts : property_opts) =
  {
    Property.kind = opts.kind;
    cardinality = opts.cardinality;
    ui_position = opts.ui_position;
    hidden = opts.hide;
    public = opts.public;
  }

let normalize_property_name value =
  let value = String.trim value in
  if value = "" then None else Some value

let parse_property_classes_edn = function
  | None -> Ok None
  | Some _ as value ->
      Error.map (fun tags -> Some tags) (Update.parse_tags_edn ~label:"classes" value)

let build_property repo graph (opts : property_opts) =
  let schema = schema_of_property_opts opts in
  Error.bind (parse_property_classes_edn opts.classes_edn) (fun classes ->
      match (opts.id, Option.bind opts.name normalize_property_name) with
      | Some id, name ->
          Ok
            (Upsert_property
               { repo; graph; mode = Update; id = Some id; name; schema; classes })
      | None, Some name ->
          Ok
            (Upsert_property
               {
                 repo;
                 graph;
                 mode = Create;
                 id = None;
                 name = Some name;
                 schema;
                 classes;
               })
      | None, None ->
          Error
            (Error.make Error.Missing_property_name "property name is required"))

let normalize_content value =
  let value = String.trim value in
  if value = "" then None else Some value

let normalize_priority value =
  match String.lowercase_ascii (String.trim value) with
  | "low" -> Some (Edn_util.keyword_t "logseq.property/priority.low")
  | "medium" -> Some (Edn_util.keyword_t "logseq.property/priority.medium")
  | "high" -> Some (Edn_util.keyword_t "logseq.property/priority.high")
  | "urgent" -> Some (Edn_util.keyword_t "logseq.property/priority.urgent")
  | _ -> None

let invalid_priority_message value =
  "Invalid value for option :priority: " ^ value
  ^ ". Available values: low, medium, high, urgent"

let build_single_block_create repo ~target_id ~target_uuid ~target_page ~pos
    ~content =
  let add_opts =
    {
      Add.target_id;
      target_uuid;
      target_page_name = target_page;
      pos;
      status = None;
      tags_edn = None;
      properties_edn = None;
      content = Some content;
      blocks_markdown = None;
      blocks_file = None;
    }
  in
  Error.bind (Add.build_add_block_action add_opts Vec.empty repo)
    (block_create_of_add_action ~update_plan:Property.empty_update_plan
       ~dry_run:false)

let build_asset repo graph (opts : asset_opts) =
  let content = Option.bind opts.content normalize_content in
  match (opts.id, opts.uuid, opts.path) with
  | Some id, None, _ ->
      Ok
        (Upsert_asset
           {
             repo;
             graph;
             mode = Update;
             id = Some id;
             uuid = None;
             path = None;
             content;
             create_action = None;
           })
  | None, Some uuid, _ ->
      Ok
        (Upsert_asset
           {
             repo;
             graph;
             mode = Update;
             id = None;
             uuid = Some uuid;
             path = None;
             content;
             create_action = None;
           })
  | None, None, Some path ->
      let title =
        match content with
        | Some content -> content
        | None -> Filename.basename path
      in
      Error.map
        (fun create_action ->
          Upsert_asset
            {
              repo;
              graph;
              mode = Create;
              id = None;
              uuid = None;
              path = Some path;
              content = Some title;
              create_action = Some create_action;
            })
        (build_single_block_create repo ~target_id:opts.target_id
           ~target_uuid:opts.target_uuid ~target_page:opts.target_page
           ~pos:opts.pos ~content:title)
  | None, None, None ->
      Error
        (Error.make Error.Missing_asset_selector
           "asset id, uuid, or path is required")
  | Some _, Some _, _ ->
      Error (Error.invalid_options "only one of --id or --uuid is allowed")

let repeat_key field = "logseq.property.repeat/" ^ field

let build_task_action repo graph (opts : task_opts) plan =
  let priority = Option.bind opts.priority normalize_priority in
  let interval = Option.bind opts.repeat Time.parse_repeat_interval in
  match opts.priority, priority, opts.repeat, interval with
  | Some value, None, _, _ ->
      Error (Error.invalid_options (invalid_priority_message value))
  | _, _, Some _, None ->
      Error (Error.invalid_options "--repeat expects a positive interval such as +1w, ++1w, .+1w or 1w")
  | _ -> (
      let assignee = Property.Key_ident (Edn_util.keyword_t "logseq.property/assignee") in
      let clear_properties =
        let properties = if opts.no_assignee then Vec.singleton assignee else Vec.empty in
        let properties =
          if opts.no_repeat then Vec.push_back properties
              (Property.Key_ident (Edn_util.keyword_t (repeat_key "temporal-property")))
          else properties
        in
        let properties =
          if opts.no_status then
            Vec.push_back properties
              (Property.Key_ident (Edn_util.keyword_t "logseq.property/status"))
          else properties
        in
        let properties =
          if opts.no_priority then
            Vec.push_back properties
              (Property.Key_ident
                 (Edn_util.keyword_t "logseq.property/priority"))
          else properties
        in
        let properties =
          if opts.no_scheduled then
            Vec.push_back properties
              (Property.Key_ident
                 (Edn_util.keyword_t "logseq.property/scheduled"))
          else properties
        in
        let properties =
          if opts.no_deadline then
            Vec.push_back properties
              (Property.Key_ident
                 (Edn_util.keyword_t "logseq.property/deadline"))
          else properties
        in
        properties
      in
      let update_properties =
        let properties = Vec.empty in
        let properties =
          match priority with
          | Some priority ->
              Vec.push_back properties
                {
                  Property.key =
                    Property.Key_ident
                      (Edn_util.keyword_t "logseq.property/priority");
                  value = Edn_util.any priority;
                }
          | None -> properties
        in
        let properties =
          match opts.scheduled with
          | Some scheduled ->
              Vec.push_back properties
                {
                  Property.key =
                    Property.Key_ident
                      (Edn_util.keyword_t "logseq.property/scheduled");
                  value = Edn_util.int64 (Int64.of_float (Js.Date.getTime scheduled));
                }
          | None -> properties
        in
        let properties =
          match opts.deadline with
          | Some deadline ->
              Vec.push_back properties
                {
                  Property.key =
                    Property.Key_ident
                      (Edn_util.keyword_t "logseq.property/deadline");
                  value = Edn_util.int64 (Int64.of_float (Js.Date.getTime deadline));
                }
          | None -> properties
        in
        properties
      in
      let set_repeat field value properties =
        let key = Property.Key_ident (Edn_util.keyword_t (repeat_key field)) in
        Vec.push_back properties { Property.key; value }
      in
      let update_properties =
        match interval with
        | Some (prefix, frequency, unit_name) ->
            update_properties
            |> set_repeat "repeated?" (Edn_util.bool true)
            |> set_repeat "recur-frequency" (Edn_util.int frequency)
            |> set_repeat "recur-unit" (Edn_util.keyword (repeat_key ("recur-unit." ^ unit_name)))
            |> (fun properties ->
                 match prefix with
                 | None -> properties
                 | Some (_, kind) ->
                     set_repeat "repeat-type"
                       (Edn_util.keyword (repeat_key ("repeat-type." ^ kind))) properties)
        | None when opts.no_repeat -> set_repeat "repeated?" (Edn_util.bool false) update_properties
        | None -> update_properties
      in
      let task mode create_action =
        Upsert_task
          {
            repo;
            graph;
            mode;
            id = opts.id;
            uuid = opts.uuid;
            page = opts.page;
            create_action;
            update_properties;
            clear_properties;
            status_input = opts.status;
            repeat_when = opts.repeat_when;
            assignees = Add.unique opts.assignees;
            plan;
          }
      in
      match (opts.page, opts.id, opts.uuid, opts.content) with
      | Some page, None, None, _ when String.trim page <> "" ->
          Ok (task Page None)
      | None, Some _, None, _ | None, None, Some _, _ -> Ok (task Update None)
      | None, None, None, Some content when String.trim content <> "" ->
          let target_page =
            match (opts.target_id, opts.target_uuid, opts.target_page) with
            | None, None, None -> Some (default_journal_title ())
            | _ -> opts.target_page
          in
          Error.map
            (fun create_action -> task Create (Some create_action))
            (build_single_block_create repo ~target_id:opts.target_id
               ~target_uuid:opts.target_uuid ~target_page ~pos:opts.pos ~content)
      | _ -> Error (Error.make Error.Missing_target "block or page is required")
      )

let build_task repo graph (opts : task_opts) =
  Error.bind
    (Update.parse_update_plan ~update_tags_edn:opts.update_tags_edn
       ~remove_tags_edn:opts.remove_tags_edn
       ~update_properties_edn:opts.update_properties_edn
       ~remove_properties_edn:opts.remove_properties_edn)
    (build_task_action repo graph opts)

let build_block repo (opts : block_opts) =
  Error.bind
    (Update.parse_update_plan ~update_tags_edn:opts.update_tags_edn
       ~remove_tags_edn:opts.remove_tags_edn
       ~update_properties_edn:opts.update_properties_edn
       ~remove_properties_edn:opts.remove_properties_edn)
    (fun plan ->
      if update_mode opts then
        Error.bind
          (Update.build_action_with_plan (update_opts_of_block_opts opts) repo plan)
          (fun action ->
            Error.map
              (fun action -> Upsert_block (Block_update action))
              (block_update_of_update_action action))
      else
        let target_page =
          match
            ( opts.target_id,
              nonempty_trimmed opts.target_uuid,
              nonempty_trimmed opts.target_page )
          with
          | None, None, None -> Some (default_journal_title ())
          | _ -> opts.target_page
        in
        let add_opts =
          {
            Add.target_id = opts.target_id;
            target_uuid = opts.target_uuid;
            target_page_name = target_page;
            pos = opts.pos;
            status = None;
            tags_edn = None;
            properties_edn = None;
            content = opts.content;
            blocks_markdown = opts.blocks_markdown;
            blocks_file = opts.blocks_file;
          }
        in
        Error.bind (Add.build_add_block_action add_opts Vec.empty repo)
          (fun action ->
            Error.map
              (fun action -> Upsert_block (Block_create action))
              (block_create_of_add_action ~update_plan:plan
                 ~dry_run:opts.dry_run action)))

let parse_settings (settings : settings) parsed =
  let invalid message = raise (Invalid_argument message) in
  let read label text =
    match edn_value_of_string ~label text with Ok value -> value | Error e -> invalid e.message in
  let label value = match Edn_util.as_string value with
    | Some text when String.trim text <> "" -> String.trim text
    | _ -> invalid "Choice labels must be non-empty strings" in
  let icon text =
    let value = read "icon" text in
    match Option.bind (Edn_util.get value "type") Edn_util.as_keyword,
          Option.bind (Edn_util.get value "id") Edn_util.as_string with
    | Some ("emoji" | "tabler-icon"), Some id when String.trim id <> "" -> value
    | _ -> invalid "Expected --icon '{:type :emoji :id \"books\"}' or a :tabler-icon map" in
  let choices text =
    let values = match Edn_util.as_vector (read "choices" text) with
      | Some values when not (Vec.is_empty values) -> values
      | _ -> invalid "Expected a non-empty --choices vector" in
    let seen = Hashtbl.create 16 in
    let unique value =
      let name = label value in
      if Hashtbl.mem seen name then invalid ("Duplicate choice " ^ name);
      Hashtbl.add seen name ();
      name in
    Vec.map (fun item ->
      match Edn_util.get item "from", Edn_util.get item "value", Edn_util.get item "remove" with
      | Some before, Some after, None -> Put (Some (unique before), unique after)
      | None, None, Some old -> Drop (unique old)
      | None, None, None -> Put (None, unique item)
      | _ -> invalid "Use a string, {:from old :value new} or {:remove old}") values in
  try
    let properties = Vec.empty in
    let icon = Option.map icon settings.icon in
    let with_icon existing value =
      let props = match existing with
        | None -> Edn_util.map_vec Vec.empty
        | Some text -> read "update-properties" text in
      if Option.is_none (Edn_util.as_map props) || Option.is_some (Edn_util.get props "logseq.property/icon")
      then invalid "Expected a property map without a second icon";
      Some (Melange_edn_melange.to_edn_string (Edn_util.assoc "logseq.property/icon" value props)) in
    let parsed, properties = match parsed, icon with
      | Parsed_block opts, Some value ->
          Parsed_block { opts with update_properties_edn = with_icon opts.update_properties_edn value }, properties
      | Parsed_page opts, Some value ->
          Parsed_page { opts with update_properties_edn = with_icon opts.update_properties_edn value }, properties
      | _, Some value -> parsed, Vec.singleton ("logseq.property/icon", value)
      | _, None -> parsed, properties in
    let add key value acc = match value with
      | None -> acc | Some flag -> Vec.push_back acc (key, Edn_util.bool flag) in
    let properties = properties
      |> add "logseq.property/hide-empty-value" settings.hide_empty
      |> add "logseq.property/enable-history?" settings.history in
    let edits = Option.fold ~none:Vec.empty ~some:choices settings.choices in
    (match parsed with
     | Parsed_property {kind=Some kind; _} when not (Vec.is_empty edits) && kind <> Property.Default ->
         invalid "Choices require a default property"
     | _ -> ());
    Ok (parsed, { properties; pin = settings.favorite; edits })
  with Invalid_argument message -> Error (Error.invalid_options message)

let rec build ?registry:_ config globals parsed =
  Error.bind (validate_parsed parsed) (fun () ->
      Error.bind (repo_or_error config) (fun (repo, graph) ->
          match parsed with
          | Parsed_settings (base, settings) ->
              Error.bind (parse_settings settings base) (fun (parsed, changes) ->
                Error.map (fun action ->
                  if Vec.is_empty changes.properties && changes.pin = None && Vec.is_empty changes.edits
                  then action else With_settings (action, changes))
                  (build config globals parsed))
          | Parsed_block opts -> build_block repo opts
          | Parsed_page opts -> build_page repo graph opts
          | Parsed_tag opts -> build_tag repo graph opts
          | Parsed_property opts -> build_property repo graph opts
          | Parsed_asset opts -> build_asset repo graph opts
          | Parsed_task opts -> build_task repo graph opts))

let kw value = Edn_util.keyword value
let vector_vec values = Edn_util.vector_vec values
let tag_selector =
  vector_vec
    (Vec.of_array
       [|
         kw "db/ident";
         kw "logseq.property/deleted-at";
         kw "db/id";
         kw "block/uuid";
         kw "block/name";
         kw "block/title";
         Edn_util.map_vec
           (Vec.of_array
              [|
                (kw "block/tags", vector_vec (Vec.of_array [| kw "db/ident" |]));
              |]);
       |])

let page_selector =
  vector_vec
    (Vec.of_array
       [|
         kw "db/id";
         kw "block/uuid";
         kw "block/name";
         kw "block/title";
         kw "logseq.property/type";
         Edn_util.map_vec (Vec.singleton (kw "block/tags", vector_vec (Vec.singleton (kw "db/ident"))));
         kw "logseq.property/deleted-at";
       |])

let property_selector =
  vector_vec
    (Vec.of_array
       [|
         kw "logseq.property/deleted-at";
         kw "db/cardinality";
         kw "logseq.property/built-in?";
         kw "db/id";
         kw "db/ident";
         kw "block/uuid";
         kw "block/name";
         kw "block/title";
         kw "db/valueType";
         kw "logseq.property/type";
       |])

let asset_selector =
  vector_vec
    (Vec.of_array
       [|
         kw "db/id";
         kw "block/uuid";
         kw "block/title";
         kw "logseq.property/deleted-at";
         Edn_util.map_vec
           (Vec.of_array
              [|
                (kw "block/tags", vector_vec (Vec.of_array [| kw "db/ident" |]));
              |]);
       |])

let task_selector =
  vector_vec
    (Vec.of_array
       [| kw "db/id"; kw "block/uuid"; kw "block/name"; kw "block/title";
          kw "logseq.property/scheduled"; kw "logseq.property/deadline";
          kw (repeat_key "repeated?") |])

let result_ids ids =
  Edn_util.map_vec
    (Vec.of_array
       [|
         ( kw "result",
           Edn_util.vector_vec (ids |> Vec.map (fun id -> Edn_util.int64 id)) );
       |])

let rec mkdir_p path =
  if path = "" || path = Filename.dirname path || Cli_unix.file_exists path then
    ()
  else (
    mkdir_p (Filename.dirname path);
    Cli_unix.mkdir path 0o755)

let copy_file source destination =
  mkdir_p (Filename.dirname destination);
  Cli_unix.copy_file source destination

let pull_entity_by_id config repo selector id =
  Transport.thread_api_pull config ~repo
    ~selector:(Edn_util.expect_vector_t "upsert pull selector" selector)
    ~lookup:(Edn_util.int64 id)

let pull_entity_by_lookup config repo selector lookup =
  Transport.thread_api_pull config ~repo
    ~selector:(Edn_util.expect_vector_t "upsert pull selector" selector)
    ~lookup

let rec first_entity value =
  match Edn_util.as_seq value with
  | Some values when not (Vec.is_empty values) ->
      first_entity (Vec.peek_front values)
  | _ -> (
      match Edn_util.as_map value with
      | Some _ -> Some value
      | None -> None)

let id_of_entity value = Edn_util.get_int64 value "db/id"

let uuid_of_entity value =
  Option.bind (Edn_util.get value "block/uuid") Edn_util.as_string_like

let name_of_entity value = Edn_util.get_string value "block/name"

let tag_entity value =
  match Option.bind (Edn_util.get value "block/tags") Edn_util.as_seq with
  | Some tags ->
      Vec.exists
        (fun tag ->
          match
            Option.bind (Edn_util.get tag "db/ident") Edn_util.as_string_like
          with
          | Some ident -> strip_keyword_prefix ident = "logseq.class/Tag"
          | _ -> false)
        tags
  | _ -> false

let property_entity value =
  Option.is_some (Edn_util.get value "logseq.property/type")

let asset_entity value =
  match Option.bind (Edn_util.get value "block/tags") Edn_util.as_seq with
  | Some tags ->
      Vec.exists
        (fun tag ->
          match
            Option.bind (Edn_util.get tag "db/ident") Edn_util.as_string_like
          with
          | Some ident -> strip_keyword_prefix ident = "logseq.class/Asset"
          | _ -> false)
        tags
  | _ -> false

let ident_of_entity value =
  Option.bind (Edn_util.get value "db/ident") Edn_util.as_keyword_t

let lookup_of_tag = function
  | Selector.Tag_id id -> Edn_util.int64 id
  | Tag_name name -> Edn_util.string (Cli_text.lookup_name name)
  | Tag_ident ident -> Edn_util.any ident
  | Tag_uuid uuid ->
      vector_vec (Vec.of_array [| kw "block/uuid"; Edn_util.uuid uuid |])

let apply_outliner_ops config repo ops =
  Add.apply_outliner_ops config repo (Add.resolve_named_inputs ops)

let create_page_op ?(is_tag = false) name uuid =
  let options = Vec.singleton (kw "uuid", Edn_util.uuid uuid) in
  let options =
    if is_tag then Vec.push_back options (kw "class?", Edn_util.bool true)
    else options
  in
  let options = Edn_util.map_vec options in
  vector_vec
    (Vec.of_array
       [|
         kw "create-page";
         vector_vec (Vec.of_array [| Edn_util.string name; options |]);
       |])

let rename_page_op uuid name =
  vector_vec
    (Vec.of_array
       [|
         kw "rename-page";
         vector_vec
           (Vec.of_array [| Edn_util.uuid uuid; Edn_util.string name |]);
       |])

let value_of_kind kind = Edn_util.keyword (Property.string_of_kind kind)

let value_of_cardinality = function
  | Property.One -> Edn_util.keyword "db.cardinality/one"
  | Many -> Edn_util.keyword "db.cardinality/many"

let value_of_schema ?class_ids (schema : Property.schema) =
  let fields = Vec.empty in
  let fields =
    match schema.kind with
    | Some kind ->
        Vec.push_back fields (kw "logseq.property/type", value_of_kind kind)
    | None -> fields
  in
  let fields =
    match schema.cardinality with
    | Some cardinality ->
        Vec.push_back fields
          (kw "db/cardinality", value_of_cardinality cardinality)
    | None -> fields
  in
  let fields =
    match schema.ui_position with
    | Some position ->
        Vec.push_back fields
          ( kw "logseq.property/ui-position",
            kw (Property.string_of_ui_position position) )
    | None -> fields
  in
  let fields =
    match schema.hidden with
    | Some hidden ->
        Vec.push_back fields (kw "logseq.property/hide?", Edn_util.bool hidden)
    | None -> fields
  in
  let fields =
    match schema.public with
    | Some public ->
        Vec.push_back fields (kw "logseq.property/public?", Edn_util.bool public)
    | None -> fields
  in
  let fields =
    match class_ids with
    | Some ids ->
        Vec.push_back fields
          ( kw "logseq.property/classes",
            Edn_util.set_vec (Vec.map Edn_util.int64 ids) )
    | None -> fields
  in
  Edn_util.map_vec fields

let schema_empty (schema : Property.schema) =
  schema.kind = None && schema.cardinality = None && schema.hidden = None
  && schema.public = None && schema.ui_position = None

let upsert_property_op ?(opts = Edn_util.map_vec Vec.empty) ?class_ids ident
    schema =
  let ident =
    match ident with Some ident -> Edn_util.any ident | None -> Edn_util.nil
  in
  Edn_util.vector_vec
    (Vec.of_array
       [|
         kw "upsert-property";
         Edn_util.vector_vec
           (Vec.of_array
              [| ident; value_of_schema ?class_ids schema; opts |]);
       |])

let upsert_property config repo ?opts ?class_ids ident schema =
  apply_outliner_ops config repo
    (Vec.singleton (upsert_property_op ?opts ?class_ids ident schema))

let ok_tag_ids mode ids =
  Cli_result.ok ~command:Command_id.Upsert_tag mode (Raw (result_ids ids))

let ok_page_ids mode ids =
  Cli_result.ok ~command:Command_id.Upsert_page mode (Raw (result_ids ids))

let ok_property_ids mode ids =
  Cli_result.ok ~command:Command_id.Upsert_property mode (Raw (result_ids ids))

let ok_asset_ids mode ids =
  Cli_result.ok ~command:Command_id.Upsert_asset mode (Raw (result_ids ids))

let tag_not_found mode =
  Cli_result.error ~command:Command_id.Upsert_tag mode
    (Error.make Error.Tag_not_found "tag not found after upsert")

let upsert_id_not_found entity_type id =
  Error.make Error.Upsert_id_not_found
    (entity_type ^ " not found for id")
    ~context:
      (Edn_util.map_vec
         (Vec.of_array
            [|
              (kw "entity-type", Edn_util.string entity_type);
              (kw "id", Edn_util.int64 id);
            |]))

let upsert_id_type_mismatch entity_type id =
  Error.make Error.Upsert_id_type_mismatch
    ("id must be a node tagged with #" ^ entity_type)
    ~context:
      (Edn_util.map_vec
         (Vec.of_array
            [|
              (kw "entity-type", Edn_util.string entity_type);
              (kw "id", Edn_util.int64 id);
            |]))

let same_tag_name entity target_name =
  match name_of_entity entity with
  | Some current_name ->
      String.equal current_name (Cli_text.lookup_name target_name)
  | None -> false

let rename_conflict current_entity target =
  match (id_of_entity target, id_of_entity current_entity) with
  | None, _ -> None
  | Some target_id, Some current_id when target_id = current_id -> None
  | Some _, _ when tag_entity target ->
      Some
        (Error.make Error.Tag_rename_conflict
           "rename target already exists as a tag")
  | Some _, _ ->
      Some
        (Error.make Error.Tag_name_conflict
           "tag already exists as a page and is not a tag")

let page_entity value = Option.is_some (name_of_entity value)

let recycled_entity value =
  Option.is_some (Edn_util.get value "logseq.property/deleted-at")

let page_not_found () = Error.make Error.Page_not_found "page not found"
let recycled_page_error () = Error.make Error.Recycled_page "page is recycled"

let unique_match label result =
  match Edn_util.as_seq result with
  | Some values when Vec.length values > 1 ->
      Error (Error.invalid_options ("ambiguous selector: " ^ label))
  | _ -> Ok (first_entity result)

let tag_label = function
  | Selector.Tag_name name | Tag_uuid name -> name
  | Tag_id id -> Int64.to_string id
  | Tag_ident ident -> Edn_util.keyword_to_string ident

let resolve_tag_id ?(manual = false) invoke_config repo tag =
  let open Cli_effect in
  let label = tag_label tag in
  let lookup =
    match tag with
    | Selector.Tag_name name -> Add.pull_tag_by_name invoke_config repo name tag_selector
    | _ -> pull_entity_by_lookup invoke_config repo tag_selector (lookup_of_tag tag)
  in
  let missing = Error.make Error.Tag_not_found ("tag not found: " ^ label) in
  map (fun result ->
      Error.bind (unique_match label result) (function
        | None -> Error missing
        | Some entity ->
            match id_of_entity entity with
            | None -> Error missing
            | Some _ when recycled_entity entity -> Error missing
            | Some id when not (tag_entity entity) ->
                let err = upsert_id_type_mismatch "Tag" id in
                Error { err with Error.message = label ^ ": " ^ err.Error.message }
            | Some id ->
                match Edn_util.get_string entity "db/ident" with
                | Some ("logseq.class/Page" | "logseq.class/Property" | "logseq.class/Tag"
                       | "logseq.class/Root" | "logseq.class/Asset" | "logseq.class/Journal"
                       | "logseq.class/Whiteboard" | "logseq.class/Pdf-annotation"
                       | "logseq.class/Comments" | "logseq.class/Comment") when manual ->
                    Error (Error.invalid_options ("cannot manually change tag: " ^ label))
                | _ -> Ok id))
    lookup

let property_key_label = function
  | Property.Key_ident ident ->
      Edn_util.keyword_to_string ident |> strip_keyword_prefix
  | Key_id id -> Int64.to_string id
  | Key_name name -> name

let qualified_property_ident ident =
  String.contains (property_key_label (Property.Key_ident ident)) '/'

let property_not_found_error key =
  let label = property_key_label key in
  Error.make Error.Property_not_found ("property not found: " ^ label)

let resolved_property_ident key entity =
  match (id_of_entity entity, ident_of_entity entity) with
  | Some _, Some ident -> Ok ident
  | _ -> Error (property_not_found_error key)

let resolved_property_ident_and_entity key result =
  match first_entity result with
  | Some entity -> (
      match resolved_property_ident key entity with
      | Ok ident -> Ok (ident, entity)
      | Error err -> Error err)
  | None -> Error (property_not_found_error key)

let option_resolution_error option err =
  {
    err with
    Error.context =
      Some
        (Edn_util.map_vec
           (Vec.of_array
              [|
                (kw "option", Edn_util.string option);
                (kw "phase", Edn_util.string "resolve-options");
              |]));
  }

let writable_property ident =
  match Edn_util.keyword_to_string ident with
  | "logseq.property/description" | "logseq.property/status"
  | "logseq.property/priority" | "logseq.property/scheduled"
  | "logseq.property/deadline" | "logseq.property/assignee"
  | "logseq.property/page-tags" | "logseq.property/exclude-from-graph-view"
  | "logseq.property/publishing-public?" | "logseq.property/query"
  | "logseq.property/template-applied-to" | "logseq.property/heading"
  | "logseq.property/background-color" | "logseq.property/order-list-type"
  | "logseq.property/icon" | "logseq.property.node/display-type"
  | "logseq.property.code/lang" -> true
  | name ->
      match String.split_on_char '/' name with
      | [ "user.property"; suffix ] -> String.trim suffix <> ""
      | _ -> false

let writable_property_error ident =
  let name = Edn_util.keyword_to_string ident in
  Error.invalid_options
    (match name with
     | "block/tags" -> "use --update-tags or --remove-tags for :block/tags"
     | "block/title" -> "use --rename for page :block/title or --content for block text"
     | _ -> "property cannot be modified: " ^ name)

let resolve_writable_property invoke_config repo key =
  let open Cli_effect in
  let label = property_key_label key in
  let missing = property_not_found_error key in
  let by_name name = Add.pull_property_by_name invoke_config repo name property_selector in
  let by_ident ident =
    pull_entity_by_lookup invoke_config repo property_selector
      (vector_vec (Vec.of_array [| kw "db/ident"; Edn_util.any ident |]))
  in
  let fallback lookup next =
    bind lookup (fun result ->
        match first_entity result with None -> next () | Some _ -> pure result)
  in
  let lookup =
    match key with
    | Property.Key_ident ident when qualified_property_ident ident -> by_ident ident
    | Key_ident ident -> fallback (by_ident ident) (fun () -> by_name label)
    | Key_name name -> fallback (by_name name) (fun () -> by_ident (Edn_util.keyword_t name))
    | Key_id id -> pull_entity_by_lookup invoke_config repo property_selector (Edn_util.int64 id)
  in
  map (fun result ->
      Error.bind (unique_match label result) (function
        | Some entity when not (recycled_entity entity) ->
            Error.bind (resolved_property_ident key entity) (fun ident ->
                if not (writable_property ident) then Error (writable_property_error ident)
                else if not (property_entity entity) then Error missing
                else Ok (ident, entity))
        | _ -> Error missing))
    lookup

let resolve_tag_ids ?manual invoke_config repo tags =
  let open Cli_effect in
  map (Error.map Add.unique)
    (Add.all_results (Vec.map (resolve_tag_id ?manual invoke_config repo) tags))

let resolve_writable_property_keys invoke_config repo keys =
  let open Cli_effect in
  Add.all_results
    (Vec.map (fun key ->
         map (Error.map fst) (resolve_writable_property invoke_config repo key)) keys)

let validate_property_value ident entity value =
  let name = Edn_util.keyword_to_string ident in
  let invalid expected =
    Error (Error.invalid_options (name ^ " expects " ^ expected))
  in
  let single =
    Edn_util.get_string entity "db/cardinality" = Some "db.cardinality/one"
  in
  let lookup = Option.is_some (Add.block_uuid_lookup_ref value)
               || Option.is_some (Add.block_name_lookup_ref value) in
  let property_type = Edn_util.get_string entity "logseq.property/type" in
  let scalar value =
    match name, property_type with
    | "logseq.property/heading", _ ->
        (match Edn_util.as_int value, Edn_util.as_bool value with
         | Some n, _ when n >= 1 && n <= 6 -> Ok ()
         | _, Some true -> Ok ()
         | _ -> invalid "a heading level from 1 to 6 or true")
    | "logseq.property/order-list-type", _ ->
        if Edn_util.as_string value = Some "number" then Ok () else invalid "number"
    | "logseq.property.node/display-type", _ ->
        (match Edn_util.as_keyword value with
         | Some ("code" | "quote" | "math") -> Ok ()
         | _ -> invalid ":code, :quote or :math")
    | "logseq.property/background-color", _ when Edn_util.as_string value = None ->
        invalid "a color string"
    | _, Some "number"
      when Edn_util.as_int64 value = None && Edn_util.as_float value = None ->
        invalid "a number"
    | _, Some "checkbox" when Edn_util.as_bool value = None -> invalid "a boolean"
    | _, Some "datetime"
      when Edn_util.as_int64 value = None && Edn_util.as_float value = None ->
        invalid "a timestamp"
    | _, Some "map" when Edn_util.as_map value = None -> invalid "a map"
    | _, Some "string" when Edn_util.as_string value = None -> invalid "a string"
    | _ -> Ok ()
  in
  if Edn_util.is_null value then Ok ()
  else match Edn_util.as_seq value with
    | Some _ when lookup -> scalar value
    | Some _ when single -> invalid "a single value"
    | Some values ->
        Vec.fold_left (fun result v -> Error.bind result (fun () -> scalar v))
          (Ok ()) values
    | None -> scalar value

let check_metadata_conflicts updates removals tags removed_tags =
  let seen = Hashtbl.create (Vec.length updates + Vec.length removals) in
  let duplicate key =
    let name = Edn_util.keyword_to_string key in
    if Hashtbl.mem seen name then Some name
    else (Hashtbl.add seen name (); None)
  in
  match Vec.find_map duplicate (Vec.append updates removals) with
  | Some name -> Error (Error.invalid_options ("property specified more than once: " ^ name))
  | None ->
      let added = Hashtbl.create (Vec.length tags) in
      Vec.iter (fun id -> Hashtbl.replace added id ()) tags;
      match Vec.find_map (fun id -> if Hashtbl.mem added id then Some id else None) removed_tags with
      | None -> Ok ()
      | Some id ->
          Error (Error.invalid_options
            ("cannot add and remove the same tag: " ^ Int64.to_string id))

let resolve_property_entity invoke_config repo key =
  let open Cli_effect in
  match key with
  | Property.Key_ident ident ->
      bind
        (pull_entity_by_lookup invoke_config repo property_selector
           (vector_vec (Vec.of_array [| kw "db/ident"; Edn_util.any ident |])))
        (fun result -> pure (resolved_property_ident_and_entity key result))
  | Key_id id ->
      bind
        (pull_entity_by_lookup invoke_config repo property_selector
           (Edn_util.int64 id))
        (fun result -> pure (resolved_property_ident_and_entity key result))
  | Key_name name ->
      bind (Add.pull_property_by_name invoke_config repo name property_selector)
        (fun result ->
          match first_entity result with
          | Some _ -> pure (resolved_property_ident_and_entity key result)
          | None ->
              let ident = Edn_util.keyword_t name in
              bind
                (pull_entity_by_lookup invoke_config repo property_selector
                   (vector_vec
                      (Vec.of_array [| kw "db/ident"; Edn_util.any ident |])))
                (fun result ->
                  pure (resolved_property_ident_and_entity key result)))

let strip_page_ref_syntax = Add.strip_page_ref_syntax

(* Coerces a markdown key:: value (always a string) to the property's schema
   type; name-typed ref values become [:block/name] lookups that
   the worker resolves (creating missing pages) or
   would-create-pages reports under --dry-run. *)
let coerce_block_property_value entity value =
  match Edn_util.as_string value with
  | None -> Ok value
  | Some text -> (
      let property_type =
        Option.bind
          (Edn_util.get entity "logseq.property/type")
          Edn_util.as_keyword
      in
      match property_type with
      | Some "number" -> (
          match Int64.of_string_opt (String.trim text) with
          | Some number -> Ok (Edn_util.int64 number)
          | None -> (
              match float_of_string_opt (String.trim text) with
              | Some number -> Ok (Edn_util.float number)
              | None ->
                  Error
                    (Error.invalid_options
                       ("property value is not a number: " ^ text))))
      | Some "checkbox" -> (
          match String.trim text with
          | "true" -> Ok (Edn_util.bool true)
          | "false" -> Ok (Edn_util.bool false)
          | _ ->
              Error
                (Error.invalid_options
                   ("property value is not a boolean: " ^ text)))
      | Some "datetime" -> (
          match Time.parse_time (String.trim text) with
          | Some time -> Ok (Edn_util.float (Js.Date.getTime time))
          | None ->
              Error
                (Error.invalid_options
                   ("property value is not a datetime: " ^ text)))
      | Some "date" ->
          let text = String.trim text in
          if Cli_primitive.is_uuid_string text then
            Ok
              (Edn_util.vector_vec
                 (Vec.of_array [| kw "block/uuid"; Edn_util.uuid text |]))
          else
            Ok
              (Edn_util.vector_vec
                 (Vec.of_array
                    [|
                      kw "block/name";
                      Edn_util.string (strip_page_ref_syntax text);
                    |]))
      | Some "page" ->
          let text = String.trim text in
          if Cli_primitive.is_uuid_string text then
            Ok
              (Edn_util.vector_vec
                 (Vec.of_array [| kw "block/uuid"; Edn_util.uuid text |]))
          else
            (* A raw string reaches the worker's :page branch, whose
               create! call lacks split-namespace? — `a/b` titles throw.
               A [:block/name] lookup lets the worker create the page
               (namespace-aware) and rewrite to an entity id. *)
            Ok
              (Edn_util.vector_vec
                 (Vec.of_array
                    [|
                      kw "block/name";
                      Edn_util.string (strip_page_ref_syntax text);
                    |]))
      | Some "default" ->
          (* Ref-typed default values (closed enums like
             logseq.property/status, open text values) are resolved
             downstream by resolve_default_property_value, which needs the
             raw string — including any [[ ]] syntax — to pick a closed
             value or pass the text through for open properties. *)
          let text = String.trim text in
          if Cli_primitive.is_uuid_string text then
            Ok
              (Edn_util.vector_vec
                 (Vec.of_array [| kw "block/uuid"; Edn_util.uuid text |]))
          else Ok value
      | Some ("node" | "entity" | "class" | "property" | "asset") ->
          let text = String.trim text in
          if Cli_primitive.is_uuid_string text then
            Ok
              (Edn_util.vector_vec
                 (Vec.of_array [| kw "block/uuid"; Edn_util.uuid text |]))
          else Ok (Edn_util.string (strip_page_ref_syntax text))
      | _ -> Ok value)

(* Resolves a `key::` word against the property's closed-value entities
   (e.g. `status:: todo` -> the `logseq.property/status.todo` value entity).
   A property with closed values rejects non-matching words; a property with
   none is an open default value, so the raw string passes through — the
   worker validates it as a new value and creates the text block itself. *)
let closed_values invoke_config repo property_id =
  Transport.thread_api_get_property_closed_values invoke_config ~repo property_id

let closed_value_display value_entity =
  match Edn_util.get value_entity "logseq.property/value" with
  | Some pv -> (
      match Edn_util.as_string_like pv with
      | Some value -> value
      | None -> (
          match Edn_util.as_int64 pv with
          | Some n -> Int64.to_string n
          | None -> (
              match Edn_util.get_string value_entity "block/title" with
              | Some title -> title
              | None -> "?")))
  | None -> Option.value (Edn_util.get_string value_entity "block/title") ~default:"?"

let closed_value_of_result ~property_type result text value =
  let bare = strip_page_ref_syntax text in
  let values = Option.value (Edn_util.as_seq result) ~default:Vec.empty in
  if Vec.is_empty values then Ok value
  else
    let token value =
      value |> String.trim |> String.lowercase_ascii
      |> String.map (function ' ' | '_' -> '-' | c -> c)
    in
    let wanted = token bare in
    let matches value = String.equal (token value) wanted in
    let matched =
      Vec.find_map
        (fun value_entity ->
          match id_of_entity value_entity with
          | None -> None
          | Some id ->
              let hit =
                match property_type with
                (* Closed number/url values match the literal the worker's
                   closed-value check reads: numbers live in
                   logseq.property/value (int or float), urls in
                   block/title. *)
                | "number" -> (
                    let stored =
                      Edn_util.get value_entity "logseq.property/value"
                    in
                    match
                      ( Option.bind stored Edn_util.as_int64,
                        Edn_util.as_int64 value )
                    with
                    | Some stored, Some wanted -> Int64.equal stored wanted
                    | _ -> (
                        (* Float fallback only when either side is not an
                           integer — Int64->float conversion would round
                           distinct large integers together. *)
                        let as_number v =
                          match
                            (Edn_util.as_int64 v, Edn_util.as_float v)
                          with
                          | Some n, _ -> Some (Int64.to_float n)
                          | _, Some f -> Some f
                          | _ -> None
                        in
                        match (Option.bind stored as_number, as_number value) with
                        | Some stored, Some wanted ->
                            Float.equal stored wanted
                        | _ -> false))
                | "url" -> (
                    let literal =
                      match
                        Edn_util.get_string value_entity
                          "logseq.property/value"
                      with
                      | Some v -> Some v
                      | None ->
                          Edn_util.get_string value_entity "block/title"
                    in
                    match literal with
                    | Some stored ->
                        String.equal (String.trim stored) (String.trim text)
                    | None -> false)
                | _ ->
                    let title_hit =
                      match Edn_util.get_string value_entity "block/title" with
                      | Some title -> matches title
                      | None -> false
                    in
                    let ident_hit =
                      match Edn_util.get_string value_entity "db/ident" with
                      | Some ident -> (
                          (* Closed-value idents come in both `ns.prop/value`
                             and `ns.prop.value` shapes — match on the tail
                             after the last separator. *)
                          let cut =
                            List.filter_map (String.rindex_opt ident)
                              [ '.'; '/' ]
                            |> List.fold_left max (-1)
                          in
                          if cut < 0 then matches ident
                          else
                            matches
                              (String.sub ident (cut + 1)
                                 (String.length ident - cut - 1)))
                      | None -> false
                    in
                    let literal_hit =
                      match
                        Edn_util.get_string value_entity
                          "logseq.property/value"
                      with
                      | Some literal -> matches literal
                      | None -> false
                    in
                    title_hit || ident_hit || literal_hit
              in
              if hit then Some id else None)
        values
    in
    match matched with
    | Some id -> Ok (Edn_util.int64 id)
    | None ->
        let choices =
          values
          |> Vec.map closed_value_display
          |> Vec.to_list
          |> List.map (fun value -> "\"" ^ value ^ "\"")
          |> String.concat ", "
        in
        Error
          (Error.invalid_options
             (Printf.sprintf
                "unknown value \"%s\" for closed property; choices: %s" bare
                choices))

let resolve_property_assignments invoke_config repo assignments =
  let open Cli_effect in
  let resolve (assignment : Property.assignment) =
    let ( let* ) request next =
      bind request (function Error err -> pure (Error err) | Ok value -> next value)
    in
    let* (ident, entity) = resolve_writable_property invoke_config repo assignment.key in
    let value = assignment.value in
    let* () = pure (validate_property_value ident entity value) in
    let property_type = Edn_util.get_string entity "logseq.property/type" in
    let name = Edn_util.keyword_to_string ident in
    let resolved =
      match name, id_of_entity entity with
      | ("logseq.property/status" | "logseq.property/priority"), Some id
        when not (Edn_util.is_null value) ->
          map (fun result ->
              match Edn_util.as_string value with
              | Some text -> closed_value_of_result ~property_type:"default" result text value
              | None ->
                  let matches choice =
                    not (recycled_entity choice)
                    && (match Edn_util.as_keyword value, Edn_util.as_int64 value with
                        | Some key, _ -> Edn_util.get_string choice "db/ident" = Some key
                        | _, Some id -> id_of_entity choice = Some id
                        | _ -> false)
                  in
                  match Edn_util.as_seq result with
                  | Some choices when Vec.exists matches choices -> Ok value
                  | _ -> Error (Error.invalid_options "unknown choice"))
            (closed_values invoke_config repo id)
      | _ -> Add.resolve_property_value_refs ~property_type invoke_config repo value
    in
    map (function
      | Ok value -> Ok (ident, value)
      | Error err -> Error { err with Error.message = name ^ ": " ^ err.Error.message })
      resolved
  in
  Add.all_results (Vec.map resolve assignments)

let resolve_block_property_assignments ~entity_memo ~closed_memo
    invoke_config repo assignments =
  let open Cli_effect in
  (* The same `key::` can repeat on many blocks; effects fire on
     construction, so memoizing the effect shares one HTTP request. *)
  let property_entity key =
    match Hashtbl.find_opt entity_memo key with
    | Some eff -> eff
    | None ->
        let eff = resolve_property_entity invoke_config repo key in
        Hashtbl.add entity_memo key eff;
        eff
  in
  let closed_values_of property_id =
    match Hashtbl.find_opt closed_memo property_id with
    | Some eff -> eff
    | None ->
        let eff = closed_values invoke_config repo property_id in
        Hashtbl.add closed_memo property_id eff;
        eff
  in
  Add.all_results
    (Vec.map
       (fun assignment ->
         bind
           (property_entity assignment.Property.key)
           (function
           | Error err -> pure (Error err)
           | Ok (ident, entity) -> (
               match
                 coerce_block_property_value entity assignment.value
               with
               | Error err -> pure (Error err)
               | Ok value ->
                   bind
                     (match
                        ( Edn_util.get_string entity "logseq.property/type",
                          Edn_util.as_string assignment.Property.value )
                      with
                     | Some property_type, Some text
                       when List.mem property_type
                              [ "default"; "number"; "url" ] -> (
                         match
                           ( Option.bind
                               (Edn_util.get entity "db/valueType")
                               Edn_util.as_keyword,
                             id_of_entity entity )
                         with
                         | Some "db.type/ref", Some property_id ->
                             map
                               (fun result ->
                                 closed_value_of_result ~property_type result
                                   (String.trim text) value)
                               (closed_values_of property_id)
                         | _ -> pure (Ok value))
                     | _ -> pure (Ok value))
                     (function
                     | Error err -> pure (Error err)
                     | Ok value ->
                         let property_type =
                           Edn_util.get_string entity "logseq.property/type"
                         in
                         map
                           (function
                             | Error err -> Error err
                             | Ok value -> Ok (ident, value))
                           (Add.resolve_property_value_refs ~property_type
                              invoke_config repo value)))))
       assignments)

let rec resolve_block_inline_properties ~dry_run ~entity_memo ~closed_memo
    invoke_config repo block =
  let open Cli_effect in
  bind
    (resolve_block_property_assignments ~entity_memo ~closed_memo
       invoke_config repo block.Block.properties) (function
    | Error err -> pure (Error (option_resolution_error "--blocks" err))
    | Ok resolved_assignments ->
        let resolved_properties =
          Vec.map
            (fun (ident, value) ->
              { Property.key = Property.Key_ident ident; value })
            resolved_assignments
        in
        bind
          (Add.all_results
             (Vec.map
                (resolve_block_inline_properties ~dry_run ~entity_memo
                   ~closed_memo invoke_config repo)
                block.Block.children))
          (function
          | Error err -> pure (Error err)
          | Ok children ->
              pure
                (Ok
                   { block with
                     Block.properties = resolved_properties;
                     children })))

let resolve_blocks_inline_properties ~dry_run invoke_config repo blocks =
  (* Memo tables live for the whole command so the same `key::` across any
     blocks resolves once. *)
  let entity_memo = Hashtbl.create 4 in
  let closed_memo = Hashtbl.create 4 in
  Add.all_results
    (Vec.map
       (resolve_block_inline_properties ~dry_run ~entity_memo ~closed_memo
          invoke_config repo)
       blocks)

let rec strip_block_properties block =
  {
    block with
    Block.properties = Vec.empty;
    children = Vec.map strip_block_properties block.Block.children;
  }

let property_key_value = function
  | Property.Key_ident ident -> Edn_util.any ident
  | Key_id id -> Edn_util.int64 id
  | Key_name name -> Edn_util.string name

let rec block_inline_property_ops block =
  let own_ops =
    match (block.Block.uuid, block.Block.properties) with
    | Some uuid, properties ->
        Vec.map
          (fun assignment ->
            Edn_util.vector_vec
              (Vec.of_array
                 [|
                   kw "batch-set-property";
                   Edn_util.vector_vec
                     (Vec.of_array
                        [|
                          Edn_util.vector_vec
                            (Vec.of_array [| Edn_util.uuid uuid |]);
                          property_key_value assignment.Property.key;
                          assignment.value;
                          Edn_util.map_vec Vec.empty;
                        |]);
                 |]))
          properties
    | None, _ -> Vec.empty
  in
  Vec.append own_ops
    (Vec.concat_map block_inline_property_ops block.Block.children)

let inline_property_ops blocks = Vec.concat_map block_inline_property_ops blocks

let bind_metadata_option (option, request) next =
  let open Cli_effect in
  bind request (function
    | Error err -> pure (Error (option_resolution_error option err))
    | Ok value -> next value)

let resolve_update_plan invoke_config repo (plan : Property.update_plan) =
  let ( let* ) = bind_metadata_option in
  let tags = resolve_tag_ids ~manual:true invoke_config repo in
  let* added = ("--update-tags", tags plan.update_tags) in
  let* removed = ("--remove-tags", tags plan.remove_tags) in
  let* updates = ("--update-properties",
    resolve_property_assignments invoke_config repo plan.update_properties) in
  let* clears = ("--remove-properties",
    resolve_writable_property_keys invoke_config repo plan.remove_properties) in
  Cli_effect.pure (Error.map (fun () -> (added, removed, updates, clears))
    (check_metadata_conflicts (Vec.map fst updates) clears added removed))

let resolved_update_plan_ops ?preserve_task_tag block_uuids
    (update_tag_ids, remove_tag_ids, update_properties, remove_properties) =
  Update.property_ops ?preserve_task_tag block_uuids ~update_tag_ids ~remove_tag_ids
    ~update_properties ~remove_properties

let apply_resolved_update_plan ?preserve_task_tag invoke_config repo block_uuids resolved =
  let open Cli_effect in
  let ops = resolved_update_plan_ops ?preserve_task_tag block_uuids resolved in
  if Vec.is_empty ops then pure (Ok Edn_util.nil)
  else
    bind (apply_outliner_ops invoke_config repo ops) (fun result ->
        pure (Ok result))

let resolve_update_ops invoke_config repo plan uuids =
  Cli_effect.map (Error.map (resolved_update_plan_ops uuids))
    (resolve_update_plan invoke_config repo plan)

let restore_recycled_page_op page_uuid =
  vector_vec
    (Vec.of_array
       [|
         kw "restore-recycled";
         vector_vec (Vec.of_array [| Edn_util.uuid page_uuid |]);
       |])

let pull_created_page invoke_config repo name create_result =
  match Add.created_page_uuid create_result with
  | Some uuid ->
      Transport.thread_api_pull invoke_config ~repo
        ~selector:
          (Edn_util.vector_t_vec
             (Vec.of_array [| kw "db/id"; kw "block/uuid" |]))
        ~lookup:
          (vector_vec
             (Vec.of_array [| kw "block/uuid"; Edn_util.uuid uuid |]))
  | None ->
      Transport.thread_api_pull invoke_config ~repo
        ~selector:
          (Edn_util.vector_t_vec
             (Vec.of_array [| kw "db/id"; kw "block/uuid" |]))
        ~lookup:
          (vector_vec
             (Vec.of_array
                [|
                  kw "block/name"; Edn_util.string (Cli_text.lookup_name name);
                |]))

let tag_schema_property_ops tag_uuid ~add_properties ~remove_properties
    ~extends_ids ~remove_extends_ids =
  let uuid_values =
    Edn_util.vector_vec (Vec.of_array [| Edn_util.uuid tag_uuid |])
  in
  let remove_extends_ops =
    Vec.map
      (fun parent_id ->
        Edn_util.vector_vec
          (Vec.of_array
             [|
               kw "batch-delete-property-value";
               Edn_util.vector_vec
                 (Vec.of_array
                    [|
                      uuid_values;
                      kw "logseq.property.class/extends";
                      Edn_util.int64 parent_id;
                    |]);
             |]))
      remove_extends_ids
  in
  let extends_ops =
    Vec.map
      (fun parent_id ->
        Edn_util.vector_vec
          (Vec.of_array
             [|
               kw "batch-set-property";
               Edn_util.vector_vec
                 (Vec.of_array
                    [|
                      uuid_values;
                      kw "logseq.property.class/extends";
                      Edn_util.int64 parent_id;
                      Edn_util.map_vec Vec.empty;
                    |]);
             |]))
      extends_ids
  in
  let add_ops =
    Vec.map
      (fun ident ->
        Edn_util.vector_vec
          (Vec.of_array
             [|
               kw "class-add-property";
               Edn_util.vector_vec
                 (Vec.of_array [| Edn_util.uuid tag_uuid; Edn_util.any ident |]);
             |]))
      add_properties
  in
  let remove_ops =
    Vec.map
      (fun ident ->
        Edn_util.vector_vec
          (Vec.of_array
             [|
               kw "class-remove-property";
               Edn_util.vector_vec
                 (Vec.of_array [| Edn_util.uuid tag_uuid; Edn_util.any ident |]);
             |]))
      remove_properties
  in
  Vec.append remove_extends_ops
    (Vec.append extends_ops (Vec.append add_ops remove_ops))

let resolve_tag_schema_plan invoke_config repo ~add_properties
    ~remove_properties ~extends ~remove_extends =
  let ( let* ) = bind_metadata_option in
  let keys = resolve_writable_property_keys invoke_config repo in
  let tags = resolve_tag_ids invoke_config repo in
  let* added = ("--add-properties", keys add_properties) in
  let* removed = ("--remove-properties", keys remove_properties) in
  let* parents = ("--extends", tags extends) in
  let* detached = ("--remove-extends", tags remove_extends) in
  Cli_effect.pure (Error.map (fun () -> (added, removed, parents, detached))
    (check_metadata_conflicts added removed parents detached))

let tag_schema_plan_ops tag_uuid
    (add_properties, remove_properties, extends_ids, remove_extends_ids) =
  tag_schema_property_ops tag_uuid ~add_properties ~remove_properties
    ~extends_ids ~remove_extends_ids

let apply_tag_schema_plan invoke_config repo tag_uuid plan =
  let open Cli_effect in
  let ops = tag_schema_plan_ops tag_uuid plan in
  if Vec.is_empty ops then pure (Ok Edn_util.nil)
  else
    bind (apply_outliner_ops invoke_config repo ops) (fun result ->
        pure (Ok result))

let apply_tag_result_with_schema_plan mode invoke_config repo entity plan =
  let open Cli_effect in
  match (id_of_entity entity, uuid_of_entity entity) with
  | Some id, Some uuid ->
      if tag_entity entity then
        bind (apply_tag_schema_plan invoke_config repo uuid plan) (function
          | Error err ->
              pure (Cli_result.error ~command:Command_id.Upsert_tag mode err)
          | Ok _ -> pure (ok_tag_ids mode (Vec.singleton id)))
      else
        pure
          (Cli_result.error ~command:Command_id.Upsert_tag mode
             (Error.make Error.Tag_create_not_tag
                "created entity is not tagged as :logseq.class/Tag"))
  | Some _, None ->
      pure
        (Cli_result.error ~command:Command_id.Upsert_tag mode
           (Error.make Error.Upsert_id_not_found "tag uuid not found"))
  | None, _ -> pure (tag_not_found mode)

let tag_result_with_schema_properties mode invoke_config repo entity
    ~add_properties ~remove_properties ~extends ~remove_extends =
  let open Cli_effect in
  match (id_of_entity entity, uuid_of_entity entity) with
  | Some _, Some _ when tag_entity entity ->
      bind
        (resolve_tag_schema_plan invoke_config repo ~add_properties
           ~remove_properties ~extends ~remove_extends) (function
        | Error err ->
            pure (Cli_result.error ~command:Command_id.Upsert_tag mode err)
        | Ok plan ->
            apply_tag_result_with_schema_plan mode invoke_config repo entity
              plan)
  | Some _, Some _ ->
      pure
        (Cli_result.error ~command:Command_id.Upsert_tag mode
           (Error.make Error.Tag_create_not_tag
              "created entity is not tagged as :logseq.class/Tag"))
  | Some _, None ->
      pure
        (Cli_result.error ~command:Command_id.Upsert_tag mode
           (Error.make Error.Upsert_id_not_found "tag uuid not found"))
  | None, _ -> pure (tag_not_found mode)

let execute_create_tag mode invoke_config repo name ~add_properties
    ~remove_properties ~extends ~remove_extends =
  let open Cli_effect in
  bind (Add.pull_tag_by_name invoke_config repo name tag_selector) (fun existing ->
      match first_entity existing with
      | Some entity ->
          tag_result_with_schema_properties mode invoke_config repo entity
            ~add_properties ~remove_properties ~extends ~remove_extends
      | None ->
          bind
            (resolve_tag_schema_plan invoke_config repo ~add_properties
               ~remove_properties ~extends ~remove_extends) (function
            | Error err ->
                pure (Cli_result.error ~command:Command_id.Upsert_tag mode err)
            | Ok plan ->
                let uuid = Add.generate_uuid () in
                let ops = Vec.push_front (tag_schema_plan_ops uuid plan)
                    (create_page_op ~is_tag:true name uuid) in
                bind (apply_outliner_ops invoke_config repo ops) (fun _ ->
                    map (fun page ->
                        match first_entity page with
                        | Some entity when tag_entity entity ->
                            (match id_of_entity entity with
                             | Some id -> ok_tag_ids mode (Vec.singleton id)
                             | None -> tag_not_found mode)
                        | _ -> tag_not_found mode)
                      (Add.pull_tag_by_name invoke_config repo name tag_selector))))

let execute_update_tag mode invoke_config repo id name ~add_properties
    ~remove_properties ~extends ~remove_extends =
  let open Cli_effect in
  bind (pull_entity_by_id invoke_config repo tag_selector id) (fun entity ->
      match id_of_entity entity with
      | None ->
          pure
            (Cli_result.error ~command:Command_id.Upsert_tag mode
               (upsert_id_not_found "tag" id))
      | Some id when not (tag_entity entity) ->
          pure
            (Cli_result.error ~command:Command_id.Upsert_tag mode
               (upsert_id_type_mismatch "Tag" id))
      | Some id -> (
          match name with
          | None ->
              tag_result_with_schema_properties mode invoke_config repo entity
                ~add_properties ~remove_properties ~extends ~remove_extends
          | Some target_name when same_tag_name entity target_name ->
              tag_result_with_schema_properties mode invoke_config repo entity
                ~add_properties ~remove_properties ~extends ~remove_extends
          | Some target_name ->
              bind
                (Add.pull_tag_by_name invoke_config repo target_name tag_selector)
                (fun target ->
                  match
                    Option.bind (first_entity target) (rename_conflict entity)
                  with
                  | Some err ->
                      pure
                        (Cli_result.error ~command:Command_id.Upsert_tag mode
                           err)
                  | None -> (
                      match uuid_of_entity entity with
                      | None ->
                          pure
                            (Cli_result.error ~command:Command_id.Upsert_tag
                               mode
                               (Error.make Error.Upsert_id_not_found
                                  "tag uuid not found"))
                      | Some uuid ->
                          bind
                            (resolve_tag_schema_plan invoke_config repo
                               ~add_properties ~remove_properties ~extends
                               ~remove_extends) (function
                            | Error err ->
                                pure
                                  (Cli_result.error ~command:Command_id.Upsert_tag
                                     mode err)
                            | Ok plan ->
                                let ops =
                                  Vec.push_front
                                    (tag_schema_plan_ops uuid plan)
                                    (rename_page_op uuid target_name)
                                in
                                bind (apply_outliner_ops invoke_config repo ops)
                                  (fun _ ->
                                    pure (ok_tag_ids mode (Vec.singleton id))))))))

let resolve_property_classes invoke_config repo = function
  | None -> Cli_effect.pure (Ok None)
  | Some tags ->
      Cli_effect.map
        (function
          | Ok ids -> Ok (Some ids)
          | Error err -> Error (option_resolution_error "--classes" err))
        (resolve_tag_ids invoke_config repo tags)

let entity_property_type entity =
  Option.map strip_keyword_prefix
    (Edn_util.get_string entity "logseq.property/type")

let is_node_property_entity entity = entity_property_type entity = Some "node"

let validate_existing_property_classes entity (schema : Property.schema) classes
    =
  match (classes, schema.kind) with
  | Some _, Some kind when not (is_node_kind kind) ->
      Error (Error.invalid_options classes_only_valid_for_node_message)
  | Some _, None when not (is_node_property_entity entity) ->
      Error (Error.invalid_options classes_only_valid_for_node_message)
  | _ -> Ok ()

let execute_create_property mode invoke_config repo name schema classes =
  let open Cli_effect in
  bind (Add.pull_property_by_name invoke_config repo name property_selector)
    (fun existing ->
      let existing_entity = first_entity existing in
      let validated_schema =
        match existing_entity with
        | Some entity ->
            Error.map
              (fun () -> schema)
              (validate_existing_property_classes entity schema classes)
        | None -> (
            match (classes, schema.kind) with
            | Some _, Some kind when not (is_node_kind kind) ->
                Error
                  (Error.invalid_options classes_only_valid_for_node_message)
            | Some _, None ->
                Ok { schema with Property.kind = Some Property.Node }
            | _ -> Ok schema)
      in
      match validated_schema with
      | Error err ->
          pure (Cli_result.error ~command:Command_id.Upsert_property mode err)
      | Ok schema ->
          bind (resolve_property_classes invoke_config repo classes) (function
            | Error err ->
                pure
                  (Cli_result.error ~command:Command_id.Upsert_property mode err)
            | Ok class_ids ->
                let ident = Option.bind existing_entity ident_of_entity in
                let opts =
                  match ident with
                  | Some _ -> Edn_util.map_vec Vec.empty
                  | None ->
                      Edn_util.map_vec
                        (Vec.of_array
                           [| (kw "property-name", Edn_util.string name) |])
                in
                bind
                  (upsert_property invoke_config repo ~opts ?class_ids ident
                     schema) (fun response ->
                    match
                      Option.bind (Edn_util.get response "result") id_of_entity
                    with
                    | Some id -> pure (ok_property_ids mode (Vec.singleton id))
                    | None ->
                        pure
                          (Cli_result.error ~command:Command_id.Upsert_property
                             mode
                             (Error.make Error.Property_not_found
                                "property not found after upsert")))))

let execute_update_property mode invoke_config repo id name schema classes =
  let open Cli_effect in
  bind (pull_entity_by_id invoke_config repo property_selector id)
    (fun entity ->
      match id_of_entity entity with
      | None ->
          pure
            (Cli_result.error ~command:Command_id.Upsert_property mode
               (upsert_id_not_found "property" id))
      | Some id when not (property_entity entity) ->
          pure
            (Cli_result.error ~command:Command_id.Upsert_property mode
               (upsert_id_type_mismatch "Property" id))
      | Some _ when Option.is_some name &&
                    Edn_util.get_bool entity "logseq.property/built-in?" = Some true ->
          pure (Cli_result.error ~command:Command_id.Upsert_property mode
            (Error.invalid_options "Cannot rename a built-in property"))
      | Some id -> (
          match validate_existing_property_classes entity schema classes with
          | Error err ->
              pure
                (Cli_result.error ~command:Command_id.Upsert_property mode err)
          | Ok () ->
              if schema_empty schema && Option.is_none classes && Option.is_none name then
                pure (ok_property_ids mode (Vec.singleton id))
              else
                bind (resolve_property_classes invoke_config repo classes)
                  (function
                  | Error err ->
                      pure
                        (Cli_result.error ~command:Command_id.Upsert_property
                           mode err)
                  | Ok class_ids ->
                      let ident = ident_of_entity entity in
                      let opts = Edn_util.map_vec (match name with
                        | None -> Vec.empty
                        | Some name -> Vec.singleton (kw "property-name", Edn_util.string name)) in
                      bind
                        (upsert_property invoke_config repo ~opts ?class_ids ident
                           schema) (fun _ ->
                          pure (ok_property_ids mode (Vec.singleton id))))))

let save_block_title invoke_config repo uuid content =
  let block =
    Edn_util.map_vec
      (Vec.of_array
         [|
           (kw "block/uuid", Edn_util.uuid uuid);
           (kw "block/title", Edn_util.string content);
         |])
  in
  let op =
    Edn_util.vector_vec
      (Vec.of_array
         [|
           kw "logseq.outliner/save-block-input";
           Edn_util.vector_vec
             (Vec.of_array [| block; Edn_util.map_vec Vec.empty |]);
         |])
  in
  apply_outliner_ops invoke_config repo (Vec.singleton op)

let pull_asset_by_uuid invoke_config repo uuid =
  pull_entity_by_lookup invoke_config repo asset_selector
    (vector_vec (Vec.of_array [| kw "block/uuid"; Edn_util.uuid uuid |]))

let ensure_asset_file_metadata path =
  if not (Cli_unix.file_exists path) then
    Error
      (Error.make
         ~context:
           (Edn_util.map_vec
              (Vec.of_array [| (kw "path", Edn_util.string path) |]))
         Error.Asset_file_not_found "asset file not found")
  else
    match Asset_file.extension path with
    | None ->
        Error
          (Error.make
             ~context:
               (Edn_util.map_vec
                  (Vec.of_array [| (kw "path", Edn_util.string path) |]))
             Error.Invalid_options "asset path must include a file extension")
    | Some extension -> Asset_file.describe ~extension path

let result_ids_of_create_result result =
  match Cli_result.data_value result with
  | Some value -> (
      match Option.bind (Edn_util.get value "result") Edn_util.as_seq with
      | Some values ->
          let ids = Vec.filter_map Edn_util.as_int64 values in
          if Vec.length ids = Vec.length values then Some ids else None
      | _ -> None)
  | None -> None

let execute_create_asset mode config repo path create_action =
  let open Cli_effect in
  bind (Server_runtime.ensure_server config repo ~create_empty_db:false)
    (function
    | Error err ->
        pure (Cli_result.error ~command:Command_id.Upsert_asset mode err)
    | Ok invoke_config -> (
        match ensure_asset_file_metadata path with
        | Error err ->
            pure (Cli_result.error ~command:Command_id.Upsert_asset mode err)
        | Ok asset ->
            bind (Asset_file.tag_id invoke_config repo) (function
              | Error err ->
                  pure
                    (Cli_result.error ~command:Command_id.Upsert_asset mode err)
              | Ok asset_tag_id -> (
                  match Vec.pop_front create_action.blocks with
                  | None ->
                      pure
                        (Cli_result.error ~command:Command_id.Upsert_asset mode
                           (Error.make Error.Asset_create_failed
                              "created asset block missing uuid"))
                  | Some (first, rest) -> (
                      match first.Block.uuid with
                      | None ->
                          pure
                            (Cli_result.error ~command:Command_id.Upsert_asset
                               mode
                               (Error.make Error.Asset_create_failed
                                  "created asset block missing uuid"))
                      | Some block_uuid -> (
                          let first =
                            Asset_file.with_metadata first asset_tag_id asset
                          in
                          let create_action =
                            {
                              create_action with
                              blocks = Vec.push_front rest first;
                            }
                          in
                          let add_action =
                            add_action_of_block_create create_action
                          in
                          let destination =
                            Filename.concat
                              (Asset_file.directory config repo)
                              (block_uuid ^ "." ^ asset.extension)
                          in
                          try
                            copy_file path destination;
                            bind (Add.execute_add_block ~extra_ops:Vec.empty add_action config mode)
                              (fun result ->
                                if Cli_result.is_error result then pure result
                                else
                                  match result_ids_of_create_result result with
                                  | Some ids ->
                                      pure
                                        (Cli_result.ok
                                           ~command:Command_id.Upsert_asset mode
                                           (Raw (result_ids ids)))
                                  | None ->
                                      pure
                                        (Cli_result.error
                                           ~command:Command_id.Upsert_asset mode
                                           (Error.make Error.Asset_create_failed
                                              "asset block not created")))
                          with exn ->
                            pure
                              (Cli_result.error ~command:Command_id.Upsert_asset
                                 mode
                                 (Error.make Error.Asset_file_copy_failed
                                    (Printexc.to_string exn)))))))))

let execute_update_asset mode invoke_config repo id uuid content =
  let open Cli_effect in
  let pulled =
    match (id, uuid) with
    | Some id, _ -> pull_entity_by_id invoke_config repo asset_selector id
    | None, Some uuid -> pull_asset_by_uuid invoke_config repo uuid
    | None, None -> pure Edn_util.nil
  in
  bind pulled (fun entity ->
      match id_of_entity entity with
      | None ->
          pure
            (Cli_result.error ~command:Command_id.Upsert_asset mode
               (upsert_id_not_found "asset" (Option.value id ~default:0L)))
      | Some id when not (asset_entity entity) ->
          pure
            (Cli_result.error ~command:Command_id.Upsert_asset mode
               (upsert_id_type_mismatch "Asset" id))
      | Some id -> (
          match (content, uuid_of_entity entity) with
          | Some content, Some uuid ->
              bind (save_block_title invoke_config repo uuid content) (fun _ ->
                  pure (ok_asset_ids mode (Vec.singleton id)))
          | Some _, None ->
              pure
                (Cli_result.error ~command:Command_id.Upsert_asset mode
                   (Error.make Error.Upsert_id_not_found "asset uuid not found"))
          | None, _ -> pure (ok_asset_ids mode (Vec.singleton id))))

let ok_task_ids mode ids =
  Cli_result.ok ~command:Command_id.Upsert_task mode (Raw (result_ids ids))

let status_query invoke_config repo =
  Transport.thread_api_q invoke_config ~repo
    ~query:
      (Edn_util.vector_t_vec
         (Vec.of_array
            [| Edn_util.any Task_status.status_closed_values_query |]))

let resolve_task_status invoke_config repo = function
  | None -> Cli_effect.pure (Ok None)
  | Some status_input ->
      let open Cli_effect in
      bind (status_query invoke_config repo) (fun result ->
          let values =
            match Edn_util.as_seq result with
            | Some rows -> Vec.map Edn_util.unwrap_row rows
            | _ -> Vec.empty
          in
          let statuses = Task_status.normalize_available_statuses values in
          match Task_status.resolve_status_ident status_input statuses with
          | Some ident -> pure (Ok (Some ident))
          | None ->
              pure
                (Error
                   (Error.invalid_options
                      (Task_status.invalid_status_message status_input statuses))))

let ensure_task_tag_id invoke_config repo =
  let open Cli_effect in
  bind
    (pull_entity_by_lookup invoke_config repo
       (vector_vec (Vec.of_array [| kw "db/id" |]))
       (vector_vec (Vec.of_array [| kw "db/ident"; kw "logseq.class/Task" |])))
    (fun entity ->
      match id_of_entity entity with
      | Some id -> pure (Ok id)
      | None ->
          pure
            (Error (Error.make Error.Task_tag_not_found "task tag not found")))

let create_page_with_plan ?preserve_task_tag invoke_config repo name resolved =
  let open Cli_effect in
  let uuid = Add.generate_uuid () in
  let metadata =
    resolved_update_plan_ops ?preserve_task_tag (Vec.singleton uuid) resolved
  in
  let ops = Vec.push_front metadata (create_page_op name uuid) in
  bind (apply_outliner_ops invoke_config repo ops) (fun result ->
      map id_of_entity (pull_created_page invoke_config repo name result))

let merge_task_plan task_tag_id status_ident assignments clear_properties
    (tags, removals, updates, clears) =
  let builtin_ident = function
    | Property.Key_ident ident -> ident
    | _ -> invalid_arg "expected a built-in task property"
  in
  let builtins =
    Vec.map (fun a -> (builtin_ident a.Property.key, a.value)) assignments
  in
  let builtins =
    match status_ident with
    | Some ident ->
        Vec.push_front builtins
          (Edn_util.keyword_t "logseq.property/status", Edn_util.any ident)
    | None -> builtins
  in
  let removed = Vec.map builtin_ident clear_properties in
  let changes key =
    Vec.mem key clears || Vec.exists (fun (k, _) -> k = key) updates
  in
  if Vec.mem task_tag_id removals then
    Error (Error.invalid_options "upsert task cannot remove the Task tag with --remove-tags")
  else match Vec.find_opt changes (Vec.append removed (Vec.map fst builtins)) with
  | Some key ->
      Error (Error.invalid_options
        ("cannot change a task property with both task and property options: "
         ^ Edn_util.keyword_to_string key))
  | None ->
    let tags =
      if Vec.mem task_tag_id tags then tags else Vec.push_front tags task_tag_id
    in
    let status = Edn_util.keyword_t "logseq.property/status" in
    let clears = Vec.append removed clears in
    let updates = Vec.append builtins updates in
    let updates, clears =
      if Vec.mem status clears then
        (Vec.push_back updates (status, Edn_util.nil), Vec.filter ((<>) status) clears)
      else (updates, clears)
    in
    Ok (tags, removals, updates, clears)

let resolve_repeat_when invoke_config repo input =
  let open Cli_effect in
  let name = strip_keyword_prefix (String.trim input) in
  let key =
    match Int64.of_string_opt name with
    | Some id -> Property.Key_id id
    | None when String.lowercase_ascii name = "status" ->
        Property.Key_ident (Edn_util.keyword_t "logseq.property/status")
    | None when String.contains name '/' -> Property.Key_ident (Edn_util.keyword_t name)
    | None -> Property.Key_name name
  in
  bind (resolve_writable_property invoke_config repo key) (function
    | Error err -> pure (Error err)
    | Ok (ident, entity) ->
        let property = Edn_util.keyword_to_string ident in
        let invalid = Error (Error.invalid_options
            "expected Status, a checkbox or a property with checked and unchecked choices") in
        if property = "logseq.property/status" then pure (Ok ident)
        else if not (String.starts_with ~prefix:"user.property/" property) then pure invalid
        else if Edn_util.get_string entity "logseq.property/type" = Some "checkbox" then
          pure (Ok ident)
        else
          match id_of_entity entity with
          | None -> pure invalid
          | Some id ->
              map (fun result ->
                  let choices = Option.value ~default:Vec.empty (Edn_util.as_seq result) in
                  let has state = Vec.exists (fun choice ->
                      not (recycled_entity choice) &&
                      Edn_util.get_bool choice "logseq.property/choice-checkbox-state" = Some state)
                      choices in
                  if has true && has false then Ok ident else invalid)
                (closed_values invoke_config repo id))

let resolve_assignee invoke_config repo input =
  let name = strip_page_ref_syntax input in
  let lookup =
    if Cli_primitive.is_uuid_string name then
      pull_entity_by_lookup invoke_config repo page_selector
        (vector_vec (Vec.of_array [| kw "block/uuid"; Edn_util.uuid name |]))
    else Add.pull_pages_by_name invoke_config repo name page_selector
  in
  Cli_effect.map (fun result ->
      Error.bind (unique_match name result) (function
        | Some page when page_entity page && not (recycled_entity page) ->
            (match id_of_entity page with
             | Some id -> Ok id
             | None -> Error (page_not_found ()))
        | _ -> Error (Error.make Error.Page_not_found ("page not found: " ^ name))))
    lookup

let resolve_task_plan invoke_config repo status_input repeat_when assignees assignments
    clear_properties plan =
  let open Cli_effect in
  let ( let* ) request next =
    bind request (function Error err -> pure (Error err) | Ok value -> next value)
  in
  let* status_ident = resolve_task_status invoke_config repo status_input in
  let* task_tag_id = ensure_task_tag_id invoke_config repo in
  let* resolved = resolve_update_plan invoke_config repo plan in
  let* assignments =
    if Vec.is_empty assignees then pure (Ok assignments)
    else
      let pages = Add.all_results (Vec.map (resolve_assignee invoke_config repo) assignees) in
      bind_metadata_option ("--assignee", pages) (fun ids ->
          let key = Property.Key_ident (Edn_util.keyword_t "logseq.property/assignee") in
          let value = vector_vec (Vec.map Edn_util.int64 (Add.unique ids)) in
          pure (Ok (Vec.push_back assignments { Property.key; value })))
  in
  let* assignments =
    match repeat_when with
    | None -> pure (Ok assignments)
    | Some input ->
        bind_metadata_option ("--repeat-when", resolve_repeat_when invoke_config repo input)
          (fun ident ->
             let key = Property.Key_ident (Edn_util.keyword_t (repeat_key "checked-property")) in
             pure (Ok (Vec.push_back assignments { Property.key; value = Edn_util.any ident })))
  in
  pure (merge_task_plan task_tag_id status_ident assignments clear_properties resolved)

(* Check the dates after merging dedicated options, generic edits and stored values. *)
let with_task_dates mode entity ((tags, removed, updates, clears) as plan) apply =
  let lookup name = Vec.assoc_opt (Edn_util.keyword_t name) updates in
  let enabled = Option.bind (lookup (repeat_key "repeated?")) Edn_util.as_bool in
  let error message =
    Cli_effect.pure (Cli_result.error ~command:Command_id.Upsert_task mode
                       (Error.invalid_options message))
  in
  let dates = ["logseq.property/scheduled"; "logseq.property/deadline"] in
  let cleared key = Vec.mem (Edn_util.keyword_t key) clears in
  let date_changed key = Option.is_some (lookup key) || cleared key in
  let repeating = Edn_util.get_bool entity (repeat_key "repeated?") = Some true in
  let changing_trigger = Option.is_some (lookup (repeat_key "checked-property")) in
  match enabled with
  | Some false -> apply plan
  | None when changing_trigger && not repeating ->
      error "repeat settings require --repeat or an existing repeating task"
  | None when not repeating || not (changing_trigger || List.exists date_changed dates) ->
      apply plan
  | _ ->
    let has_date key =
      match lookup key with
      | Some value -> not (Edn_util.is_null value)
      | None -> not (cleared key) && Option.is_some (Edn_util.get entity key)
    in
    match List.filter has_date dates with
    | [] when enabled = None ->
        error "use --no-repeat when clearing the last scheduled date or deadline"
    | [] -> error "repeating tasks require a scheduled date or deadline"
    | [key] ->
        let temporal = Edn_util.keyword_t (repeat_key "temporal-property") in
        apply (tags, removed, Vec.push_back updates (temporal, kw key), clears)
    | _ -> apply plan

let apply_task_plan mode invoke_config repo id uuid resolved =
  let open Cli_effect in
  bind
    (apply_resolved_update_plan ~preserve_task_tag:true invoke_config repo
       (Vec.singleton uuid) resolved)
    (function
      | Error err -> pure (Cli_result.error ~command:Command_id.Upsert_task mode err)
      | Ok _ -> pure (ok_task_ids mode (Vec.singleton id)))

let execute_task_page mode invoke_config repo page resolved =
  let open Cli_effect in
  let missing () =
    pure
      (Cli_result.error ~command:Command_id.Upsert_task mode
         (Error.make Error.Page_not_found "page not found after upsert"))
  in
  bind (Add.pull_pages_by_name invoke_config repo page task_selector) (fun result ->
      match first_entity result with
      | Some entity -> (
          match (id_of_entity entity, uuid_of_entity entity) with
          | Some id, Some uuid ->
              with_task_dates mode entity resolved (apply_task_plan mode invoke_config repo id uuid)
          | _ -> missing ())
      | None ->
          with_task_dates mode Edn_util.nil resolved (fun resolved ->
              bind
                (create_page_with_plan ~preserve_task_tag:true invoke_config repo
                   page resolved)
                (function
                  | Some id -> pure (ok_task_ids mode (Vec.singleton id))
                  | None -> missing ())))

let pull_task_by_uuid invoke_config repo uuid =
  pull_entity_by_lookup invoke_config repo task_selector
    (vector_vec (Vec.of_array [| kw "block/uuid"; Edn_util.uuid uuid |]))

let execute_task_update mode invoke_config repo id uuid resolved =
  let open Cli_effect in
  let pulled =
    match (id, uuid) with
    | Some id, _ -> pull_entity_by_id invoke_config repo task_selector id
    | None, Some uuid -> pull_task_by_uuid invoke_config repo uuid
    | None, None -> pure Edn_util.nil
  in
  bind pulled (fun entity ->
      match (id_of_entity entity, uuid_of_entity entity) with
      | Some node_id, Some node_uuid ->
          with_task_dates mode entity resolved
            (apply_task_plan mode invoke_config repo node_id node_uuid)
      | Some _, None ->
          pure
            (Cli_result.error ~command:Command_id.Upsert_task mode
               (Error.make Error.Upsert_id_not_found "task uuid not found"))
      | None, _ ->
          pure
            (Cli_result.error ~command:Command_id.Upsert_task mode
               (upsert_id_not_found "task" (Option.value id ~default:0L))))

let page_result_with_resolved_plan ?(restore = false) ?rename mode invoke_config
    repo page_id page_uuid resolved =
  let open Cli_effect in
  let ops = resolved_update_plan_ops (Vec.singleton page_uuid) resolved in
  let ops =
    match rename with
    | Some name -> Vec.push_front ops (rename_page_op page_uuid name)
    | None -> ops
  in
  let ops =
    if restore then Vec.push_front ops (restore_recycled_page_op page_uuid)
    else ops
  in
  let result = ok_page_ids mode (Vec.singleton page_id) in
  if Vec.is_empty ops then pure result
  else map (fun _ -> result) (apply_outliner_ops invoke_config repo ops)

let page_result_with_plan ?restore ?rename mode invoke_config repo page_id
    page_uuid plan =
  let open Cli_effect in
  bind (resolve_update_plan invoke_config repo plan) (function
    | Error err ->
        pure (Cli_result.error ~command:Command_id.Upsert_page mode err)
    | Ok resolved ->
        page_result_with_resolved_plan ?restore ?rename mode invoke_config repo
          page_id page_uuid resolved)

let named_pages pages =
  let matches = match Edn_util.as_seq pages with
    | Some pages -> pages
    | None -> invalid_arg "page query must return a sequence"
  in
  let ordinary = Vec.filter (fun e -> not (property_entity e || tag_entity e)) matches in
  if Vec.is_empty ordinary && not (Vec.is_empty matches) then
    Error (Error.invalid_options "Name belongs to a property or tag. Use upsert property or upsert tag.")
  else Ok ordinary

let execute_create_page mode invoke_config repo name restore plan =
  let open Cli_effect in
  bind (Add.pull_pages_by_name invoke_config repo name page_selector)
    (fun existing ->
      match Error.map (fun pages -> Vec.find_opt (fun _ -> true) pages) (named_pages existing) with
      | Error err -> pure (Cli_result.error ~command:Command_id.Upsert_page mode err)
      | Ok (Some page) -> (
          let recycled = recycled_entity page in
          if recycled && not restore then
            pure
              (Cli_result.error ~command:Command_id.Upsert_page mode
                 (recycled_page_error ()))
          else
            match (id_of_entity page, uuid_of_entity page) with
            | Some id, Some uuid ->
                page_result_with_plan ~restore:recycled mode invoke_config repo
                  id uuid plan
            | Some _, None when recycled ->
                pure
                  (Cli_result.error ~command:Command_id.Upsert_page mode
                     (recycled_page_error ()))
            | Some id, None -> pure (ok_page_ids mode (Vec.singleton id))
            | _ ->
                pure
                  (Cli_result.error ~command:Command_id.Upsert_page mode
                     (page_not_found ())))
      | Ok None ->
          bind (resolve_update_plan invoke_config repo plan) (function
            | Error err ->
                pure (Cli_result.error ~command:Command_id.Upsert_page mode err)
            | Ok resolved ->
                bind (create_page_with_plan invoke_config repo name resolved)
                  (function
                    | Some id -> pure (ok_page_ids mode (Vec.singleton id))
                    | None ->
                        pure
                          (Cli_result.error ~command:Command_id.Upsert_page mode
                             (page_not_found ())))))

let execute_update_page_entity ?rename mode invoke_config repo entity restore
    plan =
  let open Cli_effect in
  match id_of_entity entity with
  | None ->
      pure
        (Cli_result.error ~command:Command_id.Upsert_page mode
           (page_not_found ()))
  | Some id when not (page_entity entity) ->
      pure
        (Cli_result.error ~command:Command_id.Upsert_page mode
           (if Option.is_some rename && Option.is_none (uuid_of_entity entity)
            then page_not_found ()
            else upsert_id_type_mismatch "Page" id))
  | Some _ when recycled_entity entity && not restore ->
      pure
        (Cli_result.error ~command:Command_id.Upsert_page mode
           (recycled_page_error ()))
  | Some id -> (
      let recycled = recycled_entity entity in
      match uuid_of_entity entity with
      | Some uuid ->
          page_result_with_plan ?rename ~restore:recycled mode invoke_config
            repo id uuid plan
      | None when recycled ->
          pure
            (Cli_result.error ~command:Command_id.Upsert_page mode
               (recycled_page_error ()))
      | None when Option.is_some rename ->
          pure
            (Cli_result.error ~command:Command_id.Upsert_page mode
               (Error.make Error.Upsert_id_not_found "page uuid not found"))
      | None -> pure (ok_page_ids mode (Vec.singleton id)))

let execute_update_page ?rename mode invoke_config repo id restore plan =
  let open Cli_effect in
  bind (pull_entity_by_id invoke_config repo page_selector id) (fun entity ->
      if Option.is_none (id_of_entity entity) && Option.is_none rename then
        pure
          (Cli_result.error ~command:Command_id.Upsert_page mode
             (upsert_id_not_found "page" id))
      else
        execute_update_page_entity ?rename mode invoke_config repo entity
          restore plan)

let execute_rename_page_by_name mode invoke_config repo name rename restore plan
    =
  let open Cli_effect in
  bind (Add.pull_pages_by_name invoke_config repo name page_selector)
    (fun pages ->
      match named_pages pages with
      | Error err -> pure (Cli_result.error ~command:Command_id.Upsert_page mode err)
      | Ok matches ->
      match Vec.length matches with
      | 0 ->
          pure
            (Cli_result.error ~command:Command_id.Upsert_page mode
               (page_not_found ()))
      | 1 ->
          execute_update_page_entity ~rename mode invoke_config repo
            (Vec.nth matches 0) restore plan
      | _ ->
          let candidates =
            Vec.map
              (fun entity ->
                {
                  Error.id = id_of_entity entity;
                  name = Edn_util.get_string entity "block/title";
                })
              matches
          in
          pure
            (Cli_result.error ~command:Command_id.Upsert_page mode
               (Error.make ~candidates Error.Ambiguous_page_name
                  ("multiple pages match name: " ^ name ^ "; rerun with --id"))))

let update_plan_empty (plan : Property.update_plan) =
  Vec.is_empty plan.update_tags
  && Vec.is_empty plan.remove_tags
  && Vec.is_empty plan.update_properties
  && Vec.is_empty plan.remove_properties

let block_uuids_of_add_action action =
  Vec.filter_map (fun block -> block.Block.uuid) action.Add.blocks

let execute_task_create mode config create_action resolved =
  let action = add_action_of_block_create create_action in
  let extra_ops =
    resolved_update_plan_ops ~preserve_task_tag:true
      (block_uuids_of_add_action action) resolved
  in
  Cli_effect.map (Cli_result.with_command Command_id.Upsert_task)
    (Add.execute_add_block ~extra_ops action config mode)

let execute_create_block mode (action : block_create) config =
  let open Cli_effect in
  bind (Server_runtime.ensure_server config action.repo ~create_empty_db:false)
    (function
    | Error err ->
        pure (Cli_result.error ~command:Command_id.Upsert_block mode err)
    | Ok invoke_config ->
        let blocks =
          match action.markdown_blocks with
          | None -> pure (Ok action.blocks)
          | Some text ->
              map (fun response ->
                Error.map (Vec.map Add.ensure_block_uuids) (Markdown_blocks.of_response response))
                (Transport.thread_api_parse_markdown_blocks invoke_config ~repo:action.repo text)
        in
        bind
          (bind blocks (function
            | Error err -> pure (Error err)
            | Ok blocks -> resolve_blocks_inline_properties ~dry_run:action.dry_run
                             invoke_config action.repo blocks)) (function
          | Error err ->
              pure (Cli_result.error ~command:Command_id.Upsert_block mode err)
          | Ok blocks ->
              let action = { action with blocks } in
              let resolved_plan_effect =
                if update_plan_empty action.update_plan then pure (Ok None)
                else
                  map
                    (function
                      | Ok plan -> Ok (Some plan) | Error err -> Error err)
                    (resolve_update_plan
                       invoke_config action.repo
                       action.update_plan)
              in
              bind resolved_plan_effect (function
                | Error err ->
                    pure
                      (Cli_result.error ~command:Command_id.Upsert_block mode
                         err)
                | Ok resolved_plan ->
                    let add_action =
                      add_action_of_block_create
                        {
                          action with
                          blocks = Vec.map strip_block_properties action.blocks;
                        }
                    in
                    let extra_ops =
                      Vec.append
                        (inline_property_ops action.blocks)
                        (match resolved_plan with
                        | None -> Vec.empty
                        | Some resolved_plan ->
                            resolved_update_plan_ops
                              (block_uuids_of_add_action add_action)
                              resolved_plan)
                    in
                    Add.execute_add_block ~extra_ops ~dry_run:action.dry_run
                      add_action config mode)))

let rec repo = function
  | With_settings (action, _) -> repo action
  | Upsert_block (Block_create a) -> a.repo
  | Upsert_block (Block_update a) -> a.repo
  | Upsert_page { repo; _ }
  | Upsert_task { repo; _ }
  | Upsert_asset { repo; _ }
  | Upsert_tag { repo; _ }
  | Upsert_property { repo; _ } ->
      repo

let rec graph = function
  | With_settings (action, _) -> graph action
  | Upsert_block (Block_create a) -> a.graph
  | Upsert_block (Block_update a) -> a.graph
  | Upsert_page { graph; _ }
  | Upsert_task { graph; _ }
  | Upsert_asset { graph; _ }
  | Upsert_tag { graph; _ }
  | Upsert_property { graph; _ } ->
      graph

let settings_op name args =
  vector_vec (Vec.of_array [|kw name; vector_vec (Vec.of_array args)|])

let choice_ops ident existing edits =
  let by_name = Hashtbl.create 16 in
  Vec.iter (fun value -> Hashtbl.add by_name (closed_value_display value)
      (Option.get (uuid_of_entity value))) existing;
  let lookup name = match Hashtbl.find_opt by_name name with
    | Some uuid -> Edn_util.uuid uuid
    | None -> invalid_arg ("Unknown choice " ^ name) in
  try
    Ok (Vec.filter_map (function
      | Drop name -> Some (settings_op "delete-closed-value" [|kw ident; lookup name|])
      | Put (None, name) when Hashtbl.mem by_name name -> None
      | Put (before, name) ->
          if Hashtbl.mem by_name name then invalid_arg ("Choice already exists: " ^ name);
          let fields = Vec.singleton (kw "value", Edn_util.string name) in
          let fields = match before with
            | None -> fields
            | Some old -> Vec.push_back fields (kw "id", lookup old) in
          Some (settings_op "upsert-closed-value" [|kw ident; Edn_util.map_vec fields|])) edits)
  with Invalid_argument message -> Error (Error.invalid_options message)

let order_choices config repo id ident edits =
  let open Cli_effect in
  let ( let* ) = bind in
  let* values = closed_values config repo id in
  let choices = Option.get (Edn_util.as_seq values) in
  let by_name = Hashtbl.create 16 in
  Vec.iter (fun item -> Hashtbl.add by_name (closed_value_display item)
    (Option.get (uuid_of_entity item))) choices;
  let wanted = Vec.filter_map (function
    | Drop _ -> None
    | Put (_, name) -> Some (Hashtbl.find by_name name)) edits in
  let ordered = Vec.mapi (fun i uuid ->
    uuid_of_entity (Vec.nth choices i) = Some uuid) wanted |> Vec.for_all Fun.id in
  if ordered then pure ()
  else
    let front = ref (Option.get (uuid_of_entity (Vec.peek_front choices))) in
    let move source =
      let target = !front in
      front := source;
      if source = target then pure ()
      else map ignore (Transport.thread_api_reorder_choice config ~repo ~ident ~source ~target)
    in
    map ignore (map_s move (Vec.rev wanted))

let apply_settings config repo id changes =
  let open Cli_effect in
  let ( let* ) = bind in
  let selector = vector_vec (Vec.of_array [|kw "db/ident"; kw "block/uuid";
    kw "logseq.property/type"; kw "logseq.property/built-in?"|]) in
  let* entity = pull_entity_by_id config repo selector id in
  let uuid = Option.get (uuid_of_entity entity) in
  let props = Vec.map (fun (key, value) ->
    settings_op "set-block-property" [|Edn_util.uuid uuid; kw key; value|]) changes.properties in
  let* choices =
    if Vec.is_empty changes.edits then pure (Ok (Vec.empty, None))
    else if entity_property_type entity <> Some "default"
         || Edn_util.get_bool entity "logseq.property/built-in?" = Some true then
      pure (Error (Error.invalid_options "Choices require a user-defined default property"))
    else
      let ident = Option.get (Edn_util.get_string entity "db/ident") in
      let load () =
        let* values = closed_values config repo id in
        let existing = Option.get (Edn_util.as_seq values) in
        pure (Vec.is_empty existing, choice_ops ident existing changes.edits) in
      let* empty, planned = load () in
      let* planned = match planned with
        | Ok ops when empty && Vec.length ops > 1 ->
            (* The first choice promotes values already held by the graph.
               Re-read that result before inserting the remaining labels. *)
            let* _ = apply_outliner_ops config repo (Vec.singleton (Vec.peek_front ops)) in
            map snd (load ())
        | _ -> pure planned in
      pure (Error.map (fun ops -> ops, Some ident) planned)
  in
  match choices with
  | Error err -> pure (Error err)
  | Ok (choices, ident) ->
      let ops = Vec.append props choices in
      let* () = if Vec.is_empty ops then pure () else map ignore (apply_outliner_ops config repo ops) in
      let* () = match ident with
        | Some ident -> order_choices config repo id ident changes.edits
        | None -> pure () in
      let* () = match changes.pin with
        | Some pin -> map ignore (Transport.thread_api_set_page_favorite config ~repo ~uuid pin)
        | None -> pure () in
      pure (Ok ())

let rec execute_with_mode action config mode =
  let open Cli_effect in
  match action with
  | With_settings (base, changes) ->
      let ( let* ) = bind in
      let* result = execute_with_mode base config mode in
      if Cli_result.is_error result then pure result
      else
        let fail err = pure (Cli_result.error ?command:result.command mode err) in
        let graph_repo = repo base in
        let* server = Server_runtime.ensure_server config graph_repo ~create_empty_db:false in
        (match server, result_ids_of_cli_result result with
         | Error err, _ -> fail err
         | Ok invoke_config, Some ids when Vec.length ids = 1 ->
             let* applied = apply_settings invoke_config graph_repo (Vec.peek_front ids) changes in
             (match applied with Ok () -> pure result | Error err -> fail err)
         | _ -> fail (Error.invalid_options "Expected one entity for settings"))
  | Upsert_block (Block_create action) ->
      execute_create_block mode action config
  | Upsert_block (Block_update action) ->
      map
        (Cli_result.with_command Command_id.Upsert_block)
        (Update.execute ~resolve_update_ops (update_action_of_block_update action) config mode)
  | Upsert_tag
      {
        repo;
        mode = Create;
        name = Some name;
        add_properties;
        remove_properties;
        extends;
        remove_extends;
        _;
      } ->
      bind (Server_runtime.ensure_server config repo ~create_empty_db:false)
        (function
        | Error err ->
            pure (Cli_result.error ~command:Command_id.Upsert_tag mode err)
        | Ok invoke_config ->
            execute_create_tag mode invoke_config repo name ~add_properties
              ~remove_properties ~extends ~remove_extends)
  | Upsert_tag
      {
        repo;
        mode = Update;
        id = Some id;
        name;
        add_properties;
        remove_properties;
        extends;
        remove_extends;
        _;
      } ->
      bind (Server_runtime.ensure_server config repo ~create_empty_db:false)
        (function
        | Error err ->
            pure (Cli_result.error ~command:Command_id.Upsert_tag mode err)
        | Ok invoke_config ->
            execute_update_tag mode invoke_config repo id name ~add_properties
              ~remove_properties ~extends ~remove_extends)
  | Upsert_tag _ ->
      pure
        (Cli_result.error ~command:Command_id.Upsert_tag mode
           (Error.make Error.Not_implemented "upsert tag is not implemented"))
  | Upsert_page { repo; mode = page_mode; id; page; rename; restore; plan; _ }
    ->
      bind (Server_runtime.ensure_server config repo ~create_empty_db:false)
        (function
        | Error err ->
            pure (Cli_result.error ~command:Command_id.Upsert_page mode err)
        | Ok invoke_config -> (
            match (page_mode, id, page, rename) with
            | Create, None, Some page, None ->
                execute_create_page mode invoke_config repo page restore plan
            | Update, Some id, _, rename ->
                execute_update_page ?rename mode invoke_config repo id restore
                  plan
            | Update, None, Some page, Some rename ->
                execute_rename_page_by_name mode invoke_config repo page rename
                  restore plan
            | _ -> invalid_arg "invalid upsert page action"))
  | Upsert_property
      { repo; mode = Create; name = Some name; schema; classes; _ } ->
      bind (Server_runtime.ensure_server config repo ~create_empty_db:false)
        (function
        | Error err ->
            pure (Cli_result.error ~command:Command_id.Upsert_property mode err)
        | Ok invoke_config ->
            execute_create_property mode invoke_config repo name schema classes)
  | Upsert_property { repo; mode = Update; id = Some id; name; schema; classes; _ } ->
      bind (Server_runtime.ensure_server config repo ~create_empty_db:false)
        (function
        | Error err ->
            pure (Cli_result.error ~command:Command_id.Upsert_property mode err)
        | Ok invoke_config ->
            execute_update_property mode invoke_config repo id name schema classes)
  | Upsert_property _ ->
      pure
        (Cli_result.error ~command:Command_id.Upsert_property mode
           (Error.make Error.Not_implemented
              "upsert property is not implemented"))
  | Upsert_asset { repo; mode = Update; id; uuid; content; _ } ->
      bind (Server_runtime.ensure_server config repo ~create_empty_db:false)
        (function
        | Error err ->
            pure (Cli_result.error ~command:Command_id.Upsert_asset mode err)
        | Ok invoke_config ->
            execute_update_asset mode invoke_config repo id uuid content)
  | Upsert_asset
      {
        repo;
        mode = Create;
        path = Some path;
        create_action = Some create_action;
        _;
      } ->
      execute_create_asset mode config repo path create_action
  | Upsert_asset _ ->
      pure
        (Cli_result.error ~command:Command_id.Upsert_asset mode
           (Error.make Error.Not_implemented "upsert asset is not implemented"))
  | Upsert_task { repo; mode = task_mode; id; uuid; page; create_action; status_input;
                  repeat_when; assignees; update_properties; clear_properties; plan; _ } ->
      let error err = pure (Cli_result.error ~command:Command_id.Upsert_task mode err) in
      bind (Server_runtime.ensure_server config repo ~create_empty_db:false)
        (function
        | Error err -> error err
        | Ok invoke_config ->
            bind
              (resolve_task_plan invoke_config repo status_input repeat_when assignees
                 update_properties clear_properties plan) (function
              | Error err -> error err
              | Ok resolved ->
                  match (task_mode, page, create_action) with
                  | Page, Some page, _ ->
                      execute_task_page mode invoke_config repo page resolved
                  | Create, _, Some action ->
                      with_task_dates mode Edn_util.nil resolved
                        (execute_task_create mode config action)
                  | Update, _, _ ->
                      execute_task_update mode invoke_config repo id uuid resolved
                  | _ -> invalid_arg "invalid upsert task action"))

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
      meta ~examples:(Vec.singleton "logseq upsert batch --graph my-graph --file ops.json")
        Command_id.Upsert_batch "Run ordered upserts, stopping on error. Earlier writes remain committed.";
      meta
        ~examples:
          (Vec.of_array
             [|
               "logseq upsert block --graph my-graph --target-page Home \
                --content \"New block\"";
               "logseq upsert block --graph my-graph --id 123 --content \
                \"Updated content\"";
               "logseq upsert block --graph my-graph --id 195 --update-properties \
                '{:block/link 194}'";
               "logseq upsert block --graph my-graph --id 123 --target-page \
                Home";
               "logseq upsert block --graph my-graph --target-page Meeting \
                Notes --content \"AI summary of the discussion\" --update-tags \
                '[\"AI-GENERATED\"]'";
               "logseq upsert block --graph my-graph --target-page Home \
                --blocks '- Parent'";
               "logseq upsert block --graph my-graph --target-page Home \
                --blocks-file ./blocks.md --dry-run";
             |])
        Command_id.Upsert_block "Upsert block";
      meta
        ~examples:
          (Vec.of_array
             [|
               "logseq upsert page --graph my-graph --page Home --update-tags \
                '[\"project\"]'";
               "logseq upsert page --graph my-graph --page Home --rename \"New \
                Home\"";
               "logseq upsert page --graph my-graph --id 999 \
                --update-properties '{:logseq.property/description \
                \"Example\"}'";
             |])
        Upsert_page "Upsert page";
      meta
        ~examples:
          (Vec.of_array
             [|
               "logseq upsert task --graph my-graph --content \"Ship release\" \
                --target-page Home --status todo --priority high --scheduled \
                \"2026-02-10T08:00:00.000Z\" --deadline \
                \"2026-02-12T18:00:00.000Z\"";
               "logseq upsert task --graph my-graph --page \"Weekly Plan\" \
                --status doing --scheduled 2027-01-04 --repeat +1w \
                --assignee Alice --assignee Bob";
               "logseq upsert task --graph my-graph --id 123 --no-status \
                --no-priority";
             |])
        Upsert_task "Upsert task";
      meta
        ~examples:
          (Vec.of_array
             [|
               "logseq upsert asset --graph my-graph --path ./assets/logo.png \
                --target-page Home";
               "logseq upsert asset --graph my-graph --id 123 --content \
                \"Updated asset title\"";
             |])
        Upsert_asset "Upsert asset";
      meta
        ~examples:
          (Vec.of_array
             [|
               "logseq upsert tag --graph my-graph --name project";
               "logseq upsert tag --graph my-graph --id 200 --name Project \
                Renamed";
               "logseq upsert tag --graph my-graph --name project \
                --add-properties '[\"status\" \"owner\"]'";
             |])
        Upsert_tag "Upsert tag";
      meta
        ~examples:
          (Vec.of_array
             [|
               "logseq upsert property --graph my-graph --name status --type \
                default --cardinality one";
               "logseq upsert property --graph my-graph --id 321 --hide true";
               "logseq upsert property --graph my-graph --id 321 --ui-position \
                block-right";
             |])
        Upsert_property "Upsert property";
    |]

let execute action config =
  let (Output.Mode.Packed mode) = Output_mode.for_config config in
  execute_with_mode action config mode

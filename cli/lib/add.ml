type opts = {
  target_id : Cli_primitive.db_id option;
  target_uuid : Cli_primitive.uuid option;
  target_page_name : string option;
  pos : Block.position option;
  status : string option;
  tags_edn : string option;
  properties_edn : string option;
  content : string option;
  blocks_markdown : string option;
  blocks_file : Cli_primitive.path option;
}

type action = {
  repo : Cli_primitive.repo;
  graph : Cli_primitive.graph;
  target_id : Cli_primitive.db_id option;
  target_uuid : Cli_primitive.uuid option;
  target_page_name : string option;
  pos : Block.position;
  status : Cli_primitive.keyword option;
  tags : Selector.tag Rrbvec.t;
  properties : Property.assignment Rrbvec.t;
  blocks : Block.t Rrbvec.t;
  markdown_blocks : string option;
}

let kw value = Edn_util.keyword value
let vector_vec values = Edn_util.vector_vec values
let vector values = vector_vec values
let edn_value_of_string ~label text =
  try Ok (Edn_util.of_edn_string text)
  with Melange_edn_melange.Parse_error _ ->
    Error (Error.invalid_options ("invalid " ^ label ^ " edn"))

let strip_tag_prefix value =
  let value = String.trim value in
  let rec loop index =
    if index < String.length value && value.[index] = '#' then loop (index + 1)
    else index
  in
  let start = loop 0 in
  String.sub value start (String.length value - start) |> String.trim

let tag_of_value value =
  match
    ( Edn_util.as_int64 value,
      Edn_util.as_uuid value,
      Edn_util.as_keyword_t value,
      Edn_util.as_string value )
  with
  | Some id, _, _, _ -> Some (Selector.Tag_id id)
  | _, Some uuid, _, _ -> Some (Tag_uuid uuid)
  | _, _, Some ident, _ -> Some (Tag_ident ident)
  | _, _, _, Some value ->
      let value = strip_tag_prefix value in
      if value = "" then None
      else if Cli_primitive.is_uuid_string value then Some (Tag_uuid value)
      else if value.[0] = ':' then Some (Tag_ident (Edn_util.keyword_t value))
      else Some (Tag_name value)
  | _ -> None

let parse_tags_option = function
  | None -> Ok Vec.empty
  | Some text ->
      Error.bind (edn_value_of_string ~label:"tags" text) (fun value ->
          match Edn_util.as_vector value with
          | Some values when Vec.is_empty values ->
              Error (Error.invalid_options "tags must be a non-empty vector")
          | Some values ->
              let rec loop acc values =
                match Vec.pop_front values with
                | None -> Ok acc
                | Some (value, rest) -> (
                    match tag_of_value value with
                    | Some tag -> loop (Vec.push_back acc tag) rest
                    | None ->
                        Error
                          (Error.invalid_options
                             "tags must be strings, keywords, uuids, or ids"))
              in
              loop Vec.empty values
          | None -> Error (Error.invalid_options "tags must be a vector"))

let parse_tags_vector_option = parse_tags_option

let normalize_property_name value =
  let value = String.trim value in
  if value = "" then None else Some (Edn_util.keyword_t value)

let property_key_of_value value =
  match
    ( Edn_util.as_int64 value,
      Edn_util.as_keyword_t value,
      Edn_util.as_string value )
  with
  | Some id, _, _ -> Some (Property.Key_id id)
  | _, Some ident, _ -> Some (Key_ident ident)
  | _, _, Some value ->
      Option.map
        (fun ident -> Property.Key_ident ident)
        (normalize_property_name value)
  | _ -> None

let parse_properties_option ?(allow_non_built_in = false) = function
  | None -> Ok Vec.empty
  | Some text ->
      let _ = allow_non_built_in in
      Error.bind (edn_value_of_string ~label:"properties" text) (fun value ->
          match Edn_util.as_map value with
          | Some fields when Vec.is_empty fields ->
              Error (Error.invalid_options "properties must be a non-empty map")
          | Some fields ->
              let rec loop acc fields =
                match Vec.pop_front fields with
                | None -> Ok acc
                | Some ((key, value), rest) -> (
                    match property_key_of_value key with
                    | Some key ->
                        loop (Vec.push_back acc { Property.key; value }) rest
                    | None ->
                        Error
                          (Error.invalid_options
                             ("invalid property key: "
                             ^ Melange_edn_melange.to_edn_string key)))
              in
              loop Vec.empty fields
          | None -> Error (Error.invalid_options "properties must be a map"))

let parse_properties_vector_option ?(allow_non_built_in = false) = function
  | None -> Ok Vec.empty
  | Some text ->
      let _ = allow_non_built_in in
      Error.bind (edn_value_of_string ~label:"properties" text) (fun value ->
          match Edn_util.as_vector value with
          | Some values when Vec.is_empty values ->
              Error
                (Error.invalid_options "properties must be a non-empty vector")
          | Some values ->
              let rec loop acc values =
                match Vec.pop_front values with
                | None -> Ok acc
                | Some (value, rest) -> (
                    match property_key_of_value value with
                    | Some key -> loop (Vec.push_back acc key) rest
                    | None ->
                        Error
                          (Error.invalid_options
                             ("invalid property key: "
                             ^ Melange_edn_melange.to_edn_string value)))
              in
              loop Vec.empty values
          | None -> Error (Error.invalid_options "properties must be a vector"))

let normalize_status value =
  match String.lowercase_ascii (String.trim value) with
  | "" -> None
  | "todo" | "later" -> Some (Edn_util.keyword_t "logseq.property/status.todo")
  | "doing" | "now" | "in-progress" | "in progress" | "inprogress" ->
      Some (Edn_util.keyword_t "logseq.property/status.doing")
  | "done" -> Some (Edn_util.keyword_t "logseq.property/status.done")
  | "wait" | "waiting" | "backlog" ->
      Some (Edn_util.keyword_t "logseq.property/status.backlog")
  | "canceled" | "cancelled" ->
      Some (Edn_util.keyword_t "logseq.property/status.canceled")
  | "in-review" | "in_review" | "inreview" ->
      Some (Edn_util.keyword_t "logseq.property/status.in-review")
  | value when String.length value > 0 && value.[0] = ':' ->
      Some (Edn_util.keyword_t value)
  | _ -> None

let invalid_options (opts : opts) =
  let target_selectors =
    Vec.filter Option.is_some
      (Vec.of_array
         [|
           Option.map Int64.to_string opts.target_id;
           opts.target_uuid;
           Option.map String.trim opts.target_page_name;
         |])
  in
  let nonempty = function
    | Some value -> String.trim value <> ""
    | None -> false
  in
  let has_blocks =
    nonempty opts.blocks_markdown || Option.is_some opts.blocks_file
  in
  let has_metadata = nonempty opts.tags_edn || nonempty opts.properties_edn in
  let input_sources =
    Vec.filter Option.is_some
      (Vec.of_array [| opts.content; opts.blocks_markdown; opts.blocks_file |])
  in
  let multiple_input_sources = Vec.length input_sources > 1 in
  let invalid_target_uuid =
    match opts.target_uuid with
    | Some uuid -> not (Cli_primitive.is_uuid_string uuid)
    | None -> false
  in
  match (opts.pos, opts.target_page_name, target_selectors) with
  | _, _, _ when invalid_target_uuid ->
      Some "Option target-uuid must be a valid UUID string"
  | Some Block.Sibling, Some page, _ when String.trim page <> "" ->
      Some "--pos sibling is only valid for block targets"
  | Some Block.Sibling, _, selectors when Vec.is_empty selectors ->
      Some "--pos sibling is only valid for block targets"
  | _, _, _ when Vec.length target_selectors > 1 ->
      Some
        "only one of --target-id, --target-uuid, or --target-page-name is \
         allowed"
  | _, _, _ when has_blocks && has_metadata ->
      Some
        "tags and properties cannot be combined with --blocks or --blocks-file"
  | _, _, _ when multiple_input_sources ->
      Some "only one of --content, --blocks, or --blocks-file is allowed"
  | _ -> None

module Node_crypto = struct
  external random_uuid : unit -> string = "randomUUID" [@@mel.module "crypto"]
end

let generate_uuid = Node_crypto.random_uuid
let unique = Uuid_refs_types.unique_preserve_order

let ensure_block_uuid block =
  match block.Block.uuid with
  | Some _ -> block
  | None -> { block with uuid = Some (generate_uuid ()) }

let rec ensure_block_uuids block =
  let children = Vec.map ensure_block_uuids block.Block.children in
  ensure_block_uuid { block with children }

let read_file path = Cli_unix.read_text_file path

let read_blocks (opts : opts) args =
  let markdown_result text =
    if String.trim text = "" then
      Error
        (Error.make Error.Invalid_blocks "blocks markdown must not be blank")
    else Ok (Vec.empty, Some text)
  in
  match
    ( opts.blocks_markdown,
      opts.blocks_file,
      Option.map String.trim opts.content )
  with
  | Some text, _, _ -> markdown_result text
  | None, Some path, _ -> (
      try markdown_result (read_file path)
      with Cli_unix.Cli_unix_error (_, _, detail) ->
        Error
          (Error.make Error.Invalid_blocks
             ("cannot read blocks file \"" ^ path ^ "\": " ^ detail)))
  | None, None, Some content when content <> "" ->
      Ok (Vec.singleton (Block.make ~title:content ()), None)
  | None, None, _ when not (Vec.is_empty args) ->
      Ok (Vec.singleton (Block.make ~title:(Vec.string_concat " " args) ()), None)
  | _ -> Error (Error.make Error.Missing_content "content is required")

let build_add_block_action (opts : opts) args repo =
  match invalid_options opts with
  | Some message -> Error (Error.invalid_options message)
  | None ->
      Error.bind (read_blocks opts args) (fun (blocks, markdown_blocks) ->
          Error.bind (parse_tags_option opts.tags_edn) (fun tags ->
              Error.bind (parse_properties_option opts.properties_edn)
                (fun properties ->
                  let pos = Option.value opts.pos ~default:Block.Last_child in
                  let status = Option.bind opts.status normalize_status in
                  match (Option.map String.trim opts.status, status) with
                  | Some status_text, None when status_text <> "" ->
                      Error
                        (Error.invalid_options
                           ("invalid status: " ^ status_text))
                  | _ ->
                      let blocks = Vec.map ensure_block_uuids blocks in
                      Ok
                        {
                          repo;
                          graph = Cli_config.repo_to_graph repo;
                          target_id = opts.target_id;
                          target_uuid = opts.target_uuid;
                          target_page_name = opts.target_page_name;
                          pos;
                          status;
                          tags;
                          properties;
                          blocks;
                          markdown_blocks;
                        })))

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

let tag_selector =
  vector_vec
    (Vec.of_array
       [|
         kw "db/id";
         kw "block/uuid";
         kw "block/name";
         kw "block/title";
         Edn_util.map_vec
           (Vec.of_array
              [|
                (kw "block/tags", vector_vec (Vec.of_array [| kw "db/ident" |]));
              |]);
         kw "logseq.property/public?";
         kw "logseq.property/built-in?";
       |])

let property_entity_selector =
  vector_vec
    (Vec.of_array
       [|
         kw "db/id";
         kw "db/ident";
         kw "block/name";
         kw "block/title";
         kw "logseq.property/type";
         kw "db/cardinality";
         kw "logseq.property/public?";
       |])

let rec first_entity value =
  match Edn_util.as_seq value with
  | Some values when not (Vec.is_empty values) ->
      first_entity (Vec.peek_front values)
  | _ -> (
      match Edn_util.as_map value with
      | Some _ -> Some value
      | None -> None)

let uuid_of_entity value =
  Option.bind (Edn_util.get value "block/uuid") Edn_util.as_string_like

let id_of_entity value = Edn_util.get_int64 value "db/id"

let ident_of_entity value =
  Option.bind (Edn_util.get value "db/ident") Edn_util.as_keyword_t

let recycled_entity value =
  Option.is_some (Edn_util.get value "logseq.property/deleted-at")

(* Page names are not unique: a recycled page can share a name with a live
   one. Prefer a live match; report recycled only when every match is
   recycled. *)
let live_or_all_recycled result =
  let entities =
    match Edn_util.as_seq result with
    | Some items -> items
    | None -> (
        match Edn_util.as_map result with
        | Some _ -> Vec.singleton result
        | None -> Vec.empty)
  in
  match Vec.find_opt (fun e -> not (recycled_entity e)) entities with
  | Some entity -> `Live entity
  | None when not (Vec.is_empty entities) -> `All_recycled
  | None -> `Missing

let page_not_found () = Error.make Error.Page_not_found "page not found"
let recycled_page_error () = Error.make Error.Recycled_page "page is recycled"

let pull_entity config repo selector lookup =
  Transport.thread_api_pull config ~repo
    ~selector:(Edn_util.expect_vector_t "add pull selector" selector)
    ~lookup

let apply_outliner_ops ?(batch = false) ?(created_uuids = Vec.empty) ?stress_uuids config repo ops =
  let options =
    if batch || Vec.length ops > 1 then
      Vec.singleton (kw "outliner-op", kw "apply-outliner-ops")
    else Vec.empty
  in
  let options =
    if Vec.is_empty created_uuids then options
    else
      Vec.push_back options
        (kw "cli/created-block-uuids", Edn_util.vector_vec (Vec.map Edn_util.uuid created_uuids))
  in
  let options =
    match stress_uuids with
    | None -> options
    | Some uuids ->
        Vec.push_back options (kw "stress/create-tree-uuids", uuids)
  in
  Transport.thread_api_apply_outliner_ops config ~repo
    ~ops:(Edn_util.vector_t_vec ops)
    ~options:(Edn_util.map_t_vec options)

let create_page_op name uuid =
    Edn_util.vector_vec
      (Vec.of_array
         [|
           kw "create-page";
           Edn_util.vector_vec
             (Vec.of_array
                [|
                  Edn_util.string name;
                  Edn_util.map_vec
                    (Vec.of_array
                       [|
                         (kw "uuid", Edn_util.uuid uuid);
                         (kw "split-namespace?", Edn_util.bool true);
                       |]);
                |]);
         |])

let create_page config repo name uuid =
  apply_outliner_ops config repo (Vec.singleton (create_page_op name uuid))

let pull_pages_by_name config repo =
  Transport.thread_api_lookup_named config ~repo ~kind:"page"

let pull_live_page_by_name config repo =
  Transport.thread_api_lookup_named config ~repo ~kind:"live-page"

let pull_tag_by_name config repo =
  Transport.thread_api_lookup_named config ~repo ~kind:"tag"

let find_tag_by_name config repo name =
  Cli_effect.map first_entity (pull_tag_by_name config repo name tag_selector)

let pull_property_by_name config repo =
  Transport.thread_api_lookup_named config ~repo ~kind:"property"

(* The apply-outliner-ops invoke returns {:result <op-result>}; the
   create-page op result is [title page-uuid]. *)
let created_page_uuid create_result =
  let op_result =
    match Edn_util.get create_result "result" with
    | Some value -> value
    | None -> create_result
  in
  match
    (Edn_util.as_vector op_result, Edn_util.as_list op_result)
  with
  | Some values, _ -> (
      match Vec.nth_opt values 1 with
      | Some value -> Edn_util.as_string_like value
      | None -> None)
  | _, Some values -> (
      match Vec.nth_opt values 1 with
      | Some value -> Edn_util.as_string_like value
      | None -> None)
  | _ -> None

let resolve_add_target config (action : action) =
  let open Cli_effect in
  let block_target lookup =
    bind
      (pull_entity config action.repo
         (vector_vec
            (Vec.of_array
               [|
                 kw "db/id";
                 kw "block/uuid";
                 kw "block/title";
                 kw "logseq.property/deleted-at";
               |]))
         lookup)
      (fun block ->
        match uuid_of_entity block with
        | Some _ when recycled_entity block ->
            pure
              (Error
                 (Error.make Error.Recycled_page "target block is recycled"))
        | Some uuid -> pure (Ok (Edn_util.uuid uuid))
        | None ->
            pure
              (Error
                 (Error.make Error.Target_not_found "target block not found")))
  in
  match (action.target_id, action.target_uuid, action.target_page_name) with
  | Some id, _, _ -> block_target (Edn_util.int64 id)
  | None, Some uuid, _ ->
      block_target
        (vector_vec (Vec.of_array [| kw "block/uuid"; Edn_util.uuid uuid |]))
  | None, None, Some page_name ->
      bind
        (pull_pages_by_name config action.repo page_name page_selector)
        (fun result ->
          match live_or_all_recycled result with
          | `All_recycled -> pure (Error (recycled_page_error ()))
          | `Live entity -> (
              match uuid_of_entity entity with
              | Some uuid -> pure (Ok (Edn_util.uuid uuid))
              | None -> pure (Error (page_not_found ())))
          | `Missing ->
              pure
                (Ok
                   (vector_vec
                       (Vec.of_array
                          [|
                            kw "block/name"; Edn_util.string page_name;
                          |]))))
  | None, None, None ->
      pure
        (Error
           (Error.make Error.Missing_target "target page or block is required"))

let flatten_blocks blocks =
  let rec flatten_one parent_uuid block =
    let parent =
      match parent_uuid with
      | Some uuid -> Some (Selector.Block_uuid uuid)
      | None -> block.Block.parent
    in
    let children = block.children in
    let block = { block with parent; children = Vec.empty } in
    let child_parent_uuid = block.Block.uuid in
    Vec.push_front
      (Vec.concat_map (flatten_one child_parent_uuid) children)
      block
  in
  Vec.concat_map (flatten_one None) blocks

let insert_opts position =
  Edn_util.map_vec
    (Vec.of_array
       [|
         (kw "relative-position", Edn_util.string (Block.relative_position position));
         (kw "keep-uuid?", Edn_util.bool true);
         (kw "replace-empty-target?", Edn_util.bool false);
         (kw "outliner-op", kw "insert-blocks");
       |])

let collect_action_block_uuids blocks =
  blocks |> flatten_blocks
  |> Vec.map (fun block -> Option.get block.Block.uuid)
  |> Uuid_refs_types.unique_preserve_order

let result_ids ids =
  Edn_util.map_vec
    (Vec.of_array
       [|
         ( kw "result",
           Edn_util.vector_vec (ids |> Vec.map (fun id -> Edn_util.int64 id)) );
       |])

let lookup_of_tag = function
  | Selector.Tag_id id -> Edn_util.int64 id
  | Tag_name name -> Edn_util.string (Cli_text.lookup_name name)
  | Tag_ident ident -> Edn_util.any ident
  | Tag_uuid uuid ->
      vector_vec (Vec.of_array [| kw "block/uuid"; Edn_util.uuid uuid |])

let tag_entity value =
  match Option.bind (Edn_util.get value "block/tags") Edn_util.as_seq with
  | Some tags ->
      Vec.exists
        (fun tag ->
          match
            Option.bind (Edn_util.get tag "db/ident") Edn_util.as_string_like
          with
          | Some "logseq.class/Tag" -> true
          | _ -> false)
        tags
  | None -> false

let resolve_tag_entity invoke_config repo tag =
  let open Cli_effect in
  let tag_not_found = Error.make Error.Tag_not_found "tag not found" in
  match tag with
  | Selector.Tag_name name ->
      bind (find_tag_by_name invoke_config repo name) (function
        | Some entity when Option.is_some (id_of_entity entity) ->
            pure (Ok (Entity.of_value entity))
        | _ -> pure (Error (Error.make Error.Tag_not_found ("tag not found: " ^ name))))
  | _ ->
      bind
        (pull_entity invoke_config repo tag_selector (lookup_of_tag tag))
        (fun entity ->
          match first_entity entity with
          | Some entity
            when Option.is_some (id_of_entity entity) && tag_entity entity ->
              pure (Ok (Entity.of_value entity))
          | _ -> pure (Error tag_not_found))

(* Concurrent per-element resolution: every effect is constructed eagerly
   so its HTTP request is in flight immediately, then the results fold in
   input order so the first error still wins deterministically. *)
let all_results tasks =
  let open Cli_effect in
  map
    (fun results ->
      Vec.fold_left
        (fun acc result ->
          match (acc, result) with
          | Error _, _ -> acc
          | Ok _, Error err -> Error err
          | Ok acc, Ok value -> Ok (Vec.push_back acc value))
        (Ok Vec.empty) results)
    (all tasks)

let resolve_tag_entities invoke_config repo tags =
  all_results (Vec.map (resolve_tag_entity invoke_config repo) tags)

let resolve_tags invoke_config repo tags =
  if Vec.is_empty tags then Cli_effect.pure (Ok Vec.empty)
  else resolve_tag_entities invoke_config repo tags

let lookup_property_entity invoke_config repo = function
  | Property.Key_id id ->
      pull_entity invoke_config repo property_entity_selector
        (Edn_util.int64 id)
  | Key_ident ident ->
      pull_entity invoke_config repo property_entity_selector
        (vector_vec (Vec.of_array [| kw "db/ident"; Edn_util.any ident |]))
  | Key_name name ->
      let open Cli_effect in
      bind
        (pull_property_by_name invoke_config repo name property_entity_selector)
        (fun result ->
          match first_entity result with
          | Some entity when Option.is_some (id_of_entity entity) -> pure entity
          | _ ->
              let ident = Edn_util.keyword_t name in
              pull_entity invoke_config repo property_entity_selector
                (vector_vec
                   (Vec.of_array [| kw "db/ident"; Edn_util.any ident |])))

let resolve_property_ident_and_type
    ?(resolve_unqualified_ident = false)
    ?(selector = property_entity_selector)
    ?(not_found =
      fun _ -> Error.make Error.Property_not_found "property not found")
    invoke_config repo ~need_type key =
  let open Cli_effect in
  let ident_label ident =
    let raw = Edn_util.keyword_to_string ident in
    if String.length raw > 0 && raw.[0] = ':' then
      String.sub raw 1 (String.length raw - 1)
    else raw
  in
  let is_qualified_ident ident = String.contains (ident_label ident) '/' in
  let ident_lookup ident =
    vector_vec (Vec.of_array [| kw "db/ident"; Edn_util.any ident |])
  in
  let pull_by_ident ident =
    pull_entity invoke_config repo selector (ident_lookup ident)
  in
  let type_of entity = Edn_util.get_string entity "logseq.property/type" in
  let ident_and_type_of_entity entity =
    match (id_of_entity entity, ident_of_entity entity) with
    | Some _, Some ident -> Some (ident, type_of entity)
    | _ -> None
  in
  match key with
  | Property.Key_ident ident
    when (not resolve_unqualified_ident) || is_qualified_ident ident ->
      if not need_type then pure (Ok (ident, None))
      else
        bind (pull_by_ident ident) (fun result ->
            let property_type = Option.bind (first_entity result) type_of in
            pure (Ok (ident, property_type)))
  | Property.Key_ident ident ->
      bind (pull_by_ident ident) (fun result ->
          match ident_and_type_of_entity result with
          | Some resolved -> pure (Ok resolved)
          | None ->
              bind
                (pull_property_by_name invoke_config repo (ident_label ident)
                   selector)
                (fun result ->
                  match
                    Option.bind (first_entity result) ident_and_type_of_entity
                  with
                  | Some resolved -> pure (Ok resolved)
                  | None -> pure (Error (not_found key))))
  | Key_id id ->
      bind (pull_entity invoke_config repo selector (Edn_util.int64 id))
        (fun result ->
          match ident_of_entity result with
          | Some ident -> pure (Ok (ident, type_of result))
          | None -> pure (Error (not_found key)))
  | Key_name name ->
      bind (pull_property_by_name invoke_config repo name selector) (fun result ->
          match Option.bind (first_entity result) ident_and_type_of_entity with
          | Some resolved -> pure (Ok resolved)
          | None ->
              let ident = Edn_util.keyword_t name in
              bind (pull_by_ident ident) (fun result ->
                  if Option.is_some (id_of_entity result) then
                    pure (Ok (ident, type_of result))
                  else pure (Error (not_found key))))

let strip_page_ref_syntax text =
  let text = String.trim text in
  let length = String.length text in
  if
    length >= 4
    && String.sub text 0 2 = "[["
    && String.sub text (length - 2) 2 = "]]"
  then String.trim (String.sub text 2 (length - 4))
  else text

let lookup_ref_value attr value =
  let values =
    match Edn_util.as_vector value with
    | Some _ as values -> values
    | None -> Edn_util.as_list value
  in
  match values with
  | Some values when Vec.length values = 2 -> (
      match
        ( Edn_util.as_keyword (Vec.nth values 0),
          Edn_util.as_string_like (Vec.nth values 1) )
      with
      | Some key, Some target when key = attr -> Some target
      | _ -> None)
  | _ -> None

let block_uuid_lookup_ref value = lookup_ref_value "block/uuid" value

let block_name_lookup_ref value = lookup_ref_value "block/name" value

let ordinal value =
  let suffix =
    match value mod 100 with
    | 11 | 12 | 13 -> "th"
    | _ -> (
        match value mod 10 with 1 -> "st" | 2 -> "nd" | 3 -> "rd" | _ -> "th")
  in
  string_of_int value ^ suffix

let journal_title year month day =
  let months =
    [|
      "Jan";
      "Feb";
      "Mar";
      "Apr";
      "May";
      "Jun";
      "Jul";
      "Aug";
      "Sep";
      "Oct";
      "Nov";
      "Dec";
    |]
  in
  months.(month - 1) ^ " " ^ ordinal day ^ ", " ^ string_of_int year

let date_input value =
  match Edn_util.as_int64 value, Edn_util.as_string value with
  | Some n, _ when n >= 10000101L && n <= 99999999L ->
      Some (Printf.sprintf "%04d-%02d-%02d" (Int64.to_int (Int64.div n 10000L))
        (Int64.to_int (Int64.rem (Int64.div n 100L) 100L)) (Int64.to_int (Int64.rem n 100L)))
  | _, Some s when String.length s = 10 && s.[4] = '-' && s.[7] = '-' -> Some s
  | _ -> None

let journal_lookup text =
  match Time.parse_date_as_utc text with
  | Some time when String.starts_with ~prefix:text (Time.rfc3339_millis time) ->
      let year, month, day, _, _, _ = Time.utc_date_time time in
      Ok (vector_vec (Vec.of_array [|kw "block/name"; Edn_util.string (journal_title year month day)|]))
  | _ -> Error (Error.invalid_options ("Invalid journal date: " ^ text))

let resolve_named_inputs ops =
  let rec contains_name value =
    Option.is_some (block_name_lookup_ref value)
    || Option.fold ~none:false ~some:(Vec.exists contains_name) (Edn_util.as_seq value)
  in
  let needs_lookup op =
    match Option.map Vec.to_array (Edn_util.as_seq op) with
    | Some [|name; args|] when Edn_util.as_keyword name = Some "batch-set-property" ->
        (match Option.map Vec.to_array (Edn_util.as_seq args) with
         | Some [|_; _; value; _|] -> contains_name value
         | _ -> false)
    | _ -> false
  in
  if Vec.exists needs_lookup ops then
    Vec.singleton (vector_vec (Vec.of_array
      [|kw "logseq.outliner/apply-input-ops"; vector_vec (Vec.singleton (vector_vec ops))|]))
  else ops

let rec value_needs_type value =
  if
    Option.is_some (block_uuid_lookup_ref value)
    || Option.is_some (block_name_lookup_ref value)
  then false
  else
    match value with
    | Melange_edn_melange.Any (Melange_edn_melange.String _) -> true
    | Any (Vector values) | Any (List values) | Any (Set values) ->
        Vec.exists value_needs_type (Edn_util.vec_of_array values)
    | _ -> Option.is_some (date_input value)

let resolve_block_uuid_ref invoke_config repo uuid =
  let open Cli_effect in
  bind
    (pull_entity invoke_config repo
       (vector_vec (Vec.of_array [| kw "db/id"; kw "block/uuid" |]))
       (vector_vec (Vec.of_array [| kw "block/uuid"; Edn_util.uuid uuid |])))
    (fun entity ->
      match id_of_entity entity with
      | Some id -> pure (Ok (Edn_util.int64 id))
      | None ->
          pure
            (Error
               (Error.make Error.Block_not_found ("block not found: " ^ uuid))))

let resolve_node_page_ref invoke_config repo text =
  let open Cli_effect in
  let bare = strip_page_ref_syntax text in
  if bare = "" then pure (Error (page_not_found ()))
  else if Cli_primitive.is_uuid_string bare then
    resolve_block_uuid_ref invoke_config repo bare
  else
    bind (pull_live_page_by_name invoke_config repo bare page_selector)
      (fun result ->
        match live_or_all_recycled result with
        | `Live entity -> (
            match id_of_entity entity with
            | Some id -> pure (Ok (Edn_util.int64 id))
            | None ->
                pure
                  (Error
                     (Error.make Error.Page_not_found
                        ("page not found: " ^ bare))))
        | `All_recycled | `Missing ->
            pure
              (Error
                 (Error.make Error.Page_not_found ("page not found: " ^ bare))))

(* A `[:block/name]` property value (date/page refs coerced from markdown
   `key::`) keeps its lookup vec in the planned ops —
   the worker resolves it (creating the page when missing)
   right before apply, once all read-only validation has succeeded, and
   --dry-run surfaces it via would-create-pages.
   For `:node` properties, raw string values (including `[[Page]]` syntax)
   must resolve to an existing non-recycled page's db/id (or UUID ref)
   so the worker does not silently create a hidden text block.
   For `:page` properties, optional `[[...]]` brackets are stripped. *)
let rec resolve_property_value_refs ?(property_type = None) invoke_config repo
    value =
  let open Cli_effect in
  match property_type, date_input value with
  | Some "date", Some text -> pure (journal_lookup text)
  | _ ->
  match block_uuid_lookup_ref value with
  | Some uuid -> resolve_block_uuid_ref invoke_config repo uuid
  | None -> (
      match block_name_lookup_ref value with
      | Some _name -> pure (Ok value)
      | None -> (
          let resolve_values wrap values =
            let rec loop acc remaining =
              match Vec.pop_front remaining with
              | None -> pure (Ok (wrap acc))
              | Some (value, rest) ->
                  bind
                    (resolve_property_value_refs ~property_type invoke_config
                       repo value)
                    (function
                    | Error err -> pure (Error err)
                    | Ok value -> loop (Vec.push_back acc value) rest)
            in
            loop Vec.empty values
          in
          match value with
          | Melange_edn_melange.Any (Melange_edn_melange.String text) -> (
              match property_type with
              | Some "node" -> resolve_node_page_ref invoke_config repo text
              | Some "page" ->
                  let bare = strip_page_ref_syntax text in
                  if Cli_primitive.is_uuid_string bare then
                    resolve_block_uuid_ref invoke_config repo bare
                  else pure (Ok (Edn_util.string bare))
              | _ -> pure (Ok value))
          | Any (Vector values) ->
              resolve_values Edn_util.vector_vec
                (Edn_util.vec_of_array values)
          | Any (List values) ->
              resolve_values Edn_util.list_vec (Edn_util.vec_of_array values)
          | Any (Set values) ->
              resolve_values Edn_util.set_vec (Edn_util.vec_of_array values)
          | Any (Map fields) ->
              let rec loop acc remaining =
                match Vec.pop_front remaining with
                | None -> pure (Ok (Edn_util.map_vec acc))
                | Some ((key, value), rest) ->
                    bind
                      (resolve_property_value_refs ~property_type invoke_config
                         repo value)
                      (function
                      | Error err -> pure (Error err)
                      | Ok value ->
                          loop (Vec.push_back acc (key, value)) rest)
              in
              loop Vec.empty (Edn_util.vec_of_array fields)
          | _ -> pure (Ok value)))

let resolve_property_assignment invoke_config repo assignment =
  let open Cli_effect in
  bind (lookup_property_entity invoke_config repo assignment.Property.key)
    (fun entity ->
      match
        ( id_of_entity entity,
          ident_of_entity entity,
          Edn_util.get_string entity "logseq.property/type" )
      with
      | Some _, Some ident, (Some _ as property_type) ->
          map
            (function
              | Error err -> Error err
              | Ok value ->
                  Ok { Property.key = Property.Key_ident ident; value })
            (resolve_property_value_refs ~property_type invoke_config repo
               assignment.value)
      | _ ->
          pure
            (Error
               (Error.make Error.Property_not_found "property not found")))

let resolve_property_assignments invoke_config repo assignments =
  all_results
    (Vec.map (resolve_property_assignment invoke_config repo) assignments)

let resolve_properties invoke_config repo properties =
  if Vec.is_empty properties then Cli_effect.pure (Ok Vec.empty)
  else resolve_property_assignments invoke_config repo properties

let block_uuid_lookup uuid =
  vector_vec (Vec.of_array [| kw "block/uuid"; Edn_util.uuid uuid |])

let created_id_selector =
  vector_vec (Vec.of_array [| kw "db/id"; kw "block/uuid" |])

let create_tree_error_context ~target_uuid ~apply_snapshot ~uuids ~failed_uuid
    lookup_result =
  let from value key =
    Edn_util.get value key |> Option.value ~default:Edn_util.nil
  in
  Edn_util.map_vec
    (Vec.singleton
       ( kw "create-tree-trace",
         Edn_util.map_vec
           (Vec.of_array
              [|
                (kw "requested-uuids", uuids);
                ( kw "target-uuid",
                  Option.fold ~none:Edn_util.nil ~some:Edn_util.uuid target_uuid );
                (kw "failed-uuid", Edn_util.uuid failed_uuid);
                ( kw "apply-returned-result",
                  from apply_snapshot "stress/returned-result" );
                (kw "present-after-apply", from apply_snapshot "stress/present");
                (kw "present-at-lookup", from lookup_result "stress/present");
                (kw "apply-at-ms", from apply_snapshot "stress/at-ms");
                (kw "lookup-at-ms", from lookup_result "stress/at-ms");
              |]) ))

let resolve_created_ids ?stress_trace config repo response uuids =
  let open Cli_effect in
  let ids =
    Option.bind (Edn_util.get response "cli/created-block-ids") Edn_util.as_vector
    |> Option.value ~default:Vec.empty
  in
  let rec loop acc index remaining =
    match Vec.pop_front remaining with
    | None -> pure (Ok acc)
    | Some (uuid, rest) ->
        (match Option.bind (Vec.nth_opt ids index) Edn_util.as_int64 with
        | Some id -> loop (Vec.push_back acc id) (index + 1) rest
        | None ->
            let error ?context () =
              pure
                (Error
                   (Error.make ?context Error.Add_id_resolution_failed
                      "unable to resolve created ids"))
            in
            match stress_trace with
            | None -> error ()
            | Some (requested, target_uuid, apply_snapshot) ->
                let lookup =
                  Edn_util.map_vec
                    (Vec.of_array
                       [| (kw "stress/lookup", block_uuid_lookup uuid);
                          (kw "stress/create-tree-uuids", requested) |])
                in
                bind (pull_entity config repo created_id_selector lookup)
                  (fun result ->
                    let context =
                      create_tree_error_context ~target_uuid ~apply_snapshot
                        ~uuids:requested ~failed_uuid:uuid result
                    in
                    error ~context ()))
  in
  loop Vec.empty 0 uuids

let target_not_found_error () =
  Error.make Error.Target_not_found "target block not found"

let resolve_created_ids_or_target_error ?stress_trace config repo target_uuid response uuids =
  let open Cli_effect in
  bind (resolve_created_ids ?stress_trace config repo response uuids) (fun result ->
      match (result, target_uuid) with
      | Error err, Some uuid when err.Error.code = Error.Add_id_resolution_failed ->
          bind
            (pull_entity config repo created_id_selector (block_uuid_lookup uuid))
            (fun target ->
              if Option.is_some (id_of_entity target) then pure (Error err)
              else pure (Error (target_not_found_error ())))
      | _ -> pure result)

let property_key_to_value = function
  | Property.Key_ident ident -> Edn_util.any ident
  | Key_id id -> Edn_util.int64 id
  | Key_name name -> Edn_util.string name

let metadata_ops block_uuids status tags properties =
  let uuid_values =
    Edn_util.vector_vec (block_uuids |> Vec.map (fun uuid -> Edn_util.uuid uuid))
  in
  let status_ops =
    match (status, block_uuids) with
    | Some status, uuids when not (Vec.is_empty uuids) ->
        Vec.singleton
          (Edn_util.vector_vec
             (Vec.of_array
                [|
                  kw "batch-set-property";
                  Edn_util.vector_vec
                    (Vec.of_array
                       [|
                         uuid_values;
                         kw "logseq.property/status";
                         Edn_util.any status;
                         Edn_util.map_vec Vec.empty;
                       |]);
                |]))
    | _ -> Vec.empty
  in
  let tag_ops =
    tags
    |> Vec.filter_map (fun tag -> tag.Entity.id)
    |> Uuid_refs_types.unique_preserve_order
    |> Vec.map (fun tag_id ->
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
  in
  let property_ops =
    Vec.map
      (fun assignment ->
        Edn_util.vector_vec
          (Vec.of_array
             [|
               kw "batch-set-property";
               Edn_util.vector_vec
                 (Vec.of_array
                    [|
                      uuid_values;
                      property_key_to_value assignment.Property.key;
                      assignment.value;
                      Edn_util.map_vec Vec.empty;
                    |]);
             |]))
      properties
  in
  if Vec.is_empty block_uuids then Vec.empty
  else Vec.append status_ops (Vec.append tag_ops property_ops)

let execute_add_block_request ~extra_ops ?(dry_run = false) action config mode =
  let open Cli_effect in
  bind (Server_runtime.ensure_server config action.repo ~create_empty_db:false)
    (function
    | Error err ->
        pure (Cli_result.error ~command:Command_id.Upsert_block mode err)
    | Ok invoke_config ->
        bind (resolve_add_target invoke_config action) (function
          | Error err ->
              pure (Cli_result.error ~command:Command_id.Upsert_block mode err)
          | Ok target_lookup ->
              bind (resolve_tags invoke_config action.repo action.tags) (function
                | Error err ->
                    pure
                      (Cli_result.error ~command:Command_id.Upsert_block
                         mode err)
                | Ok tags ->
                    bind
                      (resolve_properties invoke_config action.repo action.properties)
                      (function
                      | Error err ->
                          pure
                            (Cli_result.error ~command:Command_id.Upsert_block
                               mode err)
                      | Ok properties ->
                      let flat_blocks = flatten_blocks action.blocks in
                          let block_uuids =
                            collect_action_block_uuids action.blocks
                          in
                          let block_value_for_insert block =
                            Edn_util.any (Block.to_value block)
                          in
                          let insert_op =
                            Edn_util.vector_vec
                              (Vec.of_array
                                 [|
                                   kw "logseq.outliner/insert-blocks-input";
                                   Edn_util.vector_vec
                                     (Vec.of_array
                                        [|
                                          Edn_util.vector_vec
                                            (Vec.map block_value_for_insert
                                               flat_blocks);
                                          target_lookup;
                                          insert_opts action.pos;
                                        |]);
                                 |])
                          in
                          let ops =
                            Vec.append
                              (Vec.singleton insert_op)
                              (Vec.append
                                 (metadata_ops block_uuids action.status tags
                                    properties)
                                 extra_ops)
                          in
                          let operation =
                            if dry_run then "logseq.outliner/preview-ops"
                            else "logseq.outliner/apply-input-ops"
                          in
                          let request =
                            Vec.singleton (vector (Vec.of_array
                              [| kw operation; vector (Vec.singleton (vector ops)) |]))
                          in
                          if dry_run then
                            bind (apply_outliner_ops invoke_config action.repo request)
                              (fun preview ->
                                let names =
                                  match Option.bind (Edn_util.get preview "result")
                                          (fun result -> Edn_util.get result "would-create-pages") with
                                  | Some value -> value
                                  | None -> invalid_arg "missing CLI preview page names"
                                in
                                pure
                                  (Cli_result.ok ~command:Command_id.Upsert_block mode
                                     (Raw (Edn_util.map_vec (Vec.of_array
                                       [| (kw "dry-run", Edn_util.bool true);
                                          (kw "ops", Edn_util.vector_vec ops);
                                          (kw "would-create-pages", names) |])))))
                          else
                              let uuids = block_uuids in
                              let stress_uuids =
                                if Vec.length uuids = 3
                                   && Sys.getenv_opt "LOGSEQ_CLI_STRESS_CREATE_TREE_TRACE" = Some "1"
                                then Some (Edn_util.vector_vec (Vec.map Edn_util.uuid uuids))
                                else None
                              in
                              bind
                                (apply_outliner_ops ~batch:(Vec.length ops > 1) ~created_uuids:uuids ?stress_uuids
                                   invoke_config action.repo request)
                                (fun apply_result ->
                                let target_uuid = Edn_util.as_uuid target_lookup in
                                let stress_trace =
                                  Option.bind stress_uuids (fun requested ->
                                      Edn_util.get apply_result "stress/create-tree-apply"
                                      |> Option.map (fun snapshot ->
                                          (requested, target_uuid, snapshot)))
                                in
                                bind
                                  (resolve_created_ids_or_target_error
                                     ?stress_trace invoke_config action.repo
                                     target_uuid apply_result uuids) (function
                                  | Error err ->
                                      pure
                                        (Cli_result.error
                                           ~command:Command_id.Upsert_block mode
                                           err)
                                  | Ok ids ->
                                      pure
                                        (Cli_result.ok
                                           ~command:Command_id.Upsert_block mode
                                           (Raw (result_ids ids)))))))))

let execute_add_block ~extra_ops ?(dry_run = false) action config mode =
  Cli_effect.catch
    (execute_add_block_request ~extra_ops ~dry_run action config mode)
    (function
      | Failure message
        when message = "Block target does not exist"
             || message = "insert-blocks-input target does not exist" ->
          Cli_effect.pure
            (Cli_result.error ~command:Command_id.Upsert_block mode
               (Error.make Error.Target_not_found message))
      | Failure message when message = "page is recycled" ->
          Cli_effect.pure
            (Cli_result.error ~command:Command_id.Upsert_block mode (recycled_page_error ()))
      | exn -> Cli_effect.error exn)

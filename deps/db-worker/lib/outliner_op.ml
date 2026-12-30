(* outliner-op — :thread-api/apply-outliner-ops dispatch.
   Source: deps/outliner/src/logseq/outliner/op.cljs *)

open Datascript

(* op entries: [:op-kw [arg1 arg2 ...]] as Wire.t *)
exception Invalid_outliner_op of string

let insert_blocks_input = "logseq.outliner/insert-blocks-input"
let save_block_input = "logseq.outliner/save-block-input"
let preview_ops = "logseq.outliner/preview-ops"

let raw_content_op op = op = insert_blocks_input || op = save_block_input

let canonical_op_name op =
  if op = insert_blocks_input then "insert-blocks"
  else if op = save_block_input then "save-block"
  else op

(* Every new operation needs a deliberate history policy. Dynamic property
   identifiers are arguments, never operation names. *)
type operation_policy = Upload_command | Upload_facts | Disabled

let operation_policy = function
  | "save-block" | "insert-blocks" | "apply-template" | "move-blocks"
  | "move-blocks-up-down" | "indent-outdent-blocks" | "delete-blocks"
  | "create-page" | "rename-page" | "delete-page" | "restore-recycled"
  | "recycle-delete-permanently" | "upsert-property"
  | "paste" | "apply-outliner-ops" -> Some Upload_command
  | "collapse-expand-blocks" | "set-block-property" | "remove-block-property"
  | "delete-property-value" | "batch-delete-property-value" | "create-property-text-block"
  | "collapse-expand-block-property" | "batch-set-property" | "batch-remove-property"
  | "class-add-property" | "class-remove-property" | "upsert-closed-value"
  | "delete-closed-value" | "add-existing-values-to-closed-values"
  | "toggle-reaction" | "transact" | "update-property" -> Some Upload_facts
  | "batch-import-edn" | "fix" -> Some Disabled
  | _ -> None

let supports_history op =
  match operation_policy op with
  | Some (Upload_command | Upload_facts) -> true
  | Some Disabled | None -> false

(* ---------- wire arg decoding ---------- *)

let op_of_entry (entry : Wire.t) : (string * Wire.t list) option =
  match entry with
  | Wire.Array [ Wire.Keyword op; Wire.Array args ]
  | Wire.Array [ Wire.Keyword op; Wire.List args ]
  | Wire.List [ Wire.Keyword op; Wire.Array args ]
  | Wire.List [ Wire.Keyword op; Wire.List args ] ->
      Some (op, args)
  | Wire.Array [ Wire.Keyword op ] | Wire.List [ Wire.Keyword op ] ->
      Some (op, [])
  | _ -> None

let uuid_of_wire (w : Wire.t) : string option =
  match w with
  | Wire.Uuid u -> Some u
  | Wire.String u -> Some u
  | _ -> None

let entity_of_uuid db (u : string) : entity option =
  entity db (Lookup_ref ("block/uuid", Uuid u))

let entities_of_uuids db (ws : Wire.t list) : entity list =
  List.filter_map (fun w -> Option.bind (uuid_of_wire w) (entity_of_uuid db)) ws

let block_map_of_wire (w : Wire.t) : Block_map.t =
  match Ds_wire.value_of_transit w with
  | Map kvs ->
      List.filter_map
        (fun (k, v) ->
          match k with
          | Keyword a -> Some (a, v)
          | String a -> Some (a, v)
          | _ -> None)
        kvs
  | _ -> []

let kw_value (w : Wire.t) : string option =
  match w with Wire.Keyword s | Wire.String s -> Some s | _ -> None

let bool_of_wire (w : Wire.t) : bool option =
  match w with Wire.Bool b -> Some b | _ -> None

let opt_bool opts k = Option.value (Option.bind (Cljs_map.get opts k) bool_of_wire) ~default:false

(* cljs save-block opts keys *)
let save_opts_of (opts : Wire.t) : Outliner_core.save_opts =
  { retract_attributes = Option.value (Option.bind (Cljs_map.get opts "retract-attributes?") bool_of_wire) ~default:true
  ; retract_attr_list =
      (match Cljs_map.get opts "retract-attribute-list" with
       | Some (Wire.Array xs) | Some (Wire.List xs) ->
           List.filter_map kw_value xs
       | _ -> [])
  ; outliner_op = Option.bind (Cljs_map.get opts "outliner-op") kw_value }

(* cljs insert-blocks opts keys *)
let insert_opts_of (opts : Wire.t) : Outliner_core.insert_opts =
  { sibling = opt_bool opts "sibling?"
  ; bottom = opt_bool opts "bottom?"
  ; top = opt_bool opts "top?"
  ; indent = opt_bool opts "indent?"
  ; up = opt_bool opts "up?"
  ; keep_uuid = opt_bool opts "keep-uuid?"
  ; keep_block_order = opt_bool opts "keep-block-order?"
  ; inherit_list_type = Cljs_map.get opts "ordered-list?" <> Some (Wire.Bool false)
  ; outliner_op = Option.bind (Cljs_map.get opts "outliner-op") kw_value
  ; outliner_real_op = Option.bind (Cljs_map.get opts "outliner-real-op") kw_value
  ; replace_empty_target = opt_bool opts "replace-empty-target?"
  ; replace_empty_target_specified =
      Option.is_some (Cljs_map.get opts "replace-empty-target?")
  ; update_timestamps =
      Option.value
        (Option.bind (Cljs_map.get opts "update-timestamps?") bool_of_wire)
        ~default:true
  ; insert_template = opt_bool opts "insert-template?"
  ; created_from_property =
      Option.map Ds_wire.value_of_transit
        (Cljs_map.get opts "created-from-property") }

(* ---------- op helpers ---------- *)

(* toggle-reaction! *)
let reaction_user_id (reaction : entity) : entity_id option =
  match Ldb.ref_ent reaction "logseq.property/created-by-ref" with
  | Some e -> Some e.id
  | None -> None

let toggle_reaction (conn : conn) (target_uuid : string) (emoji_id : string)
    (user_uuid : string option) : bool =
  match entity_of_uuid (Conn.db conn) target_uuid with
  | None -> false
  | Some target ->
      let db = Conn.db conn in
      let user_id =
        Option.bind user_uuid (entity_of_uuid db)
        |> Option.map (fun e -> e.id)
      in
      let reactions = Ldb.ref_ents target "logseq.property.reaction/_target" in
      let existing =
        List.find_opt
          (fun r ->
            Ldb.value r "logseq.property.reaction/emoji-id" = Some (String emoji_id)
            &&
            (match user_id with
             | Some uid -> reaction_user_id r = Some uid
             | None -> reaction_user_id r = None))
          reactions
      in
      (match existing with
       | Some existing ->
           ignore (Db_tx.transact ~tx_meta:[ ("outliner-op", Keyword "toggle-reaction") ]
             conn [ RetractEntity (Entity_id existing.id) ]);
           true
       | None ->
           let now = Date_time_util.time_ms () in
           let attrs =
             [ ("block/uuid", One_value (Uuid (Common_uuid.new_block_id ())))
             ; ("block/created-at", One_value (Common_util.value_of_ms now))
             ; ("logseq.property.reaction/emoji-id", One_value (String emoji_id))
             ; ("logseq.property.reaction/target", One_entity { db_id = Some (Entity_id target.id); attrs = [] }) ]
           in
           let attrs =
             match user_id with
             | Some uid ->
                 attrs
                 @ [ ("logseq.property/created-by-ref"
                     , One_entity { db_id = Some (Entity_id uid); attrs = [] }) ]
             | None -> attrs
           in
           ignore (Db_tx.transact ~tx_meta:[ ("outliner-op", Keyword "toggle-reaction") ]
             conn [ Entity { db_id = None; attrs } ]);
           true)

(* Save and insert use the same parser as :thread-api/parse-block. Explicit
   refs and tags remain authoritative (including empty source-block refs).
   Partial saves inherit only the stored display type so source titles cannot
   accidentally become headings, and old $$...$$ math text is normalized. *)
let attach_title_page_refs (conn : conn) (block : Block_map.t) : Block_map.t =
  let db = Datascript.db conn in
  let block =
    if Block_map.mem block "logseq.property.node/display-type" then block
    else
      let existing =
        match Block_map.attr_value block "block/uuid" with
        | Some (Uuid uuid) -> entity_of_uuid db uuid
        | _ -> (
            match Block_map.id_attr block "db/id" with
            | Some id -> Ldb.ent_of_id db id
            | None -> None)
      in
      match Option.bind existing (fun e ->
          Ldb.value e "logseq.property.node/display-type") with
      | Some display_type ->
          Block_map.put block "logseq.property.node/display-type" display_type
      | None -> block
  in
  Endpoint_block.wrap_parse_block ~preserve_relations:true db block

let input_ref_name ref_ =
  match Clj_value.map_get_str ref_ "block.temp/original-page-name" with
  | Some _ as name -> name
  | None -> Clj_value.map_get_str ref_ "block/title"

let input_page conn ?uuid ?(class_ = false) title =
  let _, id =
    Outliner_page.create_bang conn title
      ~opts:(fun () -> Outliner_page.create (Conn.db conn) title
          ?uuid ~class_ ~split_namespace:true ()) ()
  in
  Option.bind id (entity_of_uuid (Conn.db conn))

let input_ref_summary entity =
  let summary = Outliner_core.entity_select_map entity in
  let tags = Ldb.ref_ents entity "block/tags" in
  Clj_value.map_assoc summary "block/tags"
    (Vector (List.map Outliner_core.entity_select_map tags))

(* DB editor extraction discovers names, including namespaces. Resolution
   uses the live inventory of the temporary connection. *)
let input_parser_db = lazy (empty_db ~schema:(Db_schema.schema ()) ())

let resolve_input_refs conn parsed refs cached inline_ast =
  let items block attr =
    Option.fold ~none:[] ~some:Clj_value.coll_items (Block_map.attr_value block attr)
  in
  let inline_tags = items parsed "block/tags" in
  let class_names = Hashtbl.create 8 in
  List.iter (fun tag -> Option.iter (fun name -> Hashtbl.replace class_names name ())
      (input_ref_name tag)) inline_tags;
  let title = Option.value (Block_map.string_attr parsed "block/title") ~default:"" in
  let names = Hashtbl.create 8 in
  let ancestors = Hashtbl.create 8 in
  let cached_tags = Hashtbl.create 8 in
  let hashtag_links = ref [] in
  List.iter (fun ref_ ->
      let tags = Clj_value.coll_items (Clj_value.map_get ref_ "block/tags") in
      if List.exists (fun tag ->
          Clj_value.map_get tag "db/ident" = Keyword "logseq.class/Tag") tags then
        Option.iter (fun name -> Hashtbl.replace cached_tags name ref_)
          (Clj_value.map_get_str ref_ "block/title")) cached;
  if refs <> [] || Hashtbl.length cached_tags > 0 then
    ignore (Gp_block.prewalk (function
        | Vector (String "Tag" :: _) -> Nil
        | form ->
            (match Gp_block.get_page_reference form "markdown" with
             | Some (String name) -> Hashtbl.replace names name ()
             | _ -> ());
            (match form with
             | Vector [ String "Link"; data ] ->
                 (match Clj_value.map_get data "url" with
                  | Vector [ String "Search"; String target ]
                    when String.starts_with ~prefix:"#" target ->
                      let name = Gp_text.page_ref_un_brackets
                          (String.sub target 1 (String.length target - 1)) in
                      Option.iter (fun ref_ -> hashtag_links := ref_ :: !hashtag_links)
                        (Hashtbl.find_opt cached_tags name)
                  | _ -> ())
             | _ -> ());
            form) (Lazy.force inline_ast));
  List.iter (fun ref_ ->
      let parent = Clj_value.map_get ref_ "block/namespace" in
      Option.iter (fun name -> Hashtbl.replace ancestors name ())
        (Clj_value.map_get_str parent "block/name")) refs;
  let resolve_page ?uuid ~class_ name title =
    Option.map (fun entity ->
        Clj_value.map_assoc (input_ref_summary entity)
          "block.temp/original-page-name" (String name))
      (input_page conn ?uuid ~class_ title)
  in
  let page_refs =
    Endpoint_block.dedupe_refs (refs @ List.rev !hashtag_links)
    |> List.filter_map (fun ref_ ->
        match input_ref_name ref_, Clj_value.map_get_str ref_ "block/title" with
        | Some name, Some title when Hashtbl.mem class_names name ->
            (* The extractor can combine a page link and a tag with the
               same spelling. Keep the page lookup independent of tags. *)
            if Hashtbl.mem names name then resolve_page ~class_:false name title
            else None
        | _, Some title when Ldb.is_uuid_string title ->
            Some (Vector [ Keyword "block/uuid"; Uuid title ])
        | Some name, Some title when Outliner_core.new_page_ref ref_ ->
            let generated_parent =
              Option.fold ~none:false ~some:(Hashtbl.mem ancestors)
                (Clj_value.map_get_str ref_ "block/name")
              && not (Hashtbl.mem names title)
            in
            if generated_parent then None
            else resolve_page ?uuid:(Outliner_core.uuid_of_value ref_) ~class_:false name title
        | _ -> Some ref_)
  in
  let inline_tags =
    List.map (fun tag ->
        match input_ref_name tag, Clj_value.map_get_str tag "block/title" with
        | _, Some uuid when Ldb.is_uuid_string uuid ->
            Vector [ Keyword "block/uuid"; Uuid uuid ]
        | Some name, Some title ->
            resolve_page ?uuid:(Outliner_core.uuid_of_value tag) ~class_:true name title
            |> Option.value ~default:tag
        | _ -> tag) inline_tags
  in
  let rewrite_tags text =
    List.fold_left (fun text tag ->
        match input_ref_name tag, Outliner_core.uuid_of_value tag with
        | Some name, Some uuid -> Db_content.replace_tag_ref ~caseless:false text name uuid
        | _ -> text) text inline_tags
  in
  let rewrite text =
    let text = Db_content.title_ref_to_id_ref ~replace_tag:false text page_refs in
    if inline_tags <> [] && String_scan.contains text Common_util.ideographic_comma then
      Gp_block.map_tag_tokens text rewrite_tags
    else rewrite_tags text
  in
  (* Markdown omits links inside code spans from its reference list.
     Desktop resolves those links while keeping source blocks literal. *)
  let code_refs = ref [] in
  let inline_code text =
    Regexp.replace_all Db_content.page_ref_without_nested_re text
      ~f:(fun ~match_ ~groups ~offset:_ ~input:_ ->
        let name = Unicode.trim (Option.get groups.(1)) in
        if name = "" then match_
        else
          let uuid =
            if Ldb.is_uuid_string name then Some name
            else Option.bind (input_page conn name) (fun page -> Ldb.uuid_value page "block/uuid")
          in
          match uuid with
          | None -> match_
          | Some uuid ->
              code_refs := Vector [ Keyword "block/uuid"; Uuid uuid ] :: !code_refs;
              Db_content.page_ref uuid)
  in
  let title =
    match Block_map.attr_value parsed "logseq.property.node/display-type" with
    | Some (Keyword ("code" | "math") | String ("code" | "math")) -> title
    | _ when (inline_tags <> [] || page_refs <> [] || Common_util.str_includes title "[[")
             && (String.contains title '`' || Common_util.str_includes title "~~~") ->
        Gp_exporter.map_outside_code ~inline_code "markdown" title rewrite
    | _ -> rewrite title
  in
  (* Hand the outliner resolved UUIDs so its title-based tag repair
     cannot conflate pages and classes with the same name. *)
  let by_uuid ref_ =
    match Outliner_core.uuid_of_value ref_ with
    | Some uuid -> Vector [ Keyword "block/uuid"; Uuid uuid ]
    | None -> ref_
  in
  let parsed = Block_map.put parsed "block/tags" (Vector (List.map by_uuid inline_tags)) in
  let refs = Endpoint_block.dedupe_refs
      (List.map by_uuid (page_refs @ inline_tags) @ List.rev !code_refs) in
  Block_map.put parsed "block/title" (String title), refs

let prepare_input_block conn parse_options block =
  let db = Conn.db conn in
  let display_attr = "logseq.property.node/display-type" in
  let existing =
    Option.bind (Block_map.attr_value block "block/uuid") (function
      | Uuid uuid -> entity_of_uuid db uuid | _ -> None)
  in
  let block = Block_map.remove_attr block "block/refs" in
  let block =
    match Block_map.attr_value block display_attr, Option.bind existing (fun e -> Ldb.value e display_attr) with
    | None, Some value -> Block_map.put block display_attr value
    | _ -> block
  in
  let explicit_tags =
    Option.fold ~none:[] ~some:Clj_value.coll_items (Block_map.attr_value block "block/tags")
  in
  let plain =
    match Block_map.attr_value block "block/uuid", Block_map.string_attr block "block/title" with
    | Some (Uuid _), Some title when Unicode.trim title <> ""
        && not (Clj_value.truthy (Option.value (Block_map.attr_value block display_attr) ~default:Nil)) ->
        not (String.exists (String.contains "#`~$:{}()\\\r\n*_<>!|=^]-") title)
    | _ -> false
  in
  let preserve_existing =
    Cljs_map.get parse_options "logseq.outliner.input/preserve-existing-relations?"
    = Some (Wire.Bool true)
  in
  let parsed =
    let cached_refs = Option.fold ~none:[] ~some:(fun e ->
        List.map input_ref_summary (Ldb.ref_ents e "block/refs")) existing in
    if preserve_existing then
      let cached_tags = Option.fold ~none:[] ~some:(fun e ->
          List.map input_ref_summary (Ldb.ref_ents e "block/tags")) existing in
      (* Autocomplete drafts are visible user input, but their active query is
         not confirmed reference syntax. Freeze the previously committed
         relations; the next ordinary save reparses and canonicalizes them. *)
      let block =
        match Block_map.string_attr block "block/title" with
        | Some title ->
            Block_map.put block "block/title"
              (String (Db_content.title_ref_to_id_ref title cached_refs))
        | None -> block
      in
      Block_map.put
        (Block_map.put (Block_map.remove_attr block "block/tags")
           "block/refs" (Vector cached_refs))
        "block/tags" (Vector cached_tags)
    else if plain then
      Block_map.put (Block_map.remove_attr block "block/tags") "block/refs" (Vector [])
    else
      let user_config = Option.fold ~none:[] ~some:block_map_of_wire
          (Cljs_map.get parse_options "user-config") in
      let date_formatter = Option.value
          (Option.bind (Cljs_map.get parse_options "date-formatter") Wire.as_string)
          ~default:Date_time_util.default_journal_title_formatter in
      Endpoint_block.wrap_parse_block ~cached_refs ~user_config ~date_formatter
        ~resolve_refs:(resolve_input_refs conn) (Lazy.force input_parser_db)
        (Block_map.remove_attr block "block/tags")
  in
  let tags = Option.fold ~none:[] ~some:Clj_value.coll_items (Block_map.attr_value parsed "block/tags") in
  Block_map.put parsed "block/tags" (Vector (Common_util.distinct_by Fun.id (explicit_tags @ tags)))

let would_create_embed_cycle db host blocks =
  let ancestors = lazy (fst (Db_reference.rendering_ancestors db [host])) in
  List.exists (fun block ->
      let target =
        match Block_map.int_attr block "block/link" with
        | Some id -> Some id
        | None -> Option.bind (Outliner_core.block_link_uuid block)
                    (fun uuid -> entid_ref db (Lookup_ref ("block/uuid", Uuid uuid)))
      in
      Option.exists (fun id -> Db_reference.IdSet.mem id (Lazy.force ancestors)) target)
    blocks

let view_owner_missing db blocks =
  List.exists
    (fun block ->
      match Block_map.ref_attr block "logseq.property/view-for" with
      | Some owner_ref -> Option.is_none (entity db owner_ref)
      | None -> false)
    blocks

(* apply-insert-blocks-op! *)
let apply_insert_blocks_op ~prepared conn (blocks : Wire.t list)
    (target_block_id : Wire.t) (opts : Wire.t) : Wire.t option =
  let db = Conn.db conn in
  let refs_resolved =
    prepared || Cljs_map.get opts "outliner-real-op" = Some (Wire.Keyword "insert-block-tree")
  in
  match Option.bind (uuid_of_wire target_block_id) (entity_of_uuid db) with
  | None when refs_resolved ->
      raise (Invalid_outliner_op "insert-blocks-input target does not exist")
  | None -> None
  | Some target_block ->
      let blocks = List.map block_map_of_wire blocks in
      let insert_opts = insert_opts_of opts in
      if view_owner_missing db blocks then
        (* Views are derived UI state. When the owner is deleted before
           the write reaches the worker, cancel the stale write in the
           same transaction boundary instead of committing an orphan view
           or surfacing a dangling lookup-ref failure. Canonical sync
           replay can rewrite the operation metadata to insert-blocks, so
           the view ownership invariant must decide cancellation. *)
        None
      else if would_create_embed_cycle db target_block.id blocks then
        Some (Wire.Map [Wire.Keyword "embed-cycle?", Wire.Bool true])
      else
        (* Planned trees already contain resolved references. Parsing again
           would turn literal tags into additional references. *)
        let prepare = if refs_resolved then Fun.id else attach_title_page_refs conn in
        let blocks = List.map prepare blocks in
        let target_bm = Block_map.of_entity target_block in
        let r =
          Outliner_core.insert_blocks_conn conn blocks target_bm
            insert_opts (block_map_of_wire opts)
        in
        Option.map (fun (r, bms) -> Outliner_core.insert_blocks_result_map r bms) r

(* template-children-blocks — cljs takes rest of get-block-and-children
   (children only); the first child carries
   :logseq.property/used-template = template's db/id *)
let template_children_blocks (db : db) (template_id : Wire.t)
    : Block_map.t list =
  match uuid_of_wire template_id with
  | None -> []
  | Some uuid -> (
      match entity db (Lookup_ref ("block/uuid", Uuid uuid)) with
      | None -> []
      | Some template -> (
          match
            Ldb.get_block_and_children db ~include_property_block:true
              uuid
          with
          | _root :: first_child :: others ->
              Block_map.put (Block_map.of_entity first_child)
                "logseq.property/used-template" (Ref template.id)
              :: List.map Block_map.of_entity others
          | _ -> []))

(* apply-template-op! *)
let apply_template_op conn result_ref (template_id : Wire.t)
    (target_block_id : Wire.t) (opts : Wire.t) : unit =
  match Option.bind (uuid_of_wire target_block_id) (entity_of_uuid (Conn.db conn)) with
  | None -> ()
  | Some target ->
      let db = Conn.db conn in
      let blocks =
        match Cljs_map.get opts "template-blocks" with
        | Some (Wire.Array xs) | Some (Wire.List xs) when xs <> [] ->
            List.map block_map_of_wire xs
        | _ -> template_children_blocks db template_id
      in
      (* ensure-template-journal-pages! *)
      List.iter
        (fun journal_day ->
          match Ldb.get_journal_page_by_day db journal_day with
          | Some _ -> ()
          | None ->
              let title = Ldb.journal_title_of_day journal_day (Ldb.journal_title_format db) in
              ignore
                (Outliner_page.create_bang conn title
                   ~opts:(fun () ->
                     Outliner_page.create db title ~journal:true ())
                   ()))
        (Outliner_template.dynamic_template_journal_days blocks);
      let blocks =
        (* @conn re-read: journal pages created above must be visible *)
        Outliner_template.resolve_dynamic_template_blocks (Conn.db conn)
          target blocks
      in
      (match blocks with
       | [] -> ()
       | _ ->
           let sibling =
             match Option.bind (Cljs_map.get opts "sibling?") bool_of_wire with
             | Some s -> s
             | None ->
                 (match Ldb.parent_children target with
                  | _ :: _ -> false
                  | [] -> true)
           in
           let opts' =
             { (insert_opts_of opts) with
               sibling
             ; insert_template = true
             ; outliner_op = Some "insert-template-blocks" }
           in
           let opts_entry =
             Block_map.put (block_map_of_wire opts) "outliner-op"
               (Keyword "insert-template-blocks")
           in
           let r =
             Outliner_core.insert_blocks_conn conn blocks
               (Block_map.of_entity target) opts' opts_entry
           in
           result_ref :=
             Option.map
               (fun (r, bms) ->
                 Outliner_core.insert_blocks_result_map r bms)
               r)

(* resolve-indent-outdent-opts — resolves :parent-original uuid to
   entity; missing parent throws *)
exception Missing_parent_original

let resolve_indent_outdent_opts (db : db) (opts : Wire.t)
    : (entity option * Wire.t) =
  match Cljs_map.get_in opts [ "parent-original"; "block/uuid" ] with
  | Some w -> (
      match uuid_of_wire w with
      | Some u -> (
          match entity_of_uuid db u with
          | Some e -> (Some e, opts)
          | None -> raise Missing_parent_original)
      | None -> (None, opts))
  | None -> (None, opts)

(* outliner.op/ops-schema — [:sequential op-schema], each op
   [:catn [:op :keyword] [:args [:tuple specs]]] dispatched on first.
   Mirrored declaratively on Wire.t so apply_ops asserts the same shape
   the cljs malli validator enforces (e.g. ::block-id is uuid?, which
   rejects lookup-ref vectors). *)
type op_arg_spec =
  | SBlock
  | SSchema
  | SBlockId
  | SEmojiId
  | SPropertyId
  | SValue
  | SOption
  | SImportEdn
  | STitle
  | SUuid
  | SMaybeUuid
  | SBool
  | SMaybe of op_arg_spec
  | SSeqOf of op_arg_spec

let op_args_spec : (string * op_arg_spec list) list =
  [ "save-block", [ SBlock; SOption ]
  ; "insert-blocks", [ SSeqOf SBlock; SBlockId; SOption ]
  ; "apply-template", [ SBlockId; SBlockId; SOption ]
  ; "delete-blocks", [ SSeqOf SBlockId; SOption ]
  ; "move-blocks", [ SSeqOf SBlockId; SBlockId; SOption ]
  ; "move-blocks-up-down", [ SSeqOf SBlockId; SBool ]
  ; "indent-outdent-blocks", [ SSeqOf SBlockId; SBool; SOption ]
  ; "collapse-expand-blocks", [ SSeqOf SBlock; SOption ]
  ; "upsert-property", [ SMaybe SPropertyId; SSchema; SOption ]
  ; "set-block-property", [ SBlockId; SPropertyId; SValue ]
  ; "remove-block-property", [ SBlockId; SPropertyId ]
  ; "delete-property-value", [ SBlockId; SPropertyId; SValue ]
  ; "batch-delete-property-value",
    [ SSeqOf SBlockId; SPropertyId; SValue ]
  ; "create-property-text-block",
    [ SMaybe SBlockId; SPropertyId; SValue; SOption ]
  ; "collapse-expand-block-property", [ SBlockId; SPropertyId; SBool ]
  ; "batch-set-property",
    [ SSeqOf SBlockId; SPropertyId; SValue; SOption ]
  ; "batch-remove-property", [ SSeqOf SBlockId; SPropertyId ]
  ; "class-add-property", [ SBlockId; SPropertyId ]
  ; "class-remove-property", [ SBlockId; SPropertyId ]
  ; "upsert-closed-value", [ SPropertyId; SOption ]
  ; "delete-closed-value", [ SPropertyId; SBlockId ]
  ; "add-existing-values-to-closed-values",
    [ SPropertyId; SSeqOf SValue ]
  ; "batch-import-edn", [ SImportEdn; SOption ]
  ; "transact", [ SSeqOf SValue; SOption ]
  ; "create-page", [ STitle; SOption ]
  ; "rename-page", [ SUuid; STitle ]
  ; "delete-page", [ SUuid; SOption ]
  ; "restore-recycled", [ SUuid ]
  ; "recycle-delete-permanently", [ SUuid ]
  ; "toggle-reaction", [ SUuid; SEmojiId; SMaybeUuid ] ]

let rec arg_ok (spec : op_arg_spec) (v : Wire.t) : bool =
  match spec with
  | SValue -> true
  | SBlock | SSchema | SImportEdn ->
      (match v with Wire.Map _ -> true | _ -> false)
  | SBlockId | SUuid -> (match v with Wire.Uuid _ -> true | _ -> false)
  | SMaybeUuid ->
      (match v with Wire.Uuid _ | Wire.Nil -> true | _ -> false)
  | SEmojiId | STitle -> (match v with Wire.String _ -> true | _ -> false)
  | SPropertyId ->
      (match v with
       | Wire.Keyword s ->
           (match String.index_opt s '/' with
            | Some i -> i > 0 && i < String.length s - 1
            | None -> false)
       | _ -> false)
  | SOption -> (match v with Wire.Map _ | Wire.Nil -> true | _ -> false)
  | SBool -> (match v with Wire.Bool _ -> true | _ -> false)
  | SMaybe s -> (match v with Wire.Nil -> true | _ -> arg_ok s v)
  | SSeqOf s ->
      (match v with
       | Wire.Array xs | Wire.List xs -> List.for_all (arg_ok s) xs
       | _ -> false)

let validate_ops (raw_entries : Wire.t list) : unit =
  List.iter
    (fun entry ->
      match op_of_entry entry with
      | Some (op, args) ->
          (match List.assoc_opt (canonical_op_name op) op_args_spec with
           | Some specs
             when List.length args = List.length specs
                  && List.for_all2 arg_ok specs args
                  && (let has_title block =
                        match Cljs_map.get block "block/title" with
                        | Some (Wire.String _) -> true | _ -> false in
                      match op, args with
                      | op, [ block; _ ] when op = save_block_input -> has_title block
                      | op, [ blocks; _; _ ] when op = insert_blocks_input ->
                          List.for_all has_title (Wire.as_seq blocks)
                      | _ -> true) ->
               ()
           | _ ->
               raise
                 (Invalid_outliner_op
                    ("invalid op args: " ^ Transit_codec.to_string entry)))
      | None -> raise (Invalid_outliner_op "invalid op"))
    raw_entries

(* cljs ops arg shapes — used by apply_op dispatch *)

let get_block_ids (w : Wire.t) : Wire.t list =
  match w with
  | Wire.Array xs | Wire.List xs | Wire.Set xs -> xs
  | _ -> []

(* apply-op! — returns the op result wire value (or None) *)
let apply_op ?(orphan_cleanup = Outliner_core.Immediate) ?(prepared = false)
    (conn : conn) (opts' : Wire.t) (op : string) (args : Wire.t list)
    : Wire.t option =
  let db () = Conn.db conn in
  match op, args with
  (* blocks *)
  | "save-block", [ block; opts ] ->
      let opts_map =
        match opts with Wire.Map _ -> opts | _ -> Cljs_map.empty_map
      in
      (try
         ignore
           (Outliner_core.save_block_conn ~orphan_cleanup conn
              ((if prepared then Fun.id else attach_title_page_refs conn) (block_map_of_wire block))
              (save_opts_of opts_map) (block_map_of_wire opts_map))
       with (Outliner_validate.Notification _ as e) -> raise e);
      None
  | "insert-blocks", [ blocks; target_block_id; opts ] ->
      apply_insert_blocks_op ~prepared conn (get_block_ids blocks)
        target_block_id
        (match opts with Wire.Map _ -> opts | _ -> Cljs_map.empty_map)
  | "apply-template", [ template_id; target_block_id; opts ] ->
      let result_ref = ref None in
      apply_template_op conn result_ref template_id target_block_id
        (match opts with Wire.Map _ -> opts | _ -> Cljs_map.empty_map);
      !result_ref
  | "delete-blocks", [ block_ids; opts ] ->
      let blocks = entities_of_uuids (db ()) (get_block_ids block_ids) in
      let opts_merged = Cljs_map.merge opts opts' in
      ignore
        (Outliner_core.delete_blocks_conn conn
           (List.map Block_map.of_entity blocks)
           (block_map_of_wire opts_merged));
      None
  | "move-blocks", [ block_ids; target_block_id; opts ] ->
      let blocks = entities_of_uuids (db ()) (get_block_ids block_ids) in
      (match
         Option.bind (uuid_of_wire target_block_id) (entity_of_uuid (db ()))
       with
       | Some target_block when blocks <> [] ->
           Outliner_core.move_blocks_conn conn blocks target_block
             (insert_opts_of
                (match opts with Wire.Map _ -> opts | _ -> Cljs_map.empty_map))
             (block_map_of_wire opts)
           |> ignore
       | _ -> ());
      None
  | "move-blocks-up-down", [ block_ids; up ] ->
      let blocks = entities_of_uuids (db ()) (get_block_ids block_ids) in
      let up = Option.value (bool_of_wire up) ~default:false in
      (match blocks with
       | [] -> ()
       | _ -> Outliner_core.move_blocks_up_down_conn conn blocks up);
      None
  | "indent-outdent-blocks", [ block_ids; indent; opts ] ->
      let blocks = entities_of_uuids (db ()) (get_block_ids block_ids) in
      let indent = Option.value (bool_of_wire indent) ~default:false in
      let parent_original, opts' =
        resolve_indent_outdent_opts (db ())
          (match opts with Wire.Map _ -> opts | _ -> Cljs_map.empty_map)
      in
      (match blocks with
       | [] -> ()
       | _ ->
           Outliner_core.indent_outdent_blocks_conn conn blocks indent
             ?parent_original
             ~logical_outdenting:(opt_bool opts' "logical-outdenting?")
             (block_map_of_wire opts'));
      None
  | "collapse-expand-blocks", [ blocks; opts ] ->
      let live_block_map m =
        match Block_map.uuid_attr m "block/uuid" with
        | Some uuid -> entity_of_uuid (db ()) uuid <> None
        | None -> (
            match Block_map.ref_attr m "db/id" with
            | Some r -> entity (db ()) r <> None
            | None -> false)
      in
      let tx_ops =
        List.filter_map
          (fun w ->
             let m = block_map_of_wire w in
             if live_block_map m then Some (Block_map.to_tx_op (db ()) m) else None)
          (get_block_ids blocks)
      in
      ignore (Db_tx.transact ~tx_meta:(Ds_wire.tx_meta_of_transit opts) conn tx_ops);
      None

  (* properties — Wire-space ops (outliner_property) *)
  | "upsert-property", [ property_id; schema; opts ] ->
      let opts = match opts with Wire.Map _ -> opts | _ -> Cljs_map.empty_map in
      let property_name = Option.bind (Cljs_map.get opts "property-name") kw_value in
      let properties =
        match Cljs_map.get opts "properties" with
        | Some (Wire.Map kvs) ->
            List.filter_map
              (fun (k, v) -> Option.map (fun k -> (k, v)) (kw_value k))
              kvs
        | _ -> []
      in
      let e =
        Outliner_property.upsert_property conn
          (match property_id with Wire.Nil -> None | _ -> kw_value property_id)
          schema ~property_name ~properties
      in
      Some (Plain_value.worker_plain_entity (db ()) e)
  | "set-block-property", [ block_id; property_id; v ] ->
      Outliner_property.set_block_property conn block_id
        (Option.value (kw_value property_id) ~default:"")
        v;
      None
  | "remove-block-property", [ block_id; property_id ] ->
      Outliner_property.remove_block_property conn block_id
        (Option.value (kw_value property_id) ~default:"");
      None
  | "delete-property-value", [ block_id; property_id; v ] ->
      Outliner_property.delete_property_value conn block_id
        (Option.value (kw_value property_id) ~default:"")
        v;
      None
  | "create-property-text-block", [ block_id; property_id; v; opts ] ->
      let block_id' =
        match uuid_of_wire block_id with
        | Some u ->
            Some (Wire.Array [ Wire.Keyword "block/uuid"; Wire.Uuid u ])
        | None -> None
      in
      let opts_map = match opts with Wire.Map _ -> opts | _ -> Cljs_map.empty_map in
      ignore
        (Outliner_property.create_property_text_block conn ~block_id:block_id'
           (Option.value (kw_value property_id) ~default:"") v
           ?new_block_id:(Option.bind (Cljs_map.get opts_map "new-block-id")
                            uuid_of_wire)
           ~set_block_property:
             (Option.value
                (Option.bind (Cljs_map.get opts_map "set-block-property?")
                   bool_of_wire)
                ~default:true)
           ());
      None
  | "batch-set-property", [ block_ids; property_id; v; _opts ] ->
      Outliner_property.batch_set_property conn (get_block_ids block_ids)
        (Option.value (kw_value property_id) ~default:"")
        v
        ~entity_id_opt:(Option.bind (Cljs_map.get
                          (match _opts with Wire.Map _ -> _opts | _ -> Cljs_map.empty_map)
                          "entity-id?") bool_of_wire)
        ?preserve_task_tag:(Option.bind (Cljs_map.get
                              (match _opts with Wire.Map _ -> _opts | _ -> Cljs_map.empty_map)
                              "preserve-task-tag?") bool_of_wire)
        ();
      None
  | "batch-remove-property", [ block_ids; property_id ] ->
      Outliner_property.batch_remove_property conn (get_block_ids block_ids)
        (Option.value (kw_value property_id) ~default:"")
        ();
      None
  | "batch-delete-property-value", [ block_ids; property_id; v ] ->
      Outliner_property.batch_delete_property_value conn (get_block_ids block_ids)
        (Option.value (kw_value property_id) ~default:"")
        v;
      None
  | "class-add-property", [ class_id; property_id ] ->
      Outliner_property.class_add_property conn
        (Option.value (uuid_of_wire class_id) ~default:"")
        (Option.value (kw_value property_id) ~default:"");
      None
  | "class-remove-property", [ class_id; property_id ] ->
      Outliner_property.class_remove_property conn
        (Option.value (uuid_of_wire class_id) ~default:"")
        (Option.value (kw_value property_id) ~default:"");
      None
  | "upsert-closed-value", [ property_id; opts ] ->
      let opts_map = match opts with Wire.Map _ -> opts | _ -> Cljs_map.empty_map in
      Outliner_property.upsert_closed_value ?icon:(Cljs_map.get opts_map "icon") conn
        (Option.value (kw_value property_id) ~default:"")
        ~id:(Option.bind (Cljs_map.get opts_map "id") uuid_of_wire)
        ~value:(Option.value (Cljs_map.get opts_map "value") ~default:Wire.Nil)
        ~description:(Option.bind (Cljs_map.get opts_map "description")
                        (fun w -> match w with Wire.String s -> Some s | _ -> None))
        ~scoped_class_id:(Option.value
                            (Cljs_map.get opts_map "scoped-class-id")
                            ~default:Wire.Nil);
      None
  | "delete-closed-value", [ property_id; value_block_id ] ->
      Outliner_property.delete_closed_value conn
        (Option.value (kw_value property_id) ~default:"")
        (Option.value (uuid_of_wire value_block_id) ~default:"");
      None
  | "add-existing-values-to-closed-values", [ property_id; values ] ->
      Outliner_property.add_existing_values_to_closed_values conn
        (Option.value (kw_value property_id) ~default:"")
        (List.filter_map uuid_of_wire (get_block_ids values));
      None
  | "batch-import-edn", [ export_map; import_options ] -> (
      match !Sync_deps.batch_import_edn_fn with
      | Some f -> f conn export_map import_options
      | None -> raise (Invalid_outliner_op "batch-import-edn unavailable"))

  (* transact *)
  | "transact", [ tx_data; tx_meta ] ->
      let tx_ops =
        List.filter_map
          (fun w ->
            Outliner_core.tx_op_of_value (db ()) (Ds_wire.value_of_transit w))
          (get_block_ids tx_data)
      in
      ignore (Db_tx.transact ~tx_meta:(Ds_wire.tx_meta_of_transit tx_meta) conn tx_ops);
      None

  (* page ops *)
  | "create-page", [ title; options ] ->
      let opts =
        match options with Wire.Map _ -> options | _ -> Cljs_map.empty_map
      in
      (match kw_value title with
       | Some title ->
           let requested_uuid = Option.bind (Cljs_map.get opts "uuid") uuid_of_wire in
           let t, uuid =
             Outliner_page.create_bang conn title
               ~opts:(fun () ->
                 Outliner_page.create (db ()) title
                   ?uuid:requested_uuid
                   ?tags:(match Cljs_map.get opts "tags" with
                          | Some w -> Some (get_block_ids w)
                          | None -> None)
                   ?properties:(match Cljs_map.get opts "properties" with
                                | Some (Wire.Map kvs) ->
                                    Some (List.filter_map
                                            (fun (k, v) ->
                                               Option.map (fun k -> (k, v))
                                                 (kw_value k))
                                            kvs)
                                | _ -> None)
                   ~class_:(opt_bool opts "class?")
                   ~journal:(opt_bool opts "journal?")
                   ~today_journal:(opt_bool opts "today-journal?")
                   ~split_namespace:(Option.value (Option.bind (Cljs_map.get opts "split-namespace?") bool_of_wire) ~default:false)
                   ~persist_op:(Option.value (Option.bind (Cljs_map.get opts "persist-op?") bool_of_wire) ~default:true)
                   ?class_ident_namespace:
                     (Option.bind
                        (Cljs_map.get opts "class-ident-namespace")
                        kw_value)
                   ())
               ()
           in
           if opt_bool opts "require-planned-uuid?" && uuid <> requested_uuid then
             raise (Invalid_outliner_op "Referenced page changed during insert. Retry the request.");
           Some
             (Wire.Array
                [ Wire.String t
                ; (match uuid with Some u -> Wire.Uuid u | None -> Wire.Nil) ])
       | None -> None)
  | "rename-page", [ page_uuid; new_title ] ->
      let page_uuid = Option.value (uuid_of_wire page_uuid) ~default:"" in
      (match kw_value new_title with
       | Some t when Unicode.trim t = "" ->
           raise (Invalid_outliner_op "Page name shouldn't be blank")
       | Some t ->
           ignore
             (Outliner_core.save_block_conn ~orphan_cleanup conn
                [ ("block/uuid", Uuid page_uuid); ("block/title", String t) ]
                Outliner_core.default_save_opts []);
           None
       | None -> None)
  | "delete-page", [ page_uuid; opts ] ->
      let opts_merged = Cljs_map.merge opts opts' in
      (match uuid_of_wire page_uuid with
       | Some u ->
           Some (Outliner_page.delete_conn conn u opts_merged)
       | None -> None)
  | "restore-recycled", [ root_uuid ] ->
      Option.map (fun u -> Wire.Bool (Outliner_recycle.restore conn u))
        (uuid_of_wire root_uuid)
  | "recycle-delete-permanently", [ root_uuid ] ->
      Option.map
        (fun u -> Wire.Bool (Outliner_recycle.permanently_delete conn u))
        (uuid_of_wire root_uuid)
  | "toggle-reaction", [ uuid; emoji_id; user_uuid ] ->
      Some
        (Wire.Bool
           (toggle_reaction conn
              (Option.value (uuid_of_wire uuid) ~default:"")
              (Option.value (kw_value emoji_id) ~default:"")
              (match user_uuid with
               | Wire.Nil -> None
               | w -> uuid_of_wire w)))
  (* cljs case's default nil — spec'd-but-undispatched ops like
     :collapse-expand-block-property (ops-validator already rejected
     unspec'd ops) silently return nil *)
  | _ -> None

let finalize_batch_orphans candidates (report : tx_report) =
  let normalized = Worker_pipeline.normalize_current_refs report in
  let current = ref normalized.db_after in
  let reversed_datoms = ref (List.rev normalized.tx_data) in
  let identities = Hashtbl.create 16 in
  let candidate_ids = Hashtbl.create 16 in
  let queued = Hashtbl.create 16 in
  let deleted = Hashtbl.create 16 in
  let pending = Queue.create () in
  let identity (c : Outliner_core.orphan_candidate) = c.orphan_id, c.orphan_uuid in
  let enqueue candidate =
    let key = identity candidate in
    if not (Hashtbl.mem queued key || Hashtbl.mem deleted key) then begin
      Hashtbl.add queued key ();
      Queue.add candidate pending
    end
  in
  List.iter
    (fun (c : Outliner_core.orphan_candidate) ->
      Hashtbl.replace identities (identity c) c;
      Hashtbl.replace candidate_ids c.orphan_id ();
      enqueue c)
    candidates;
  let enqueue_current id =
    if Hashtbl.mem candidate_ids id then
      match entity !current (Entity_id id) with
      | Some e ->
          (match Ldb.uuid_value e "block/uuid" with
           | Some uuid -> Option.iter enqueue (Hashtbl.find_opt identities (id, uuid))
           | None -> ())
      | None -> ()
  in
  while not (Queue.is_empty pending) do
    let candidate = Queue.take pending in
    let key = identity candidate in
    Hashtbl.remove queued key;
    if not (Hashtbl.mem deleted key) then
      match Outliner_core.deferred_orphan_txs !current [ candidate ] with
      | [] -> ()
      | ops ->
          let round = Worker_pipeline.cleanup_reference_tail !current report.tx_meta ops in
          Hashtbl.add deleted key ();
          current := round.db_after;
          reversed_datoms := List.rev_append round.tx_data !reversed_datoms;
          let affected = List.fold_left
              (fun ids (d : datom) ->
                let ids = Db_reference.IdSet.add d.e ids in
                match d.v with
                | Ref id -> Db_reference.IdSet.add id ids
                | _ -> ids)
              Db_reference.IdSet.empty round.tx_data in
          Db_reference.IdSet.iter enqueue_current affected
  done;
  List.rev !reversed_datoms, !current

(* Resolve a relative insert/move position against the transaction
   snapshot, then record the concrete anchor in the semantic op. *)
let resolve_relative_position (db : db) (op : string) (args : Wire.t list)
    : (string * Wire.t list) =
  match op, args with
  | ("insert-blocks" | "move-blocks"), [ items; target_id; opts ] -> (
      match Option.bind (Cljs_map.get opts "relative-position") Wire.as_string with
      | None -> (op, args)
      | Some position ->
          let live_node label id =
            match uuid_of_wire id with
            | None -> raise (Invalid_outliner_op (label ^ " must be a uuid"))
            | Some uuid -> (
                match entity_of_uuid db uuid with
                | Some node when not (Ldb.recycled node) -> node
                | _ -> raise (Invalid_outliner_op "Block no longer exists"))
          in
          let target = live_node "target" target_id in
          let moving =
            if op = "move-blocks" then
              List.map (live_node "block") (get_block_ids items)
            else []
          in
          let moving_ids = List.map (fun (e : entity) -> e.id) moving in
          match Outliner_core.resolve_position db target position ~moving_ids () with
          | None ->
              raise (Invalid_outliner_op "Invalid block position")
          | Some (anchor, placement) ->
              let target_uuid =
                match uuid_of_wire target_id with
                | Some u -> u
                | None -> raise (Invalid_outliner_op "Invalid block position")
              in
              let descendant_target =
                List.exists
                  (fun (parent : entity) -> List.mem parent.id moving_ids)
                  (Ldb.get_block_parents db target_uuid)
              in
              let allowed =
                if op = "move-blocks" then
                  (not descendant_target)
                  && Outliner_core.move_allowed db moving anchor placement
                else Outliner_core.insert_allowed db anchor placement
              in
              if not allowed then
                raise (Invalid_outliner_op "Invalid block position");
              let opts = Cljs_map.dissoc opts "relative-position" in
              let opts = Cljs_map.assoc opts "sibling?" (Wire.Bool placement.sibling) in
              let opts = Cljs_map.assoc opts "top?" (Wire.Bool placement.top) in
              let opts = Cljs_map.assoc opts "bottom?" (Wire.Bool placement.bottom) in
              let anchor_uuid =
                match Ldb.uuid_value anchor "block/uuid" with
                | Some u -> Wire.Uuid u
                | None -> Wire.Nil
              in
              (op, [ items; anchor_uuid; opts ]))
  | _ -> (op, args)

(* Resolve names inside the batch so page and namespace creation share the
   transaction and history of the insert, including during preview. *)
let resolve_input_names temp entries =
  let page name =
    let name = Outliner_page.sanitize_title name in
    let matches =
      Ldb.pages_by_name (Conn.db temp) name
      |> List.filter_map (fun (d : datom) -> Ldb.ent_of_id (Conn.db temp) d.e)
    in
    match List.find_opt (fun entity -> not (Ldb.recycled entity)) matches with
    | Some existing -> existing
    | None when matches <> [] ->
        raise (Dispatcher.Exn_info ("page is recycled", [ Wire.keyword "page", Wire.String name ]))
    | None ->
        (match input_page temp name with
         | Some page -> page
         | None -> raise (Invalid_outliner_op ("invalid page name: " ^ name)))
  in
  let named_lookup = function
    | Wire.Array [ Wire.Keyword "block/name"; Wire.String name ]
    | Wire.List [ Wire.Keyword "block/name"; Wire.String name ] -> Some name
    | _ -> None
  in
  let rewrite entry =
    let entry =
      match op_of_entry entry with
      | Some (op, [ blocks; target; options ]) when op = insert_blocks_input ->
          (match named_lookup target with
           | Some name ->
               let id = Option.get (Ldb.uuid_value (page name) "block/uuid") in
               Wire.Array [ Wire.Keyword op; Wire.Array [ blocks; Wire.Uuid id; options ] ]
           | None -> entry)
      | _ -> entry
    in
    entry |> Ds_wire.value_of_transit
    |> Clj_value.postwalk (function
         | Vector [ Keyword "block/name"; String name ]
         | List [ Keyword "block/name"; String name ] ->
             Int64 (Int64.of_int (page name).id)
         | value -> value)
    |> Ds_wire.transit_of_value
  in
  List.map rewrite entries

(* Journals use a date-derived UUID. Resolve the planned target before
   applying metadata and recording its operations for replay. *)
let created_page_target db first result =
  match op_of_entry first, result with
  | Some ("create-page", [ _; options ]), Wire.Array [ _; Wire.Uuid actual ] ->
      (match Cljs_map.get options "uuid" with
       | Some (Wire.Uuid planned) when planned <> actual && entity_of_uuid db planned = None ->
           let replace = function
             | Wire.Uuid id when id = planned -> Wire.Uuid actual
             | id -> id
           in
           (fun entry ->
             match op_of_entry entry with
             | Some (("batch-set-property" | "batch-remove-property"
                     | "batch-delete-property-value") as op, targets :: args) ->
                 let ids = Wire.Array (List.map replace (Wire.as_seq targets)) in
                 Wire.Array [ Wire.Keyword op; Wire.Array (ids :: args) ]
             | _ -> entry)
       | _ -> Fun.id)
  | _ -> Fun.id

(* apply-ops! — collect temporary semantic ops, then commit once through
   the registered worker pipeline and batch-owned orphan finalizer. *)
let apply_ops_batch ?(resolve_names = false) (conn : conn) raw_entries (opts : Wire.t) : Wire.t =
  if not resolve_names then validate_ops raw_entries;
  let op_entries = List.filter_map op_of_entry raw_entries in
  let parse_options = Option.value (Cljs_map.get opts "logseq.outliner.input/parse-options")
      ~default:Wire.Nil in
  let opts = Cljs_map.dissoc opts "logseq.outliner.input/parse-options" in
  let raw_batch = List.exists (fun (op, _) -> raw_content_op op) op_entries in
  let single_op_outliner_op =
    match op_entries with [ (op, _) ] -> Some (canonical_op_name op) | _ -> None
  in
  let import_edn_op =
    List.exists (fun (op, _) -> op = "batch-import-edn") op_entries
  in
  (* opts' enrichment — cljs master: :transact-opts {:conn conn}
     :local-tx? :db-sync/tx-id; :outliner-ops is no longer carried in
     opts', it lands in tx-meta via transform-tx-meta *)
  let opts' =
    Cljs_map.assoc
      (Cljs_map.assoc opts "local-tx?" (Wire.Bool true))
      "db-sync/tx-id"
      (match Cljs_map.get opts "db-sync/tx-id" with
       | Some (Wire.Uuid _ as u) -> u
       | _ -> Wire.Uuid (Common_uuid.new_block_id ()))
  in
  let opts' =
    match single_op_outliner_op, Cljs_map.get opts' "outliner-op" with
    | Some op, (None | Some Wire.Nil) -> Cljs_map.assoc opts' "outliner-op" (Wire.Keyword op)
    | None, (None | Some Wire.Nil) when op_entries <> [] ->
        (* History needs a batch boundary. Preserve the original upload
           kind for ordinary batches, since it controls server validation. *)
        Cljs_map.assoc opts' (if raw_batch then "outliner-op" else "db-sync/history-op")
          (Wire.Keyword "apply-outliner-ops")
    | _ -> opts'
  in
  let opts' =
    if import_edn_op then
      Cljs_map.assoc opts' "logseq.db.sqlite.export/imported-data?" (Wire.Bool true)
    else opts'
  in
  (* tx-meta for the batch = opts' minus internal keys *)
  let tx_meta_wire =
    Cljs_map.dissoc_list opts' [ "additional-tx"; "transact-opts"; "current-block" ]
  in
  let tx_meta = Ds_wire.tx_meta_of_transit tx_meta_wire in
  let defer_orphans = Db_tx.finalizer_eligible conn (Conn.db conn) tx_meta in
  let result_ref = ref Wire.Nil in
  let semantic_ops : Wire.t list ref = ref [] in
  (* cljs [_ [blocks target-id insert-opts]] destructure of
     (first (get-in result [:tx-meta :outliner-ops])) *)
  let insert_history_args (result : Wire.t) : Wire.t list option =
    match Cljs_map.get_in result [ "tx-meta"; "outliner-ops" ] with
    | Some (Wire.Array (Wire.Array [ _; Wire.Array args ] :: _))
    | Some (Wire.List (Wire.List [ _; Wire.List args ] :: _)) -> Some args
    | _ -> None
  in
  (* cljs conn-from-db + :batch-tx?/:skip-store?/:skip-validate-db? —
     the temp conn reads storage but never writes *)
  let temp = conn_from_db { (Conn.db conn) with storage_ref = None } in
  let fl = Db_tx.flags_of temp in
  fl.batch_tx <- true;
  fl.skip_store <- true;
  fl.skip_validate <- true;
  let orphan_candidates = ref [] in
  let seen_orphans = Hashtbl.create 16 in
  let orphan_cleanup =
    if not defer_orphans then Outliner_core.Immediate
    else Outliner_core.Deferred
      (fun (candidate : Outliner_core.orphan_candidate) ->
        let key = candidate.orphan_id, candidate.orphan_uuid in
        if not (Hashtbl.mem seen_orphans key) then begin
          Hashtbl.add seen_orphans key ();
          orphan_candidates := candidate :: !orphan_candidates
        end)
  in
  let collected : datom list list ref = ref [] in
  let key =
    listen temp "temp-conn-batch-tx" (fun (r : tx_report) ->
        collected := r.tx_data :: !collected)
  in
  let prepare_block block =
    prepare_input_block temp parse_options (block_map_of_wire block) |> Block_map.to_transit
  in
  let require_entity message id =
    if Option.bind (uuid_of_wire id) (entity_of_uuid (Conn.db temp)) = None then
      raise (Invalid_outliner_op message)
  in
  (* Durable writes outside the content operations belong to the same
     history batch. Normalize only the datoms emitted by this step. *)
  let record_tx db_before previous =
    let rec added acc reports =
      if reports == previous then acc
      else match reports with
        | datom :: rest -> added (datom :: acc) rest
        | [] -> acc
    in
    match added [] !collected with
    | [] -> ()
    | reports ->
        let items =
          Db_normalize.normalize_tx_data (Conn.db temp) db_before
            (List.concat_map Db_normalize.wire_of_datoms reports)
        in
        if items <> [] then
          semantic_ops :=
            Wire.Array [ Wire.Keyword "transact"; Wire.Array [ Wire.Array items;
              Wire.Map [ Wire.Keyword "db-sync/replayed-tx-data?", Wire.Bool true ] ] ]
            :: !semantic_ops
  in
  let tx_data =
    Db_tx.with_temp_conn_cleanup temp key (fun () ->
        let raw_entries =
          if resolve_names then begin
            let before = Conn.db temp in
            let entries = resolve_input_names temp raw_entries in
            validate_ops entries;
            record_tx before [];
            entries
          end else raw_entries
        in
        let apply_entry entry =
            match op_of_entry entry with
            | Some (wire_op, args) -> (
                let before_parse = !collected in
                let db_before_parse = Conn.db temp in
                let args =
                  match wire_op, args with
                  | op, [ block; options ] when op = save_block_input ->
                      require_entity "save-block-input source does not exist"
                        (Option.value (Cljs_map.get block "block/uuid") ~default:Wire.Nil);
                      [ prepare_block block; options ]
                  | op, [ blocks; target; options ] when op = insert_blocks_input ->
                      require_entity "insert-blocks-input target does not exist" target;
                      (* Persist this choice so replay also retains the requested UUID. *)
                      let options =
                        if opt_bool options "keep-uuid?"
                           && Cljs_map.get options "replace-empty-target?" = None
                        then Cljs_map.assoc options "replace-empty-target?" (Wire.Bool false)
                        else options
                      in
                      [ Wire.Array (List.map prepare_block (Wire.as_seq blocks)); target; options ]
                  | _ -> args
                in
                record_tx db_before_parse before_parse;
                let canonical_op = canonical_op_name wire_op in
                let canonical_op, args =
                  resolve_relative_position (Conn.db temp) canonical_op args
                in
                let before_op = !collected in
                let db_before_op = Conn.db temp in
                let result = apply_op ~orphan_cleanup ~prepared:(raw_content_op wire_op)
                    temp opts' canonical_op args in
                (match result with
                 | Some v -> result_ref := v
                 | None -> ());
                (* cljs rewrites the op entry from the result's
                   :tx-meta :outliner-ops before conj *)
                let op_entry' =
                  match canonical_op with
                  | "insert-blocks" ->
                      Option.map
                        (fun result ->
                          Wire.Array
                            [ Wire.Keyword "insert-blocks"
                            ; (match insert_history_args result with
                               | Some args3 -> Wire.Array args3
                               | None ->
                                   Wire.Array [ Wire.Nil; Wire.Nil; Wire.Nil ]) ])
                        result
                  | "create-page" ->
                      (match args, result with
                       | [ title; options ], Some (Wire.Array [ _; page_uuid ]) ->
                           let options = Cljs_map.dissoc options "require-planned-uuid?" in
                           Some
                             (Wire.Array
                                [ Wire.Keyword "create-page"
                                ; Wire.Array
                                    [ title; Cljs_map.assoc options "uuid" page_uuid ] ])
                       | _ -> Some (Wire.Array [ Wire.Keyword canonical_op; Wire.Array args ]))
                  | "apply-template" ->
                      Option.map
                        (fun result ->
                          let blocks, target_id, insert_opts =
                            match insert_history_args result with
                            | Some (b :: t :: o :: _) -> (b, t, o)
                            | _ -> (Wire.Nil, Wire.Nil, Wire.Nil)
                          in
                          Wire.Array
                            [ Wire.Keyword "apply-template"
                            ; Wire.Array
                                [ (match args with a :: _ -> a | [] -> Wire.Nil)
                                ; target_id
                                ; Cljs_map.assoc insert_opts "template-blocks"
                                    blocks ] ])
                        result
                  | _ -> Some (Wire.Array [ Wire.Keyword canonical_op; Wire.Array args ])
                in
                match op_entry' with
                | Some e when operation_policy canonical_op = Some Upload_command ->
                    semantic_ops := e :: !semantic_ops
                | _ when raw_batch -> record_tx db_before_op before_op
                | _ -> ())
            | None -> ()
        in
        (match raw_entries with
         | [] -> ()
         | first :: rest ->
             apply_entry first;
             let resolve_target = created_page_target (Conn.db temp) first !result_ref in
             List.iter (fun entry -> apply_entry (resolve_target entry)) rest);
        (match Cljs_map.get opts' "additional-tx" with
         | Some (Wire.Array txs) | Some (Wire.List txs) when txs <> [] ->
             let before = !collected in
             let db_before = Conn.db temp in
             ignore (Db_transact.transact temp txs []);
             if raw_batch then record_tx db_before before
         | _ -> ());
        List.rev (List.fold_left (fun acc ds -> List.rev_append ds acc)
          [] (List.rev !collected)))
  in
  let tx_meta =
    match Cljs_map.get opts' "undo-redo/editor-info-after" with
    | Some cursor when Cljs_map.get cursor "block-uuid"
        = Some (Wire.Keyword "last-inserted-block") ->
        let blocks = match Cljs_map.get !result_ref "blocks" with
          | Some (Wire.Array blocks) | Some (Wire.List blocks) -> blocks
          | _ -> raise (Invalid_outliner_op "paste history requires inserted blocks") in
        let last = List.fold_left (fun _ block -> Some block) None blocks in
        let uuid = match Option.bind last (fun block -> Cljs_map.get block "block/uuid") with
          | Some (Wire.Uuid _ as uuid) -> uuid
          | _ -> raise (Invalid_outliner_op "paste history requires an inserted UUID") in
        Outliner_tx_meta.tx_meta_put tx_meta "undo-redo/editor-info-after"
          (Ds_wire.value_of_transit (Cljs_map.assoc cursor "block-uuid" uuid))
    | _ -> tx_meta
  in
  (* A disabled or unknown step blocks the entire user command. *)
  let tx_meta =
    if List.exists (fun (name, _) ->
         not (supports_history (canonical_op_name name))) op_entries then
      Outliner_tx_meta.tx_meta_put tx_meta "db-sync/unsupported-history?" (Bool true)
    else tx_meta in
  let tx_meta = Outliner_tx_meta.tx_meta_put tx_meta "outliner-ops"
      (Vector (List.rev_map Ds_wire.value_of_transit !semantic_ops)) in
  if tx_data <> [] then begin
    let candidates = List.rev !orphan_candidates in
    let finalized_db = ref None in
    let before_validation =
      if not defer_orphans then None
      else Some (fun report ->
        let datoms, db = finalize_batch_orphans candidates report in
        finalized_db := Some db;
        datoms)
    in
    let report = Db_tx.transact ?before_validation ~tx_meta conn
        (List.map (fun d -> Raw_datom d) tx_data) in
    Option.iter
      (fun db -> Worker_pipeline.inherit_reference_attrs db report.db_after)
      !finalized_db
  end;
  !result_ref

let preview_request = function
  | Wire.Array (entry :: _) | Wire.List (entry :: _) ->
      (match Wire.as_seq entry with Wire.Keyword op :: _ -> op = preview_ops | _ -> false)
  | _ -> false

let plan_ops conn entries opts =
  let before = Conn.db conn in
  let preview = conn_from_db { before with storage_ref = None } in
  let flags = Db_tx.flags_of preview in
  flags.batch_tx <- true;
  flags.skip_store <- true;
  flags.skip_validate <- true;
  let named_pages = Hashtbl.create 16 in
  let key = listen preview "preview-pages" (fun report ->
      List.iter (fun (d : datom) ->
          if d.added && d.a = "block/name" then Hashtbl.replace named_pages d.e ())
        report.tx_data) in
  Db_tx.with_temp_conn_cleanup preview key (fun () ->
      ignore (apply_ops_batch ~resolve_names:true preview entries opts);
      let after = Conn.db preview in
      let title id =
        if Seq.uncons (datoms before Eavt ~e:id ~a:"block/name" ()) <> None
           || Seq.uncons (datoms after Eavt ~e:id ~a:"block/name" ()) = None
        then None
        else Option.bind (Ldb.ent_of_id after id) (fun entity ->
            Entity_view.get_title_with_parents (Entity_view.of_entity entity))
      in
      let pages =
        Hashtbl.to_seq_keys named_pages |> List.of_seq |> List.sort Int.compare
        |> List.filter_map title |> Common_util.distinct_by Fun.id
        |> List.map (fun name -> Wire.String name)
      in
      Wire.Map [ Wire.Keyword "would-create-pages", Wire.Array pages ])

let apply_ops conn ops opts =
  match ops with
  | (Wire.Array entries | Wire.List entries) when preview_request ops ->
      (match entries with
       | [ entry ] ->
           (match op_of_entry entry with
            | Some (_, [ (Wire.Array entries | Wire.List entries) ]) -> plan_ops conn entries opts
            | _ -> raise (Invalid_outliner_op "invalid preview-ops request"))
       | _ -> raise (Invalid_outliner_op "preview-ops must be the only operation"))
  | Wire.Array [ Wire.Array [ Wire.Keyword "logseq.outliner/apply-input-ops";
                              Wire.Array [ Wire.Array entries ] ] ] ->
      apply_ops_batch ~resolve_names:true conn entries opts
  | Wire.Array entries | Wire.List entries -> apply_ops_batch conn entries opts
  | _ -> raise (Invalid_outliner_op "ops must be a vector")

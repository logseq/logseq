(* outliner-op — :thread-api/apply-outliner-ops dispatch.
   Source: deps/outliner/src/logseq/outliner/op.cljs *)

open Datascript

(* op entries: [:op-kw [arg1 arg2 ...]] as Wire.t *)
exception Invalid_outliner_op of string

(* op-construct/semantic-outliner-ops *)
let semantic_outliner_op_names =
  [ "save-block"; "insert-blocks"; "apply-template"; "move-blocks"
  ; "move-blocks-up-down"; "indent-outdent-blocks"; "delete-blocks"
  ; "create-page"; "rename-page"; "delete-page"; "restore-recycled"
  ; "recycle-delete-permanently"; "upsert-property" ]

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

let tree_target_of_wire db value =
  match Option.bind (uuid_of_wire value) (entity_of_uuid db) with
  | Some target
    when not
           (Ldb.is_page target
            || Option.is_some (Ldb.value target "block/name")
            || Option.is_some (Ldb.value target "block/page")) ->
      raise (Invalid_outliner_op "Block target is not a page or block")
  | target -> target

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

(* apply-insert-blocks-op! *)
let apply_insert_blocks_op conn result_ref (blocks : Wire.t list)
    (target_block_id : Wire.t) (opts : Wire.t) : unit =
  match tree_target_of_wire (Conn.db conn) target_block_id with
  | None -> ()
  | Some target_block ->
      let blocks = List.map block_map_of_wire blocks in
      let target_bm = Block_map.of_entity target_block in
      let r =
        Outliner_core.insert_blocks_conn conn blocks target_bm
          (insert_opts_of opts) (block_map_of_wire opts)
      in
      result_ref :=
        Option.map
          (fun (r, bms) -> Outliner_core.insert_blocks_result_map r bms)
          r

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
  match tree_target_of_wire (Conn.db conn) target_block_id with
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
              let title =
                match
                  Ldb.ent_of_ref db (Ident "logseq.class/Journal")
                with
                | Some e -> (
                    match Ldb.string_value e "logseq.property.journal/title-format" with
                    | Some fmt -> Ldb.journal_title_of_day journal_day fmt
                    | None -> Ldb.journal_title_of_day journal_day
                                Date_time_util.default_journal_title_formatter)
                | None ->
                    Ldb.journal_title_of_day journal_day
                      Date_time_util.default_journal_title_formatter
              in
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

let save_input = "logseq.outliner/save-block-input"
let insert_input = "logseq.outliner/insert-blocks-input"
let preview_ops = "logseq.outliner/preview-ops"

let canonical_op op =
  if op = save_input then "save-block"
  else if op = insert_input then "insert-blocks"
  else op

let validate_ops (raw_entries : Wire.t list) : unit =
  List.iter
    (fun entry ->
      match op_of_entry entry with
      | Some (op, args) ->
          (match List.assoc_opt (canonical_op op) op_args_spec with
           | Some specs
             when List.length args = List.length specs
                  && List.for_all2 arg_ok specs args ->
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

let create_input_page ?(record_op = ignore) conn ~class_ title =
  let page = Outliner_page.create (Conn.db conn) title ~split_namespace:true ~class_ () in
  let _, uuid = Outliner_page.create_bang conn title ~opts:(fun () -> page) () in
  (match page.tx_data, page.tx_meta, uuid with
   | _ :: _, meta, Some uuid
     when List.assoc_opt "outliner-op" meta = Some (Wire.Keyword "create-page") ->
       record_op (Wire.Array
         [ Wire.Keyword "create-page"
         ; Wire.Array [ Wire.String title; Wire.kw_map
             [ "uuid", Wire.Uuid uuid
             ; "class?", Wire.Bool class_
             ; "split-namespace?", Wire.Bool true ] ] ])
   | _ -> ());
  Option.bind uuid (entity_of_uuid (Conn.db conn))

let input_heading = Regexp.compile "^(#{1,6})\\s+"

let parse_block_input conn ~record_op wire =
  let block = block_map_of_wire wire in
  let title =
    match Block_map.attr_value block "block/title" with
    | Some (String title) -> title
    | _ -> raise (Invalid_outliner_op "block input requires a string title")
  in
  let existing =
    Option.bind (Option.bind (Wire.get "block/uuid" wire) Wire.as_uuid)
      (entity_of_uuid (Conn.db conn))
  in
  let source_uuid = Option.bind (Wire.get "block/uuid" wire) Wire.as_uuid in
  let attr key = Option.bind existing (fun e -> Ldb.value e key) in
  let display_key = "logseq.property.node/display-type" in
  let display =
    match Block_map.attr_value block display_key with
    | Some _ as display -> display
    | None -> attr display_key
  in
  let trimmed = Unicode.trim title in
  let block, title =
    match display with
    | Some (Keyword ("code" | "math")) -> (block, title)
    | _ ->
        let trimmed = Common_util.str_triml title in
        (match Regexp.exec input_heading trimmed with
         | Some m ->
             let heading = Option.get m.groups.(1) in
             ( Block_map.put block "logseq.property/heading"
                 (Int64 (Int64.of_int (String.length heading)))
             , Common_util.clear_markdown_heading trimmed )
         | None -> (block, title))
  in
  let ast =
    if display = Some (Keyword "code")
       || not (String.exists (String.contains "#[]()`${<>") title)
    then []
    else
      Gp_mldoc.to_db_edn ~content:(Unicode.trim title) ~format:"markdown"
      |> Clj_value.coll_items
      |> List.filter_map (function Vector (node :: _) -> Some node | _ -> None)
  in
  let block, title, ast =
    match display, ast with
    | (None | Some (Keyword "math")), [ Vector [ String "Displayed_Math"; String formula ] ]
      when String.starts_with ~prefix:"$$" trimmed && String.ends_with ~suffix:"$$" trimmed ->
        (Block_map.put block display_key (Keyword "math"), Unicode.trim formula, [])
    | None, [ Vector [ String "Src"; source ] ]
      when String.starts_with ~prefix:"```" trimmed && String.ends_with ~suffix:"```" trimmed ->
        let block = Block_map.put block display_key (Keyword "code") in
        let block =
          match Clj_value.map_get_str source "language" with
          | Some lang when lang <> "" ->
              Block_map.put block "logseq.property.code/lang" (String lang)
          | _ -> block
        in
        let code =
          Clj_value.map_get source "lines" |> Clj_value.coll_items
          |> List.filter_map (function String line -> Some line | _ -> None)
          |> String.concat ""
          |> Common_util.regex_replace (Regexp.compile "\\r?\\n$") ~replacement:""
        in
        (block, code, [])
    | Some _, _ -> (block, title, [])
    | None, _ -> (block, title, ast)
  in
  let cached = Hashtbl.create 8 in
  Option.iter (fun e ->
      Ldb.ref_ents e "block/refs"
      |> List.iter (fun ref_ ->
          Option.iter (fun title -> Hashtbl.replace cached title ref_)
            (Ldb.string_value ref_ "block/title")))
    existing;
  let names = ref [] and tags = Hashtbl.create 8 in
  List.iter
    (fun node ->
      ignore (Gp_block.prewalk (fun form ->
          (match Gp_block.get_tag form with
           | Some raw_tag ->
               let tag = Gp_text.page_ref_un_brackets raw_tag in
               if Common_util.tag_valid tag then Hashtbl.replace tags tag ()
           | None -> ());
          (match Gp_block.get_page_reference form "markdown" with
           | Some (String name) when Unicode.trim name <> "" -> names := name :: !names
           | _ -> ());
          form) node))
    ast;
  let inline_tags = ref [] in
  let ref_of_entity ?original_name e =
    let attrs =
      List.filter_map (fun key ->
          Option.map (fun v -> Keyword key, v) (Ldb.value e key))
        [ "block/uuid"; "block/title"; "block/name"; "db/ident" ]
    in
    Map (match original_name with
         | Some name -> (Keyword "block.temp/original-page-name", String name) :: attrs
         | None -> attrs)
  in
  let refs =
    List.rev !names |> Common_util.distinct_by Fun.id
    |> List.filter_map (fun name ->
        let class_ = Hashtbl.mem tags name in
        if Common_util.uuid_string name then
          if Some name = source_uuid then None
          else
            (* Keep the name of existing pages so save-block's orphan
               cleanup recognizes that a UUID link still references them. *)
            (match entity_of_uuid (Conn.db conn) name with
             | Some e when Ldb.is_page e ->
                 let ref_ = ref_of_entity e in
                 if class_ then inline_tags := ref_ :: !inline_tags;
                 Some ref_
             | _ -> Some (Vector [ Keyword "block/uuid"; Uuid name ]))
        else
          let entity = match Hashtbl.find_opt cached name with
            | Some _ as found -> found
            | None -> create_input_page ~record_op conn ~class_ name
          in
          Option.bind entity (fun e ->
            match Ldb.uuid_value e "block/uuid" with
            | Some uuid when Some uuid <> source_uuid ->
                let ref_ = ref_of_entity ~original_name:name e in
                if class_ then inline_tags := ref_ :: !inline_tags;
                Some ref_
            | _ -> None))
  in
  let ref_key r =
    match r with
    | Vector [ Keyword "block/uuid"; Uuid uuid ] -> Uuid uuid
    | Map _ -> Clj_value.map_get r "block/uuid"
    | _ -> r
  in
  let refs =
    Common_util.distinct_by ref_key (refs @ Gp_block.extract_block_refs ast)
    |> List.filter (fun ref_ ->
         match source_uuid with Some uuid -> ref_key ref_ <> Uuid uuid | None -> true)
  in
  let explicit_tags =
    match Block_map.attr_value block "block/tags" with
    | Some (Vector xs | List xs | Set xs) -> xs
    | Some tag -> [ tag ]
    | None -> []
  in
  block
  |> fun b -> Block_map.put b "block/title"
       (String (Db_content.title_ref_to_id_ref title refs))
  |> fun b -> Block_map.put b "block/refs"
       (Vector refs)
  |> fun b -> Block_map.put b "block/tags"
       (Vector (Common_util.distinct_by Fun.id (explicit_tags @ List.rev !inline_tags)))
  |> Block_map.to_transit

(* apply-op! — returns the op result wire value (or None) *)
let apply_op (conn : conn) (opts' : Wire.t) (op : string) (args : Wire.t list)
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
           (Outliner_core.save_block_conn conn (block_map_of_wire block)
              (save_opts_of opts_map) (block_map_of_wire opts_map))
       with (Outliner_validate.Notification _ as e) -> raise e);
      None
  | "insert-blocks", [ blocks; target_block_id; opts ] ->
      let result_ref = ref None in
      apply_insert_blocks_op conn result_ref (get_block_ids blocks)
        target_block_id
        (match opts with Wire.Map _ -> opts | _ -> Cljs_map.empty_map);
      !result_ref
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
      (match tree_target_of_wire (db ()) target_block_id with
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
      let tx_ops =
        List.filter_map
          (fun w -> Some (Block_map.to_tx_op (db ()) (block_map_of_wire w)))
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
      Outliner_property.upsert_closed_value conn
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
           let t, uuid =
             Outliner_page.create_bang conn title
               ~opts:(fun () ->
                 Outliner_page.create (db ()) title
                   ?uuid:(Option.bind (Cljs_map.get opts "uuid") uuid_of_wire)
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
             (Outliner_core.save_block_conn conn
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

(* apply-ops! — runs all ops in one batch transaction, returns the last
   op result. cljs master collects committed semantic op entries from
   each op result's :tx-meta :outliner-ops (rewritten for
   insert-blocks/apply-template), then commits once with
   :transform-tx-meta #(assoc % :outliner-ops @semantic-ops) — the
   temp-conn batch is inlined here because Db_tx's version takes no
   transform hook (db_tx.ml is outside this port's ownership). *)
let apply_batch (conn : conn) (ops : Wire.t) (opts : Wire.t) : Wire.t =
  let raw_entries =
    match ops with
    | Wire.Array xs | Wire.List xs -> xs
    | _ -> raise (Invalid_outliner_op "ops must be a vector")
  in
  validate_ops raw_entries;
  let op_entries = List.map (fun entry -> (entry, Option.get (op_of_entry entry))) raw_entries in
  let op_entry op args = Wire.Array [ Wire.Keyword op; Wire.Array args ] in
  let single_op_outliner_op =
    match op_entries with [ (_, (op, _)) ] -> Some (canonical_op op) | _ -> None
  in
  let import_edn_op =
    List.exists (fun (_, (op, _)) -> op = "batch-import-edn") op_entries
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
    | _ -> opts'
  in
  let opts' =
    if import_edn_op then
      Cljs_map.assoc opts' "logseq.db.sqlite.export/imported-data?" (Wire.Bool true)
    else opts'
  in
  (* tx-meta for the batch = opts' minus internal keys *)
  let tx_meta_wire =
    Cljs_map.dissoc_list opts'
      [ "additional-tx"; "transact-opts"; "current-block"; "logseq.outliner.input/parse-options" ]
  in
  let tx_meta = Ds_wire.tx_meta_of_transit tx_meta_wire in
  let result_ref = ref Wire.Nil in
  let semantic_ops : Wire.t list ref = ref [] in
  let record_op op = semantic_ops := op :: !semantic_ops in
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
  let collected : datom list list ref = ref [] in
  let key =
    listen temp "temp-conn-batch-tx" (fun (r : tx_report) ->
        collected := r.tx_data :: !collected)
  in
  let tx_data =
    Db_tx.with_temp_conn_cleanup temp key (fun () ->
        List.iter
          (fun (entry, (input_op, args)) ->
                let op = canonical_op input_op in
                let require_block kind uuid =
                  if Option.bind (Wire.as_uuid uuid) (entity_of_uuid (Conn.db temp)) = None then
                    raise (Invalid_outliner_op ("Block " ^ kind ^ " does not exist"))
                in
                let args =
                  match args with
                  | [ block; opts ] when input_op = save_input ->
                      require_block "source" (Option.value (Wire.get "block/uuid" block) ~default:Wire.Nil);
                      [ parse_block_input temp ~record_op block; opts ]
                  | [ blocks; target; opts ] when input_op = insert_input ->
                      require_block "target" target;
                      [ Wire.Array (List.map (parse_block_input temp ~record_op) (Wire.as_seq blocks)); target; opts ]
                  | _ -> args
                in
                let result = apply_op temp opts' op args in
                (match result with
                 | Some v -> result_ref := v
                 | None -> ());
                (* cljs rewrites the op entry from the result's
                   :tx-meta :outliner-ops before conj *)
                let op_entry' =
                  match op with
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
                  | _ -> Some (if op = input_op then entry else op_entry op args)
                in
                match op_entry' with
                | Some e when List.mem op semantic_outliner_op_names ->
                    record_op e
                | _ -> ())
          op_entries;
        (match Cljs_map.get opts' "additional-tx" with
         | Some (Wire.Array txs) | Some (Wire.List txs) when txs <> [] ->
             let tx_ops =
               List.filter_map
                 (fun w ->
                   Outliner_core.tx_op_of_value (Conn.db temp)
                     (Ds_wire.value_of_transit w))
                 txs
             in
             ignore (Db_tx.transact temp tx_ops)
         | _ -> ());
        List.concat (List.rev !collected))
  in
  if tx_data <> [] then
    ignore
      (Db_tx.transact
         ~tx_meta:
           (Outliner_tx_meta.tx_meta_put tx_meta "outliner-ops"
              (Vector
                 (List.rev_map Ds_wire.value_of_transit !semantic_ops)))
         conn
         (List.map (fun d -> Raw_datom d) tx_data));
  !result_ref

let preview_batch conn ops opts =
  let before = Conn.db conn in
  let preview = conn_from_db { before with storage_ref = None } in
  let flags = Db_tx.flags_of preview in
  flags.skip_store <- true;
  flags.skip_validate <- true;
  let pages = Hashtbl.create 16 in
  let key = listen preview "preview-pages" (fun (r : tx_report) ->
      List.iter (fun (d : datom) ->
          if d.added && d.a = "block/name" then Hashtbl.replace pages d.e ())
        r.tx_data)
  in
  let page title =
    let db = Conn.db preview in
    let matches =
      datoms db Avet ~a:"block/name" ~v:(String (Common_util.page_name_sanity_lc title)) ()
      |> Seq.filter_map (fun (d : datom) -> Ldb.ent_of_id db d.e) |> List.of_seq
    in
    if matches <> [] && List.for_all Ldb.recycled matches then
      raise (Invalid_outliner_op "page is recycled");
    match create_input_page preview ~class_:false title with
    | Some page -> page
    | None -> raise (Invalid_outliner_op ("Cannot resolve page " ^ title))
  in
  let rec resolve = function
    | Wire.Array [ Wire.Keyword "block/name"; Wire.String title ]
    | Wire.List [ Wire.Keyword "block/name"; Wire.String title ] ->
        Wire.Int (page title).id
    | Wire.Array xs -> Wire.Array (List.map resolve xs)
    | Wire.List xs -> Wire.List (List.map resolve xs)
    | Wire.Set xs -> Wire.Set (List.map resolve xs)
    | Wire.Map xs -> Wire.Map (List.map (fun (k, v) -> (resolve k, resolve v)) xs)
    | v -> v
  in
  Db_tx.with_temp_conn_cleanup preview key (fun () ->
      let ops =
        List.map (fun entry ->
            match op_of_entry entry with
            | Some (op, [ blocks; (Wire.Array [ Wire.Keyword "block/name"; Wire.String title ]
                                  | Wire.List [ Wire.Keyword "block/name"; Wire.String title ]); opts ])
              when op = insert_input ->
                let target = page title in
                let uuid = Ldb.uuid_value target "block/uuid" |> Option.get in
                resolve (Wire.Array [ Wire.Keyword op; Wire.Array [ blocks; Wire.Uuid uuid; opts ] ])
            | _ -> resolve entry)
          ops
      in
      ignore (apply_batch preview (Wire.Array ops) opts);
      let db = Conn.db preview in
      let names =
        Hashtbl.to_seq_keys pages |> List.of_seq |> List.sort compare
        |> List.filter_map (fun eid ->
            let named db = Seq.uncons (datoms db Eavt ~e:eid ~a:"block/name" ()) <> None in
            if named before || not (named db) then None
            else
              Option.bind (Ldb.ent_of_id db eid) (fun e ->
                  Entity_view.get_title_with_parents (Entity_view.of_entity e)))
        |> Common_util.distinct_by Fun.id |> List.map Wire.string
      in
      Wire.kw_map [ "would-create-pages", Wire.Array names ])

let apply_ops conn ops opts =
  match Wire.as_seq ops with
  | entry :: _ when Wire.nth entry 0 = Some (Wire.Keyword preview_ops) ->
      (match Wire.as_seq ops, op_of_entry entry with
       | [ _ ], Some (_, [ (Wire.Array entries | Wire.List entries) ]) ->
           preview_batch conn entries opts
       | _ -> raise (Invalid_outliner_op "invalid preview ops"))
  | _ -> apply_batch conn ops opts

(* ---------- Sync_deps hook wiring ----------
   cljs callers of the outliner !-fns see the committed tx-report (the
   ldb/transact! result); the ported *_conn fns discard it, so each
   adapter recovers the commit via Db_tx.last_report_during. The
   (string * value) opts list is a Block_map — the cljs opts map. *)

let report_of (conn : conn) (f : unit -> 'a) : tx_report =
  match Db_tx.last_report_during conn f with
  | Some r -> r
  | None -> Db_tx.empty_report conn

let () =
  (* outliner-op/apply-ops! conn ops opts *)
  Sync_deps.outliner_apply_ops :=
    Some
      (fun conn ops opts ->
        report_of conn (fun () ->
            ignore
              (apply_ops conn (Wire.Array ops) (Block_map.to_transit opts))));
  (* outliner-core/save-block! conn block opts *)
  Sync_deps.outliner_save_block :=
    Some
      (fun conn block opts ->
        report_of conn (fun () ->
            ignore
              (Outliner_core.save_block_conn conn (block_map_of_wire block)
                 (save_opts_of (Block_map.to_transit opts)) opts)));
  (* outliner-core/insert-blocks! conn blocks target-block opts *)
  Sync_deps.outliner_insert_blocks :=
    Some
      (fun conn blocks target_block_id opts ->
        let opts_wire = Block_map.to_transit opts in
        report_of conn (fun () ->
            match
              Option.bind (uuid_of_wire target_block_id)
                (entity_of_uuid (Conn.db conn))
            with
            | Some target_block ->
                ignore
                  (Outliner_core.insert_blocks_conn conn
                     (List.map block_map_of_wire (get_block_ids blocks))
                     (Block_map.of_entity target_block)
                     (insert_opts_of opts_wire)
                     (block_map_of_wire opts_wire))
            | None -> ()));
  (* outliner-core/move-blocks! conn block-ids target-block sibling? —
     the cljs op carries the flag as {:sibling? bool} in its opts map *)
  Sync_deps.outliner_move_blocks :=
    Some
      (fun conn block_ids target_block_id sibling ->
        let opts_wire =
          Wire.Map [ (Wire.Keyword "sibling?", Wire.Bool sibling) ]
        in
        report_of conn (fun () ->
            let db = Conn.db conn in
            let blocks = entities_of_uuids db (get_block_ids block_ids) in
            match Option.bind (uuid_of_wire target_block_id) (entity_of_uuid db)
            with
            | Some target_block when blocks <> [] ->
                Outliner_core.move_blocks_conn conn blocks target_block
                  (insert_opts_of opts_wire)
                  (block_map_of_wire opts_wire)
            | _ -> ()));
  (* outliner-core/move-blocks-up-down! conn block-ids up? — the cljs
     fn takes no opts; the hook's map is unused *)
  Sync_deps.outliner_move_blocks_up_down :=
    Some
      (fun conn block_ids up _opts ->
        report_of conn (fun () ->
            match entities_of_uuids (Conn.db conn) (get_block_ids block_ids)
            with
            | [] -> ()
            | blocks -> Outliner_core.move_blocks_up_down_conn conn blocks up));
  (* outliner-core/indent-outdent-blocks! conn block-ids indent? opts *)
  Sync_deps.outliner_indent_outdent_blocks :=
    Some
      (fun conn block_ids indent opts ->
        let opts_wire = Block_map.to_transit opts in
        report_of conn (fun () ->
            let db = Conn.db conn in
            match entities_of_uuids db (get_block_ids block_ids) with
            | [] -> ()
            | blocks ->
                let parent_original, opts' =
                  resolve_indent_outdent_opts db opts_wire
                in
                Outliner_core.indent_outdent_blocks_conn conn blocks indent
                  ?parent_original
                  ~logical_outdenting:(opt_bool opts' "logical-outdenting?")
                  (block_map_of_wire opts')));
  (* outliner-core/delete-blocks! conn block-ids opts *)
  Sync_deps.outliner_delete_blocks :=
    Some
      (fun conn block_ids opts ->
        report_of conn (fun () ->
            let blocks =
              entities_of_uuids (Conn.db conn) (get_block_ids block_ids)
            in
            ignore
              (Outliner_core.delete_blocks_conn conn
                 (List.map Block_map.of_entity blocks) opts)));
  (* outliner-op apply-template-op! — arg is the [template-id
     target-block-id] pair, opts the cljs opts map *)
  Sync_deps.outliner_apply_template :=
    Some
      (fun conn arg opts ->
        let template_id, target_block_id =
          match arg with
          | Wire.Array (t :: b :: _) | Wire.List (t :: b :: _) -> (t, b)
          | w -> (w, Wire.Nil)
        in
        let result_ref = ref None in
        report_of conn (fun () ->
            apply_template_op conn result_ref template_id target_block_id
              (Block_map.to_transit opts)));
  (* outliner-page/create! conn title opts *)
  Sync_deps.outliner_page_create :=
    Some
      (fun conn title opts ->
        let bool_opt a = Option.value (Block_map.bool_attr opts a) ~default:false
        in
        let str_opt a =
          Option.bind (Block_map.attr_value opts a) (function
            | String s | Keyword s | Symbol s -> Some s
            | _ -> None)
        in
        let tags =
          match Block_map.attr_value opts "tags" with
          | Some (Vector xs) | Some (List xs) | Some (Set xs) ->
              Some (List.map Ds_wire.transit_of_value xs)
          | _ -> None
        in
        let properties =
          match Block_map.attr_value opts "properties" with
          | Some (Map kvs) ->
              Some
                (List.filter_map
                   (fun (k, v) ->
                     match k with
                     | Keyword s | String s ->
                         Some (s, Ds_wire.transit_of_value v)
                     | _ -> None)
                   kvs)
          | _ -> None
        in
        report_of conn (fun () ->
            ignore
              (Outliner_page.create_bang conn title
                 ~opts:(fun () ->
                   Outliner_page.create (Conn.db conn) title
                     ?uuid:(str_opt "uuid") ?tags ?properties
                     ~persist_op:
                       (Option.value
                          (Block_map.bool_attr opts "persist-op?")
                          ~default:true)
                     ~class_:(bool_opt "class?")
                     ~journal:(bool_opt "journal?")
                     ~today_journal:(bool_opt "today-journal?")
                     ~split_namespace:(bool_opt "split-namespace?")
                     ?class_ident_namespace:
                       (str_opt "class-ident-namespace")
                     ())
                 ())));
  (* outliner-page/delete! conn page-uuid opts *)
  Sync_deps.outliner_page_delete :=
    Some
      (fun conn page_uuid opts ->
        report_of conn (fun () ->
            ignore
              (Outliner_page.delete_conn conn page_uuid
                 (Block_map.to_transit opts))));
  (* outliner-property/upsert-property! conn property-id schema opts *)
  Sync_deps.outliner_upsert_property :=
    Some
      (fun conn property_id schema opts ->
        let property_id =
          match property_id with
          | Ident s when s <> "" -> Some s
          | _ -> None
        in
        let property_name =
          Option.bind (Block_map.attr_value opts "property-name") (function
            | String s | Keyword s | Symbol s -> Some s
            | _ -> None)
        in
        let properties =
          match Block_map.attr_value opts "properties" with
          | Some (Map kvs) ->
              List.filter_map
                (fun (k, v) ->
                  match k with
                  | Keyword s | String s ->
                      Some (s, Ds_wire.transit_of_value v)
                  | _ -> None)
                kvs
          | _ -> []
        in
        report_of conn (fun () ->
            ignore
              (Outliner_property.upsert_property conn property_id
                 (Wire.Map schema) ~property_name ~properties)))

(* frontend.worker.pipeline — the transact pipeline that runs between
   d/with and the commit in transact-sync. 1:1 port of pipeline.cljs:
   every hook, its order, and its early-outs are preserved.
   invoke-hooks/render-affected-keys is db_listener's surface (another
   agent) — transact-pipeline below is what db_tx wires into. *)

open Datascript

(* ---------- tx-meta helpers ---------- *)

let flag (tx_meta : tx_meta) (k : attr) : bool =
  Db_tx.tx_meta_flag tx_meta k

(* cljs rtc-tx-or-download-graph? *)
let rtc_tx_or_download_graph (tx_meta : tx_meta) : bool =
  flag tx_meta "rtc-op?" || flag tx_meta "rtc-tx?"
  || flag tx_meta "rtc-download-graph?" || flag tx_meta "transact-remote?"

let outliner_op (tx_meta : tx_meta) : string option =
  match Db_tx.tx_meta_lookup tx_meta "outliner-op" with
  | Some (Keyword k) -> Some k
  | _ -> None

(* cljs refs-need-recalculated? *)
let refs_need_recalculated (tx_meta : tx_meta) : bool =
  Db_tx.pipeline_refs_need_recalculated tx_meta

(* cljs imported-data? *)
let imported_data (tx_meta : tx_meta) : bool =
  Db_tx.pipeline_imported_data tx_meta

(* tx forms → tx_op *)
let retract (e : int) (a : attr) (v : value) : tx_op =
  Retract (Entity_id e, a, Some v)

let retract_attr (e : int) (a : attr) : tx_op =
  RetractAttr (Entity_id e, a)

let add (e : int) (a : attr) (v : value) : tx_op =
  Add (Entity_id e, a, v)

let ent_of_datom_v (db : db) (v : value) : entity option =
  match v with
  | Ref i -> Ldb.ent_of_id db i
  | Int64 i -> Option.bind (Datascript.Util.int64_to_int i) (Ldb.ent_of_id db)
  | _ -> None

(* ---------- rebuild-block-refs ---------- *)

let rebuild_block_refs (report : tx_report) (blocks : entity list)
    : tx_op list =
  let tx_meta = report.tx_meta in
  if Db_tx.pipeline_refs_enabled tx_meta
  then
    List.concat_map
      (fun (block : entity) ->
        match entity report.db_after (Entity_id block.id) with
        | Some b_after
          when Ldb.value b_after "logseq.property.reaction/target" = None ->
            let ref_ids =
              List.sort_uniq compare
                (Outliner_pipeline.db_rebuild_block_refs report.db_after
                   b_after ())
            in
            let old_ref_ids =
              match entity report.db_before (Entity_id block.id) with
              | Some old ->
                  List.sort_uniq compare
                    (List.map
                       (fun (r : entity) -> r.id)
                       (Ldb.ref_ents old "block/refs"))
              | None -> []
            in
            if ref_ids = old_ref_ids then []
            else
              let ids = List.fold_left
                  (fun s id -> Db_reference.IdSet.add id s)
                  Db_reference.IdSet.empty ref_ids in
              let old_ids = List.fold_left
                  (fun s id -> Db_reference.IdSet.add id s)
                  Db_reference.IdSet.empty old_ref_ids in
              List.map
                (fun id -> retract block.id "block/refs" (Ref id))
                (Db_reference.IdSet.elements (Db_reference.IdSet.diff old_ids ids))
              @ List.map
                  (fun id -> add block.id "block/refs" (Ref id))
                  (Db_reference.IdSet.elements (Db_reference.IdSet.diff ids old_ids))
        | _ -> [])
      blocks
  else []

(* ---------- template journals ---------- *)

(* cljs ensure-template-journal-pages *)
let ensure_template_journal_pages (db : db) (blocks : Block_map.t list)
    : db * datom list =
  List.fold_left
    (fun (db, tx_data) journal_day ->
      match Ldb.get_journal_page_by_day db journal_day with
      | Some _ -> (db, tx_data)
      | None ->
          let r =
            Outliner_page.create db
              (Ldb.journal_title_of_day journal_day (Ldb.journal_title_format db))
              ~journal:true ()
          in
          if r.tx_data = [] then
            invalid_arg "failed to create template journal page";
          (* cljs (d/with db page-tx-data) — upstream create emits cljs
             tx forms (Wire.t); render + parse to tx ops, apply on a
             storage-less db like with_report does. *)
          let report =
            Datascript.transact_string ~tx_meta:[]
              { db with storage_ref = None }
              (Db_transact.tx_edn r.tx_data)
          in
          (report.db_after, tx_data @ report.tx_data))
    (db, [])
    (Outliner_template.dynamic_template_journal_days blocks)

(* cljs insert-tag-templates *)
let insert_tag_templates (tx_report : tx_report) : tx_op list =
  let db = tx_report.db_after in
  let tag_to_templates tag =
    Db_class.get_class_extends tag @ [ tag ]
    |> List.concat_map (fun t -> Ldb.ref_ents t "logseq.property/_template-applied-to")
  in
  let raw_template_blocks journal_uuid copies (template : entity) =
    let uuid = Option.get (Ldb.uuid_value template "block/uuid") in
    match Ldb.get_block_and_children db ~include_property_block:true uuid with
    | _ :: first :: rest ->
        let copy child =
          let block = Block_map.of_entity child in
          match journal_uuid with
          | None -> block
          | Some journal ->
              let source = Option.get (Ldb.uuid_value child "block/uuid") in
              let copy = Option.value (Hashtbl.find_opt copies source) ~default:0 in
              Hashtbl.replace copies source (copy + 1);
              Block_map.put block "block/uuid"
                (Uuid (Common_uuid.gen_journal_template_block ~copy journal source))
        in
        Block_map.put (copy first) "logseq.property/used-template" (Ref template.id)
        :: List.map copy rest
    | _ -> []
  in
  (* Reserve sibling positions together, but copy each tree independently.
     A nested template can share source blocks with an outer template. *)
  let order_groups target groups =
    let orders = Outliner_core.get_block_orders (List.concat groups) target false false in
    let assign orders block =
      match orders with
      | order :: rest -> rest, Block_map.put block "block/order" (String order)
      | [] -> invalid_arg "Missing template block order"
    in
    snd (List.fold_left_map (List.fold_left_map assign) orders groups)
  in
  let tag_additions =
    let tbl = Hashtbl.create 16 in
    let order = ref [] in
    List.iter
      (fun (d : datom) ->
        if d.a = "block/tags" && d.added then begin
          (if not (Hashtbl.mem tbl d.e) then order := d.e :: !order);
          Hashtbl.replace tbl d.e
            (d :: (try Hashtbl.find tbl d.e with Not_found -> []))
        end)
      tx_report.tx_data;
    List.map
      (fun e -> (e, List.rev (Hashtbl.find tbl e)))
      (List.rev !order)
  in
  let insertion_inputs =
    List.concat_map
      (fun (e, (ds : datom list)) ->
        let tags = List.filter_map (fun (d : datom) -> ent_of_datom_v db d.v) ds in
        let templates =
          List.concat_map tag_to_templates tags
          |> List.sort_uniq (fun (a : entity) b -> compare a.id b.id)
          |> List.filter (fun t -> not (Ldb.hidden t))
          |> List.stable_sort (fun a b ->
               compare (Ldb.int64_value a "block/created-at") (Ldb.int64_value b "block/created-at"))
        in
        match (if templates = [] then None else Ldb.ent_of_id db e) with
        | None -> []
        | Some target ->
            let journal_uuid =
              if List.exists (fun tag -> Ldb.ident_of tag = Some "logseq.class/Journal") tags
              then Ldb.uuid_value target "block/uuid"
              else None
            in
            let copies = Hashtbl.create 8 in
            List.map (raw_template_blocks journal_uuid copies) templates
            |> List.filter (fun blocks -> blocks <> [])
            |> order_groups target
            |> List.map (fun blocks -> e, Option.is_some journal_uuid, blocks))
      tag_additions
  in
  let db_with_pages, page_tx_data =
    ensure_template_journal_pages db
      (List.concat_map (fun (_, _, blocks) -> blocks) insertion_inputs)
  in
  let insert_tx_data =
    List.concat_map
      (fun (object_id, journal_template, blocks) ->
        match entity db_with_pages (Entity_id object_id) with
        | None -> []
        | Some object_ ->
            let blocks_to_insert =
              Outliner_template.resolve_dynamic_template_blocks
                db_with_pages object_ blocks
            in
            let tx_result, inserted_blocks =
              (* Each target shares this transaction, so local negative IDs would collide. *)
              Outliner_core.insert_blocks
                ~temp_id:(fun _ block -> String (Option.get (Block_map.uuid_attr block "block/uuid")))
                db_with_pages blocks_to_insert
                (Block_map.of_entity object_)
                { Outliner_core.default_insert_opts with
                  sibling = false
                ; keep_uuid = journal_template
                ; keep_block_order = true
                ; outliner_op = Some "insert-template-blocks" }
            in
            tx_result.tx_data
            @ List.concat_map
                (fun (m : Block_map.t) ->
                  (* cljs outliner-pipeline/block-content-refs on the
                     returned block maps — raw-title falling back to
                     title, [[uuid]] matches → ref ids *)
                  let content =
                    match Block_map.string_attr m "block/raw-title",
                          Block_map.string_attr m "block/title" with
                    | Some c, _ | None, Some c -> Some c
                    | None, None -> None
                  in
                  match content with
                  | None -> []
                  | Some c ->
                      let refs =
                        List.filter_map
                          (fun u ->
                            match
                              entity db_with_pages
                                (Lookup_ref ("block/uuid", Uuid u))
                            with
                            | Some e -> Some e.id
                            | None -> None)
                          (Db_content.get_matched_ids c)
                      in
                      (match refs with
                       | [] -> []
                       | refs ->
                           (match Block_map.attr_value m "db/id" with
                            | Some id_v ->
                                [ Block_map.to_tx_op db_with_pages
                                    [ "db/id", id_v
                                    ; "block/refs",
                                      Set (List.map (fun i -> Int64 (Int64.of_int i)) refs) ] ]
                            | None -> [])))
                inserted_blocks)
      insertion_inputs
  in
  (* cljs concat page-tx-data insert-tx-data — both are tx forms;
     page_tx_data here is datoms from d/with *)
  (List.map (fun (d : datom) -> Raw_datom d) page_tx_data)
  @ insert_tx_data

(* ---------- fix-page-tags ---------- *)

let has_added_tag_datoms tx_data =
  List.exists (fun (d : datom) -> d.a = "block/tags" && d.added) tx_data

(* cljs fix-page-tags *)
let fix_page_tags (report : tx_report) : tx_op list =
  if flag report.tx_meta "rtc-tx?"
     || not (has_added_tag_datoms report.tx_data)
  then []
  else
    let db = report.db_after in
    let page_tag = entity db (Ident "logseq.class/Page") in
    let tag = entity db (Ident "logseq.class/Tag") in
    (match page_tag with
     | None -> failwith "Page tag doesn't exist"
     | Some _ -> ());
    List.concat_map
      (fun (d : datom) ->
        if d.a = "block/tags" && d.added then
          let ent = entity db (Entity_id d.e) in
          let v_entity = ent_of_datom_v db d.v in
          (match ent, tag with
           | Some e, Some tag_e
             when (match d.v with
                   | Ref i -> i = tag_e.id
                   | Int64 i -> Int64.equal i (Int64.of_int tag_e.id)
                   | _ -> false)
                  && (match Ldb.string_value e "block/raw-title" with
                      | Some raw ->
                          (match Ldb.value tag_e "block/uuid" with
                           | Some (Uuid u) -> not (Ldb.inline_tag raw u)
                           | _ -> true)
                      | None -> true)
                  && Ldb.value e "db/ident" = None ->
               (* add missing :db/ident and class/extends for new tag *)
               (match Ldb.value e "block/page" with
                | Some _ ->
                    (* page child block never becomes a class *)
                    [ retract e.id "block/tags"
                        (Keyword "logseq.class/Tag") ]
                | None ->
                    [ add e.id "db/ident"
                        (Keyword
                           (Db_ident.create_user_class_ident_from_name
                              ~db
                              (Ldb.string_value e "block/title"
                               |> Option.value ~default:"")))
                    ; add e.id "logseq.property.class/extends"
                        (Keyword "logseq.class/Root")
                    ; retract e.id "block/tags"
                        (Keyword "logseq.class/Page") ])
           | Some e, _ ->
               (match page_tag with
                | Some pt
                  when (match d.v with
                        | Ref i -> i = pt.id
                        | Int64 i -> Int64.equal i (Int64.of_int pt.id)
                        | _ -> false) ->
                    (* remove #Page when entity has other page-classes *)
                    let tag_idents =
                      List.filter_map
                        (fun (t : entity) ->
                          match Ldb.ident_of t with
                          | Some "logseq.class/Page" -> None
                          | o -> o)
                        (Ldb.ref_ents e "block/tags")
                    in
                    if
                      tag_idents <> []
                      && List.exists
                           (fun i -> List.mem i Db_class.page_classes)
                           tag_idents
                    then
                      [ retract d.e "block/tags"
                          (Keyword "logseq.class/Page") ]
                    else
                      (match v_entity with
                       | Some ve ->
                           (match Ldb.ident_of ve with
                            | Some ident
                              when List.mem ident Db_class.page_classes
                                   && ident <> "logseq.class/Page"
                                   && Ldb.internal_page e ->
                                [ retract d.e "block/tags"
                                    (Keyword "logseq.class/Page") ]
                            | _ -> [])
                       | None -> [])
                | _ ->
                    (match v_entity with
                     | Some ve ->
                         (match Ldb.ident_of ve with
                          | Some ident
                            when List.mem ident Db_class.page_classes
                                 && ident <> "logseq.class/Page"
                                 && Ldb.internal_page e ->
                              [ retract d.e "block/tags"
                                  (Keyword "logseq.class/Page") ]
                          | _ -> [])
                     | None -> []))
           | _ -> [])
        else [])
      report.tx_data

(* ---------- fix-inline-built-in-page-classes ---------- *)

let contains_sub (s : string) (sub : string) : bool =
  String_scan.contains s sub

let replace_sub_all (s : string) (sub : string) : string =
  Common_util.str_replace_all s sub ""

(* cljs remove-inline-page-class-from-title *)
let remove_inline_page_class_from_title (block : entity) (page_tag : entity)
    : string =
  let raw =
    (* cljs (:block/raw-title block) — entity-plus alias that falls back
       to :block/title (and journal title), not a plain attr read *)
    match Ldb.raw_title block.db block with
    | Some (String s) -> s
    | _ -> ""
  in
  let uuid =
    Ldb.string_value page_tag "block/uuid" |> Option.value ~default:""
  in
  let needle = "#" ^ Page_ref.to_page_ref uuid in
  Unicode.trim (replace_sub_all raw needle)

let fix_inline_built_in_page_classes (report : tx_report) : tx_op list =
  if rtc_tx_or_download_graph report.tx_meta
     || not (has_added_tag_datoms report.tx_data)
  then []
  else
    let db = report.db_after in
    let class_idents =
      List.filter (fun i -> i <> "logseq.class/Page")
        Db_class.page_classes
    in
    let class_ids =
      List.filter_map
        (fun ident ->
          match entity db (Ident ident) with
          | Some e -> Some e.id
          | None -> None)
        class_idents
    in
    List.concat_map
      (fun (d : datom) ->
        match d.a = "block/tags" && d.added with
        | false -> []
        | true ->
            let vid =
              match d.v with
              | Ref i -> Some i
              | Int64 i -> Datascript.Util.int64_to_int i
              | _ -> None
            in
            (match vid with
             | Some vid when List.mem vid class_ids ->
                 let id = d.e in
                 (match
                    entity db (Entity_id id),
                    entity db (Entity_id vid)
                  with
                  | Some ent, Some page_tag ->
                      let title =
                        match Ldb.string_value ent "block/raw-title" with
                        | Some t -> Some t
                        | None -> Ldb.string_value ent "block/title"
                      in
                      (match title with
                       | Some t
                         when contains_sub t "#[["
                              && (match Ldb.value page_tag "block/uuid" with
                                  | Some (Uuid u) -> Ldb.inline_tag t u
                                  | _ -> false) ->
                           let new_title =
                             remove_inline_page_class_from_title ent
                               page_tag
                           in
                           [ Block_map.to_tx_op db
                               [ "db/id", Int64 (Int64.of_int id)
                               ; "block/title", String new_title ]
                           ; retract id "block/tags" d.v
                           ; retract id "block/tags"
                               (Keyword "logseq.class/Page") ]
                       | _ -> [])
                  | _ -> [])
             | _ -> []))
      report.tx_data

(* ---------- toggle-page-and-block ---------- *)

let toggle_page_and_block (db : db) (report : tx_report) : tx_op list =
  let relevant =
    (not (rtc_tx_or_download_graph report.tx_meta))
    && List.exists
         (fun (d : datom) ->
            d.a = "block/tags" || (d.a = "block/parent" && d.added))
         report.tx_data
  in
  if not relevant then []
  else
    let page_tag = entity db (Ident "logseq.class/Page") in
    let library_page = Ldb.get_library_page report.db_after in
    (* cljs move-parent-to-library-tx — climb to the topmost page
       ancestor: namespaces created before registration existed can
       have a parentless root higher up. *)
    let move_parent_to_library_tx (block_parent : entity option) =
      (* visited guards :block/parent cycles — a malformed cyclic chain
         must not hang the pipeline walk. *)
      let visited = Hashtbl.create 8 in
      let rec climb (p : entity) =
        match Ldb.ref_ent p "block/parent" with
        | Some pp
          when Ldb.is_page p && Ldb.is_page pp
               && not (Hashtbl.mem visited pp.id) ->
            Hashtbl.add visited pp.id ();
            climb pp
        | _ -> p
      in
      match block_parent with
      | None -> []
      | Some bp ->
          let root = climb bp in
          (match library_page with
           | Some lp
             when Ldb.is_page root
                  && Ldb.value root "block/parent" = None
                  && root.id <> lp.id
                  && Ldb.value root "db/ident" = None
                  && not (Ldb.built_in root) ->
               [ Block_map.to_tx_op db
                   [ "db/id", Int64 (Int64.of_int root.id)
                   ; "block/parent", Int64 (Int64.of_int lp.id)
                   ; "block/order",
                     String (Db_order.gen_key_from_max ()) ] ]
           | _ -> [])
    in
    List.concat_map
      (fun (d : datom) ->
        let id = d.e in
        let page_tag_update =
          d.a = "block/tags"
          && (match page_tag, d.v with
              | Some pt, Ref i -> i = pt.id
              | Some pt, Int64 i -> Int64.equal i (Int64.of_int pt.id)
              | _ -> false)
        in
        let added_parent = d.a = "block/parent" && d.added in
        let move_to_library =
          added_parent
          && (match library_page, d.v with
              | Some lp, Ref i -> i = lp.id
              | Some lp, Int64 i -> Int64.equal i (Int64.of_int lp.id)
              | _ -> false)
        in
        (* A page moved under another page creates a namespace whose
           root page should be registered in Library. *)
        let move_under_page =
          added_parent && not move_to_library
          && (match d.v with
              | Int64 i ->
                  (match Datascript.Util.int64_to_int i with
                   | Some i -> (
                       match entity report.db_after (Entity_id i) with
                       | Some e -> Ldb.internal_page e
                       | None -> false)
                   | None -> false)
              | Ref i -> (
                  match entity report.db_after (Entity_id i) with
                  | Some e -> Ldb.internal_page e
                  | None -> false)
              | _ -> false)
        in
        if page_tag_update || move_to_library || move_under_page then
          let block_before = entity report.db_before (Entity_id id) in
          let block_after = entity report.db_after (Entity_id id) in
          let children_page_tx page_id =
            List.filter_map
              (fun child_id ->
                match
                  entity report.db_after (Entity_id child_id)
                with
                | Some child when not (Ldb.is_page child) ->
                    Some
                      (Block_map.to_tx_op db
                         [ "db/id", Int64 (Int64.of_int child_id)
                         ; "block/page", Int64 (Int64.of_int page_id) ])
                | _ -> None)
              (Ldb.get_block_full_children_ids report.db_after id)
          in
          match block_after with
          | None -> []
          | Some ba ->
              let asset_ = Ldb.asset ba in
              if move_to_library && not (Ldb.is_page ba) && not asset_ then
                (* move non-page block to Library; asset objects must remain
                   asset blocks rather than becoming page/asset hybrids *)
                Block_map.to_tx_op db
                  [ "db/id", Int64 (Int64.of_int id)
                  ; "block/name",
                    String
                      (Ldb.page_name_sanity_lc
                         (Ldb.string_value ba "block/title"
                          |> Option.value ~default:""))
                  ; "block/tags", Keyword "logseq.class/Page" ]
                :: retract_attr id "block/page"
                :: children_page_tx id
              else if move_under_page && Ldb.internal_page ba then
                (* page moved under another page — register the
                   topmost namespace root in Library *)
                move_parent_to_library_tx (Ldb.ref_ent ba "block/parent")
              else if (not move_under_page) && d.added && not asset_
                      && (match block_before with
                          | None -> true
                          | Some bb -> not (Ldb.is_page bb))
              then begin
                (* block->page *)
                let block_parent =
                  Ldb.ref_ent ba "block/parent"
                in
                let page_title =
                  match page_tag with
                  | Some pt ->
                      remove_inline_page_class_from_title ba pt
                  | None -> Ldb.string_value ba "block/raw-title"
                            |> Option.value ~default:""
                in
                let to_page_tx =
                  (Block_map.to_tx_op db
                     [ "db/id", Int64 (Int64.of_int id)
                     ; "block/name",
                       String (Ldb.page_name_sanity_lc page_title)
                     ; "block/title", String page_title ]
                   :: retract_attr id "block/page"
                   ::
                   (match block_parent with
                    | Some p
                      when Ldb.is_class p || Ldb.is_property p ->
                        [ retract_attr id "block/parent"
                        ; retract_attr id "block/order" ]
                    | _ -> []))
                in
                to_page_tx
                @ move_parent_to_library_tx block_parent
                @ children_page_tx id
              end
              else if (not d.added)
                      && (match block_before with
                          | Some bb -> Ldb.internal_page bb
                          | None -> false)
              then begin
                (* page->block — cljs uses (:block/parent block-after) *)
                match Ldb.ref_ent ba "block/parent" with
                | Some parent ->
                    (* visited guards :block/parent cycles — a malformed
                       cyclic chain must not hang the walk. *)
                    let visited = Hashtbl.create 8 in
                    let rec find_parent_page (p : entity) =
                      if Ldb.is_page p then Some p
                      else
                        match Ldb.ref_ent p "block/parent" with
                        | Some pp when not (Hashtbl.mem visited pp.id) ->
                            Hashtbl.add visited pp.id ();
                            find_parent_page pp
                        | _ -> None
                    in
                    (match find_parent_page parent with
                     | Some pp ->
                         retract_attr id "block/name"
                         :: add id "block/page" (Int64 (Int64.of_int pp.id))
                         :: children_page_tx pp.id
                     | None -> [])
                | None -> []
              end
              else []
        else [])
      report.tx_data

(* ---------- add-missing-properties-to-typed-display-blocks ---------- *)

let node_display_type_classes =
  [ "logseq.class/Code-block"; "logseq.class/Math-block"
  ; "logseq.class/Quote-block" ]

let class_ident_by_display_type (v : value) : string option =
  match v with
  | Keyword "code" -> Some "logseq.class/Code-block"
  | Keyword "math" -> Some "logseq.class/Math-block"
  | Keyword "quote" -> Some "logseq.class/Quote-block"
  | _ -> None

let display_type_by_class_ident (ident : string) : string option =
  match ident with
  | "logseq.class/Code-block" -> Some "code"
  | "logseq.class/Math-block" -> Some "math"
  | "logseq.class/Quote-block" -> Some "quote"
  | _ -> None

let add_missing_properties_to_typed_display_blocks (db : db)
    (datoms : datom list) (tx_meta : tx_meta) : tx_op list =
  if rtc_tx_or_download_graph tx_meta then []
  else
    List.concat_map
      (fun (d : datom) ->
        if
          d.a = "logseq.property.node/display-type" && d.added
          && (match d.v with Keyword _ -> true | _ -> false)
        then
          match class_ident_by_display_type d.v with
          | Some tag -> [ add d.e "block/tags" (Keyword tag) ]
          | None -> []
        else if d.a = "block/tags"
                && (match ent_of_datom_v db d.v with
                    | Some ve ->
                        (match Ldb.ident_of ve with
                         | Some i ->
                             List.mem i node_display_type_classes
                         | None -> false)
                    | None -> false)
                && not d.added
        then [ retract_attr d.e "logseq.property.node/display-type" ]
        else if d.a = "block/tags"
                && (match ent_of_datom_v db d.v with
                    | Some ve ->
                        (match Ldb.ident_of ve with
                         | Some i ->
                             List.mem i node_display_type_classes
                         | None -> false)
                    | None -> false)
                && d.added
        then
          match ent_of_datom_v db d.v with
          | Some ve ->
              (match
                 Option.bind (Ldb.ident_of ve) display_type_by_class_ident
               with
               | Some display_type ->
                   let block = entity db (Entity_id d.e) in
                   let latest_code_lang =
                     Ldb.get_key_value db "logseq.kv/latest-code-lang"
                   in
                   [ Block_map.to_tx_op db
                       ([ "db/id", Int64 (Int64.of_int d.e)
                        ; "logseq.property.node/display-type",
                          Keyword display_type ]
                        @ (match display_type, block, latest_code_lang with
                           | "code", Some b, Some lang
                             when Ldb.value b
                                    "logseq.property.code/lang"
                                  = None ->
                               [ "logseq.property.code/lang", lang ]
                           | _ -> [])) ]
               | None -> [])
          | None -> []
        else [])
      datoms

(* ---------- ensure-query-property ---------- *)

let ensure_query_property_on_tag_additions (report : tx_report) : tx_op list =
  let db = report.db_after in
  let inactive_meta =
    rtc_tx_or_download_graph report.tx_meta
    || flag report.tx_meta "undo?" || flag report.tx_meta "redo?"
  in
  let tagged_block_ids =
    if inactive_meta then []
    else
      List.sort_uniq compare
        (List.filter_map
           (fun (d : datom) ->
             if d.a = "block/tags" && d.added then Some d.e else None)
           report.tx_data)
  in
  let active = tagged_block_ids <> [] in
  let query_class =
    if active then entity db (Ident "logseq.class/Query") else None
  in
  let query_property =
    if active then entity db (Ident "logseq.property/query") else None
  in
  match query_class, query_property with
  | Some qc, Some qp ->
      List.concat_map
        (fun eid ->
          match entity db (Entity_id eid) with
          | Some block when Db_class.class_instance qc block ->
              let query_entity =
                Ldb.ref_ent block "logseq.property/query"
              in
              (match
                 Option.bind query_entity
                   (fun qe -> Ldb.uuid_value qe "block/uuid")
               with
               | Some _ -> []
               | None ->
                   let query_text =
                     match Ldb.value block "logseq.property/query" with
                     | Some (String s) -> s
                     | _ -> ""
                   in
                   let value_block =
                     Db_property_build.build_property_value_block
                       ~block_uuid:(Common_uuid.new_block_id ())
                       (Block_map.of_entity block)
                       (Block_map.of_entity qp)
                       (String query_text)
                   in
                   let value_uuid =
                     match
                       Block_map.uuid_attr value_block "block/uuid"
                     with
                     | Some u -> u
                     | None -> Common_uuid.new_block_id ()
                   in
                   [ Block_map.to_tx_op db value_block
                   ; Block_map.to_tx_op db
                       (Outliner_core.block_with_updated_at
                          [ "db/id", Int64 (Int64.of_int block.id)
                          ; "logseq.property/query",
                            Ref_to
                              (Lookup_ref ("block/uuid", Uuid value_uuid)) ]) ])
          | _ -> [])
        tagged_block_ids
  | _ -> []

(* ---------- ensure-comments-blocks ---------- *)

let ensure_comments_blocks_property_on_tag_additions (report : tx_report)
    : tx_op list =
  let db = report.db_after in
  let active =
    (not
       (rtc_tx_or_download_graph report.tx_meta
        || flag report.tx_meta "undo?" || flag report.tx_meta "redo?"))
    && has_added_tag_datoms report.tx_data
  in
  let comments_class =
    if active then entity db (Ident "logseq.class/Comments") else None
  in
  match comments_class with
  | Some comments_class ->
      List.sort_uniq compare
        (List.filter_map
           (fun (d : datom) ->
             if d.a = "block/tags" && d.added
                && (match d.v with
                    | Ref i -> i = comments_class.id
                    | Int64 i -> Int64.equal i (Int64.of_int comments_class.id)
                    | _ -> false)
             then Some d.e
             else None)
           report.tx_data)
      |> List.filter_map
           (fun eid ->
             match entity db (Entity_id eid) with
             | Some block
               when Ldb.ref_ent block "block/parent" <> None
                    && Ldb.ref_ents block
                         "logseq.property.comments/blocks"
                       = [] ->
                 let parent =
                   match Ldb.ref_ent block "block/parent" with
                   | Some p -> p
                   | None -> assert false
                 in
                 Some
                   (Block_map.to_tx_op db
                      (Outliner_core.block_with_updated_at
                         [ "db/id", Int64 (Int64.of_int eid)
                         ; "logseq.property.comments/blocks",
                           Int64 (Int64.of_int parent.id) ]))
             | _ -> None)
  | _ -> []

(* ---------- created-by ---------- *)

let gen_created_by_block (claims : Worker_util.jwt_claims) : Block_map.t =
  let now = Date_time_util.time_ms () in
  [ "block/uuid", Uuid (Datascript.Util.uuid_canonicalize claims.sub)
  ; "block/name",
    String (Option.value ~default:"" claims.username)
  ; "block/title",
    String (Option.value ~default:"" claims.username)
  ; "block/tags", Keyword "logseq.class/Page"
  ; "block/created-at", Common_util.value_of_ms now
  ; "block/updated-at", Common_util.value_of_ms now
  ; "logseq.property.user/name",
    String (Option.value ~default:"" claims.username)
  ; "logseq.property.user/email",
    String (Option.value ~default:"" claims.email) ]

let add_created_by_ref_hook (db_before : db) (db_after : db)
    (tx_data : datom list) (tx_meta : tx_meta) : tx_op list =
  if
    flag tx_meta "undo?" || flag tx_meta "redo?"
    || rtc_tx_or_download_graph tx_meta || tx_data = []
  then []
  else
    match Option.bind (Worker_util.get_id_token ()) Worker_util.parse_jwt
    with
    | None -> []
    | Some claims ->
        let created_by_ent =
          entity db_after
            (Lookup_ref
               ("block/uuid", Uuid (Datascript.Util.uuid_canonicalize claims.sub)))
        in
        let created_by_ref : value =
          match created_by_ent with
          | Some e -> Int64 (Int64.of_int e.id)
          | None -> Ref_to (Temp_id "created-by-id")
        in
        let adds =
          List.filter_map
            (fun (d : datom) ->
              if d.a = "block/uuid" && d.added then
                match entity db_after (Entity_id d.e) with
                | Some e
                  when Ldb.value e
                         "logseq.property/created-by-ref"
                       = None
                       && Ldb.value e "file/path" = None ->
                    Some
                      (add d.e "logseq.property/created-by-ref"
                         created_by_ref)
                | _ -> None
              else if d.a = "block/title"
                      && (match d.v with
                          | String s -> Unicode.trim s <> ""
                          | _ -> false)
                      && (match
                            entity db_before (Entity_id d.e)
                          with
                          | Some old ->
                              (match
                                 Ldb.string_value old "block/title"
                               with
                               | Some t -> Unicode.trim t = ""
                               | None -> false)
                          | None -> false)
              then
                (match entity db_after (Entity_id d.e) with
                 | Some e when Ldb.value e "file/path" = None ->
                     Some
                       (add d.e "logseq.property/created-by-ref"
                          created_by_ref)
                 | Some _ | None -> None)
              else None)
            tx_data
        in
        (match created_by_ent, adds with
         | None, _ :: _ ->
             Block_map.to_tx_op db_after
               (("db/id", Ref_to (Temp_id "created-by-id"))
                :: gen_created_by_block claims)
             :: adds
         | _ -> adds)

(* ---------- revert-disallowed-changes ---------- *)

let revert_disallowed_changes (report : tx_report) : tx_op list =
  let tx_meta = report.tx_meta in
  if rtc_tx_or_download_graph tx_meta || flag tx_meta "fix-db?" then []
  else
    let db_after = report.db_after and db_before = report.db_before in
    let built_in_page (id : entity_id) : bool =
      match entity db_after (Entity_id id) with
      | Some block ->
          (match Ldb.string_value block "block/title" with
           | Some t -> List.mem t Ldb.built_in_pages_names
           | None -> false)
          && Ldb.built_in block
      | None -> false
    in
    let protected_attrs =
      [ "db/ident"; "block/title"; "block/name"; "block/uuid"
      ; "logseq.property/type"; "db/cardinality"
      ; "logseq.property/built-in?"; "logseq.property.class/extends" ]
    in
    (* cljs (distinct tx-data') — first-occurrence order preserved *)
    Common_util.distinct_by Fun.id
      (List.concat_map
         (fun (d : datom) ->
           if not d.added then []
           else if d.a = "block/tags" && (match d.v with
                                          | Ref i -> built_in_page i
                                          | Int64 i -> (
                                              match Datascript.Util.int64_to_int i with
                                              | Some i -> built_in_page i
                                              | None -> false)
                                          | _ -> false)
           then
             (match d.v with
              | Int64 v -> (
                  match Datascript.Util.int64_to_int v with
                  | Some v ->
                      [ retract_attr v "db/ident"
                      ; retract_attr v "logseq.property.class/extends"
                      ; retract v "block/tags"
                          (Keyword "logseq.class/Tag") ]
                  | None -> [])
              | Ref v ->
                  [ retract_attr v "db/ident"
                  ; retract_attr v "logseq.property.class/extends"
                  ; retract v "block/tags"
                      (Keyword "logseq.class/Tag")
                  ; add v "block/tags" (Keyword "logseq.class/Page")
                  ; retract d.e d.a d.v ]
              | _ -> [])
           else if
             List.mem d.a protected_attrs
             && entity db_before (Entity_id d.e) <> None
             && (match
                   entity db_after (Entity_id d.e),
                   entity db_before (Entity_id d.e)
                 with
                 | Some after, Some before ->
                     (* cljs (not= (get block a) (get before a)) — compares
                        the whole value set, not first values *)
                     let sorted_values (e : entity) =
                       List.sort Util.compare_value (Ldb.values e d.a)
                     in
                     Ldb.built_in after
                     && sorted_values after <> sorted_values before
                 | _ -> false)
           then
             (match entity db_before (Entity_id d.e) with
              | Some before ->
                  (match Ldb.values before d.a with
                   | prev_v :: _ when d.a <> "logseq.property.class/extends" ->
                       [ add d.e d.a prev_v ]
                   | (_ :: _) as prev_vs ->
                       (* cljs {e a (map :db/id prev-v)} — restores the
                          whole extends set *)
                       retract_attr d.e d.a
                       :: [ Block_map.to_tx_op db_after
                              [ "db/id", Int64 (Int64.of_int d.e); d.a, Set prev_vs ] ]
                   | [] -> [ retract d.e d.a d.v ])
              | None -> [])
           else if
             d.a = "logseq.property.class/extends"
             && (match ent_of_datom_v db_after d.v with
                 | Some block ->
                     Ldb.built_in block
                     && (match Ldb.ident_of block with
                         | Some i ->
                             not
                               (List.mem i
                                  [ "logseq.class/Root"
                                  ; "logseq.class/Page"
                                  ; "logseq.class/Property"
                                  ; "logseq.class/Task"
                                  ; "logseq.class/Card" ])
                         | None -> false)
                 | None -> false)
           then
             retract d.e d.a d.v
             :: (match entity db_before (Entity_id d.e) with
                 | Some before ->
                     (match Ldb.values before d.a with
                      | (_ :: _) as prev_vs ->
                          (* cljs {e a (map :db/id prev-v)} *)
                          [ Block_map.to_tx_op db_after
                              [ "db/id", Int64 (Int64.of_int d.e)
                              ; d.a, Set prev_vs ] ]
                      | [] ->
                          [ add d.e d.a
                              (Keyword "logseq.class/Root") ])
                 | None ->
                     [ add d.e d.a (Keyword "logseq.class/Root") ])
           else [])
         report.tx_data)

(* ---------- ensure-journal-page-protected-attrs ---------- *)

exception Journal_protected_attr_updated of (attr * value option * value * int option)

let ensure_journal_page_protected_attrs_not_updated (report : tx_report)
    : unit =
  List.iter
    (fun (d : datom) ->
      if d.added && (d.a = "block/title" || d.a = "block/name") then
        match entity report.db_before (Entity_id d.e) with
        | Some before when Ldb.is_journal before ->
            (match Ldb.value before d.a with
             | Some bv when bv <> d.v ->
                 raise
                   (Journal_protected_attr_updated
                      (d.a, Some bv, d.v,
                       Ldb.int_value before "block/journal-day"))
             | _ -> ())
        | _ -> ())
    report.tx_data

(* ---------- compute-extra-tx-data ---------- *)

let journal_title_updates (report : tx_report) =
  let changed, ids = List.fold_left (fun ((changed, ids) as acc) (d : datom) ->
    match d.a with
    | "logseq.property.journal/title-format" -> true, ids
    | "block/journal-day" when d.added -> changed, d.e :: ids
    | "logseq.property/deleted-at" when not d.added -> changed, d.e :: ids
    | _ -> acc) (false, []) report.tx_data in
  if changed && Ldb.journal_title_format report.db_before <> Ldb.journal_title_format report.db_after
  then Ldb.all_journal_title_updates report.db_after
  else if ids = [] then []
  else Ldb.journal_title_updates report.db_after (List.to_seq (List.sort_uniq Int.compare ids))

let imported_journal_title_updates (report : tx_report) : tx_op list =
  report.tx_data
  |> List.filter_map (fun (d : datom) ->
       if d.a = "block/journal-day" && d.added then Some d.e else None)
  |> List.sort_uniq Int.compare
  |> List.to_seq
  |> Ldb.journal_title_updates report.db_after

let compute_extra_tx_data (report : tx_report) : tx_op list =
  let db = report.db_after in
  let tx_meta = report.tx_meta in
  let revert_tx_data = revert_disallowed_changes report in
  let fix_page_tags_tx_data = fix_page_tags report in
  let fix_inline_page_tx_data = fix_inline_built_in_page_classes report in
  let toggle_page_and_block_tx_data =
    if fix_inline_page_tx_data = [] then
      toggle_page_and_block db report
    else []
  in
  let display_blocks_tx_data =
    add_missing_properties_to_typed_display_blocks db report.tx_data
      tx_meta
  in
  let ensure_query_tx_data =
    ensure_query_property_on_tag_additions report
  in
  let ensure_comments_tx_data =
    ensure_comments_blocks_property_on_tag_additions report
  in
  (* History restores the committed effects of commands and tag templates. *)
  let replay = flag tx_meta "undo?" || flag tx_meta "redo?" || rtc_tx_or_download_graph tx_meta in
  let commands_tx =
    if replay || flag tx_meta "db-sync/replayed-tx-data?"
       || outliner_op tx_meta = Some "rebase"
    then []
    else Commands.run_commands report.db_after report.tx_data
  in
  let before_template_tx_data =
    revert_tx_data @ toggle_page_and_block_tx_data
    @ display_blocks_tx_data @ ensure_query_tx_data
    @ ensure_comments_tx_data @ commands_tx
  in
  let template_result =
    if before_template_tx_data <> [] then
      Some (Db_tx.with_report ~tx_meta db before_template_tx_data)
    else None
  in
  let template_db =
    match template_result with
    | Some r -> r.db_after
    | None -> db
  in
  let insert_templates_tx =
    if replay || flag tx_meta "db-sync/replayed-tx-data?"
    then []
    else
      insert_tag_templates
        { report with
          db_after = template_db
        ; tx_data =
            (match template_result with
             | Some r -> report.tx_data @ r.tx_data
             | None -> report.tx_data) }
  in
  let created_by_tx =
    add_created_by_ref_hook report.db_before report.db_after
      report.tx_data tx_meta
  in
  before_template_tx_data @ insert_templates_tx @ created_by_tx
  @ fix_page_tags_tx_data @ fix_inline_page_tx_data @ journal_title_updates report

(* ---------- projected reference datoms ---------- *)

let projected_reference_content_datom (d : datom) : bool =
  d.a <> "block/tx-id" && d.a <> "block/updated-at"

let reference_attr_definition_attrs =
  [ "db/ident"; "db/valueType"; "block/tags"
  ; "logseq.property/public?" ]

(* cljs reference-attrs *)
let reference_attrs (db : db) : string list =
  let property_class_id =
    match entity db (Ident "logseq.class/Property") with
    | Some e -> Some e.id
    | None -> None
  in
  let private_property_ids =
    List.map (fun (d : datom) -> d.e)
      (List.of_seq
         (datoms db Avet ~a:"logseq.property/public?" ~v:(Bool false) ()))
  in
  let tag_datoms =
    match property_class_id with
    | Some pid ->
        List.of_seq (datoms db Avet ~a:"block/tags" ~v:(Ref pid) ())
    | None -> []
  in
  "block/refs"
  :: List.filter_map
       (fun (d : datom) ->
         let property_id = d.e in
         match
           Seq.uncons (datoms db Eavt ~e:property_id ~a:"db/ident" ())
         with
         | Some (ident_d, _) ->
             (match ident_d.v with
              | Keyword ident
                when not (List.mem property_id private_property_ids) ->
                  (match
                     Schema.schema_attr_by_name (schema db) ident
                   with
                   | Some sa when sa.value_type = Some RefType ->
                       Some ident
                   | _ -> None)
              | _ -> None)
         | None -> None)
       tag_datoms

(* cljs js/WeakMap keyed on db identity — a WeakMap entry dies with its
   db value. A bounded fifo approximates that here: only the most recent
   dbs stay cached so stale immutable dbs are not pinned forever. *)
let reference_attrs_cache_max = 8

let reference_attrs_cache : (db * string list) list ref = ref []

let cache_push (db : db) (attrs : string list) : unit =
  let rec take n l =
    match n, l with
    | 0, _ -> []
    | _, [] -> []
    | n, x :: tl -> x :: take (n - 1) tl
  in
  reference_attrs_cache :=
    (db, attrs) :: take (reference_attrs_cache_max - 1) !reference_attrs_cache

let reference_attrs_cached (db : db) : string list =
  match List.find_opt (fun (d, _) -> d == db) !reference_attrs_cache with
  | Some (_, attrs) -> attrs
  | None ->
    let attrs = reference_attrs db in
    cache_push db attrs;
    attrs

let reference_owner_ids_at (db : db) (attrs : string list)
    (target_id : entity_id) : entity_id list =
  let owner_ids = ref Db_reference.IdSet.empty in
  List.iter
    (fun attr ->
      Seq.iter
        (fun (d : datom) ->
          owner_ids := Db_reference.IdSet.add d.e !owner_ids)
        (datoms db Avet ~a:attr ~v:(Ref target_id) ()))
    attrs;
  Db_reference.IdSet.elements !owner_ids

let entity_exists (db : db) (eid : entity_id) : bool =
  Option.is_some (Seq.uncons (datoms db Eavt ~e:eid ()))

let entity_has_attr ?(ref_attr = false) (db : db) (eid : entity_id) (a : attr) : bool =
  datoms db Eavt ~e:eid ~a ()
  |> Seq.exists (fun (d : datom) ->
       match ref_attr, d.v with
       | true, Ref target -> entity_exists db target
       | true, Int64 target ->
           (match Datascript.Util.int64_to_int target with
            | Some target -> entity_exists db target
            | None -> false)
       | _ -> true)

let projected_reference_owner_ids (report : tx_report) : entity_id list =
  let db_before = report.db_before and db_after = report.db_after in
  let reference_attrs_changed =
    List.exists
      (fun (d : datom) -> List.mem d.a reference_attr_definition_attrs)
      report.tx_data
  in
  let target_ids =
    let seen = Hashtbl.create 32 in
    List.fold_left
      (fun acc (d : datom) ->
        if projected_reference_content_datom d && not (Hashtbl.mem seen d.e)
        then begin
          Hashtbl.add seen d.e ();
          if entity_exists db_before d.e then d.e :: acc else acc
        end else acc)
      [] report.tx_data
    |> List.sort_uniq compare
  in
  if target_ids = [] then begin
    (if not reference_attrs_changed then
       match List.find_opt (fun (d, _) -> d == db_before)
              !reference_attrs_cache with
       | Some (_, attrs) -> cache_push db_after attrs
       | None -> ());
    []
  end else begin
    let before_reference_attrs =
      match List.find_opt (fun (d, _) -> d == db_before)
             !reference_attrs_cache with
      | Some (_, a) -> a
      | None -> reference_attrs db_before
    in
    let after_reference_attrs =
      match List.find_opt (fun (d, _) -> d == db_after)
             !reference_attrs_cache with
      | Some (_, a) -> a
      | None ->
          if reference_attrs_changed then reference_attrs db_after
          else before_reference_attrs
    in
    cache_push db_after after_reference_attrs;
    cache_push db_before before_reference_attrs;
    List.sort_uniq compare
      (List.concat_map
         (fun target_id ->
           reference_owner_ids_at db_before before_reference_attrs
             target_id
           @ reference_owner_ids_at db_after after_reference_attrs
               target_id
           @ List.filter_map
               (fun db ->
                 if entity_has_attr ~ref_attr:true db target_id "block/closed-value-property"
                 then Some target_id
                 else None)
               [ db_before; db_after ])
         target_ids)
  end

let revision_owner_ids (report : tx_report) : entity_id list =
  let revision_datom (d : datom) : bool =
    if flag report.tx_meta "fix-db?" then d.a <> "block/tx-id"
    else projected_reference_content_datom d
  in
  List.sort_uniq compare
    (projected_reference_owner_ids report
     @ List.filter_map
         (fun (d : datom) -> if revision_datom d then Some d.e else None)
         report.tx_data)

(* ---------- reference/revision tail ---------- *)

let reference_revision_txs ?(current_refs = false) ?(rebuild_refs = true)
    (report : tx_report) =
  let tx_meta = report.tx_meta in
  let blocks =
    if rebuild_refs then fst (Ds_report.get_blocks_and_pages report) else []
  in
  let deleted_blocks =
    Outliner_pipeline.filter_deleted_blocks report.tx_data
  in
  let deleted_block_ids =
    List.fold_left
      (fun s (id, _) -> Db_reference.IdSet.add id s)
      Db_reference.IdSet.empty deleted_blocks
  in
  let surviving_blocks =
    List.filter
      (fun (b : entity) -> current_refs || not (Db_reference.IdSet.mem b.id deleted_block_ids))
      blocks
  in
  let block_refs =
    if rebuild_refs && Db_tx.pipeline_rebuilds_refs tx_meta && surviving_blocks <> []
    then
      let basis =
        if current_refs then { report with db_before = report.db_after }
        else report
      in
      rebuild_block_refs basis surviving_blocks
    else []
  in
  let revision_ids = revision_owner_ids report in
  let tx_id_data =
    let db_after = report.db_after in
    let tx_id = db_after.max_tx + 1 in
    List.filter_map
      (fun db_id ->
        if
          (current_refs || not (Db_reference.IdSet.mem db_id deleted_block_ids))
          && entity_has_attr db_after db_id "block/uuid"
        then
          Some
            (Block_map.to_tx_op db_after
               [ "db/id", Int64 (Int64.of_int db_id); "block/tx-id", Int64 (Int64.of_int tx_id) ])
        else None)
      revision_ids
  in
  block_refs @ tx_id_data

let inherit_reference_attrs (source : db) (target : db) =
  match List.find_opt (fun (db, _) -> db == source) !reference_attrs_cache with
  | Some (_, attrs) -> cache_push target attrs
  | None -> ()

let carry_reference_attrs (report : tx_report) =
  let seen = Hashtbl.create 8 in
  let property_definition_changed =
    List.exists
      (fun (d : datom) ->
        List.mem d.a reference_attr_definition_attrs
        &&
        (d.v = Keyword "logseq.class/Property"
         ||
         (if Hashtbl.mem seen d.e then false
          else begin
            Hashtbl.add seen d.e ();
            List.exists
              (fun db ->
                match entity db (Entity_id d.e) with
                | Some e -> Ldb.is_property e
                | None -> false)
              [ report.db_before; report.db_after ]
          end)))
      report.tx_data
  in
  if not property_definition_changed then
    inherit_reference_attrs report.db_before report.db_after

let preview_reference_report ~tx_meta (db : db) ops : tx_report =
  let report = Db_tx.with_report ~tx_meta db ops in
  (* Preserve the cache key of the immutable source snapshot. *)
  { report with db_before = db }

let finish_current_reference_tail (report : tx_report) =
  carry_reference_attrs report;
  match reference_revision_txs ~current_refs:true report with
  | [] -> report
  | ops ->
      let tail = preview_reference_report ~tx_meta:report.tx_meta report.db_after ops in
      carry_reference_attrs tail;
      { report with db_after = tail.db_after
      ; tx_data = report.tx_data @ tail.tx_data }

let normalize_current_refs (report : tx_report) =
  let current = report.db_after in
  let blocks, _ = Ds_report.get_blocks_and_pages report in
  (* Only the refs delta compares current state; batch history stays intact. *)
  let basis = { report with db_before = current } in
  match rebuild_block_refs basis blocks with
  | [] -> { basis with tx_data = []; tempids = [] }
  | ops ->
      preview_reference_report ~tx_meta:report.tx_meta current ops
      |> finish_current_reference_tail

let cleanup_reference_tail (db : db) tx_meta ops =
  match Db_tx.prepare_tx_ops db tx_meta ops with
  | [] -> invalid_arg "Orphan cleanup requires a nonempty prepared transaction"
  | prepared ->
      preview_reference_report ~tx_meta db prepared |> finish_current_reference_tail

(* ---------- transact-pipeline ---------- *)

let transact_pipeline (tx_report : tx_report) : tx_report =
  let tx_meta = tx_report.tx_meta in
  let replayed_tx_data = Db_tx.tx_meta_flag tx_meta "db-sync/replayed-tx-data?" in
  let derive_extra_data =
    Db_tx.pipeline_derives_extra_data tx_meta && not replayed_tx_data
  in
  if derive_extra_data && not (rtc_tx_or_download_graph tx_meta) then
    ensure_journal_page_protected_attrs_not_updated tx_report;
  let extra_tx_data =
    if derive_extra_data then compute_extra_tx_data tx_report
    else if Db_tx.tx_meta_flag tx_meta "logseq.db.sqlite.export/imported-data?"
            && not (rtc_tx_or_download_graph tx_meta) then
      (* cljs sqlite-build/build-blocks-tx has a db-aware arity which
         appends these journal title repairs before the import is
         transacted. LUI keeps journal creation rewrites in the worker
         pipeline, so apply the same created-journal repair
         here even though other derived data stays disabled for imports. *)
      imported_journal_title_updates tx_report
    else []
  in
  let tx_report' =
    if extra_tx_data <> [] then
      let result =
        Db_tx.with_report ~tx_meta tx_report.db_after extra_tx_data
      in
      { tx_report with
        tx_data = tx_report.tx_data @ result.tx_data
      ; db_after = result.db_after }
    else tx_report
  in
  (* Replayed normalized tx-data already carries the original pipeline's
     derived datoms. Only local tx-id stamps are omitted from sync payloads,
     so restamp revisions without recomputing refs. *)
  let block_refs_tx_id_data =
    reference_revision_txs ~rebuild_refs:(not replayed_tx_data) tx_report'
  in
  let replace_tx_report =
    if block_refs_tx_id_data <> [] then
      Some
        (Db_tx.with_report ~tx_meta tx_report'.db_after
           block_refs_tx_id_data)
    else None
  in
  let tx_report'' =
    match replace_tx_report with
    | Some r -> r
    | None -> tx_report'
  in
  (* cljs moves the reference-attrs cache entry across db objects *)
  (match List.find_opt (fun (d, _) -> d == tx_report'.db_after)
           !reference_attrs_cache with
   | Some (_, attrs) ->
       reference_attrs_cache :=
         (tx_report''.db_after, attrs) :: !reference_attrs_cache
   | None -> ());
  let full_tx_data =
    tx_report'.tx_data
    @ (match replace_tx_report with
       | Some r -> r.tx_data
       | None -> [])
  in
  let tx_meta =
    if Ldb.journal_title_format tx_report.db_before
       <> Ldb.journal_title_format tx_report''.db_after
    then
      (* cljs marks format-change transactions non-undoable. Undoing the
         format alone would leave stored journal titles generated by the
         pipeline inconsistent with the reverted formatter. *)
      ("gen-undo-ops?", Bool false) :: List.remove_assoc "gen-undo-ops?" tx_meta
    else tx_meta
  in
  { tx_report'' with
    tx_data = full_tx_data
  ; tx_meta
  ; db_before = tx_report.db_before
  }

(* ---------- invoke-hooks (db_listener's post-commit surface) ---------- *)

(* cljs {:tx-report :affected-keys :deleted-block-uuids :deleted-assets
   :pages :blocks} — deleted_block_uuids holds uuid strings,
   deleted_assets the cljs {:block/uuid :ext} maps as wire. *)
type invoke_hooks_result =
  { hooks_tx_report : tx_report
  ; hooks_affected_keys : Wire.t list
  ; hooks_deleted_block_uuids : string list
  ; hooks_deleted_assets : Wire.t list
  ; hooks_pages : entity list
  ; hooks_blocks : entity list }

(* cljs pipeline/invoke-hooks-default — console.error + rethrow *)
let invoke_hooks (_conn : conn) (tx_report : tx_report)
    : invoke_hooks_result =
  try
    let blocks, pages = Ds_report.get_blocks_and_pages tx_report in
    let deleted_blocks =
      Outliner_pipeline.filter_deleted_blocks tx_report.tx_data
    in
    let deleted_block_uuids =
      List.map snd deleted_blocks |> Sync_state.distinct_by Fun.id
    in
    let deleted_block_ids =
      List.map fst deleted_blocks |> Sync_state.distinct_by Fun.id
    in
    (* cljs (swap! *deleted-block-uuid->db-id merge ...) *)
    List.iter
      (fun (db_id, uuid) ->
         Hashtbl.replace (Worker_state.deleted_block_uuid_to_db_id ())
           uuid db_id)
      deleted_blocks;
    let deleted_assets =
      List.filter_map
        (fun id ->
           match entity tx_report.db_before (Entity_id id) with
           | Some e when Ldb.asset e ->
               Some
                 (Wire.Map
                    [ ( Wire.Keyword "block/uuid"
                      , (match Ldb.value e "block/uuid" with
                         | Some v -> Ds_wire.transit_of_value v
                         | None -> Wire.Nil) )
                    ; ( Wire.Keyword "ext"
                      , (match Ldb.value e "logseq.property.asset/type" with
                         | Some v -> Ds_wire.transit_of_value v
                         | None -> Wire.Nil) ) ])
           | _ -> None)
        deleted_block_ids
    in
    let affected_keys = Render_affected_keys.affected_keys tx_report in
    { hooks_tx_report = tx_report
    ; hooks_affected_keys = affected_keys
    ; hooks_deleted_block_uuids = deleted_block_uuids
    ; hooks_deleted_assets = deleted_assets
    ; hooks_pages = pages
    ; hooks_blocks = blocks }
  with e ->
    Worker_log.error "worker-pipeline/invoke-hooks-failed"
      [ ("error", Printexc.to_string e) ];
    raise e

(* ---------- wiring ---------- *)

let init () =
  Db_tx.transact_pipeline_fn := Some transact_pipeline

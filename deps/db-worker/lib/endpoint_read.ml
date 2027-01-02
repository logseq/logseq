(* Read-side endpoints (handler/page.cljs + handler/graph.cljs).
   Args are positional transit values; results are pure wire values —
   no async effects needed for these reads. *)

open Datascript


let repo_arg args =
  match List.nth_opt args 0 with
  | Some (Wire.String repo) -> repo
  (* cljs nil is a valid repo key — "" stands in for it *)
  | Some Wire.Nil | None -> ""
  | _ -> "" (* cljs: conn lookup misses on any non-string arg *)

let arg args i = List.nth_opt args i

let with_conn args f =
  let repo = repo_arg args in
  match Worker_state.datascript_conn repo with
  | None -> Db_worker_effect.pure Wire.nil
  | Some conn -> f (Datascript.db conn)

(* entity->plain-map = entity-forward-map + with-explicit-ref-fields-recursive *)
let plain_map_wire ?plain_cache db (e : entity) : Wire.t =
  let value_to_plain =
    Option.map
      (fun cache -> Plain_value.attribute_value_to_plain_cached ~cache db)
      plain_cache
  in
  Plain_value.with_explicit_ref_fields_recursive
    (Plain_value.entity_forward_map ?value_to_plain db e)

(* Carry tag identity and icons with the route so a page can render from one snapshot. *)
let tags_wire (page : entity) : Wire.t =
  Wire.List
    (List.map
       (fun (t : entity) ->
         Wire.Map
           [ Wire.keyword "db/id", Wire.Int t.id
           ; Wire.keyword "block/uuid", Ds_wire.transit_of_value
               (Option.value (Ldb.value t "block/uuid") ~default:Nil)
           ; Wire.keyword "icon", Ds_wire.transit_of_value
               (Option.value (Ldb.value t "logseq.property/icon") ~default:Nil)
           ; Wire.keyword "logseq.property.class/hide-from-node",
             Wire.Bool (Ldb.truthy (Ldb.value t "logseq.property.class/hide-from-node"))
           ; ( Wire.keyword "ident",
               match Ldb.ident_of t with
               | Some i -> Wire.String i
               | None -> Wire.nil )
           ; ( Wire.keyword "title",
               Ds_wire.transit_of_value
                 (Option.value (Ldb.value t "block/title") ~default:Nil) )
           ])
       (Ldb.ref_ents page "block/tags"))

(* handler/page.cljs page-entity->summary *)
let page_summary db (page : entity) : Wire.t =
  let field k v =
    match v with
    | Some v -> [ (Wire.keyword k, Ds_wire.transit_of_value v) ]
    | None -> []
  in
  Wire.Map
    (field "db/id" (Some (Int64 (Int64.of_int page.id)))
     @ field "block/uuid" (Ldb.value page "block/uuid")
     @ field "block/title" (Ldb.value page "block/title")
     @ field "block/raw-title" (Ldb.raw_title db page)
     @ field "block/name" (Ldb.value page "block/name")
     @ field "block/journal-day" (Ldb.value page "block/journal-day")
     @ field "icon" (Ldb.value page "logseq.property/icon")
     @ [ (Wire.keyword "tags", tags_wire page) ])

(* :thread-api/get-journal-page-by-day [repo journal-day] *)
let get_journal_page_by_day args =
  with_conn args (fun db ->
      let day = Option.bind (arg args 1) Wire.as_int in
      Db_worker_effect.pure
        (match day with
         | Some day ->
             (match Ldb.get_journal_page_by_day db day with
              | Some e -> page_summary db e
              | None -> Wire.nil)
         | None -> Wire.nil))

(* A sequential request can seek directly to the previous page boundary.
   Keep only scalar keys so an old database or lazy scan cannot stay alive. *)
let journal_cursor = ref None

(* :thread-api/get-latest-journals [repo n ?offset] *)
let get_latest_journals args =
  with_conn args (fun db ->
      let n = Option.value (Option.bind (arg args 1) Wire.as_int) ~default:0 in
      let offset =
        Option.value (Option.bind (arg args 2) Wire.as_int) ~default:0
      in
      let today = Ldb.journal_today () in
      let pages =
        match !journal_cursor with
        | Some (uid, date, next, after)
          when uid = db.db_uid && date = today && next = offset ->
            Ldb.get_latest_journals ~today ~after db
        | _ -> Ldb.get_latest_journals ~today db |> Seq.drop offset
      in
      let js = pages |> Seq.take n |> List.of_seq in
      journal_cursor :=
        (match List.rev js with
         | last :: _ ->
             Option.map (fun day -> db.db_uid, today, offset + List.length js, (day, last.id))
               (Ldb.int64_value last "block/journal-day")
         | [] -> None);
      Db_worker_effect.pure
        (Wire.Array (List.map (page_summary db) js)))

(* :thread-api/page-exists? [repo page-name tags] *)
let page_exists args =
  with_conn args (fun db ->
      let name = Option.bind (arg args 1) Wire.as_string in
      let tags =
        (* cljs (if (coll? tags) (set tags) #{tags}) — entries are kept
           verbatim; non-keywords can never match a :db/ident so they
           map to "" here. *)
        match arg args 2 with
        | Some t ->
            let entries =
              match t with
              | Wire.Array xs | Wire.List xs | Wire.Set xs -> xs
              | single -> [ single ]
            in
            List.map
              (fun w -> Option.value (Wire.as_keyword w) ~default:"")
              entries
        | None -> []
      in
      Db_worker_effect.pure
        (Wire.Bool
           (match name with
            | Some name -> Ldb.page_exists db name tags
            | None -> false)))

(* :thread-api/get-case-page [repo page-name-or-uuid] *)
let get_case_page args =
  with_conn args (fun db ->
      let ref_v = Option.map Ds_wire.value_of_transit (arg args 1) in
      Db_worker_effect.pure
        (match Option.bind ref_v (Ldb.get_case_page db) with
         | Some e -> Ds_wire.entity_map_wire e
         | None -> Wire.nil))

(* :thread-api/get-tags-by-name [repo name] *)
let get_tags_by_name args =
  with_conn args (fun db ->
      let name = Option.bind (arg args 1) Wire.as_string in
      Db_worker_effect.pure
        (match name with
         | None -> Wire.Array []
         | Some name ->
             Ldb.pages_by_name db name
             |> List.filter_map (fun (d : datom) -> Ldb.ent_of_id db d.e)
             |> List.filter Ldb.is_class
             |> fun es -> Wire.Array (List.map Ds_wire.entity_map_wire es)))

(* :thread-api/get-block-parent [repo block-uuid] *)
let get_block_parent args =
  with_conn args (fun db ->
      let uuid = Option.bind (arg args 1) Wire.as_uuid in
      Db_worker_effect.pure
        (match uuid with
         | None -> Wire.nil
         | Some uuid ->
             (match
                entity db (Lookup_ref ("block/uuid", Uuid uuid))
              with
              | Some block ->
                  (match Ldb.ref_ent block "block/parent" with
                   | Some p -> Ds_wire.entity_map_wire p
                   | None -> Wire.nil)
              | None -> Wire.nil)))

(* handler/page.cljs block-ref-entity *)
let block_ref_entity db (t : Wire.t) : entity option =
  match t with
  | Wire.Uuid u -> entity db (Lookup_ref ("block/uuid", Uuid u))
  | Wire.String s when Ldb.is_uuid_string s ->
      entity db (Lookup_ref ("block/uuid", Uuid s))
  | t -> entity db (Ds_wire.entity_ref_of_transit t)

(* :thread-api/get-block-page-info [repo block-ref] *)
let get_block_page_info args =
  with_conn args (fun db ->
      Db_worker_effect.pure
        (match Option.bind (arg args 1) (block_ref_entity db) with
         | Some block ->
             (match Ldb.ref_ent block "block/page" with
              | Some page ->
                  let f k v =
                    match v with
                    | Some v -> [ (Wire.keyword k, Ds_wire.transit_of_value v) ]
                    | None -> []
                  in
                  Wire.Map
                    (f "db/id" (Some (Int64 (Int64.of_int page.id)))
                     @ f "block/uuid" (Ldb.value page "block/uuid")
                     @ f "block/title" (Ldb.value page "block/title")
                     @ f "block/name" (Ldb.value page "block/name"))
              | None -> Wire.nil)
         | None -> Wire.nil))

(* :thread-api/get-block-immediate-children [repo block-uuid] *)
let get_block_immediate_children args =
  with_conn args (fun db ->
      let uuid = Option.bind (arg args 1) Wire.as_uuid in
      Db_worker_effect.pure
        (match uuid with
         | Some uuid ->
             (match
                entity db (Lookup_ref ("block/uuid", Uuid uuid))
              with
              | Some parent ->
                  let child_wire child =
                    let wire = Ds_wire.entity_map_wire child in
                    match Plain_value.order_list_type child with
                    | Some label -> Cljs_map.assoc wire "block.temp/order-list-type" (Wire.String label)
                    | None -> wire in
                  Wire.Array (List.map child_wire (Ldb.get_children parent))
              | None -> Wire.Array [])
         | None -> Wire.Array []))

(* :thread-api/get-block-sibling [repo block-id direction] *)
let get_block_sibling args =
  with_conn args (fun db ->
      let block =
        Option.bind (arg args 1) (fun t ->
            try entity db (Ds_wire.entity_ref_of_transit t)
            with Invalid_argument _ -> None)
      in
      let direction = Option.bind (arg args 2) Wire.as_keyword in
      Db_worker_effect.pure
        (match block, direction with
         | Some block, Some dir ->
             let sibling =
               match dir with
               | "left" -> Ldb.get_left_sibling block
               | "right" -> Ldb.get_right_sibling block
               | "last-child" ->
                   Option.bind
                     (Ldb.get_block_last_direct_child_id db block.id)
                     (Ldb.ent_of_id db)
               | _ -> None
             in
             (match sibling with
              | Some s -> plain_map_wire db s
              | None -> Wire.nil)
         | _ -> Wire.nil))

(* :thread-api/get-route-title [repo route-name] *)
let get_route_title args =
  with_conn args (fun db ->
      let route = Option.bind (arg args 1) Wire.as_string in
      Db_worker_effect.pure
        (match route with
         | None -> Wire.nil
         | Some route ->
             (match Ldb.get_page db (String route) with
              | Some page when Ldb.is_page page ->
                  let t =
                    match Ldb.value page "block/title" with
                    | Some v -> Ds_wire.transit_of_value v
                    | None -> Wire.Nil
                  in
                  Wire.Map [ (Wire.keyword "page-title", t) ]
              | _ ->
                  if Ldb.is_uuid_string route then
                    match
                      entity db (Lookup_ref ("block/uuid", Uuid route))
                    with
                    | Some block ->
                        let t =
                          match Ldb.value block "block/title" with
                          | Some v -> Ds_wire.transit_of_value v
                          | None -> Wire.Nil
                        in
                        Wire.Map [ (Wire.keyword "block-title", t) ]
                    | None -> Wire.nil
                  else
                    Wire.nil)))

(* :thread-api/get-file-content [repo path] *)
let get_file_content args =
  with_conn args (fun db ->
      let path = Option.bind (arg args 1) Wire.as_string in
      Db_worker_effect.pure
        (match path with
         | Some path ->
             (match
                entity db (Lookup_ref ("file/path", String path))
              with
              | Some e ->
                  (match Ldb.value e "file/content" with
                   | Some v -> Ds_wire.transit_of_value v
                   | None -> Wire.nil)
              | None -> Wire.nil)
         | None -> Wire.nil))

(* :thread-api/get-key-value [repo key] *)
let get_key_value args =
  with_conn args (fun db ->
      let key = Option.bind (arg args 1) Wire.as_keyword in
      Db_worker_effect.pure
        (match Option.bind key (Ldb.get_key_value db) with
         | Some v -> Ds_wire.transit_of_value v
         | None -> Wire.nil))

(* :thread-api/get-rtc-graph-uuid [repo] *)
let get_rtc_graph_uuid args =
  with_conn args (fun db ->
      Db_worker_effect.pure
        (match Ldb.get_graph_rtc_uuid db with
         | Some v -> Ds_wire.transit_of_value v
         | None when Ldb.get_key_value db "logseq.kv/graph-remote?" = Some (Bool true) ->
             (match Sync_client_op.get_graph_uuid (repo_arg args) with
              | Some id -> Wire.Uuid id
              | None -> Wire.nil)
         | None -> Wire.nil))

(* :thread-api/get-graph-uuid [repo] *)
let get_graph_uuid args =
  with_conn args (fun db ->
      Db_worker_effect.pure
        (match Ldb.get_graph_rtc_uuid db, Ldb.get_graph_local_uuid db with
         | Some v, _ | None, Some v -> Ds_wire.transit_of_value v
         | None, None -> Wire.nil))

let page_title_identity (page : entity) : Wire.t =
  let fields =
    List.filter_map
      (fun attr ->
        Option.map (fun v -> Wire.keyword attr, Ds_wire.transit_of_value v)
          (Ldb.value page attr))
      [ "db/ident"; "block/uuid"; "block/title"; "block/name"
      ; "logseq.property/built-in?"; "logseq.property/deleted-at"
      ; "logseq.property/hide?" ]
  in
  Wire.Map ((Wire.keyword "db/id", Wire.Int page.id) :: fields)

let page_title_metadata (page : entity) : Wire.t =
  let with_tags page =
    Cljs_map.assoc (page_title_identity page) "block/tags"
      (Wire.Array (List.map page_title_identity (Ldb.ref_ents page "block/tags")))
  in
  let metadata =
    Cljs_map.assoc (with_tags page) "page?" (Wire.Bool (Ldb.is_page page))
  in
  let metadata =
    match Ldb.ref_ent page "block/parent" with
    | Some parent -> Cljs_map.assoc metadata "block/parent" (with_tags parent)
    | None -> metadata
  in
  List.fold_left
    (fun metadata attr ->
      match Ldb.ref_ents page attr with
      | [] -> metadata
      | aliases ->
          Cljs_map.assoc metadata attr (Wire.Array (List.map with_tags aliases)))
    metadata [ "block/alias"; "block/_alias" ]

(* :thread-api/get-all-page-titles [repo ?{:include-metadata? true}]
   The default remains the sorted title array (including nil titles).
   Opt-in rows add page identity, tags, a direct parent and alias metadata;
   parent/tag/alias fields are maps, not bare ids. Both modes sort by title. *)
let get_all_page_titles args =
  with_conn args (fun db ->
      let include_metadata =
        match Option.bind (arg args 1) (fun opts -> Cljs_map.get opts "include-metadata?") with
        | Some (Wire.Bool true) -> true
        | _ -> false
      in
      let pages =
        Ldb.get_all_pages db
        |> List.map (fun e ->
               let title =
                 match Ldb.value e "block/title" with
                 | Some v -> Ds_wire.transit_of_value v
                 | None -> Wire.Nil
               in
               title, e)
        |> List.stable_sort (fun (a, _) (b, _) ->
               match a, b with
               | Wire.String x, Wire.String y -> String.compare x y
               | Wire.Nil, Wire.Nil -> 0
               | Wire.Nil, _ -> -1
               | _, Wire.Nil -> 1
               | _, _ -> 0)
      in
      Db_worker_effect.pure
        (Wire.Array
           (List.map
              (fun (title, page) ->
                if include_metadata then page_title_metadata page else title)
              pages)))

(* handler/graph.cljs favorite-page *)
let favorites_page_name = "$$$favorites"

let favorite_page db = Ldb.get_page db (String favorites_page_name)

(* Plain entity titles already resolve page references. Navigation also
   needs readable block references, while routes and SDK users retain
   the source title and its UUIDs. *)
let with_navigation_title page key wire =
  match Wire.get key wire with
  | Some (Wire.String title) when Db_content.title_has_id_ref (Some title) ->
      (match Db_content.recur_replace_uuid_in_block_title page with
       | Some label when label <> title ->
           Cljs_map.assoc wire "navigation-title" (Wire.String label)
       | _ -> wire)
  | _ -> wire

let navigation_page ?plain_cache db page =
  with_navigation_title page "block/title" (plain_map_wire ?plain_cache db page)

(* :thread-api/get-favorite-pages [repo] *)
let get_favorite_pages args =
  with_conn args (fun db ->
      Db_worker_effect.pure
        (match favorite_page db with
         | None -> Wire.Array []
         | Some fav ->
             Ldb.sort_by_order (Ldb.ref_ents fav "block/_parent")
             |> List.filter_map (fun block -> Ldb.ref_ent block "block/link")
             |> Delete_blocks.distinct_entities
             |> List.filter (fun e -> not (Ldb.recycled e))
             |> fun es ->
             let plain_cache = Plain_value.new_plain_ref_cache () in
             Wire.Array (List.map (navigation_page ~plain_cache db) es)))

(* :thread-api/favorited-page? [repo page-block-uuid] *)
let favorited_page args =
  with_conn args (fun db ->
      let uuid = Option.bind (arg args 1) Wire.as_uuid in
      Db_worker_effect.pure
        (Wire.Bool
           (match uuid with
            | Some uuid ->
                (match
                   entity db (Lookup_ref ("block/uuid", Uuid uuid)),
                   favorite_page db
                 with
                 | Some target, Some fav ->
                     List.of_seq
                       (datoms db Avet ~a:"block/page" ~v:(Ref fav.id) ())
                     |> List.exists (fun (d : datom) ->
                            match Ldb.ent_of_id db d.e with
                            | Some block ->
                                List.mem target.id (Ldb.ref_ids block "block/link")
                            | None -> false)
                 | _ -> false)
            | None -> false)))

(* :thread-api/get-recent-pages [repo page-ids] *)
let get_recent_pages args =
  with_conn args (fun db ->
      let ids =
        match arg args 1 with
        | Some t ->
            List.filter_map
              (fun t ->
                 try Some (Ds_wire.entity_ref_of_transit t)
                 with Invalid_argument _ -> None)
              (Wire.as_seq t)
        | None -> []
      in
      let seen = Hashtbl.create 31 in
      let plain_cache = Plain_value.new_plain_ref_cache () in
      Db_worker_effect.pure
        (Wire.Array
           (ids
            |> List.filter (fun r ->
                   if Hashtbl.mem seen r then false
                   else (Hashtbl.replace seen r (); true))
            |> List.filteri (fun i _ -> i < 20)
            |> List.filter_map (fun r -> entity db r)
            |> List.filter Ldb.is_page
            |> List.filter (fun e -> not (Ldb.hidden e))
            |> List.filter (fun e ->
                   not
                     ((Ldb.is_property e
                       && Ldb.value e "logseq.property/hide?" = Some (Bool true))
                      ||
                      match Ldb.raw_title db e with
                      | Some (String s) -> Unicode.trim s = ""
                      | _ -> true))
            |> List.map (navigation_page ~plain_cache db))))

(* :thread-api/get-block-source [repo id] — :db/id of first
   :block/_alias of the entity. *)
let get_block_source args =
  with_conn args (fun db ->
      (* cljs (d/entity @conn id) throws on unparsable refs *)
      let r =
        Ds_wire.entity_ref_of_transit
          (Option.value (arg args 1) ~default:Wire.Nil)
      in
      Db_worker_effect.pure
        (match entity db r with
         | Some e ->
             (match Ldb.ref_ents e "block/_alias" with
              | src :: _ -> Wire.Int src.id
              | [] -> Wire.nil)
         | None -> Wire.nil))

(* :thread-api/get-block-parents [repo id depth] — parents
   farthest-first, each as entity map + explicit :db/id/:block/title. *)
let get_block_parents args =
  with_conn args (fun db ->
      let depth =
        Option.value (Option.bind (arg args 2) Wire.as_int) ~default:3
      in
      let r =
        Ds_wire.entity_ref_of_transit
          (Option.value (arg args 1) ~default:Wire.Nil)
      in
      Db_worker_effect.pure
        (match entity db r with
         | Some e ->
             (match Ldb.value e "block/uuid" with
              | Some (Uuid u) ->
                       Wire.List
                         (List.map
                            (fun (p : entity) ->
                              let m =
                                match Ds_wire.entity_map_wire p with
                                | Wire.Map kvs -> kvs
                                | w -> [ (Wire.nil, w) ]
                              in
                              let m =
                                ( Wire.keyword "db/id",
                                  Wire.Int p.id )
                                :: ( Wire.keyword "block/title",
                                     Ds_wire.transit_of_value
                                       (Option.value
                                          (Ldb.value p "block/title")
                                          ~default:Nil) )
                                :: List.filter
                                     (fun (k, _) ->
                                       not
                                         (Wire.key_matches "db/id" k
                                          || Wire.key_matches
                                               "block/title" k))
                                     m
                              in
                              Wire.Map m)
                            (Ldb.get_block_parents db ~depth u))
              | _ -> Wire.List [])
         | None -> Wire.List []))

(* :thread-api/get-alias-source-page [repo page-id] — entity->map of
   the first :block/_alias entity. *)
let get_alias_source_page args =
  with_conn args (fun db ->
      Db_worker_effect.pure
        (match Option.bind (arg args 1) Wire.as_int with
         | Some page_id ->
             (match Ldb.get_alias_source_page db page_id with
              | Some src -> Ds_wire.entity_map_wire src
              | None -> Wire.nil)
         | None -> Wire.nil))

(* :thread-api/get-bidirectional-properties [repo {:keys [target-id]}] *)
let get_bidirectional_properties args =
  with_conn args (fun db ->
      let target_id =
        Option.bind (arg args 1) (fun t ->
            Option.bind (Wire.get "target-id" t) Wire.as_int)
      in
      Db_worker_effect.pure
        (match target_id with
         | Some target_id ->
             Wire.List
               (List.map
                  (fun (g : Ldb.bidirectional_group) ->
                    Wire.Map
                      [ ( Wire.keyword "title", Wire.String g.title )
                      ; ( Wire.keyword "class", Ds_wire.entity_map_wire g.class_ )
                      ; ( Wire.keyword "entities",
                          Wire.List
                            (List.map
                               (fun (e : entity) ->
                                 Wire.Tagged
                                   ( "datascript/Entity",
                                     Ds_wire.entity_map_wire e ))
                               g.entities) )
                      ])
                  (Ldb.get_bidirectional_properties db target_id))
         | None -> Wire.nil))

(* :thread-api/get-page-route-info [repo page-id-name-or-uuid] *)
let get_page_route_info args =
  with_conn args (fun db ->
      let ref_v = Option.map Ds_wire.value_of_transit (arg args 1) in
      Db_worker_effect.pure
        (match ref_v with
         | Some v ->
             (match Ldb.get_page db v with
              | None -> Wire.nil
              | Some page ->
                  let blank_title =
                    match Ldb.string_value page "block/title" with
                    | Some title -> Unicode.trim title = ""
                    | None -> true
                  in
                  let parent = Ldb.ref_ent page "block/page" in
                  let base =
                    [ ( Wire.keyword "page-id", Wire.Int page.id )
                    ; ( Wire.keyword "page-uuid",
                        Ds_wire.transit_of_value
                          (Option.value (Ldb.value page "block/uuid") ~default:Nil) )
                    ; (* journals: raw-title follows title-format; plain
                         pages fall back to block/title inside raw_title *)
                      ( Wire.keyword "page-title",
                        Ds_wire.transit_of_value
                          (Option.value
                             (match Ldb.raw_title db page with
                              | Some _ as t -> t
                              | None -> Ldb.value page "block/title")
                             ~default:Nil) )
                    ; ( Wire.keyword "block-page-uuid",
                        Ds_wire.transit_of_value
                          (Option.value (Option.bind parent (fun p -> Ldb.value p "block/uuid"))
                             ~default:Nil) )
                    ; ( Wire.keyword "route/eligible-for-recent?",
                        Wire.Bool
                          (Ldb.is_page page && not (Ldb.hidden page) && not blank_title) )
                    ; ( Wire.keyword "hidden?", Wire.Bool (Ldb.hidden page) )
                    ; ( Wire.keyword "internal?",
                        Wire.Bool (Ldb.internal_page page) )
                    ; ( Wire.keyword "tag?", Wire.Bool (Ldb.is_class page) )
                    ; ( Wire.keyword "property?", Wire.Bool (Ldb.is_property page) )
                    ; ( Wire.keyword "built-in?", Wire.Bool (Ldb.built_in page) )
                    ; ( Wire.keyword "private-built-in?",
                        Wire.Bool
                          (Ldb.built_in page && Ldb.private_built_in_page page) )
                    ; (* objects.cljs: class-objects shows "new object" unless
                         the class ident is private (Asset exempt) *)
                      ( Wire.keyword "add-object?",
                        Wire.Bool
                          (match Ldb.ident_of page with
                           | Some "logseq.class/Asset" -> true
                           | Some ident ->
                               not (List.mem ident Db_class.private_tags)
                           | None -> false) )
                    ; ( Wire.keyword "journal-day",
                        Ds_wire.transit_of_value
                          (Option.value
                             (Ldb.value page "block/journal-day")
                             ~default:Nil) )
                    ; ( Wire.keyword "icon",
                        Ds_wire.transit_of_value
                          (Option.value
                             (Ldb.value page "logseq.property/icon")
                             ~default:Nil) )
                    ; ( Wire.keyword "tags", tags_wire page )
                    ; ( Wire.keyword "long-form?",
                        Wire.Bool
                          (Ldb.value page "logseq.property/long-form?"
                           = Some (Bool true)) )
                    ; (* cljs page.cljs ldb/recycled? — soft-delete shell *)
                      ( Wire.keyword "recycled?",
                        Wire.Bool (Ldb.recycled page) )
                    ; ( Wire.keyword "can-restore?",
                        Wire.Bool (Outliner_recycle.can_restore_page page) )
                    ]
                  in
                  let base =
                    match Ldb.value page "logseq.property.pdf/hl-value" with
                    | None -> base
                    | Some _ ->
                        let selector =
                          "[:block/uuid :db/id :logseq.property/ls-type \
                           :logseq.property.pdf/hl-value {:logseq.property/asset [:db/id]} \
                           {:block/tags [:db/ident]}]"
                        in
                        let annotation =
                          Ds_timed.pull_string ~caller:__FUNCTION__ db selector (Entity_id page.id)
                          |> Option.get |> Ds_wire.transit_of_pulled
                        in
                        (Wire.keyword "route/pdf-annotation", annotation) :: base
                  in
                  let base =
                    if Option.is_some (Ldb.value page "logseq.property/heading")
                    then begin
                      let page_name =
                        Option.bind parent (fun p -> Ldb.value p "block/name")
                      in
                      let route_name =
                        match Ldb.string_value page "block/title" with
                        | Some t -> Db_content.heading_content_to_route_name t
                        | None -> None
                      in
                      base
                      @ [ ( Wire.keyword "block-page-name",
                            Ds_wire.transit_of_value
                              (Option.value page_name ~default:Nil) )
                        ; ( Wire.keyword "block-route-name",
                            match route_name with
                            | Some s -> Wire.String s
                            | None -> Wire.nil )
                        ]
                    end
                    else base
                  in
                  let base =
                    match Ldb.get_alias_source_page db page.id with
                    | Some src ->
                        base
                        @ [ ( Wire.keyword "alias-source-id", Wire.Int src.id )
                          ; ( Wire.keyword "alias-source-uuid",
                              Ds_wire.transit_of_value
                                (Option.value
                                   (Ldb.value src "block/uuid")
                                   ~default:Nil) )
                          ]
                    | None -> base
                  in
                  with_navigation_title page "page-title" (Wire.Map base))
         | None -> Wire.nil))

(* :thread-api/get-block-by-page-name-and-block-route-name
   [repo page-id-name-or-uuid route-name] — {:block/uuid} only. *)
let get_block_by_page_name_and_block_route_name args =
  with_conn args (fun db ->
      let ref_v = Option.map Ds_wire.value_of_transit (arg args 1) in
      let route_name = Option.bind (arg args 2) Wire.as_string in
      Db_worker_effect.pure
        (match ref_v, route_name with
         | Some v, Some route_name ->
             (match Db_content.block_route_resolution db v route_name with
              | Some { Db_content.block = Some b; _ } ->
                  Wire.Map
                    [ ( Wire.keyword "block/uuid",
                        Ds_wire.transit_of_value
                          (Option.value (Ldb.value b "block/uuid") ~default:Nil) )
                    ]
              | _ -> Wire.nil)
         | _ -> Wire.nil))

let register_get_block_by_page_name_and_block_route_name () =
  Read_query.register "thread-api/get-block-by-page-name-and-block-route-name"
    get_block_by_page_name_and_block_route_name

(* :thread-api/get-block-refs — [:db/id? eid] → plain ref block maps *)
let get_block_refs args =
  with_conn args (fun db ->
      let eid = Option.bind (arg args 1) Wire.as_int in
      Db_worker_effect.pure
        (match eid with
         | Some eid ->
             let res = Db_reference.get_linked_references db eid in
             let plain_cache = Plain_value.new_plain_ref_cache () in
             Wire.List
               (List.filter_map
                  (fun (b : entity) ->
                    Some (plain_map_wire ~plain_cache db b))
                  res.Db_reference.ref_blocks)
         | None -> Wire.nil))

(* :thread-api/get-unlinked-references — [:db/id? eid] → plain block maps
   of unlinked mentions (title contains page title, not in :block/refs) *)
let get_unlinked_references args =
  with_conn args (fun db ->
      let eid = Option.bind (arg args 1) Wire.as_int in
      Db_worker_effect.pure
        (match eid with
         | Some eid ->
             let plain_cache = Plain_value.new_plain_ref_cache () in
             Wire.List
               (List.map (plain_map_wire ~plain_cache db)
                  (Db_view.get_unlinked_references db eid))
         | None -> Wire.nil))

let register_get_unlinked_references () =
  Read_query.register "thread-api/get-unlinked-references"
    get_unlinked_references

(* :thread-api/get-unlinked-refs — [:db/id? eid] → plain maps for blocks
   whose title text-mentions the page but doesn't ref it *)
let get_unlinked_refs args =
  with_conn args (fun db ->
      let eid = Option.bind (arg args 1) Wire.as_int in
      Db_worker_effect.pure
        (match eid with
         | Some eid ->
             let plain_cache = Plain_value.new_plain_ref_cache () in
             Wire.List
               (List.map (plain_map_wire ~plain_cache db)
                  (Db_view.get_unlinked_references db eid))
         | None -> Wire.nil))

let register_get_unlinked_refs () =
  Read_query.register "thread-api/get-unlinked-refs" get_unlinked_refs

module IntSet = Set.Make (Int)

let wire_truthy = function
  | Wire.Nil | Wire.Bool false -> false
  | _ -> true

(* handler/page.cljs block-index-entry *)
let block_index_entry (b : entity) (parent_ids : IntSet.t) (level : int)
    : Wire.t =
  let parent_id =
    match Ldb.ref_ent b "block/parent" with
    | Some p -> Wire.Int p.id
    | None -> Wire.Nil
  in
  let attr k =
    match Ldb.value b k with
    | Some v -> Ds_wire.transit_of_value v
    | None -> Wire.Nil
  in
  Wire.Map
    [ (Wire.keyword "db/id", Wire.Int b.id)
    ; (Wire.keyword "block/uuid", attr "block/uuid")
    ; (Wire.keyword "block/parent", Wire.Map [ (Wire.keyword "db/id", parent_id) ])
    ; (Wire.keyword "block/order", attr "block/order")
    ; (Wire.keyword "block/collapsed?", Wire.Bool (Ldb.truthy (Ldb.value b "block/collapsed?")))
    ; (Wire.keyword "block/level", Wire.Int level)
    ; (Wire.keyword "block.temp/has-children?", Wire.Bool (IntSet.mem b.id parent_ids))
    ]

(* handler/page.cljs visible-index-entries — walks the index, hiding
   entries nested under a collapsed parent. *)
let visible_index_entries (index : Wire.t list) : Wire.t list =
  let int_field w k =
    match Cljs_map.get w k with
    | Some (Wire.Int n) -> n
    | _ -> 0
  in
  let bool_field w k =
    match Cljs_map.get w k with
    | Some (Wire.Bool b) -> b
    | _ -> false
  in
  let rec aux collapsed_level result = function
    | [] -> List.rev result
    | entry :: rest ->
        let level = int_field entry "block/level" in
        let hidden =
          match collapsed_level with
          | Some cl -> level > cl
          | None -> false
        in
        let collapsed_level =
          if hidden then collapsed_level
          else if bool_field entry "block/collapsed?" then Some level
          else None
        in
        if hidden then aux collapsed_level result rest
        else aux collapsed_level (entry :: result) rest
  in
  aux None [] index

(* cljs take: non-positive n yields the empty seq *)
let cljs_take n xs = if n <= 0 then [] else List.filteri (fun i _ -> i < n) xs

(* handler/page.cljs get-page-block-index *)
let get_page_block_index db (ref_t : Wire.t) (initial_limit : Wire.t) : Wire.t =
  let root =
    match block_ref_entity db ref_t with
    | Some _ as e -> e
    | None ->
        Ldb.get_page db (Ds_wire.value_of_transit ref_t)
  in
  match root with
  | None -> Wire.Nil
  | Some root ->
      let tree_entities =
        match Ldb.value root "block/uuid" with
        | Some (Uuid u) -> Ldb.get_block_and_children db u
        | _ -> []
      in
      let children = match tree_entities with _ :: cs -> cs | [] -> [] in
      let parent_ids =
        List.fold_left
          (fun s (c : entity) ->
            match Ldb.ref_ent c "block/parent" with
            | Some p -> IntSet.add p.id s
            | None -> s)
          IntSet.empty children
      in
      let levels = Hashtbl.create 64 in
      Hashtbl.replace levels root.id 0;
      let index =
        List.map
          (fun (b : entity) ->
            let level =
              match Ldb.ref_ent b "block/parent" with
              | Some p -> (
                  match Hashtbl.find_opt levels p.id with
                  | Some l -> l + 1
                  | None -> 1)
              | None -> 1
            in
            Hashtbl.replace levels b.id level;
            block_index_entry b parent_ids level)
          children
      in
      let entry_id e =
        match Cljs_map.get e "db/id" with
        | Some (Wire.Int n) -> n
        | _ -> 0
      in
      let n = match initial_limit with Wire.Int n -> n | _ -> 0 in
      let initial_ids =
        index |> visible_index_entries
        |> List.map entry_id |> cljs_take n
      in
      let block_opts =
        { Endpoint_block.gb_all = false
        ; gb_children = false
        ; gb_properties = []
        ; gb_render_data = Some true
        ; gb_root_render_data = false
        ; gb_include_collapsed_children = false
        ; gb_include_property_block = false
        ; gb_reference_breadcrumb = false
        ; gb_show_empty_and_hidden_properties = false
        ; gb_render_data_only = false
        }
      in
      let block_of eid =
        match
          Endpoint_block.get_block_and_children db (Int64 (Int64.of_int eid)) block_opts
        with
        | Wire.Map _ as m -> Option.value (Cljs_map.get m "block") ~default:Wire.Nil
        | _ -> Wire.Nil
      in
      let blocks = List.map block_of initial_ids in
      let block = block_of root.id in
      Wire.Map
        [ (Wire.keyword "block", block)
        ; (Wire.keyword "index", Wire.Array index)
        ; (Wire.keyword "blocks", Wire.Array blocks)
        ]

(* A page's outline children = :block/page members UNION the recursive
   :block/_parent subtree (cljs use-children walks _parent only).
   Page-typed outline children carry no :block/page (the insert tx
   dissocs it for entities with block/name), so the AVET pull alone
   misses Library children and nested pages. Entities already pulled via
   :block/page are skipped; the walk still descends through them. *)
let page_parent_subtree db (page : entity) (have : entity_id list) :
    pulled_entity list =
  let seen = Hashtbl.create 64 in
  List.iter (fun id -> Hashtbl.replace seen id ()) have;
  let rec walk acc (e : entity) =
    List.fold_left
      (fun acc (c : entity) ->
        if Hashtbl.mem seen c.id then acc
        else (
          Hashtbl.replace seen c.id ();
          walk (c :: acc) c))
      acc (Ldb.get_children e)
  in
  let extras = List.rev (walk [] page) in
  Ds_timed.pull_many_string ~caller:__FUNCTION__ db "[*]"
    (List.map (fun (e : entity) -> Entity_id e.id) extras)
  |> List.filter_map (fun x -> x)

(* Read each child once. Its wildcard pull already includes the two
   exclusion attributes, and the tree builder orders siblings. *)
let pull_page_subtree ?(outline_only = false) ?(pattern = "[*]") ?max_depth db (root_id : entity_id) =
  let selector = Datascript.parse_pull_pattern_string db pattern in
  let rec loop acc = function
    | [] -> acc
    | (id, depth) :: rest ->
        match Ds_timed.pull ~caller:__FUNCTION__ db selector (Entity_id id) with
        | None -> loop acc rest
        | Some block ->
            let excluded = id <> root_id &&
              ((outline_only && List.mem_assoc (Keyword "block/name") block.pulled_attrs)
                 || List.mem_assoc (Keyword "logseq.property/created-from-property") block.pulled_attrs
               || List.mem_assoc (Keyword "block/closed-value-property") block.pulled_attrs) in
            if excluded then loop acc rest
            else
              let pending =
                if Option.fold ~none:false ~some:(fun limit -> depth >= limit) max_depth
                then rest
                else Seq.fold_left (fun pending (d : datom) ->
                if d.e = root_id then invalid_arg "Cycle in page outline";
                (d.e, depth + 1) :: pending) rest (datoms db Avet ~a:"block/parent" ~v:(Ref id) ()) in
              loop (block :: acc) pending
  in
  loop [] [root_id, 1]

(* :thread-api/get-page-blocks-tree *)
let get_page_blocks_tree args =
  with_conn args (fun db ->
      let ref_t = arg args 1 in
      let option =
        match arg args 2 with
        | Some (Wire.Map _ as m) -> m
        | _ -> Wire.Map []
      in
      Db_worker_effect.pure
        (match ref_t with
         | Some ref_t -> (
             match Cljs_map.get option "children-selector", Cljs_map.get option "initial-limit" with
             | Some selector, _ ->
                 (* The tree builder needs parent, order and exclusion attributes. *)
                 (match selector with
                  | Wire.Array fields when List.mem (Wire.Symbol "*") fields -> ()
                  | _ -> invalid_arg "children-selector requires a wildcard pull");
                 let pattern = Ds_wire.edn_text_of_arg selector in
                 let max_depth =
                   match Cljs_map.get option "max-depth" with
                   | None -> None
                   | Some value ->
                       (match Wire.as_int value with
                        | Some depth when depth >= 1 -> Some depth
                        | _ -> invalid_arg "max-depth must be a positive integer")
                 in
                 let children =
                   match Ldb.get_page db (Ds_wire.value_of_transit ref_t) with
                   | None -> []
                   | Some root ->
                       let blocks = pull_page_subtree ~outline_only:true ~pattern ?max_depth db root.id in
                       Outliner_tree.vec_tree_data ~projected:true
                         ~include_root:false ~db ~root:None ~root_id:root.id blocks
                 in
                 Wire.kw_map [ "block/children", Wire.Array children ]
             | None, Some w when wire_truthy w ->
                 get_page_block_index db ref_t w
             | _ -> (
                 match Ldb.get_page db (Ds_wire.value_of_transit ref_t) with
                 | Some page -> Outliner_tree.cached_page_tree db page.id (fun () ->
                     (* the cljs UI renders a page's children by
                        :block/_parent traversal, so include blocks that
                        lost :block/page when tagged #Page (block->page
                        conversion retracts :block/page but keeps
                        :block/parent) *)
                     match Ldb.value page "block/uuid" with
                     | Some (Uuid _) ->
                         let perf = Sys.getenv_opt "LOGSEQ_PERF" <> None in
                         let t0 = Time.monotonic_now () in
                         let blocks = pull_page_subtree db page.id in
                         let t1 = Time.monotonic_now () in
                         let tree =
                           Outliner_tree.page_blocks_vec_tree db blocks page
                         in
                         let t2 = Time.monotonic_now () in
                         if perf then
                           Printf.eprintf
                             "[perf] get-page-blocks-tree entities=%d \
                              pull=%.0fms tree=%.0fms\n\
                              %!"
                             (List.length blocks)
                             (Time.diff_monotonic_ms t0 t1)
                             (Time.diff_monotonic_ms t1 t2);
                         Wire.Array tree
                     | _ ->
                         let blocks = Ldb.get_page_blocks db page.id in
                         let extras =
                           page_parent_subtree db page
                             (List.map
                                (fun (p : pulled_entity) -> p.pulled_id)
                                blocks)
                         in
                         Wire.Array
                           (Outliner_tree.page_blocks_vec_tree db
                              (blocks @ extras) page))
                 | None -> Wire.nil))
         | None -> Wire.nil))

let register_get_page_blocks_tree () =
  Read_query.register "thread-api/get-page-blocks-tree" get_page_blocks_tree

(* :thread-api/ensure-local-graph-uuid [repo] -> existing or newly transacted local uuid *)
let ensure_local_graph_uuid args =
  let repo = repo_arg args in
  (match Worker_state.datascript_conn repo with
   | None -> Db_worker_effect.pure Wire.nil
   | Some conn ->
       (match Ldb.get_graph_local_uuid (Datascript.db conn) with
        | Some v -> Db_worker_effect.pure (Ds_wire.transit_of_value v)
        | None ->
            let uuid = "00000000" ^ String.sub (Uuid_gen.uuid ()) 8 28 in
            let tx_edn =
              Printf.sprintf "[{:db/ident :logseq.kv/local-graph-uuid :kv/value #uuid \"%s\"}]" uuid
            in
            ignore
              (Datascript.transact_conn_string
                 ~tx_meta:[ "graph-open/ensure-local-graph-uuid?", Bool true ]
                 conn tx_edn);
            Db_worker_effect.pure (Wire.Uuid uuid)))

(* ---------- favorites + recent + block source (handler/graph.cljs) ---------- *)

(* favorited-page? / get-favorite-pages / get-recent-pages /
   get-block-source / get-block-parents are each registered exactly once
   above — no second registration here. *)

(* avet :block/page entities (cljs ldb/get-page-blocks without pull). *)
let page_block_entities db (page_id : entity_id) : entity list =
  Datascript.datoms db Datascript.Avet ~a:"block/page" ~v:(Ref page_id) ()
  |> Seq.map (fun (d : Datascript.datom) -> d.e)
  |> List.of_seq
  |> List.filter_map (Ldb.ent_of_id db)

let favorite_blocks db (page_block_uuid : string) : entity list =
  match entity db (Lookup_ref ("block/uuid", Uuid page_block_uuid)), favorite_page db with
  | Some page_block, Some page ->
      page_block_entities db page.id
      |> List.filter (fun b -> Ldb.ref_ids b "block/link" = [ page_block.id ])
  | _ -> []

let favorite_block db page_block_uuid =
  match favorite_blocks db page_block_uuid with
  | block :: _ -> Some block
  | [] -> None

(* :thread-api/set-page-favorite / :thread-api/reorder-favorites —
   handler/graph.cljs write side *)


let favorite_page_ops db (page_block_uuid : string) : Wire.t =
  match
    ( entity db (Lookup_ref ("block/uuid", Uuid page_block_uuid))
    , favorite_page db )
  with
  | Some _, Some page ->
      let fav =
        Wire.Map
          [ (Wire.keyword "block/link",
             Wire.Array [ Wire.keyword "block/uuid"; Wire.Uuid page_block_uuid ])
          ; (Wire.keyword "block/title", Wire.String "") ]
      in
      let page_uuid =
        match Ldb.value page "block/uuid" with
        | Some (Uuid u) -> Wire.Uuid u
        | _ -> Wire.Nil
      in
      Wire.Array
        [ Wire.Array
            [ Wire.keyword "insert-blocks"
            ; Wire.Array
                [ Wire.Array [ fav ]; page_uuid; Wire.Map [] ] ] ]
  | _ -> Wire.Array []

let unfavorite_page_ops db (page_block_uuid : string) : Wire.t =
  match favorite_blocks db page_block_uuid with
  | [] -> Wire.Array []
  | blocks ->
      let uuids =
        List.map
          (fun block ->
            match Ldb.value block "block/uuid" with
            | Some (Uuid u) -> Wire.Uuid u
            | _ -> Wire.Nil)
          blocks
      in
      Wire.Array
        [ Wire.Array
            [ Wire.keyword "delete-blocks"
            ; Wire.Array [ Wire.Array uuids; Wire.Map [] ] ] ]

let register_set_page_favorite () =
  Dispatcher.register "thread-api/set-page-favorite" (fun args ->
      with_conn args (fun db ->
          let conn =
            match arg args 0 with
            | Some (Wire.String r) -> Worker_state.datascript_conn r
            | _ -> None
          in
          match conn with
          | None -> Db_worker_effect.pure Wire.Nil
          | Some conn ->
              let uuid =
                match arg args 1 with
                | Some (Wire.Uuid u) -> Some u
                | Some (Wire.String s) when Ldb.is_uuid_string s -> Some s
                | _ -> None
              in
              let favorite_b =
                match arg args 2 with
                | Some (Wire.Bool b) -> b
                | _ -> false
              in
              (match uuid with
               | None -> ()
               | Some u ->
                   let favorited = Option.is_some (favorite_block db u) in
                   let ops =
                     if favorite_b && not favorited then
                       favorite_page_ops db u
                     else if (not favorite_b) && favorited then
                       unfavorite_page_ops db u
                     else Wire.Array []
                   in
                   (match ops with
                    | Wire.Array [] -> ()
                    | _ ->
                        ignore
                          (Outliner_op.apply_ops conn ops Wire.Nil)));
              Db_worker_effect.pure Wire.Nil))

let register_reorder_favorites () =
  Dispatcher.register "thread-api/reorder-favorites" (fun args ->
      with_conn args (fun db ->
          let conn =
            match arg args 0 with
            | Some (Wire.String r) -> Worker_state.datascript_conn r
            | _ -> None
          in
          match conn with
          | None -> Db_worker_effect.pure Wire.Nil
          | Some conn ->
              let uuids =
                match arg args 1 with
                | Some w -> Wire.as_seq w
                | None -> []
              in
              let page_block_ids =
                List.filter_map
                  (fun w ->
                    match w with
                    | Wire.Uuid u -> (
                        match entity db (Lookup_ref ("block/uuid", Uuid u)) with
                        | Some e -> Some e
                        | None -> None)
                    | Wire.String s when Ldb.is_uuid_string s -> (
                        match entity db (Lookup_ref ("block/uuid", Uuid s)) with
                        | Some e -> Some e
                        | None -> None)
                    | _ -> None)
                  uuids
                |> Delete_blocks.distinct_entities
                |> List.map (fun e -> e.id)
              in
              let ops =
                match favorite_page db with
                | None -> []
                | Some page ->
                    let current =
                      Ldb.sort_by_order (page_block_entities db page.id)
                    in
                    let ordered_ids = Db_reference.IdSet.of_list page_block_ids in
                    let rec reuse_slots saves ids blocks =
                      match ids, blocks with
                      | [], extras -> saves, extras
                      | _ :: _, [] -> saves, []
                      | page_block_id :: ids, block :: blocks ->
                          let link_id =
                            match Ldb.ref_ids block "block/link" with
                            | [ id ] -> Some id
                            | _ -> None
                          in
                          let saves =
                            if link_id <> Some page_block_id then
                              let m = Ds_wire.entity_map_wire block in
                              let m =
                                Cljs_map.assoc m "block/link"
                                  (Wire.Int page_block_id)
                              in
                              Wire.Array
                                [ Wire.keyword "save-block"
                                ; Wire.Array [ m; Wire.Nil ] ] :: saves
                            else saves
                          in
                          reuse_slots saves ids blocks
                    in
                    let saves, extras = reuse_slots [] page_block_ids current in
                    let duplicate_uuids =
                      List.filter_map
                        (fun block ->
                          match Ldb.ref_ids block "block/link" with
                          | [ id ] when Db_reference.IdSet.mem id ordered_ids ->
                              Some
                                (match Ldb.value block "block/uuid" with
                                | Some (Uuid u) -> Wire.Uuid u
                                | _ -> Wire.Nil)
                          | _ -> None)
                        extras
                    in
                    let deletes =
                      match duplicate_uuids with
                      | [] -> []
                      | uuids ->
                          [ Wire.Array
                              [ Wire.keyword "delete-blocks"
                              ; Wire.Array [ Wire.Array uuids; Wire.Map [] ] ] ]
                    in
                    List.rev_append saves deletes
              in
              (match ops with
               | [] -> ()
               | _ ->
                   ignore
                     (Outliner_op.apply_ops conn (Wire.Array ops) Wire.Nil));
              Db_worker_effect.pure Wire.Nil))

let init () =
  Read_query.register "thread-api/get-journal-page-by-day" get_journal_page_by_day;
  Read_query.register "thread-api/get-latest-journals" get_latest_journals;
  Read_query.register "thread-api/page-exists?" page_exists;
  Read_query.register "thread-api/get-case-page" get_case_page;
  Read_query.register "thread-api/get-tags-by-name" get_tags_by_name;
  Read_query.register "thread-api/get-block-parent" get_block_parent;
  Read_query.register "thread-api/get-block-page-info" get_block_page_info;
  Read_query.register "thread-api/get-block-immediate-children" get_block_immediate_children;
  Read_query.register "thread-api/get-block-sibling" get_block_sibling;
  Read_query.register "thread-api/get-route-title" get_route_title;
  Read_query.register "thread-api/get-file-content" get_file_content;
  Read_query.register "thread-api/get-key-value" get_key_value;
  Read_query.register "thread-api/get-rtc-graph-uuid" get_rtc_graph_uuid;
  Read_query.register "thread-api/get-graph-uuid" get_graph_uuid;
  Read_query.register "thread-api/get-all-page-titles" get_all_page_titles;
  Read_query.register "thread-api/get-favorite-pages" get_favorite_pages;
  Read_query.register "thread-api/favorited-page?" favorited_page;
  Read_query.register "thread-api/get-recent-pages" get_recent_pages;
  Read_query.register "thread-api/get-block-source" get_block_source;
  Read_query.register "thread-api/get-block-parents" get_block_parents;
  Read_query.register "thread-api/get-alias-source-page" get_alias_source_page;
  Read_query.register "thread-api/get-bidirectional-properties" get_bidirectional_properties;
  Read_query.register "thread-api/get-page-route-info" get_page_route_info;
  register_get_block_by_page_name_and_block_route_name ();
  Read_query.register "thread-api/get-block-refs" get_block_refs;
  register_get_unlinked_references ();
  register_get_unlinked_refs ();
  register_get_page_blocks_tree ();
  Dispatcher.register "thread-api/ensure-local-graph-uuid" ensure_local_graph_uuid;
  register_set_page_favorite ();
  register_reorder_favorites ()

(* frontend.worker.render-affected-keys — derive explicit renderer
   resource invalidations from one transaction report. 1:1 port of
   render_affected_keys.cljs; every key shape and predicate is preserved.

   Keys are wire vectors (cljs vectors inside a set); dedupe uses cljs
   set semantics via structural uniqueness — first-occurrence order. *)

open Datascript


(* ---------- attribute sets (cljs #{}) ---------- *)

let property_metadata_attrs =
  [ "db/cardinality"; "logseq.property/type"; "logseq.property/public?"
  ; "logseq.property/built-in?"; "logseq.property/hide?"
  ; "logseq.property/hide-empty-value"; "logseq.property/ui-position"
  ; "logseq.property/view-context"
  ; "logseq.property/scalar-default-value"
  ; "logseq.property/default-value"; "logseq.property/classes"
  ; "logseq.property.class/extends"
  ; "logseq.property.class/properties" ]

let page_identity_attrs = [ "block/name"; "block/uuid" ]

let visibility_attrs =
  [ "block/closed-value-property"; "logseq.property/built-in?"
  ; "logseq.property/deleted-at"; "logseq.property/hide?" ]

let page_membership_attrs =
  page_identity_attrs @ visibility_attrs @ [ "block/tags" ]

let comments_attrs =
  [ "block/order"; "block/tags"; "logseq.property.comments/blocks"
  ; "logseq.property/deleted-at" ]

let children_membership_attrs =
  [ "block/closed-value-property"; "block/order"; "block/parent"
  ; "logseq.property/created-from-property"
  ; "logseq.property/deleted-at" ]

let route_candidate_attrs =
  [ "block/page"; "block/refs"; "block/tags"; "block/title"
  ; "logseq.property/heading" ]

let bidirectional_property_config_attrs =
  [ "db/ident"; "db/valueType"; "logseq.property/classes"
  ; "logseq.property/deleted-at" ]

let bidirectional_class_config_attrs =
  [ "block/created-at"; "block/tags"; "block/title"
  ; "logseq.property.class/bidirectional-property-title"
  ; "logseq.property.class/enable-bidirectional?"
  ; "logseq.property/built-in?"; "logseq.property/deleted-at" ]

let in_attrs a attrs = List.mem a attrs

(* ---------- entity access ---------- *)

let entity_at (db : db) (entity_id : entity_id) : entity option =
  entity db (Entity_id entity_id)

(* cljs (d/entity db v) over a raw datom value *)
let entity_at_value (db : db) (v : value) : entity option =
  match v with
  | Ref id -> entity db (Entity_id id)
  | Int64 id -> entity db (Entity_id (Datascript.Util.int64_to_int_exn "entity id" id))
  | Keyword s -> entity db (Ident s)
  | _ -> None

let value_id (v : value) : entity_id option =
  match v with Ref id -> Some id | Int64 id -> Datascript.Util.int64_to_int id | _ -> None

let entity_uuid_at (db : db) (entity_id : entity_id) : string option =
  (* A missing entity and an entity without block/uuid both produce None,
     so this bounded datom seek preserves the entity lookup semantics
     without constructing the lazy entity/schema view. *)
  match Seq.uncons (datoms db Eavt ~e:entity_id ~a:"block/uuid" ()) with
  | Some ({v = Uuid u; _}, _) -> Some u
  | _ -> None

let first_value_at (db : db) (entity_id : entity_id) (a : attr)
    : value option =
  match Seq.uncons (datoms db Eavt ~e:entity_id ~a ()) with
  | Some (d, _) -> Some d.v
  | None -> None

let ref_ids_at (db : db) (entity_id : entity_id) (a : attr) : entity_id list =
  datoms db Eavt ~e:entity_id ~a ()
  |> Seq.filter_map (fun (d : datom) -> value_id d.v)
  |> List.of_seq

let ref_uuid_at = entity_uuid_at

(* Follow one reference and read the target uuid with constrained seeks.
   Materializing the source and target entities scans every attribute on
   storage-backed graphs even though only these two datoms are needed. *)
let ref_target_uuid_at (db : db) (entity_id : entity_id) (a : attr)
    : string option =
  match first_value_at db entity_id a with
  | Some v -> (
      match value_id v with
      | Some target_id -> entity_uuid_at db target_id
      | None -> None)
  | None -> None

(* cljs values — ref/coll values unwrapped to a list *)
let entity_ref_ids (e : entity) (a : attr) : entity_id list =
  Ldb.values e a |> List.filter_map value_id

(* cljs (some #(= ident (:db/ident %)) (values (:block/tags entity))).
   db/ident is unique, so resolving the target ident once and comparing tag
   entity ids is equivalent without materializing each tag entity. *)
let tagged_with_ident (e : entity) (ident : string) : bool =
  match Datascript.entid e.db "db/ident" (Keyword ident) with
  | None -> false
  | Some tag_id ->
      List.exists (fun id -> id = tag_id) (entity_ref_ids e "block/tags")

let page_e (e : entity) : bool =
  match Ldb.value e "block/name" with Some (String _) -> true | _ -> false

let journal_e (e : entity) : bool =
  Ldb.value e "block/journal-day" <> None
  || tagged_with_ident e "logseq.class/Journal"

let kw_namespace (a : attr) : string option =
  match String.rindex_opt a '/' with
  | Some i when i > 0 -> Some (String.sub a 0 i)
  | _ -> None

let qualified_kw (a : attr) : bool = kw_namespace a <> None

let kw_ns_includes (a : attr) (sub : string) : bool =
  match kw_namespace a with
  | Some ns -> String_scan.contains ns sub
  | None -> false

let class_entity (e : entity) : bool =
  entity_ref_ids e "logseq.property.class/extends" <> []
  || (match Ldb.ident_of e with
      | Some ident -> kw_namespace ident = Some "logseq.class"
      | None -> false)
  || tagged_with_ident e "logseq.class/Tag"

let property_entity (e : entity) : bool =
  tagged_with_ident e "logseq.class/Property"
  || (match Ldb.ident_of e with
      | Some ident -> qualified_kw ident && kw_ns_includes ident ".property"
      | None -> false)

let parent_uuid_at (db : db) (entity_id : entity_id) : string option =
  ref_target_uuid_at db entity_id "block/parent"

let entity_before_or_after pred db_before db_after entity_id =
  (match entity_at db_before entity_id with
   | Some e -> pred e
   | None -> false)
  || (match entity_at db_after entity_id with
      | Some e -> pred e
      | None -> false)

(* ---------- datom filters ---------- *)

let semantic_datoms (tx_data : datom list) : datom list =
  List.filter (fun (d : datom) -> d.a <> "block/tx-id") tx_data

let datom_entity_ids (datoms : datom list) : int list =
  Sync_state.distinct_by Fun.id (List.map (fun (d : datom) -> d.e) datoms)

let entity_datoms (datoms : datom list) : datom list =
  List.filter (fun (d : datom) -> d.a <> "block/updated-at") datoms

(* ---------- key constructors (cljs [:tag ...] vectors) ---------- *)

let k tag = Wire.Array [ Wire.keyword tag ]
let kv tag v = Wire.Array [ Wire.keyword tag; v ]

(* ---------- per-family keys ---------- *)

let children_keys db_before db_after datoms : Wire.t list =
  let entity_ids =
    datoms
    |> List.filter_map (fun (d : datom) ->
           if in_attrs d.a children_membership_attrs then Some d.e
           else None)
    |> Sync_state.distinct_by Fun.id
  in
  List.concat_map
    (fun entity_id ->
       [ parent_uuid_at db_before entity_id
       ; parent_uuid_at db_after entity_id ])
    entity_ids
  |> List.filter_map (fun u -> Option.map (fun u -> kv "children" (Wire.Uuid u)) u)

let route_candidate_at (db : db) (entity_id : entity_id) : bool =
  first_value_at db entity_id "logseq.property/heading" <> None
  && (match first_value_at db entity_id "block/title" with
      | Some (String _) -> true
      | _ -> false)

let block_page_uuid (db : db) (entity_id : entity_id) : string option =
  ref_target_uuid_at db entity_id "block/page"

let route_page_keys db_before db_after datoms : Wire.t list =
  let entity_ids =
    datoms
    |> List.filter_map (fun (d : datom) ->
           if
             in_attrs d.a route_candidate_attrs
             && (route_candidate_at db_before d.e
                 || route_candidate_at db_after d.e)
           then Some d.e
           else None)
    |> Sync_state.distinct_by Fun.id
  in
  entity_ids
  |> List.concat_map
       (fun entity_id ->
          [ block_page_uuid db_before entity_id
          ; block_page_uuid db_after entity_id ])
  |> List.filter_map
       (Option.map (fun u -> kv "route-page" (Wire.Uuid u)))

let entity_keys db_before db_after entity_ids : Wire.t list =
  entity_ids
  |> List.concat_map
       (fun entity_id ->
          [ entity_uuid_at db_before entity_id
          ; entity_uuid_at db_after entity_id ])
  |> List.filter_map (Option.map (fun u -> kv "entity" (Wire.Uuid u)))

let attribute_keys datoms : Wire.t list =
  List.concat_map
    (fun (d : datom) -> [ kv "attr" (Wire.keyword d.a); kv "property-membership" (Wire.keyword d.a) ])
    datoms

let page_lookup_keys datoms : Wire.t list =
  List.filter_map
    (fun (d : datom) ->
       if in_attrs d.a page_identity_attrs then
         match d.v with
         | Uuid u -> Some (kv "page-lookup" (Wire.Uuid u))
         | String s -> Some (kv "page-lookup" (Wire.String s))
         | _ -> None
       else None)
    datoms

let page_membership_key db_before db_after datoms : Wire.t list =
  let hit =
    List.exists
      (fun (d : datom) ->
         in_attrs d.a page_membership_attrs
         && (in_attrs d.a page_identity_attrs
             || entity_before_or_after page_e db_before db_after d.e))
      datoms
  in
  if hit then [ k "page-membership" ] else []

let journal_key db_before db_after datoms : Wire.t list =
  let hit =
    List.exists
      (fun (d : datom) ->
         d.a = "block/journal-day"
         || (in_attrs d.a
               (visibility_attrs @ [ "block/tags"; "block/uuid" ])
             && entity_before_or_after journal_e db_before db_after d.e))
      datoms
  in
  if hit then [ k "journals" ] else []

let recycle_key datoms : Wire.t list =
  if
    List.exists
      (fun (d : datom) -> d.a = "logseq.property/deleted-at")
      datoms
  then [ k "recycle-roots" ]
  else []

let ref_target_uuid (db : db) (entity_id : entity_id) (a : attr)
    : string option =
  ref_target_uuid_at db entity_id a

let reaction_keys db_before db_after entity_ids : Wire.t list =
  entity_ids
  |> List.concat_map
       (fun entity_id ->
          [ ref_target_uuid db_before entity_id
              "logseq.property.reaction/target"
          ; ref_target_uuid db_after entity_id
              "logseq.property.reaction/target" ])
  |> List.filter_map
       (function
         | Some u ->
             (match entity db_after
                      (Lookup_ref ("block/uuid", Uuid u)) with
              | Some _ -> Some (kv "reactions" (Wire.Uuid u))
              | None -> None)
         | None -> None)

let comments_keys db_before db_after datoms : Wire.t list =
  datoms
  |> List.filter_map (fun (d : datom) ->
         if in_attrs d.a comments_attrs then Some d.e else None)
  |> List.concat_map
       (fun entity_id ->
          List.concat_map
            (fun db ->
               match entity_at db entity_id with
               | Some comments_area
                 when tagged_with_ident comments_area
                        "logseq.class/Comments" ->
                   List.filter_map
                     (fun id ->
                        match entity_at db id with
                        | Some target -> (
                            match Ldb.value target "block/uuid" with
                            | Some (Uuid u) -> Some (kv "comments" (Wire.Uuid u))
                            | _ -> None)
                        | None -> None)
                     (entity_ref_ids comments_area
                        "logseq.property.comments/blocks")
               | _ -> [])
            [ db_before; db_after ])

let task_time_keys db_before db_after entity_ids : Wire.t list =
  entity_ids
  |> List.concat_map
       (fun entity_id ->
          [ ref_target_uuid db_before entity_id
              "logseq.property.history/block"
          ; ref_target_uuid db_after entity_id
              "logseq.property.history/block" ])
  |> List.filter_map (Option.map (fun u -> kv "task-time" (Wire.Uuid u)))

let status_property (db : db) (entity_id : entity_id) : bool =
  first_value_at db entity_id "db/ident" = Some (Keyword "logseq.property/status")

let status_indexed (db : db) : bool =
  match
    Schema.schema_attr_by_name (Datascript.schema db)
      "logseq.property/status"
  with
  | Some sa -> sa.indexed
  | None -> false

let make_status_lookup (db : db) =
  let status_property_id =
    lazy (Datascript.entid db "db/ident" (Keyword "logseq.property/status"))
  in
  let default_value_id =
    lazy
      (match Lazy.force status_property_id with
       | Some sid ->
           Option.bind (first_value_at db sid "logseq.property/default-value") value_id
       | None -> None)
  in
  let indexed = lazy (status_indexed db) in
  let class_cache : (entity_id, bool) Hashtbl.t = Hashtbl.create 16 in
  let status_value (entity_id : entity_id) : bool =
    (if Lazy.force indexed then
       not
         (Seq.is_empty
            (Datascript.datoms db Datascript.Avet ~a:"logseq.property/status"
               ~v:(Ref entity_id) ()))
     else
       Seq.exists
         (fun (d : datom) -> value_id d.v = Some entity_id)
         (Datascript.datoms db Datascript.Aevt ~a:"logseq.property/status" ()))
    || Lazy.force default_value_id = Some entity_id
  in
  let class_has_status_property (class_id : entity_id) : bool =
    match Hashtbl.find_opt class_cache class_id with
    | Some result -> result
    | None ->
        let sid = Lazy.force status_property_id in
        let rec loop classes seen =
          match classes with
          | [] -> false
          | cid :: rest ->
              if List.mem cid seen then loop rest seen
              else
                match Hashtbl.find_opt class_cache cid with
                | Some true -> true
                | Some false -> loop rest (cid :: seen)
                | None ->
                    let has_prop =
                      List.exists
                        (fun id -> Some id = sid)
                        (ref_ids_at db cid "logseq.property.class/properties")
                    in
                    if has_prop then true
                    else
                      loop
                        (rest @ ref_ids_at db cid "logseq.property.class/extends")
                        (cid :: seen)
        in
        let result = loop [ class_id ] [] in
        Hashtbl.replace class_cache class_id result;
        result
  in
  let task_entity (entity_id : entity_id) : bool =
    not
      (Seq.is_empty
         (Datascript.datoms db Datascript.Eavt ~e:entity_id
            ~a:"logseq.property/status" ()))
    || List.exists class_has_status_property (ref_ids_at db entity_id "block/tags")
  in
  (status_property_id, status_value, class_has_status_property, task_entity)

let task_query_changed db_before db_after before_lookup after_lookup datoms : bool =
  let status_id_before, status_value_before, class_has_before, _ = before_lookup in
  let status_id_after, status_value_after, class_has_after, _ = after_lookup in
  let class_has_status db class_has v =
    match value_id v with
    | Some id -> class_has id
    | None -> (
        match v with
        | Keyword s -> (
            match Datascript.entid db "db/ident" (Keyword s) with
            | Some id -> class_has id
            | None -> false)
        | _ -> false)
  in
  let status_prop_v db status_id v =
    match value_id v with
    | Some id -> Lazy.force status_id = Some id
    | None -> (
        match v with
        | Keyword s -> s = "logseq.property/status" && Option.is_some (Datascript.entid db "db/ident" (Keyword s))
        | _ -> false)
  in
  List.exists
    (fun (d : datom) ->
       d.a = "logseq.property/status"
       || (d.a = "block/tags"
           && (class_has_status db_before class_has_before d.v
               || class_has_status db_after class_has_after d.v))
       || (d.a = "logseq.property.class/extends"
           && (class_has_before d.e
               || class_has_after d.e
               || class_has_status db_before class_has_before d.v
               || class_has_status db_after class_has_after d.v))
       || (d.a = "logseq.property.class/properties"
           && (status_prop_v db_before status_id_before d.v
               || status_prop_v db_after status_id_after d.v))
       || (in_attrs d.a
             [ "db/ident"; "logseq.property/default-value"
             ; "logseq.property/public?" ]
           && (status_property db_before d.e
               || status_property db_after d.e
               || status_prop_v db_before status_id_before d.v
               || status_prop_v db_after status_id_after d.v))
       || (in_attrs d.a [ "block/title"; "logseq.property/value" ]
           && (status_value_before d.e || status_value_after d.e)))
    datoms

let task_attribute_keys before_lookup after_lookup datoms : Wire.t list =
  let _, _, _, task_entity_before = before_lookup in
  let _, _, _, task_entity_after = after_lookup in
  let groups : (entity_id, datom list) Hashtbl.t =
    Hashtbl.create (List.length datoms)
  in
  List.iter
    (fun (d : datom) ->
       match Hashtbl.find_opt groups d.e with
       | Some ds -> Hashtbl.replace groups d.e (d :: ds)
       | None -> Hashtbl.replace groups d.e [ d ])
    datoms;
  Hashtbl.fold (fun entity_id ds acc -> (entity_id, ds) :: acc) groups []
  |> List.concat_map
       (fun (entity_id, ds) ->
          if
            task_entity_before entity_id
            || task_entity_after entity_id
          then List.map (fun (d : datom) -> kv "task-attr" (Wire.keyword d.a)) ds
          else [])

let display_property_keys db_before db_after datoms : Wire.t list =
  let property_class_before =
    lazy (Datascript.entid db_before "db/ident" (Keyword "logseq.class/Property"))
  and property_class_after =
    lazy (Datascript.entid db_after "db/ident" (Keyword "logseq.class/Property"))
  in
  let property_attr_in_db db property_class_id a =
    match Datascript.entid db "db/ident" (Keyword a) with
    | None -> false
    | Some attr_id ->
        (qualified_kw a && kw_ns_includes a ".property")
        || (match Lazy.force property_class_id with
            | Some class_id ->
                Seq.exists
                  (fun _ -> true)
                  (Datascript.datoms db Eavt ~e:attr_id ~a:"block/tags" ~v:(Ref class_id) ())
            | None -> false)
  in
  let uuid_cache_before = Hashtbl.create 31
  and uuid_cache_after = Hashtbl.create 31 in
  let entity_uuid_cached db cache entity_id =
    match Hashtbl.find_opt cache entity_id with
    | Some result -> result
    | None ->
        let result = entity_uuid_at db entity_id in
        Hashtbl.replace cache entity_id result;
        result
  in
  let property_attr_cache = Hashtbl.create 31 in
  let property_attr a =
    match Hashtbl.find_opt property_attr_cache a with
    | Some result -> result
    | None ->
        let result =
          property_attr_in_db db_before property_class_before a
          || property_attr_in_db db_after property_class_after a
        in
        Hashtbl.replace property_attr_cache a result;
        result
  in
  List.filter_map
    (fun (d : datom) ->
       if
         in_attrs d.a [ "block/tags"; "block/closed-value-property" ]
         || property_attr d.a
       then
         match
           ( entity_uuid_cached db_after uuid_cache_after d.e
           , entity_uuid_cached db_before uuid_cache_before d.e )
         with
         | Some u, _ | None, Some u ->
             Some (kv "display-properties" (Wire.Uuid u))
         | _ -> None
       else None)
    datoms

let property_config_changed db_before db_after datoms : bool =
  List.exists
    (fun (d : datom) ->
       in_attrs d.a property_metadata_attrs
       && entity_before_or_after property_entity db_before db_after d.e)
    datoms

let enabled_bidirectional_class_ids ?class_cache (db : db) (source : entity)
    : entity_id list =
  let class_enabled class_ =
    let compute () =
      tagged_with_ident class_ "logseq.class/Tag"
      && Ldb.value class_ "logseq.property.class/enable-bidirectional?"
         = Some (Bool true)
      && not (Ldb.built_in class_)
      && not (Ldb.recycled class_)
    in
    match class_cache with
    | None -> compute ()
    | Some cache ->
        (match Hashtbl.find_opt cache class_.id with
         | Some result -> result
         | None ->
             let result = compute () in
             Hashtbl.replace cache class_.id result;
             result)
  in
  entity_ref_ids source "block/tags"
  |> List.filter_map
       (fun id ->
          match entity_at db id with
          | Some class_ when class_enabled class_ -> Some class_.id
          | _ -> None)
  |> List.sort_uniq compare

let bidirectional_property ?property_cache (db : db) (a : attr)
    (enabled_class_ids : entity_id list) : bool =
  let compute () =
    qualified_kw a && kw_ns_includes a ".property"
    &&
    match entity db (Ident a) with
    | Some property ->
        let property_class_ids =
          entity_ref_ids property "logseq.property/classes"
        in
        Ldb.value property "db/valueType" = Some (Keyword "db.type/ref")
        && not (Ldb.recycled property)
        && List.exists
             (fun cid -> List.mem cid property_class_ids)
             enabled_class_ids
    | None -> false
  in
  match property_cache with
  | None -> compute ()
  | Some cache ->
      let key = (a, enabled_class_ids) in
      (match Hashtbl.find_opt cache key with
       | Some result -> result
       | None ->
           let result = compute () in
           Hashtbl.replace cache key result;
           result)

let bidirectional_target_uuids ?class_cache ?property_cache (db : db)
    (source_id : entity_id) : string list =
  match entity_at db source_id with
  | None -> []
  | Some source ->
      let enabled_class_ids =
        enabled_bidirectional_class_ids ?class_cache db source
      in
      if
        enabled_class_ids = []
        || Ldb.recycled source
        || tagged_with_ident source "logseq.class/Tag"
        || tagged_with_ident source "logseq.class/Property"
      then []
      else
        Datascript.entity_attrs source
        |> List.concat_map
             (fun (a, _v) ->
                if bidirectional_property ?property_cache db a enabled_class_ids then
                  entity_ref_ids source a
                  |> List.filter_map
                       (fun id ->
                          if id = source_id then None
                          else
                            match entity_at db id with
                            | Some target
                              when Ldb.value target
                                     "logseq.property/created-from-property"
                                   = None -> (
                                match Ldb.value target "block/uuid" with
                                | Some (Uuid u) -> Some u
                                | _ -> None)
                            | _ -> None)
                else [])
        |> Sync_state.distinct_by Fun.id

let source_ids_for_property (db : db) (property_id : entity_id)
    : entity_id list =
  match entity_at db property_id with
  | Some property -> (
      match Ldb.ident_of property with
      | Some ident ->
          Datascript.datoms db Datascript.Aevt ~a:ident ()
          |> List.of_seq |> List.map (fun (d : datom) -> d.e)
          |> Sync_state.distinct_by Fun.id
      | None -> [])
  | None -> []

let source_ids_for_class (db : db) (class_id : entity_id) : entity_id list =
  Datascript.datoms db Datascript.Avet ~a:"block/tags" ~v:(Ref class_id) ()
  |> List.of_seq |> List.map (fun (d : datom) -> d.e)
  |> Sync_state.distinct_by Fun.id

(* The config attribute is sparse, unlike the touched-entity walk that used
   to run for every transaction even when no class enabled the feature. *)
let has_enabled_bidirectional_class (db : db) : bool =
  Datascript.datoms db Datascript.Aevt
    ~a:"logseq.property.class/enable-bidirectional?" ()
  |> Seq.exists (fun (d : datom) -> d.v = Bool true)

let bidirectional_keys db_before db_after datoms touched_entity_ids
    : Wire.t list =
  if
    not
      (has_enabled_bidirectional_class db_before
       || has_enabled_bidirectional_class db_after)
  then []
  else begin
  let property_ids =
    datoms
    |> List.filter_map (fun (d : datom) ->
           if
             in_attrs d.a bidirectional_property_config_attrs
             && entity_before_or_after property_entity db_before db_after
                  d.e
           then Some d.e
           else None)
    |> Sync_state.distinct_by Fun.id
  in
  let class_ids =
    datoms
    |> List.filter_map (fun (d : datom) ->
           if
             in_attrs d.a bidirectional_class_config_attrs
             && entity_before_or_after class_entity db_before db_after d.e
           then Some d.e
           else None)
    |> Sync_state.distinct_by Fun.id
  in
  let source_ids =
    touched_entity_ids
    @ List.concat_map (source_ids_for_property db_before) property_ids
    @ List.concat_map (source_ids_for_property db_after) property_ids
    @ List.concat_map (source_ids_for_class db_before) class_ids
    @ List.concat_map (source_ids_for_class db_after) class_ids
    |> Sync_state.distinct_by Fun.id
  in
  (* Class/property enablement is constant within one immutable before/after
     db. Share those lookups across all touched sources in this transaction. *)
  let before_class_cache = Hashtbl.create 7
  and after_class_cache = Hashtbl.create 7
  and before_property_cache = Hashtbl.create 7
  and after_property_cache = Hashtbl.create 7 in
  source_ids
  |> List.concat_map
       (fun source_id ->
          bidirectional_target_uuids ~class_cache:before_class_cache
            ~property_cache:before_property_cache db_before source_id
          @ bidirectional_target_uuids ~class_cache:after_class_cache
              ~property_cache:after_property_cache db_after source_id)
  |> List.filter_map
       (fun u -> Some (kv "bidirectional" (Wire.Uuid u)))
  end

let view_key_at (db : db) (entity_id : entity_id) : Wire.t option =
  match entity_at db entity_id with
  | Some view -> (
      match
        ( Ldb.ref_ent view "logseq.property/view-for"
        , Ldb.value view "logseq.property.view/feature-type" )
      with
      | Some owner, Some (Keyword feature_type) -> (
          match Ldb.value owner "block/uuid" with
          | Some (Uuid u) ->
              Some
                (Wire.Array
                   [ Wire.keyword "views"; Wire.Uuid u; Wire.keyword feature_type ])
          | _ -> None)
      | _ -> None)
  | None -> None

let view_keys db_before db_after entity_ids : Wire.t list =
  List.filter_map
    (fun entity_id -> view_key_at db_before entity_id)
    entity_ids
  @ List.filter_map
      (fun entity_id -> view_key_at db_after entity_id)
      entity_ids

(* Membership changes invalidate independently. The remaining scopes for
   timestamp sorts come from one bounded read of the updated row. *)
let updated_scope_keys db changes =
  let keys = ref [] and tags = Hashtbl.create 8 in
  let collect (d : datom) =
    match d.a with
    | "block/tags" -> Option.iter (fun id -> Hashtbl.replace tags id ()) (value_id d.v)
    | "block/name" -> keys := k "page-updated-at" :: !keys
    | attr when Ldb.user_property_namespace attr ->
        keys := kv "property-updated-at" (Wire.keyword attr) :: !keys
    | _ -> () in
  changes
  |> List.filter (fun (d : datom) -> d.a = "block/updated-at")
  |> datom_entity_ids
  |> List.iter (fun id -> Seq.iter collect (datoms db Eavt ~e:id ()));
  Hashtbl.fold (fun id () acc ->
      match ref_uuid_at db id with
      | Some uuid -> kv "class-updated-at" (Wire.Uuid uuid) :: acc
      | None -> acc) tags !keys

let class_membership_keys db_before db_after datoms : Wire.t list =
  datoms
  |> List.concat_map (fun (d : datom) ->
         if d.a = "block/tags" then
           match value_id d.v with
           | Some ref_id ->
               List.filter_map Fun.id
                 [ ref_uuid_at db_before ref_id
                 ; ref_uuid_at db_after ref_id ]
           | None -> []
         else [])
  |> List.map (fun u -> kv "class-membership" (Wire.Uuid u))

let class_tree db_before db_after datoms : bool =
  List.exists
    (fun (d : datom) ->
       in_attrs d.a
         [ "logseq.property.class/extends"
         ; "logseq.property.class/properties" ]
       || (in_attrs d.a [ "block/tags"; "block/uuid"; "db/ident" ]
           && entity_before_or_after class_entity db_before db_after d.e))
    datoms

let ref_target_keys db_before db_after datoms : Wire.t list =
  let direct_target_uuids =
    List.concat_map
      (fun (d : datom) ->
         if d.a = "block/refs" then
           match value_id d.v with
           | Some ref_id ->
               List.filter_map Fun.id
                 [ ref_uuid_at db_before ref_id
                 ; ref_uuid_at db_after ref_id ]
           | None -> []
         else [])
      datoms
  in
  let ref_block_uuids =
    List.concat_map
      (fun entity_id ->
         List.concat_map
           (fun db ->
              ref_ids_at db entity_id "block/refs"
              |> List.filter_map (fun id -> entity_uuid_at db id))
           [ db_before; db_after ])
      (datom_entity_ids datoms)
  in
  direct_target_uuids @ ref_block_uuids
  |> List.map (fun u -> kv "refs" (Wire.Uuid u))

(* ---------- affected-keys ---------- *)

let affected_keys (tx_report : tx_report) : Wire.t list =
  let db_before = tx_report.db_before and db_after = tx_report.db_after in
  let datoms = semantic_datoms tx_report.tx_data in
  let touched_entity_ids = datom_entity_ids datoms in
  let changed_entity_ids = datom_entity_ids (entity_datoms datoms) in
  let class_tree_changed = class_tree db_before db_after datoms in
  let ref_scope_changed =
    class_tree_changed
    || List.exists (fun (d : datom) -> d.a = "block/alias") datoms
  in
  let before_status_lookup = make_status_lookup db_before
  and after_status_lookup = make_status_lookup db_after in
  entity_keys db_before db_after changed_entity_ids
  @ attribute_keys datoms
  @ children_keys db_before db_after datoms
  @ route_page_keys db_before db_after datoms
  @ page_lookup_keys datoms
  @ page_membership_key db_before db_after datoms
  @ journal_key db_before db_after datoms
  @ recycle_key datoms
  @ reaction_keys db_before db_after touched_entity_ids
  @ comments_keys db_before db_after datoms
  @ task_time_keys db_before db_after touched_entity_ids
  @ (if task_query_changed db_before db_after before_status_lookup after_status_lookup datoms then [ k "tasks" ]
     else [])
  @ task_attribute_keys before_status_lookup after_status_lookup datoms
  @ display_property_keys db_before db_after datoms
  @ (if property_config_changed db_before db_after datoms then
       [ k "property-config" ]
     else [])
  @ bidirectional_keys db_before db_after datoms touched_entity_ids
  @ view_keys db_before db_after touched_entity_ids
  @ class_membership_keys db_before db_after datoms
  @ updated_scope_keys db_after datoms
  @ (if class_tree_changed then [ k "class-tree" ] else [])
  @ ref_target_keys db_before db_after datoms
  @ (if ref_scope_changed then [ k "ref-scope" ] else [])
  |> Sync_state.distinct_by Fun.id

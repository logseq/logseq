(* :thread-api/get-render-snapshots — port of
   src/main/frontend/worker/handler/render_resource/{common,basic,property,
   query,view,engine}.cljs.

   Endpoint registration is explicit in init (); Worker_core.init calls
   Render_resource.init ().
*)

open Datascript


(* cljs fail!/handler fail — Dispatcher.Exn_info carries (message, data) *)
let fail msg data = raise (Dispatcher.Exn_info (msg, data))

(* runtime context passed to renderers — cljs {:repo repo} *)
type runtime = { repo : string option }

(* ==================== common.cljs ==================== *)

(* cljs ::watch-all sentinel vs a set of watch keys. *)
type watch =
  | Watch_all
  | Watch_keys of Wire.t list

let wkey (parts : Wire.t list) : Wire.t = Wire.Array parts
let wk1 (tag : string) (a : Wire.t) : Wire.t = wkey [ Wire.keyword tag; a ]
let watch_entity (u : string) : Wire.t = wk1 "entity" (Wire.Uuid u)
let watch_attr (a : string) : Wire.t = wk1 "attr" (Wire.keyword a)
let watch_union (a : watch) (b : watch) : watch =
  match a, b with
  | Watch_all, _ | _, Watch_all -> Watch_all
  | Watch_keys xs, Watch_keys ys -> Watch_keys (xs @ ys)

let watch_unions (ws : watch list) : watch =
  List.fold_left watch_union (Watch_keys []) ws

let watch_of_ents (uuids : string list) : watch =
  Watch_keys (List.map watch_entity uuids)

(* invalid-resource-key-value — fn? cannot appear on the wire; entities
   arrive as the datascript/Entity tag used elsewhere in this lib. *)
let rec invalid_resource_key_value (v : Wire.t) : Wire.t option =
  match v with
  | Wire.Tagged ("datascript/Entity", _) -> Some (Wire.keyword "entity")
  | Wire.Map kvs ->
      List.find_map
        (fun (k, x) ->
          match invalid_resource_key_value k with
          | Some _ as r -> r
          | None -> invalid_resource_key_value x)
        kvs
  | Wire.Array xs | Wire.List xs | Wire.Set xs ->
      List.find_map invalid_resource_key_value xs
  | _ -> None

let require_shape ~(shape : string) ~(size : int) (key : Wire.t list) : unit =
  match key with
  | Wire.Keyword tag :: _ when tag = shape && List.length key = size -> ()
  | _ ->
      fail "Invalid renderer resource key"
        [ (Wire.keyword "resource-key", Wire.Array key)
        ; (Wire.keyword "expected-tag", Wire.keyword shape)
        ; (Wire.keyword "expected-size", Wire.Int size) ]

let require_uuid (label : string) (v : Wire.t) : string =
  match v with
  | Wire.Uuid u -> u
  | _ -> fail "Invalid renderer resource UUID" [ (Wire.keyword label, v) ]

let entity_by_uuid db (label : string) (uuid : string) : entity =
  match entity db (Lookup_ref ("block/uuid", Uuid uuid)) with
  | Some e -> e
  | None -> fail "Missing renderer resource entity" [ (Wire.keyword label, Wire.Uuid uuid) ]

let entity_uuid_opt db (eid : entity_id) : string option =
  match Render_snapshot.eavt_scalar db eid "block/uuid" with
  | Some (Uuid u) -> Some u
  | _ -> None

let entity_uuid db (eid : entity_id) : string =
  match entity_uuid_opt db eid with
  | Some u -> u
  | None -> fail "Renderer resource row has no UUID" [ (Wire.keyword "db-id", Wire.Int eid) ]

let basis_rev db = Render_snapshot.render_basis_rev db

(* {uuid -> block-wire} -> {[:block uuid] {:value block}} *)
let block_slots (blocks : (Wire.t * Wire.t) list) : (Wire.t * Wire.t) list =
  List.map
    (fun (u, b) -> (wkey [ Wire.keyword "block"; u ], Wire.Map [ (Wire.keyword "value", b) ]))
    blocks

let items_wire (rows : Endpoint_block.membership_child list) : Wire.t =
  Wire.Array
    (List.map
       (fun (r : Endpoint_block.membership_child) ->
         Wire.Array
           [ Wire.Uuid r.mc_uuid; Endpoint_block.order_wire r.mc_order ])
       rows)

(* {uuid -> {:parent-tx-id :items}} -> {[:children uuid] {:tx-id :items}} *)
let children_slots
    (children : (string * (int * Endpoint_block.membership_child list)) list)
    : (Wire.t * Wire.t) list =
  List.map
    (fun (u, (tx_id, rows)) ->
      ( wkey [ Wire.keyword "children"; Wire.Uuid u ]
      , Wire.Map [ (Wire.keyword "tx-id", Wire.Int tx_id); (Wire.keyword "items", items_wire rows) ]
      ))
    children

(* ==================== helpers ==================== *)

let uuid_of (e : entity) : string =
  match Ldb.value e "block/uuid" with
  | Some (Uuid u) -> u
  | _ -> invalid_arg "entity missing block/uuid"

(* ==================== basic.cljs ==================== *)

(* select-keys over an entity-plus entity; db/id comes from the entity
   record, and :block/title / :block/raw-title go through the entity-plus
   lookups (id-ref resolution / journal title). *)
let sidebar_page_summary (page : entity) : Wire.t =
  let get a =
    match a with
    | "block/title" ->
        Option.map (fun s -> String s) (Db_content.block_title page)
    | "block/raw-title" -> Ldb.raw_title page.db page
    | _ -> Ldb.value page a
  in
  let pairs =
    List.filter_map
      (fun a ->
        match get a with
        | Some v -> Some (Wire.keyword a, Ds_wire.transit_of_value v)
        | None -> None)
      [ "block/uuid"; "block/title"; "block/raw-title"; "block/name"
      ; "block/journal-day"; "logseq.property/icon"; "logseq.property.asset/type" ]
  in
  let pairs = (Wire.keyword "db/id", Wire.Int page.id) :: pairs in
  let tags =
    Ldb.ref_ents page "block/tags"
    |> List.map (fun (tag : entity) ->
           Wire.Map
             (List.filter_map
                (fun a ->
                  match a with
                  | "db/id" -> Some (Wire.keyword a, Wire.Int tag.id)
                  | _ -> (
                      match Ldb.value tag a with
                      | Some v -> Some (Wire.keyword a, Ds_wire.transit_of_value v)
                      | None -> None))
                [ "db/id"; "db/ident"; "logseq.property/icon" ]))
  in
  Wire.Map
    (if tags = [] then pairs else pairs @ [ (Wire.keyword "block/tags", Wire.Array tags) ])

let favorites_page_name = "$$$favorites"

let favorites_page db : entity =
  match Ldb.get_page db (String favorites_page_name) with
  | Some p -> p
  | None -> fail "Missing favorites page" []

let favorite_targets db : entity list =
  let page = favorites_page db in
  Ldb.get_page_blocks db page.id
  (* ldb/sort-by-order on pulled blocks *)
  |> List.sort (fun (a : pulled_entity) (b : pulled_entity) ->
         let ord p =
           match List.assoc_opt (Keyword "block/order") p.pulled_attrs with
           | Some (Pulled_scalar (String s)) -> s
           | _ -> ""
         in
         String.compare (ord a) (ord b))
  |> List.filter_map (fun (p : pulled_entity) ->
         match List.assoc_opt (Keyword "block/link") p.pulled_attrs with
         | Some (Pulled_entity t) -> Ldb.ent_of_id db t.pulled_id
         | Some (Pulled_scalar (Ref id)) -> Ldb.ent_of_id db id
         | Some (Pulled_scalar (Int64 id)) -> (
             match Datascript.Util.int64_to_int id with
             | Some id -> Ldb.ent_of_id db id
             | None -> None)
         | _ -> None)
  (* A page can be linked by more than one favorite block, e.g. after
     importing an OG config.edn that listed it as both `foo` and `Foo`
     (master #8596). Keep the first ordered link. *)
  |> List.fold_left
       (fun (seen, rev_targets) (e : entity) ->
         if Hashtbl.mem seen e.id then (seen, rev_targets)
         else begin
           Hashtbl.replace seen e.id ();
           (seen, e :: rev_targets)
         end)
       (Hashtbl.create 7, [])
  |> snd
  |> List.rev
  |> List.filter (fun (e : entity) -> not (Ldb.recycled e))

let render_favorites db _key _runtime =
  let page_uuid = uuid_of (favorites_page db) in
  let targets = favorite_targets db in
  ( watch_union
      (Watch_keys [ wk1 "children" (Wire.Uuid page_uuid); watch_attr "block/link" ])
      (watch_of_ents (List.map uuid_of targets))
  , Wire.Array (List.map sidebar_page_summary targets) )

let render_favorite_status db key _runtime =
  let page_uuid = require_uuid "page-uuid" (List.nth key 1) in
  let fav_uuid = uuid_of (favorites_page db) in
  ( Watch_keys [ wk1 "children" (Wire.Uuid fav_uuid); watch_attr "block/link" ]
  , Wire.Bool
      (List.exists (fun (t : entity) -> uuid_of t = page_uuid)
         (favorite_targets db)) )

let render_recent_pages db key _runtime =
  let page_ids =
    match List.nth key 1 with
    | Wire.Array ids
      when List.for_all (function Wire.Int _ -> true | _ -> false) ids ->
        List.map (function Wire.Int i -> i | _ -> 0) ids
    | v -> fail "Invalid recent page IDs" [ (Wire.keyword "page-ids", v) ]
  in
  let pages =
    page_ids
    |> List.fold_left (fun acc id -> if List.mem id acc then acc else acc @ [ id ]) []
    |> (fun l -> if List.length l > 20 then List.filteri (fun i _ -> i < 20) l else l)
    |> List.filter_map (fun id -> Ldb.ent_of_id db id)
    |> List.filter (fun e -> Ldb.is_page e)
    |> List.filter (fun e -> not (Ldb.hidden e))
    |> List.filter (fun (e : entity) ->
           not
             ((Ldb.is_property e
               && Ldb.value e "logseq.property/hide?" = Some (Bool true))
              || (match Ldb.string_value e "block/title" with
                  | Some t -> Unicode.trim t = ""
                  | None -> true)))
  in
  ( watch_of_ents (List.map uuid_of pages)
  , Wire.Array (List.map sidebar_page_summary pages) )

let render_page_identity db key _runtime =
  let lookup =
    match List.nth key 1 with
    | (Wire.Uuid _) as v -> v
    | Wire.String s when Unicode.trim s <> "" -> Wire.String s
    | v -> fail "Invalid page identity lookup" [ (Wire.keyword "lookup", v) ]
  in
  let watch_lookup =
    match lookup with
    | Wire.String s -> Wire.String (Ldb.page_name_sanity_lc s)
    | v -> v
  in
  ( Watch_keys [ wk1 "page-lookup" watch_lookup ]
  , match Ldb.get_page db (Ds_wire.value_of_transit lookup) with
    | Some p -> Wire.Uuid (uuid_of p)
    | None -> Wire.Nil )

(* entity-title — cljs qualified-keyword? on the lookup ident *)
let wire_qualified_keyword = function
  | Wire.Keyword s -> (
      match String.rindex_opt s '/' with
      | Some i when i > 0 -> true
      | _ -> false)
  | _ -> false

let render_entity_title db key _runtime =
  let ident = List.nth key 1 in
  if not (wire_qualified_keyword ident) then
    fail "Invalid entity title lookup" [ (Wire.keyword "ident", ident) ];
  let entity =
    match ident with
    | Wire.Keyword s -> Ldb.ent_of_ref db (Ident s)
    | _ -> None
  in
  let watch =
    match Option.bind entity (fun e -> Ldb.value e "block/uuid") with
    | Some (Uuid u) -> [ wk1 "attr" (Wire.keyword "db/ident"); watch_entity u ]
    | _ -> [ wk1 "attr" (Wire.keyword "db/ident") ]
  in
  let value =
    match Option.bind entity (fun e -> Ldb.value e "block/title") with
    | Some v -> Ds_wire.transit_of_value v
    | None -> Wire.Nil
  in
  (Watch_keys watch, value)

let render_page_preview_source db key _runtime =
  let page_uuid = require_uuid "page-uuid" (List.nth key 1) in
  let page = entity_by_uuid db "page-uuid" page_uuid in
  let source =
    match Ldb.get_alias_source_page db page.id with
    | Some s -> s
    | None -> page
  in
  ( Watch_keys [ watch_entity page_uuid; watch_attr "block/alias" ]
  , Wire.Uuid (entity_uuid db source.id) )

(* breadcrumb-ref-titles — moved to Block_breadcrumb (cljs handler
   move); covers title-embedded [[uuid]] refs transitively. *)

let empty_block_breadcrumb block_uuid =
  Wire.Map
    [ (Wire.keyword "target-uuid", Wire.Uuid block_uuid)
    ; (Wire.keyword "ancestor-uuids", Wire.Array [])
    ; (Wire.keyword "ancestors", Wire.Array [])
    ; (Wire.keyword "ref-titles", Wire.Map []) ]

let render_block_breadcrumb db key _runtime =
  let block_uuid = require_uuid "block-uuid" (List.nth key 1) in
  (match List.nth key 2 with
   | Wire.Int n when n > 0 -> ()
   | v -> fail "Invalid breadcrumb load depth" [ (Wire.keyword "load-depth", v) ]);
  let load_depth =
    match List.nth key 2 with Wire.Int n -> n | _ -> 0
  in
  match entity db (Lookup_ref ("block/uuid", Uuid block_uuid)) with
  | None ->
      ( Watch_keys [ watch_entity block_uuid ]
      , empty_block_breadcrumb block_uuid )
  | Some block ->
      let crumbs =
        Block_breadcrumb.block_breadcrumb ~depth:load_depth db
          (Entity_view.of_entity block)
      in
      let crumb_uuid (crumb : (attr * value) list) =
        match List.assoc_opt "block/uuid" crumb with
        | Some (Uuid u) -> u
        | _ ->
            fail "Invalid breadcrumb ancestor UUID"
              [ (Wire.keyword "block-uuid", Wire.Uuid block_uuid) ]
      in
      let ancestor_uuids = List.map crumb_uuid crumbs in
      let ref_titles =
        Block_breadcrumb.breadcrumb_ref_titles db
          ~nodes:[ Entity_view.of_entity block ]
          ~crumbs
      in
      let watch_uuids =
        block_uuid :: ancestor_uuids
        @ List.map fst ref_titles
        |> List.filter (fun u -> u <> "")
      in
      ( Watch_keys
          (List.map watch_entity (List.sort_uniq String.compare watch_uuids))
      , Wire.Map
          [ (Wire.keyword "target-uuid", Wire.Uuid block_uuid)
          ; ( Wire.keyword "ancestor-uuids"
            , Wire.Array (List.map (fun u -> Wire.Uuid u) ancestor_uuids) )
          ; ( Wire.keyword "ancestors"
            , Wire.Array
                (List.map
                   (fun (crumb : (attr * value) list) ->
                     Wire.Map
                       (List.map
                          (fun (a, v) -> (Wire.keyword a, Ds_wire.transit_of_value v))
                          crumb))
                   crumbs) )
          ; ( Wire.keyword "ref-titles"
            , Wire.Map
                (List.map
                   (fun (u, t) -> (Wire.Uuid u, Wire.String t))
                   ref_titles) ) ] )

let render_journals db _key _runtime =
  ( Watch_keys [ wkey [ Wire.keyword "journals" ] ]
  , Wire.Array
      (List.map (fun (j : entity) -> Wire.Uuid (uuid_of j))
         (List.of_seq (Ldb.get_latest_journals db))) )

let render_recycle_roots db _key _runtime =
  let cutoff_opt =
    if Ldb.get_key_value db "logseq.kv/graph-remote?" = Some (Bool true) then
      Some (Ldb.recycle_retention_cutoff (Time.now ()))
    else None
  in
  let roots =
    datoms db Aevt ~a:"logseq.property/deleted-at" ()
    |> Seq.filter_map (fun (d : datom) ->
           match d.v, cutoff_opt with
           | Int64 timestamp, Some cutoff when timestamp <= cutoff -> None
           | Int64 timestamp, _ -> Some (timestamp, d.e)
           | _, None -> Some (0L, d.e)
           | _, Some _ -> None)
    |> List.of_seq
    |> List.stable_sort (fun (a, _) (b, _) -> Int64.compare b a)
    |> List.filter_map (fun (_, eid) -> Ldb.ent_of_id db eid)
  in
  let root_uuids = List.map uuid_of roots in
  let canonical =
    Render_snapshot.canonical_blocks db (List.map (fun u -> Wire.Uuid u) root_uuids)
  in
  let blocks_by_uuid = Hashtbl.create (List.length root_uuids) in
  (match canonical with
   | Wire.Map kvs -> (
       match Plain_value.map_get "blocks" kvs with
       | Some (Wire.Map bm) ->
           List.iter
             (fun (k, v) ->
                match k with
                | Wire.Uuid u -> Hashtbl.replace blocks_by_uuid u v
                | _ -> ())
             bm
       | _ -> ())
   | _ -> ());
  ( Watch_keys [ wkey [ Wire.keyword "recycle-roots" ] ]
  , Wire.Array
      (List.map2
         (fun root u ->
           match Hashtbl.find_opt blocks_by_uuid u with
           | Some (Wire.Map fields) ->
               let can_restore = not (Ldb.is_page root) || Outliner_recycle.can_restore_page root in
               Wire.Map ((Wire.keyword "can-restore?", Wire.Bool can_restore) :: fields)
           | _ -> Wire.Nil)
         roots root_uuids) )

let render_property_choices db key _runtime =
  let property_uuid = require_uuid "property-uuid" (List.nth key 1) in
  let property = entity_by_uuid db "property-uuid" property_uuid in
  let dmap = Endpoint_property.display_property_map db property in
  let choices =
    match dmap with
    | Wire.Map kvs -> (
        match Plain_value.map_get "property/closed-values" kvs with
        | Some (Wire.Array xs) | Some (Wire.List xs) -> xs
        | _ -> [])
    | _ -> []
  in
  let choice_uuid c =
    match c with
    | Wire.Map kvs -> (
        match Plain_value.map_get "block/uuid" kvs with
        | Some (Wire.Uuid u) -> u
        | _ -> require_uuid "choice-uuid" c)
    | _ -> require_uuid "choice-uuid" c
  in
  ( Watch_keys
      ([ watch_entity property_uuid
       ; wk1 "property-membership" (Wire.keyword "block/closed-value-property") ]
       @ List.map (fun c -> watch_entity (choice_uuid c)) choices)
  , Wire.Array choices )

(* reaction/summarize over wire reaction maps. *)
let summarize_reactions (reactions : Wire.t list) (current_user_uuid : string option)
    : Wire.t =
  let groups : (string, (int * bool * string list)) Hashtbl.t = Hashtbl.create 17 in
  let order : string list ref = ref [] in
  let get_in_path m path =
    match m with
    | Wire.Map kvs -> (
        match path with
        | [ a; b ] -> (
            match Plain_value.map_get a kvs with
            | Some (Wire.Map inner) -> Plain_value.map_get b inner
            | _ -> None)
        | [ a ] -> Plain_value.map_get a kvs
        | _ -> None)
    | _ -> None
  in
  List.iter
    (fun (reaction : Wire.t) ->
      let emoji_id =
        match get_in_path reaction [ "logseq.property.reaction/emoji-id" ] with
        | Some (Wire.String s) -> Some s
        | _ -> None
      in
      match emoji_id with
      | Some emoji -> (
          let user_ref = get_in_path reaction [ "logseq.property/created-by-ref" ] in
          let by_me =
            match user_ref, current_user_uuid with
            | Some (Wire.Map inner), Some cu -> (
                match Plain_value.map_get "block/uuid" inner with
                | Some (Wire.Uuid u) -> u = cu
                | _ -> false)
            | _ -> false
          in
          let username =
            match user_ref with
            | Some (Wire.Map inner) -> (
                match Plain_value.map_get "block/title" inner with
                | Some (Wire.String t) -> Some t
                | _ -> None)
            | _ -> None
          in
          let count, reacted, usernames =
            Option.value (Hashtbl.find_opt groups emoji) ~default:(0, false, [])
          in
          if not (List.mem emoji !order) then order := !order @ [ emoji ];
          Hashtbl.replace groups emoji
            ( count + 1
            , reacted || by_me
            , match username with
              | Some u when not (List.mem u usernames) -> usernames @ [ u ]
              | _ -> usernames ) )
      | None -> ())
    reactions;
  let rows =
    List.map
      (fun emoji ->
        let count, reacted, usernames = Hashtbl.find groups emoji in
        (emoji, count, reacted, List.sort String.compare usernames))
      !order
    |> List.sort
         (fun (e1, c1, _, _) (e2, c2, _, _) ->
           match compare c2 c1 with 0 -> String.compare e1 e2 | x -> x)
  in
  Wire.Array
    (List.map
       (fun (emoji, count, reacted, usernames) ->
         Wire.Map
           [ (Wire.keyword "emoji-id", Wire.String emoji)
           ; (Wire.keyword "count", Wire.Int count)
           ; (Wire.keyword "reacted-by-me?", Wire.Bool reacted)
           ; ( Wire.keyword "usernames"
             , if usernames = [] then Wire.Nil
               else Wire.Array (List.map (fun u -> Wire.String u) usernames) )
           ])
       rows)

let render_block_reactions db key _runtime =
  let target_uuid = require_uuid "target-uuid" (List.nth key 1) in
  let current_user_uuid =
    match List.nth key 2 with
    | Wire.Uuid u -> Some u
    | Wire.Nil -> None
    | v -> fail "Invalid reaction user UUID" [ (Wire.keyword "current-user-uuid", v) ]
  in
  let target = entity_by_uuid db "target-uuid" target_uuid in
  let reactions = Endpoint_block.block_reactions db target.id in
  let reaction_list =
    match reactions with
    | Wire.Array xs | Wire.List xs -> xs
    | _ -> []
  in
  let creator_watch =
    List.filter_map
      (fun (r : Wire.t) ->
        match r with
        | Wire.Map kvs -> (
            match Plain_value.map_get "logseq.property/created-by-ref" kvs with
            | Some (Wire.Map inner) -> (
                match Plain_value.map_get "block/uuid" inner with
                | Some (Wire.Uuid u) -> Some (watch_entity u)
                | _ -> None)
            | _ -> None)
        | _ -> None)
      reaction_list
  in
  ( Watch_keys (wk1 "reactions" (Wire.Uuid target_uuid) :: creator_watch)
  , summarize_reactions reaction_list current_user_uuid )

let render_block_ref_count db key _runtime =
  let block_uuid = require_uuid "block-uuid" (List.nth key 1) in
  let block = entity_by_uuid db "block-uuid" block_uuid in
  ( Watch_keys [ wk1 "refs" (Wire.Uuid block_uuid) ]
  , Wire.Int
      (if Ldb.is_property block then 0
       else Db_view.get_block_refs_count db block.id) )

let block_ref_counts_batch_limit = 100

let render_block_ref_counts db key _runtime =
  let uuid_values =
    match List.nth_opt key 1 with
    | Some (Wire.Array xs) | Some (Wire.List xs) -> xs
    | _ ->
        fail "Invalid block-ref-counts UUIDs"
          [ (Wire.keyword "resource-key", Wire.Array key) ]
  in
  if List.length uuid_values > block_ref_counts_batch_limit then
    fail "Too many block-ref-counts UUIDs"
      [ (Wire.keyword "count", Wire.Int (List.length uuid_values))
      ; (Wire.keyword "limit", Wire.Int block_ref_counts_batch_limit) ];
  let block_uuids = List.map (require_uuid "block-uuid") uuid_values in
  let counts, watch_keys =
    List.split
      (List.map
         (fun block_uuid ->
           match entity db (Lookup_ref ("block/uuid", Uuid block_uuid)) with
           | Some block ->
               let count =
                 if Ldb.is_property block then 0
                 else Db_view.get_block_refs_count db block.id
               in
               ( (Wire.Uuid block_uuid, Wire.Int count)
               , wk1 "refs" (Wire.Uuid block_uuid) )
           | None ->
               (* Snapshot requests can outlive a row while rebase rebinds or
                  deletes its entity. A missing row has no countable references;
                  watch the entity key so the value reloads if it materializes. *)
               ( (Wire.Uuid block_uuid, Wire.Int 0)
               , watch_entity block_uuid ))
         block_uuids)
  in
  (Watch_keys watch_keys, Wire.Map counts)

(* Linked-reference membership and reference-count labels share one
   conservative dependency declaration. The owner entity covers alias, filter
   and include/exclude attributes; the attribute keys cover incoming references,
   ancestor chains, hidden state, class tags, and reference-count titles.
   View-specific ordering, grouping and filter keys are added separately. *)
let linked_reference_watch_keys owner_uuid (owner : entity) : Wire.t list =
  let attrs =
    [ "block/title"; "block/refs"; "block/page"; "block/parent"; "block/tags"
    ; "db/ident"; "logseq.property/view-for"
    ; "logseq.property/hide?"; "logseq.property/deleted-at" ]
    @ (match Ldb.ident_of owner with Some ident -> [ ident ] | None -> [])
  in
  watch_entity owner_uuid :: wk1 "refs" (Wire.Uuid owner_uuid)
  :: wkey [ Wire.keyword "ref-scope" ] :: List.map watch_attr attrs

let render_linked_ref_pages_count db key _runtime =
  let owner_uuid = require_uuid "owner-uuid" (List.nth key 1) in
  let owner = entity_by_uuid db "owner-uuid" owner_uuid in
  let linked = Db_view.get_linked_references db owner.id () in
  let counts =
    match linked.ref_pages_count with
    | Some (Some counts) ->
        List.map
          (fun ((eid, title), count) ->
             match title with
             | Some title when count > 0 ->
                 Wire.Array [ Wire.Int eid; Wire.String title; Wire.Int count ]
             | _ ->
                 fail "Invalid linked reference page count"
                   [ (Wire.keyword "owner-uuid", Wire.Uuid owner_uuid) ])
          counts
    | Some None -> []
    | None ->
        fail "Missing linked reference page counts"
          [ (Wire.keyword "owner-uuid", Wire.Uuid owner_uuid) ]
  in
  ( Watch_keys (linked_reference_watch_keys owner_uuid owner)
  , Wire.Map [ (Wire.keyword "ref-pages-count", Wire.Array counts) ] )

(* unlinked-reference-exists? — needs full-text search (Render_deps hook). *)
let unlinked_reference_exists db repo (id : entity_id) : bool =
  let titles, matches, eligible = Db_view.unlinked_reference_query db id in
  let candidate_matches ~uuid =
    match find_datom db Avet ~a:"block/uuid" ~v:(Uuid uuid) () with
    | Some uuid_datom -> (
        match Seq.uncons (datoms db Eavt ~e:uuid_datom.e ~a:"block/title" ()) with
        | Some (title_datom, _) -> (
            match title_datom.v with
            | String title -> matches uuid_datom.e title && eligible uuid_datom.e
            | _ -> false)
        | None -> false)
    | None -> false
  in
  let entity_matches (cand : entity) =
    match Ldb.string_value cand "block/title" with
    | Some title -> matches cand.id title && eligible cand.id
    | None -> false
  in
  List.exists (fun title ->
    match Render_deps.search_substring_blocks ~repo ~db title 100 ~matches:candidate_matches with
    | Some found -> found
    | None -> List.exists entity_matches (Render_deps.search_blocks ~repo ~db title 100))
    titles

let render_block_unlinked_ref_exists db key runtime =
  let block_uuid = require_uuid "block-uuid" (List.nth key 1) in
  let block = entity_by_uuid db "block-uuid" block_uuid in
  ( Watch_keys []
  , Wire.Bool
      (unlinked_reference_exists db
         (Option.value runtime.repo ~default:"")
         block.id) )

(* block-comment-threads — get-comment-threads-for-block inlined:
   find live Comments-class children of the block's comments area(s). *)
let get_comment_threads_for_block db (block_uuid : string) : Wire.t list =
  let rows =
    Ds_timed.q_string ~caller:__FUNCTION__ db
      ~inputs:[ Arg_scalar (Result_value (Uuid block_uuid)) ]
      "[:find [?comments-area ...] \
        :in $ ?block-uuid \
        :where \
        [?block :block/uuid ?block-uuid] \
        [?comments-area :logseq.property.comments/blocks ?block] \
        [?comments-area :block/tags :logseq.class/Comments] \
        [(missing? $ ?comments-area :logseq.property/deleted-at)]]"
  in
  List.filter_map
    (function
      | [ Result_entity id ] -> (
          match Ldb.ent_of_id db id with
          | Some e -> Endpoint_comment.block_map_with_children db e
          | None -> None)
      | _ -> None)
    rows

let pulled_order (m : Wire.t) : string =
  match m with
  | Wire.Map kvs -> (
      match Plain_value.map_get "block/order" kvs with
      | Some (Wire.String s) -> s
      | _ -> "")
  | _ -> ""

let render_block_comment_threads db key _runtime =
  let block_uuid = require_uuid "block-uuid" (List.nth key 1) in
  ignore (entity_by_uuid db "block-uuid" block_uuid);
  let threads =
    get_comment_threads_for_block db block_uuid
    |> List.sort (fun a b -> String.compare (pulled_order a) (pulled_order b))
    |> List.map (fun m ->
           match m with
           | Wire.Map kvs -> (
               match Plain_value.map_get "block/uuid" kvs with
               | Some (Wire.Uuid u) -> Wire.Uuid u
               | _ -> fail "Invalid renderer resource UUID"
                        [ (Wire.keyword "comment-thread-uuid", Wire.Nil) ])
           | _ -> fail "Invalid renderer resource UUID"
                    [ (Wire.keyword "comment-thread-uuid", m) ])
  in
  ( Watch_keys [ wk1 "comments" (Wire.Uuid block_uuid) ]
  , Wire.Array threads )

(* direct-child-entities — children uuids of direct-children-membership *)
let direct_child_entities db (uuid : string) : entity list =
  match Endpoint_block.direct_children_membership db uuid with
  | Wire.Map kvs -> (
      match Plain_value.map_get "items" kvs with
      | Some (Wire.Array items) | Some (Wire.List items) ->
          List.map
            (fun item ->
              match item with
              | Wire.Array (Wire.Uuid u :: _) -> entity_by_uuid db "child-uuid" u
              | _ -> fail "Invalid renderer resource UUID" [ (Wire.keyword "child-uuid", item) ])
            items
      | _ -> [])
  | _ -> []

let comment_thread (e : entity) : bool =
  List.exists
    (fun (t : entity) -> Ldb.ident_of t = Some "logseq.class/Comments")
    (Ldb.ref_ents e "block/tags")

let comment_author_title (comment_block : entity) : Wire.t =
  match Ldb.ref_ent comment_block "logseq.property/created-by-ref" with
  | Some author -> (
      match Ldb.string_value author "block/title" with
      | Some t when Unicode.trim t <> "" -> Wire.String (Unicode.trim t)
      | _ -> Wire.Nil)
  | None -> Wire.Nil

let comment_author_uuid db (comment_block : entity) : string option =
  match Ldb.ref_ent comment_block "logseq.property/created-by-ref" with
  | Some author -> Some (entity_uuid db author.id)
  | None -> None

let render_block_comment_summary db key _runtime =
  let thread_uuid = require_uuid "thread-uuid" (List.nth key 1) in
  let thread = entity_by_uuid db "thread-uuid" thread_uuid in
  if not (comment_thread thread) then
    fail "Renderer resource entity is not a comment thread"
      [ (Wire.keyword "thread-uuid", Wire.Uuid thread_uuid) ];
  let comments = direct_child_entities db thread_uuid in
  (* epoch-ms reads back as Int64/Float; Instant only for legacy
     ~t-decoded data *)
  let created_at_ms (e : entity) : int64 option =
    match Ldb.value e "block/created-at" with
    | Some (Int64 n) -> Some n
    | Some (Float f) -> Some (Int64.of_float f)
    | Some (Instant ms) -> Some ms
    | None -> None
    | Some v ->
        fail "Invalid comment creation time"
          [ ( Wire.keyword "comment-uuid"
            , Option.value
                (Option.map (fun u -> Wire.Uuid u)
                   (match Ldb.value e "block/uuid" with
                    | Some (Uuid u) -> Some u
                    | _ -> None))
                ~default:Wire.Nil )
          ; (Wire.keyword "created-at", Ds_wire.transit_of_value v) ]
  in
  List.iter (fun c -> ignore (created_at_ms c)) comments;
  let sorted =
    List.sort
      (fun (a : entity) (b : entity) ->
        Int64.compare
          (Option.value (created_at_ms a) ~default:Int64.zero)
          (Option.value (created_at_ms b) ~default:Int64.zero))
      comments
  in
  let latest = match List.rev sorted with l :: _ -> Some l | [] -> None in
  let watch_uuids =
    thread_uuid
    :: List.map (fun (c : entity) -> entity_uuid db c.id) comments
    @ List.filter_map (comment_author_uuid db) comments
  in
  ( Watch_keys
      (wk1 "children" (Wire.Uuid thread_uuid)
       :: List.map watch_entity (List.sort_uniq String.compare watch_uuids))
  , Wire.Map
      [ (Wire.keyword "count", Wire.Int (List.length comments))
      ; ( Wire.keyword "latest-author"
        , match latest with
          | Some l -> comment_author_title l
          | None -> Wire.Nil )
      ; ( Wire.keyword "latest-created-at"
        , match latest with
          | Some l -> (
              match Ldb.value l "block/created-at" with
              | Some v -> Ds_wire.transit_of_value v
              | None -> Wire.Nil)
          | None -> Wire.Nil ) ] )

let render_block_task_time db key _runtime =
  let block_uuid = require_uuid "block-uuid" (List.nth key 1) in
  let block = entity_by_uuid db "block-uuid" block_uuid in
  let now_ms = Time.now () in
  let history_items, seconds =
    match Endpoint_query.task_spent_time_impl db block.id now_ms with
    | Wire.Array [ Wire.Array items; Wire.Int s ] -> (items, s)
    | _ -> ([], 0)
  in
  ( Watch_keys [ wk1 "task-time" (Wire.Uuid block_uuid) ]
  , Wire.Map
      [ ( Wire.keyword "history"
        , Wire.Array
            (List.map
               (fun item ->
                 match item with
                 | Wire.Map kvs ->
                     Wire.Map
                       [ ( Wire.keyword "created-at"
                         , Option.value
                             (Plain_value.map_get "block/created-at" kvs)
                             ~default:Wire.Nil )
                       ; ( Wire.keyword "status-uuid"
                         , Wire.Uuid
                             (require_uuid "status-uuid"
                                (Option.value
                                   (Plain_value.map_get
                                      "logseq.property.history/ref-value-uuid"
                                      kvs)
                                   ~default:Wire.Nil)) ) ]
                 | _ -> item)
               history_items) )
      ; (Wire.keyword "seconds", Wire.Int seconds) ] )

let render_route_block db key _runtime =
  let page_lookup =
    match List.nth key 1 with
    | Wire.String s when Unicode.trim s <> "" -> s
    | v -> fail "Invalid route page lookup" [ (Wire.keyword "page-lookup", v) ]
  in
  let route_name =
    match List.nth key 2 with
    | Wire.String s when Unicode.trim s <> "" -> s
    | v -> fail "Invalid block route name" [ (Wire.keyword "route-name", v) ]
  in
  let normalized = Ldb.page_name_sanity_lc page_lookup in
  let resolution = Db_content.block_route_resolution db (String page_lookup) route_name in
  let page_uuid, block_uuid, referenced =
    match resolution with
    | Some { Db_content.page; candidates; block } ->
        let block_uuid =
          match block with
          | Some b -> Some (entity_uuid db b.id)
          | None -> None
        in
        let referenced =
          List.concat_map
            (fun (c : entity) ->
              Ldb.ref_ents c "block/tags" @ Ldb.ref_ents c "block/refs")
            candidates
          |> List.map (fun (r : entity) -> entity_uuid db r.id)
        in
        (Some (uuid_of page), block_uuid, referenced)
    | None -> (None, None, [])
  in
  ( (match page_uuid with
     | Some pu ->
         Watch_keys
           (wk1 "page-lookup" (Wire.String normalized)
            :: watch_entity pu
            :: wk1 "route-page" (Wire.Uuid pu)
            :: List.map watch_entity
                 (List.sort_uniq String.compare referenced))
     | None -> Watch_keys [ wk1 "page-lookup" (Wire.String normalized) ])
  , match block_uuid with Some u -> Wire.Uuid u | None -> Wire.Nil )

let tagged_with_page (child : entity) (page_id : entity_id) : bool =
  List.exists (fun (t : entity) -> t.id = page_id) (Ldb.ref_ents child "block/tags")

let render_page_membership db key _runtime =
  let page_uuid = require_uuid "page-uuid" (List.nth key 1) in
  let page = entity_by_uuid db "page-uuid" page_uuid in
  let membership_kind = List.nth key 2 in
  let children = direct_child_entities db page_uuid in
  match membership_kind with
  | Wire.Keyword "class" ->
      require_shape ~shape:"page-membership" ~size:3 key;
      ( Watch_keys
          [ watch_entity page_uuid
          ; wk1 "children" (Wire.Uuid page_uuid)
          ; wk1 "class-membership" (Wire.Uuid page_uuid) ]
      , Wire.Array
          (List.filter_map
             (fun (c : entity) ->
               if Ldb.is_class page && tagged_with_page c page.id then None
               else Some (Wire.Uuid (uuid_of c)))
             children) )
  | Wire.Keyword "property" ->
      require_shape ~shape:"page-membership" ~size:3 key;
      if not (Ldb.is_property page) then
        fail "Page membership target is not a property"
          [ (Wire.keyword "page-uuid", Wire.Uuid page_uuid) ];
      let property_ident =
        match Ldb.ident_of page with
        | Some i -> i
        | None -> fail "Invalid view" [ (Wire.keyword "page-uuid", Wire.Uuid page_uuid) ]
      in
      ( Watch_keys
          [ watch_entity page_uuid
          ; wk1 "children" (Wire.Uuid page_uuid)
          ; wk1 "property-membership" (Wire.keyword property_ident) ]
      , Wire.Array
          (List.filter_map
             (fun (c : entity) ->
               match Endpoint_property.entity_direct_value db c.id property_ident with
               | Some _ -> None
               | None -> Some (Wire.Uuid (uuid_of c)))
             children) )
  | Wire.Keyword "quick-add" ->
      require_shape ~shape:"page-membership" ~size:4 key;
      (match Ldb.string_value page "block/title" with
       | Some t when t = Ldb.quick_add_page_name -> ()
       | _ ->
           fail "Page membership target is not quick add"
             [ (Wire.keyword "page-uuid", Wire.Uuid page_uuid) ]);
      let current_user_uuid = require_uuid "current-user-uuid" (List.nth key 3) in
      let current_user = entity_by_uuid db "current-user-uuid" current_user_uuid in
      ( Watch_keys
          [ watch_entity page_uuid
          ; wk1 "children" (Wire.Uuid page_uuid)
          ; watch_attr "logseq.property/created-by-ref" ]
      , Wire.Array
          (List.filter_map
             (fun (c : entity) ->
               match
                 Endpoint_property.entity_direct_value db c.id
                   "logseq.property/created-by-ref"
               with
               | None -> Some (Wire.Uuid (uuid_of c))
               | Some (Ref id) ->
                   if id = current_user.id then Some (Wire.Uuid (uuid_of c))
                   else None
               | Some (Int64 id) ->
                   if Int64.equal id (Int64.of_int current_user.id)
                   then Some (Wire.Uuid (uuid_of c))
                   else None
               | Some _ -> None)
             children) )
  | k ->
      fail "Unsupported page membership kind"
        [ (Wire.keyword "membership-kind", k); (Wire.keyword "resource-key", Wire.Array key) ]

(* ==================== property.cljs ==================== *)

let display_context_keys =
  [ "gallery-view?"; "page-title?"; "tag-dialog?"
  ; "publishing?"; "state-hide-empty-properties?"; "show-empty-and-hidden-properties?" ]

let require_display_context (context : Wire.t) : (string * bool) list =
  let invalid () =
    fail "Invalid block display properties context" [ (Wire.keyword "context", context) ]
  in
  match context with
  | Wire.Map kvs when List.length kvs = List.length display_context_keys ->
      List.map (fun key ->
          match List.assoc_opt (Wire.Keyword key) kvs with
          | Some (Wire.Bool value) -> key, value
          | _ -> invalid ())
        display_context_keys
  | _ -> invalid ()

(* normalize-entity-value — returns (normalized wire, uuid list) *)
let rec normalize_entity_value (v : Wire.t) : Wire.t * string list =
  match v with
  | Wire.Map kvs -> (
      match Plain_value.map_get "block/uuid" kvs with
      | Some (Wire.Uuid u) -> (Wire.Uuid u, [ u ])
      | _ ->
          fail "Renderer property value has no UUID" [ (Wire.keyword "value", v) ])
  | Wire.Set xs ->
      let items, uuids = normalize_coll xs in
      (Wire.Set items, uuids)
  | Wire.Array xs | Wire.List xs ->
      let items, uuids = normalize_coll xs in
      (Wire.Array items, uuids)
  | _ -> (v, [])

and normalize_coll (xs : Wire.t list) : Wire.t list * string list =
  List.fold_left
    (fun (items, uuids) x ->
      let x', u' = normalize_entity_value x in
      (items @ [ x' ], uuids @ u'))
    ([], []) xs

let normalize_display_property_row (row : Wire.t) : Wire.t * Wire.t list =
  match row with
  | Wire.Map kvs ->
      let property =
        Option.value (Plain_value.map_get "property" kvs) ~default:Wire.Nil
      in
      let value = Option.value (Plain_value.map_get "value" kvs) ~default:Wire.Nil in
      let property_uuid =
        match property with
        | Wire.Map pkvs ->
            require_uuid "property-uuid"
              (Option.value (Plain_value.map_get "block/uuid" pkvs)
                 ~default:Wire.Nil)
        | _ -> require_uuid "property-uuid" property
      in
      let property_ident =
        match property with
        | Wire.Map pkvs -> (
            match Plain_value.map_get "db/ident" pkvs with
            | Some (Wire.Keyword _ as i) -> i
            | _ ->
                fail "Renderer property has no ident"
                  [ (Wire.keyword "property-uuid", Wire.Uuid property_uuid) ])
        | _ ->
            fail "Renderer property has no ident"
              [ (Wire.keyword "property-uuid", Wire.Uuid property_uuid) ]
      in
      let closed_value_uuids =
        match property with
        | Wire.Map pkvs -> (
            match Plain_value.map_get "property/closed-values" pkvs with
            | Some (Wire.Array cvs) | Some (Wire.List cvs) ->
                List.map
                  (fun cv ->
                    match cv with
                    | Wire.Map ckvs ->
                        Wire.Uuid
                          (require_uuid "closed-value-uuid"
                             (Option.value
                                (Plain_value.map_get "block/uuid" ckvs)
                                ~default:Wire.Nil))
                    | _ ->
                        Wire.Uuid
                          (require_uuid "closed-value-uuid" cv))
                  cvs
            | _ -> [])
        | _ -> []
      in
      let normalized_value, value_uuids = normalize_entity_value value in
      let row' =
        Wire.Map
          ([ (Wire.keyword "property-uuid", Wire.Uuid property_uuid)
           ; (Wire.keyword "property-ident", property_ident)
           ; (Wire.keyword "value", normalized_value) ]
           @ if closed_value_uuids = [] then []
             else [ (Wire.keyword "closed-value-uuids", Wire.Array closed_value_uuids) ])
      in
      let watch =
        watch_entity property_uuid
        :: List.map watch_entity
             (value_uuids
              @ List.map (function Wire.Uuid u -> u | _ -> "") closed_value_uuids)
      in
      (row', watch)
  | _ -> fail "Invalid display property row" [ (Wire.keyword "row", row) ]

let normalize_display_property_rows (rows : Wire.t list) : Wire.t list * Wire.t list =
  List.fold_left
    (fun (rows', ws) row ->
      let r, w = normalize_display_property_row row in
      (rows' @ [ r ], ws @ w))
    ([], []) rows

let optional_entity_uuid label (v : Wire.t) : Wire.t =
  match v with
  | Wire.Nil -> Wire.Nil
  | Wire.Map kvs ->
      Wire.Uuid
        (require_uuid label
           (Option.value (Plain_value.map_get "block/uuid" kvs) ~default:Wire.Nil))
  | _ -> Wire.Uuid (require_uuid label v)

let render_block_display_properties db key _runtime =
  let block_uuid = require_uuid "block-uuid" (List.nth key 1) in
  let block = entity_by_uuid db "block-uuid" block_uuid in
  let ctx = require_display_context (List.nth key 2) in
  let cget k = List.assoc k ctx in
  let show_empty_and_hidden = cget "show-empty-and-hidden-properties?" in
  let result =
    Display_properties.display_properties db block
      ~gallery_view:(cget "gallery-view?")
      ~page_title:(cget "page-title?")
      ~tag_dialog:(cget "tag-dialog?")
      ~publishing:(cget "publishing?")
      ~state_hide_empty_properties:(cget "state-hide-empty-properties?")
      ~show_empty_and_hidden_properties:show_empty_and_hidden
  in
  let rows_of k =
    match result with
    | Wire.Map kvs -> (
        match Plain_value.map_get k kvs with
        | Some (Wire.Array xs) | Some (Wire.List xs) -> xs
        | _ -> [])
    | _ -> []
  in
  let full_properties, full_watch = normalize_display_property_rows (rows_of "full-properties") in
  let hidden_properties, hidden_watch =
    normalize_display_property_rows (rows_of "hidden-properties")
  in
  let result_get k =
    match result with
    | Wire.Map kvs -> Option.value (Plain_value.map_get k kvs) ~default:Wire.Nil
    | _ -> Wire.Nil
  in
  ( Watch_keys
      (wk1 "display-properties" (Wire.Uuid block_uuid)
       :: wkey [ Wire.keyword "class-tree" ]
       :: wkey [ Wire.keyword "property-config" ]
       :: wk1 "property-membership" (Wire.keyword "block/closed-value-property")
       :: (full_watch @ hidden_watch))
  , Wire.Map
      [ (Wire.keyword "full-properties", Wire.Array full_properties)
      ; (Wire.keyword "hidden-properties", Wire.Array hidden_properties)
      ; ( Wire.keyword "description-property-uuid"
        , optional_entity_uuid "description-property-uuid"
            (result_get "description-property") )
      ; ( Wire.keyword "class-properties-property-uuid"
        , optional_entity_uuid "class-properties-property-uuid"
            (result_get "class-properties-property") ) ] )

let render_block_bidirectional_properties db key _runtime =
  let block_uuid = require_uuid "block-uuid" (List.nth key 1) in
  let block = entity_by_uuid db "block-uuid" block_uuid in
  let groups = Ldb.get_bidirectional_properties db block.id in
  ( Watch_keys [ wk1 "bidirectional" (Wire.Uuid block_uuid) ]
  , Wire.Array
      (List.map
         (fun (g : Ldb.bidirectional_group) ->
           Wire.Map
             [ (Wire.keyword "class-uuid", Wire.Uuid (entity_uuid db g.class_.id))
             ; (Wire.keyword "title", Wire.String g.title)
             ; ( Wire.keyword "entity-uuids"
               , Wire.Array
                   (List.map (fun (e : entity) -> Wire.Uuid (entity_uuid db e.id))
                      g.entities) ) ])
         groups) )

(* ==================== query.cljs ==================== *)

(* copied transit<->query-form helpers (endpoint_query.ml privates) *)
let rec form_of_wire (t : Wire.t) : query_form =
  match t with
  | Wire.Nil -> QueryFormNil
  | Wire.Bool b -> QueryFormBool b
  | Wire.Int n -> QueryFormInt (Int64.of_int n)
  | Wire.Int64 n -> QueryFormInt n
  | Wire.Float f -> QueryFormFloat f
  | Wire.String s -> QueryFormString s
  | Wire.Binary s -> QueryFormString s
  | Wire.Keyword s -> QueryFormKeyword s
  | Wire.Symbol s -> QueryFormSymbol s
  | Wire.Big_int s ->
      (try QueryFormInt (Int64.of_string s)
       with _ -> QueryFormFloat (float_of_string s))
  | Wire.Big_decimal s -> QueryFormFloat (float_of_string s)
  | Wire.Date_ms ms ->
      QueryFormTagged ("inst", QueryFormString (Ds_wire.iso_of_ms ms))
  | Wire.Uuid s -> QueryFormTagged ("uuid", QueryFormString s)
  | Wire.Uri s -> QueryFormString s
  | Wire.Array xs -> QueryFormVector (List.map form_of_wire xs)
  | Wire.List xs -> QueryFormList (List.map form_of_wire xs)
  | Wire.Set xs -> QueryFormSet (List.map form_of_wire xs)
  | Wire.Map kvs ->
      QueryFormMap (List.map (fun (k, v) -> (form_of_wire k, form_of_wire v)) kvs)
  | Wire.Tagged (tag, rep) -> QueryFormTagged (tag, form_of_wire rep)

let rec value_of_form (f : query_form) : value =
  match f with
  | QueryFormNil -> Nil
  | QueryFormBool b -> Bool b
  | QueryFormInt n -> Int64 n
  | QueryFormFloat x -> Float x
  | QueryFormString s -> String s
  | QueryFormKeyword k -> Keyword k
  | QueryFormSymbol s -> Symbol s
  | QueryFormVector xs -> Vector (List.map value_of_form xs)
  | QueryFormList xs -> List (List.map value_of_form xs)
  | QueryFormSet xs -> Set (List.map value_of_form xs)
  | QueryFormMap kvs -> Map (List.map (fun (k, v) -> (value_of_form k, value_of_form v)) kvs)
  | QueryFormTagged ("uuid", QueryFormString s) ->
      Uuid (Datascript.Util.uuid_canonicalize s)
  | QueryFormTagged ("regex", QueryFormString s) -> Regex s
  | QueryFormTagged ("inst", QueryFormString s) ->
      (match Date_time_util.epoch_ms_of_iso s with
       | Some ms -> Instant ms
       | None -> String s)
  | QueryFormTagged (_, f) -> value_of_form f

(* cljs resolve-input passes values through unchanged — a keyword input is a
   keyword value, an eid a number. The engine equates Int64 with Ref when
   matching datom values, and resolves QValue keywords to attrs in attribute
   position. Result_attr/Result_entity inputs must not be used here: the
   engine drops them when the bound var is substituted into value position. *)
let result_arg (v : value) : query_arg = Arg_scalar (Result_value v)

let query_input_value (t : Wire.t) : value =
  match t with
  | Wire.String s when not (Page_ref.is_page_ref s) ->
      (match (try Some (Parser.read_edn s) with _ -> None) with
       | Some (QueryFormSymbol _) -> String s
       | Some _ when String.length s > 0 && s.[0] = '\\' -> String s
       | Some f -> value_of_form f
       | None -> String s)
  | t -> Ds_wire.value_of_transit t

let resolve_page_ref_equality (form : query_form) : query_form =
  let is_page_ref_str = function
    | QueryFormString s -> Page_ref.is_page_ref s
    | _ -> false
  in
  Db_query_dsl.postwalk
    (fun f ->
      match f with
      | QueryFormList [ QueryFormSymbol "="; left; right ]
          when is_page_ref_str left || is_page_ref_str right ->
          let page_reference, sym_f =
            if is_page_ref_str left then (left, right) else (right, left)
          in
          let name =
            match page_reference with
            | QueryFormString s ->
                let lowered = Unicode.lowercase s in
                (match Page_ref.get_page_name lowered with
                 | Some n -> n
                 | None -> lowered)
            | _ -> assert false
          in
          QueryFormList
            [ QueryFormSymbol "contains?"; sym_f; QueryFormString name ]
      | f -> f)
    form

let query_current_page_title (db : db) (ctx : (Wire.t * Wire.t) list) : string option =
  let get k = List.assoc_opt (Wire.Keyword k) ctx in
  match get "current-page-title" with
  | Some (Wire.String t) when Unicode.trim t <> "" -> Some t
  | _ ->
      let block_title =
        match get "current-block-uuid" with
        | Some v -> (
            match Ds_wire.value_of_transit v with
            | Uuid u -> (
                match entity db (Lookup_ref ("block/uuid", Uuid u)) with
                | Some block -> (
                    match Entity_refs.ref_ent block "block/page" with
                    | Some page -> Ldb.string_value page "block/title"
                    | None -> None)
                | None -> None)
            | _ -> None)
        | None -> None
      in
      (match block_title with
       | Some t -> Some t
       | None ->
           (match get "current-page" with
            | Some v -> (
                match Ldb.get_page db (Ds_wire.value_of_transit v) with
                | Some page -> Ldb.string_value page "block/title"
                | None -> None)
            | None -> None))

let journal_day_of_wire (w : Wire.t) : Time.local_date option =
  match w with
  | Wire.Int n -> Time.local_date_of_journal_day (Time.local_tz ()) n
  | Wire.Int64 n -> (
      match Datascript.Util.int64_to_int n with
      | Some n -> Time.local_date_of_journal_day (Time.local_tz ()) n
      | None -> None)
  | _ -> None

let resolve_custom_query_input (db : db) (input : Wire.t)
    (ctx : (Wire.t * Wire.t) list) : value =
  let get k = List.assoc_opt (Wire.Keyword k) ctx in
  let current_block_uuid =
    match get "current-block-uuid" with
    | Some (Wire.Uuid u) -> Some u
    | Some (Wire.String s) -> Some s
    | _ -> None
  in
  let today_day =
    match get "today-day" with
    | Some w -> journal_day_of_wire w
    | None -> None
  in
  let require_today_day =
    match get "require-today-day?" with
    | Some (Wire.Bool b) -> b
    | _ -> false
  in
  let resolved_input = query_input_value input in
  let current_page_title = query_current_page_title db ctx in
  (match resolved_input with
   | Keyword "today" ->
       if require_today_day && Option.is_none today_day then
         raise (Dispatcher.Exn_info ("Query today input requires :today-day", []))
   | Keyword "current-page" ->
       if Option.is_none current_page_title then
         raise
           (Dispatcher.Exn_info
              ("Query current-page input requires a current page", []))
   | Keyword ("query-page" | "current-block" | "parent-block") ->
       if Option.is_none current_block_uuid then
         raise
           (Dispatcher.Exn_info
              ( "Query block input requires :current-block-uuid"
              , [ (Wire.keyword "input", Ds_wire.transit_of_value resolved_input) ] ))
   | _ -> ());
  match resolved_input, today_day with
  | Keyword "today", Some day ->
      Int64 (Int64.of_int (Time.journal_day_of_local_date day))
  | _ ->
      Db_inputs.resolve_input db resolved_input
        { Db_inputs.current_block_uuid = current_block_uuid
        ; current_page_fn = (fun () -> current_page_title) }

(* execute-custom-query returning typed rows (the wire-level endpoint
   version flattens Result_entity to Int, losing the entity/int
   distinction normalize-query-cell relies on). *)
let execute_custom_query_typed (db : db) (query_forms : query_form list)
    (inputs : Wire.t list) (user_rules : query_form list)
    (ctx : (Wire.t * Wire.t) list) : query_result list list =
  let resolved_inputs =
    List.map (fun i -> result_arg (resolve_custom_query_input db i ctx)) inputs
  in
  let query_with_rules, query_args =
    Db_query_dsl.prepare_custom_query query_forms user_rules resolved_inputs
  in
  let resolved_query = List.map resolve_page_ref_equality query_with_rules in
  let query_edn = Ds_wire.edn_of_query_form (QueryFormVector resolved_query) in
  Ds_timed.q_string ~caller:__FUNCTION__ db query_edn ~inputs:query_args

(* query-form tree-seq over [query; rules] — all nested coll forms *)
let rec tree_seq_forms (f : query_form) : query_form list =
  let children =
    match f with
    | QueryFormVector xs | QueryFormList xs | QueryFormSet xs -> xs
    | QueryFormMap kvs -> List.concat_map (fun (k, v) -> [ k; v ]) kvs
    | QueryFormTagged (_, inner) -> [ inner ]
    | _ -> []
  in
  f :: List.concat_map tree_seq_forms children

let qualified_keyword_form = function
  | QueryFormKeyword s when String.contains s '/' -> Some s
  | _ -> None

(* custom-query-watch-dependencies — query-m has :query vector + :rules *)
let custom_query_watch_dependencies (query_forms : query_form list)
    (rules_forms : query_form list) =
  let where =
    let sections = Db_query_dsl.query_map_sections query_forms in
    Option.value
      (Option.map snd (List.find_opt (fun (k, _) -> k = Some "where") sections))
      ~default:[]
  in
  let built_in_names = List.map fst Db_query_dsl.db_query_dsl_rules in
  let rules_found = Db_query_dsl.find_rules_in_where where built_in_names in
  let opaque_rules = List.filter (fun r -> r <> "task") rules_found in
  let forms = List.concat_map tree_seq_forms [ QueryFormVector query_forms; QueryFormVector rules_forms ] in
  (* An input or another clause can supply the attribute in [?e ?a value].
     A function binding such as [(f ?x) ?y] has no attribute position. *)
  let variable_attr =
    List.exists (function
      | QueryFormVector (QueryFormList _ :: _) -> false
      | QueryFormVector (_ :: QueryFormSymbol attr :: _) -> String.starts_with ~prefix:"?" attr
      | _ -> false) (List.concat_map tree_seq_forms (where @ rules_forms))
  in
  let task_vars =
    List.filter_map
      (fun f ->
        match f with
        | QueryFormList (QueryFormSymbol "task" :: QueryFormSymbol v :: _) -> Some v
        | _ -> None)
      forms
  in
  let datom_clauses =
    List.filter
      (fun f ->
        match f with
        | QueryFormVector xs when List.length xs >= 2 -> (
            match List.nth xs 1 with
            | QueryFormKeyword s when String.contains s '/' -> true
            | _ -> false)
        | _ -> false)
      forms
  in
  let clause_second = function
    | QueryFormVector xs -> (
        match List.nth xs 1 with
        | QueryFormKeyword s -> s
        | _ -> "")
    | _ -> ""
  in
  let clause_first_sym = function
    | QueryFormVector (QueryFormSymbol s :: _) -> Some s
    | _ -> None
  in
  let task_attrs =
    List.filter_map
      (fun c ->
        match clause_first_sym c with
        | Some s when List.mem s task_vars -> Some (clause_second c)
        | _ -> None)
      datom_clauses
    |> List.sort_uniq String.compare
  in
  let clause_attrs =
    List.map clause_second datom_clauses |> List.sort_uniq String.compare
  in
  let regular_clause_attrs =
    List.filter_map
      (fun c ->
        match clause_first_sym c with
        | Some s when List.mem s task_vars -> None
        | _ -> Some (clause_second c))
      datom_clauses
    |> List.sort_uniq String.compare
  in
  let all_attrs =
    List.filter_map qualified_keyword_form forms |> List.sort_uniq String.compare
  in
  let attrs =
    List.sort_uniq String.compare
      (regular_clause_attrs
       @ List.filter (fun a -> not (List.mem a clause_attrs)) all_attrs)
  in
  (attrs, task_attrs, List.mem "task" rules_found, variable_attr || opaque_rules <> [])

(* query-dsl/query-watch-dependencies *)
let query_result_watch_attrs =
  [ "block/uuid"; "block/title"; "block/name"; "block/parent" ]

let attr_watch_safe_rules = [ "between"; "block-content"; "page" ]

let dsl_query_watch_dependencies db (query_string : string)
    (current_page_title : string option)
    (today_day : Time.local_date option) =
  if
    Unicode.trim query_string = ""
    || Db_query_dsl.wrapped_by_quotes query_string
  then ([], [], false, true)
  else
    match
      Db_query_dsl.parse_query db query_string (current_page_title, today_day)
    with
    | Some { Db_query_dsl.pquery; prules; prule_names; _ } ->
        let safe =
          List.for_all (fun r -> List.mem r attr_watch_safe_rules) prule_names
        in
        let forms =
          List.concat_map tree_seq_forms
            [ QueryFormVector (Option.value pquery ~default:[]); QueryFormVector prules ]
        in
        let attrs =
          List.sort_uniq String.compare
            (query_result_watch_attrs
             @ List.filter_map
                 (fun f ->
                   match f with
                   | QueryFormVector xs when List.length xs >= 2 -> (
                       match List.nth xs 1 with
                       | QueryFormKeyword s when String.contains s '/' -> Some s
                       | _ -> None)
                   | _ -> None)
                 forms)
        in
        ( attrs
        , []
        , false
        , (not safe) || (match pquery with Some [] | None -> true | _ -> false) )
    | None -> ([], [], false, true)

type dep_watch =
  { dw_attrs : string list
  ; dw_task_attrs : string list
  ; dw_tasks : bool
  ; dw_opaque : bool
  }

let dependency_watch (d : dep_watch) : watch =
  let keys =
    List.map watch_attr d.dw_attrs
    @ List.map (fun a -> wk1 "task-attr" (Wire.keyword a)) d.dw_task_attrs
    @ (if d.dw_tasks then [ wkey [ Wire.keyword "tasks" ] ] else [])
  in
  if d.dw_opaque || keys = [] then Watch_all else Watch_keys keys

let query_watch_keys db (spec_kvs : (Wire.t * Wire.t) list) (kind : string)
    (query_forms : query_form list) (rules_forms : query_form list)
    (query_string : string option) : watch =
  let deps =
    if kind = "datalog" then
      let attrs, task_attrs, tasks, opaque =
        custom_query_watch_dependencies query_forms rules_forms
      in
      { dw_attrs = attrs; dw_task_attrs = task_attrs; dw_tasks = tasks; dw_opaque = opaque }
    else
      let title =
        match List.assoc_opt (Wire.keyword "current-page-title") spec_kvs with
        | Some (Wire.String s) -> Some s
        | _ -> None
      and day =
        match List.assoc_opt (Wire.keyword "today-day") spec_kvs with
        | Some w -> journal_day_of_wire w
        | None -> None
      in
      let attrs, task_attrs, tasks, opaque =
        dsl_query_watch_dependencies db
          (Option.value query_string ~default:"")
          title day
      in
      { dw_attrs = attrs; dw_task_attrs = task_attrs; dw_tasks = tasks; dw_opaque = opaque }
  in
  match dependency_watch deps with
  | Watch_all -> Watch_all
  | Watch_keys ks ->
      Watch_keys
        (ks
         @ [ watch_attr "logseq.property/hide?"
           ; watch_attr "logseq.property/deleted-at"
           ; watch_attr "block/parent" ])

(* require-query-spec! *)
let query_common_keys =
  [ "kind"; "query"; "current-page-title"; "current-block-uuid"; "today-day"
  ; "remove-block-children?"; "result-transform-edn"; "view-edn"; "function-macros" ]

let query_dsl_keys = query_common_keys @ [ "cards?" ]
let query_datalog_keys = query_common_keys @ [ "inputs"; "rules" ]

let require_query_spec (spec : Wire.t) : string * (Wire.t * Wire.t) list =
  match spec with
  | Wire.Map kvs -> (
      let kind =
        match List.assoc_opt (Wire.keyword "kind") kvs with
        | Some (Wire.Keyword k) -> k
        | _ -> ""
      in
      let allowed = match kind with
        | "dsl" -> Some query_dsl_keys
        | "datalog" -> Some query_datalog_keys
        | _ -> None
      in
      let keys_ok =
        match allowed with
        | Some keys ->
            List.for_all
              (fun (k, _) ->
                match k with
                | Wire.Keyword k' -> List.mem k' keys
                | _ -> false)
              kvs
        | None -> false
      in
      let get k = List.assoc_opt (Wire.keyword k) kvs in
      let present k = List.mem_assoc (Wire.keyword k) kvs in
      let opt_ok k check = (not (present k)) || check (get k) in
      let ok =
        Option.is_some allowed && keys_ok && present "query"
        && opt_ok "current-page-title" (function
             | Some (Wire.String s) -> Unicode.trim s <> ""
             | _ -> false)
        && opt_ok "current-block-uuid" (function
             | Some (Wire.Uuid _) -> true
             | _ -> false)
        && opt_ok "today-day" (function
             | Some (Wire.Int n) -> n >= 10000101 && n <= 99991231
             | Some (Wire.Int64 n) -> n >= 10000101L && n <= 99991231L
             | _ -> false)
        && opt_ok "remove-block-children?" (function
             | Some (Wire.Bool _) -> true
             | _ -> false)
        && opt_ok "result-transform-edn" (function
             | Some (Wire.String s) -> Unicode.trim s <> ""
             | _ -> false)
        && opt_ok "view-edn" (function
             | Some (Wire.String s) -> Unicode.trim s <> ""
             | _ -> false)
        && opt_ok "function-macros" (function
             | Some (Wire.Array exprs) ->
                 List.for_all (function Wire.String s -> Unicode.trim s <> "" | _ -> false) exprs
             | _ -> false)
        &&
        match kind with
        | "dsl" ->
            (match get "query" with Some (Wire.String _) -> true | _ -> false)
            && opt_ok "cards?" (function Some (Wire.Bool _) -> true | _ -> false)
        | "datalog" ->
            (match get "query" with
             | Some (Wire.Array (Wire.Keyword "find" :: _)) -> true
             | _ -> false)
            && opt_ok "inputs" (function Some (Wire.Array _) -> true | _ -> false)
            && opt_ok "rules" (function Some (Wire.Array _) -> true | _ -> false)
        | _ -> false
      in
      if not ok then
        fail "Invalid renderer query resource" [ (Wire.keyword "query-spec", spec) ]
      else (kind, kvs))
  | _ -> fail "Invalid renderer query resource" [ (Wire.keyword "query-spec", spec) ]

(* quoted-query-text — "\"...\"" -> inner string *)
let quoted_query_text (s : string) : string option =
  let n = String.length s in
  if n >= 2 && s.[0] = '"' && s.[n - 1] = '"' then
    match (try Some (Parser.read_edn s) with _ -> None) with
    | Some (QueryFormString v) when Unicode.trim v <> "" ->
        Some (Unicode.trim v)
    | _ -> None
  else None

(* with-block-pull-identity — single (pull ?v [pattern]) find clause gets
   :block/uuid appended when absent. *)
let with_block_pull_identity (query_forms : query_form list) : query_form list =
  let sections = Db_query_dsl.query_map_sections query_forms in
  let find_exprs =
    Option.value
      (Option.map snd (List.find_opt (fun (k, _) -> k = Some "find") sections))
      ~default:[]
  in
  match find_exprs with
  | [ QueryFormList exprs ] -> (
      match List.rev exprs with
      | QueryFormVector pat :: _
        when (match exprs with
              | QueryFormSymbol "pull" :: _ -> true
              | _ -> false)
             && not
                  (List.exists
                     (function
                       | QueryFormSymbol "*" | QueryFormKeyword "block/uuid" ->
                           true
                       | _ -> false)
                     pat) -> (
          (* (apply list (concat (butlast expression) [(conj pattern ...)])) *)
          let butlast =
            match List.rev (List.tl (List.rev exprs)) with
            | xs -> xs
          in
          let new_expr =
            QueryFormList (butlast @ [ QueryFormVector (pat @ [ QueryFormKeyword "block/uuid" ]) ])
          in
          (* assoc-in [:query 1] — replace the element right after :find *)
          match query_forms with
          | QueryFormKeyword "find" :: _ :: rest ->
              QueryFormKeyword "find" :: new_expr :: rest
          | _ -> query_forms)
      | _ -> query_forms)
  | _ -> query_forms

(* normalize-query-cell on wire: entities are Tagged. *)
let rec normalize_query_cell ?(named_row = false) (w : Wire.t) db : Wire.t =
  match w with
  | Wire.Tagged ("datascript/Entity", Wire.Int eid) -> (
      match Ldb.ent_of_id db eid with
      | Some e -> (
          match Ldb.value e "block/uuid" with
          | Some (Uuid u) -> Wire.Uuid u
          | _ ->
              Wire.Map
                ([ (Wire.keyword "db/id", Wire.Int eid) ]
                 @ (match Ldb.ident_of e with
                    | Some i -> [ (Wire.keyword "db/ident", Wire.keyword i) ]
                    | None -> [])))
      | None -> Wire.Map [ (Wire.keyword "db/id", Wire.Int eid) ])
  | Wire.Map kvs -> (
      match Plain_value.map_get "block/uuid" kvs with
      | Some (Wire.Uuid u) when not named_row -> Wire.Uuid u
      | _ ->
          Wire.Map
            (List.map (fun (k, v) -> (k, normalize_query_cell v db)) kvs))
  | Wire.Set xs -> Wire.Set (List.map (fun c -> normalize_query_cell c db) xs)
  | Wire.Array xs -> Wire.Array (List.map (fun c -> normalize_query_cell c db) xs)
  | Wire.List xs -> Wire.Array (List.map (fun c -> normalize_query_cell c db) xs)
  | _ -> w

(* cell wire encoding for SCI: Result_entity keeps
   its identity via the datascript/Entity tag. *)
let wire_cell_of_query_result (r : query_result) : Wire.t =
  match r with
  | Result_entity n -> Wire.Tagged ("datascript/Entity", Wire.Int n)
  | Result_pull p -> Ds_wire.transit_of_pulled p
  | Result_attr a -> Wire.Keyword a
  | Result_value v -> Ds_wire.transit_of_value v
  | Result_db _ -> Wire.Nil

let query_result_cell_uuid (r : query_result) : string option =
  match r with
  | Result_pull p -> (
      match List.assoc_opt (Keyword "block/uuid") p.pulled_attrs with
      | Some (Pulled_scalar (Uuid u)) -> Some u
      | _ -> None)
  | Result_value (Map kvs) -> (
      match List.assoc_opt (Keyword "block/uuid") kvs with
      | Some (Uuid u) -> Some u
      | _ -> None)
  | _ -> None

(* cljs (:block/uuid cell) — Result_entity resolves through the db the way
   entity attr access would. *)
let query_result_cell_entity_uuid db (r : query_result) : string option =
  match r with
  | Result_entity n -> (
      match Ldb.ent_of_id db n with
      | Some e -> (
          match Ldb.value e "block/uuid" with
          | Some (Uuid u) -> Some u
          | _ -> None)
      | None -> None)
  | _ -> query_result_cell_uuid r

let query_result_cell_id (r : query_result) : int option =
  match r with
  | Result_entity n -> Some n
  | Result_pull p -> Some p.pulled_id
  | Result_value (Map kvs) -> (
      match List.assoc_opt (Keyword "db/id") kvs with
      | Some (Int64 n) -> Datascript.Util.int64_to_int n
      | _ -> None)
  | Result_value (Int64 n) -> Datascript.Util.int64_to_int n
  | _ -> None

(* block-query-result? — every tuple is a single entity/map with uuid *)
let block_query_result db (rows : query_result list list) : bool =
  rows <> []
  && List.for_all
       (fun row ->
         match row with
         | [ cell ] -> (
             match cell with
             | Result_entity n -> (
                 match Ldb.ent_of_id db n with
                 | Some e -> (
                     match Ldb.value e "block/uuid" with
                     | Some (Uuid _) -> true
                     | _ -> false)
                 | None -> false)
             | Result_pull _ | Result_value (Map _) ->
                 Option.is_some (query_result_cell_uuid cell)
             | _ -> false)
         | _ -> false)
       rows

(* filter-block-query-result — remove hidden + current block + nested
   children when remove-block-children?. *)
let filter_block_query_result db (cells : query_result list)
    (current_block_uuid : string option) (remove_block_children : bool option) :
    query_result list =
  let query_property_id =
    match entity db (Ident "logseq.property/query") with
    | Some property -> Some property.id
    | None -> None
  in
  let cells =
    List.filter
      (fun cell ->
        let found =
          match query_result_cell_id cell with
          | Some id -> Ldb.ent_of_id db id
          | None ->
              Option.bind (query_result_cell_uuid cell) (fun uuid ->
                  entity db (Lookup_ref ("block/uuid", Uuid uuid)))
        in
        (match found with
         | Some e ->
             let query_source_value =
               match query_property_id with
               | Some query_id ->
                   Ldb.value e "logseq.property/created-from-property"
                   = Some (Ref query_id)
               | None -> false
             in
             not (Ldb.hidden e || query_source_value)
         | None -> true))
      cells
  in
  let cells =
    match current_block_uuid with
    | Some cu ->
        List.filter
          (fun cell -> query_result_cell_entity_uuid db cell <> Some cu)
          cells
    | None -> cells
  in
  if remove_block_children = Some false
     || not (List.for_all (fun c -> Option.is_some (query_result_cell_id c)) cells)
  then cells
  else
    let id_set = Hashtbl.create (List.length cells + 4) in
    List.iter
      (fun c ->
        match query_result_cell_id c with
        | Some id -> Hashtbl.replace id_set id ()
        | None -> ())
      cells;
    List.filter
      (fun cell ->
        match query_result_cell_id cell with
        | Some cid -> (
            let parent_id =
              match cell with
              | Result_entity _ ->
                  Option.bind (Ldb.ent_of_id db cid) (fun e ->
                      Option.map (fun (p : entity) -> p.id)
                        (Ldb.ref_ent e "block/parent"))
              | _ ->
                  Option.bind
                    (Option.bind
                       (Wire.get "block/parent" (wire_cell_of_query_result cell))
                       (Wire.get "db/id"))
                    Wire.as_int
            in
            not (Option.fold ~none:false
                   ~some:(fun id -> Hashtbl.mem id_set id) parent_id))
        | None -> true)
      cells

let normalize_query_row db (cells : Wire.t list) : Wire.t =
  let tuple = List.map (fun c -> normalize_query_cell c db) cells in
  match tuple with
  | [ x ] -> x
  | _ -> Wire.Array tuple

(* cljs query-error-value: {:rows [] :error {:message msg :data ex-data}}.
   Exn_info payloads are already Wire.t (transit-safe by construction), so
   the cljs transit-safe-value pass is a no-op here. *)
let query_error_payload ?data (msg : string) : Wire.t =
  let error_kvs =
    match data with
    | Some d ->
        [ (Wire.keyword "message", Wire.String msg); (Wire.keyword "data", d) ]
    | None -> [ (Wire.keyword "message", Wire.String msg) ]
  in
  Wire.Map error_kvs

let query_error_value ?data msg =
  Wire.Map
    [ (Wire.keyword "rows", Wire.Array [])
    ; (Wire.keyword "error", query_error_payload ?data msg) ]

(* cljs (or (ex-message error) (str error)) and (ex-data error) *)
let query_exn_message_data = function
  | Datascript.Query_timeout msg ->
      (msg, Some (Wire.Map [ Wire.keyword "error", Wire.keyword "query/timeout" ]))
  | Dispatcher.Exn_info (msg, kvs) -> (msg, Some (Wire.Map kvs))
  | Invalid_argument msg | Failure msg -> (msg, None)
  | e -> (Printexc.to_string e, None)

(* execute-query-spec — returns typed rows *)
let execute_query_spec db (spec_kvs : (Wire.t * Wire.t) list) (kind : string)
    (query_forms : query_form list) (rules_forms : query_form list)
    (query_string : string option) (runtime : runtime) : query_result list list * int option =
  let get k = List.assoc_opt (Wire.keyword k) spec_kvs in
  match kind with
  | "dsl" -> (
      let qs = Option.value query_string ~default:"" in
      if Unicode.trim qs = "" then ([], None)
      else
        match quoted_query_text qs with
        | Some query_text ->
            (match runtime.repo with
             | None -> fail "Full-text query resource requires repository" []
             | Some repo ->
                 ( Render_deps.search_blocks ~repo ~db query_text 30
                   |> List.map (fun (e : entity) ->
                          let attrs =
                            List.filter_map (fun attr ->
                                Option.map (fun v -> Keyword attr, v)
                                  (Ldb.value e attr))
                              [ "block/uuid"; "block/title"; "block/parent" ]
                          in
                          [ Result_value
                              (Map ((Keyword "db/id", Int64 (Int64.of_int e.id))
                                    :: attrs)) ])
                 , None ))
        | None ->
            let opts =
              { Db_query_dsl.opt_cards =
                  (match get "cards?" with
                   | Some (Wire.Bool b) -> b
                   | _ -> false)
              ; opt_block_attrs =
                  Some "[:db/id :block/uuid {:block/parent [:db/id]}]"
              ; opt_current_page_title =
                  (match get "current-page-title" with
                   | Some (Wire.String s) -> Some s
                   | _ -> None)
              ; opt_today_day =
                  (match get "today-day" with
                   | Some w -> journal_day_of_wire w
                   | None -> None)
              }
            in
            (match Db_query_dsl.execute_query_unsampled db qs opts with
             | Some { Db_query_dsl.ue_rows = rows; ue_sample = sample } -> (rows, sample)
             | None -> ([], None)))
  | "datalog" ->
      let inputs =
        match get "inputs" with
        | Some (Wire.Array xs) -> xs
        | _ -> []
      in
      let ctx = spec_kvs @ [ (Wire.keyword "require-today-day?", Wire.Bool true) ] in
      (execute_custom_query_typed db query_forms inputs rules_forms ctx, None)
  | _ -> ([], None)

let query_macro_ref_content db id =
  let attr_value attr =
    Seq.uncons (datoms db Eavt ~e:id ~a:attr ())
    |> Option.map (fun ((d : datom), _) -> d.v)
  in
  match attr_value "block/title" with
  | Some title -> title
  | None -> Option.value (attr_value "logseq.property/value") ~default:Nil

(* Builder queries pull identity and ancestry for the table. Read only the
   selected rows' single-valued properties for macro evaluation. *)
let query_macro_property_row db =
  let many = Hashtbl.create 8 in
  let is_many attr =
    match Hashtbl.find_opt many attr with
    | Some found -> found
    | None ->
        let found = Ldb.many_attr db attr in
        Hashtbl.add many attr found;
        found
  in
  let property_value = function
    | Ref id -> query_macro_ref_content db id
    | value -> value
  in
  fun row ->
    match row with
    | Wire.Map entries ->
        (match Plain_value.map_get "db/id" entries with
         | Some (Wire.Int id) ->
             Wire.Map (fold_datoms
               (fun acc (d : datom) ->
                 if Db_property.property d.a && not (is_many d.a) then
                   (Wire.Keyword d.a, Ds_wire.transit_of_value (property_value d.v)) :: acc
                 else acc)
               [] db Eavt ~e:id ())
         | _ -> row)
    | _ -> row

let query_macro_property_title db =
  let titles = Hashtbl.create 8 in
  fun ident ->
    match Hashtbl.find_opt titles ident with
    | Some title -> title
    | None ->
        let title =
          match Db_property.built_in_property ident with
          | Some { bip_title = Some title; _ } -> Some title
          | _ ->
              Option.bind (Ldb.ent_of_ref db (Ident ident))
                (fun e -> Ldb.string_value e "block/title")
        in
        Hashtbl.add titles ident title;
        title

(* q_string returns positional rows. Restore named columns for EDN functions
   without changing the renderer's row format or relabeling transformed rows. *)
let query_edn_labels query_forms =
  let labels make forms =
    List.map (function
      | QueryFormSymbol name -> make name
      | _ -> invalid_arg "Expected a query return-map label") forms
  in
  Db_query_dsl.query_map_sections query_forms
  |> List.find_map (function
       | Some "keys", forms -> Some (labels Wire.keyword forms)
       | Some "strs", forms -> Some (labels (fun s -> Wire.String s) forms)
       | Some "syms", forms -> Some (labels (fun s -> Wire.Symbol s) forms)
       | _ -> None)

let query_result_rows db ~kind ~query_forms ~(sample : int option) (rows : query_result list list)
    (spec_kvs : (Wire.t * Wire.t) list) =
  let get k = List.assoc_opt (Wire.keyword k) spec_kvs in
  let labels = lazy (query_edn_labels query_forms) in
  let edn_rows ~normalized rows =
    match Lazy.force labels with
    | None -> rows
    | Some labels ->
        let single = normalized && List.length labels = 1 in
        List.map (fun row ->
          let cells = match row with
            | Wire.Array xs when not single -> xs
            | _ -> [ row ]
          in
          Wire.Map (List.combine labels cells)) rows
  in
  let rows' =
    if block_query_result db rows then
      filter_block_query_result db (List.map (fun r -> List.hd r) rows)
        (match get "current-block-uuid" with
         | Some (Wire.Uuid u) -> Some u
         | _ -> None)
        (match get "remove-block-children?" with
         | Some (Wire.Bool b) -> Some b
         | _ -> None)
      |> List.map (fun c -> [ c ])
    else rows
  in
  let rows' = Db_query_dsl.sample_results rows' sample in
  (* apply-result-transform — rows encoded as arrays of cells
     with entities tagged datascript/Entity. cljs hands the transform the
     flat cell list for block results, tuples otherwise. *)
  let entity_attr eid attr =
    match Ldb.ent_of_id db eid with
    | Some e ->
        (* Only tagged query cells are entities. Attribute refs are scalar IDs. *)
        (match Ldb.value e attr with
         | Some (Ref id) -> Int64 (Int64.of_int id)
         | Some v -> v
         | None -> Nil)
    | None -> Nil
  in
  let is_block_result = block_query_result db rows' in
  let transform = match get "result-transform-edn" with
    | Some (Wire.String edn) when Unicode.trim edn <> "" -> Some edn
    | _ -> None
  in
  let rows_wire =
    match transform with
    | Some edn ->
        let encoded =
          if is_block_result then
            List.map
              (fun row -> wire_cell_of_query_result (List.hd row))
              rows'
          else
            List.map (fun row -> Wire.Array (List.map wire_cell_of_query_result row)) rows'
        in
        let out = Edn_eval.apply_edn ~entity_attr edn
            (edn_rows ~normalized:false encoded) in
        (match out with
         | Wire.Array rs | Wire.List rs | Wire.Set rs -> rs
         | _ -> fail "Query result transform must return rows" [ (Wire.keyword "result", out) ])
    | _ -> List.map (fun row -> Wire.Array (List.map wire_cell_of_query_result row)) rows'
  in
  let named_row =
    Option.is_some transform
    && Option.fold ~none:false ~some:(List.mem (Wire.keyword "block/uuid"))
         (Lazy.force labels)
  in
  let normalized_rows =
    List.map
      (function
        | Wire.Array cells -> normalize_query_row db cells
        | cell -> normalize_query_cell ~named_row cell db)
      rows_wire
  in
  (* Master calls :view only when the final normalized result has rows. *)
  let view_fields =
    match normalized_rows, get "view-edn" with
    | (_ :: _), Some (Wire.String edn) when Unicode.trim edn <> "" ->
        (try
           let input = match transform with
             | None -> edn_rows ~normalized:true normalized_rows
             | Some _ -> normalized_rows
           in
           let view = Edn_eval.apply_edn ~entity_attr edn input in
           [ Wire.keyword "view", normalize_query_cell view db ]
         with e ->
           let message, _ = query_exn_message_data e in
           Worker_log.error "renderer-query-view-failed" [ ("error", message) ];
           [ Wire.keyword "view-error", Wire.String message ])
    | _ -> []
  in
  let functions =
    match get "function-macros" with
    | Some (Wire.Array (_ :: _ as expressions)) ->
        let macro_rows =
          match transform with
          | Some _ -> rows_wire
          | _ when is_block_result ->
              let properties = if kind = "dsl" then query_macro_property_row db else Fun.id in
              List.map (function Wire.Array [ row ] -> properties row | row -> row) rows_wire
          | _ -> rows_wire
        in
        (* A Datalog pull can project a ref as a map containing only :db/id. *)
        let property_ref_content ident id =
          if Ldb.ref_attr db ident then
            Ds_wire.transit_of_value (query_macro_ref_content db id)
          else Wire.Nil
        in
        let rows = Edn_eval.function_macro_rows
          ~property_title:(query_macro_property_title db) ~property_ref_content macro_rows in
        let results =
          List.filter_map (function
            | Wire.String expr ->
                (try
                   match Edn_eval.eval_function_macro rows expr with
                   | Wire.Nil -> None
                   | result -> Some (Wire.String expr, result)
                 with e ->
                   let message, _ = query_exn_message_data e in
                   Worker_log.error "renderer-query-function-failed" [ ("error", message) ];
                   None)
            | _ -> assert false) expressions
        in
        [ Wire.keyword "function-macros", Wire.Map results ]
    | _ -> []
  in
  (normalized_rows, view_fields, functions)

let render_query db key runtime =
  let spec_wire = List.nth key 1 in
  let kind_str, spec_kvs = require_query_spec spec_wire in
  let query_forms =
    match List.assoc_opt (Wire.keyword "query") spec_kvs with
    | Some (Wire.Array xs) -> List.map form_of_wire xs
    | _ -> []
  in
  let query_forms =
    if kind_str = "datalog" then with_block_pull_identity query_forms
    else query_forms
  in
  let rules_forms =
    match List.assoc_opt (Wire.keyword "rules") spec_kvs with
    | Some (Wire.Array xs) -> List.map form_of_wire xs
    | _ -> []
  in
  let query_string =
    match List.assoc_opt (Wire.keyword "query") spec_kvs with
    | Some (Wire.String s) -> Some s
    | _ -> None
  in
  (match kind_str, query_string with
   | "dsl", Some qs -> (
       match quoted_query_text qs, runtime.repo with
       | Some _, None ->
           fail "Full-text query resource requires repository" []
       | _ -> ())
   | _ -> ());
    let watch =
      match List.assoc_opt (Wire.keyword "function-macros") spec_kvs with
      | Some (Wire.Array (_ :: _)) ->
          (* Macro property dependencies are independent of the query filters. *)
          Watch_all
      | _ ->
          query_watch_keys db spec_kvs kind_str query_forms rules_forms query_string
    in
    let rows, sample =
      execute_query_spec db spec_kvs kind_str query_forms rules_forms
        query_string runtime
    in
    let rows_wire, view_fields, functions =
      query_result_rows db ~kind:kind_str ~query_forms ~sample rows spec_kvs in
    ( watch
    , Wire.Map
        ([ (Wire.keyword "rows", Wire.Array rows_wire) ]
         @ functions
         @ view_fields) )

(* ==================== view.cljs ==================== *)

let view_feature_types =
  [ "all-pages"; "class-objects"; "property-objects"; "linked-references"
  ; "unlinked-references"; "query-result" ]

let view_context_keys =
  [ "feature-type"; "sorting"; "filters"; "input"; "group-by-property-ident"
  ; "initial-row-count"; "row-offset"; "query-row-uuids"; "all-pages-table?"; "pinned-row" ]

let all_pages_table_columns =
  [ "block/uuid"; "block/name"; "block/title"; "block/tags"; "block/created-at"
  ; "block/updated-at" ]

let view_owner db (owner_lookup : Wire.t) : entity =
  match owner_lookup with
  | Wire.Uuid u -> entity_by_uuid db "owner-uuid" u
  | Wire.String s when Unicode.trim s <> "" -> (
      match Ldb.get_page db (String s) with
      | Some p -> p
      | None -> fail "Missing view owner page" [ (Wire.keyword "owner-lookup", owner_lookup) ])
  | _ -> fail "Invalid view owner" [ (Wire.keyword "owner-lookup", owner_lookup) ]

let render_views db key _runtime =
  let owner_lookup = List.nth key 1 in
  let owner = view_owner db owner_lookup in
  let owner_uuid = entity_uuid db owner.id in
  let feature_type =
    match List.nth key 2 with
    | Wire.Keyword f -> f
    | v -> fail "Invalid view feature type" [ (Wire.keyword "feature-type", v) ]
  in
  let views_eids =
    let seen = Hashtbl.create 4 in
    let matched = ref [] in
    Seq.iter
      (fun (d : datom) ->
        if not (Hashtbl.mem seen d.e) then begin
          Hashtbl.add seen d.e ();
          let has_feature =
            Seq.exists
              (fun (fd : datom) -> fd.v = Keyword feature_type)
              (datoms db Eavt ~e:d.e ~a:"logseq.property.view/feature-type" ())
          in
          if has_feature then
            Option.iter
              (fun e -> matched := e :: !matched)
              (Ldb.ent_of_id db d.e)
        end)
      (datoms db Avet ~a:"logseq.property/view-for" ~v:(Ref owner.id) ());
    Ldb.sort_by_order (List.rev !matched)
  in
  ( Watch_keys [ wkey [ Wire.keyword "views"; Wire.Uuid owner_uuid; Wire.keyword feature_type ] ]
  , Wire.Array (List.map (fun (v : entity) -> Wire.Uuid (entity_uuid db v.id)) views_eids) )

let valid_sorting (v : Wire.t) : bool =
  match v with
  | Wire.Array items ->
      List.for_all
        (fun item ->
          match item with
          | Wire.Map kvs ->
              List.length kvs = 2
              && (match List.assoc_opt (Wire.keyword "id") kvs with
                  | Some (Wire.Keyword _) -> true
                  | _ -> false)
              && (match List.assoc_opt (Wire.keyword "asc?") kvs with
                  | Some (Wire.Bool _) -> true
                  | _ -> false)
          | _ -> false)
        items
  | _ -> false

let valid_filters (v : Wire.t) : bool =
  match v with
  | Wire.Map kvs ->
      List.for_all
        (fun (k, _) -> k = Wire.keyword "or?" || k = Wire.keyword "filters")
        kvs
      && (match List.assoc_opt (Wire.keyword "or?") kvs with
          | Some (Wire.Bool _) | None -> true
          | _ -> false)
      && (match List.assoc_opt (Wire.keyword "filters") kvs with
          | Some (Wire.Array clauses) ->
              List.for_all
                (fun c ->
                  match c with
                  | Wire.Array (Wire.Keyword _ :: _ :: _ :: [])
                  | Wire.Array (Wire.Keyword _ :: _ :: []) -> true
                  | _ -> false)
                clauses
          | Some _ -> false
          | None -> false)
  | _ -> false

let require_view_context (context : Wire.t) : (Wire.t * Wire.t) list =
  match context with
  | Wire.Map kvs ->
      let keys =
        List.filter_map (fun (k, _) -> match k with Wire.Keyword s -> Some s | _ -> None) kvs
      in
      let valid =
        List.for_all (fun k -> List.mem k view_context_keys) keys
        && List.mem "feature-type" keys
        && (match List.assoc_opt (Wire.keyword "feature-type") kvs with
            | Some (Wire.Keyword f) -> List.mem f view_feature_types
            | _ -> false)
        && (match List.assoc_opt (Wire.keyword "sorting") kvs with
            | Some v -> valid_sorting v
            | None -> true)
        && (match List.assoc_opt (Wire.keyword "filters") kvs with
            | Some v -> valid_filters v
            | None -> true)
        && (match List.assoc_opt (Wire.keyword "input") kvs with
            | Some (Wire.String _) | None -> true
            | _ -> false)
        && (match List.assoc_opt (Wire.keyword "group-by-property-ident") kvs with
            | Some (Wire.Keyword _) | None -> true
            | _ -> false)
        && (match List.assoc_opt (Wire.keyword "initial-row-count") kvs with
            | Some (Wire.Int n) ->
                let ft =
                  match List.assoc_opt (Wire.keyword "feature-type") kvs with
                  | Some (Wire.Keyword f) -> f
                  | _ -> ""
                in
                List.mem ft [ "all-pages"; "class-objects"; "property-objects"; "linked-references" ]
                && n > 0 && n <= 1000
            | None -> true
            | _ -> false)
        && (match List.assoc_opt (Wire.keyword "row-offset") kvs with
            | Some (Wire.Int n) ->
                List.mem_assoc (Wire.keyword "initial-row-count") kvs && n >= 0
            | None -> true
            | _ -> false)
        && (match List.assoc_opt (Wire.keyword "all-pages-table?") kvs with
            | Some (Wire.Bool true) ->
                List.assoc_opt (Wire.keyword "feature-type") kvs
                  = Some (Wire.keyword "all-pages")
                && List.mem "initial-row-count" keys
                && not (List.mem "group-by-property-ident" keys)
            | None -> true
            | _ -> false)
        && (match List.assoc_opt (Wire.keyword "pinned-row") kvs with
            | Some (Wire.Array [Wire.Uuid _; Wire.Int index]) ->
                index >= 0 && List.mem "all-pages-table?" keys
            | None -> true
            | _ -> false)
        && (match List.assoc_opt (Wire.keyword "query-row-uuids") kvs with
            | Some (Wire.Array us) ->
                List.for_all (function Wire.Uuid _ -> true | _ -> false) us
            | None -> true
            | _ -> false)
      in
      if not valid then
        fail "Invalid view resource context" [ (Wire.keyword "context", context) ]
      else kvs
  | _ -> fail "Invalid view resource context" [ (Wire.keyword "context", context) ]

let require_view_owner feature_type (owner : entity option) (view_uuid : string) : entity option =
  if List.mem feature_type
       [ "class-objects"; "property-objects"; "linked-references"; "unlinked-references" ]
     && Option.is_none owner
  then
    fail "View resource has no owner"
      [ (Wire.keyword "view-uuid", Wire.Uuid view_uuid)
      ; (Wire.keyword "feature-type", Wire.keyword feature_type) ]
  else owner

let scope_uuids db (eids : entity_id list) : string list =
  List.sort_uniq String.compare
    (List.map (entity_uuid db) (List.sort_uniq compare eids))

(* effective-view-config — sorting/filters/group-by resolved from the
   view entity with context fallback. *)
type view_config =
  { vc_sorting : Wire.t option
  ; vc_filters : Wire.t option
  ; vc_input : Wire.t option
  ; vc_group_by : string option
  ; vc_group_sort : string option
  }

let ident_of_value db (v : value option) : string option =
  match v with
  | Some (Keyword k) -> Some k
  | Some (Ref id) -> Option.bind (Ldb.ent_of_id db id) Ldb.ident_of
  | Some (Int64 id) ->
      Option.bind (Option.bind (Datascript.Util.int64_to_int id)
                     (Ldb.ent_of_id db)) Ldb.ident_of
  | _ -> None

let effective_view_config db (view : entity) (ctx : (Wire.t * Wire.t) list) : view_config =
  let get k = List.assoc_opt (Wire.keyword k) ctx in
  let persisted_sorting = Ldb.value view "logseq.property.table/sorting" in
  let empty_sorting =
    match persisted_sorting with
    | Some (Keyword "logseq.property/empty-placeholder") -> true
    | Some v ->
        ident_of_value db (Some v) = Some "logseq.property/empty-placeholder"
        || (match v with Set [] | Vector [] | List [] -> true | _ -> false)
    | None -> true
  in
  let sorting =
    if empty_sorting then
      match get "sorting" with
      | Some s -> Some s
      | None ->
          Some
            (Wire.Array
               [ Wire.Map [ (Wire.keyword "id", Wire.keyword "block/updated-at"); (Wire.keyword "asc?", Wire.Bool false) ] ])
    else Option.map Ds_wire.transit_of_value persisted_sorting
  in
  let filters =
    match Ldb.value view "logseq.property.table/filters" with
    | Some v -> Some (Ds_wire.transit_of_value v)
    | None -> get "filters"
  in
  let group_by =
    match ident_of_value db (Ldb.value view "logseq.property.view/group-by-property") with
    | Some i -> Some i
    | None -> (
        match get "group-by-property-ident" with
        | Some (Wire.Keyword g) -> Some g
        | _ -> None)
  in
  let group_sort =
    match group_by with
    | Some _ -> (
        match ident_of_value db (Ldb.value view "logseq.property.view/sort-groups-by-property") with
        | Some i -> Some i
        | None -> Some "block/journal-day")
    | None -> None
  in
  { vc_sorting = sorting
  ; vc_filters = filters
  ; vc_input = get "input"
  ; vc_group_by = group_by
  ; vc_group_sort = group_sort }

let filter_property_idents (filters : Wire.t) : string list =
  match filters with
  | Wire.Map kvs -> (
      match Plain_value.map_get "filters" kvs with
      | Some (Wire.Array clauses) | Some (Wire.List clauses) ->
          List.filter_map
            (fun c ->
              match c with
              | Wire.Array (Wire.Keyword ident :: _) -> Some ident
              | Wire.List (Wire.Keyword ident :: _) -> Some ident
              | _ -> None)
            clauses
      | _ -> [])
  | _ -> []

let watch_config_attr ident =
  (* Refs-count is derived from incoming block/refs datoms; no datom is
     ever written to the synthetic attribute itself. *)
  watch_attr (if ident = "block.temp/refs-count" then "block/refs" else ident)

let view_value_watch_keys (config : view_config) (view_partition : string)
    : Wire.t list =
  let keys =
    match config.vc_sorting with
    | Some (Wire.Array items) | Some (Wire.List items) ->
        List.filter_map
          (fun item ->
            match item with
            | Wire.Map kvs -> (
                match Plain_value.map_get "id" kvs with
                | Some (Wire.Keyword id) -> Some (watch_config_attr id)
                | _ -> None)
            | _ -> None)
          items
    | _ -> []
  in
  let keys =
    match config.vc_filters with
    | Some f -> keys @ List.map watch_config_attr (filter_property_idents f)
    | None -> keys
  in
  let keys =
    match config.vc_input with
    | Some (Wire.String s) when Unicode.trim s <> "" -> keys @ [ watch_attr "block/title" ]
    | _ -> keys
  in
  let keys =
    match config.vc_group_by, config.vc_group_sort with
    | Some g, Some gs ->
        keys @ [ watch_config_attr g; watch_config_attr gs; watch_attr "block/title" ]
    | Some g, None -> keys @ [ watch_config_attr g; watch_attr "block/title" ]
    | _ -> keys
  in
  if view_partition = "grouped-list" then
    keys @ [ watch_attr "block/parent"; watch_attr "block/order" ]
  else keys

let property_class_uuids db (property : entity) =
  let direct_classes =
    Db_view.property_declaring_class_ids db property.id |> Db_reference.IdSet.elements
  in
  let relevant_classes =
    List.concat_map
      (fun class_id -> class_id :: Db_class.get_structured_children db class_id)
      direct_classes
  in
  scope_uuids db relevant_classes

let view_watch_keys db (view_uuid : string) (owner : entity option)
    (feature_type : string) (config : view_config) (view_partition : string) : watch =
  if feature_type = "unlinked-references" then Watch_keys []
  else
    let owner_uuid = Option.map uuid_of owner in
    let base =
      view_value_watch_keys config view_partition
      @ [ watch_entity view_uuid ]
      @ (match owner_uuid with Some u -> [ watch_entity u ] | None -> [])
    in
    let scoped timestamps =
      let updated = watch_attr "block/updated-at" in
      if config.vc_group_sort <> Some "block/updated-at" && List.mem updated base
      then List.filter ((<>) updated) base @ timestamps ()
      else base in
    let class_keys tag = List.map (fun u -> wk1 tag (Wire.Uuid u)) in
    let class_watch classes extra =
      let base = scoped (fun () -> class_keys "class-updated-at" classes @ extra) in
      base @ [ wkey [ Wire.keyword "class-tree" ] ] @ class_keys "class-membership" classes in
    match feature_type with
    | "linked-references" -> (
        match owner, owner_uuid with
        | Some owner, Some owner_uuid ->
            (* refs is emitted for every changed referencing block. *)
            let base = scoped (fun () ->
              Db_view.get_block_alias db owner.id
              |> List.filter_map (entity_uuid_opt db)
              |> List.map (fun u -> wk1 "refs" (Wire.Uuid u))) in
            Watch_keys (base @ linked_reference_watch_keys owner_uuid owner)
        | _ -> Watch_keys base)
    | "all-pages" ->
        let base = scoped (fun () -> [ wkey [ Wire.keyword "page-updated-at" ] ]) in
        Watch_keys (base @ [ wkey [ Wire.keyword "page-membership" ] ])
    | "class-objects" -> (
        match owner with
        | Some o ->
            let classes = scope_uuids db (o.id :: Db_class.get_structured_children db o.id) in
            Watch_keys (class_watch classes [])
        | None -> Watch_keys base)
    | "property-objects" -> (
        match owner with
        | Some o -> (
            match Ldb.ident_of o with
            | Some ident ->
                let classes = property_class_uuids db o in
                let keys =
                  if Ldb.user_property_namespace ident then
                    class_watch classes [wk1 "property-updated-at" (Wire.keyword ident)]
                  else base @ [ wkey [ Wire.keyword "class-tree" ] ] @ class_keys "class-membership" classes in
                Watch_keys (wk1 "property-membership" (Wire.keyword ident) :: keys)
            | None ->
                fail "View property owner has no ident"
                  [ ( Wire.keyword "owner-uuid"
                    , match owner_uuid with Some u -> Wire.Uuid u | None -> Wire.Nil ) ])
        | None -> Watch_keys base)
    | _ -> Watch_keys base

let skip_row_without_uuid (eid : entity_id) : Wire.t option =
  Worker_log.warn "renderer-resource/row-missing-uuid"
    [ ("db-id", string_of_int eid) ];
  None

let row_uuid_or_skip db (eid : entity_id) : Wire.t option =
  match entity_uuid_opt db eid with
  | Some u -> Some (Wire.Uuid u)
  | None -> skip_row_without_uuid eid

let normalize_view_row db (row : Wire.t) : Wire.t option =
  match row with
  | Wire.Int id -> row_uuid_or_skip db id
  | Wire.Map kvs -> (
      match Plain_value.map_get "block/uuid" kvs with
      | Some (Wire.Uuid u) -> Some (Wire.Uuid u)
      | _ -> (
          match Plain_value.map_get "db/id" kvs with
          | Some (Wire.Int id) -> row_uuid_or_skip db id
          | _ -> fail "Unsupported view resource row" [ (Wire.keyword "row", row) ]))
  | Wire.Tagged ("datascript/Entity", Wire.Int id) -> row_uuid_or_skip db id
  | _ -> fail "Unsupported view resource row" [ (Wire.keyword "row", row) ]

let normalize_view_rows db (rows : Wire.t list) : Wire.t =
  Wire.Array (List.filter_map (normalize_view_row db) rows)

let normalize_group_value (v : Wire.t) : Wire.t =
  match v with
  | Wire.Nil -> Wire.Map [ (Wire.keyword "kind", Wire.keyword "empty") ]
  | Wire.Map kvs -> (
      match Plain_value.map_get "block/uuid" kvs with
      | Some (Wire.Uuid u) ->
          Wire.Map [ (Wire.keyword "kind", Wire.keyword "entity"); (Wire.keyword "uuid", Wire.Uuid u) ]
      | _ -> Wire.Map [ (Wire.keyword "kind", Wire.keyword "scalar"); (Wire.keyword "value", v) ])
  | Wire.Array _ | Wire.List _ | Wire.Set _ ->
      fail "Unsupported view group value" [ (Wire.keyword "value", v) ]
  | _ -> Wire.Map [ (Wire.keyword "kind", Wire.keyword "scalar"); (Wire.keyword "value", v) ]

let wire_rows (v : Wire.t) : Wire.t list =
  match v with
  | Wire.Array xs | Wire.List xs | Wire.Set xs -> xs
  | _ -> []

let grouped_list_partition (v : Wire.t) : bool =
  match v with
  | Wire.Array [ Wire.Uuid _; (Wire.Array _ | Wire.List _) ] -> true
  | Wire.List [ Wire.Uuid _; (Wire.Array _ | Wire.List _) ] -> true
  | _ -> false

let grouped_list_data (data : Wire.t) : bool =
  match data with
  | Wire.Array groups | Wire.List groups ->
      groups <> []
      && List.for_all
           (fun g ->
             match g with
             | Wire.Array [ _; (Wire.Array ps | Wire.List ps) ]
             | Wire.List [ _; (Wire.Array ps | Wire.List ps) ] ->
                 List.for_all grouped_list_partition ps
             | _ -> false)
           groups
  | _ -> false

let normalize_grouped_view_data db (count : Wire.t) (data : Wire.t) : (Wire.t * Wire.t) list =
  let groups =
    List.map
      (fun g ->
        match g with
        | Wire.Array [ v; rows ] | Wire.List [ v; rows ] ->
            Wire.Map
              [ (Wire.keyword "value", normalize_group_value v)
              ; (Wire.keyword "rows", normalize_view_rows db (wire_rows rows)) ]
        | _ -> g)
      (wire_rows data)
  in
  [ (Wire.keyword "partition", Wire.keyword "grouped"); (Wire.keyword "count", count); (Wire.keyword "groups", Wire.Array groups) ]

let normalize_grouped_list_view_data db (count : Wire.t) (data : Wire.t)
    : (Wire.t * Wire.t) list =
  let groups =
    List.map
      (fun g ->
        match g with
        | Wire.Array [ v; partitions ] | Wire.List [ v; partitions ] ->
            Wire.Map
              [ (Wire.keyword "value", normalize_group_value v)
              ; ( Wire.keyword "partitions"
                , Wire.Array
                    (List.map
                       (fun p ->
                         match p with
                         | Wire.Array [ Wire.Uuid u; rows ]
                         | Wire.List [ Wire.Uuid u; rows ] ->
                             Wire.Map
                               [ (Wire.keyword "breadcrumb-uuid", Wire.Uuid u)
                               ; (Wire.keyword "rows", normalize_view_rows db (wire_rows rows)) ]
                         | _ -> p)
                       (wire_rows partitions)) ) ]
        | _ -> g)
      (wire_rows data)
  in
  [ (Wire.keyword "partition", Wire.keyword "grouped-list"); (Wire.keyword "count", count); (Wire.keyword "groups", Wire.Array groups) ]

let query_property_maps db (idents : Wire.t) : Wire.t =
  let items =
    match idents with
    | Wire.Array xs | Wire.List xs | Wire.Set xs -> xs
    | _ -> []
  in
  Wire.Array
    (List.filter_map
       (fun i ->
         match i with
         | Wire.Keyword ident -> (
             match entity db (Ident ident) with
             | Some p -> Some (Endpoint_property.property_plain_map db p)
             | None -> None)
         | _ -> None)
       items)

(* A small reverse index is cheaper to read once than to seek for every
   page. Bound the scan so dense graphs keep the per-target index lookup. *)
let table_reverse_ids db ~limit attr =
  let sources = Hashtbl.create 32 in
  let rec collect remaining seq =
    match seq () with
    | Seq.Nil ->
        (fun id ->
          match Hashtbl.find_opt sources id with
          | Some ids -> List.to_seq ids
          | None -> Seq.empty)
    | Seq.Cons _ when remaining = 0 -> Render_snapshot.reverse_ids db attr
    | Seq.Cons (({ e; v = Ref target; _ } : datom), tail) ->
        let ids = Option.value (Hashtbl.find_opt sources target) ~default:[] in
        Hashtbl.replace sources target (e :: ids);
        collect (remaining - 1) tail
    | Seq.Cons (_, tail) -> collect (remaining - 1) tail
  in
  collect limit (datoms db Avet ~a:attr ())

(* A flat All Pages table needs every scroll position to be addressable.
   Emit ordered cells without repeating the field names on the wire. *)
let all_pages_table_rows db rows =
  let cache = Render_snapshot.new_batch_cache () in
  let limit = min 2048 (List.length rows) in
  let refs = table_reverse_ids db ~limit "block/refs" in
  let aliases = table_reverse_ids db ~limit "block/alias" in
  let lookup_reverse attr = if attr = "block/refs" then refs else aliases in
  let tag_values = Hashtbl.create 32 in
  let project_tag id =
    match Hashtbl.find_opt tag_values id with
    | Some wire -> wire
    | None ->
        let wire = Plain_value.attribute_value_to_plain db "block/tags" (Ref id) in
        Hashtbl.replace tag_values id wire;
        wire
  in
  List.map (function
    | Wire.Int id ->
        let uuid = ref Wire.Nil and name = ref Wire.Nil and title = ref None in
        let created = ref Wire.Nil and updated = ref Wire.Nil in
        let tags = ref [] and alias_ids = ref [] and ident = ref None in
        fold_datoms (fun () (d : datom) ->
          match d.a, d.v with
          | "block/uuid", Uuid u -> uuid := Wire.String u
          | "block/name", v -> name := Ds_wire.transit_of_value v
          | "block/title", v -> title := Some v
          | "block/tags", Ref tag -> tags := tag :: !tags
          | "block/alias", Ref alias -> alias_ids := alias :: !alias_ids
          | "db/ident", v -> ident := Some v
          | "block/created-at", v -> created := Ds_wire.transit_of_value v
          | "block/updated-at", v -> updated := Ds_wire.transit_of_value v
          | _ -> ()) () db Eavt ~e:id ();
        let title =
          match Render_snapshot.renderer_display_title ~cache db !title id with
          | Some text -> Wire.String text
          | None -> Wire.Nil
        in
        let count = Render_snapshot.block_refs_count ~cache db ~lookup_reverse
            ~tag_ids:!tags ~ident_v:!ident ~alias_ids:!alias_ids id in
        Wire.Array
          [ !uuid; Wire.Int id; !name; title
          ; (match count with Some n -> Wire.Int n | None -> Wire.Nil)
          ; Wire.Array (List.rev_map project_tag !tags); !created; !updated ]
    | row -> fail "Invalid All Pages table row" [(Wire.keyword "row", row)]) rows

let normalize_view_data ?(all_pages_table = false) db (result : Wire.t) (grouped : bool) : Wire.t =
  match result with
  | Wire.Map kvs ->
      let data = Option.value (Plain_value.map_get "data" kvs) ~default:(Wire.Array []) in
      let count = Option.value (Plain_value.map_get "count" kvs) ~default:(Wire.Int 0) in
      let base =
        if grouped_list_data data then
          normalize_grouped_list_view_data db count data
        else if grouped then
          normalize_grouped_view_data db count data
        else if all_pages_table then
          [ (Wire.keyword "partition", Wire.keyword "flat"); (Wire.keyword "count", count)
          ; (Wire.keyword "table-rows", Wire.Array (all_pages_table_rows db (wire_rows data))) ]
        else
          [ (Wire.keyword "partition", Wire.keyword "flat"); (Wire.keyword "count", count)
          ; (Wire.keyword "rows", normalize_view_rows db (wire_rows data)) ]
      in
      let base =
        match Plain_value.map_get "ref-pages-count" kvs with
        | Some v -> base @ [ (Wire.keyword "ref-pages-count", v) ]
        | None -> base
      in
      let base =
        if List.mem_assoc (Wire.keyword "ref-matched-children-ids") kvs then
          base
          @ [ ( Wire.keyword "matched-child-uuids"
              , match Plain_value.map_get "ref-matched-children-ids" kvs with
                | Some (Wire.Set ids) | Some (Wire.Array ids) | Some (Wire.List ids) ->
                    Wire.Set
                      (List.filter_map
                         (fun i ->
                           match i with
                           | Wire.Int id ->
                               Option.map (fun u -> Wire.Uuid u) (entity_uuid_opt db id)
                           | other -> Some other)
                         ids)
                | _ -> Wire.Nil ) ]
        else base
      in
      let base =
        if List.mem_assoc (Wire.keyword "properties") kvs then
          base
          @ [ ( Wire.keyword "properties"
              , query_property_maps db
                  (Option.value (Plain_value.map_get "properties" kvs)
                     ~default:(Wire.Array [])) ) ]
        else base
      in
      Wire.Map base
  | _ -> fail "Invalid view resource result" [ (Wire.keyword "result", result) ]

let first_window_row_preview db (block_uuid : string) : (Wire.t * Wire.t) option =
  match entity db (Lookup_ref ("block/uuid", Uuid block_uuid)) with
  | Some e ->
      Some
        ( Wire.Uuid block_uuid
        , Wire.Map
            [ (Wire.keyword "block/uuid", Wire.Uuid block_uuid)
            ; (Wire.keyword "db/id", Wire.Int e.id)
            ; ( Wire.keyword "block/title"
              , match
                  Render_snapshot.renderer_display_title db
                    (Ldb.value e "block/title") e.id
                with
                | Some t -> Wire.String t
                | None -> Wire.Nil )
            ; (Wire.keyword "block.temp/first-window-preview?", Wire.Bool true) ] )
  | None -> None

let first_window_row_previews db (rows : Wire.t) : Wire.t =
  Wire.Map
    (List.filter_map
       (fun r ->
         match r with
         | Wire.Uuid u -> first_window_row_preview db u
         | _ -> None)
       (wire_rows rows))

let missing_view_data view_uuid : watch * Wire.t =
  ( Watch_keys [ watch_entity view_uuid ]
  , Wire.Map
      [ (Wire.keyword "partition", Wire.keyword "flat"); (Wire.keyword "count", Wire.Int 0); (Wire.keyword "rows", Wire.Array []) ] )

let render_view_data db key _runtime =
  let view_uuid = require_uuid "view-uuid" (List.nth key 1) in
  let ctx = require_view_context (List.nth key 2) in
  let get k = List.assoc_opt (Wire.keyword k) ctx in
  let all_pages_table = get "all-pages-table?" = Some (Wire.Bool true) in
  let feature_type =
    match get "feature-type" with
    | Some (Wire.Keyword f) -> f
    | _ -> ""
  in
  match entity db (Lookup_ref ("block/uuid", Uuid view_uuid)) with
  | None -> missing_view_data view_uuid
  | Some view ->
      let stored_feature_type =
        ident_of_value db (Ldb.value view "logseq.property.view/feature-type")
      in
      let owner =
        require_view_owner feature_type
          (Ldb.ref_ent view "logseq.property/view-for")
          view_uuid
      in
      (match stored_feature_type with
       | Some s when s <> feature_type ->
           fail "View resource feature does not match its definition"
             [ (Wire.keyword "view-uuid", Wire.Uuid view_uuid)
             ; (Wire.keyword "feature-type", Wire.keyword feature_type)
             ; (Wire.keyword "stored-feature-type", Wire.keyword s) ]
       | _ -> ());
      let query_row_uuids = get "query-row-uuids" in
      (if (feature_type = "query-result") <> Option.is_some query_row_uuids then
         fail "Invalid query-result view rows"
           [ (Wire.keyword "feature-type", Wire.keyword feature_type)
           ; ( Wire.keyword "query-row-uuids"
             , Option.value query_row_uuids ~default:Wire.Nil ) ]);
      let config = effective_view_config db view ctx in
      let query_block =
        if feature_type = "query-result" then
          Ldb.ref_ent view "logseq.property/query"
        else None
      in
      let query_wire =
        match query_block with
        | Some qb
          when ident_of_value db (Ldb.value qb "logseq.property.node/display-type")
               = Some "code" -> (
            match Ldb.string_value qb "block/title" with
            | Some title -> (
                match (try Some (Parser.read_edn title) with _ -> None) with
                | Some (QueryFormMap mkvs) -> (
                    match
                      List.assoc_opt (QueryFormKeyword "query") mkvs
                    with
                    | Some qf -> Some (Ds_wire.transit_of_value (value_of_form qf))
                    | None -> None)
                | _ -> None)
            | None -> None)
        | _ -> None
      in
      let query_entity_ids =
        match query_row_uuids with
        | Some (Wire.Array us) ->
            List.filter_map
              (fun u ->
                entid db "block/uuid" (Uuid (require_uuid "query-row-uuid" u)))
              us
        | _ -> []
      in
      (* option = ctx minus feature-type/query-row-uuids/initial-row-count/
         row-offset plus the view-derived keys *)
      let opt_pairs =
        List.filter
          (fun (k, _) ->
            match k with
            | Wire.Keyword ("feature-type" | "query-row-uuids" | "initial-row-count"
                          | "row-offset" | "all-pages-table?") -> false
            | _ -> true)
          ctx
        @ [ (Wire.keyword "view-feature-type", Wire.keyword feature_type)
          ; (Wire.keyword "require-uuid?", Wire.Bool true) ]
        @ (match owner with Some o -> [ (Wire.keyword "view-for-id", Wire.Int o.id) ] | None -> [])
        @ (if feature_type = "query-result" then
             [ ( Wire.keyword "query-entity-ids"
               , Wire.Array (List.map (fun i -> Wire.Int i) query_entity_ids) ) ]
             @ (match query_wire with Some q -> [ (Wire.keyword "query", q) ] | None -> [])
           else [])
        @ (match get "initial-row-count" with
           | Some n -> [ (Wire.keyword "row-limit", n) ]
           | None -> [])
        @ (match get "row-offset" with
           | Some o -> [ (Wire.keyword "row-offset", o) ]
           | None -> [])
      in
      let result = Db_view.get_view_data db (Some view.id) (Wire.Map opt_pairs) in
      let value =
        normalize_view_data ~all_pages_table db result (Option.is_some config.vc_group_by)
      in
      let include_row_previews =
        Option.is_some (get "initial-row-count")
        && (match value with
            | Wire.Map kvs ->
                Plain_value.map_get "partition" kvs = Some (Wire.keyword "flat")
            | _ -> false)
      in
      let value =
        match value, include_row_previews with
        | Wire.Map kvs, true -> (
            match Plain_value.map_get "rows" kvs with
            | Some rows ->
                Wire.Map
                  (kvs @ [ (Wire.keyword "row-previews", first_window_row_previews db rows) ])
            | None -> value)
        | _ -> value
      in
      let value_partition =
        match value with
        | Wire.Map kvs -> (
            match Plain_value.map_get "partition" kvs with
            | Some (Wire.Keyword p) -> p
            | _ -> "")
        | _ -> ""
      in
      let watch =
        match view_watch_keys db view_uuid owner feature_type config value_partition with
        | Watch_all -> Watch_all
        | Watch_keys ks ->
            Watch_keys
              (ks
               @ (match query_block with
                  | Some qb -> [ watch_entity (uuid_of qb) ]
                  | None -> [])
               @ (if all_pages_table then
                    List.map watch_attr ("block/refs" :: "block/alias" :: all_pages_table_columns)
                  else if include_row_previews then [ watch_attr "block/title" ] else []))
      in
      (watch, value)

(* ==================== engine.cljs ==================== *)

type render_result =
  { watch : watch
  ; value : Wire.t
  ; slots : (Wire.t * Wire.t) list
  }

type read_policy = Direct | Built_in | Query_resource | View_data

type renderer =
  { shape : int option (* total resource-key vector size; None = unchecked *)
  ; policy : read_policy
  ; render : db -> Wire.t list -> runtime -> render_result
  }

let rr ?(policy = Direct) shape render = { shape; policy; render }

let no_slots watch value = { watch; value; slots = [] }

let simple ?policy shape render =
  rr ?policy shape (fun db key runtime ->
      let watch, value = render db key runtime in
      no_slots watch value)

let resource_renderers : (string * renderer) list =
  [ ("favorites", simple ~policy:Built_in (Some 1) render_favorites)
  ; ( "favorite-status", simple ~policy:Built_in (Some 2) render_favorite_status )
  ; ( "recent-pages", simple (Some 2) render_recent_pages )
  ; ( "page-identity", simple (Some 2) render_page_identity )
  ; ( "entity-title", simple (Some 2) render_entity_title )
  ; ( "page-preview-source", simple (Some 2) render_page_preview_source )
  ; ( "block-breadcrumb", simple (Some 3) render_block_breadcrumb )
  ; ( "journals", simple (Some 1) render_journals )
  ; ( "recycle-roots", simple ~policy:Built_in (Some 1) render_recycle_roots )
  ; ( "property-choices", simple (Some 2) render_property_choices )
  ; ( "block-reactions", simple (Some 3) render_block_reactions )
  ; ( "block-ref-count", simple (Some 2) render_block_ref_count )
  ; ( "block-ref-counts", simple (Some 2) render_block_ref_counts )
  ; ( "linked-ref-pages-count", simple (Some 2) render_linked_ref_pages_count )
  ; ( "block-unlinked-ref-exists", simple ~policy:Built_in (Some 2) render_block_unlinked_ref_exists )
  ; ( "block-comment-threads", simple ~policy:Built_in (Some 2) render_block_comment_threads )
  ; ( "block-comment-summary", simple (Some 2) render_block_comment_summary )
  ; ( "block-task-time", simple ~policy:Built_in (Some 2) render_block_task_time )
  ; ( "route-block", simple (Some 3) render_route_block )
  ; ( "page-membership", simple None render_page_membership )
  ; ( "block-display-properties", simple (Some 3) render_block_display_properties )
  ; ( "block-bidirectional-properties", simple ~policy:Built_in (Some 2) render_block_bidirectional_properties )
  ; ( "views", simple ~policy:Built_in (Some 3) render_views )
  ; ( "view-data", simple ~policy:View_data (Some 3) render_view_data )
  ; ( "query", simple ~policy:Query_resource (Some 2) render_query )
  ; ( "block-sync-conflicts"
    , rr None
        (fun _db key _runtime ->
          fail "Renderer resource belongs to a non-DB provider"
            [ (Wire.keyword "provider", Wire.keyword "sync-state")
            ; (Wire.keyword "resource-key", Wire.Array key) ]) )
  ]

let render_failure policy kind error =
  let message, data = query_exn_message_data error in
  Worker_log.error ("renderer-" ^ kind ^ "-failed") [ "error", message ];
  let payload = query_error_payload ?data message in
  let value =
    match policy with
    | Query_resource -> query_error_value ?data message
    | View_data ->
        Wire.kw_map [ "partition", Wire.Keyword "flat"; "count", Wire.Int 0
                    ; "rows", Wire.Array []; "error", payload ]
    | Built_in -> Wire.kw_map [ "error", payload ]
    | Direct -> raise error
  in
  no_slots Watch_all value

let resource_value db (resource_key : Wire.t list) (runtime : runtime) : render_result =
  (match resource_key with
   | _ :: _ -> ()
   | _ ->
       fail "Invalid renderer resource key"
         [ (Wire.keyword "resource-key", Wire.Array resource_key) ]);
  match invalid_resource_key_value (Wire.Array resource_key) with
  | Some (Wire.Keyword "entity") ->
      fail "Renderer resource keys cannot contain graph entities"
        [ (Wire.keyword "resource-key", Wire.Array resource_key) ]
  | Some _ ->
      fail "Renderer resource keys cannot contain functions"
        [ (Wire.keyword "resource-key", Wire.Array resource_key) ]
  | None ->
      let unknown () =
        fail "Unknown renderer resource key"
          [ (Wire.keyword "resource-key", Wire.Array resource_key) ]
      in
      let kind = match resource_key with Wire.Keyword kind :: _ -> kind | _ -> unknown () in
      let renderer =
        match List.assoc_opt kind resource_renderers with
        | Some renderer -> renderer
        | None -> unknown ()
      in
      let render () =
        Option.iter (fun size -> require_shape ~shape:kind ~size resource_key) renderer.shape;
        renderer.render db resource_key runtime
      in
      match renderer.policy with
      | Direct -> render ()
      | (Built_in | Query_resource | View_data) as policy ->
          (try Read_query.run ~repo:runtime.repo ~name:kind render with
           | Datascript.Query_timeout _ as error -> render_failure policy kind error
           | error when policy <> Built_in -> render_failure policy kind error)

type resource_entry =
  { watch_keys : Wire.t list
  ; watch_all : bool
  ; value : Wire.t
  ; slots : (Wire.t * Wire.t) list
  }

let resource_entry db (resource_key : Wire.t list) (runtime : runtime) : resource_entry =
  let res = resource_value db resource_key runtime in
  match res.watch with
  | Watch_all ->
      { watch_keys = []; watch_all = true; value = res.value; slots = res.slots }
  | Watch_keys ks ->
      { watch_keys = ks; watch_all = false; value = res.value; slots = res.slots }

let snapshot_request_limits =
  [ ("blocks", 1000); ("children", 50); ("resources", 25) ]

let wire_all_unique (xs : Wire.t list) : bool =
  let seen = Hashtbl.create (max 16 (List.length xs)) in
  let rec go = function
    | [] -> true
    | x :: rest ->
        if Hashtbl.mem seen x then false
        else (
          Hashtbl.add seen x ();
          go rest)
  in
  go xs

let require_snapshot_request (request : Wire.t) : (Wire.t list * Wire.t list * Wire.t list) =
  match request with
  | Wire.Map kvs -> (
      let get k = List.assoc_opt (Wire.keyword k) kvs in
      let ok_keys =
        List.length kvs = 3
        && List.for_all
             (fun (k, _) -> List.mem k [ Wire.keyword "blocks"; Wire.keyword "children"; Wire.keyword "resources" ])
             kvs
      in
      let non_empty (v : Wire.t option) =
        match v with
        | Some (Wire.Array xs) | Some (Wire.List xs) -> xs <> []
        | _ -> false
      in
      let check k =
        match get k with
        | Some (Wire.Array xs) ->
            let limit = List.assoc k snapshot_request_limits in
            List.length xs <= limit && wire_all_unique xs
        | _ -> false
      in
      if
        ok_keys
        && (non_empty (get "blocks") || non_empty (get "children")
            || non_empty (get "resources"))
        && check "blocks" && check "children" && check "resources"
      then
        match get "blocks", get "children", get "resources" with
        | Some (Wire.Array b), Some (Wire.Array c), Some (Wire.Array r) -> (b, c, r)
        | _ -> fail "Invalid renderer snapshot request" [ (Wire.keyword "request", request) ]
      else
        fail "Invalid renderer snapshot request"
          [ (Wire.keyword "request", request)
          ; ( Wire.keyword "limits"
            , Wire.Map
                (List.map (fun (k, n) -> (Wire.keyword k, Wire.Int n)) snapshot_request_limits) ) ])
  | _ -> fail "Invalid renderer snapshot request" [ (Wire.keyword "request", request) ]

(* merge-slots — conflict on same key with different value *)
let merge_slots (left : (Wire.t * Wire.t) list) (right : (Wire.t * Wire.t) list)
    : (Wire.t * Wire.t) list =
  (* key index avoids the O(left x right) scan; first value per key wins,
     matching the assoc semantics of the list version *)
  let index : (Wire.t, Wire.t) Hashtbl.t =
    Hashtbl.create (List.length left)
  in
  List.iter
    (fun (k, v) ->
       if not (Hashtbl.mem index k) then Hashtbl.replace index k v)
    left;
  let rev_slots =
    List.fold_left
      (fun slots (k, v) ->
        match Hashtbl.find_opt index k with
        | Some existing when existing <> v ->
            fail "Conflicting renderer snapshot slots" [ (Wire.keyword "slot-key", k) ]
        | Some _ -> slots
        | None ->
            Hashtbl.replace index k v;
            (k, v) :: slots)
      (List.rev left) right
  in
  List.rev rev_slots

let block_snapshot_slots db (block_uuids : Wire.t list)
    : (Wire.t * Wire.t) list * ((Wire.t * Wire.t) list) =
  let canonical = Render_snapshot.canonical_blocks db block_uuids in
  let blocks, groups =
    match canonical with
    | Wire.Map kvs ->
        ( (match Plain_value.map_get "blocks" kvs with
           | Some (Wire.Map bm) -> bm
           | _ -> [])
        , match Plain_value.map_get "groups" kvs with
          | Some (Wire.Map gm) -> gm
          | _ -> [] )
    | _ -> ([], [])
  in
  let blocks_tbl : (Wire.t, unit) Hashtbl.t =
    Hashtbl.create (List.length blocks)
  in
  List.iter (fun (k, _) -> Hashtbl.replace blocks_tbl k ()) blocks;
  let slots =
    List.rev
      (List.fold_left
         (fun slots buuid ->
           if Hashtbl.mem blocks_tbl buuid then slots
           else
             ( wkey [ Wire.keyword "block"; buuid ]
             , Wire.Map [ (Wire.keyword "missing?", Wire.Bool true) ] )
             :: slots)
         (List.rev (block_slots blocks)) block_uuids)
  in
  let groups_tbl : (Wire.t, Wire.t) Hashtbl.t =
    Hashtbl.create (List.length groups)
  in
  List.iter
    (fun (k, v) ->
       if not (Hashtbl.mem groups_tbl k) then Hashtbl.replace groups_tbl k v)
    groups;
  let groups' =
    List.map
      (fun buuid ->
        let deps =
          match Hashtbl.find_opt groups_tbl buuid with
          | Some (Wire.Array dep_uuids) | Some (Wire.List dep_uuids)
          | Some (Wire.Set dep_uuids) ->
              List.map (fun d -> wkey [ Wire.keyword "block"; d ]) dep_uuids
          | _ -> [ wkey [ Wire.keyword "block"; buuid ] ]
        in
        (wkey [ Wire.keyword "block"; buuid ], Wire.Set deps))
      block_uuids
  in
  (slots, groups')

let children_eager_block_limit = 200
let children_subtree_node_limit = 500

let children_snapshot_groups db (parent_uuids : Wire.t list)
    : (Wire.t * (Wire.t * Wire.t) list) list =
  (* one cache for the whole batch: positioned-property/schema/tag lookups
     repeat across sibling rows *)
  let cache = Render_snapshot.new_batch_cache () in
  List.map
    (fun parent ->
      match parent with
      | Wire.Uuid pu ->
          let children =
            Endpoint_block.open_children_tree db pu
              ~node_limit:children_subtree_node_limit ()
          in
          let eager_uuids =
            Endpoint_block.document_order_uuids children pu
              children_eager_block_limit
          in
          let canonical =
            Render_snapshot.canonical_blocks db ~cache
              (List.map (fun u -> Wire.Uuid u) eager_uuids)
          in
          let blocks =
            match canonical with
            | Wire.Map kvs -> (
                match Plain_value.map_get "blocks" kvs with
                | Some (Wire.Map bm) -> bm
                | _ -> [])
            | _ -> []
          in
          ( wkey [ Wire.keyword "children"; Wire.Uuid pu ]
          , children_slots children @ block_slots blocks )
      | _ -> (parent, []))
    parent_uuids

let render_snapshots db (request : Wire.t) (runtime : runtime) : Wire.t =
  let blocks_req, children_req, resources_req = require_snapshot_request request in
  let resource_entries =
    List.map
      (fun rk ->
        let key =
          match rk with
          | Wire.Array key -> key
          | _ -> [ rk ]
        in
        match resource_entry db key runtime with
        | entry -> (rk, entry)
        | exception e -> (
            (* A resource request can outlive its entity on the display
               conn: mark_failed rebinds and deferred/pending replays
               drop entities for a window, and a permanently dropped
               entity's slot is torn down by the next delta anyway. A
               :error slot throws inside render → error boundary → dead
               page, so a uuid-keyed entry degrades to a watched empty
               value; the slot reloads when the entity materializes. *)
            let uuid_opt =
              match key with
              | [ _; Wire.Uuid u; _ ] | [ _; Wire.Uuid u ] -> Some u
              | _ -> None
            in
            match e, uuid_opt with
            | Dispatcher.Exn_info ("Missing renderer resource entity", _),
              Some u ->
                Worker_log.warn "render/resource-entry-missing"
                  [ "key", Transit_codec.to_string (Wire.Array key) ];
                ( rk
                , { watch_keys = [ watch_entity u ]
                  ; watch_all = false
                  ; value = Wire.Map []
                  ; slots = [] } )
            | _ ->
                Worker_log.warn "render/resource-entry-failed"
                  [ "key", Transit_codec.to_string (Wire.Array key)
                  ; "error", Printexc.to_string e ];
                raise e))
      resources_req
  in
  let block_slots', block_groups = block_snapshot_slots db blocks_req in
  let children_groups = children_snapshot_groups db children_req in
  let base_slots =
    List.fold_left merge_slots block_slots' (List.map snd children_groups)
  in
  let slots =
    List.fold_left
      (fun slots (rk, entry) ->
        let slots = merge_slots slots entry.slots in
        merge_slots slots
          [ ( wkey [ Wire.keyword "resource"; rk ]
            , Wire.Map
                [ ( Wire.keyword "watch"
                  , Wire.Map
                      [ ( Wire.keyword "keys"
                        , Wire.Set (List.sort_uniq compare entry.watch_keys) )
                      ; (Wire.keyword "all?", Wire.Bool entry.watch_all) ] )
                ; (Wire.keyword "value", entry.value) ] ) ])
      base_slots resource_entries
  in
  let groups =
    block_groups
    @ List.map
        (fun parent ->
          let key = wkey [ Wire.keyword "children"; parent ] in
          match List.find_opt (fun (k, _) -> k = key) children_groups with
          | Some (_, slot_map) ->
              ( key, Wire.Set (List.map fst slot_map |> List.sort_uniq compare) )
          | None -> (key, Wire.Set []))
        children_req
    @ List.map
        (fun (rk, entry) ->
          ( wkey [ Wire.keyword "resource"; rk ]
          , Wire.Set
              (List.sort_uniq compare
                 (List.map fst entry.slots @ [ wkey [ Wire.keyword "resource"; rk ] ])) ))
        resource_entries
  in
  Wire.Map
    [ (Wire.keyword "basis-rev", Wire.Int (basis_rev db))
    ; (Wire.keyword "slots", Wire.Map slots)
    ; (Wire.keyword "groups", Wire.Map groups) ]

(* :thread-api/get-render-snapshots [repo request] *)
let get_render_snapshots args =
  let repo =
    match List.nth_opt args 0 with
    | Some (Wire.String r) -> r
    | Some Wire.Nil | None -> ""
    | _ -> invalid_arg "first arg must be repo name"
  in
  let request = Option.value (List.nth_opt args 1) ~default:Wire.Nil in
  match Worker_state.datascript_conn repo with
  | Some conn ->
      Db_worker_effect.pure
        (render_snapshots (Datascript.db conn) request { repo = Some repo })
  | None ->
      Db_worker_effect.error
        (Dispatcher.Exn_info
           ("Missing renderer snapshot database", [ (Wire.keyword "repo", Wire.String repo) ]))


let init () =
  Dispatcher.register "thread-api/get-render-snapshots" get_render_snapshots

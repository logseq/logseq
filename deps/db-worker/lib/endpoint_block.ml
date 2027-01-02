(* frontend.worker.handler.block — :thread-api/get-blocks and the
   membership tree machinery it shares with renderer snapshots
   (direct-children-membership, open-children-tree, open-block-tree). *)

open Datascript


let arg args i = List.nth_opt args i

let fail_render_read message data =
  raise (Dispatcher.Exn_info (message, data))

(* ---------------------------------------------------------------
   resolve-block-entity
   --------------------------------------------------------------- *)

let resolve_block_entity db (id_or_page_name : value) : entity option =
  match id_or_page_name with
  | Uuid u -> entity db (Lookup_ref ("block/uuid", Uuid u))
  | Int64 i -> (
      match Datascript.Util.int64_to_int i with
      | Some i -> entity db (Entity_id i)
      | None -> None)
  | Keyword k -> entity db (Ident k)
  | String _ -> Ldb.get_page db id_or_page_name
  | _ -> None

let block_has_children (db : db) (block_id : entity_id) : bool =
  Option.is_some
    (Seq.uncons (datoms db Avet ~a:"block/parent" ~v:(Ref block_id) ()))

(* ---------------------------------------------------------------
   get-block-children
   --------------------------------------------------------------- *)

let block_children_limit = 100

let direct_child_blocks db (block_id : entity_id) ?(reverse = false)
    ?(include_property_block = false) () : entity list =
  let blocks =
    List.of_seq (datoms db Avet ~a:"block/parent" ~v:(Ref block_id) ())
    |> List.filter_map (fun (d : datom) ->
           match Ldb.ent_of_id db d.e with
           | Some c
             when (include_property_block
                   || Option.is_none
                        (Ldb.value c "logseq.property/created-from-property"))
                  && Option.is_none (Ldb.value c "block/closed-value-property") ->
               Some c
           | _ -> None)
    |> Ldb.sort_by_order
  in
  if reverse then List.rev blocks else blocks

(* (count result) >= limit -> [true result] means "large page" *)
let get_block_children db (block : entity) ~(all : bool)
    ~(include_collapsed_children : bool) ~(include_property_block : bool)
    : bool * entity list =
  (* result accumulates reversed so each visited node costs O(its children),
     not O(result); count avoids a per-node List.length. *)
  let rec loop pending seen result_rev count =
    if (not all) && count >= block_children_limit then
      (true, List.rev result_rev)
    else
      match pending with
      | [] -> (false, List.rev result_rev)
      | parent :: rest ->
          let expand =
            include_collapsed_children
            || not
                 (Ldb.truthy
                    (Property_maps.entity_direct_value db parent.id
                       "block/collapsed?"))
            || Option.is_some
                 (Property_maps.entity_direct_value db parent.id
                    "block/name")
          in
          let children =
            if expand then
              direct_child_blocks db parent.id
                ~include_property_block ()
              |> List.filter (fun (c : entity) ->
                     not (Hashtbl.mem seen c.id))
            else []
          in
          List.iter (fun (c : entity) -> Hashtbl.replace seen c.id ()) children;
          (* cljs pending is a stack: (into pending children) appends and
             peek pops the last child first *)
          loop
            (List.rev children @ rest)
            seen
            (List.rev_append children result_rev)
            (count + List.length children)
  in
  let seen = Hashtbl.create 64 in
  Hashtbl.replace seen block.id ();
  let large_page, children_blocks = loop [ block ] seen [] 0 in
  let children_blocks =
    List.filter (fun (c : entity) -> not (Ldb.recycled c)) children_blocks
  in
  let children =
    if large_page then
      direct_child_blocks db block.id ~include_property_block ()
      |> List.filter (fun (c : entity) -> not (Ldb.recycled c))
    else children_blocks
  in
  (large_page, children)

(* ---------------------------------------------------------------
   render data
   --------------------------------------------------------------- *)

(* block-property-keys minus block/tags empty *)
let plain_render_block ~cache db (block : entity) : bool =
  Display_properties.block_property_keys ~cache db block
  |> List.filter (fun k -> k <> "block/tags")
  |> ( = ) []

let block_positioned_properties_map ~cache db (block : entity) : Wire.t =
  let own_property_ids, direct_value =
    Render_snapshot.direct_block_property_lookup ~cache db block.id
  in
  Wire.Map
    (List.map
       (fun (position, idents) ->
         ( Wire.keyword position
         , Wire.Array
             (List.filter_map
                (fun ident ->
                  Display_properties.display_property_map ~cache db ident)
                idents) ))
       (Render_snapshot.block_positioned_property_idents_by_position
          ~cache
          ~tag_ids:(Render_snapshot.tag_ids_of db block.id)
          ~own_property_ids
          ~direct_value
          db
          block.id))

(* single impl lives in outliner_tree (shared with the page-tree pull) *)
let block_reactions db (block_id : entity_id) : Wire.t =
  Outliner_tree.block_reactions db block_id

let empty_render_display_properties =
  Wire.Map
    [ (Wire.keyword "full-properties", Wire.Array [])
    ; (Wire.keyword "hidden-properties", Wire.Array [])
    ; (Wire.keyword "description-property", Wire.Nil)
    ; (Wire.keyword "class-properties-property", Wire.Nil) ]

let assoc_base_render_data ~cache db (block : entity) (block_map : Wire.t) : Wire.t =
  let m =
    Plain_value.assoc "block.temp/reactions" (block_reactions db block.id)
      (Wire.as_map block_map)
  in
  let m =
    if plain_render_block ~cache db block then
      m
      |> Plain_value.assoc "block.temp/positioned-properties"
           (Wire.Map [])
      |> Plain_value.assoc "block.temp/display-properties"
           empty_render_display_properties
    else m
  in
  Wire.Map m

let render_property_parts ~state_hide_empty_properties ~cache db (block : entity)
    ~show_empty_and_hidden_properties =
  let plain = plain_render_block ~cache db block in
  if plain then Wire.Map [], empty_render_display_properties
  else
    block_positioned_properties_map ~cache db block,
    Display_properties.display_properties ~cache db block ~gallery_view:false
      ~page_title:false ~tag_dialog:false
      ~publishing:false ~state_hide_empty_properties ~show_empty_and_hidden_properties

let assoc_render_property_data ~cache db (block : entity)
    ~show_empty_and_hidden_properties (block_map : Wire.t) : Wire.t =
  let positioned, display =
    render_property_parts ~state_hide_empty_properties:false ~cache db block ~show_empty_and_hidden_properties
  in
  Wire.Map
    (Wire.as_map block_map
     |> Plain_value.assoc "block.temp/positioned-properties" positioned
     |> Plain_value.assoc "block.temp/display-properties" display
     |> Plain_value.assoc "block.temp/reactions"
          (block_reactions db block.id))

let bidirectional_properties_wire (groups : Ldb.bidirectional_group list) :
    Wire.t =
  Wire.Array
    (List.map
       (fun (g : Ldb.bidirectional_group) ->
         Wire.Map
           [ (Wire.keyword "title", Wire.String g.title)
           ; (Wire.keyword "class", Ds_wire.entity_map_wire g.class_)
           ; ( Wire.keyword "entities"
             , Wire.List
                 (List.map
                    (fun (e : entity) ->
                      Wire.Tagged
                        ("datascript/Entity", Ds_wire.entity_map_wire e))
                    g.entities) ) ])
       groups)

let assoc_root_render_data ~cache db (block : entity)
    ~show_empty_and_hidden_properties (block_map : Wire.t) : Wire.t =
  Wire.Map
    (Wire.as_map
       (assoc_render_property_data ~cache db block ~show_empty_and_hidden_properties
          block_map)
     |> Plain_value.assoc "block.temp/page-display-properties"
          (Display_properties.display_properties ~cache db block
             ~gallery_view:false ~page_title:true
             ~tag_dialog:false ~publishing:false
             ~state_hide_empty_properties:false
             ~show_empty_and_hidden_properties)
     |> Plain_value.assoc "block.temp/bidirectional-properties"
          (bidirectional_properties_wire
             (Ldb.get_bidirectional_properties db block.id)))


(* Render-data priming needs property values, but not titles, ordering,
   list metadata or other derived forward-entity fields. Scan the entity
   slice once and keep only identity plus property attributes. *)
let render_data_block_map
    ?(keep = fun a -> a = "block/uuid" || Plain_value.db_property_pred a)
    ?cache
    db (block : entity) : Wire.t =
  let to_plain = match cache with
    | None -> Plain_value.attribute_value_to_plain db
    | Some cache -> Render_snapshot.property_value_to_plain ~cache db in
  let m =
    Seq.fold_left
      (fun acc (d : datom) ->
        if not (keep d.a) then acc
        else
          let v = to_plain d.a d.v in
          if Ldb.many_attr db d.a then
            match Plain_value.map_get d.a acc with
            | Some (Wire.Array xs) -> Plain_value.assoc d.a (Wire.Array (v :: xs)) acc
            | _ -> Plain_value.assoc d.a (Wire.Array [ v ]) acc
          else Plain_value.assoc d.a v acc)
      [ (Wire.keyword "db/id", Wire.Int block.id) ]
      (datoms db Eavt ~e:block.id ())
  in
  Wire.Map
    (List.map
       (fun (key, value) ->
         match value with
         | Wire.Array xs -> (key, Wire.Array (List.rev xs))
         | _ -> (key, value))
       m)

(* cljs merge for wire maps — later keys win *)
let wire_merge (a : (Wire.t * Wire.t) list) (b : (Wire.t * Wire.t) list) =
  b @ List.filter (fun (k, _) -> not (List.mem_assoc k b)) a

(* ---------------------------------------------------------------
   get-block-and-children
   --------------------------------------------------------------- *)

let block_refs_count_dispatch ?(cache = Render_snapshot.new_batch_cache ()) db
    (block_id : entity_id) : int option =
  Render_snapshot.block_refs_count
    ~cache
    ~tag_ids:(Render_snapshot.tag_ids_of db block_id)
    ~ident_v:
      (match Seq.uncons (datoms db Eavt ~e:block_id ~a:"db/ident" ()) with
       | Some (d, _) -> Some d.v
       | None -> None)
    ~alias_ids:
      (datoms db Eavt ~e:block_id ~a:"block/alias" ()
       |> Seq.filter_map (fun (d : datom) ->
            match d.v with Ref id -> Some id | _ -> None)
       |> List.of_seq)
    db block_id

type gb_opts =
  { gb_all : bool
  ; gb_children : bool
  ; gb_properties : string list
  ; gb_render_data : bool option (* false | true | nil *)
  ; gb_root_render_data : bool
  ; gb_include_collapsed_children : bool
  ; gb_include_property_block : bool
  ; gb_reference_breadcrumb : bool
  ; gb_show_empty_and_hidden_properties : bool
  ; gb_render_data_only : bool
  }

let bool_opt w = match w with Some (Wire.Bool b) -> Some b | _ -> None

let get_block_and_children ?(cache = Render_snapshot.new_batch_cache ()) db
    (id_or_page_name : value) (opts : gb_opts) :
    Wire.t =
  match resolve_block_entity db id_or_page_name with
  | None -> Wire.Nil
  | Some block ->
      let block_refs_count =
        List.mem "block.temp/refs-count" opts.gb_properties
      in
      let children =
        if opts.gb_children then
          if opts.gb_include_property_block then
            match Ldb.value block "block/uuid" with
            | Some (Uuid u) ->
                (match Ldb.get_block_and_children db ~include_property_block:true u with
                 | _ :: rest ->
                     Some
                       (List.filter
                          (fun (c : entity) ->
                            (not (Ldb.recycled c))
                            && Option.is_none
                                 (Ldb.value c "block/closed-value-property"))
                          rest)
                 | [] -> Some [])
            | _ -> Some []
          else
            Some
              (snd
                 (get_block_children db block ~all:opts.gb_all
                    ~include_collapsed_children:
                      opts.gb_include_collapsed_children
                    ~include_property_block:opts.gb_include_property_block))
        else None
      in
      let children' =
        Option.map
          (List.map (fun (child : entity) ->
               let child_map_base =
                 Plain_value.entity_forward_map db child
                   ~include_derived:(not opts.gb_include_property_block)
                   ~resolved:cache.Render_snapshot.title_refs_pages
                   ~value_to_plain:(Render_snapshot.property_value_to_plain ~cache db)
               in
               let child_map =
                 match opts.gb_render_data with
                 | Some true ->
                     assoc_render_property_data ~cache db child
                       ~show_empty_and_hidden_properties:
                         opts.gb_show_empty_and_hidden_properties
                       child_map_base
                 | Some false -> assoc_base_render_data ~cache db child child_map_base
                 | None -> child_map_base
               in
               if opts.gb_include_property_block then child_map
               else
                 Wire.Map
                   (child_map |> Wire.as_map
                    |> Plain_value.assoc "block.temp/property-keys"
                         (Wire.Array
                            (List.map Wire.keyword
                               (Display_properties.block_property_keys ~cache db
                                  child)))
                    |> Plain_value.assoc "block.temp/has-children?"
                         (Wire.Bool (block_has_children db child.id)))))
          children
      in
      let block_map_base =
        if opts.gb_render_data_only then
          (* The block properties panel consumes identity, property values
             and the temp render-data fields. Materializing the full forward
             entity map for every primed block dominates page navigation on
             large pages. *)
          render_data_block_map db block
        else
          let all_datoms = List.of_seq (datoms db Eavt ~e:block.id ()) in
          let forward =
            Plain_value.entity_forward_map db block
              ~all_datoms
              ~properties:opts.gb_properties
              ~include_derived:(not opts.gb_include_property_block)
              ~resolved:cache.Render_snapshot.title_refs_pages
              ~value_to_plain:(Render_snapshot.property_value_to_plain ~cache db)
          in
          let merged =
            if opts.gb_properties = [] then forward
            else
              let direct = Property_maps.entity_direct_map db block
                  [ "db/id"; "db/ident"; "block/uuid"; "block/name"; "block/tags" ] in
              Wire.Map (wire_merge (Wire.as_map direct) (Wire.as_map forward))
          in
          let merged =
            if
              (not opts.gb_include_property_block)
              && (opts.gb_render_data = Some true
                  || opts.gb_properties = [])
            then
              Wire.Map
                (Plain_value.assoc "block/properties"
                   (Wire.Map
                      (Display_properties.display_properties_for_block ~cache ~all_datoms db
                         block))
                   (Wire.as_map merged))
            else merged
          in
          if opts.gb_include_property_block then merged
          else
            Wire.Map
              (Plain_value.assoc "block.temp/property-keys"
                 (Wire.Array
                    (List.map Wire.keyword
                       (Display_properties.block_property_keys ~cache ~all_datoms db block)))
                 (Wire.as_map merged))
      in
      let block_map =
        if opts.gb_root_render_data then
          assoc_root_render_data ~cache db block
            ~show_empty_and_hidden_properties:
              opts.gb_show_empty_and_hidden_properties
            block_map_base
        else
          match opts.gb_render_data with
          | Some true ->
              assoc_render_property_data ~cache db block
                ~show_empty_and_hidden_properties:
                  opts.gb_show_empty_and_hidden_properties
                block_map_base
          | Some false -> assoc_base_render_data ~cache db block block_map_base
          | None -> block_map_base
      in
      let block' =
        let m =
          Wire.as_map block_map
          |> Plain_value.assoc "block/tags"
               (match Plain_value.map_get "block/tags" (Wire.as_map block_map) with
                | Some v -> v
                | None -> Wire.Array [])
          |> Plain_value.assoc "block/collapsed?"
               (Wire.Bool
                  (match
                     Plain_value.map_get "block/collapsed?"
                       (Wire.as_map block_map)
                   with
                   | Some Wire.Nil | Some (Wire.Bool false) | None -> false
                   | _ -> true))
        in
        let m =
          if block_refs_count then
            Plain_value.assoc "block.temp/refs-count"
              (Wire.Int (Db_view.get_block_refs_count db block.id))
              m
          else m
        in
        let m =
          if (not opts.gb_include_property_block) && not opts.gb_render_data_only then
            Plain_value.assoc "block.temp/has-children?"
              (Wire.Bool (block_has_children db block.id))
              m
          else m
        in
        let m =
          if opts.gb_reference_breadcrumb then
            let crumbs =
              Block_breadcrumb.block_breadcrumb ~depth:1000 db (Entity_view.of_entity block)
            in
            let titles = Block_breadcrumb.breadcrumb_ref_titles db ~nodes:[] ~crumbs in
            let breadcrumb =
              crumbs |> List.map (fun attrs ->
                     Wire.Map (List.map (fun (a, v) ->
                         Wire.keyword a, Ds_wire.transit_of_value v) attrs))
            in
            let m = Plain_value.assoc "block.temp/reference-breadcrumb" (Wire.Array breadcrumb) m in
            Plain_value.assoc "block.temp/breadcrumb-ref-titles"
              (Wire.Map (List.map (fun (u, t) -> Wire.Uuid u, Wire.String t) titles)) m
          else m
        in
        Wire.Map m
      in
      Wire.Map
        ((Wire.keyword "block", block')
         ::
         (match children' with
          | Some cs -> [ (Wire.keyword "children", Wire.List cs) ]
          | None -> []))

(* ---------------------------------------------------------------
   get-blocks-response
   --------------------------------------------------------------- *)

let uuid_eid_of_string db (u : string) : entity_id option =
  match
    Seq.uncons
      (datoms db Avet ~a:"block/uuid"
         ~v:(Uuid (Datascript.Util.uuid_canonicalize u)) ())
  with
  | Some (d, _) -> Some d.e
  | None -> None

let comment_thread_block_uuids db (block_uuids : string list) : string list =
  let id_uuid =
    List.filter_map
      (fun u ->
        match uuid_eid_of_string db u with
        | Some eid -> Some (eid, u)
        | None -> None)
      block_uuids
  in
  if id_uuid = [] then []
  else
    List.concat_map
      (fun (block_id, uuid_str) ->
        List.of_seq
          (datoms db Avet ~a:"logseq.property.comments/blocks"
             ~v:(Ref block_id) ())
        |> List.filter_map (fun (d : datom) ->
               match entity db (Entity_id d.e) with
               | Some comments_area ->
                   let tagged =
                     List.mem "logseq.class/Comments"
                       (List.filter_map Ldb.ident_of
                          (Ldb.ref_ents comments_area "block/tags"))
                   in
                   let not_parent =
                     match Ldb.ref_ent comments_area "block/parent" with
                     | Some p -> p.id <> block_id
                     | None -> true
                   in
                   let live =
                     not
                       (Ldb.truthy
                          (Ldb.value comments_area
                             "logseq.property/deleted-at"))
                   in
                   if tagged && not_parent && live then Some uuid_str
                   else None
               | None -> None))
      id_uuid

let conflict_wire (c : Sync_client_op.sync_conflict) : Wire.t =
  Wire.Map
    [ (Wire.keyword "id", Wire.Int c.id)
    ; (Wire.keyword "block-uuid", Wire.Uuid c.block_uuid)
    ; (Wire.keyword "attr", Wire.Keyword c.attr)
    ; (Wire.keyword "value", Wire.String c.value)
    ; ( Wire.keyword "remote-t"
      , match c.remote_t with Some t -> Wire.Int t | None -> Wire.Nil )
    ; (Wire.keyword "created-at", Ds_wire.wire_int64 (Time.epoch_ms_to_int64 c.created_at)) ]

let remove_nils (kvs : (Wire.t * Wire.t) list) =
  List.filter (fun (_, v) -> v <> Wire.Nil) kvs

(* common-util/remove-nils-non-nested on a wire map *)
let sanitize_block_result (result : Wire.t) : Wire.t =
  match result with
  | Wire.Map kvs ->
      Wire.Map
        (List.map
           (fun (k, v) ->
             match k, v with
             | Wire.Keyword "block", Wire.Map bm -> (k, Wire.Map (remove_nils bm))
             | Wire.Keyword "children", Wire.Array cs ->
                 ( k
                 , Wire.Array
                     (List.map
                        (fun c ->
                          match c with
                          | Wire.Map cm -> Wire.Map (remove_nils cm)
                          | _ -> c)
                        cs) )
             | _ -> (k, v))
           kvs)
  | _ -> result

(* children ++ [block] *)
let result_blocks (result : Wire.t) : Wire.t list =
  match result with
  | Wire.Map kvs ->
      let children =
        match Plain_value.map_get "children" kvs with
        | Some (Wire.Array cs) | Some (Wire.List cs) -> cs
        | _ -> []
      in
      (match Plain_value.map_get "block" kvs with
       | Some b -> children @ [ b ]
       | None -> children)
  | _ -> []

let assoc_block_metadata ~cache db conflicts_by_block commented_block_uuids
    now_ms render_data include_task_spent_time (block : Wire.t) : Wire.t =
  let m = Wire.as_map block in
  let block_id =
    match Plain_value.map_get "db/id" m with
    | Some (Wire.Int i) -> i
    | _ -> -1
  in
  let block_uuid =
    match Plain_value.map_get "block/uuid" m with
    | Some (Wire.Uuid u) -> Some u
    | _ -> None
  in
  let m =
    m
    |> Plain_value.assoc "block.temp/refs-count"
         (match block_refs_count_dispatch ~cache db block_id with
          | Some n -> Wire.Int n
          | None -> Wire.Nil)
    |> Plain_value.assoc "block.temp/comment-thread-present?"
         (Wire.Bool
            (match block_uuid with
             | Some u -> Hashtbl.mem commented_block_uuids u
             | None -> false))
    |> Plain_value.assoc "block.temp/sync-conflicts"
         (Wire.Array
            (match block_uuid with
             | Some u -> (
                 match Hashtbl.find_opt conflicts_by_block u with
                 | Some cs -> List.map conflict_wire cs
                 | None -> [])
             | None -> []))
  in
  let m =
    if render_data && include_task_spent_time then
      Plain_value.assoc "block.temp/task-spent-time"
        (match
           Endpoint_query.task_spent_time_impl db block_id now_ms
         with
         | Wire.Nil -> Wire.Array []
         | w -> w)
        m
    else m
  in
  Wire.Map m

let assoc_result_block_metadata ~cache (result : Wire.t) db conflicts_by_block
    commented_block_uuids now_ms render_data root_render_data
    include_task_spent_time : Wire.t =
  let assoc_children cs =
    List.map
      (assoc_block_metadata ~cache db conflicts_by_block commented_block_uuids
         now_ms render_data include_task_spent_time)
      cs
  in
  match result with
  | Wire.Map kvs ->
      Wire.Map
        (List.map
           (fun (k, v) ->
             match k, v with
             | Wire.Keyword "block", (Wire.Map _ as bm) ->
                 ( k
                 , assoc_block_metadata ~cache db conflicts_by_block
                     commented_block_uuids now_ms
                     (render_data || root_render_data)
                     include_task_spent_time bm )
             | Wire.Keyword "children", Wire.Array cs ->
                 (k, Wire.Array (assoc_children cs))
             | Wire.Keyword "children", Wire.List cs ->
                 (k, Wire.List (assoc_children cs))
             | _ -> (k, v))
           kvs)
  | _ -> result

let wire_bool ?(default = false) k m =
  match Wire.get k m with Some (Wire.Bool b) -> b | _ -> default

let opts_of_wire (opts : Wire.t) : gb_opts =
  let props =
    match Wire.get "properties" opts with
    | Some (Wire.Array xs) | Some (Wire.List xs) | Some (Wire.Set xs) ->
        List.filter_map
          (fun w -> match w with Wire.Keyword s -> Some s | _ -> None)
          xs
    | _ -> []
  in
  { gb_all = wire_bool "all?" opts
  ; gb_children = wire_bool "children?" opts
  ; gb_properties = props
  ; gb_render_data = bool_opt (Wire.get "render-data?" opts)
  ; gb_root_render_data = wire_bool "root-render-data?" opts
  ; gb_include_collapsed_children =
      wire_bool "include-collapsed-children?" opts
  ; gb_include_property_block = wire_bool "include-property-block?" opts
  ; gb_reference_breadcrumb = wire_bool "reference-breadcrumb?" opts
  ; gb_show_empty_and_hidden_properties =
      wire_bool "show-empty-and-hidden-properties?" opts
  ; gb_render_data_only = wire_bool "render-data-only?" opts
  }

(* The page loader needs property rows and positioned values. Share the
   property definitions across that response instead of sending a copy with
   every block and every row. *)
let pack_property_areas db requests =
  Outliner_tree.with_property_cache db @@ fun cache ->
  let now_ms = Time.now () in
  let properties = Hashtbl.create 32 in
  let pack_property property =
    match Wire.get "db/ident" property with
    | Some (Wire.Keyword _ as ident) ->
        Hashtbl.replace properties ident property;
        ident
    | _ -> invalid_arg "Block property area contains a property without an ident"
  in
  let map_array f = function
    | Wire.Array xs -> Wire.Array (List.map f xs)
    | _ -> invalid_arg "Invalid block property area rows"
  in
  let pack_row = function
    | Wire.Map row ->
        Wire.Map (List.map (function
          | Wire.Keyword "property", property ->
              Wire.keyword "property", pack_property property
          | field -> field) row)
    | _ -> invalid_arg "Invalid block property area row"
  in
  let pack_block block ~state_hide_empty_properties ~show_empty_and_hidden_properties ~include_task_spent_time =
    let positioned, display =
      render_property_parts ~state_hide_empty_properties ~cache db block ~show_empty_and_hidden_properties
    in
    let positioned_idents = Hashtbl.create 8 in
    let pack_positioned group =
      map_array (fun property ->
          let ident = pack_property property in
          Hashtbl.replace positioned_idents ident ();
          ident) group
    in
    let groups =
      List.map (fun (position, group) -> position, pack_positioned group)
        (Wire.as_map positioned)
    in
    let display =
      Wire.as_map display |> List.filter_map (function
        | (Wire.Keyword ("full-properties" | "hidden-properties") as key), rows ->
            Some (key, map_array pack_row rows)
        | _ -> None)
    in
    let values =
      if Hashtbl.length positioned_idents = 0 then []
      else
        render_data_block_map ~cache db block
          ~keep:(fun key -> Hashtbl.mem positioned_idents (Wire.keyword key))
        |> Wire.as_map
        |> List.filter (fun (key, _) -> key <> Wire.keyword "db/id")
    in
    let values =
      if not include_task_spent_time then values
      else
        match Ldb.value block "logseq.property/status" with
        | None -> values
        | Some _ ->
            match Endpoint_query.task_spent_time_impl db block.id now_ms with
            | Wire.Array [_; Wire.Int seconds] as time when seconds > 0 ->
                (Wire.keyword "block.temp/task-spent-time", time) :: values
            | _ -> values
    in
    Wire.Map
      ((Wire.keyword "block.temp/positioned-properties", Wire.Map groups)
       :: (Wire.keyword "block.temp/display-properties", Wire.Map display)
       :: (Wire.keyword "block.temp/owner-repeated?",
           Wire.Bool (Ldb.truthy (Ldb.value block "logseq.property.repeat/repeated?")))
       :: values)
  in
  let areas =
    List.filter_map (fun request ->
      match Wire.get "id" request, Wire.get "opts" request with
      | Some (Wire.Uuid uuid as id), Some opts ->
          let show_empty_and_hidden_properties =
            wire_bool "show-empty-and-hidden-properties?" opts in
          let include_task_spent_time =
            wire_bool ~default:true "include-task-spent-time?" opts in
          Option.map (fun block ->
            id, Plain_value.with_explicit_ref_fields_recursive
                  (pack_block block ~show_empty_and_hidden_properties
                     ~state_hide_empty_properties:(wire_bool "state-hide-empty-properties?" opts)
                     ~include_task_spent_time))
            (resolve_block_entity db (Uuid uuid))
      | _ -> invalid_arg "Invalid block property area request") requests
  in
  let properties =
    Hashtbl.fold (fun ident property entries ->
        (ident, Plain_value.with_explicit_ref_fields_recursive property) :: entries)
      properties []
    |> List.sort (fun (a, _) (b, _) -> compare a b)
  in
  Wire.Map
    [ Wire.keyword "areas", Wire.Map areas
    ; Wire.keyword "properties", Wire.Map properties ]

let get_blocks_response repo (requests : Wire.t) : Wire.t option =
  match Worker_state.datascript_conn repo with
  | None -> None
  | Some conn ->
      let db = Datascript.db conn in
      let cache = Render_snapshot.new_batch_cache () in
      let request_list =
        match requests with
        | Wire.Array xs | Wire.List xs | Wire.Set xs -> xs
        | _ -> []
      in
      let results =
        List.map
          (fun req ->
            let id = Wire.get "id" req in
            let opts = Wire.get "opts" req in
            let id' =
              match id with
              | Some (Wire.String s) when Ldb.is_uuid_string s ->
                  Uuid s
              | Some w -> Ds_wire.value_of_transit w
              | None -> Nil
            in
            let result =
              get_block_and_children ~cache db id'
                (match opts with
                 | Some o -> opts_of_wire o
                 | None -> opts_of_wire (Wire.Map []))
            in
            let result =
              (* cljs (assoc result :id id) — on a nil result this is
                 {:id id}, not {:id id :block nil} *)
              match result, id with
              | Wire.Map kvs, Some idw -> Wire.Map ((Wire.keyword "id", idw) :: kvs)
              | m, Some idw when m = Wire.Nil ->
                  Wire.Map [ (Wire.keyword "id", idw) ]
              | m, _ -> m
            in
            (req, result))
          request_list
      in
      let metadata_blocks =
        List.concat_map
          (fun (req, result) ->
            match Wire.get "opts" req with
            | Some o when wire_bool "block-metadata?" o ->
                result_blocks result
            | _ -> [])
          results
      in
      let commented_block_uuids =
        let tbl = Hashtbl.create 16 in
        if metadata_blocks <> [] then
          metadata_blocks
          |> List.filter_map (fun b ->
                 match Plain_value.map_get "block/uuid" (Wire.as_map b) with
                 | Some (Wire.Uuid u) -> Some u
                 | Some (Wire.String u) -> Some u
                 | _ -> None)
          |> comment_thread_block_uuids db
          |> List.iter (fun u -> Hashtbl.replace tbl u ());
        tbl
      in
      let conflicts_by_block =
        if metadata_blocks <> [] && not (Worker_state.publishing ()) then
          let tbl = Hashtbl.create 15 in
          List.iter
            (fun (c : Sync_client_op.sync_conflict) ->
               match Hashtbl.find_opt tbl c.block_uuid with
               | Some cs -> Hashtbl.replace tbl c.block_uuid (cs @ [ c ])
               | None -> Hashtbl.replace tbl c.block_uuid [ c ])
            (Sync_client_op.get_all_sync_conflicts repo);
          tbl
        else Hashtbl.create 0
      in
      let now_ms = Time.now () in
      Wire.Array
        (List.map
           (fun (req, result) ->
             let result =
               match Wire.get "opts" req with
               | Some o when wire_bool "block-metadata?" o ->
                   assoc_result_block_metadata ~cache result db
                     conflicts_by_block commented_block_uuids now_ms
                     (wire_bool "render-data?" o)
                     (wire_bool "root-render-data?" o)
                     (wire_bool ~default:true "include-task-spent-time?" o)
               | _ -> result
             in
             Plain_value.with_explicit_ref_fields_recursive
               (sanitize_block_result result))
           results)
      |> Option.some

(* :thread-api/get-blocks [repo requests] *)
let get_blocks args =
  let repo =
    match arg args 0 with
    | Some (Wire.String s) -> s
    | Some Wire.Nil | None -> ""
    | _ -> "" (* cljs: conn lookup misses on any non-string arg *)
  in
  let requests = Option.value (arg args 1) ~default:(Wire.List []) in
  Db_worker_effect.pure
    (match get_blocks_response repo requests with
     | Some r -> r
     | None -> Wire.nil)

let get_block_property_areas args =
  let repo = match arg args 0 with
    | Some (Wire.String repo) -> repo
    | _ -> invalid_arg "Missing block property area graph" in
  let requests = match arg args 1 with
    | Some (Wire.Array requests) -> requests
    | _ -> invalid_arg "Missing block property area requests" in
  Db_worker_effect.pure (match Worker_state.datascript_conn repo with
    | Some conn -> pack_property_areas (Datascript.db conn) requests
    | None -> Wire.Nil)

(* ---------------------------------------------------------------
   membership machinery (shared with the render-resource engine)
   --------------------------------------------------------------- *)

let membership_row_attrs =
  [ "block/uuid"; "block/order"; "block/collapsed?";
    "block/closed-value-property"; "logseq.property/created-from-property";
    "logseq.property/deleted-at" ]

let membership_row_attr_map db (child_id : entity_id) : (attr * value) list =
  List.of_seq (datoms db Eavt ~e:child_id ())
  |> List.filter_map (fun (d : datom) ->
         if List.mem d.a membership_row_attrs then Some (d.a, d.v)
         else None)

(* Sibling eids cluster on imported graphs, so one bounded eavt range scan
   covers a whole child list; scattered children fall back to their own
   bounded slices. *)
let children_membership_attrs db (child_ids : entity_id list)
    : (entity_id, (attr * value) list) Hashtbl.t =
  let tbl = Hashtbl.create (List.length child_ids + 8) in
  (match child_ids with
   | [] -> ()
   | _ -> (
       let lo = List.fold_left min max_int child_ids in
       let hi = List.fold_left max min_int child_ids in
       let covered =
         if hi - lo + 1 <= 4096 then (
           let wanted = Hashtbl.create (List.length child_ids) in
           List.iter (fun eid -> Hashtbl.replace wanted eid ()) child_ids;
           let seen = Hashtbl.create (List.length child_ids) in
           let scanned = ref 0 in
           (try
              Seq.iter
                (fun (d : datom) ->
                  if d.e > hi then raise Exit;
                  if Hashtbl.mem wanted d.e then (
                    incr scanned;
                    if !scanned > 16384 then raise Exit;
                    Hashtbl.replace seen d.e ();
                    if List.mem d.a membership_row_attrs then
                      let prev =
                        Option.value (Hashtbl.find_opt tbl d.e) ~default:[]
                      in
                      Hashtbl.replace tbl d.e ((d.a, d.v) :: prev)))
                (seek_datoms db Eavt ~e:lo ())
            with Exit -> ());
           fun eid -> Hashtbl.mem seen eid)
         else fun _ -> false
       in
       List.iter
         (fun eid ->
           if covered eid then ()
           else Hashtbl.replace tbl eid (membership_row_attr_map db eid))
         child_ids));
  tbl

let recycled_chain db (entity_id : entity_id) : bool =
  let rec loop eid seen =
    if List.mem eid seen then false
    else if
      Option.is_some
        (Render_snapshot.eavt_scalar db eid "logseq.property/deleted-at")
    then true
    else
      match
        Render_snapshot.eavt_scalar db eid "block/parent"
      with
      | Some (Ref pid) -> loop pid (eid :: seen)
      | Some (Int64 pid) -> (
          match Datascript.Util.int64_to_int pid with
          | Some pid -> loop pid (eid :: seen)
          | None -> false)
      | _ -> false
  in
  loop entity_id []

type membership_child =
  { mc_id : entity_id
  ; mc_uuid : string
  ; mc_order : string option
  ; mc_collapsed : bool
  }

let membership_row (parent_uuid : string) (parent_recycled : bool)
    (child_id : entity_id) (attrs : (attr * value) list) :
    membership_child option =
  (* created-from-property linkage blocks dominate raw block/parent slices
     on imported graphs *)
  if parent_recycled || List.mem_assoc "logseq.property/created-from-property" attrs
  then None
  else
    let has a = List.mem_assoc a attrs in
    if
      has "logseq.property/deleted-at"
      || has "block/closed-value-property"
    then None
    else
      let child_uuid = List.assoc_opt "block/uuid" attrs in
    let order = List.assoc_opt "block/order" attrs in
    (match child_uuid with
     | Some (Uuid u) -> (
         match order with
         | Some (String o) ->
             Some
               { mc_id = child_id
               ; mc_uuid = u
               ; mc_order = Some o
               ; mc_collapsed =
                   (match List.assoc_opt "block/collapsed?" attrs with
                    | Some (Bool b) -> b
                    | _ -> false)
               }
         | None ->
             (* :block/order is {:optional true} for pages in normal-page, so
                a parented page may legitimately have none. Sort those first,
                matching ldb/sort-by-order, rather than failing the whole
                membership read. *)
             Some
               { mc_id = child_id
               ; mc_uuid = u
               ; mc_order = None
               ; mc_collapsed =
                   (match List.assoc_opt "block/collapsed?" attrs with
                    | Some (Bool b) -> b
                    | _ -> false)
               }
         | Some _ ->
             fail_render_read "Invalid direct-child order"
               [ (Wire.keyword "parent-uuid", Wire.Uuid parent_uuid)
               ; (Wire.keyword "block-uuid", Wire.Uuid u)
               ; ( Wire.keyword "block-order"
                 , Option.value order ~default:Nil
                   |> Ds_wire.transit_of_value ) ])
     | _ ->
         fail_render_read "Invalid direct-child UUID"
           [ (Wire.keyword "parent-uuid", Wire.Uuid parent_uuid)
           ; ( Wire.keyword "block-uuid"
             , Option.value child_uuid ~default:Nil
               |> Ds_wire.transit_of_value ) ])

let resolve_parent_id db (parent_uuid : string) : entity_id =
  match
    Seq.uncons
      (datoms db Avet ~a:"block/uuid"
         ~v:(Uuid (Datascript.Util.uuid_canonicalize parent_uuid)) ())
  with
  | Some (d, _) -> d.e
  | None ->
      fail_render_read "Missing direct-children parent"
        [ (Wire.keyword "parent-uuid", Wire.Uuid parent_uuid) ]

let parent_membership db (parent_uuid : string) (parent_id : entity_id)
    (parent_recycled : bool) : int * membership_child list =
  let parent_tx_id = Render_snapshot.block_revision db parent_id in
  if not (Render_snapshot.valid_revision parent_tx_id) then
    fail_render_read "Invalid direct-children parent transaction ID"
      [ (Wire.keyword "parent-uuid", Wire.Uuid parent_uuid)
      ; (Wire.keyword "block-tx-id", Ds_wire.transit_of_value parent_tx_id) ];
  let parent_tx_id =
    match parent_tx_id with
    | Int64 n -> Datascript.Util.int64_to_int_exn "block tx id" n
    | _ -> assert false
  in
  let child_ids =
    List.of_seq (datoms db Avet ~a:"block/parent" ~v:(Ref parent_id) ())
    |> List.map (fun (d : datom) -> d.e)
  in
  let attrs_by_eid = children_membership_attrs db child_ids in
  ( parent_tx_id
  , List.filter_map
      (fun child_id ->
        let attrs =
          Option.value (Hashtbl.find_opt attrs_by_eid child_id) ~default:[]
        in
        membership_row parent_uuid parent_recycled child_id attrs)
      child_ids
    |> List.stable_sort (fun a b ->
           (* uuid tiebreak on equal orders — the Avet input sequence is
              conn-local eid order, which differs between the owner's
              replayed display conn and remote clients' server conns and
              would diverge the shipped sibling order while a duplicate
              order key exists *)
           let c = Db_order.compare_order a.mc_order b.mc_order in
           if c <> 0 then c else String.compare a.mc_uuid b.mc_uuid)
  )

let order_wire (o : string option) : Wire.t =
  match o with Some s -> Wire.String s | None -> Wire.Nil

let items_wire (rows : membership_child list) : Wire.t =
  Wire.Array
    (List.map
       (fun r -> Wire.Array [ Wire.Uuid r.mc_uuid; order_wire r.mc_order ])
       rows)

let direct_children_membership db (parent_uuid : string) : Wire.t =
  let parent_id = resolve_parent_id db parent_uuid in
  let parent_tx_id, rows =
    parent_membership db parent_uuid parent_id
      (recycled_chain db parent_id)
  in
  Wire.Map
    [ (Wire.keyword "basis-rev", Wire.Int (Render_snapshot.render_basis_rev db))
    ; (Wire.keyword "parent-tx-id", Wire.Int parent_tx_id)
    ; (Wire.keyword "items", items_wire rows) ]

(* open-children-tree — {uuid {:parent-tx-id :items}} *)
let open_children_tree db (root_uuid : string) ?(node_limit : int option)
    () : (string * (int * membership_child list)) list =
  let root_id = resolve_parent_id db root_uuid in
  let remaining0 = Option.value node_limit ~default:max_int in
  let rec loop pending seen remaining children =
    match pending with
    | (parent_id, parent_uuid, parent_recycled) :: rest when remaining > 0 ->
        if Hashtbl.mem seen parent_uuid then
          loop rest seen remaining children
        else
          let parent_tx_id, rows =
            parent_membership db parent_uuid parent_id parent_recycled
          in
          (* cljs (into pending open-children): open-children built from
             (rseq rows) then consed onto the pending list, so the stack
             pops children in document order before later siblings *)
          let open_children =
            List.filter_map
              (fun r ->
                if r.mc_collapsed then None
                else Some (r.mc_id, r.mc_uuid, false))
              rows
          in
          Hashtbl.replace seen parent_uuid ();
          loop (open_children @ rest) seen (remaining - 1)
            ((parent_uuid, (parent_tx_id, rows)) :: children)
    | _ -> children
  in
  loop
    [ (root_id, root_uuid, recycled_chain db root_id) ]
    (Hashtbl.create 63) remaining0 []

(* document-order-uuids — first `limit` uuids in render order *)
let document_order_uuids (children : (string * (int * membership_child list)) list)
    (root_uuid : string) (limit : int) : string list =
  let by_uuid = Hashtbl.create (List.length children + 8) in
  List.iter
    (fun (u, (_, rows)) ->
      Hashtbl.replace by_uuid u (List.map (fun r -> r.mc_uuid) rows))
    children;
  let items_of u = Option.value (Hashtbl.find_opt by_uuid u) ~default:[] in
  let rec loop pending n result =
    match pending with
    | [] -> List.rev result
    | uuid :: rest ->
        if n <= 0 then List.rev result
        else loop (items_of uuid @ rest) (n - 1) (uuid :: result)
  in
  loop [ root_uuid ] limit []

(* open-block-tree — {:parent-tx-id :items :blocks :children} *)
let open_block_tree db (root_uuid : string) : Wire.t =
  let children = open_children_tree db root_uuid () in
  let block_uuids =
    List.sort_uniq String.compare
      (root_uuid
       :: List.concat_map
            (fun (_, (_, rows)) -> List.map (fun r -> r.mc_uuid) rows)
            children)
  in
  let canonical =
    Render_snapshot.canonical_blocks db
      (List.map (fun u -> Wire.Uuid u) block_uuids)
  in
  let blocks =
    match canonical with
    | Wire.Map kvs -> (
        match Plain_value.map_get "blocks" kvs with
        | Some (Wire.Map bm) ->
            Wire.Map
              (List.filter
                 (fun (k, _) ->
                   match k with
                   | Wire.Uuid u -> List.mem u block_uuids
                   | _ -> false)
                 bm)
        | _ -> Wire.Map [])
    | _ -> Wire.Map []
  in
  let root_membership =
    match List.assoc_opt root_uuid children with
    | Some (tx_id, rows) ->
        [ (Wire.keyword "parent-tx-id", Wire.Int tx_id); (Wire.keyword "items", items_wire rows) ]
    | None -> []
  in
  Wire.Map
    (root_membership
     @ [ (Wire.keyword "blocks", blocks)
       ; ( Wire.keyword "children"
         , Wire.Map
             (List.map
                (fun (u, (tx_id, rows)) ->
                  ( Wire.Uuid u
                  , Wire.Map
                      [ (Wire.keyword "parent-tx-id", Wire.Int tx_id)
                      ; (Wire.keyword "items", items_wire rows) ] ))
                children) ) ])

(* ---------------------------------------------------------------
   parse-block — cljs wrap-parse-block + format-block/parse-block
   (db_based/editor.cljs:101, format/block.cljs:75). The cljs frontend
   mldoc-parses block/title before outliner save-block so [[page]] refs
   land in :block/refs, heading/code/math display types materialize,
   and title refs rewrite to [[uuid]]. Runs worker-side where the
   datascript conn lives; the cljs :editor/block-refs cache and
   markdown hashtag-link tag refs are editor-session state the worker
   never sees and stay omitted.
   --------------------------------------------------------------- *)

(* format.block/standalone-display-block *)
let standalone_display_block (bm : Block_map.t) : Block_map.t =
  match Block_map.string_attr bm "block/title" with
  | None -> bm
  | Some raw -> (
      let title = Unicode.trim raw in
      let wrapped p =
        let lp = String.length p in
        String.length title >= 2 * lp
        && String.sub title 0 lp = p
        && String.sub title (String.length title - lp) lp = p
      in
      if (wrapped "```" || wrapped "$$") && title <> "" then
        let ast_body =
          match Block_map.attr_value bm "block.temp/ast-body" with
          | Some v -> Clj_value.coll_items v
          | None -> (
              match
                Gp_mldoc.to_edn_format ~content:title ~format:"markdown"
              with
              | Vector xs ->
                  List.map
                    (fun x ->
                      match Clj_value.coll_items x with a :: _ -> a | [] -> Nil)
                    xs
              | _ -> [])
        in
        match ast_body with
        | [ node ] -> (
            match Clj_value.coll_items node with
            | String "Src" :: data :: _ ->
                let lines =
                  List.filter_map
                    (function String s -> Some s | _ -> None)
                    (Clj_value.coll_items (Clj_value.map_get data "lines"))
                in
                let t' = String.concat "" lines in
                let n = String.length t' in
                let t' =
                  if n >= 2 && String.sub t' (n - 2) 2 = "\r\n" then
                    String.sub t' 0 (n - 2)
                  else if n >= 1 && t'.[n - 1] = '\n' then
                    String.sub t' 0 (n - 1)
                  else t'
                in
                let bm =
                  Block_map.put
                    (Block_map.put bm "block/title" (String t'))
                    "logseq.property.node/display-type" (Keyword "code")
                in
                (match Clj_value.map_get_opt data "language" with
                 | Some (String lang) when lang <> "" ->
                     Block_map.put bm "logseq.property.code/lang" (String lang)
                 | _ -> bm)
            | String "Displayed_Math" :: data :: _ -> (
                match data with
                | String s ->
                    Block_map.put
                      (Block_map.put bm "block/title"
                         (String (Unicode.trim s)))
                      "logseq.property.node/display-type" (Keyword "math")
                | _ -> bm)
            | _ -> bm)
        | _ -> bm
      else bm)

(* format.block/math-block-formula reuses the standalone display parser. *)
let math_block_formula (title : string) : string option =
  let block = standalone_display_block [ "block/title", String title ] in
  match Block_map.attr_value block "logseq.property.node/display-type" with
  | Some (Keyword "math") -> Block_map.string_attr block "block/title"
  | _ -> None

let file_graph_block_attrs =
  [ "block/format"; "block/properties"; "block/macros"
  ; "block/properties-order"; "block/scheduled"; "block/deadline"
  ; "block/marker"; "block/priority"; "block/properties-text-values"
  ; "block/invalid-properties" ]

(* DB extraction keeps only supported headings from the file property bag.
   Other parsed properties stay in the title rather than becoming DB attrs. *)
let normalize_extracted_block (block : Block_map.t) : Block_map.t =
  let block = standalone_display_block block in
  let heading =
    match Block_map.attr_value block "block/properties" with
    | Some props -> Clj_value.map_get_opt props "heading"
    | None -> None
  in
  let block = Block_map.dissoc block file_graph_block_attrs in
  match heading with
  | Some (Bool true as heading) ->
      Block_map.put block "logseq.property/heading" heading
  | Some (Int64 level as heading) when level >= 1L && level <= 6L ->
      Block_map.put block "logseq.property/heading" heading
  | _ -> block

(* cljs use-cached-refs + remove-empty-refs on the merged ref list;
   cached-refs are the input block's own :block/refs (the cljs version
   also reads :editor/block-refs UI state, unavailable here). *)
let use_cached_refs (block_uuid : value) (cached : value list)
    (refs : value list) : value list =
  let cached_titles =
    List.filter_map
      (fun r ->
        match Clj_value.map_get_opt r "block/title" with
        | Some (String t) -> Some (t, r)
        | _ -> None)
      cached
  in
  List.filter_map
    (fun x ->
      match x with
      | Map _ -> (
          let xu = Clj_value.map_get x "block/uuid" in
          if xu = block_uuid && xu <> Nil then None
          else
            match
              (Clj_value.map_get_opt x "block/title", xu, block_uuid)
            with
            | _, Nil, Nil -> None (* cljs (= nil nil) drops uuid-less refs *)
            | Some (String t), _, _ -> (
                match List.assoc_opt t cached_titles with
                | Some cached_ref -> (
                    let cm = Gp_block.bm_of_map cached_ref in
                    match
                      Clj_value.map_get_opt x "block.temp/original-page-name"
                    with
                    | Some o ->
                        Some
                          (Map
                             (List.map
                                (fun (k, v) -> (Keyword k, v))
                                (Block_map.put cm
                                   "block.temp/original-page-name" o)))
                    | None -> Some cached_ref)
                | None -> Some x)
            | _ -> Some x)
      | Nil -> None
      | _ -> Some x)
    refs

(* cljs util/distinct-by-last-wins on ref-dedupe-key *)
let dedupe_refs (refs : value list) : value list =
  let seen = Hashtbl.create 8 in
  List.fold_right
    (fun r acc ->
      let key =
        match r with
        | Map _ | Vector _ -> (
            match Clj_value.map_get_opt r "block/uuid" with
            | Some (Uuid _ as u) -> Edn_util.pr_str u
            | _ -> Edn_util.pr_str r)
        | _ -> Edn_util.pr_str r
      in
      if Hashtbl.mem seen key then acc
      else (
        Hashtbl.add seen key ();
        r :: acc))
    refs []

(* cljs format.block/parse-block — extract-blocks on "- <title>" *)
let parse_block_extract ~user_config ?date_formatter
    (db : db) (bm : Block_map.t) (title : string) inline_ast :
    Block_map.t =
  let first_elem_type =
    match inline_ast with
    | Vector (Vector (String t :: _) :: _)
    | Vector (List (String t :: _) :: _)
    | List (Vector (String t :: _) :: _)
    | List (List (String t :: _) :: _) -> t
    | _ -> ""
  in
  let content' =
    "-"
    ^ (if Gp_mldoc.block_with_title first_elem_type then " " else "\n")
    ^ title
  in
  let ast =
    match Gp_mldoc.to_edn_format ~content:content' ~format:"markdown" with
    | Vector xs -> xs
    | List xs -> xs
    | _ -> []
  in
  if ast = [] then bm
  else
    let opts : Gp_block.extract_options =
      { user_config
      ; block_pattern = "-"
      ; date_formatter = Some (Option.value date_formatter ~default:(Ldb.journal_title_format db))
      ; db
      ; db_graph_mode = true
      ; export_to_db_graph_flag = false
      ; remove_properties = false
      ; remove_logbook = false
      ; remove_deadline_scheduled = false
      ; page_name = None
      ; filename_format = None
      ; resolve_uuid_fn = (fun _ _ _ _ -> None)
      ; skip_journal = false
      }
    in
    match Gp_block.extract_blocks ast content' "markdown" opts with
    | [] -> bm
    | nb :: _ ->
        (* History replay can restore a canonical #[[uuid]] title without
           supplying tags. Keep its parsed refs pointed at the existing tag
           instead of treating its UUID as a name for a new class. *)
        let block = normalize_extracted_block nb in
        let resolve_tag_uuid ref_ =
          match Clj_value.map_get_str ref_ "block/title" with
          | Some uuid when Ldb.is_uuid_string uuid && Ldb.inline_tag title uuid ->
              Vector [ Keyword "block/uuid"; Uuid uuid ]
          | _ -> ref_
        in
        List.fold_left (fun block attr ->
          match Block_map.attr_value block attr with
          | Some (List refs) -> Block_map.put block attr (List (List.map resolve_tag_uuid refs))
          | _ -> block)
          block [ "block/refs"; "block/tags" ]

(* cljs wrap-parse-block on the decoded block map *)
let wrap_parse_block ?(preserve_relations = false) ?cached_refs
    ?(user_config = []) ?date_formatter ?resolve_refs (db : db) (bm : Block_map.t) :
    Block_map.t =
  let bm = Block_map.dissoc bm file_graph_block_attrs in
  match Block_map.string_attr bm "block/title" with
  | None -> bm
  | Some title0 -> (
      let display_type_v =
        Option.value
          (Block_map.attr_value bm "logseq.property.node/display-type")
          ~default:Nil
      in
      let title0 =
        match display_type_v with
        | Keyword "math" | String "math" ->
            Option.value (math_block_formula title0) ~default:title0
        | _ -> title0
      in
      let code_or_math =
        match display_type_v with
        | Keyword "code" | Keyword "math" | String "code" | String "math" ->
            true
        | _ -> false
      in
      let heading_level =
        if code_or_math then None
        else Gp_exporter.markdown_heading_level (Some title0)
      in
      let title =
        match heading_level with
        | Some _ ->
            Common_util.clear_markdown_heading (Common_util.str_triml title0)
        | None -> title0
      in
      let inline_ast = lazy
        (Gp_mldoc.to_edn_format ~content:(Unicode.trim title) ~format:"markdown") in
      let parsed =
        (* Quotes are prose and carry ordinary content refs; only source
           display types suppress extraction. *)
        if code_or_math || Unicode.trim title = "" then bm
        else parse_block_extract ~user_config ?date_formatter db bm title
            (Lazy.force inline_ast)
      in
      let merged =
        Block_map.dissoc (Block_map.merge bm parsed)
          [ "block/format"; "block.temp/ast-body"; "block/level" ]
      in
      let merged =
        match Block_map.attr_value bm "block/tags" with
        | Some tags when preserve_relations -> Block_map.put merged "block/tags" tags
        | _ -> merged
      in
      let merged =
        match Block_map.attr_value bm "block/uuid" with
        | Some u -> Block_map.put merged "block/uuid" u
        | None -> merged
      in
      let merged =
        match Block_map.attr_value bm "logseq.property.node/display-type" with
        | Some display_type when Clj_value.truthy display_type ->
            Block_map.put merged "logseq.property.node/display-type" display_type
        | _ -> merged
      in
      let merged =
        match Block_map.attr_value bm "block/level" with
        | Some l -> Block_map.put merged "block/level" l
        | None -> merged
      in
      let merged =
        match heading_level with
        | Some lvl ->
            Block_map.put merged "logseq.property/heading"
              (Int64 (Int64.of_int lvl))
        | None -> merged
      in
      let new_display =
        (not (Clj_value.truthy display_type_v))
        &&
        match Block_map.attr_value merged "logseq.property.node/display-type"
        with
        | Some (Keyword ("code" | "math")) | Some (String ("code" | "math"))
          -> true
        | _ -> false
      in
      let merged =
        if new_display then merged
        else Block_map.put merged "block/title" (String title)
      in
      let refs =
        match Block_map.attr_value merged "block/refs" with
        | Some v -> Clj_value.coll_items v
        | None -> []
      in
      let cached =
        match cached_refs, Block_map.attr_value bm "block/refs" with
        | Some refs, _ -> refs
        | None, Some v -> Clj_value.coll_items v
        | None, None -> []
      in
      let block_uuid =
        Option.value (Block_map.attr_value bm "block/uuid") ~default:Nil
      in
      let refs =
        if preserve_relations && Block_map.mem bm "block/refs" then cached
        else dedupe_refs (use_cached_refs block_uuid cached refs)
      in
      let merged, refs =
        match resolve_refs with
        | Some resolve -> resolve merged refs cached inline_ast
        | None ->
            let merged =
              match Block_map.string_attr merged "block/title" with
              | Some title ->
                  Block_map.put merged "block/title"
                    (String (Db_content.title_ref_to_id_ref title refs))
              | None -> merged
            in
            merged, refs
      in
      Block_map.put merged "block/refs" (List refs))

(* :thread-api/parse-block [repo block] *)
let parse_block args : Wire.t Db_worker_effect.t =
  let repo =
    match arg args 0 with
    | Some (Wire.String s) -> s
    | _ -> ""
  in
  match arg args 1 with
  | Some (Wire.Map _ as block_w) -> (
      match Worker_state.datascript_conn repo with
      | None -> Db_worker_effect.pure block_w
      | Some conn ->
          let bm = Gp_block.bm_of_map (Ds_wire.value_of_transit block_w) in
          Db_worker_effect.pure
            (Block_map.to_transit (wrap_parse_block (Datascript.db conn) bm)))
  | _ -> Db_worker_effect.pure Wire.Nil

(* ---------------------------------------------------------------
   paste-extract-blocks — cljs handler.paste.cljs/paste-text-parseable.
   The clipboard's markdown (the UI converts text/html first) becomes
   the flat preorder block maps outliner insert-blocks consumes under
   :outliner-op :paste / :outliner-real-op :paste-text. Extraction runs
   worker-side where the datascript conn lives so [[page]] refs land in
   :block/refs and titles rewrite to [[uuid]].
   --------------------------------------------------------------- *)

(* Extraction runs in DB-graph mode, so a pasted hashtag initially becomes a
   new class ref. cljs paste-text-parseable extracts without the graph db and
   therefore demotes that new reference to an ordinary page; only a class that
   already exists in the graph keeps its class identity. *)
let demote_new_paste_class_ref db (v : value) : value =
  match v with
  | Map pairs ->
      let value_of_key key =
        match List.find_opt (fun (k, _) -> k = Keyword key) pairs with
        | Some (_, v) -> Some v
        | None -> None
      in
      let uuid =
        match value_of_key "block/uuid" with Some (Uuid u) -> Some u | _ -> None
      in
      let is_user_class =
        match value_of_key "db/ident" with
        | Some (Keyword ident) -> String.starts_with ~prefix:"user.class/" ident
        | _ -> false
      in
      let already_exists =
        match uuid with
        | Some u -> Option.is_some (entity db (Lookup_ref ("block/uuid", Uuid u)))
        | None -> false
      in
      if is_user_class && not already_exists then
        let existing_page =
          match value_of_key "block/name" with
          | Some (String name) -> Ldb.get_page db (String name)
          | _ -> None
        in
        (match existing_page with
         | Some page ->
             (* cljs <ref-with-id resolves same-name pages to slim refs before
                paste insertion. *)
             let get_string attr = Option.value (Ldb.string_value page attr) ~default:"" in
             (match Ldb.uuid_value page "block/uuid" with
              | Some u ->
                  Map
                    [ Keyword "block/uuid", Uuid u
                    ; Keyword "block/title", String (get_string "block/title")
                    ; Keyword "block/name", String (get_string "block/name") ]
              | None -> invalid_arg "paste page ref entity missing block/uuid")
         | None ->
             Map
               (List.filter_map
                  (fun (k, ref_value) ->
                    match k with
                    | Keyword "db/ident" | Keyword "logseq.property.class/extends" -> None
                    | Keyword "block/tags" ->
                        Some (k, Vector [ Keyword "logseq.class/Page" ])
                    | _ -> Some (k, ref_value))
                  pairs))
      else v
  | _ -> v

(* per-block tail of paste-text-parseable: no tags on pasted blocks,
   a heading block's title loses its #s, and [[name]] refs rewrite to
   [[uuid]] against the extracted refs *)
let paste_block_of db (bm : Block_map.t) : Block_map.t =
  let bm = Block_map.remove_attr (normalize_extracted_block bm) "block/tags" in
  let refs, refs_v =
    match Block_map.attr_value bm "block/refs" with
    | Some (List xs) ->
        let xs = List.map (demote_new_paste_class_ref db) xs in
        (xs, List xs)
    | Some (Vector xs) ->
        let xs = List.map (demote_new_paste_class_ref db) xs in
        (xs, Vector xs)
    | Some (Set xs) ->
        let xs = List.map (demote_new_paste_class_ref db) xs in
        (xs, Set xs)
    | _ -> ([], List [])
  in
  let bm = if refs = [] then bm else Block_map.put bm "block/refs" refs_v in
  let bm =
    match Block_map.string_attr bm "block/title" with
    | Some t -> (
        let t =
          match Block_map.attr_value bm "logseq.property/heading" with
          | Some v when Clj_value.truthy v ->
              Common_util.clear_markdown_heading t
          | _ -> t
        in
        let ref_pairs = List.filter_map Db_content.ref_pairs_of_value refs in
        (* cljs paste-text-parseable first demotes pasted tags to ordinary
           page-ref ids, then rewrites the remaining named refs. *)
        let t = Db_content.replace_tags_with_id_refs t ref_pairs in
        Block_map.put bm "block/title"
          (String (Db_content.title_ref_to_id_ref t refs)))
    | None -> bm
  in
  bm

(* :thread-api/paste-extract-blocks [repo text target-block-uuid] *)
let paste_extract_blocks args : Wire.t Db_worker_effect.t =
  let repo =
    match arg args 0 with
    | Some (Wire.String s) -> s
    | _ -> ""
  in
  let text =
    match arg args 1 with
    | Some (Wire.String s) -> s
    | _ -> ""
  in
  let target_uuid =
    match arg args 2 with
    | Some (Wire.String s) -> s
    | _ -> ""
  in
  match Worker_state.datascript_conn repo with
  | None -> Db_worker_effect.pure (Wire.Array [])
  | Some conn -> (
      let db = Datascript.db conn in
      (* cljs db-async/<get-block-page-info on the editing block *)
      let page = Option.bind
          (entity db (Lookup_ref ("block/uuid", Uuid target_uuid)))
          (fun e -> Ldb.ref_ent e "block/page")
      in
      let page_id =
        match page with
        | Some p -> Int64 (Int64.of_int p.id)
        | None -> Nil
      in
      let page_name =
        Option.bind page (fun p -> Ldb.string_value p "block/name")
      in
      let ast =
        match Gp_mldoc.to_edn_format ~content:text ~format:"markdown" with
        | Vector xs -> xs
        | List xs -> xs
        | _ -> []
      in
      if ast = [] then Db_worker_effect.pure (Wire.Array [])
      else
        let opts : Gp_block.extract_options =
          { user_config = []
          ; block_pattern = "-"
          ; date_formatter = Some (Ldb.journal_title_format db)
          ; db
          ; db_graph_mode = true
          ; export_to_db_graph_flag = false
          ; remove_properties = false
          ; remove_logbook = false
          ; remove_deadline_scheduled = false
          ; page_name
          ; filename_format = None
          ; resolve_uuid_fn = (fun _ _ _ _ -> None)
          ; skip_journal = false
          }
        in
        let blocks = Gp_block.extract_blocks ast text "markdown" opts in
        let blocks = Gp_block.with_parent_and_order page_id blocks in
        Db_worker_effect.pure
          (Wire.Array
             (List.map
                (fun bm -> Block_map.to_transit (paste_block_of db bm))
                blocks)))

let parse_content_ast args =
  match args with
  | [Wire.String repo; Wire.String format; Wire.String content]
      when repo <> "" && List.mem format ["markdown"; "org"] ->
      let ast = Gp_mldoc.to_edn ~content:(String content)
          ~config:(Gp_mldoc.get_default_config ~repo ~format) in
      Db_worker_effect.pure (Ds_wire.transit_of_value ast)
  | _ -> invalid_arg "parse-content-ast expects repo, markdown/org format and content"

let register_paste_extract_blocks () =
  Dispatcher.register "thread-api/paste-extract-blocks" paste_extract_blocks

let init () =
  Read_query.register "thread-api/get-blocks" get_blocks;
  Read_query.register "thread-api/get-block-property-areas" get_block_property_areas;
  Dispatcher.register "thread-api/parse-content-ast" parse_content_ast;
  Dispatcher.register "thread-api/parse-block" parse_block;
  register_paste_extract_blocks ()

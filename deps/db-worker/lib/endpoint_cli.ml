(* frontend.worker.handler.cli — cli-list-* / api-list-*/
   api-get-page-data endpoints.

   Sources:
   - src/main/logseq/cli/common/db_worker.cljs
   - src/main/logseq/api/db_based/tools.cljs *)

open Datascript


let arg args i = List.nth_opt args i

let with_conn args f =
  let repo =
    match arg args 0 with
    | Some (Wire.String s) -> s
    | Some Wire.Nil | None -> ""
    | _ -> "" (* cljs: conn lookup misses on any non-string arg *)
  in
  match Worker_state.datascript_conn repo with
  | None -> Db_worker_effect.pure Wire.nil
  | Some conn -> f (Datascript.db conn)

let opt_bool t k ~default =
  match Wire.get k t with
  | Some (Wire.Bool b) -> b
  | Some (Wire.Keyword "false") -> false
  | Some Wire.Nil | None -> default
  | _ -> default

let opt_str t k = Option.bind (Wire.get k t) Wire.as_string

let str_contains hay needle =
  let hl = String.length hay and nl = String.length needle in
  if nl = 0 then true
  else begin
    let rec matches offset i =
      i = nl || (hay.[offset + i] = needle.[i] && matches offset (i + 1))
    in
    let rec go i =
      if i + nl > hl then false
      else if matches i 0 then true
      else go (i + 1)
    in
    go 0
  end

(* --- cli/common/db_worker.cljs --- *)

let ident_wire s = Wire.Keyword s

let minimal_list_item (e : entity) : (Wire.t * Wire.t) list =
  let m =
    [ (Wire.keyword "db/id", Wire.Int e.id)
    ; ( Wire.keyword "block/title",
        Ds_wire.transit_of_value
          (Option.value (Ldb.value e "block/title") ~default:Nil) )
    ; ( Wire.keyword "block/created-at",
        Ds_wire.transit_of_value
          (Option.value (Ldb.value e "block/created-at") ~default:Nil) )
    ; ( Wire.keyword "block/updated-at",
        Ds_wire.transit_of_value
          (Option.value (Ldb.value e "block/updated-at") ~default:Nil) )
    ]
  in
  let m =
    match Ldb.ident_of e with
    | Some ident -> (Wire.keyword "db/ident", ident_wire ident) :: m
    | None -> m
  in
  match Ldb.value e "logseq.property/type" with
  | Some (Keyword t) -> (Wire.keyword "logseq.property/type", ident_wire t) :: m
  | _ -> m

let uuid_str e =
  match Ldb.value e "block/uuid" with
  | Some (Uuid u) -> Some u
  | _ -> None

let tagged_ids db ident =
  match entity db (Ident ident) with
  | Some tag ->
      datoms db Avet ~a:"block/tags" ~v:(Ref tag.id) ()
      |> Seq.map (fun (d : datom) -> d.e)
  | None -> Seq.empty

let tagged_entities db ident =
  tagged_ids db ident |> Seq.filter_map (Ldb.ent_of_id db) |> List.of_seq

let property_entities db = tagged_entities db "logseq.class/Property"
let class_entities db = tagged_entities db "logseq.class/Tag"

let matching_titles db ident matches =
  tagged_ids db ident |> Seq.filter_map (fun id ->
    match find_datom db Eavt ~e:id ~a:"block/title" () with
    | Some { v = String title; _ } when matches title -> Some id
    | _ -> None)

let map_drop_keys drop (pairs : (Wire.t * Wire.t) list) =
  List.filter (fun (k, _) -> not (List.mem k (List.map Wire.keyword drop))) pairs

let set_uuid_string (pairs : (Wire.t * Wire.t) list) =
  List.map
    (fun (k, v) ->
      match k, v with
      | Wire.Keyword "block/uuid", Wire.Uuid u -> (k, Wire.String u)
      | _ -> (k, v))
    pairs

let entity_expand_pairs (e : entity) ~dissoc_attrs
    ~(ref_idents : string list) ~(contents : string list) :
    (Wire.t * Wire.t) list =
  let pairs =
    match Ds_wire.entity_map_wire e with
    | Wire.Map pairs -> map_drop_keys dissoc_attrs pairs
    | _ -> []
  in
  let pairs = set_uuid_string pairs in
  List.fold_left
    (fun acc attr ->
      if List.exists (fun (k, _) -> k = Wire.keyword attr) acc then
        let idents =
          Ldb.ref_ents e attr
          |> List.filter_map Ldb.ident_of
          |> List.map ident_wire
        in
        List.map
          (fun (k, v) -> if k = Wire.keyword attr then (k, Wire.List idents) else (k, v))
          acc
      else acc)
    pairs ref_idents
  |> fun pairs ->
  List.fold_left
    (fun acc attr ->
      if List.exists (fun (k, _) -> k = Wire.keyword attr) acc then
        match Ldb.ref_ent e attr with
        | Some v ->
            List.map
              (fun (k, v') ->
                if k = Wire.keyword attr then
                  (k,
                   match Ldb.property_value_content v with
                   | Some s -> Wire.String s
                   | None -> Wire.Nil)
                else (k, v'))
              acc
        | None -> acc
      else acc)
    pairs contents

let cli_list_properties db (opts : Wire.t option) : Wire.t =
  let expand =
    match opts with
    | Some t -> opt_bool t "expand" ~default:false
    | None -> false
  in
  let include_built_in =
    match opts with
    | Some t -> opt_bool t "include-built-in" ~default:true
    | None -> true
  in
  Wire.List
    (property_entities db
     |> List.filter (fun e -> include_built_in || not (Ldb.built_in e))
     |> List.map (fun e ->
            if expand then
              Wire.Map
                (entity_expand_pairs e
                   ~dissoc_attrs:
                     [ "block/tags"; "block/order"; "block/refs"
                     ; "block/name"; "db/index"
                     ; "logseq.property.embedding/hnsw-label-updated-at"
                     ; "logseq.property/default-value" ]
                   ~ref_idents:[ "logseq.property/classes" ]
                   ~contents:[ "logseq.property/description" ])
            else
              Wire.Map
                (( Wire.keyword "db/cardinality",
                   (match Ldb.value e "db/cardinality" with
                    | Some (Keyword c) -> ident_wire c
                    | _ -> ident_wire "db.cardinality/one") )
                 :: minimal_list_item e)))

let cli_list_tags db (opts : Wire.t option) : Wire.t =
  let expand =
    match opts with
    | Some t -> opt_bool t "expand" ~default:false
    | None -> false
  in
  let include_built_in =
    match opts with
    | Some t -> opt_bool t "include-built-in" ~default:true
    | None -> true
  in
  Wire.List
    (class_entities db
     |> List.filter (fun e -> include_built_in || not (Ldb.built_in e))
     |> List.map (fun e ->
            if expand then
              let pairs =
                entity_expand_pairs e
                  ~dissoc_attrs:
                    [ "block/tags"; "block/order"; "block/refs"
                    ; "block/name"
                    ; "logseq.property.embedding/hnsw-label-updated-at" ]
                  ~ref_idents:
                    [ "logseq.property.class/extends"
                    ; "logseq.property.class/properties" ]
                  ~contents:[ "logseq.property/description" ]
              in
              (* :logseq.property.view/type → its db/ident *)
              let pairs =
                match Ldb.ref_ent e "logseq.property.view/type" with
                | Some vt ->
                    List.map
                      (fun (k, v) ->
                        if k = Wire.keyword "logseq.property.view/type" then
                          (k,
                           match Ldb.ident_of vt with
                           | Some i -> ident_wire i
                           | None -> Wire.Nil)
                        else (k, v))
                      pairs
                | None -> pairs
              in
              Wire.Map pairs
            else Wire.Map (minimal_list_item e)))

let ref_ident_of_value db (v : value) : string option =
  match v with
  | Keyword k -> Some k
  | Ref id ->
      (match entity db (Entity_id id) with
       | Some e -> Ldb.ident_of e
       | None -> None)
  | _ -> None

let ref_to_ident (e : entity) (a : attr) : Wire.t option =
  match Ldb.ref_ent e a with
  | Some r ->
      (match Ldb.ident_of r with
       | Some i -> Some (ident_wire i)
       | None -> None)
  | None -> None

let minimal_task_item (e : entity) : (Wire.t * Wire.t) list =
  let m = minimal_list_item e in
  let m =
    match ref_to_ident e "logseq.property/status" with
    | Some v -> (Wire.keyword "logseq.property/status", v) :: m
    | None -> (Wire.keyword "logseq.property/status", Wire.Nil) :: m
  in
  let m =
    match ref_to_ident e "logseq.property/priority" with
    | Some v -> (Wire.keyword "logseq.property/priority", v) :: m
    | None -> (Wire.keyword "logseq.property/priority", Wire.Nil) :: m
  in
  let m =
    ( Wire.keyword "logseq.property/scheduled",
      Ds_wire.transit_of_value
        (Option.value (Ldb.value e "logseq.property/scheduled")
           ~default:Nil) )
    :: m
  in
  ( Wire.keyword "logseq.property/deadline",
    Ds_wire.transit_of_value
      (Option.value (Ldb.value e "logseq.property/deadline") ~default:Nil) )
  :: m

let cli_list_tasks db (opts : Wire.t option) : Wire.t =
  let status, priority, content =
    match opts with
    | Some t ->
        ( Option.bind (Wire.get "status" t) (function
              | Wire.Keyword k -> Some k
              | Wire.String s -> Some s
              | Wire.Map _ -> None
              | _ -> None)
        , Option.bind (Wire.get "priority" t) (function
              | Wire.Keyword k -> Some k
              | Wire.String s -> Some s
              | _ -> None)
        , opt_str t "content" )
    | None -> (None, None, None)
  in
  let task_entities =
    match entity db (Ident "logseq.class/Task") with
    | Some tag ->
        List.of_seq (datoms db Avet ~a:"block/tags" ~v:(Ref tag.id) ())
        |> List.filter_map (fun (d : datom) -> entity db (Entity_id d.e))
    | None -> []
  in
  Wire.List
    (task_entities
     |> List.filter (fun e ->
            match status with
            | Some s -> ref_to_ident e "logseq.property/status"
                        = Some (ident_wire s)
            | None -> true)
     |> List.filter (fun e ->
            match priority with
            | Some p -> ref_to_ident e "logseq.property/priority"
                        = Some (ident_wire p)
            | None -> true)
     |> List.filter (fun e ->
            match content with
            | Some c ->
                let needle = Unicode.lowercase c in
                (match Ldb.string_value e "block/title" with
                 | Some t -> str_contains (Unicode.lowercase t) needle
                 | None -> false)
            | None -> true)
     |> List.map (fun e -> Wire.Map (minimal_task_item e)))

(* list-nodes helpers *)
let is_schema_definition (e : entity) : bool =
  let tag_idents =
    List.filter_map Ldb.ident_of (Ldb.ref_ents e "block/tags")
  in
  List.mem "logseq.class/Tag" tag_idents
  || List.mem "logseq.class/Property" tag_idents

let ordinary_node_entities db : entity list =
  let pages =
    List.of_seq (datoms db Avet ~a:"block/name" ())
    |> List.filter_map (fun (d : datom) -> entity db (Entity_id d.e))
  in
  let blocks =
    List.of_seq (datoms db Avet ~a:"block/page" ())
    |> List.filter_map (fun (d : datom) -> entity db (Entity_id d.e))
  in
  let tbl : (entity_id, entity) Hashtbl.t = Hashtbl.create 256 in
  List.iter
    (fun e -> if not (is_schema_definition e) then Hashtbl.replace tbl e.id e)
    (pages @ blocks);
  Hashtbl.fold (fun _ e acc -> e :: acc) tbl []

let has_all_tag_ids (e : entity) (tag_ids : entity_id list) : bool =
  match tag_ids with
  | [] -> true
  | _ ->
      let node_tags = Ldb.ref_ids e "block/tags" in
      List.for_all (fun t -> List.mem t node_tags) tag_ids

let has_all_properties (e : entity) (property_idents : string list) : bool =
  match property_idents with
  | [] -> true
  | _ ->
      List.for_all
        (fun ident -> Option.is_some (Ldb.value e ident))
        property_idents

let minimal_node_item (e : entity) : (Wire.t * Wire.t) list =
  let page = Ldb.ref_ent e "block/page" in
  let is_block = Option.is_some page in
  let m =
    minimal_list_item e
    |> fun m ->
    ( Wire.keyword "node/type", Wire.String (if is_block then "block" else "page") )
    :: ( Wire.keyword "block/uuid",
         match Ldb.value e "block/uuid" with
         | Some (Uuid u) -> Wire.Uuid u
         | _ -> Wire.Nil )
    :: m
  in
  let m =
    match Ldb.ident_of e with
    | Some i -> (Wire.keyword "db/ident", ident_wire i) :: List.remove_assoc (Wire.keyword "db/ident") m
    | None -> m
  in
  let m =
    match page with
    | Some p ->
        (Wire.keyword "block/page-id", Wire.Int p.id)
        :: ( Wire.keyword "block/page-title",
             Ds_wire.transit_of_value
               (Option.value (Ldb.value p "block/title") ~default:Nil) )
        :: m
    | None -> m
  in
  let m =
    match Ldb.value e "logseq.property.asset/type" with
    | Some v -> (Wire.keyword "logseq.property.asset/type", Ds_wire.transit_of_value v) :: m
    | None -> m
  in
  match Ldb.value e "logseq.property.asset/size" with
  | Some v -> (Wire.keyword "logseq.property.asset/size", Ds_wire.transit_of_value v) :: m
  | None -> m

let cli_list_nodes db (opts : Wire.t option) : Wire.t =
  let tag_ids, property_idents =
    match opts with
    | Some t ->
        ( (match Wire.get "tag-ids" t with
           | Some l ->
               List.filter_map
                 (fun w ->
                   match w with
                   | Wire.Int id -> Some id
                   | _ -> None)
                 (Wire.as_seq l)
           | None -> [])
        , match Wire.get "property-idents" t with
          | Some l ->
              List.filter_map
                (function Wire.Keyword k -> Some k | Wire.String s -> Some s | _ -> None)
                (Wire.as_seq l)
          | None -> [] )
    | None -> ([], [])
  in
  Wire.List
    (ordinary_node_entities db
     |> List.filter (fun e -> has_all_tag_ids e tag_ids)
     |> List.filter (fun e -> has_all_properties e property_idents)
     |> List.map (fun e -> Wire.Map (minimal_node_item e)))

let parse_time (t : Wire.t option) : Time.epoch_ms option =
  match t with
  | Some (Wire.Int n) -> Some (Time.epoch_ms (Int64.of_int n))
  | Some (Wire.Float f) -> Some (Time.epoch_ms_of_float f)
  | Some (Wire.String s) ->
      (* cljs (js/Date.parse value) — ISO/US/month-name date strings *)
      Option.map Time.epoch_ms (Date_time_util.js_date_parse s)
  | _ -> None

let cli_list_pages db (opts : Wire.t option) : Wire.t =
  let expand, include_hidden, include_built_in, include_journal,
      journal_only, created_after, updated_after =
    match opts with
    | Some t ->
        ( opt_bool t "expand" ~default:false
        , opt_bool t "include-hidden" ~default:false
        , opt_bool t "include-built-in" ~default:true
        , opt_bool t "include-journal" ~default:true
        , opt_bool t "journal-only" ~default:false
        , parse_time (Wire.get "created-after" t)
        , parse_time (Wire.get "updated-after" t) )
    | None -> (false, false, true, true, false, None, None)
  in
  let pages =
    List.of_seq (datoms db Avet ~a:"block/name" ())
    |> List.filter_map (fun (d : datom) -> entity db (Entity_id d.e))
    |> List.filter (fun e -> include_hidden || not (Ldb.hidden e))
    |> List.filter (fun e -> include_built_in || not (Ldb.built_in e))
    |> List.filter (fun e ->
           let j = Ldb.is_journal e in
           if journal_only then j else not (not include_journal && j))
    |> List.filter (fun e ->
           match created_after with
           | Some ms ->
               (match Ldb.value e "block/created-at" with
                | Some (Int64 n) -> Time.compare_epoch_ms (Time.epoch_ms n) ms > 0
                | Some (Instant i) -> Time.compare_epoch_ms (Time.epoch_ms i) ms > 0
                | Some (Float f) ->
                  Time.compare_epoch_ms (Time.epoch_ms_of_float f) ms > 0
                | _ -> false)
           | None -> true)
    |> List.filter (fun e ->
           match updated_after with
           | Some ms ->
               (match Ldb.value e "block/updated-at" with
                | Some (Int64 n) -> Time.compare_epoch_ms (Time.epoch_ms n) ms > 0
                | Some (Instant i) -> Time.compare_epoch_ms (Time.epoch_ms i) ms > 0
                | Some (Float f) ->
                  Time.compare_epoch_ms (Time.epoch_ms_of_float f) ms > 0
                | _ -> false)
           | None -> true)
  in
  Wire.List
    (List.map
       (fun e ->
         if expand then
           Wire.Map
             ((Wire.keyword "db/id", Wire.Int e.id)
              :: (match Ldb.ident_of e with
                  | Some i -> [ (Wire.keyword "db/ident", ident_wire i) ]
                  | None -> [])
              @ [ ( Wire.keyword "block/uuid",
                    match uuid_str e with
                    | Some u -> Wire.String u
                    | None -> Wire.Nil )
                ; ( Wire.keyword "block/title",
                    Ds_wire.transit_of_value
                      (Option.value (Ldb.value e "block/title") ~default:Nil) )
                ; ( Wire.keyword "block/created-at",
                    Ds_wire.transit_of_value
                      (Option.value (Ldb.value e "block/created-at")
                         ~default:Nil) )
                ; ( Wire.keyword "block/updated-at",
                    Ds_wire.transit_of_value
                      (Option.value (Ldb.value e "block/updated-at")
                         ~default:Nil) )
                ])
         else Wire.Map (minimal_list_item e))
       pages)

(* --- api/db-based/tools.cljs --- *)

let api_list_properties db (opts : Wire.t option) : Wire.t =
  let expand =
    match opts with
    | Some t -> opt_bool t "expand" ~default:false
    | None -> false
  in
  Wire.List
    (property_entities db
     |> List.map (fun e ->
            if expand then
              Wire.Map
                (entity_expand_pairs e
                   ~dissoc_attrs:
                     [ "block/tags"; "block/order"; "block/refs"
                     ; "block/name"; "db/index"
                     ; "logseq.property/default-value" ]
                   ~ref_idents:[ "logseq.property/classes" ]
                   ~contents:[ "logseq.property/description" ])
            else
              Wire.Map
                [ ( Wire.keyword "block/title",
                    Ds_wire.transit_of_value
                      (Option.value (Ldb.value e "block/title") ~default:Nil) )
                ; ( Wire.keyword "block/uuid",
                    match uuid_str e with
                    | Some u -> Wire.String u
                    | None -> Wire.Nil )
                ]))

let api_list_tags db (opts : Wire.t option) : Wire.t =
  let expand =
    match opts with
    | Some t -> opt_bool t "expand" ~default:false
    | None -> false
  in
  Wire.List
    (class_entities db
     |> List.map (fun e ->
            if expand then
              let pairs =
                entity_expand_pairs e
                  ~dissoc_attrs:
                    [ "block/tags"; "block/order"; "block/refs"; "block/name" ]
                  ~ref_idents:
                    [ "logseq.property.class/extends"
                    ; "logseq.property.class/properties" ]
                  ~contents:[ "logseq.property/description" ]
              in
              let pairs =
                match Ldb.ref_ent e "logseq.property.view/type" with
                | Some vt ->
                    List.map
                      (fun (k, v) ->
                        if k = Wire.keyword "logseq.property.view/type" then
                          (k,
                           match Ldb.ident_of vt with
                           | Some i -> ident_wire i
                           | None -> Wire.Nil)
                        else (k, v))
                      pairs
                | None -> pairs
              in
              Wire.Map pairs
            else
              Wire.Map
                [ ( Wire.keyword "block/title",
                    Ds_wire.transit_of_value
                      (Option.value (Ldb.value e "block/title") ~default:Nil) )
                ; ( Wire.keyword "block/uuid",
                    match uuid_str e with
                    | Some u -> Wire.String u
                    | None -> Wire.Nil )
                ]))

let api_list_pages db (opts : Wire.t option) : Wire.t =
  let expand =
    match opts with
    | Some t -> opt_bool t "expand" ~default:false
    | None -> false
  in
  Wire.List
    (List.of_seq (datoms db Avet ~a:"block/name" ())
     |> List.filter_map (fun (d : datom) -> entity db (Entity_id d.e))
     |> List.filter (fun e -> not (Ldb.hidden e))
     |> List.map (fun e ->
            if expand then
              Wire.Map
                [ ( Wire.keyword "block/uuid",
                    match uuid_str e with
                    | Some u -> Wire.String u
                    | None -> Wire.Nil )
                ; ( Wire.keyword "block/title",
                    Ds_wire.transit_of_value
                      (Option.value (Ldb.value e "block/title") ~default:Nil) )
                ; ( Wire.keyword "block/created-at",
                    Ds_wire.transit_of_value
                      (Option.value (Ldb.value e "block/created-at")
                         ~default:Nil) )
                ; ( Wire.keyword "block/updated-at",
                    Ds_wire.transit_of_value
                      (Option.value (Ldb.value e "block/updated-at")
                         ~default:Nil) )
                ]
            else
              Wire.Map
                [ ( Wire.keyword "block/title",
                    Ds_wire.transit_of_value
                      (Option.value (Ldb.value e "block/title") ~default:Nil) )
                ; ( Wire.keyword "block/uuid",
                    match uuid_str e with
                    | Some u -> Wire.String u
                    | None -> Wire.Nil )
                ]))

let remove_hidden_properties (pairs : (Wire.t * Wire.t) list) =
  List.filter
    (fun (k, _) ->
      match k with
      | Wire.Keyword "block/tx-id" -> false
      | Wire.Keyword a ->
          (match Schema.split_namespaced_attr a with
           | Some ns, _ -> ns <> "block.temp"
           | _ -> true)
      | _ -> true)
    pairs

let api_get_page_data db (title : string) : Wire.t =
  match Ldb.get_page db (String title) with
  | Some page ->
      let entity_pairs =
        (match Ds_wire.entity_map_wire page with
         | Wire.Map pairs -> pairs
         | _ -> [])
        |> remove_hidden_properties
        |> map_drop_keys [ "block/tags"; "block/refs" ]
        |> set_uuid_string
      in
      let blocks =
        Ldb.get_page_blocks db page.id
        |> List.map (fun (p : pulled_entity) ->
               match
                 Option.bind
                   (entity db (Entity_id p.pulled_id))
                   Db_content.recur_replace_uuid_in_block_title
               with
               | Some t ->
                   { p with
                     pulled_attrs =
                       (Keyword "block/title", Pulled_scalar (String t))
                       :: List.remove_assoc
                            (Keyword "block/title") p.pulled_attrs }
               | None -> p)
        |> fun bs -> Outliner_tree.page_blocks_vec_tree db bs page
      in
      let blocks' =
        List.map
          (fun w ->
            match w with
            | Wire.Map pairs ->
                Wire.Map
                  (pairs
                   |> remove_hidden_properties
                   |> map_drop_keys [ "block/children"; "block/page" ]
                   |> set_uuid_string)
            | _ -> w)
          blocks
      in
      Wire.Map
        [ (Wire.keyword "entity", Wire.Map entity_pairs)
        ; (Wire.keyword "blocks", Wire.List blocks')
        ]
  | None -> Wire.nil

(* CLI search is literal substring matching, including for short queries and
   punctuation. Only outline scopes apply the graph visibility rules. *)
let cli_search db scope query include_hidden =
  let needle = Unicode.lowercase query in
  let matches text = str_contains (Unicode.lowercase text) needle in
  let result id =
    let field attr =
      match find_datom db Eavt ~e:id ~a:attr () with
      | Some d -> Some (Wire.keyword attr, Ds_wire.transit_of_value d.v)
      | None -> None
    in
    Wire.Map ((Wire.keyword "db/id", Wire.Int id)
              :: List.filter_map field [ "block/title"; "db/ident" ])
  in
  let schema_items ident =
    matching_titles db ident matches |> Seq.map result |> List.of_seq
  in
  let visible id =
    if include_hidden then not (Search_index.hidden_datom ~include_hidden:true db id)
    else not (Search_index.hidden_entity_datom ~outline:true db id)
  in
  let outline_items attr =
    datoms db Aevt ~a:attr ()
    |> Seq.filter_map (fun (d : datom) ->
      match d.v with
      | String text when matches text && visible d.e -> Some (result d.e)
      | _ -> None)
    |> List.of_seq
  in
  Wire.Array (match scope with
    | "property" -> schema_items "logseq.class/Property"
    | "tag" -> schema_items "logseq.class/Tag"
    | "block" -> outline_items "block/title"
    | "page" -> outline_items "block/name"
    | _ -> invalid_arg "invalid search scope")

let resolve_live_page_by_name db name : entity option =
  let live_pages =
    Ldb.pages_by_name db name
    |> List.filter_map (fun (d : datom) ->
        match Ldb.ent_of_id db d.e with
        | Some page when not (Ldb.recycled page) -> Some page
        | _ -> None)
  in
  let live_journal () =
    match
      Option.bind (Ldb.journal_page_id_by_title db name) (Ldb.ent_of_id db)
    with
    | Some j when not (Ldb.recycled j) -> Some j
    | _ -> None
  in
  match Ldb.select_page_name_candidate name live_pages with
  | Some page when not (Ldb.is_journal page) -> Some page
  | Some page -> (
      match live_journal () with Some _ as j -> j | None -> Some page)
  | None -> (
      match live_journal () with
      | Some _ as j -> j
      | None -> Ldb.get_page_by_ns_path ~exclude_recycled:true db name)

let lookup_named db kind name selector =
  let ids =
    match kind with
    | "live-page" -> (
        match resolve_live_page_by_name db name with
        | Some page -> [ Entity_id page.id ]
        | None -> [])
    | "page" | "tag" | "property" ->
        let accepts =
          match kind with
          | "page" -> (fun _ -> true)
          | "tag" -> Ldb.is_class
          | "property" -> Ldb.is_property
          | _ -> invalid_arg "invalid lookup kind"
        in
        let ids =
          Ldb.pages_by_name db name
          |> List.filter_map (fun (d : datom) ->
              if kind = "page" || Option.fold ~none:false ~some:accepts (Ldb.ent_of_id db d.e)
              then Some (Entity_id d.e) else None)
        in
        (match kind, ids with
         | "tag", [] ->
             let normalized = Unicode.lowercase (Unicode.trim name) in
             matching_titles db "logseq.class/Tag"
               (fun title -> Unicode.lowercase (Unicode.trim title) = normalized)
             |> Seq.map (fun id -> Entity_id id) |> List.of_seq
         | _ -> ids)
    | _ -> invalid_arg "invalid lookup kind"
  in
  Ds_timed.pull_many_string ~caller:__FUNCTION__ db (Ds_wire.edn_text_of_arg selector) ids
  |> List.filter_map (Option.map Ds_wire.transit_of_pulled)
  |> fun rows -> Wire.Array rows

(* The parent index is in entity order. Project each sibling's ordering
   key once. Materialize full entities only when the ordered walk needs them. *)
let iter_agent_children db ~budget (parent:entity) visit =
  let order_key (order,uuid) (d:datom) = match d.a,d.v with
    | "block/order",String s -> Some s,uuid
    | "block/uuid",Uuid id -> order,Some id
    | _ -> order,uuid in
  let children = fold_datoms (fun acc (d:datom) ->
    budget ();
    match fold_datoms order_key (None,None) db Eavt ~e:d.e () with
    | order,Some uuid -> (order,uuid,d.e) :: acc
    | _ -> acc) [] db Avet ~a:"block/parent" ~v:(Ref parent.id) () in
  let compare = Ldb.compare_block_order ~order_of:(fun (order,_,_) -> order)
      ~uuid_of:(fun (_,uuid,_) -> uuid) in
  List.iter (fun (_,_,id) ->
    budget ();
    Option.iter visit (entity db (Entity_id id))) (List.sort compare children)

(* One immutable worker snapshot per agent read. Restrict traversal before
   projecting titles, and never expand references or return entity maps. *)
let agent_read db root operation selector =
  let start = Time.monotonic_now () in
  let expired () = Time.diff_monotonic_ms start (Time.monotonic_now ()) >= 4_500. in
  let exception Stop of string in
  let budget () = if expired () then raise (Stop "time") in
  let lookup id = entity db (Lookup_ref ("block/uuid", Uuid id)) in
  let visible (e : entity) =
    not (Search_index.hidden_entity_datom ~outline:true db e.id)
    && not (Ldb.hidden e || Ldb.closed_value e || Ldb.asset e)
    && Option.is_none (Ldb.value e "block/closed-value-property")
    && Option.is_none (Ldb.value e "logseq.property/created-from-property") in
  let title e = match Ldb.value e "block/title" with
    | Some (String text) -> text
    | _ -> "" in
  let rows = ref [] and remaining_bytes = ref 65_000 and count = ref 0 in
  let charge ~overhead text =
    let available = !remaining_bytes - overhead in
    (* Both host lengths are lower bounds on UTF-8 bytes. Avoid scanning
       arbitrarily large titles when a row cannot possibly fit. *)
    if String.length text > available then raise (Stop "bytes");
    let used = Worker_text.utf8_length text in
    if used > available then raise (Stop "bytes");
    remaining_bytes := available - used
  in
  let emit depth e =
    budget ();
    match uuid_str e with
    | None -> ()
    | Some _ when operation = "searchBlocks" && Ldb.is_page e -> ()
    | Some uuid ->
        let text = title e in
        if !count >= 100 then raise (Stop "rows");
        charge ~overhead:96 text;
        incr count;
        rows := Wire.Array [Wire.Uuid uuid; Wire.String text; Wire.Int depth] :: !rows in
  let require = function
    | Some e when visible e -> e
    | _ -> raise (Stop "notFound") in
  let run () =
    let scope = match root with
      | Wire.Nil -> None
      | Wire.Uuid id -> Some (require (lookup id))
      | _ -> invalid_arg "Invalid agent root" in
    let inside e = match scope with
      | None -> true
      | Some ancestor ->
          let rec walk remaining (item : entity) =
            budget ();
            if item.id = ancestor.id then true
            else if remaining = 0 || not (visible item) then false
            else Option.fold ~none:false ~some:(walk (remaining - 1)) (Ldb.ref_ent item "block/parent") in
          walk 128 e in
    let rec visit matches depth e =
      budget ();
      if visible e then begin
        if depth > 8 then raise (Stop "depth");
        if matches e then emit depth e;
        iter_agent_children db ~budget e (visit matches (depth+1))
      end in
    let scan datoms accept =
      Seq.iter (fun (d : datom) ->
        budget ();
        if accept d then match entity db (Entity_id d.e) with
          | Some e when visible e -> emit 0 e
          | _ -> ()) datoms in
    match operation, selector with
    | ("selection" | "inspect" | "inspectMove"), Wire.Array ids ->
        if List.length ids > 101 then raise (Stop "rows");
        (* The destination comes first. An ancestor in the moving set would
           either form a cycle or be canonicalized away by the outliner,
           making the approval preview disagree with the actual move. *)
        let module String_set = Set.Make (String) in
        let moving = match operation, ids with
          | "inspectMove", _ :: sources ->
              List.fold_left (fun set -> function
                | Wire.Uuid id -> String_set.add id set
                | _ -> invalid_arg "Invalid move source") String_set.empty sources
          | _ -> String_set.empty in
        let rec check_parent depth e =
          budget ();
          match Ldb.ref_ent e "block/parent" with
          | None -> ()
          | Some parent ->
              if depth = 0 then raise (Stop "depth");
              if Option.exists (fun id -> String_set.mem id moving) (uuid_str parent)
              then raise (Stop "denied");
              check_parent (depth - 1) parent in
        List.iter (function
          | Wire.Uuid id ->
              budget ();
              (match lookup id with
               | Some e when visible e && inside e ->
                   if operation = "selection" then rows := Wire.Uuid id :: !rows
                   else (
                     if operation = "inspectMove" then check_parent 128 e;
                     let parent = match Ldb.ref_ent e "block/parent" with
                       | Some parent when inside parent && visible parent ->
                           Option.fold ~none:Wire.Nil ~some:(fun id -> Wire.Uuid id) (uuid_str parent)
                       | _ -> Wire.Nil in
                     let text = title e in
                     charge ~overhead:128 text;
                     rows := Wire.Array [Wire.Uuid id; Wire.String text; parent;
                       Wire.Bool (Ldb.is_page e); Wire.Bool (Outliner_validate.built_in_entity e)] :: !rows)
               | _ when operation = "selection" -> ()
               | _ -> raise (Stop "denied"))
          | _ -> invalid_arg "Invalid agent target") ids
    | ("getPage" | "getBlock" | "checkPage" | "checkBlock" | "checkTarget"), Wire.Uuid uuid ->
        let e = require (lookup uuid) in
        if not (inside e) then raise (Stop "denied");
        if operation <> "checkTarget" &&
           Ldb.is_page e <> (operation = "getPage" || operation = "checkPage")
        then raise (Stop "notFound");
        if operation = "getPage" || operation = "getBlock"
        then visit (fun _ -> true) 0 e else emit 0 e
    | "searchBlocks", Wire.String query when Unicode.trim query <> "" ->
        let needle = Unicode.lowercase query in
        let matches text = str_contains (Unicode.lowercase text) needle in
        (match scope with
         | Some e -> visit (fun item -> matches (title item)) 0 e
         | None -> scan (datoms db Aevt ~a:"block/title" ())
             (fun d -> match d.v with String text -> matches text | _ -> false))
    | "listPages", Wire.Nil when scope = None ->
        scan (datoms db Avet ~a:"block/name" ()) (fun _ -> true)
    | ("listTags" | "listProperties"), Wire.Nil when scope = None ->
        let ident = if operation = "listTags" then "logseq.class/Tag" else "logseq.class/Property" in
        Option.iter (fun (tag : entity) ->
          scan (datoms db Avet ~a:"block/tags" ~v:(Ref tag.id) ()) (fun _ -> true))
          (entity db (Ident ident))
    | _ -> raise (Stop "denied") in
  let status = try run (); Wire.Nil with Stop reason -> Wire.String reason in
  Wire.Array [Wire.Int db.max_tx; status; Wire.Array (List.rev !rows)]

let register_cli_endpoints () =
  Read_query.register "thread-api/agent-read" (fun args ->
    with_conn args (fun db ->
      match args with
      | [_; root; Wire.String operation; selector] ->
          Db_worker_effect.pure (agent_read db root operation selector)
      | _ -> invalid_arg "Invalid agent read"));
  Read_query.register "thread-api/lookup-named" (fun args ->
      with_conn args (fun db ->
        match args with
        | [_; Wire.String kind; Wire.String name; selector] ->
            Db_worker_effect.pure (lookup_named db kind name selector)
        | _ -> invalid_arg "invalid named lookup"));
  Read_query.register "thread-api/parse-markdown-blocks" (fun args ->
      match arg args 1 with
      | Some (Wire.String text) -> Db_worker_effect.pure (Markdown_blocks.of_markdown text)
      | _ -> invalid_arg "invalid markdown input");
  Read_query.register "thread-api/cli-search" (fun args ->
      with_conn args (fun db ->
        match arg args 1, arg args 2, arg args 3 with
        | Some (Wire.String scope), Some (Wire.String query), Some (Wire.Bool include_hidden) ->
            Db_worker_effect.pure (cli_search db scope query include_hidden)
        | _ -> invalid_arg "invalid search request"));
  Read_query.register "thread-api/cli-list-properties" (fun args ->
      with_conn args (fun db -> Db_worker_effect.pure (cli_list_properties db (arg args 1))));
  Read_query.register "thread-api/cli-list-tags" (fun args ->
      with_conn args (fun db -> Db_worker_effect.pure (cli_list_tags db (arg args 1))));
  Read_query.register "thread-api/cli-list-pages" (fun args ->
      with_conn args (fun db -> Db_worker_effect.pure (cli_list_pages db (arg args 1))));
  Read_query.register "thread-api/cli-list-tasks" (fun args ->
      with_conn args (fun db -> Db_worker_effect.pure (cli_list_tasks db (arg args 1))));
  Read_query.register "thread-api/cli-list-nodes" (fun args ->
      with_conn args (fun db -> Db_worker_effect.pure (cli_list_nodes db (arg args 1))));
  Read_query.register "thread-api/api-get-page-data" (fun args ->
      with_conn args (fun db ->
          Db_worker_effect.pure
            (match Option.bind (arg args 1) Wire.as_string with
             | Some title -> api_get_page_data db title
             | None -> Wire.nil)));
  Read_query.register "thread-api/api-list-properties" (fun args ->
      with_conn args (fun db -> Db_worker_effect.pure (api_list_properties db (arg args 1))));
  Read_query.register "thread-api/api-list-tags" (fun args ->
      with_conn args (fun db -> Db_worker_effect.pure (api_list_tags db (arg args 1))));
  Read_query.register "thread-api/api-list-pages" (fun args ->
      with_conn args (fun db -> Db_worker_effect.pure (api_list_pages db (arg args 1))));
  Dispatcher.register "thread-api/api-build-upsert-nodes-edn" (fun args ->
      with_conn args (fun db ->
          let ops =
            match arg args 1 with
            | Some (Wire.Array xs | Wire.List xs) -> xs
            | _ -> []
          in
          Db_worker_effect.pure (Api_tools.build_upsert_nodes_edn db ops)));
  Dispatcher.register "thread-api/api-build-insert-block-tree" (fun args ->
      with_conn args (fun db ->
          Db_worker_effect.pure
            (Api_tools.build_insert_block_tree db
               (Option.value (arg args 1) ~default:Wire.Nil))));
  Dispatcher.register "thread-api/api-build-move-blocks" (fun args ->
      with_conn args (fun db ->
          Db_worker_effect.pure
            (Api_tools.build_move_blocks db
               (Option.value (arg args 1) ~default:Wire.Nil))))

let init () =
  register_cli_endpoints ()

(* Faithful port of frontend.worker.plain-value: entities become
   plain maps whose ref values are reduced to {db/id, block/uuid,
   block/title, db/ident, ...} summaries, plus the explicit *-id/-uuid
   fields. Output is Wire.t, ready for transit encoding. *)

open Datascript

let field k v = (Wire.keyword k, v)

let rec datom_attr_value attr = function
  | [] -> None
  | (d : datom) :: rest ->
      if String.equal attr d.a then Some d.v else datom_attr_value attr rest

let map_get (k : string) (pairs : (Wire.t * Wire.t) list) : Wire.t option =
  List.find_map (function
    | Wire.Keyword key, v when String.equal key k -> Some v
    | _ -> None) pairs

let has_key k pairs = Option.is_some (map_get k pairs)

let assoc k v pairs = (Wire.keyword k, v) :: List.remove_assoc (Wire.keyword k) pairs

(* entity-plus/get-block-title: db-graph entities expose titles with
   stored page id-refs rewritten recursively; raw-title remains stored. *)
let display_title ?resolved ?is_journal db (e : entity) ~stored fallback =
  (* A literal stored title equal to the raw title renders identically
     across graph types, including already formatted journal titles. *)
  match stored, fallback with
  | Some (String text), String raw
    when text = raw && not (Db_content.title_has_id_ref (Some text)) ->
      Some text
  | _ ->
      let is_journal =
        match is_journal with Some b -> b | None -> Ldb.is_journal e
      in
      if Sqlite_util.db_based_graph db && not is_journal then
        match stored with
        | Some (String title) ->
            Db_content.recur_replace_uuid_in_block_title
              ~replace_block_refs:false ?resolved ~title e
        | _ ->
            (match fallback with
             | String s -> Some s
             | _ -> Db_content.block_title e)
      else Db_content.block_title e

(* class-extends-summaries — ancestor class idents for renderer card
   detection (Card + structured children) *)
let class_extends_summaries (e : entity) : Wire.t list =
  if not (Ldb.is_class e) then []
  else
    List.filter_map
      (fun parent ->
        match Ldb.ident_of parent with
        | Some ident -> Some (Wire.Map [ field "db/ident" (Wire.keyword ident) ])
        | None -> None)
      (Db_class.get_class_extends e)

(* ref-value->summary *)
let ref_value_summary ?resolved ?ident_of db (eid : entity_id) : Wire.t =
  let has_any = ref false in
  let tag_vals = ref [] in
  (* Read the summary fields and tags in one bounded entity slice. Never
     retain unrelated attributes such as large block/refs sets. *)
  let fields =
    fold_datoms (fun acc (d : datom) ->
      has_any := true;
      match d.a with
      | "block/tags" ->
          tag_vals := d.v :: !tag_vals;
          acc
      | "block/title" | "block/uuid" | "block/name" | "block/journal-day"
      | "db/ident" | "logseq.property/value" | "logseq.property/icon"
      | "logseq.property.class/hide-from-node"
      | "logseq.property/choice-checkbox-state" | "logseq.property.asset/type"
      | "logseq.property.asset/width" | "logseq.property.asset/height"
      | "logseq.property.asset/resize-metadata" | "logseq.property.asset/external-url" ->
          d :: acc
      | _ -> acc) [] db Eavt ~e:eid ()
    |> List.rev
  in
  if not !has_any then Wire.Map [ field "db/id" (Wire.Int eid) ]
  else
    let ident_of =
      match ident_of with
      | Some f -> f
      | None ->
          fun id ->
            match Ldb.ent_of_id db id with
            | Some t -> Ldb.ident_of t
            | None -> None
    in
    let get attr = List.find_map (fun (d : datom) ->
      if String.equal attr d.a then Some d.v else None) fields in
    let is_journal = ref false in
    let is_class = ref false in
    let tag_idents =
      List.filter_map
        (fun v ->
          match v with
          | Ref id ->
              (match ident_of id with
               | Some i ->
                   if String.equal i "logseq.class/Journal" then is_journal := true
                   else if String.equal i "logseq.class/Tag" then is_class := true;
                   Some (Wire.keyword i)
               | None -> None)
          | Keyword i ->
              if String.equal i "logseq.class/Journal" then is_journal := true
              else if String.equal i "logseq.class/Tag" then is_class := true;
              None
          | _ -> None)
        (List.rev !tag_vals)
    in
    let stored_title = get "block/title" in
    let raw_title =
      if !is_journal then
        match get "block/journal-day" with
        | Some (Int64 n) ->
            Option.map
              (fun day -> String (Ldb.journal_title_of_day day (Ldb.journal_title_format db)))
              (Datascript.Util.int64_to_int n)
        | _ -> None
      else stored_title
    in
    let m = [ field "db/id" (Wire.Int eid) ] in
    let m = match tag_idents with
      | [] -> m
      | ts -> field "block/tags" (Wire.Array ts) :: m
    in
    let add m attr =
      match get attr with
      | Some value -> field attr (Ds_wire.transit_of_value value) :: m
      | None -> m
    in
    let m = add m "block/uuid" in
    let entity_opt = ref None in
    let get_entity () =
      match !entity_opt with
      | Some _ as cached -> cached
      | None ->
          let e = Ldb.ent_of_id db eid in
          entity_opt := e;
          e
    in
    let m =
      match raw_title with
      | Some v ->
          let resolved_title =
            match stored_title, v with
            | Some (String text), String raw
              when text = raw && not (Db_content.title_has_id_ref (Some text)) ->
                Some text
            | _ ->
                (match get_entity () with
                 | Some e ->
                     display_title ?resolved ~is_journal:!is_journal db e
                       ~stored:stored_title v
                 | None -> None)
          in
          let m = match resolved_title with
            | Some title -> field "block/title" (Wire.String title) :: m
            | None -> m
          in
          field "block/raw-title" (Ds_wire.transit_of_value v) :: m
      | None -> m
    in
    let m = List.fold_left add m
      [ "block/name"; "block/journal-day"; "logseq.property/icon"
      ; "logseq.property.class/hide-from-node"
      ; "logseq.property/choice-checkbox-state"; "logseq.property/value"
      ; "logseq.property.asset/type"; "logseq.property.asset/width"
      ; "logseq.property.asset/height"; "logseq.property.asset/resize-metadata"
      ; "logseq.property.asset/external-url"; "db/ident" ]
    in
    let m =
      if not !is_class then m
      else
        match get_entity () with
        | Some e ->
            (match class_extends_summaries e with
             | [] -> m
             | xs -> assoc "logseq.property.class/extends" (Wire.Array xs) m)
        | None -> m
    in
    Wire.Map (List.rev m)

(* node-property-target-id — resolves a :node property value to the id of
   the node it targets. :node values are often stored as hidden property
   value blocks whose :block/title is the target's uuid; direct node refs
   resolve to themselves. A value block only stands in for its target
   through the property that created it, so property-ident must match the
   value block's creator. *)
let node_property_target_id db (value_id : entity_id) (property_ident : attr)
    : entity_id =
  match Ldb.ent_of_id db value_id with
  | Some pv -> (
      match Ldb.ref_ent pv "logseq.property/created-from-property" with
      | Some creator when Ldb.ident_of creator = Some property_ident -> (
          match Ldb.string_value pv "block/title" with
          | Some title when Ldb.is_uuid_string title -> (
              match entity db (Lookup_ref ("block/uuid", Uuid title)) with
              | Some target -> target.id
              | None -> invalid_arg ("Missing node property target: " ^ title))
          | _ -> value_id)
      | _ -> value_id)
  | None -> value_id

(* Test instrumentation: cljs property_1522_test counts
   worker-plain/attribute-value->plain calls per attr and
   worker-plain/entity-forward-map hydrations via with-redefs. *)
let attribute_value_to_plain_calls : (attr, int) Hashtbl.t = Hashtbl.create 7

let entity_forward_map_calls = ref 0

let plain_value_instrumentation_reset () =
  Hashtbl.reset attribute_value_to_plain_calls;
  entity_forward_map_calls := 0

(* attribute-value->plain — cljs ref-attr? takes only the attr; any numeric
   stored value under a ref attr is an entity id, so Int/Float values
   (e.g. restored datoms that kept their raw numeric tag) must summarize
   exactly like Ref *)
let property_value ~cache ~is_ref ~is_node ~summary db a v =
  let eid_opt =
    match v with
    | Ref id -> Some id
    | Int64 id -> Datascript.Util.int64_to_int id
    | Float f -> Some (int_of_float f)
    | _ -> None
  in
  match eid_opt with
  | Some id when is_ref ~cache db a ->
      let target = if is_node ~cache db a then node_property_target_id db id a else id in
      summary ~cache db target
  | _ -> Ds_wire.transit_of_value v

let plain_is_node ~cache:_ db attr =
  match entity db (Ident attr) with
  | Some p -> Ldb.value p "logseq.property/type" = Some (Keyword "node")
  | None -> false

let record_conversion a =
  Hashtbl.replace attribute_value_to_plain_calls a
    (1 + Option.value ~default:0
       (Hashtbl.find_opt attribute_value_to_plain_calls a))

let plain_summary ~cache:_ db id = ref_value_summary db id

let attribute_value_to_plain db a v =
  record_conversion a;
  property_value ~cache:() ~is_ref:(fun ~cache:() -> Ldb.ref_attr)
    ~is_node:plain_is_node ~summary:plain_summary db a v

(* Memoize reference summaries for one immutable read/render batch. The key
   includes the attribute because node-property targets can resolve through
   the property that created the value block. *)
type plain_ref_cache =
  { values : (attr * value, Wire.t) Hashtbl.t
  ; ref_attrs : (attr, bool) Hashtbl.t
  }

let new_plain_ref_cache () : plain_ref_cache =
  { values = Hashtbl.create 63; ref_attrs = Hashtbl.create 31 }

let cached_ref_attr cache db attr =
  match Hashtbl.find_opt cache.ref_attrs attr with
  | Some result -> result
  | None ->
      let result = Ldb.ref_attr db attr in
      Hashtbl.add cache.ref_attrs attr result;
      result

let is_cached_ref ~cache db attr =
  let is_ref = cached_ref_attr cache db attr in
  if is_ref then record_conversion attr;
  is_ref

let attribute_value_to_plain_cached ~(cache : plain_ref_cache) db attr value =
  match value with
  | Ref _ | Int64 _ | Float _ ->
      let key = attr, value in
      (match Hashtbl.find_opt cache.values key with
       | Some plain -> plain
       | None ->
           let plain =
             property_value ~cache ~is_ref:is_cached_ref ~is_node:plain_is_node
               ~summary:plain_summary db attr value
           in
           Hashtbl.add cache.values key plain;
           plain)
  | _ -> attribute_value_to_plain db attr value

(* number->letters / number->roman *)
let number_to_letters n =
  if n <= 0 then None
  else
    let rec loop n acc =
      if n <= 0 then acc
      else
        let offset = (n - 1) mod 26 in
        let ch = Char.chr (65 + offset) in
        loop ((n - offset) / 26) (String.make 1 ch ^ acc)
    in
    Some (loop n "")

let number_to_roman n =
  if n <= 0 then None
  else
    let pairs =
      [ (1000, "M"); (900, "CM"); (500, "D"); (400, "CD"); (100, "C");
        (90, "XC"); (50, "L"); (40, "XL"); (10, "X"); (9, "IX");
        (5, "V"); (4, "IV"); (1, "I") ]
    in
    let rec loop n pairs acc =
      match n, pairs with
      | 0, _ -> acc
      | _, [] -> acc
      | n, (value, numeral) :: more ->
          if n >= value then loop (n - value) pairs (acc ^ numeral)
          else loop n more acc
    in
    Some (loop n pairs "")

(* order-list-type-label *)
let order_list_type_label (v : value) : string option =
  match v with
  | String s -> Some s
  | Keyword s -> Some s
  | _ -> None

(* order-list-type *)
let order_list_type (block : entity) : string option =
  match Ldb.value block "logseq.property/order-list-type" with
  | Some ((String _ | Keyword _) as v) ->
      (match order_list_type_label v with
       | Some s -> Some (Unicode.lowercase s)
       | None -> None)
  | Some (Ref id) ->
      (match Ldb.ent_of_id block.db id with
       | Some e ->
           (match
              Ldb.string_value e "block/title",
              Ldb.string_value e "block/name",
              Ldb.ident_of e
            with
            | Some t, _, _ -> Some (Unicode.lowercase t)
            | None, Some n, _ -> Some (Unicode.lowercase n)
            | None, None, Some i ->
                Some
                  (Unicode.lowercase
                     (match String.rindex_opt i '/' with
                      | Some idx -> String.sub i (idx + 1) (String.length i - idx - 1)
                      | None -> i))
            | None, None, None -> None)
       | None -> None)
  | _ -> None

(* Ordinary siblings with the same order share a predecessor. At the
   next order, the indexed seek chooses the lowest eid among ties. *)
let index_siblings positions children =
  let stale = ref false in
  let ordered = List.filter_map (fun (child : entity) ->
    let order = Ldb.live_order child.db child.id in
    if order <> Ldb.string_value child "block/order" then stale := true;
    Option.map (fun key -> key, child) order) children in
  let ordered =
    if !stale then List.sort (fun (a, _) (b, _) -> String.compare a b) ordered
    else ordered in
  let current = ref None and previous = ref None in
  List.iter (fun (order, (child : entity)) ->
    (match !current with
     | Some (key, _, _, _) when key = order -> ()
     | _ -> previous := !current; current := None);
    let kind = order_list_type child in
    let index = match !previous with
      | Some (_, _, prior, n) when kind = prior -> n + 1
      | _ -> 1 in
    Hashtbl.replace positions child.id (kind, index);
    match !current with
    | Some (_, id, _, _) when id < child.id -> ()
    | _ -> current := Some (order, child.id, kind, index))
    ordered

let order_list_index ?(positions = Hashtbl.create 8) (block : entity)
    (target_type : string) : Wire.t option =
  let order_block (b : entity) = order_list_type b = Some target_type in
  (* Sparse reads use the bounded seek. If crowded keys would force a
     parent scan, index that sibling list once for the whole snapshot. *)
  let rec position (b : entity) =
    match Hashtbl.find_opt positions b.id with
    | Some (kind, n) -> if kind = Some target_type then n else 0
    | None when not (order_block b) -> 0
    | None ->
        let after = function None -> 1 | Some left -> position left + 1 in
        let n =
          match Ldb.ref_ent b "block/parent", Ldb.live_order b.db b.id with
          | Some parent, Some order when not (Ldb.non_ordinary_child b.db b.id) ->
              (match Ldb.seek_ordinary_sibling b.db ~parent_id:parent.id
                       ~eligible:(fun _ -> true) ~order `Left with
               | Ldb.Neighbor id -> after (Option.bind id (Ldb.ent_of_id b.db))
               | Ldb.Search_limit ->
                   index_siblings positions (Ldb.get_children parent);
                   snd (Hashtbl.find positions b.id))
          | _ -> after (Ldb.get_left_sibling b)
        in
        Hashtbl.replace positions b.id (Some target_type, n);
        n
  in
  (* visited guards :block/parent cycles — a malformed cyclic chain must
     not hang the index walk. *)
  let visited = Hashtbl.create 8 in
  let rec order_parent_list b =
    if order_block b && not (Hashtbl.mem visited b.id) then begin
      Hashtbl.add visited b.id ();
      match Ldb.ref_ent b "block/parent" with
      | Some p -> b :: order_parent_list p
      | None -> [ b ]
    end
    else
      []
  in
  let idx =
    if order_block block then position block
    else match Ldb.get_left_sibling block with None -> 1 | Some _ -> 0
  in
  let order_parents_count = List.length (order_parent_list block) - 1 in
  let delta = if order_parents_count < 0 then 0 else order_parents_count mod 3 in
  match delta with
  | 0 -> Some (Wire.Int idx)
  | 1 ->
      (match number_to_letters idx with
       | Some s -> Some (Wire.String (Unicode.lowercase s))
       | None -> None)
  | _ -> (match number_to_roman idx with Some s -> Some (Wire.String s) | None -> None)

let unsafe_plain_attrs =
  [ "block/properties"; "block/properties-text-values" ]

(* db-property/property? — user-visible property ident. *)
let logseq_property_namespaces =
  [ "logseq.property"; "logseq.property.tldraw"; "logseq.property.pdf";
    "logseq.property.fsrs"; "logseq.property.linked-references";
    "logseq.property.asset"; "logseq.property.table"; "logseq.property.node";
    "logseq.property.code"; "logseq.property.repeat";
    "logseq.property.journal"; "logseq.property.class";
    "logseq.property.view"; "logseq.property.user"; "logseq.property.history";
    "logseq.property.reaction"; "logseq.property.sync"; "logseq.property.publish";
    "logseq.property.recycle"; "logseq.property.comments"; "logseq.property.agent" ]

(* db-attribute properties visible to user: the built-in-properties
   entries whose :schema :public? is true. *)
let public_db_attribute_properties = [ "block/alias"; "block/tags" ]

let ns_of a =
  match String.rindex_opt a '/' with
  | Some i -> Some (String.sub a 0 i)
  | None -> None

let includes s sub = String_scan.contains s sub

let db_property_pred (a : attr) : bool =
  let slash = Ns_util.last_index_char a '/' in
  (slash >= 0
   &&
   let rec mem_last_namespace = function
     | [] -> false
     | ns :: rest ->
         Ns_util.prefix_equals_slice a slash ns || mem_last_namespace rest
   in
   mem_last_namespace logseq_property_namespaces
   || Ns_util.contains_within a ".property" slash)
  || List.mem a public_db_attribute_properties

(* entity-forward-map *)
let entity_forward_map ?(properties : attr list option)
    ?(exclude_attrs : attr list option) ?(include_derived : bool option) ?value_to_plain
    ?(all_datoms : datom list option) ?resolved
    db (e : entity) : Wire.t =
  incr entity_forward_map_calls;
  let include_derived = Option.value include_derived ~default:true in
  let exclude_attrs = Option.value exclude_attrs ~default:[] in
  let excluded a =
    List.mem a unsafe_plain_attrs || List.mem a exclude_attrs
  in
  let keep a =
    (not (excluded a))
    && (match properties with
        (* cljs filters only when (seq property-set) — nil and [] alike
           mean "no property filter". *)
        | Some ps -> ps = [] || List.mem a ps
        | None -> true)
  in
  let iter_datoms f =
    match all_datoms with
    | Some ds -> List.iter f ds
    | None -> fold_datoms (fun () d -> f d) () db Eavt ~e:e.id ()
  in
  let value_to_plain = Option.value value_to_plain ~default:(attribute_value_to_plain db) in
  (* Stream the bounded entity slice once. Materializing it first costs one
     list node per datom and forces three additional passes over wide hostile
     entities; the output contract only needs grouped values, distinct attrs
     for derived keys, and the first stored title. *)
  let groups = Hashtbl.create 16 in
  let own_attrs = Hashtbl.create 16 in
  let stored_title = ref None in
  let stored_name = ref None in
  let is_journal = ref false in
  let filtered_index = ref 0 in
  iter_datoms
    (fun (d : datom) ->
      if d.a = "block/title" && !stored_title = None then stored_title := Some d.v;
      if d.a = "block/name" && !stored_name = None then stored_name := Some d.v;
      if d.a = "block/journal-day" then is_journal := true;
      if not (Hashtbl.mem own_attrs d.a) then Hashtbl.add own_attrs d.a ();
      if keep d.a then begin
        let index = !filtered_index in
        incr filtered_index;
        let v' = value_to_plain d.a d.v in
        match Hashtbl.find_opt groups d.a with
        | Some (values_rev, last_index) ->
            values_rev := v' :: !values_rev;
            last_index := index
        | None -> Hashtbl.add groups d.a (ref [ v' ], ref index)
      end);
  let raw_title =
    match (if !is_journal then Ldb.raw_title db e else !stored_title) with
    | None -> !stored_name
    | Some _ as title -> title
  in
  let m =
    (* Group each entity's datoms by attribute in one pass. The previous
       assoc/append representation did O(n^2) list work for wide entities and
       repeated cardinality-many values. Keep the same output ordering as the
       assoc implementation: attributes are ordered by their last datom, with
       the most recently touched attribute first and db/id last. *)
    let ordered_groups =
      Hashtbl.fold (fun a group acc -> (a, group) :: acc) groups []
      |> List.sort (fun (_, (_, a_index)) (_, (_, b_index)) ->
             compare !a_index !b_index)
    in
    let base =
      if Hashtbl.mem groups "db/id" then []
      else [ field "db/id" (Wire.Int e.id) ]
    in
    List.fold_left
      (fun acc (a, (values_rev, _)) ->
        let value =
          if Ldb.many_attr db a then
            Wire.Array (List.rev !values_rev)
          else
            match !values_rev with
            | v' :: _ -> v'
            | [] -> Wire.Nil
        in
        field a value :: acc)
      base
      ordered_groups
  in
  let m =
    if include_derived then
      (* cljs computes own-property-keys over all of the entity's datoms,
         not the properties/exclude-attrs filtered `datoms` binding. *)
      let own_property_keys =
        Hashtbl.fold (fun a () acc -> a :: acc) own_attrs []
        |> List.sort compare
        |> List.filter db_property_pred
        |> List.map Wire.keyword
      in
      field "block.temp/property-keys" (Wire.Array own_property_keys) :: m
    else
      m
  in
  let m =
    match raw_title with
    | Some v ->
        let stored = !stored_title in
        let display_title = display_title ?resolved db e ~stored v in
        let m =
          match display_title with
          | Some title -> assoc "block/title" (Wire.String title) m
          | None -> m
        in
        assoc "block/raw-title" (Ds_wire.transit_of_value v) m
    | None -> m
  in
  let m =
    match
      if include_derived && Hashtbl.mem own_attrs "logseq.property/order-list-type"
      then order_list_type e
      else None
    with
    | Some lt ->
        let idx =
          match order_list_index e lt with
          | Some idx -> idx
          | None -> Wire.Nil
        in
        field "block.temp/order-list-index" idx :: m
    | _ -> m
  in
  let m =
    if not include_derived then m
    else
      (* cljs reads the reverse :block/_alias from the in-memory index. On
         the storage-backed OCaml index keep the same behavior with one
         bounded attr+value Avet seek. *)
      match
        Seq.uncons (Datascript.datoms db Avet ~a:"block/alias" ~v:(Ref e.id) ())
      with
      | Some (alias_d, _) -> (
          match Ldb.ent_of_id db alias_d.e with
          | Some source ->
              let uuid =
                match Ldb.value source "block/uuid" with
                | Some (Uuid u) -> Wire.Uuid u
                | _ -> Wire.Nil
              in
              field "block/alias-source-page-class?"
                (Wire.Bool (Ldb.is_class source))
              :: field "block/alias-source-page-uuid" uuid
              :: field "block/alias-source-page-id" (Wire.Int source.id)
              :: m
          | None -> m)
      | None -> m
  in
  Wire.Map m

(* ---- with-explicit-ref-fields (Wire.Map level) ---- *)

let ref_db_id (v : Wire.t) : Wire.t option =
  match v with
  | Wire.Map _ -> map_get "db/id" (Wire.as_map v)
  | Wire.Int _ -> Some v
  | _ -> None

let ref_uuid (v : Wire.t) : Wire.t option =
  match v with Wire.Map _ -> map_get "block/uuid" (Wire.as_map v) | _ -> None

let ref_ident (v : Wire.t) : Wire.t option =
  match v with Wire.Map _ -> map_get "db/ident" (Wire.as_map v) | _ -> None

let ref_title (v : Wire.t) : Wire.t option =
  match v with Wire.Map _ -> map_get "block/title" (Wire.as_map v) | _ -> None

let with_explicit_ref_fields (pairs : (Wire.t * Wire.t) list)
    : (Wire.t * Wire.t) list =
  (* Keep explicit fields supplied by the caller. Each nested map is
     serialized independently, so never append the original pairs twice. *)
  let result = ref pairs in
  let add k v =
    if not (has_key k !result) then result := field k v :: !result
  in
  let add_opt k v = add k (Option.value ~default:Wire.Nil v) in
  List.iter (function
    | Wire.Keyword "block/parent", p ->
        add_opt "block/parent-id" (ref_db_id p);
        add_opt "block/parent-uuid" (ref_uuid p)
    | Wire.Keyword "block/page", p ->
        add_opt "block/page-id" (ref_db_id p);
        add_opt "block/page-uuid" (ref_uuid p);
        add_opt "block/page-name"
          (match p with Wire.Map ps -> map_get "block/name" ps | _ -> None)
    | Wire.Keyword "block/link", v ->
        add_opt "block/link-id" (ref_db_id v)
    | Wire.Keyword "logseq.property/query", v ->
        add_opt "logseq.property/query-id" (ref_db_id v)
    | Wire.Keyword "logseq.property/view-for", v ->
        add_opt "logseq.property/view-for-id" (ref_db_id v)
    | Wire.Keyword "logseq.property.view/type", v ->
        add_opt "logseq.property.view/type-id" (ref_db_id v);
        add_opt "logseq.property.view/type-ident" (ref_ident v)
    | Wire.Keyword "logseq.property.view/gallery-asset-property", v ->
        add_opt "logseq.property.view/gallery-asset-property-ident" (ref_ident v)
    | Wire.Keyword "logseq.property/_view-for", v ->
        add "logseq.property/views" v
    | Wire.Keyword "block/_alias", v ->
        let source =
          match v with
          | Wire.Array (x :: _) | Wire.List (x :: _) | Wire.Set (x :: _) -> Some x
          | _ -> None
        in
        add_opt "block/alias-source-page-id" (Option.bind source ref_db_id);
        add_opt "block/alias-source-page-uuid" (Option.bind source ref_uuid);
        let classp =
          match source with
          | Some (Wire.Map sm) ->
              (match map_get "block/tags" sm with
               | Some (Wire.Array ts) | Some (Wire.List ts) ->
                   List.mem (Wire.keyword "logseq.class/Tag") ts
               | _ -> false)
          | _ -> false
        in
        add "block/alias-source-page-class?" (Wire.Bool classp)
    | Wire.Keyword "logseq.property/_query", v ->
        add "logseq.property/query-block?"
          (match v with
           | Wire.Array (_ :: _) | Wire.List (_ :: _) | Wire.Set (_ :: _) -> v
           | _ -> Wire.Nil)
    | Wire.Keyword "logseq.property.comments/_blocks", v ->
        add "block/comment-threads" v
    | Wire.Keyword "logseq.property/description", v ->
        add_opt "logseq.property/description-title" (ref_title v)
    | Wire.Keyword "logseq.property.recycle/original-page", v ->
        add_opt "logseq.property.recycle/original-page-title" (ref_title v)
    | _ -> ()) pairs;
  !result

let rec with_explicit_ref_fields_recursive (t : Wire.t) : Wire.t =
  let t =
    match t with
    | Wire.Array xs -> Wire.Array (List.map with_explicit_ref_fields_recursive xs)
    | Wire.List xs -> Wire.List (List.map with_explicit_ref_fields_recursive xs)
    | Wire.Set xs -> Wire.Set (List.map with_explicit_ref_fields_recursive xs)
    | Wire.Map pairs ->
        Wire.Map
          (List.map
             (function
               (* In the width map, :block/page identifies a column. *)
               | (Wire.Keyword "logseq.property.table/sized-columns", _) as widths -> widths
               | k, v -> k, with_explicit_ref_fields_recursive v)
             pairs)
    | Wire.Tagged (tag, rep) ->
        Wire.Tagged (tag, with_explicit_ref_fields_recursive rep)
    | _ -> t
  in
  match t with
  | Wire.Map pairs -> Wire.Map (with_explicit_ref_fields pairs)
  | _ -> t

(* entity -> plain map + explicit ref fields (worker-plain-map for
   entities). *)
let worker_plain_entity ?properties ?exclude_attrs ?include_derived db e =
  Wire.Map
    (with_explicit_ref_fields
       (match entity_forward_map ?properties ?exclude_attrs ?include_derived db e with
        | Wire.Map pairs -> pairs
        | t -> [ (Wire.keyword "value", t) ]))

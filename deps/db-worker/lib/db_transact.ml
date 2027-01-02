(* Port of ldb/transact! (deps/db/src/logseq/db.cljs) and
   logseq.db.common.delete-blocks — the worker-side transact wrapper and
   its deletion cleanup machinery.

   Tx-data items are represented as Wire.t values (cljs maps / vectors)
   and rendered to EDN for Datascript.transact_conn_string. tx_meta is a
   (attr * value) list, as built by Ds_wire.tx_meta_of_transit. *)

open Datascript

module Int_set = Db_reference.IdSet

(* ---------- tx item helpers ---------- *)

let kw (s : string) : Wire.t = Wire.Keyword s

let vec args : Wire.t = Wire.Array args

let tx_item_edn (item : Wire.t) : string = Ds_wire.edn_of_transit item

let tx_edn (items : Wire.t list) : string =
  "[" ^ String.concat " " (List.map tx_item_edn items) ^ "]"

let attr_namespace (k : string) : string option =
  match String.index_opt k '/' with
  | Some i -> Some (String.sub k 0 i)
  | None -> None

let is_temp_ns (k : string) : bool =
  match attr_namespace k with
  | Some ns -> String.equal ns "block.temp"
  | None -> false

(* db.cljs entity->db-id — resolves datascript/Entity tagged values to
   their :db/id. *)
let rec entity_to_db_id (w : Wire.t) : Wire.t =
  match w with
  | Wire.Tagged ("datascript/Entity", (Wire.Map _ as m)) ->
      (match Wire.get "db/id" m with
       | Some v -> v
       | None ->
           invalid_arg "ldb/transact! doesn't support Entity")
  | Wire.Array xs -> Wire.Array (List.map entity_to_db_id xs)
  | Wire.List xs -> Wire.List (List.map entity_to_db_id xs)
  | Wire.Map kvs ->
      Wire.Map (List.map (fun (k, v) -> (k, entity_to_db_id v)) kvs)
  | Wire.Set xs -> Wire.Set (List.map entity_to_db_id xs)
  | _ -> w

let wire_map_pred (w : Wire.t) : bool =
  match w with Wire.Map _ -> true | _ -> false

(* common-util/remove-nils-non-nested *)
let remove_nils_non_nested (m : Wire.t) : Wire.t =
  match m with
  | Wire.Map kvs ->
      Wire.Map
        (List.filter
           (fun (_, v) -> match v with Wire.Nil -> false | _ -> true)
           kvs)
  | _ -> m

(* db.cljs remove-temp-block-data *)
let remove_temp_block_data (tx_data : Wire.t list) : Wire.t list =
  let remove_block_temp_f (m : Wire.t) : Wire.t =
    match m with
    | Wire.Map kvs ->
        Wire.Map
          (List.filter
             (fun (k, _) ->
                match k with
                | Wire.Keyword s | Wire.String s -> not (is_temp_ns s)
                | _ -> true)
             kvs)
    | _ -> m
  in
  List.filter_map
    (fun data ->
       match data with
       | Wire.Map _ ->
           let m = remove_block_temp_f data in
           (match Wire.get "block/refs" m with
            | Some (Wire.Array refs | Wire.List refs) ->
                let refs' =
                  Wire.Array
                    (List.map
                       (fun r -> if wire_map_pred r then remove_block_temp_f r else r)
                       refs)
                in
                Some (Cljs_map.assoc m "block/refs" refs')
            | _ -> Some m)
       | Wire.Array xs ->
           (match xs with
            | Wire.Keyword op :: _
              when (String.equal op "db/add" || String.equal op "db/retract")
                   && List.length xs > 2
                   && (match List.nth_opt xs 2 with
                       | Some (Wire.Keyword a) -> is_temp_ns a
                       | _ -> false) ->
                None
            | _ -> Some data)
       | _ -> Some data)
    tx_data

let is_empty_item (w : Wire.t) : bool =
  match w with
  | Wire.Map [] | Wire.Array [] | Wire.List [] | Wire.Set [] -> true
  | Wire.Nil -> true
  | _ -> false

(* ---------- delete-blocks machinery ---------- *)

(* delete-blocks/tx-entity-id — resolves int eids and lookup-vec refs *)
let tx_entity_id db (v : Wire.t) : int option =
  match v with
  | Wire.Int n -> Some n
  | Wire.Int64 n -> Some (Int64.to_int n)
  | Wire.Array [ Wire.Keyword a; v ] ->
      (match Ldb.ent_of_ref db (Lookup_ref (a, Ds_wire.value_of_transit v)) with
       | Some e -> Some e.id
       | None -> None)
  | _ -> None

let entity_ref_of_wire (v : Wire.t) : entity_ref option =
  match v with
  | Wire.Int n -> Some (Entity_id n)
  | Wire.Int64 n -> Some (Entity_id (Int64.to_int n))
  | Wire.Keyword s -> Some (Ident s)
  | Wire.Uuid s -> Some (Lookup_ref ("block/uuid", Uuid s))
  | Wire.Array [ Wire.Keyword a; v ] ->
      Some (Lookup_ref (a, Ds_wire.value_of_transit v))
  | _ -> None

(* delete-blocks/retracted-entities — entities retracted by
   [:db/retractEntity e] or [:db.fn/retractEntity e] items. *)
let retracted_entities db (txs : Wire.t list) : entity list =
  List.filter_map
    (fun tx ->
       match tx with
       | Wire.Array (Wire.Keyword op :: ref :: _)
         when String.equal op "db.fn/retractEntity"
              || String.equal op "db/retractEntity" ->
           (match entity_ref_of_wire ref with
            | Some r -> Ldb.ent_of_ref db r
            | None -> None)
       | _ -> None)
    txs
  |> fun es ->
     (* cljs (common-util/distinct-by :db/id) *)
     Common_util.distinct_by (fun e -> e.id) es

let property_history_ref_attrs =
  [ "logseq.property.history/block"; "logseq.property.history/property";
    "logseq.property.history/ref-value" ]

(* delete-blocks/property-history-entity? — works on entities and
   plain tx maps alike. *)
let property_history_entity (get_attr : string -> bool) : bool =
  get_attr "logseq.property.history/block"
  || get_attr "logseq.property.history/property"
  || get_attr "logseq.property.history/ref-value"
  || get_attr "logseq.property.history/scalar-value"

let property_history_entity_e (e : entity) : bool =
  property_history_entity (fun a -> Option.is_some (Ldb.value e a))

let property_history_map (m : Wire.t) : bool =
  property_history_entity (fun a -> Cljs_map.contains m a)

(* delete-blocks/property-history-ref-retracted-entities *)
let property_history_ref_retracted_entities db (txs : Wire.t list) : entity list =
  List.filter_map
    (fun tx ->
       match tx with
       | Wire.Array (Wire.Keyword "db/retract" :: e :: a :: _)
         when List.exists
                (fun h ->
                   match a with
                   | Wire.Keyword s -> String.equal s h
                   | _ -> false)
                property_history_ref_attrs ->
           (match entity_ref_of_wire e with
            | Some r ->
                (match Ldb.ent_of_ref db r with
                 | Some ent when property_history_entity_e ent -> Some ent
                 | _ -> None)
            | None -> None)
       | _ -> None)
    txs
  |> fun es ->
     (* cljs (common-util/distinct-by :db/id) *)
     Common_util.distinct_by (fun e -> e.id) es

(* delete-blocks/vector-adds-by-eid — cljs guards only
   (vector? tx) (:db/add first) (integer? second) and reads (nth tx 2)
   (nth tx 3), so any ≥4-elem [:db/add e a v ...] form counts *)
let vector_adds_by_eid (txs : Wire.t list)
    : (int, (string * Wire.t) list) Hashtbl.t =
  let tbl = Hashtbl.create 16 in
  List.iter
    (fun tx ->
       match tx with
       | Wire.Array (Wire.Keyword "db/add" :: e :: a :: v :: _) -> (
           match
             ( (match e with
                | Wire.Int n -> Some n
                | Wire.Int64 n -> Some (Int64.to_int n)
                | _ -> None)
             , (match a with
                | Wire.Keyword s | Wire.String s -> Some s
                | _ -> None) )
           with
           | Some e, Some a ->
               let prev =
                 match Hashtbl.find_opt tbl e with Some m -> m | None -> []
               in
               Hashtbl.replace tbl e ((a, v) :: List.remove_assoc a prev)
           | _ -> ())
       | _ -> ())
    txs;
  tbl

let property_history_ref_retracted_ids (txs : Wire.t list) : Int_set.t =
  List.fold_left
    (fun acc tx ->
       match tx with
       | Wire.Array (Wire.Keyword "db/retract" :: e :: a :: _)
         when List.exists
                (fun h ->
                   match a with
                   | Wire.Keyword s -> String.equal s h
                   | _ -> false)
                property_history_ref_attrs ->
           (match e with
            | Wire.Int n -> Int_set.add n acc
            | Wire.Int64 n -> Int_set.add (Int64.to_int n) acc
            | _ -> acc)
       | _ -> acc)
    Int_set.empty txs

(* delete-blocks/new-property-history-retract-tx *)
let new_property_history_retract_tx db (txs : Wire.t list)
    (retracted_ids : Int_set.t) : Wire.t list =
  let referencing_retracted (getv : string -> Wire.t option) : bool =
    List.exists
      (fun a ->
         match getv a with
         | Some v ->
             (match tx_entity_id db v with
              | Some id -> Int_set.mem id retracted_ids
              | None -> false)
         | None -> false)
      property_history_ref_attrs
  in
  let map_retract_tx =
    List.filter_map
      (fun tx ->
         match tx with
         | Wire.Map _ ->
             let getv a = Wire.get a tx in
             (match getv "block/uuid" with
              | Some u
                when property_history_map tx && referencing_retracted getv ->
                  Some
                    (vec
                       [ kw "db/retractEntity";
                         Wire.Array [ kw "block/uuid"; u ] ])
              | _ -> None)
         | _ -> None)
      txs
  in
  let retracted_history_ref_ids = property_history_ref_retracted_ids txs in
  let vector_retract_tx =
    Hashtbl.fold
      (fun eid attrs acc ->
         let m = Wire.Map (List.map (fun (k, v) -> (Wire.Keyword k, v)) attrs) in
         let getv a = Wire.get a m in
         if Wire.get "block/uuid" m <> None
            && property_history_map m
            && (Int_set.mem eid retracted_history_ref_ids
                || referencing_retracted getv)
         then vec [ kw "db/retractEntity"; Wire.Int eid ] :: acc
         else acc)
      (vector_adds_by_eid txs) []
  in
  (* cljs (distinct (concat map-retract-tx vector-retract-tx)) *)
  Common_util.distinct_by (fun x -> x) (map_retract_tx @ vector_retract_tx)

(* delete-blocks/block-entity? *)
let block_entity (e : entity) : bool =
  Option.is_some (Ldb.value e "block/uuid")
  && Option.is_some (Ldb.value e "block/page")
  && not (Ldb.is_page e)

(* delete-blocks/block-subtree-entities — BFS over raw children
   (:block/_raw-parent = all :block/parent children). *)
let block_subtree_entities (root : entity) : entity list =
  let rec go pending seen acc =
    match pending with
    | [] -> List.rev acc
    | e :: rest ->
        if e.id = 0 || Int_set.mem e.id seen then go rest seen acc
        else
          let children =
            Ldb.reverse_attr_values e.db e.id "block/_parent"
            |> List.filter_map (function Ref id -> Some id | _ -> None)
            |> List.filter_map (fun id -> Ldb.ent_of_id e.db id)
            |> List.filter block_entity
          in
          go (children @ rest) (Int_set.add e.id seen) (e :: acc)
  in
  go [ root ] Int_set.empty []

(* referrer title at datom level: only a journal-day-bearing referrer
   pays an entity materialization for the is_journal tag check (the
   cljs raw-title journal branch). *)
let referrer_title db (eid : entity_id) : value option =
  match
    Seq.uncons (datoms db Eavt ~e:eid ~a:"block/journal-day" ())
  with
  | Some _ -> (
      match Ldb.ent_of_id db eid with
      | Some e -> Ldb.raw_title db e
      | None -> None)
  | None -> (
      match Seq.uncons (datoms db Eavt ~e:eid ~a:"block/title" ()) with
      | Some ({ v; _ }, _) -> Some v
      | None -> None)

(* delete-blocks/build-retracted-tx *)
let build_retracted_tx ~title_db ?(extra_retract_ids : int list = [])
    (retracted_blocks : entity list) : Wire.t list =
  let refs =
    retracted_blocks
    |> List.map (fun b ->
           Ldb.reverse_attr_values b.db b.id "block/_refs"
           |> List.filter_map (function Ref e -> Some (b.db, e) | _ -> None))
    |> List.concat
    |> List.filter_map (fun (db, id) ->
           (* keep the old ent_of_id existence filter at probe cost *)
           match Seq.uncons (datoms db Eavt ~e:id ()) with
           | Some _ -> Some (db, id)
           | None -> None)
    (* cljs (common-util/distinct-by :db/id refs) *)
    |> Common_util.distinct_by (fun (_, id) -> id)
  in
  let retract_ids =
    List.fold_left
      (fun s id -> Int_set.add id s)
      Int_set.empty
      (List.map (fun b -> b.id) retracted_blocks @ extra_retract_ids)
  in
  List.concat_map
    (fun (_, id) ->
       let replaced_title =
         if Int_set.mem id retract_ids then None
         else
           referrer_title (Lazy.force title_db) id
           |> Delete_blocks.rewritten_title retracted_blocks
       in
       let tx =
         List.concat_map
           (fun block ->
              [ vec
                  [ kw "db/retract"; Wire.Int id; kw "block/refs";
                    Wire.Int block.id ] ])
           retracted_blocks
       in
       match replaced_title with
       | Some t -> tx @ [ vec [ kw "db/add"; Wire.Int id; kw "block/title";
                                Wire.String t ] ]
       | None -> tx)
    refs

(* reverse-ref scans: entities whose [a] points at e *)
let reverse_refs (db : db) (attr : string) (target : entity_id) : entity list =
  Ldb.reverse_attr_values db target (reverse_ref attr)
  |> List.filter_map (function Ref id -> Some id | _ -> None)
  |> List.filter_map (fun id -> Ldb.ent_of_id db id)

(* delete-blocks/direct-cleanup-tx *)
let direct_cleanup_tx ~title_db db (entities : entity list) : Wire.t list =
  let retracted_blocks = List.filter block_entity entities in
  let history_self = List.filter property_history_entity_e entities in
  let history_self_tx =
    List.map
      (fun e -> vec [ kw "db/retractEntity"; Wire.Int e.id ])
      history_self
  in
  let reaction_entities =
    List.concat_map
      (fun e -> reverse_refs db "logseq.property.reaction/target" e.id)
      entities
    (* cljs (common-util/distinct-by :db/id) *)
    |> Common_util.distinct_by (fun e -> e.id)
  in
  let retract_reactions_tx =
    List.map
      (fun e -> vec [ kw "db/retractEntity"; Wire.Int e.id ])
      reaction_entities
  in
  let view_entities =
    List.concat_map
      (fun e -> reverse_refs db "logseq.property/view-for" e.id)
      entities
    (* cljs (common-util/distinct-by :db/id) *)
    |> Common_util.distinct_by (fun e -> e.id)
  in
  let history_entities =
    List.concat_map
      (fun e ->
         reverse_refs db "logseq.property.history/block" e.id
         @ reverse_refs db "logseq.property.history/property" e.id
         @ reverse_refs db "logseq.property.history/ref-value" e.id)
      entities
    (* cljs (common-util/distinct-by :db/id) *)
    |> Common_util.distinct_by (fun e -> e.id)
  in
  let retract_history_tx =
    List.map
      (fun e -> vec [ kw "db/retractEntity"; Wire.Int e.id ])
      history_entities
  in
  let cleanup_retract_ids =
    history_self @ reaction_entities @ view_entities @ history_entities
    |> List.map (fun e -> e.id)
  in
  let retracted_tx =
    build_retracted_tx ~title_db ~extra_retract_ids:cleanup_retract_ids retracted_blocks
  in
  let delete_views =
    List.map
      (fun e -> vec [ kw "db/retractEntity"; Wire.Int e.id ])
      view_entities
  in
  retracted_tx @ delete_views @ history_self_tx @ retract_history_tx
  @ retract_reactions_tx

(* delete-blocks/build-cleanup-tx *)
let build_cleanup_tx ~title_db db (txs : Wire.t list) : Wire.t list =
  let initial_entities =
    retracted_entities db txs
    @ property_history_ref_retracted_entities db txs
  in
  let initial_ids =
    List.fold_left
      (fun s e -> Int_set.add e.id s)
      Int_set.empty initial_entities
  in
  let rec loop pending seen cleanup_tx =
    let entities = List.filter (fun e -> not (Int_set.mem e.id seen)) pending in
    match entities with
    | [] -> cleanup_tx
    | _ ->
        let seen' =
          List.fold_left (fun s e -> Int_set.add e.id s) seen entities
        in
        let next_tx = direct_cleanup_tx ~title_db db entities in
        loop (retracted_entities db next_tx) seen' (cleanup_tx @ next_tx)
  in
  loop initial_entities Int_set.empty
    (new_property_history_retract_tx db txs initial_ids)
  (* cljs (distinct cleanup-tx) *)
  |> Common_util.distinct_by (fun x -> x)

(* ---------- transact! ---------- *)

(* db.cljs transact! tx-data normalization, steps in cljs order *)
let normalize_tx_data (tx_data : Wire.t list) : Wire.t list =
  let dissoc_keys =
    [ "block/children"; "block/meta"; "block/top?"; "block/bottom?";
      "block/anchor"; "block/level"; "block/container"; "db/other-tx";
      "block/unordered"; "block.temp/load-status" ]
  in
  tx_data
  |> List.map entity_to_db_id
  |> List.map
       (fun m ->
          match m with
          | Wire.Map _ -> Cljs_map.dissoc_list m dissoc_keys
          | _ -> m)
  |> remove_temp_block_data
  |> List.filter
       (fun m ->
          match m with
          | Wire.Map _ ->
              (match Wire.get "db/ident" m with
               | Some (Wire.Keyword "block/path-refs") -> false
               | _ -> true)
          | _ -> true)
  |> List.map
       (fun m ->
          match m with Wire.Map _ -> remove_nils_non_nested m | _ -> m)
  |> List.filter
       (fun m ->
          match m with
          | Wire.Int _ | Wire.Int64 _ -> false
          | _ -> not (is_empty_item m))

(* cljs datascript transact-add: an explicit-tx [op e a v tx] resolves e
   (and ref-typed v) through entid-strict at apply time — against the
   evolving db-after, so entities created earlier in the same tx resolve.
   The EDN reader only accepts plain entity ids there, so ref-shaped e/v
   are deferred into a Call that resolves them at apply time. A string e
   is a tempid: upstream drops the explicit tx in that branch. *)
exception Missing_block_ref of string

let unresolved_entity_ref (w : Wire.t) : 'a =
  match entity_ref_of_wire w with
  | Some (Lookup_ref ("block/uuid", Uuid uuid)) -> raise (Missing_block_ref uuid)
  | _ -> invalid_arg
      ("unresolvable entity reference in tx-data: " ^ Ds_wire.edn_of_transit w)

let entid_strict (db : db) (w : Wire.t) : entity_id =
  match entity_ref_of_wire w with
  | Some r -> (
      match Datascript.entid_ref db r with
      | Some id -> id
      | None -> unresolved_entity_ref w)
  | None -> unresolved_entity_ref w

let tx_ref_attr (db : db) (attr : attr) : bool =
  Schema.schema_attr_is_ref (Datascript.schema db) attr
  || Db_normalize.entity_value_type_ref db attr

let datom_form_tx_ops (op : Wire.t) (e : Wire.t) (a : Wire.t) (v : Wire.t)
    (t : Wire.t) : tx_op list option =
  match op, t with
  | Wire.Keyword ("db/add" | "db/retract"), Wire.Int tx -> (
      let added = op = kw "db/add" in
      let attr = match a with Wire.Keyword s -> s | _ -> "" in
      match e with
      | Wire.Int i ->
          (* bare eids keep the same pipeline: without this branch the
             whole item fell through to the string parser, which stored a
             lookup-ref v (e.g. [:block/uuid u] on block/tags) as a raw
             vector value instead of resolving it to a ref *)
          Some
            [ Call
                (fun db ->
                   let v' =
                     match v with
                     | Wire.Array _ | Wire.List _ | Wire.Keyword _
                     | Wire.Uuid _
                       when tx_ref_attr db attr ->
                         Ref (entid_strict db v)
                     | _ -> Ds_wire.value_of_transit v
                   in
                   [ Raw_datom
                       (Datascript.datom ~tx ~added ~e:i ~a:attr ~v:v'
                          ()) ]) ]
      | Wire.Int64 i ->
          Some
            [ Call
                (fun db ->
                   let eid = Int64.to_int i in
                   let v' =
                     match v with
                     | Wire.Array _ | Wire.List _ | Wire.Keyword _
                     | Wire.Uuid _
                       when tx_ref_attr db attr ->
                         Ref (entid_strict db v)
                     | _ -> Ds_wire.value_of_transit v
                   in
                   [ Raw_datom
                       (Datascript.datom ~tx ~added ~e:eid ~a:attr ~v:v'
                          ()) ]) ]
      | Wire.String s ->
          Some
            [ Call
                (fun db ->
                   (* a string e is a tempid, but v still needs the same
                      ref resolution the resolved-eid branch performs:
                      [:db/add <tempid> a [:block/uuid u]] on a ref attr
                      must resolve the lookup ref, not store the raw
                      vector as a value *)
                   let v' =
                     match v with
                     | Wire.Array _ | Wire.List _ | Wire.Keyword _
                     | Wire.Uuid _
                       when tx_ref_attr db attr ->
                         Ref (entid_strict db v)
                     | _ -> Ds_wire.value_of_transit v
                   in
                   [ (if added
                      then Add (Temp_id s, attr, v')
                      else Retract (Temp_id s, attr, Some v')) ]) ]
      | _ ->
          Some
            [ Call
                (fun db ->
                   (* upstream datascript: [:db/add e a v t] resolves e
                      through entid-strict, but [:db/retract e a v t] uses
                      non-strict entid — an unresolvable e skips the op
                      entirely (if-some ... (recur report entities)). *)
                   let eid_opt =
                     match entity_ref_of_wire e with
                     | Some r -> Datascript.entid_ref db r
                     | None -> None
                   in
                   match eid_opt with
                   | None ->
                       if added then unresolved_entity_ref e else []
                   | Some eid -> (
                     match v with
                     (* cljs (and (ref? db a) (tempid? v)): a value tempid
                        string resolves through the tx's tempids map — the
                        entity's own add op may land later in the same tx.
                        Emitting the unresolved string as a raw datom value
                        would both corrupt the ref and lose tempid tracking,
                        so fall back to an op that keeps tempid semantics. *)
                     | Wire.String s when tx_ref_attr db attr -> (
                         match
                           ( Datascript.entid db "block/uuid" (Uuid s)
                           , Datascript.entid db "db/ident" (Keyword s) )
                         with
                         | Some id, _ | _, Some id ->
                           [ Raw_datom
                               (Datascript.datom ~tx ~added ~e:eid ~a:attr
                                  ~v:(Ref id) ()) ]
                         | _ ->
                           if added then
                             [ Add (Entity_id eid, attr, String s) ]
                           else
                             [ Retract (Entity_id eid, attr, Some (String s)) ])
                     | _ ->
                       let v' =
                         match v with
                         | Wire.Array _ | Wire.List _ | Wire.Keyword _
                         | Wire.Uuid _
                           when tx_ref_attr db attr -> Ref (entid_strict db v)
                         | _ -> Ds_wire.value_of_transit v
                       in
                       [ Raw_datom
                           (Datascript.datom ~tx ~added ~e:eid ~a:attr ~v:v' ()) ])) ])
  | _ -> None

let rec tx_entity_ref_of_wire_opt = function
  | Wire.Int i when i < 0 -> Some (Temp_id (string_of_int i))
  | Wire.Int i -> Some (Entity_id i)
  | Wire.Int64 n when Int64.compare n 0L < 0 -> Some (Temp_id (Int64.to_string n))
  | Wire.Int64 n -> Option.map (fun i -> Entity_id i) (Datascript.Util.int64_to_int n)
  | Wire.String s -> Some (Temp_id s)
  | Wire.Keyword "db/current-tx" | Wire.Symbol "db/current-tx" -> Some CurrentTx
  | Wire.Symbol ("datomic.tx" | "datascript.tx" as s) -> Some (Temp_id s)
  | Wire.Keyword s -> Some (Ident s)
  | Wire.Array [ Wire.Keyword a; v ] | Wire.List [ Wire.Keyword a; v ] ->
      Option.map (fun v' -> Lookup_ref (a, v')) (tx_scalar_value_of_wire_opt v)
  | _ -> None

and query_value_of_wire_opt = function
  | Wire.Nil -> Some Nil
  | Wire.Bool b -> Some (Bool b)
  | Wire.String s -> Some (String s)
  | Wire.Int n -> Some (Int64 (Int64.of_int n))
  | Wire.Int64 n -> Some (Int64 n)
  | Wire.Float f when Float.is_finite f -> Some (Float f)
  | Wire.Binary s -> Some (String s)
  | Wire.Keyword s -> Some (Keyword s)
  | Wire.Symbol s
    when String.length s > 0 && s.[0] <> '$' && s <> "%" && s <> "_" ->
      Some (Symbol s)
  | Wire.Date_ms ms -> Some (Instant ms)
  | Wire.Uuid s -> Some (Uuid s)
  | Wire.Array xs ->
      let rec map acc = function
        | [] -> Some (Vector (List.rev acc))
        | x :: rest -> (
            match query_value_of_wire_opt x with
            | Some v -> map (v :: acc) rest
            | None -> None)
      in
      map [] xs
  | Wire.List xs ->
      let rec map acc = function
        | [] -> Some (List (List.rev acc))
        | x :: rest -> (
            match query_value_of_wire_opt x with
            | Some v -> map (v :: acc) rest
            | None -> None)
      in
      map [] xs
  | _ -> None

and tx_scalar_value_of_wire_opt = function
  | Wire.Array [ (Wire.Keyword "db/id" | Wire.Symbol "db/id"); ref_w ]
  | Wire.List [ (Wire.Keyword "db/id" | Wire.Symbol "db/id"); ref_w ] ->
      Option.map (fun r -> Ref_to r) (tx_entity_ref_of_wire_opt ref_w)
  | v -> query_value_of_wire_opt v

let direct_vector_tx_op = function
  | [ Wire.Keyword ("db/add" | "add"); e; Wire.Keyword attr; v ] ->
      (match tx_entity_ref_of_wire_opt e, tx_scalar_value_of_wire_opt v with
       | Some e_ref, Some v' -> Some (Add (e_ref, attr, v'))
       | _ -> None)
  | [ Wire.Keyword ("db/retract" | "retract"); e; Wire.Keyword attr; v ] ->
      (match tx_entity_ref_of_wire_opt e, tx_scalar_value_of_wire_opt v with
       | Some e_ref, Some v' -> Some (Retract (e_ref, attr, Some v'))
       | _ -> None)
  | [ Wire.Keyword ("db/retract" | "retract"); e; Wire.Keyword attr ] ->
      Option.map (fun e_ref -> Retract (e_ref, attr, None))
        (tx_entity_ref_of_wire_opt e)
  | [ Wire.Keyword ("db/retractAttribute" | "db.fn/retractAttribute"); e; Wire.Keyword attr ] ->
      Option.map (fun e_ref -> RetractAttr (e_ref, attr))
        (tx_entity_ref_of_wire_opt e)
  | [ Wire.Keyword ("db/retractEntity" | "db.fn/retractEntity"); e ] ->
      Option.map (fun e_ref -> RetractEntity e_ref)
        (tx_entity_ref_of_wire_opt e)
  | [ Wire.Keyword ("db/cas" | "db.fn/cas"); e; Wire.Keyword attr; expected; v ] ->
      (match
         tx_entity_ref_of_wire_opt e,
         (match expected with Wire.Nil -> Some None | _ -> Option.map Option.some (tx_scalar_value_of_wire_opt expected)),
         tx_scalar_value_of_wire_opt v
       with
       | Some e_ref, Some expected', Some v' ->
           Some (CompareAndSet (e_ref, attr, expected', v'))
       | _ -> None)
  | _ -> None

let edn_fallback_calls = Atomic.make 0

let parse_tx_data_fallback (item : Wire.t) : tx_op list =
  Atomic.incr edn_fallback_calls;
  Datascript.parse_tx_data_string (tx_edn [ item ])

let tx_ops_of_tx_data (db : db) (tx_data : Wire.t list) : tx_op list =
  List.concat_map
    (fun item ->
       match item with
       (* cljs raw (d/datom ...) records in tx-data; the sanitize round-trip
          flattens them to [datascript/Datom [e a v tx]] vectors *)
       | Wire.Tagged ("datascript/Datom", _) ->
           [ Raw_datom (Ds_wire.datom_of_transit item) ]
       | Wire.Array [ Wire.Symbol "datascript/Datom"; rep ]
       | Wire.List [ Wire.Symbol "datascript/Datom"; rep ] ->
           [ Raw_datom (Ds_wire.datom_of_transit rep) ]
       | Wire.Map _ ->
           (* cljs maybe-wrap-multival runs schema-aware inside the entity
              expansion: a collection on a card-one attr stays a single
              datom (e.g. :logseq.property.table/sorting keeps its
              vector), only multival attrs explode. Route through
              Block_map.to_tx_op which classifies against the live schema;
              the schema-blind parse_tx_data_string reader would collapse
              every coll-of-maps to nested entities (wrapped as a Set on
              non-ref attrs). *)
           [ Block_map.to_tx_op db (Block_map.of_transit item) ]
       | Wire.Array [ op; e; a; v; t ] | Wire.List [ op; e; a; v; t ] -> (
           match datom_form_tx_ops op e a v t with
           | Some ops -> ops
           | None -> (
               match direct_vector_tx_op [ op; e; a; v; t ] with
               | Some op -> [ op ]
               | None -> parse_tx_data_fallback item))
       | Wire.Array xs | Wire.List xs -> (
           match direct_vector_tx_op xs with
           | Some op -> [ op ]
           | None -> parse_tx_data_fallback item)
       | _ -> parse_tx_data_fallback item)
    tx_data

let update_refs_history db txs =
  let title_db = lazy (Datascript.db_with (tx_ops_of_tx_data db txs) db) in
  build_cleanup_tx ~title_db db txs

let detached_ids db txs candidate_ids =
  let parent_op = function
    | Wire.Map _ as item -> Wire.get "block/parent" item <> None
    | Wire.Array (Wire.Keyword op :: _ :: Wire.Keyword "block/parent" :: _)
    | Wire.List (Wire.Keyword op :: _ :: Wire.Keyword "block/parent" :: _) ->
        List.mem op [ "db/add"; "db/retract"; "db/cas"; "db.fn/cas"; "db/retractAttribute" ]
    | _ -> false
  in
  if candidate_ids = [] || not (List.exists parent_op txs) then candidate_ids
  else Delete_blocks.detached_ids db (tx_ops_of_tx_data db txs) candidate_ids

let expand_delete_blocks_tx db (txs : Wire.t list) (tx_meta : tx_meta) =
  (* Remote journal entries already contain the server's delete expansion. *)
  if List.assoc_opt "outliner-op" tx_meta = Some (Keyword "delete-blocks")
     && List.assoc_opt "transact-remote?" tx_meta <> Some (Bool true)
  then
    let subtree_tx =
      retracted_entities db txs
      |> List.filter block_entity
      |> List.concat_map block_subtree_entities
      |> List.map (fun e -> e.id)
      |> detached_ids db txs
      |> List.map (fun id -> vec [ kw "db/retractEntity"; Wire.Int id ])
    in
    Common_util.distinct_by (fun x -> x) (txs @ subtree_tx)
  else txs

let transact (conn : conn) (tx_data : Wire.t list) (tx_meta : tx_meta)
    : tx_report option =
  let tx_data = normalize_tx_data tx_data in
  let db = Datascript.db conn in
  let tx_data = expand_delete_blocks_tx db tx_data tx_meta in
  let delete_blocks_tx = update_refs_history db tx_data in
  let tx_data = tx_data @ delete_blocks_tx in
  match tx_data with
  | [] -> None
  | _ ->
      let flags = Db_tx.flags_of conn in
      let tx_meta =
        (* cljs transact-sync tags from *batch-tx-report?* (dynamic var
           bound inside batch-transact!), not the conn :batch-tx? attr *)
        (if !Db_tx.inside_batch_tx
         then ("batch-tx-report?", Bool true) :: tx_meta
         else tx_meta)
        |> fun m ->
        if flags.Db_tx.skip_store then ("skip-store?", Bool true) :: m else m
      in
      let tx_ops = tx_ops_of_tx_data db tx_data in
      let r = Db_tx.transact_sync conn tx_ops tx_meta in
      Some r

(* db.cljs batch-transact-with-temp-conn!. [f] receives the temp conn;
   datoms emitted by its transacts are collected and applied to [conn]
   in a single final transact. *)
let batch_transact_with_temp_conn (conn : conn) (tx_meta : tx_meta)
    (f : conn -> unit) : tx_report option =
  (* cljs temp-conn-from-db: {:skip-store? :skip-validate-db?} — strip
     storage so conn_from_db neither stores on creation nor lets inner
     batch ops write tails to the real storage. *)
  let temp_conn =
    conn_from_db { (Datascript.db conn) with storage_ref = None }
  in
  let fl = Db_tx.flags_of temp_conn in
  fl.Db_tx.batch_tx <- true;
  fl.Db_tx.skip_store <- true;
  fl.Db_tx.skip_validate <- true;
  let collected = ref [] in
  let listener_id =
    listen temp_conn "temp-conn-batch-tx"
      (fun report -> collected := List.rev_append report.tx_data !collected)
  in
  Db_tx.with_temp_conn_cleanup temp_conn listener_id
    (fun () -> f temp_conn);
  (* collected is reversed chunk-wise; one final rev keeps it linear *)
  (match List.rev !collected with
   | [] -> None
   | datoms ->
       let items =
         List.map
           (fun (d : datom) ->
              vec
                [ kw (if d.added then "db/add" else "db/retract");
                  Wire.Int d.e; kw d.a;
                  Ds_wire.transit_of_value d.v ])
           datoms
       in
       transact conn items tx_meta)

(* test hook — cljs tests rebind ldb/transact! *)
let transact_fn = ref transact

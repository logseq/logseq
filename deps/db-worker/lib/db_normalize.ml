(* deps/db common/normalize — normalize && denormalize eids for sync.
   Operates on tx items as wire vectors:
     [e a v tx added]        — datom-like (5)
     [:db/retractEntity e]   — retract entity (2)
   e' results are lookup refs ([block/uuid uuid] | ident keyword),
   tempid strings, or raw values. *)

open Datascript


let item_len = function
  | Wire.Array l | Wire.List l -> List.length l
  | _ -> 0

let nth_wire item i =
  match item with
  | Wire.Array l | Wire.List l -> (
      match List.nth_opt l i with
      | Some x -> x
      | None -> Wire.Nil)
  | _ -> Wire.Nil

let take_wire item n =
  match item with
  | Wire.Array l | Wire.List l when List.length l >= n ->
      Wire.Array (List.filteri (fun i _ -> i < n) l)
  | _ -> item

let wire_key (w : Wire.t) : string = Transit_codec.to_string w

(* structural identity key without transit-encoding: covers the scalar
   wires that dominate tx_data (eids, attrs, uuid/string/int values);
   complex values fall back to the transit string. Keyed lookups below
   only need equality, so any injective string form works *)
let rec cheap_key (w : Wire.t) : string option =
  match w with
  | Wire.Int n -> Some ("i" ^ string_of_int n)
  | Wire.Int64 n -> Some ("l" ^ Int64.to_string n)
  | Wire.Keyword s -> Some ("k" ^ s)
  | Wire.String s -> Some ("s" ^ s)
  | Wire.Uuid s -> Some ("u" ^ s)
  | Wire.Bool b -> Some (if b then "b1" else "b0")
  | Wire.Nil -> Some "n"
  | Wire.Array xs | Wire.List xs -> (
      let rec parts acc = function
        | [] -> Some (List.rev acc)
        | x :: rest -> (
            match cheap_key x with
            | Some k -> parts (k :: acc) rest
            | None -> None)
      in
      match parts [] xs with
      | Some ps -> Some ("a" ^ String.concat "\x1f" ps)
      | None -> None)
  | _ -> None

let item_key (w : Wire.t) : string =
  match cheap_key w with Some k -> k | None -> wire_key w

(* per-call memo tables: eid resolution and attr ref-type checks cost
   real seeks on storage-backed dbs, and tx_data repeats the same eids
   and attrs thousands of times per tx *)
type memo =
  { resolved : (string, Wire.t option) Hashtbl.t
  ; ref_type : (string, bool) Hashtbl.t
  ; entity_exists : (string, bool) Hashtbl.t
  ; entity_id : (string, entity option) Hashtbl.t
  }

let create_memo () : memo =
  { resolved = Hashtbl.create 1024
  ; ref_type = Hashtbl.create 64
  ; entity_exists = Hashtbl.create 256
  ; entity_id = Hashtbl.create 256
  }

(* d/entity on a wire entity-ref *)
let entity_of_wire (db : db) (w : Wire.t) : entity option =
  try
    match w with
    | Wire.Nil -> None
    | _ -> Datascript.entity db (Ds_wire.entity_ref_of_transit w)
  with _ -> None

let entity_block_uuid (e : entity) : Wire.t option =
  match Datascript.entity_attr e "block/uuid" with
  | Some (One_value (Uuid s)) -> Some (Wire.Uuid s)
  | Some (One_value (String s)) -> Some (Wire.Uuid s)
  | _ -> None

let entity_ident (e : entity) : Wire.t option =
  match Datascript.entity_attr e "db/ident" with
  | Some (One_value (Keyword s)) -> Some (Wire.keyword s)
  | Some (One_value (String s)) -> Some (Wire.keyword s)
  | _ -> None

let entity_value_type_ref (db : db) (attr : attr) : bool =
  match entity_of_wire db (Wire.keyword attr) with
  | Some e -> Datascript.entity_attr e "db/valueType" = Some (One_value (Keyword "db.type/ref"))
  | None -> false

(* [:block/uuid id] lookup ref from entity, else ident keyword *)
let eid_lookup (db : db) (e : Wire.t) : Wire.t option =
  match entity_of_wire db e with
  | None -> None
  | Some entity -> (
      match entity_block_uuid entity with
      | Some u -> Some (Wire.Array [ Wire.keyword "block/uuid"; u ])
      | None -> entity_ident entity)

let eid_tempid (db : db) (e : Wire.t) : Wire.t option =
  match entity_of_wire db e with
  | None -> None
  | Some entity -> (
      match entity_block_uuid entity with
      | Some (Wire.Uuid s) -> Some (Wire.String s)
      | _ -> (
          match entity_ident entity with
          | Some (Wire.Keyword s) -> Some (Wire.String (":" ^ s))
          | _ -> None))

(* memoized entity existence probe — retract sets repeat lookup refs *)
let entity_exists ?memo (db : db) (w : Wire.t) : bool =
  let probe () = entity_of_wire db w <> None in
  match memo with
  | None -> probe ()
  | Some m ->
      let k = item_key w in
      (match Hashtbl.find_opt m.entity_exists k with
       | Some b -> b
       | None ->
           let b = probe () in
           Hashtbl.replace m.entity_exists k b;
           b)

(* remove-retract-entity-ref — drop datoms referencing retracted entities
   that no longer exist in db *)
let remove_retract_entity_ref ?memo (db : db) (tx_data : Wire.t list) : Wire.t list =
  let retracted =
    List.filter_map
      (fun item ->
         match item with
         | Wire.Array [ op; value ] | Wire.List [ op; value ]
           when op = Wire.keyword "db/retractEntity"
                && not (entity_exists ?memo db value) ->
             Some value
         | _ -> None)
      tx_data
  in
  match retracted with
  | [] -> tx_data
  | _ ->
      let retracted_keys : (string, unit) Hashtbl.t = Hashtbl.create 63 in
      List.iter
        (fun v -> Hashtbl.replace retracted_keys (item_key v) ())
        retracted;
      List.iter
        (fun v ->
           match v with
           | Wire.Array [ _; u ] -> (
               match u with
               | Wire.Uuid s | Wire.String s ->
                   Hashtbl.replace retracted_keys (item_key (Wire.String s)) ()
               | _ -> ())
           | _ -> ())
        retracted;
      List.filter
        (fun item ->
           not
             (item_len item = 5
              && (Hashtbl.mem retracted_keys (item_key (nth_wire item 1))
                  || Hashtbl.mem retracted_keys (item_key (nth_wire item 3)))))
        tx_data

(* replace-attr-retract-with-retract-entity-v2 *)
let replace_attr_retract_with_retract_entity_v2 ?memo (db : db)
    (normalized_tx_data : Wire.t list) : Wire.t list =
  normalized_tx_data
  |> List.map (fun item ->
         let op = nth_wire item 0 in
         let eid = nth_wire item 1 in
         let a = nth_wire item 2 in
         let v = nth_wire item 3 in
         if op = Wire.keyword "db/retract" && a = Wire.keyword "block/uuid" then
           Wire.Array [ Wire.keyword "db/retractEntity"; eid ]
         else if a <> Wire.Nil && v <> Wire.Nil then
           Wire.Array [ op; eid; a; v; nth_wire item 4 ]
         else Wire.Array [ op; eid ])
  |> remove_retract_entity_ref ?memo db

(* replace-attr-retract-with-retract-entity (v1) — on datom-like items *)
let replace_attr_retract_with_retract_entity ?memo (db_after : db)
    (tx_data : Wire.t list) : Wire.t list =
  let retract_eids_by_entity : (string, Wire.t) Hashtbl.t =
    Hashtbl.create 63
  in
  List.iter
    (fun d ->
       let a = nth_wire d 1 in
       let added = nth_wire d 4 in
       if a = Wire.keyword "block/uuid" && added = Wire.Bool false then begin
         let v = nth_wire d 2 in
         let entity =
           (match memo with
            | Some m ->
                let k = item_key v in
                (match Hashtbl.find_opt m.entity_id k with
                 | Some e -> e
                 | None ->
                     let e =
                       entity_of_wire db_after
                         (Wire.Array [ Wire.keyword "block/uuid"; v ])
                     in
                     Hashtbl.replace m.entity_id k e;
                     e)
            | None ->
                entity_of_wire db_after (Wire.Array [ Wire.keyword "block/uuid"; v ]))
         in
         let e = nth_wire d 0 in
         let entity_id =
           match entity with
           | Some e' -> Some (Wire.Int e'.id)
           | None -> None
         in
         (match entity_id with
          | Some id when id = e -> () (* eid unchanged *)
          | _ ->
              (* the retracted entity owned uuid v before this tx, so
                 [:block/uuid v] resolves to exactly that entity on any
                 conn the normalized data is applied to. Keeping the raw
                 datom e (cljs (:e d)) leaks a conn-local int eid into
                 data that is replayed on other conns (upload, server
                 conn confirm) where the same eid is a different entity *)
              Hashtbl.replace retract_eids_by_entity (item_key e)
                (Wire.Array [ Wire.keyword "block/uuid"; v ]))
       end)
    tx_data;
  let seen : (string, unit) Hashtbl.t = Hashtbl.create 63 in
  let rec loop result remaining =
    match remaining with
    | [] -> List.rev result
    | d :: more -> (
        let e = nth_wire d 0 in
        let ek = item_key e in
        match Hashtbl.find_opt retract_eids_by_entity ek with
        | Some eid ->
            if Hashtbl.mem seen ek then loop result more
            else begin
              Hashtbl.replace seen ek ();
              loop
                (Wire.Array [ Wire.keyword "db/retractEntity"; eid ] :: result)
                more
            end
        | None -> loop (d :: result) more)
  in
  loop [] tx_data

(* sort-datoms — schema properties and identity assertions first (stable) *)
let sort_datoms (datoms : Wire.t list) : Wire.t list =
  let rank item =
    match nth_wire item 1 with
    | Wire.Keyword "db/ident" -> 0
    | Wire.Keyword "db/valueType" -> 1
    | Wire.Keyword "db/cardinality" -> 2
    | Wire.Keyword "block/uuid" when nth_wire item 4 = Wire.Bool true -> 3
    | _ -> 4
  in
  List.stable_sort (fun a b -> compare (rank a) (rank b)) datoms

(* cljs.core/hash over the wire-value domain that appears in normalized
   tx-item group keys. Needed to reproduce the seq order of the map that
   cljs (group-by ...) returns to remove-conflict-datoms: for more than 16
   keys that map is a PersistentHashMap whose seq order is the hash trie —
   successive 5-bit fields of the 32-bit hash, lowest field first — not
   insertion order. *)
module Cljs_hash = struct
  let golden = Int32.of_string "0x9e3779b9"

  (* murmur3 primitives, mirroring cljs.core m3-mix-K1/H1/fmix *)
  let m3_mix_k1 (k1 : int32) : int32 =
    let k1 = Int32.mul k1 0xcc9e2d51l in
    Int32.logor (Int32.shift_left k1 15) (Int32.shift_right_logical k1 17)
    |> fun r -> Int32.mul r 0x1b873593l

  let m3_mix_h1 (h1 : int32) (k1 : int32) : int32 =
    let h1 = Int32.logxor h1 k1 in
    Int32.logor (Int32.shift_left h1 13) (Int32.shift_right_logical h1 19)
    |> fun r -> Int32.add (Int32.mul r 5l) 0xe6546b64l

  let m3_fmix (h1 : int32) (len : int32) : int32 =
    let h1 = Int32.logxor h1 len in
    let h1 = Int32.logxor h1 (Int32.shift_right_logical h1 16) in
    let h1 = Int32.mul h1 0x85ebca6bl in
    let h1 = Int32.logxor h1 (Int32.shift_right_logical h1 13) in
    let h1 = Int32.mul h1 0xc2b2ae35l in
    Int32.logxor h1 (Int32.shift_right_logical h1 16)

  (* cljs hash-string (java String.hashCode semantics, 31*h + c over
     UTF-16 code units) *)
  let java_hash (s : string) : int32 =
    Array.fold_left
      (fun h u -> Int32.add (Int32.mul h 31l) (Int32.of_int u))
      Int32.zero (Unicode.utf16_units s)

  (* cljs m3-hash-unencoded-chars over UTF-16 code units *)
  let m3_huc (s : string) : int32 =
    let arr = Unicode.utf16_units s in
    let n = Array.length arr in
    let h = ref Int32.zero in
    let i = ref 1 in
    while !i < n do
      let code =
        Int32.of_int (arr.(!i - 1) lor (arr.(!i) lsl 16))
      in
      h := m3_mix_h1 !h (m3_mix_k1 code);
      i := !i + 2
    done;
    if n land 1 = 1 then
      h := Int32.logxor !h (m3_mix_k1 (Int32.of_int arr.(n - 1)));
    m3_fmix !h (Int32.of_int (2 * n))

  (* cljs hash of a string: m3-hash-int (hash-string s) *)
  let m3_hash_string (s : string) : int32 =
    let jh = java_hash s in
    if jh = 0l then 0l
    else m3_fmix (m3_mix_h1 0l (m3_mix_k1 jh)) 4l

  let hash_combine (seed : int32) (h : int32) : int32 =
    Int32.logxor seed
      (Int32.add h
         (Int32.add golden
            (Int32.add (Int32.shift_left seed 6) (Int32.shift_right seed 2))))

  let mix_collection_hash basis count =
    m3_fmix (m3_mix_h1 0l (m3_mix_k1 basis)) (Int32.of_int count)

  let split_fqn s =
    match String.rindex_opt s '/' with
    | Some i ->
        ( Some (String.sub s 0 i)
        , String.sub s (i + 1) (String.length s - i - 1) )
    | None -> (None, s)

  let hash_symbol ns name =
    hash_combine (m3_huc name)
      (match ns with Some ns -> java_hash ns | None -> Int32.zero)

  let rec of_wire (w : Wire.t) : int32 =
    match w with
    | Wire.Nil -> Int32.zero
    | Wire.Bool true -> 1231l
    | Wire.Bool false -> 1237l
    | Wire.String s -> m3_hash_string s
    | Wire.Int n -> Int32.rem (Int32.of_int n) 2147483647l
    | Wire.Int64 n -> Int32.of_int (Int64.to_int (Int64.rem n 2147483647L))
    | Wire.Float f ->
        let i = Int64.of_float f in
        if Int64.to_float i = f then
          Int32.of_int (Int64.to_int (Int64.rem i 2147483647L))
        else
          let bits = Int64.bits_of_float f in
          Int32.logxor
            (Int32.of_int (Int64.to_int (Int64.shift_right_logical bits 32)))
            (Int32.of_int (Int64.to_int bits))
    | Wire.Date_ms ms -> Int32.of_int (Int64.to_int ms)
    | Wire.Uuid s -> m3_hash_string (String.lowercase_ascii s)
    | Wire.Keyword s -> Int32.add (of_symbol s) golden
    | Wire.Symbol s -> of_symbol s
    | Wire.Uri s -> m3_hash_string s
    | Wire.Big_decimal s | Wire.Big_int s -> m3_hash_string s
    | Wire.Binary s -> m3_hash_string s
    | Wire.Array xs | Wire.List xs -> ordered xs
    | Wire.Set xs -> unordered xs
    | Wire.Map kvs ->
        unordered (List.map (fun (k, v) -> Wire.Array [ k; v ]) kvs)
    | Wire.Tagged (t, v) -> ordered [ Wire.String t; v ]

  and of_symbol (fqn : string) : int32 =
    let ns, name = split_fqn fqn in
    hash_symbol ns name

  and ordered (xs : Wire.t list) : int32 =
    let basis =
      List.fold_left
        (fun acc x -> Int32.add (Int32.mul acc 31l) (of_wire x))
        1l xs
    in
    mix_collection_hash basis (List.length xs)

  and unordered (xs : Wire.t list) : int32 =
    let basis =
      List.fold_left (fun acc x -> Int32.add acc (of_wire x)) Int32.zero xs
    in
    mix_collection_hash basis (List.length xs)

  (* PersistentHashMap seq order: visit keys depth-first by the successive
     5-bit fields of their hash (shift 0 first). Packing the fields
     most-significant-first yields a rank whose sort order is the trie
     order. Keys with an identical full hash share a collision node and keep
     insertion order — a stable sort reproduces it. *)
  let phm_rank (h : int32) : int64 =
    let digit i =
      Int64.of_int
        (Int32.to_int (Int32.logand (Int32.shift_right_logical h (5 * i)) 0x1fl))
    in
    let rec build i acc =
      if i > 6 then acc
      else build (i + 1) (Int64.logor (Int64.shift_left acc 5) (digit i))
    in
    build 0 0L
end

(* remove-conflict-datoms — group by eavt (first 4), keep last, sort by tx.
   cljs group-by yields a PersistentArrayMap for <=16 keys (insertion
   order) and a PersistentHashMap beyond (hash-trie order); match both. *)
let remove_conflict_datoms (datoms : Wire.t list) : Wire.t list =
  let tbl : (string, Wire.t * Wire.t list) Hashtbl.t = Hashtbl.create 64 in
  let order : string list ref = ref [] in
  List.iter
    (fun d ->
       let key = take_wire d 4 in
       let k = item_key key in
       match Hashtbl.find_opt tbl k with
       | Some (k_wire, group) ->
           Hashtbl.replace tbl k (k_wire, d :: group)
       | None ->
           Hashtbl.add tbl k (key, [ d ]);
           order := k :: !order)
    datoms;
  let keys = List.rev !order in
  let ordered_keys =
    if List.length keys <= 16 then keys
    else
      keys
      |> List.map (fun k ->
             let key_wire, _ = Hashtbl.find tbl k in
             (Cljs_hash.phm_rank (Cljs_hash.of_wire key_wire), k))
      |> List.stable_sort (fun (r1, _) (r2, _) -> Int64.compare r1 r2)
      |> List.map snd
  in
  let kept =
    List.filter_map
      (fun k ->
         match Hashtbl.find_opt tbl k with
         | Some (_, last :: _) -> Some last
         | _ -> None)
      ordered_keys
  in
  List.stable_sort
    (fun a b -> compare (nth_wire a 3) (nth_wire b 3))
    kept

let retract_entity_op item =
  item_len item = 2 && nth_wire item 0 = Wire.keyword "db/retractEntity"

let retract_entity_match_keys (e : Wire.t) : Wire.t list =
  match e with
  | Wire.Array [ a; block_uuid ] when a = Wire.keyword "block/uuid" -> (
      match block_uuid with
      | Wire.Uuid s | Wire.String s ->
          [ e; block_uuid; Wire.String s ]
      | _ -> [ e; block_uuid ])
  | _ -> [ e ]

(* reorder-retract-entity — recreated-block retracts first, datoms of the
   retracted eids next, then everything else, then remaining retracts *)
let reorder_retract_entity (tx_data : Wire.t list) : Wire.t list =
  let retract_ops = List.filter retract_entity_op tx_data in
  let recreated_keys : (string, unit) Hashtbl.t = Hashtbl.create 63 in
  List.iter
    (fun item ->
       if item_len item >= 4
          && nth_wire item 0 = Wire.keyword "db/add"
          && nth_wire item 2 = Wire.keyword "block/uuid" then
         Hashtbl.replace recreated_keys (item_key (nth_wire item 3)) ())
    tx_data;
  let is_recreated item =
    match nth_wire item 1 with
    | Wire.Array [ a; u ] when a = Wire.keyword "block/uuid" ->
        Hashtbl.mem recreated_keys (item_key u)
    | _ -> false
  in
  let recreated_block_retract_ops, end_retract_ops =
    List.partition is_recreated retract_ops
  in
  let retract_keys : (string, unit) Hashtbl.t = Hashtbl.create 63 in
  List.iter
    (fun item ->
       List.iter
         (fun k -> Hashtbl.replace retract_keys (item_key k) ())
         (retract_entity_match_keys (nth_wire item 1)))
    retract_ops;
  let datom_for_retracted_eid item =
    item_len item >= 4
    && Hashtbl.mem retract_keys (item_key (nth_wire item 1))
  in
  let datoms_for_retracted_eids = List.filter datom_for_retracted_eid tx_data in
  let others =
    List.filter
      (fun item ->
         not (retract_entity_op item || datom_for_retracted_eid item))
      tx_data
  in
  recreated_block_retract_ops @ datoms_for_retracted_eids @ others
  @ end_retract_ops

let resolve_eid ?memo (db_before : db) (db_after : db) ~(retract : bool)
    (e : Wire.t) : Wire.t option =
  let compute () =
    if retract then
      (* Derived pipeline retractions can target an entity created by the
         original transaction. That entity is absent from db_before, so
         resolve it from db_after instead of dropping the retraction. *)
      match eid_lookup db_before e with
      | Some _ as r -> r
      | None -> eid_lookup db_after e
    else
      match eid_lookup db_before e with
      | Some _ as r -> r
      | None -> eid_tempid db_after e
  in
  match memo with
  | None -> compute ()
  | Some m ->
      let k = (if retract then "r" else "a") ^ item_key e in
      (match Hashtbl.find_opt m.resolved k with
       | Some r -> r
       | None ->
           let r = compute () in
           Hashtbl.replace m.resolved k r;
           r)

let ref_value_type ?memo (db_after : db) (db_before : db) (attr : attr) : bool =
  let compute () =
    Schema.schema_attr_is_ref (Datascript.schema db_after) attr
    || Schema.schema_attr_is_ref (Datascript.schema db_before) attr
  in
  match memo with
  | None -> compute ()
  | Some m -> (
      match Hashtbl.find_opt m.ref_type attr with
      | Some is_ref -> is_ref
      | None ->
          let is_ref = compute () in
          Hashtbl.replace m.ref_type attr is_ref;
          is_ref)

let normalize_datom ?memo (db_after : db) (db_before : db) (item : Wire.t)
    : Wire.t option =
  let e = nth_wire item 0 in
  let a = nth_wire item 1 in
  let v = nth_wire item 2 in
  let t = nth_wire item 3 in
  let added =
    match nth_wire item 4 with
    | Wire.Bool b -> b
    | _ -> false
  in
  let a_str =
    match a with
    | Wire.Keyword s -> s
    | _ -> ""
  in
  let retract = not added in
  let e' = resolve_eid ?memo db_before db_after ~retract e in
  let v' =
    match v with
    | Wire.Int n when n > 0 && ref_value_type ?memo db_after db_before a_str ->
        resolve_eid ?memo db_before db_after ~retract v
    | _ -> Some v
  in
  match (e', v') with
  | Some e'', Some v'' ->
      Some
        (Wire.Array
           [ (if added then Wire.keyword "db/add" else Wire.keyword "db/retract")
           ; e''; a; v''; t ])
  | _ -> None

let normalize_retract_entity_item ?memo (db_before : db) (d : Wire.t)
    : Wire.t option =
  match d with
  | Wire.Array [ op; e ] | Wire.List [ op; e ]
    when op = Wire.keyword "db/retractEntity" -> (
      match
        resolve_eid ?memo db_before db_before ~retract:true e
      with
      | Some e' -> Some (Wire.Array [ op; e' ])
      | None -> None)
  | _ -> None

let normalize_tx_item ?memo (db_after : db) (db_before : db) (d : Wire.t)
    : Wire.t option =
  match item_len d with
  | 5 -> normalize_datom ?memo db_after db_before d
  | 2 -> normalize_retract_entity_item ?memo db_before d
  | _ -> None

let distinct_wire (items : Wire.t list) : Wire.t list =
  let seen = Hashtbl.create (List.length items) in
  List.filter
    (fun i ->
       let k = item_key i in
       if Hashtbl.mem seen k then false
       else begin
         Hashtbl.add seen k ();
         true
       end)
    items

let normalize_tx_data ?memo (db_after : db) (db_before : db)
    (tx_data : Wire.t list) : Wire.t list =
  tx_data
  |> remove_conflict_datoms
  |> replace_attr_retract_with_retract_entity ?memo db_after
  |> sort_datoms
  |> List.filter_map (normalize_tx_item ?memo db_after db_before)
  |> remove_retract_entity_ref ?memo db_after
  |> reorder_retract_entity
  |> distinct_wire

(* datom <-> wire helpers for callers working with tx-report datoms *)
let wire_of_datom (d : datom) : Wire.t =
  Wire.Array
    [ Wire.Int d.e; Wire.keyword d.a; Ds_wire.transit_of_value d.v; Wire.Int d.tx
    ; Wire.Bool d.added ]

let wire_of_datoms (ds : datom list) : Wire.t list = List.map wire_of_datom ds

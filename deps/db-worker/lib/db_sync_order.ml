(* logseq.db-sync.order — fix-duplicate-orders! *)

open Datascript

let attr_value_str (db : db) (e : int) (a : attr) : string option =
  match find_datom db Eavt ~e ~a () with
  | Some d -> (match d.v with String s -> Some s | Uuid u -> Some u | _ -> None)
  | None -> None

let parent_eid (db : db) (e : int) : int option =
  match find_datom db Eavt ~e ~a:"block/parent" () with
  | Some d -> (match d.v with Ref p -> Some p | _ -> None)
  | None -> None

let block_uuid_of (db : db) (e : int) : string option =
  match find_datom db Eavt ~e ~a:"block/uuid" () with
  | Some d -> (match d.v with Uuid u -> Some u | String s -> Some s | _ -> None)
  | None -> None

(* Closed choices, property values and ordinary children allocate order
   keys independently, even when they share a parent. *)
type sibling_list = Children | Closed_choices | Property_values of int

let sibling_list db eid =
  match find_datom db Eavt ~e:eid ~a:"block/closed-value-property" () with
  | Some _ -> Closed_choices
  | None ->
      match find_datom db Eavt ~e:eid ~a:"logseq.property/created-from-property" () with
      | Some { v = Ref id; _ } -> Property_values id
      | _ -> Children

module Orders = Map.Make (String)

(* Compute the fix ops against a db without transacting. Keyed by
   block/uuid lookup-refs so the result can be applied to any conn whose
   state matches the db it was computed on — computing against the server
   conn's confirmed state makes every client derive the SAME fix ops for a
   concurrent-insert collision (display conns differ per client because
   they mix pending ops into the sibling sets). *)
let dup_order_fix_ops (db : db) (tx_data : datom list) : tx_op list =
  let updates =
    List.filter
      (fun (d : datom) -> d.a = "block/order" && d.added && block_uuid_of db d.e <> None)
      tx_data
  in
  let groups = Hashtbl.create 17 in
  List.iter (fun (d : datom) ->
      match parent_eid db d.e, d.v with
      | Some parent, String order ->
          Hashtbl.replace groups (parent, sibling_list db d.e, order) ()
      | _ -> ()) updates;
  (* Index each affected parent once. The next key in the same list bounds
     the repair, regardless of the order in which eids were allocated. *)
  let sibling_orders = Hashtbl.create 17 in
  let orders_for_parent parent =
    match Hashtbl.find_opt sibling_orders parent with
    | Some cached -> cached
    | None ->
        let lists = Hashtbl.create 4 in
        Seq.iter (fun (d : datom) ->
            match attr_value_str db d.e "block/order", block_uuid_of db d.e with
            | Some order, Some uuid ->
                let group = sibling_list db d.e in
                let orders = Option.value (Hashtbl.find_opt lists group) ~default:Orders.empty in
                let tied = Option.value (Orders.find_opt order orders) ~default:[] in
                Hashtbl.replace lists group (Orders.add order (uuid :: tied) orders)
            | _ -> ())
          (datoms db Avet ~a:"block/parent" ~v:(Ref parent) ());
        Hashtbl.add sibling_orders parent lists;
        lists
  in
  let fixes = ref [] in
  Hashtbl.iter (fun (parent, group, order) () ->
      let orders = Option.value (Hashtbl.find_opt (orders_for_parent parent) group)
          ~default:Orders.empty in
      match Orders.find_opt order orders with
      | Some (_ :: _ :: _ as tied) ->
          let upper = Orders.find_first_opt (fun key -> String.compare key order > 0) orders
            |> Option.map fst in
          let keys = Db_order.gen_n_keys (List.length tied) (Some order) upper in
          List.iter2 (fun uuid key ->
              fixes := Add (Lookup_ref ("block/uuid", Uuid uuid), "block/order", String key)
                       :: !fixes)
            (List.sort String.compare tied) keys
      | _ -> ()) groups;
  List.rev !fixes

let fix_duplicate_orders (conn : conn) (tx_data : datom list)
    (tx_meta : tx_meta) : unit =
  let fixes = dup_order_fix_ops (Conn.db conn) tx_data in
  if fixes <> [] then begin
    let _report =
      (* cljs (merge tx-meta {:op :fix-duplicate-order}) — overwrites :op *)
      transact_conn conn fixes
        ~tx_meta:
          (List.filter (fun (k, _) -> k <> "op") tx_meta
           @ [ ("op", Keyword "fix-duplicate-order") ])
    in
    ()
  end

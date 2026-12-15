(* Whole-DB logical history primitives.

   History reconstruction starts from an immutable head DB value and applies
   exact reverse transaction payloads backwards. It never mutates the live
   connection and never writes historical states to graph storage. *)

open Datascript

module Int_set = Set.Make (Int)

let retention_ms = Int64.mul 365L 86_400_000L
let default_replay_chunk_size = 2000

let entid = function
  | Ref id -> Some id
  | Int64 id -> Util.int64_to_int id
  | _ -> None

let ref_value (db : db) entity_id attr : entity_id option =
  match Seq.uncons (datoms db Eavt ~e:entity_id ~a:attr ()) with
  | Some (d, _) -> entid d.v
  | None -> None

let has_datom (db : db) entity_id attr value : bool =
  Option.is_some (Seq.uncons (datoms db Eavt ~e:entity_id ~a:attr ~v:value ()))

let ident_entity_id (db : db) ident : entity_id option =
  match Seq.uncons (datoms db Avet ~a:"db/ident" ~v:(Keyword ident) ()) with
  | Some (d, _) -> Some d.e
  | None -> None

let page_entity_checker (db : db) =
  let tags = ref None in
  let tags () =
    match !tags with
    | Some resolved -> resolved
    | None ->
        let resolved =
          List.filter_map
            (fun ident ->
              match ident_entity_id db ident with
              | Some entity_id -> Some (ident, entity_id)
              | None -> None)
            [ "logseq.class/Page"; "logseq.class/Journal"; "logseq.class/Tag"; "logseq.class/Property" ]
        in
        tags := Some resolved;
        resolved
  in
  fun entity_id ->
    Option.is_some (Seq.uncons (datoms db Eavt ~e:entity_id ~a:"block/name" ()))
    || Option.is_some (Seq.uncons (datoms db Eavt ~e:entity_id ~a:"db/ident" ()))
    || List.exists
         (fun (ident, tag_id) ->
           has_datom db entity_id "block/tags" (Ref tag_id)
           || has_datom db entity_id "block/tags" (Keyword ident))
         (tags ())

let containing_page_ids (db : db) ~is_page entity_id : entity_id list =
  let pages = Hashtbl.create 7 in
  let add page = Hashtbl.replace pages page () in
  (match ref_value db entity_id "block/page" with
   | Some page -> add page
   | None -> ());
  let rec loop current seen depth =
    if depth < 64 && not (Int_set.mem current seen) then begin
      if is_page current then add current;
      match ref_value db current "block/parent" with
      | Some parent -> loop parent (Int_set.add current seen) (depth + 1)
      | None -> ()
    end
  in
  loop entity_id Int_set.empty 0;
  Hashtbl.fold (fun page () acc -> page :: acc) pages []

let entity_uuid (db : db) (entity_id : entity_id) : string option =
  match Seq.uncons (datoms db Eavt ~e:entity_id ~a:"block/uuid" ()) with
  | Some (d, _) -> (
      match d.v with
      | Uuid uuid -> Some uuid
      | String uuid -> Some uuid
      | _ -> None)
  | None -> None

let tx_page_uuids ~(db_before : db) ~(db_after : db) ~(tx_data : datom list)
    : string list =
  let memo = Db_normalize.create_memo () in
  let touched = Hashtbl.create 31 in
  List.iter
    (fun (d : datom) ->
      Hashtbl.replace touched d.e ();
      match entid d.v with
      | Some target
        when Db_normalize.ref_value_type ~memo db_after db_before d.a ->
          Hashtbl.replace touched target ()
      | _ -> ())
    tx_data;
  let pages = Hashtbl.create 7 in
  let page_before = page_entity_checker db_before in
  let page_after = page_entity_checker db_after in
  Hashtbl.iter
    (fun entity_id () ->
      List.iter
        (fun (db, is_page) ->
          List.iter
            (fun page_id -> Hashtbl.replace pages page_id ())
            (containing_page_ids db ~is_page entity_id))
        [ db_before, page_before; db_after, page_after ])
    touched;
  let uuids = Hashtbl.create 7 in
  Hashtbl.iter
    (fun page_id () ->
      List.iter
        (fun db ->
          match entity_uuid db page_id with
          | Some uuid -> Hashtbl.replace uuids uuid ()
          | None -> ())
        [ db_before; db_after ])
    pages;
  Hashtbl.fold (fun uuid () acc -> uuid :: acc) uuids []
  |> List.sort String.compare

let tx_ops_of_reverse_items (db : db) (rows : Wire.t list list) : tx_op list =
  let reversed =
    List.fold_left
      (fun acc row ->
        List.fold_left
          (fun acc item -> item :: acc)
          acc row)
      [] rows
  in
  Db_transact.tx_ops_of_tx_data db (List.rev reversed)

let apply_reverse_rows (db : db) (rows : Wire.t list list) : db =
  match rows with
  | [] -> db
  | _ ->
      let report =
        Datascript.with_tx db ~tx_meta:[] (tx_ops_of_reverse_items db rows)
      in
      report.db_after

let split_at n xs =
  let rec take acc n xs =
    if n <= 0 then List.rev acc, xs
    else
      match xs with
      | [] -> List.rev acc, []
      | x :: rest -> take (x :: acc) (n - 1) rest
  in
  take [] n xs

let replay_reverse_rows ?(chunk_size = default_replay_chunk_size) (db : db)
    (rows_newest_first : Wire.t list list) : db =
  if chunk_size <= 0 then invalid_arg "history replay chunk size must be positive";
  let rec loop db rows =
    match rows with
    | [] -> db
    | _ ->
        let chunk, rest = split_at chunk_size rows in
        loop (apply_reverse_rows db chunk) rest
  in
  loop db rows_newest_first

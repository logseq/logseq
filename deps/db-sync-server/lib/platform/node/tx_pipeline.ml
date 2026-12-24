module Machine = Logseq_db_sync_server.Sync_order_machine
module Transit = Transit_melange.Transit.Json

external date_now : unit -> float = "now" [@@mel.scope "Date"]

type apply_error =
  { message : string
  ; retryable : bool
  ; failed_tx_id : string option
  ; successful_tx_ids : string list
  ; missing_block_uuids : string list
  }

exception Tx_apply_failed of apply_error
exception Entry_apply_failed of exn * string list
(* upstream marks tx errors non-retryable when the failure is a data error
   (invalid payload parse, invalid field); unexpected failures stay
   retryable so the client keeps them in the outbox *)
exception Payload_decode_failed of exn

let now_ms () = date_now ()

let datoms_to_transit datoms =
  datoms
  |> Datascript_melange_storage.datoms_to_transit
  |> Transit.to_string ~mode:Transit.Normal

let confirm_empty_tx store (entry : Tx_payload.tx_entry) =
  match entry.tx_id with
  | None -> false
  | Some _ ->
    let new_t = Graph_store.get_t store + 1 in
    Graph_store.append_tx store
      ~t:new_t
      ~tx:(datoms_to_transit [])
      ~created_at:(now_ms ())
      ~outliner_op:entry.outliner_op
      ~tx_id:entry.tx_id;
    Graph_store.set_t store new_t;
    true

let append_report ?(update_checksum=true) ?(map_orders=[]) store (entry : Tx_payload.tx_entry) (report : Datascript.tx_report) =
  if report.tx_data = [] then confirm_empty_tx store entry
  else begin
    let new_t = Graph_store.get_t store + 1 in
    let normalized_data = Tx_normalize.normalize report.db_after report.db_before report.tx_data in
    Graph_store.append_tx store
      ~t:new_t
      ~tx:(Tx_normalize.encode ~map_orders normalized_data)
      ~created_at:(now_ms ())
      ~outliner_op:entry.outliner_op
      ~tx_id:entry.tx_id;
    Graph_store.set_t store new_t;
    if update_checksum then begin
      let checksum =
        Checksum.update (Graph_store.get_checksum store) report.db_before report.db_after normalized_data
      in
      Graph_store.set_checksum store checksum
    end;
    true
  end

let missing_lookup_block_uuids db tx_ops =
  let missing_entity_ref = function
    | Datascript.Lookup_ref ("block/uuid", Datascript.Uuid uuid) ->
      (match Datascript.entid db "block/uuid" (Datascript.Uuid uuid) with
       | None -> Some uuid
       | Some _ -> None)
    | _ -> None
  in
  tx_ops
  |> List.filter_map (function
       | Datascript.Add (entity_ref, _, _) | Datascript.Retract (entity_ref, _, _)
       | Datascript.RetractAttr (entity_ref, _) | Datascript.CompareAndSet (entity_ref, _, _, _)
       | Datascript.RetractEntity entity_ref -> missing_entity_ref entity_ref
       | _ -> None)
  |> List.fold_left (fun acc uuid -> if List.mem uuid acc then acc else uuid :: acc) []
  |> List.rev

let missing_entity_error message =
  let lowercase = String.lowercase_ascii message in
  let contains needle =
    let needle_length = String.length needle in
    let rec loop index =
      if index + needle_length > String.length lowercase then false
      else if String.sub lowercase index needle_length = needle then true
      else loop (index + 1)
    in
    needle_length = 0 || loop 0
  in
  contains "require entity ids" || contains "nothing found for entity id" || contains "delete tx input is empty" || (contains "entity" && contains "missing")


let remove_temp_block_data tx_ops =
  let temp_attr attr =
    String.length attr > 11 && String.sub attr 0 11 = "block.temp/"
  in
  tx_ops
  |> List.filter_map (function
       | Datascript.Entity entity ->
         let attrs = List.filter (fun (attr, _) -> not (temp_attr attr)) entity.Datascript.attrs in
         if attrs = [] then None else Some (Datascript.Entity { entity with attrs })
       | Datascript.Add (_, attr, _) | Datascript.Retract (_, attr, _) when temp_attr attr -> None
       | op -> Some op)

let validate_page_parent (report : Datascript.tx_report) =
  let datoms = report.tx_data in
  let bad =
    List.exists
      (fun datom ->
         datom.Datascript.added
         && datom.a = "block/parent"
         &&
           (match datom.v with
            | Datascript.Ref parent ->
              Tx_delete.page_entity report.db_after datom.e
              && (match Tx_delete.first_value report.db_after datom.e "block/parent" with
                  | Some (Datascript.Ref current_parent) -> current_parent = parent
                  | _ -> false)
              && not (Tx_delete.page_entity report.db_after parent)
            | _ -> false))
      datoms
  in
  if bad then failwith "Page can't have block as parent"

let apply_tx_ops ?on_applied ?(map_orders=[]) store conn (entry : Tx_payload.tx_entry) db_before input_tx_ops =
  Node_sqlite.exec store.Graph_store.db "begin immediate";
  try
    let tx_ops = Tx_sanitize.sanitize db_before input_tx_ops ~outliner_op:entry.outliner_op |> remove_temp_block_data in
    let delete_op = entry.outliner_op = Some "delete-blocks" || entry.outliner_op = Some "delete-page" in
    let result =
      if delete_op && input_tx_ops = [] then failwith "delete tx input is empty"
      else if tx_ops = [] then confirm_empty_tx store entry
      else begin
        let expanded_tx_ops = Tx_delete.expand_delete_blocks db_before tx_ops entry.outliner_op in
        let cleanup_tx_ops =
          Tx_delete.update_refs_history db_before expanded_tx_ops (Checksum.graph_rtc_e2ee db_before)
        in
        let tx_ops = expanded_tx_ops @ cleanup_tx_ops in
        if entry.outliner_op <> Some "db-migrate" && List.length tx_ops >= Tx_chunk.max_items then begin
          let previous_checksum = Graph_store.get_checksum store in
          let logical_tx_data = ref [] in
          let apply_chunk chunk =
            let report = Datascript.transact_conn conn chunk in
            validate_page_parent report;
            if entry.outliner_op <> Some "db-migrate" && not (Tx_validate.validate_tx_report report.db_after report.tx_data) then
              raise Tx_validate.Invalid_tx_entities;
            logical_tx_data := !logical_tx_data @ report.tx_data;
            (match on_applied with
             | Some hook -> hook report.Datascript.db_before report.db_after report.tx_data
             | None -> ());
            ignore (append_report ~update_checksum:false ~map_orders store entry report)
          in
          List.iter apply_chunk (Tx_chunk.chunks db_before entry.outliner_op tx_ops);
          let checksum_items = Checksum.items_of_datoms !logical_tx_data in
          let checksum =
            Checksum.update previous_checksum db_before (Datascript.conn_db conn) checksum_items
          in
          Graph_store.set_checksum store checksum;
          true
        end else begin
          let report = Datascript.transact_conn conn tx_ops in
          validate_page_parent report;
          if entry.outliner_op <> Some "db-migrate" && not (Tx_validate.validate_tx_report report.db_after report.tx_data) then
            raise Tx_validate.Invalid_tx_entities;
          (match on_applied with
           | Some hook -> hook report.Datascript.db_before report.db_after report.tx_data
           | None -> ());
          append_report ~map_orders store entry report
        end
      end
    in
    Node_sqlite.exec store.Graph_store.db "commit";
    result
  with
  | error ->
    Datascript.Conn.update_db conn (fun _ -> db_before);
    let missing_block_uuids = missing_lookup_block_uuids db_before input_tx_ops in
    let message = Printexc.to_string error in
    let stale_inferred_tx =
      (entry.outliner_op = Some "rebase" || entry.outliner_op = Some "fix")
      && missing_entity_error message
    in
    if stale_inferred_tx then begin
      let result = confirm_empty_tx store entry in
      Node_sqlite.exec store.Graph_store.db "commit";
      result
    end else begin
      (try Node_sqlite.exec store.Graph_store.db "rollback" with _ -> ());
      raise (Entry_apply_failed (error, missing_block_uuids))
    end

let apply_entry ?on_applied store conn (entry : Tx_payload.tx_entry) =
  let db_before = Datascript.conn_db conn in
  let input_tx_ops =
    try Tx_payload.tx_ops_of_transit entry.tx with
    | error -> raise (Payload_decode_failed error)
  in
  apply_tx_ops ?on_applied ~map_orders:(Tx_payload.map_orders_of_transit entry.tx) store conn entry db_before input_tx_ops

let apply_entries ?on_applied store entries =
  let conn = Graph_store.conn store in
  let rec loop remaining committed successful =
    match remaining with
    | [] -> committed, List.rev successful
    | entry :: rest ->
      (try
         let applied = apply_entry ?on_applied store conn entry in
         let successful =
           match entry.tx_id with
           | Some tx_id -> tx_id :: successful
           | None -> successful
         in
         loop rest (if applied then committed + 1 else committed) successful
       with
       | Tx_apply_failed _ as error -> raise error
       | Entry_apply_failed (error, missing_block_uuids) ->
         let message = Printexc.to_string error in
         let retryable =
           (match error with
            | Payload_decode_failed _ | Tx_validate.Invalid_tx_entities -> false
            | _ -> true)
           && not (missing_entity_error message)
         in
         raise
           (Tx_apply_failed
              { message
              ; retryable
              ; failed_tx_id = entry.tx_id
              ; successful_tx_ids = List.rev successful
              ; missing_block_uuids
              })
       | error ->
         let message = Printexc.to_string error in
         let retryable =
           (match error with
            | Payload_decode_failed _ | Tx_validate.Invalid_tx_entities -> false
            | _ -> true)
           && not (missing_entity_error message)
         in
         raise
           (Tx_apply_failed
              { message
              ; retryable
              ; failed_tx_id = entry.tx_id
              ; successful_tx_ids = List.rev successful
              ; missing_block_uuids = []
              }))
  in
  loop entries 0 []

let reject_reason_json = function
  | Machine.Snapshot_upload_in_progress -> "snapshot upload in progress"
  | Machine.Invalid_t_before -> "invalid t-before"
  | Machine.Stale_t _ -> "stale"
  | Machine.Empty_tx_data -> "empty tx data"

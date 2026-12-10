module Machine = Logseq_db_sync_server.Sync_order_machine
module Transit = Transit_melange.Transit.Json

external date_now : unit -> float = "now" [@@mel.scope "Date"]

type apply_error =
  { message : string
  ; retryable : bool
  ; failed_tx_id : string option
  ; successful_tx_ids : string list
  }

exception Tx_apply_failed of apply_error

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

let append_report store (entry : Tx_payload.tx_entry) (report : Datascript.tx_report) =
  if report.tx_data = [] then confirm_empty_tx store entry
  else begin
    let new_t = Graph_store.get_t store + 1 in
    let normalized_data = Tx_normalize.normalize report.db_after report.db_before report.tx_data in
    Graph_store.append_tx store
      ~t:new_t
      ~tx:(Tx_normalize.encode normalized_data)
      ~created_at:(now_ms ())
      ~outliner_op:entry.outliner_op
      ~tx_id:entry.tx_id;
    Graph_store.set_t store new_t;
    let checksum = Checksum.update (Graph_store.get_checksum store) report in
    Graph_store.set_checksum store checksum;
    true
  end

let apply_entry store conn (entry : Tx_payload.tx_entry) =
  let db_before = Datascript.conn_db conn in
  Node_sqlite.exec store.Graph_store.db "begin immediate";
  try
    let result =
      let input_tx_ops = Tx_payload.tx_ops_of_transit entry.tx in
      let tx_ops = Tx_sanitize.sanitize db_before input_tx_ops ~outliner_op:entry.outliner_op in
      if tx_ops = [] then confirm_empty_tx store entry
      else begin
        let report = Datascript.transact_conn conn tx_ops in
        append_report store entry report
      end
    in
    Node_sqlite.exec store.Graph_store.db "commit";
    result
  with
  | error ->
    (try Node_sqlite.exec store.Graph_store.db "rollback" with _ -> ());
    Datascript.Conn.update_db conn (fun _ -> db_before);
    raise error

let apply_entries store entries =
  let conn = Graph_store.conn store in
  let rec loop remaining committed successful =
    match remaining with
    | [] -> committed, List.rev successful
    | entry :: rest ->
      (try
         let applied = apply_entry store conn entry in
         let successful =
           match entry.tx_id with
           | Some tx_id -> tx_id :: successful
           | None -> successful
         in
         loop rest (if applied then committed + 1 else committed) successful
       with
       | error ->
         raise
           (Tx_apply_failed
              { message = Printexc.to_string error
              ; retryable = true
              ; failed_tx_id = entry.tx_id
              ; successful_tx_ids = List.rev successful
              }))
  in
  loop entries 0 []

let reject_reason_json = function
  | Machine.Snapshot_upload_in_progress -> "snapshot upload in progress"
  | Machine.Invalid_t_before -> "invalid t-before"
  | Machine.Stale_t _ -> "stale"
  | Machine.Empty_tx_data -> "empty tx data"

(* HTTP synchronization of server-side history journal slices. *)

open Datascript
open Db_worker_effect.Infix

let history_limit = History.default_replay_chunk_size

let http_base () = Sync_auth.http_base_url (Worker_state.db_sync_config ())

let graph_url repo path =
  match http_base (), Sync_client_op.get_graph_uuid repo with
  | Some base, Some graph_id when base <> "" && graph_id <> "" ->
      Some (base ^ "/sync/" ^ Sync_transport.uri_encode graph_id ^ path)
  | _ -> None

let wire_list = function
  | Some (Wire.Array xs) | Some (Wire.List xs) -> xs
  | _ -> []

let fetch_reverse_page repo ~before ~limit : Wire.t list Db_worker_effect.t =
  match graph_url repo "/history/pull" with
  | None -> Db_worker_effect.error (Failure "History sync is unavailable for this graph")
  | Some endpoint ->
      let url = endpoint ^ "?before=" ^ string_of_int before ^ "&limit=" ^ string_of_int limit in
      Sync_util.fetch_json url () >>= fun response ->
      Db_worker_effect.pure (wire_list (Wire.get "txs" response))

let fetch_page_versions repo ~page_uuid ~before ~limit : Wire.t list Db_worker_effect.t =
  match graph_url repo "/history/page" with
  | None -> Db_worker_effect.error (Failure "Page history is unavailable for this graph")
  | Some endpoint ->
      let url =
        endpoint ^ "?page=" ^ Sync_transport.uri_encode page_uuid
        ^ "&before=" ^ string_of_int before ^ "&limit=" ^ string_of_int limit
      in
      Sync_util.fetch_json url () >>= fun response ->
      Db_worker_effect.pure (wire_list (Wire.get "versions" response))


let replace_reverse_payload payload row =
  Wire.Map
    (List.map
       (fun (k, v) ->
         if k = Wire.keyword "reverse-tx" then (k, Wire.String payload) else (k, v))
       (Wire.as_map row))

let decrypt_row aes_key row =
  match Wire.get "reverse-tx" row with
  | Some (Wire.String payload) -> (
      match Transit_codec.of_string payload with
      | Wire.Array items | Wire.List items ->
          Sync_deps.require "decrypt_tx_data" Sync_deps.decrypt_tx_data aes_key items
          >>= fun items' ->
          Db_worker_effect.pure
            (replace_reverse_payload (Transit_codec.to_string (Wire.Array items')) row)
      | _ -> Db_worker_effect.pure row)
  | _ -> Db_worker_effect.pure row

let decrypt_rows_if_needed repo rows =
  let graph_e2ee =
    match Worker_state.datascript_conn repo with
    | Some conn ->
        Sync_deps.require "graph_e2ee" Sync_deps.graph_e2ee (Conn.db conn)
    | None -> false
  in
  if rows = [] || not graph_e2ee then Db_worker_effect.pure rows
  else
    Sync_deps.require "ensure_graph_aes_key" Sync_deps.ensure_graph_aes_key repo None
    >>= fun aes_key ->
    match aes_key with
    | Wire.Nil ->
        Db_worker_effect.error (Failure "History encryption key is unavailable")
    | Wire.String key | Wire.Binary key ->
        Db_worker_effect.all (List.map (decrypt_row key) rows)
    | _ ->
        Db_worker_effect.error (Failure "History encryption key is invalid")

let cached_coverage repo ~source ~head ~target : bool =
  if target >= head then true
  else
    let db = History_store.db repo in
    match
      Sync_client_op.row db
        "select count(*), min(version), max(version) from history_tx where source = ? and version > ? and version <= ?"
        [ Sqlite.Text source
        ; Sqlite.Integer (Int64.of_int target)
        ; Sqlite.Integer (Int64.of_int head) ]
    with
    | Some row ->
        let count = Sync_client_op.col_int row 0 in
        count = head - target
    | None -> false

let ensure_reverse_rows repo ~head ~target : unit Db_worker_effect.t =
  let rec loop cursor =
    if target >= head || cached_coverage repo ~source:History_store.source_server ~head ~target then
      Db_worker_effect.pure ()
    else if cursor <= target then
      Db_worker_effect.error
        (Failure "History journal does not cover the requested version")
    else
      fetch_reverse_page repo ~before:cursor ~limit:history_limit >>= fun rows ->
      decrypt_rows_if_needed repo rows >>= fun rows ->
      History_store.insert_server_rows repo rows;
      let oldest =
        List.fold_left
          (fun oldest row ->
            match History_store.row_of_wire row with
            | Some row -> min oldest row.version
            | None -> oldest)
          cursor rows
      in
      if rows = [] then
        Db_worker_effect.error
          (Failure "History journal does not cover the requested version")
      else if cached_coverage repo ~source:History_store.source_server ~head ~target then
        Db_worker_effect.pure ()
      else if oldest >= cursor then
        Db_worker_effect.error (Failure "History journal did not advance")
      else loop (oldest - 1)
  in
  loop head

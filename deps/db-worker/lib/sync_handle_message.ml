(* frontend.worker.sync.handle-message — WebSocket message handlers. *)

open Db_worker_effect.Infix


let fail_fast = Sync_util.fail_fast

let sync_counts repo : Wire.t option =
  Sync_presence.sync_counts
    ~get_missing_asset_upload_files:Sync_assets.get_missing_asset_upload_files
    ~latest_remote_tx:Sync_apply.repo_latest_remote_tx
    ~latest_remote_checksum:Sync_apply.repo_latest_remote_checksum repo

let broadcast_rtc_state (client : Sync_state.client) : unit =
  Broadcast.to_clients ~kind:"rtc-sync-state"
    ~transit_payload:
      (Transit_codec.to_string
         (Wire.Array
            [ Wire.keyword "rtc-sync-state"
            ; Sync_presence.rtc_state_payload ~sync_counts client ]))

let update_online_users (client : Sync_state.client) (users : Wire.t list) =
  Sync_presence.update_online_users ~broadcast:broadcast_rtc_state client users

let wire_str (v : Wire.t) : string =
  match v with
  | Wire.String s | Wire.Uuid s | Wire.Keyword s -> s
  | _ -> ""

let update_user_presence (client : Sync_state.client) (user_id : string)
    (editing_block_uuid : string option) =
  Sync_presence.update_user_presence ~broadcast:broadcast_rtc_state client
    ~user_id ~editing_block_uuid

let get_user_uuid () : string option =
  Sync_auth.get_user_uuid (Sync_state.id_token ())

let ws_open = Sync_transport.ws_open


let enqueue_send_task (client : Sync_state.client)
    (task : unit -> unit Db_worker_effect.t) : unit =
  Sync_state.enqueue_catching client.send_queue task
    ~on_error:(fun e ->
       Worker_log.error "db-sync/send-queue-task-failed"
         [ ("repo", client.repo); ("error", Printexc.to_string e) ];
       Db_worker_effect.pure ())

let current_client repo : Sync_state.client option =
  Sync_presence.current_client repo

let context ~repo ~typ ?field () : Wire.t =
  Wire.Map
    (List.filter_map Fun.id
       [ Some (Wire.keyword "repo", Wire.String repo)
       ; Some (Wire.keyword "type", Wire.String typ)
       ; (match field with
          | Some f -> Some (Wire.keyword "field", Wire.keyword f)
          | None -> None) ])

let require_position value context =
  match Db_sync_coerce.journal_position_opt value with
  | Some position -> position
  | None -> fail_fast "db-sync/invalid-field" context

let require_seq (value : Wire.t) (context : Wire.t) =
  (* cljs sequential? — sets are not sequential *)
  match value with
  | Wire.Array _ | Wire.List _ -> ()
  | _ -> fail_fast "db-sync/invalid-field" context

let seq_items (value : Wire.t) : Wire.t list =
  match value with
  | Wire.Array l | Wire.List l | Wire.Set l -> l
  | _ -> []

let require_uuid (value : Wire.t) (context : Wire.t) =
  match value with
  | Wire.Uuid _ -> ()
  | _ -> fail_fast "db-sync/invalid-field" context

let parse_transit (value : Wire.t) (context : Wire.t) : Wire.t =
  let raw =
    match value with
    | Wire.String s -> s
    | _ -> fail_fast "db-sync/invalid-field" context
  in
  Sync_transport.parse_transit "db-sync/response-parse-failed"
    (Wire.as_map context) raw

let request_pull (client : Sync_state.client) (since : int) : unit =
  match client.ws with
  | Some ws when ws_open ws && not (Sync_state.awaiting_hello client) ->
      let generation = !(client.conn_gen) in
      enqueue_send_task client (fun () ->
          Sync_state.with_graph_access (fun () ->
              let on_request_socket =
                !(client.conn_gen) = generation
                && Option.exists (Sync_state.same_ws_endpoint ws) client.ws in
              let already_pending =
                Option.exists (fun pending -> pending <= since) (Sync_state.pending_pull_since client) in
              if on_request_socket && ws_open ws
                 && not (Sync_state.awaiting_hello client) && not already_pending then begin
                Sync_state.note_journal_request client (Pull since);
                Sync_transport.send ws
                  (Wire.Map
                     [ Wire.keyword "type", Wire.String "pull"
                     ; Wire.keyword "since", Wire.Int since ])
              end else Db_worker_effect.pure ()))
  | _ -> ()

let pending_local_tx repo : bool =
  Sync_client_op.get_pending_local_tx_count repo > 0

let synced_checksum_ready repo (client : Sync_state.client) local_t remote_t =
  local_t = remote_t
  && not (pending_local_tx repo)
  && !(client.inflight) = []

let checksum_compare_ready repo (client : Sync_state.client) local_t remote_t =
  synced_checksum_ready repo client local_t remote_t
  && Sync_client_op.get_local_checksum repo <> None

let verify_sync_checksum repo (client : Sync_state.client) local_tx remote_tx
    remote_checksum (context : Wire.t) =
  if !Sync_state.dev_or_test then
    match remote_checksum with
    | Some (Wire.String _) as rc ->
        if checksum_compare_ready repo client local_tx remote_tx then
          let local_checksum = Sync_client_op.get_local_checksum repo in
          let local_w =
            match local_checksum with
            | Some s -> Wire.String s
            | None -> Wire.Nil
          in
          if local_checksum
             <> (match remote_checksum with
                  | Some (Wire.String s) -> Some s
                  | _ -> None) then begin
            let mismatch =
              Wire.Map
                (Wire.as_map context
                 @ [ Wire.keyword "type", Wire.keyword "db-sync/checksum-mismatch"
                   ; Wire.keyword "repo", Wire.String repo
                   ; Wire.keyword "local-tx", Wire.Int local_tx
                   ; Wire.keyword "remote-tx", Wire.Int remote_tx
                   ; Wire.keyword "local-checksum", local_w
                   ; Wire.keyword "remote-checksum"
                   , (match rc with Some w -> w | None -> Wire.Nil) ])
            in
            Sync_log_and_state.add_rtc_log "rtc.log/checksum-mismatch"
              mismatch;
            (* cljs log/warn logs the full mismatch map *)
            Worker_log.warn "db-sync/checksum-mismatch"
              (List.map
                 (fun (k, v) ->
                    ( (match k with
                       | Wire.Keyword s | Wire.String s -> s
                       | _ -> "?")
                    , Transit_codec.to_string v ))
                 (Wire.as_map mismatch))
          end
    | _ -> ()

let handle_tx_reject repo (client : Sync_state.client) (message : Wire.t)
    (local_tx : int option) =
  let request = Sync_apply.clear_upload_response_timeout client in
  let reason = Wire.get "reason" message in
  let remote_t = Wire.get "t" message in
  let success_tx_ids = Wire.get "success-tx-ids" message in
  let failed_tx_id = Wire.get "failed-tx-id" message in
  let missing_block_uuids = Wire.get "missing-block-uuids" message in
  (match reason with
   | None -> fail_fast "db-sync/missing-field"
               (context ~repo ~typ:"tx/reject" ~field:"reason" ())
   | _ -> ());
  let remote_position =
    Option.map (fun t -> require_position t (context ~repo ~typ:"tx/reject" ())) remote_t
  in
  (match success_tx_ids with
   | Some ids ->
       require_seq ids (context ~repo ~typ:"tx/reject" ~field:"success-tx-ids" ());
       List.iter
         (fun tx_id ->
            require_uuid tx_id
              (context ~repo ~typ:"tx/reject" ~field:"success-tx-ids" ()))
         (seq_items ids)
   | None -> ());
  (match failed_tx_id with
   | Some id ->
       require_uuid id (context ~repo ~typ:"tx/reject" ~field:"failed-tx-id" ())
   | None -> ());
  (match missing_block_uuids with
   | Some uuids ->
       require_seq uuids
         (context ~repo ~typ:"tx/reject" ~field:"missing-block-uuids" ());
       List.iter
         (fun u ->
            require_uuid u
              (context ~repo ~typ:"tx/reject" ~field:"missing-block-uuids" ()))
         (seq_items uuids)
   | None -> ());
  let missing_block = Option.exists (fun ids -> seq_items ids <> []) missing_block_uuids in
  let needs_prefix = missing_block &&
    match local_tx, remote_position with
    | Some local, Some remote -> local < remote
    | _ -> false
  in
  (* Catch up a partially accepted batch before preparing the rejected edit again.
     At the same cursor, a confirmed checksum difference needs snapshot repair. *)
  let retryable = Wire.get "retryable" message = Some (Wire.Bool true)
    || (missing_block && remote_position = local_tx
        && Sync_apply.confirmed_base_mismatch repo)
  in
  let permanent = not (retryable || needs_prefix) in
  (match reason with
   | Some (Wire.String "stale") ->
       request_pull client (Option.value local_tx ~default:0)
   | _ ->
       let inflight = !(client.inflight) in
       let in_flight id = List.mem (wire_str id) inflight in
       let successful_tx_ids =
         seq_items (Option.value success_tx_ids ~default:(Wire.Array []))
         |> List.filter in_flight
         |> List.map wire_str
       in
       let fragment_parents =
         match request with Some r -> r.fragment_parents | None -> []
       in
       let failed_entry =
         Option.bind failed_tx_id (fun id ->
             let wire_id = wire_str id in
             if in_flight id then Some (wire_id, wire_id)
             else Option.map (fun parent -> wire_id, parent)
                    (List.assoc_opt wire_id fragment_parents))
       in
       let data =
         match Wire.get "data" message with
         | Some raw -> Some (parse_transit raw
                               (context ~repo ~typ:"tx/reject" ~field:"data" ()))
         | None -> None
       in
       let rejected_data =
         Wire.Map
           (List.filter_map Fun.id
              [ Some (Wire.keyword "type", Wire.keyword "db-sync/tx-rejected")
              ; Some (Wire.keyword "repo", Wire.String repo)
              ; Some (Wire.keyword "message-type", Wire.String "tx/reject")
              ; Some (Wire.keyword "reason", Option.get reason)
              ; (match remote_t with
                 | Some t -> Some (Wire.keyword "t", t)
                 | None -> None)
              ; (match successful_tx_ids with
                 | [] -> None
                 | ids ->
                     Some
                       ( Wire.keyword "success-tx-ids"
                       , Wire.Array (List.map (fun s -> Wire.Uuid s) ids) ))
              ; (match failed_entry with
                 | Some (id, _) -> Some (Wire.keyword "failed-tx-id", Wire.Uuid id)
                 | None -> None)
              ; (match missing_block_uuids with
                 | Some us -> Some (Wire.keyword "missing-block-uuids", us)
                 | None -> None)
              ; (match Wire.get "error-detail" message with
                 | Some d -> Some (Wire.keyword "error-detail", d)
                 | None -> None)
              ; (match data with
                 | Some d -> Some (Wire.keyword "data", d)
                 | None -> None) ])
       in
       if success_tx_ids <> None || failed_tx_id <> None then
         (* Accepted edits stay pending until their receipts are applied. *)
         (match failed_entry with
          | Some (_, id) when permanent ->
              ignore (Sync_apply.mark_failed_txs repo [ id ])
          | _ -> ())
       else if permanent then
         Sync_apply.fail_pending_txs repo (List.rev_append inflight (List.map snd fragment_parents));
       client.inflight := [];
       if retryable then begin
         (* Keep the rejected entry and its dependents in the outbox.
            Reconnect backoff prevents a reject/pull/upload retry loop. *)
         match client.ws with
         | Some ws -> Db_worker_effect.async (fun () -> Sync_state.ws_endpoint_close ws)
         | None -> ()
       end
       else request_pull client (Option.value local_tx ~default:0);
       broadcast_rtc_state client;
       Sync_log_and_state.add_rtc_log "rtc.log/tx-rejected" rejected_data;
       fail_fast "db-sync/tx-rejected" rejected_data)

let handle_hello repo (client : Sync_state.client) local_tx remote_tx
    remote_checksum =
  let remote_tx_n =
    match remote_tx with
    | Wire.Nil -> 0
    | t -> require_position t (context ~repo ~typ:"hello" ())
  in
  Sync_state.clear_journal_request client;
  verify_sync_checksum repo client (Option.value local_tx ~default:0)
    remote_tx_n remote_checksum (context ~repo ~typ:"hello" ());
  broadcast_rtc_state client;
  (match local_tx with
   | Some l when remote_tx_n > l -> request_pull client l
   | _ -> ());
  Sync_assets.enqueue_asset_sync repo client
    ~enqueue_asset_task:Sync_assets.enqueue_asset_task ~current_client
    ~broadcast_rtc_state;
  Sync_replay.resume_journal_titles repo client;
  Worker_log.info "db-sync/handle-hello"
    [ ("empty-inflight?", string_of_bool (!(client.inflight) = []))
    ; ("online?", string_of_bool (Sync_state.online ()))
    ; ("ws-open?"
      , (match client.ws with
         | Some ws -> string_of_bool (ws_open ws)
         | None -> "false"))
    ; ("pending-txs-count"
      , string_of_int
          (List.length
             (Sync_client_op.get_pending_local_tx_ids repo ~limit:50 ())))
    ; ("pending-ops"
      , String.concat ","
          (List.map
             (fun (r : Sync_client_op.pending_tx_row) ->
                Printf.sprintf "%s:%s" r.tx_id
                  (Option.value r.outliner_op ~default:"-"))
             (Sync_client_op.get_pending_tx_rows repo ~limit:50 ()))) ];
  Sync_apply.enqueue_flush_pending repo client

let handle_online_users repo (client : Sync_state.client) (message : Wire.t) =
  match Wire.get "online-users" message with
  | Some ((Wire.Array users | Wire.List users)) ->
      update_online_users client users
  | Some _ ->
      fail_fast "db-sync/invalid-field"
        (context ~repo ~typ:"online-users" ~field:"online-users" ())
  | None -> update_online_users client []

let handle_presence (client : Sync_state.client) (message : Wire.t) =
  let user_id = Wire.get "user-id" message in
  let editing_block_uuid = Wire.get "editing-block-uuid" message in
  (* cljs :keys destructures raw values — no uuid shape gate *)
  let user_id_s =
    match user_id with
    | Some (Wire.Uuid u) | Some (Wire.String u) -> Some u
    | _ -> None
  in
  match user_id_s with
  | Some uid ->
      let own = get_user_uuid () = Some uid in
      if not own then
        update_user_presence client uid
          (match editing_block_uuid with
           | Some (Wire.Uuid u) | Some (Wire.String u) -> Some u
           | _ -> None)
  | None -> ()

let pull_head message =
  match Wire.get "type" message with
  | Some (Wire.String "pull/ok") ->
      Option.bind (Wire.get "head-t" message) Db_sync_coerce.journal_position_opt
  | _ -> None

(* update-latest-remote-state! *)
let update_latest_remote_state repo (message : Wire.t)
    : bool * int option =
  let message_type =
    match Wire.get "type" message with
    | Some (Wire.String s) -> s
    | _ -> ""
  in
  let remote_tx = Wire.get "t" message in
  let remote_checksum = Wire.get "checksum" message in
  let latest_remote_tx = Sync_apply.latest_remote_tx repo in
  let authoritative =
    message_type = "hello" || message_type = "changed"
  in
  let remote_tx_n =
    match pull_head message with
    | Some _ as head -> head
    | None -> Option.bind remote_tx Db_sync_coerce.journal_position_opt
  in
  let stale_remote_tx =
    match (remote_tx_n, latest_remote_tx) with
    | Some r, Some l -> r < l && not authoritative
    | _ -> false
  in
  (match remote_tx_n with
   | Some r when not stale_remote_tx ->
       Hashtbl.replace Sync_apply.repo_latest_remote_tx repo r;
       (match remote_checksum with
        | Some (Wire.String c) ->
            Hashtbl.replace Sync_apply.repo_latest_remote_checksum repo c
        | Some Wire.Nil ->
            Hashtbl.remove Sync_apply.repo_latest_remote_checksum repo
        | _ when latest_remote_tx <> Some r ->
            Hashtbl.remove Sync_apply.repo_latest_remote_checksum repo
        | _ -> ())
   | _ -> ());
  (stale_remote_tx, latest_remote_tx)

let validate_local_tx repo (message : Wire.t) (local_tx : int option) =
  let message_type =
    match Wire.get "type" message with
    | Some (Wire.String s) -> s
    | _ -> ""
  in
  if List.mem message_type
       [ "hello"; "tx/batch/ok"; "pull/ok"; "changed"; "tx/reject" ] then
    let valid =
      match local_tx with
      | Some n -> n >= 0
      | None -> false
    in
    if not valid then
      raise
        (Sync_util.ex_info "Invalid local tx"
           [ Wire.keyword "repo", Wire.String repo
           ; Wire.keyword "message-type", Wire.String message_type
           ; Wire.keyword "local-tx"
           , (match local_tx with
              | Some n -> Wire.Int n
              | None -> Wire.Nil) ])

let handle_journal_ok
      ~on_finished
      ~typ
      repo
      (client : Sync_state.client)
      (local_tx : int option)
      (remote_tx : Wire.t)
      (remote_checksum : Wire.t option)
      (message : Wire.t)
  : unit Db_worker_effect.t
  =
  (* cljs (> remote-tx local-tx) throws on a missing/nil :t before the
     branch is entered *)
  let remote_tx_n = require_position remote_tx (context ~repo ~typ ()) in
  let local_tx_n = Option.value local_tx ~default:0 in
  let head = pull_head message in
  let request_next covered =
    match Sync_apply.latest_remote_tx repo with
    | Some latest when latest > covered -> request_pull client covered
    | _ -> ()
  in
  if remote_tx_n <= local_tx_n
  then (
    on_finished ();
    if Option.is_some head then request_next local_tx_n;
    if remote_tx_n = local_tx_n
    then (
      if typ = "tx/batch/ok"
      then
        verify_sync_checksum
          repo
          client
          local_tx_n
          remote_tx_n
          remote_checksum
          (context ~repo ~typ ());
      Sync_apply.enqueue_flush_pending repo client);
    Db_worker_effect.pure ())
  else
    let socket = client.ws in
    let generation = !(client.conn_gen) in
    Db_worker_effect.catch
      (Db_worker_effect.pure ()
       >>= fun () ->
       let txs = Wire.get "txs" message in
       (match txs with
        | Some t -> require_seq t (context ~repo ~typ ~field:"txs" ())
        | None -> require_seq Wire.Nil (context ~repo ~typ ~field:"txs" ()));
       let invalid_window () =
         fail_fast "db-sync/invalid-journal-window" (context ~repo ~typ ~field:"txs" ())
       in
       let covered_t = ref local_tx_n in
       let rows =
         seq_items (Option.get txs)
         |> List.filter (fun row ->
           match Wire.get "t" row with
           | Some (Wire.Int t) when t >= 0 && t <= local_tx_n -> false
           | Some (Wire.Int t) when t <= remote_tx_n && t = !covered_t + 1 ->
               covered_t := t;
               true
           | _ -> invalid_window ())
       in
       if !covered_t <> remote_tx_n then invalid_window ();
       let remote_txs =
         rows
         |> List.map (fun data ->
           let tx_data =
             parse_transit
               (Option.value (Wire.get "tx" data) ~default:Wire.Nil)
               (context ~repo ~typ ())
           in
           Wire.Map
             (List.filter_map
                Fun.id
                [ Option.map (fun t -> Wire.keyword "t", t) (Wire.get "t" data)
                ; (match Wire.get "outliner-op" data with
                   | Some o -> Some (Wire.keyword "outliner-op", o)
                   | None -> None)
                ; (match Wire.get "tx-id" data with
                   | Some id -> Some (Wire.keyword "tx-id", id)
                   | None -> None)
                ; Some (Wire.keyword "tx-data", tx_data)
                ]))
       in
       let journal =
         Sync_state.with_graph_access (fun () ->
             Sync_replay.journal_target repo client ~first:local_tx_n ~last:remote_tx_n)
       in
       (* After a crash the saved graph may already cover the whole page.
          Its checkpoint must still fit within the advertised server head. *)
       (match journal.window with
        | Some window when window.applied < local_tx_n
                           || window.applied > Option.value head ~default:remote_tx_n ->
            invalid_window ()
        | _ -> ());
       (match remote_txs with
        | [] -> Db_worker_effect.pure true
        | _ ->
          (match Worker_state.datascript_conn repo with
           | Some conn ->
             (try
                Db_worker_effect.pure
                  (Sync_deps.require
                     "graph_e2ee"
                     Sync_deps.graph_e2ee
                     (Datascript.Conn.db conn))
              with
              | e -> Db_worker_effect.error e)
           | None -> Db_worker_effect.pure false)
          >>= fun graph_e2ee ->
          Sync_deps.require "ensure_graph_aes_key" Sync_deps.ensure_graph_aes_key repo None
          >>= fun aes_key ->
          (if graph_e2ee && aes_key = Wire.Nil
           then fail_fast "db-sync/missing-field" (context ~repo ~typ ~field:"aes-key" ());
           match aes_key with
           | Wire.Nil -> Db_worker_effect.pure remote_txs
           | _ ->
             Db_worker_effect.all
               (List.map
                  (fun remote_tx ->
                     let tx_data = Wire.get "tx-data" remote_tx in
                     match tx_data with
                     | Some td ->
                       Sync_deps.require
                         "decrypt_tx_data"
                         Sync_deps.decrypt_tx_data
                         (match aes_key with
                          | Wire.String s -> s
                          | Wire.Binary b -> b
                          | _ -> "")
                         (seq_items td)
                       >>= fun tx_data' ->
                       Db_worker_effect.pure
                         (Wire.Map
                            (List.map
                               (fun (k, v) ->
                                  if k = Wire.keyword "tx-data"
                                  then k, Wire.Array tx_data'
                                  else k, v)
                               (Wire.as_map remote_tx)))
                     | None -> Db_worker_effect.pure remote_tx)
                  remote_txs))
          >>= fun remote_txs' ->
          Db_worker_effect.catch
            (Sync_replay.apply_remote_txs ~journal ~prune_receipts:(Option.is_none head)
               repo client remote_txs' >>= fun () -> Db_worker_effect.pure true)
            (fun e ->
               Worker_log.error
                 "apply-remote-tx"
                 [ "repo", repo; "error", Printexc.to_string e ];
               match e with
               | Sync_replay.Journal_missing_block _ when typ = "pull/ok" ->
                   Sync_state.with_graph_access (fun () ->
                       if Sync_replay.journal_target_is_current repo client journal
                          && Option.equal Sync_state.same_ws_endpoint socket client.ws
                          && Sync_client_op.get_local_tx repo = Some local_tx_n
                       then begin
                         (* The pull delivered its page. Its deadline must not
                            close the socket while the snapshot is downloading. *)
                         on_finished ();
                         let repair = Sync_deps.require "repair_confirmed_base"
                             Sync_deps.repair_confirmed_base in
                         repair ~through:remote_tx_n repo client
                       end else Db_worker_effect.pure ())
                   >>= fun () -> Db_worker_effect.pure false
               | _ -> Db_worker_effect.error e))
       >>= fun applied ->
       if applied then
         Sync_state.with_graph_access (fun () ->
             if Sync_replay.journal_target_is_current repo client journal then begin
               on_finished ();
               (* Pull again if the server head moved while this page was in flight. *)
               request_next remote_tx_n;
               broadcast_rtc_state client;
               verify_sync_checksum repo client remote_tx_n remote_tx_n remote_checksum (context ~repo ~typ ());
               Sync_apply.enqueue_flush_pending repo client;
               Sync_util.clear_last_sync_error client
             end);
       Db_worker_effect.pure ())
      (fun error ->
         Sync_state.with_graph_access (fun () ->
             (* An idle server has no reason to send the failed page again.
                Reconnect with backoff; hello pulls from the durable cursor. *)
             if !(client.conn_gen) = generation
                && Option.equal Sync_state.same_ws_endpoint socket client.ws
             then begin
               Sync_util.set_last_sync_error client error;
               match typ, socket with
               | "pull/ok", Some ws when ws_open ws -> Sync_state.ws_endpoint_close ws
               | "tx/batch/ok", _ ->
                   on_finished ();
                   request_pull client local_tx_n;
                   Db_worker_effect.pure ()
               | _ -> Db_worker_effect.pure ()
             end else Db_worker_effect.pure ()))

let handle_pull_ok repo (client : Sync_state.client) local_tx remote_tx remote_checksum message =
  let request = !(client.pending_journal_request) in
  let on_finished () =
    (* Receiving a page does not end the request while decryption or
       application can still block it. Leave any newer request alone. *)
    if !(client.pending_journal_request) == request then Sync_state.clear_pending_pull client
  in
  handle_journal_ok ~on_finished ~typ:"pull/ok" repo client local_tx remote_tx remote_checksum message

let handle_tx_batch_ok repo (client : Sync_state.client) remote_tx remote_checksum message
  =
  let remote_n = require_position remote_tx (context ~repo ~typ:"tx/batch/ok" ()) in
  let before = Option.value (Wire.get "t-before" message) ~default:Wire.Nil in
  let before_n =
    require_position before (context ~repo ~typ:"tx/batch/ok" ~field:"t-before" ())
  in
  if before_n > remote_n
  then
    fail_fast
      "db-sync/invalid-field"
      (context ~repo ~typ:"tx/batch/ok" ~field:"t-before" ());
  let local_tx = Sync_client_op.get_local_tx repo in
  let local_n = Option.get local_tx in
  let needs_journal =
    local_n < remote_n && Wire.get "txs" message = Some (Wire.Array [])
  in
  let request = !(client.upload_request) in
  let stale_request =
    match request with
    | Some request -> remote_n <= local_n && request.t_before <> Some before_n
    | None -> false
  in
  let on_finished () =
    if not stale_request && !(client.upload_request) == request then begin
      ignore (Sync_apply.clear_upload_response_timeout client);
      client.inflight := [];
      broadcast_rtc_state client
    end
  in
  if local_n < before_n || needs_journal then begin
    (* Catch-up takes over the deadline when the ACK cannot cover the graph.
       The outbox is retired by journal receipts in either case. *)
    on_finished ();
    request_pull client local_n;
    Db_worker_effect.pure ()
  end else
    handle_journal_ok ~on_finished ~typ:"tx/batch/ok" repo client local_tx remote_tx
      remote_checksum message

let handle_changed repo (client : Sync_state.client) (local_tx : int option)
    (remote_tx : Wire.t) =
  let remote_tx_n = require_position remote_tx (context ~repo ~typ:"changed" ()) in
  broadcast_rtc_state client;
  match local_tx with
  | Some l when l < remote_tx_n -> request_pull client l
  | _ -> ()

(* Return journal application effects for both pull and upload responses so
   the receive queue waits for decryption and replay before the next message. *)
let handle_message_effect repo (client : Sync_state.client) (raw : string)
    : unit Db_worker_effect.t =
  let message =
    match Sync_transport.parse_message raw with
    | Some m -> Sync_transport.coerce_ws_server_message m
    | None -> None
  in
  match message with
  | Some (Wire.Map _ as message) -> (
      let local_tx = Sync_client_op.get_local_tx repo in
      let remote_tx = Option.value (Wire.get "t" message) ~default:Wire.Nil in
      let remote_checksum = Wire.get "checksum" message in
      validate_local_tx repo message local_tx;
      ignore (update_latest_remote_state repo message);
      match Wire.get "type" message with
      | Some (Wire.String "hello") ->
          Db_worker_effect.pure
            (handle_hello repo client local_tx remote_tx remote_checksum)
      | Some (Wire.String "online-users") ->
          Db_worker_effect.pure (handle_online_users repo client message)
      | Some (Wire.String "presence") ->
          Db_worker_effect.pure (handle_presence client message)
      | Some (Wire.String "tx/batch/ok") ->
          handle_tx_batch_ok repo client remote_tx remote_checksum message
      | Some (Wire.String "pull/ok") ->
          handle_pull_ok repo client local_tx remote_tx remote_checksum message
      | Some (Wire.String "changed") ->
          Db_worker_effect.pure
            (handle_changed repo client local_tx remote_tx)
      | Some (Wire.String "tx/reject") ->
          Db_worker_effect.pure
            (handle_tx_reject repo client message local_tx)
      | Some (Wire.String "pong") -> Db_worker_effect.pure ()
      | Some (Wire.String typ) ->
          fail_fast "db-sync/invalid-field"
            (context ~repo ~typ ())
      | _ -> fail_fast "db-sync/invalid-field" (context ~repo ~typ:"" ()))
  | _ -> fail_fast "db-sync/response-parse-failed"
           (context ~repo ~typ:"" ~field:"raw" ())

let handle_message repo (client : Sync_state.client) (raw : string) : unit =
  Db_worker_effect.async (fun () -> handle_message_effect repo client raw)

(* frontend.worker.sync.handle-message — WebSocket message handlers. *)

open Db_worker_effect.Infix

module Sync_msg = Db_sync_coerce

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

let update_online_users (client : Sync_state.client)
    (users : Sync_msg.user_presence_message list) =
  Sync_presence.update_online_users ~broadcast:broadcast_rtc_state client users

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

let seq_items (value : Wire.t) : Wire.t list =
  match value with
  | Wire.Array l | Wire.List l | Wire.Set l -> l
  | _ -> []

let parse_transit (raw : string) (context : Wire.t) : Wire.t =
  Sync_transport.parse_transit "db-sync/response-parse-failed"
    (Wire.as_map context) raw

let request_pull (client : Sync_state.client) (since : int) : unit =
  match client.ws with
  | Some ws when ws_open ws && not (Sync_state.awaiting_hello client) ->
      let snapshot = Sync_state.connection_snapshot_for_endpoint client ws in
      enqueue_send_task client (fun () ->
          Sync_state.with_graph_access (fun () ->
              let on_request_socket = Sync_state.connection_snapshot_current client snapshot in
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
  && !(client.upload_request) = None

let checksum_compare_ready repo (client : Sync_state.client) local_t remote_t =
  synced_checksum_ready repo client local_t remote_t
  && Sync_client_op.get_local_checksum repo <> None

let verify_sync_checksum repo (client : Sync_state.client) local_tx remote_tx
    (remote_checksum : string option) (context : Wire.t) =
  if !Sync_state.dev_or_test then
    match remote_checksum with
    | Some remote_checksum ->
        if checksum_compare_ready repo client local_tx remote_tx then
          let local_checksum = Sync_client_op.get_local_checksum repo in
          let local_w =
            match local_checksum with
            | Some s -> Wire.String s
            | None -> Wire.Nil
          in
          if local_checksum <> Some remote_checksum then begin
            let mismatch =
              Wire.Map
                (Wire.as_map context
                 @ [ Wire.keyword "type", Wire.keyword "db-sync/checksum-mismatch"
                   ; Wire.keyword "repo", Wire.String repo
                   ; Wire.keyword "local-tx", Wire.Int local_tx
                   ; Wire.keyword "remote-tx", Wire.Int remote_tx
                   ; Wire.keyword "local-checksum", local_w
                   ; Wire.keyword "remote-checksum", Wire.String remote_checksum ])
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
    | None -> ()

let handle_tx_reject repo (client : Sync_state.client)
    (message : Sync_msg.tx_reject_message) (local_tx : int option) =
  let reason = message.Sync_msg.tx_reject_reason in
  let remote_position = message.Sync_msg.tx_reject_position in
  let success_tx_ids = message.Sync_msg.tx_reject_success_tx_ids in
  let failed_tx_id = message.Sync_msg.tx_reject_failed_tx_id in
  let missing_block_uuids = message.Sync_msg.tx_reject_missing_block_uuids in
  let missing_block =
    match missing_block_uuids with
    | Some (_ :: _) -> true
    | _ -> false
  in
  let needs_prefix = missing_block &&
    match local_tx, remote_position with
    | Some local, Some remote -> local < remote
    | _ -> false
  in
  (* Catch up a partially accepted batch before preparing the rejected edit again.
     At the same cursor, a confirmed checksum difference needs snapshot repair. *)
  let retryable = message.Sync_msg.tx_reject_retryable = Some true
    || (missing_block && remote_position = local_tx
        && Sync_apply.confirmed_base_mismatch repo)
  in
  let permanent = not (retryable || needs_prefix) in
  let request = Sync_apply.awaiting_upload_response client in
  if reason = Sync_msg.Reject_stale then begin
    if Option.is_some request then Sync_apply.finish_upload_request client;
    request_pull client (Option.value local_tx ~default:0)
  end else begin
    if Option.is_some request && not retryable then Sync_apply.finish_upload_request client;
    let entries = Option.fold ~none:[]
        ~some:(fun (request : Sync_state.upload_request) -> request.entries) request in
    let successful_tx_ids =
      Option.value success_tx_ids ~default:[]
      |> List.filter (fun id -> List.mem_assoc id entries)
    in
    let failed_entry =
      Option.bind failed_tx_id (fun wire_id ->
          Option.map (fun parent -> wire_id, parent) (List.assoc_opt wire_id entries))
    in
    let data =
      Option.map
        (fun raw -> parse_transit raw
            (context ~repo ~typ:"tx/reject" ~field:"data" ()))
        message.Sync_msg.tx_reject_data
    in
    let uuid_array ids = Wire.Array (List.map (fun id -> Wire.Uuid id) ids) in
    let rejected_data =
      Wire.Map
        (List.filter_map Fun.id
           [ Some (Wire.keyword "type", Wire.keyword "db-sync/tx-rejected")
           ; Some (Wire.keyword "repo", Wire.String repo)
           ; Some (Wire.keyword "message-type", Wire.String "tx/reject")
           ; Some
               ( Wire.keyword "reason"
               , Wire.String (Sync_msg.string_of_tx_reject_reason reason) )
           ; (match remote_position with
              | Some t -> Some (Wire.keyword "t", Wire.Int t)
              | None -> None)
           ; (match successful_tx_ids with
              | [] -> None
              | ids ->
                  Some
                    ( Wire.keyword "success-tx-ids"
                    , uuid_array ids ))
           ; (match failed_entry with
              | Some (id, _) -> Some (Wire.keyword "failed-tx-id", Wire.Uuid id)
              | None -> None)
           ; (match missing_block_uuids with
              | Some ids -> Some (Wire.keyword "missing-block-uuids", uuid_array ids)
              | None -> None)
           ; (match message.Sync_msg.tx_reject_error_detail with
              | Some detail -> Some (Wire.keyword "error-detail", Wire.String detail)
              | None -> None)
           ; (* cljs assoc :retryable verbatim whenever the server sends it —
                the rejection detail is diagnostic, distinct from the effective
                retry decision computed above *)
             (match message.Sync_msg.tx_reject_retryable with
              | Some retryable_flag ->
                  Some (Wire.keyword "retryable", Wire.Bool retryable_flag)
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
      Sync_apply.fail_pending_txs repo (List.map snd entries);
    if retryable then
      (* Keep the rejected entry and its dependents in the outbox.
         Reconnect backoff prevents a reject/pull/upload retry loop. *)
      Sync_apply.close_upload_socket client
    else request_pull client (Option.value local_tx ~default:0);
    broadcast_rtc_state client;
    Sync_log_and_state.add_rtc_log "rtc.log/tx-rejected" rejected_data;
    fail_fast "db-sync/tx-rejected" rejected_data
  end

let handle_hello repo (client : Sync_state.client) local_tx remote_tx_n
    remote_checksum =
  Sync_state.clear_journal_request client;
  (* A hello proves that the current account can still see this graph. The
     durable account identity lets a later offline absence probe distinguish
     deletion from merely signing into a different account. *)
  (match get_user_uuid () with
   | Some user -> Sync_client_op.update_sync_user repo user
   | None -> ());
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
  (match client.Sync_state.graph_id with
   | Some graph_id -> Sync_assets.resume_pending_snapshot_assets repo graph_id
   | None -> ());
  Worker_log.info "db-sync/handle-hello"
    [ ("empty-inflight?", string_of_bool (!(client.upload_request) = None))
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

let handle_presence (client : Sync_state.client) ~user_id ~editing_block_uuid =
  let own = get_user_uuid () = Some user_id in
  if not own then update_user_presence client user_id editing_block_uuid

let server_message_type (message : Sync_msg.server_message) : string =
  match message with
  | Sync_msg.Hello _ -> "hello"
  | Sync_msg.Online_users _ -> "online-users"
  | Sync_msg.Presence _ -> "presence"
  | Sync_msg.Pull_ok _ -> "pull/ok"
  | Sync_msg.Tx_batch_ok _ -> "tx/batch/ok"
  | Sync_msg.Changed _ -> "changed"
  | Sync_msg.Tx_reject _ -> "tx/reject"
  | Sync_msg.Pong -> "pong"
  | Sync_msg.Server_error _ -> "error"

let server_message_position (message : Sync_msg.server_message) : int option =
  match message with
  | Sync_msg.Hello { hello_position; _ } -> Some hello_position
  | Sync_msg.Pull_ok page ->
      (match page.Sync_msg.journal_page_head_position with
       | Some head -> Some head
       | None -> Some page.Sync_msg.journal_page_position)
  | Sync_msg.Tx_batch_ok batch -> Some batch.Sync_msg.tx_batch_position
  | Sync_msg.Changed { changed_position } -> Some changed_position
  | Sync_msg.Tx_reject reject -> reject.Sync_msg.tx_reject_position
  | Sync_msg.Online_users _ | Sync_msg.Presence _ | Sync_msg.Pong
  | Sync_msg.Server_error _ ->
      None

let server_message_checksum (message : Sync_msg.server_message) : string option =
  match message with
  | Sync_msg.Hello { hello_checksum; _ } -> hello_checksum
  | Sync_msg.Pull_ok page -> page.Sync_msg.journal_page_checksum
  | Sync_msg.Tx_batch_ok batch -> batch.Sync_msg.tx_batch_checksum
  | Sync_msg.Tx_reject reject -> reject.Sync_msg.tx_reject_checksum
  | Sync_msg.Online_users _ | Sync_msg.Presence _ | Sync_msg.Changed _
  | Sync_msg.Pong | Sync_msg.Server_error _ ->
      None

(* update-latest-remote-state! *)
let update_latest_remote_state repo (message : Sync_msg.server_message)
    : bool * int option =
  let message_type = server_message_type message in
  let latest_remote_tx = Sync_apply.latest_remote_tx repo in
  let authoritative =
    message_type = "hello" || message_type = "changed"
  in
  let remote_tx_n = server_message_position message in
  let stale_remote_tx =
    match (remote_tx_n, latest_remote_tx) with
    | Some r, Some l -> r < l && not authoritative
    | _ -> false
  in
  (match remote_tx_n with
   | Some r when not stale_remote_tx ->
       Hashtbl.replace Sync_apply.repo_latest_remote_tx repo r;
       (match server_message_checksum message with
        | Some checksum ->
            Hashtbl.replace Sync_apply.repo_latest_remote_checksum repo checksum
        | None when latest_remote_tx <> Some r ->
            Hashtbl.remove Sync_apply.repo_latest_remote_checksum repo
        | _ -> ())
   | _ -> ());
  (stale_remote_tx, latest_remote_tx)

let validate_local_tx repo (message : Sync_msg.server_message)
    (local_tx : int option) =
  let message_type = server_message_type message in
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
      (page : Sync_msg.journal_page_message)
  : unit Db_worker_effect.t
  =
  let remote_tx_n = page.Sync_msg.journal_page_position in
  let remote_checksum = page.Sync_msg.journal_page_checksum in
  let local_tx_n = Option.value local_tx ~default:0 in
  let head = page.Sync_msg.journal_page_head_position in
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
    let snapshot = Sync_state.capture_connection_snapshot client in
    Db_worker_effect.catch
      (Db_worker_effect.pure ()
       >>= fun () ->
       let invalid_window () =
         fail_fast "db-sync/invalid-journal-window" (context ~repo ~typ ~field:"txs" ())
       in
       let covered_t = ref local_tx_n in
       let rows =
         page.Sync_msg.journal_page_txs
         |> List.filter (fun row ->
           let t = row.Sync_msg.journal_tx_position in
           if t <= local_tx_n then false
           else if t <= remote_tx_n && t = !covered_t + 1 then begin
             covered_t := t;
             true
           end else invalid_window ())
       in
       if !covered_t <> remote_tx_n then invalid_window ();
       let remote_txs =
         rows
         |> List.map (fun entry ->
           let tx_data =
             parse_transit entry.Sync_msg.journal_tx_payload (context ~repo ~typ ())
           in
           Wire.Map
             (List.filter_map
                Fun.id
                [ Some (Wire.keyword "t", Wire.Int entry.Sync_msg.journal_tx_position)
                ; (match entry.Sync_msg.journal_tx_outliner_op with
                   | Some op -> Some (Wire.keyword "outliner-op", Wire.Keyword op)
                   | None -> None)
                ; (match entry.Sync_msg.journal_tx_id with
                   | Some id -> Some (Wire.keyword "tx-id", Wire.Uuid id)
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
                          && Sync_state.connection_snapshot_current client snapshot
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
               Sync_util.clear_last_sync_error client;
               Sync_apply.enqueue_flush_pending repo client
             end);
       Db_worker_effect.pure ())
      (fun error ->
         Sync_state.with_graph_access (fun () ->
             (* An idle server has no reason to send the failed page again.
                Reconnect with backoff; hello pulls from the durable cursor. *)
             if Sync_state.connection_snapshot_current client snapshot then begin
               Sync_util.set_last_sync_error client error;
               match typ, socket with
               | "pull/ok", Some ws when ws_open ws -> Sync_state.ws_endpoint_close ws
               | "tx/batch/ok", _ ->
                   on_finished ();
                   request_pull client local_tx_n;
                   Db_worker_effect.pure ()
               | _ -> Db_worker_effect.pure ()
             end else Db_worker_effect.pure ()))

let handle_pull_ok repo (client : Sync_state.client) local_tx
    (page : Sync_msg.journal_page_message) =
  let request = !(client.pending_journal_request) in
  let on_finished () =
    (* Receiving a page does not end the request while decryption or
       application can still block it. Leave any newer request alone. *)
    if !(client.pending_journal_request) == request then Sync_state.clear_pending_pull client
  in
  handle_journal_ok ~on_finished ~typ:"pull/ok" repo client local_tx page

let handle_tx_batch_ok repo (client : Sync_state.client)
    (batch : Sync_msg.tx_batch_ok_message) =
  let remote_n = batch.Sync_msg.tx_batch_position in
  let before_n = batch.Sync_msg.tx_batch_t_before in
  if before_n > remote_n
  then
    fail_fast
      "db-sync/invalid-field"
      (context ~repo ~typ:"tx/batch/ok" ~field:"t-before" ());
  let local_tx = Sync_client_op.get_local_tx repo in
  let local_n = Option.get local_tx in
  let needs_journal =
    local_n < remote_n && batch.Sync_msg.tx_batch_txs = []
  in
  let request = Sync_apply.awaiting_upload_response client in
  let on_finished () =
    match request with
    | Some sent when sent.t_before = Some before_n
                     && Sync_apply.awaiting_upload_response client == request ->
        Sync_apply.finish_upload_request client;
        broadcast_rtc_state client
    | _ -> ()
  in
  if local_n < before_n || needs_journal then begin
    (* Catch-up takes over the deadline when the ACK cannot cover the graph.
       The outbox is retired by journal receipts in either case. *)
    on_finished ();
    request_pull client local_n;
    Db_worker_effect.pure ()
  end else
    handle_journal_ok ~on_finished ~typ:"tx/batch/ok" repo client local_tx
      (Sync_msg.journal_page_of_tx_batch batch)

let handle_changed (client : Sync_state.client) (local_tx : int option)
    remote_tx_n =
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
  | Some message -> (
      let local_tx = Sync_client_op.get_local_tx repo in
      validate_local_tx repo message local_tx;
      ignore (update_latest_remote_state repo message);
      match message with
      | Sync_msg.Hello { hello_position; hello_checksum } ->
          Db_worker_effect.pure
            (handle_hello repo client local_tx hello_position hello_checksum)
      | Sync_msg.Online_users { online_user_entries } ->
          Db_worker_effect.pure (update_online_users client online_user_entries)
      | Sync_msg.Presence { presence_user_id; presence_editing_block_uuid } ->
          Db_worker_effect.pure
            (handle_presence client ~user_id:presence_user_id
               ~editing_block_uuid:presence_editing_block_uuid)
      | Sync_msg.Tx_batch_ok batch ->
          handle_tx_batch_ok repo client batch
      | Sync_msg.Pull_ok page ->
          handle_pull_ok repo client local_tx page
      | Sync_msg.Changed { changed_position } ->
          Db_worker_effect.pure
            (handle_changed client local_tx changed_position)
      | Sync_msg.Tx_reject reject ->
          Db_worker_effect.pure
            (handle_tx_reject repo client reject local_tx)
      | Sync_msg.Pong -> Db_worker_effect.pure ()
      | Sync_msg.Server_error _ ->
          fail_fast "db-sync/invalid-field"
            (context ~repo ~typ:"error" ()))
  | None -> fail_fast "db-sync/response-parse-failed"
              (context ~repo ~typ:"" ~field:"raw" ())

let handle_message repo (client : Sync_state.client) (raw : string) : unit =
  Db_worker_effect.async (fun () -> handle_message_effect repo client raw)

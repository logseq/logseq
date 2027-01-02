(* frontend.worker.sync — db-sync client engine: ws lifecycle, reconnect,
   stale-kill loop, and the public API surface used by the thread endpoints. *)

open Datascript
open Db_worker_effect.Infix


let reconnect_base_delay_ms = 1000
let reconnect_max_delay_ms = 30000
let reconnect_jitter_ms = 250
let ws_stale_kill_interval_ms = 60_000
let ws_stale_timeout_ms = 600_000
let journal_response_timeout_ms = 120_000
let ws_connect_timeout_ms = 60_000

let fail_fast = Sync_util.fail_fast

type start_target =
  { st_repo : string
  ; st_graph_id : string option
  ; st_base : string
  ; st_auth : Sync_auth.auth_credentials
  }

(* Equal targets deduplicate concurrent starts. Storing the target object
   itself gives each restart a distinct identity, so a superseded or stopped
   in-flight start can cancel before it writes credentials or connects. *)
let start_inflight_target : start_target option ref = ref None

let same_start_target (a : start_target) (b : start_target) = a = b

let current_start_target target =
  match !start_inflight_target with
  | Some current -> current == target
  | None -> false

let current_client repo : Sync_state.client option =
  Sync_presence.current_client repo

let status repo : Wire.t option = Sync_apply.sync_counts repo

(* cljs graph-remote? — the stored checksum is kept only on a graph that
   syncs, marked by upload/download via :logseq.kv/graph-remote? *)
let graph_remote (db : db) : bool =
  Ldb.get_key_value db "logseq.kv/graph-remote?" = Some (Bool true)

(* update-local-sync-checksum! *)
let update_local_sync_checksum repo (tx_report : tx_report) : unit =
  if
    Sync_state.has_client_ops_conn repo && graph_remote tx_report.db_after
  then begin
    (* Use deltas only with an anchor covering the input graph image. *)
    let current_checksum =
      if graph_remote tx_report.db_before
         && Sync_client_op.has_current_checksum_format repo
         && Sync_client_op.get_local_checksum_covered_tx repo = Some tx_report.db_before.max_tx
      then
        Sync_client_op.get_local_checksum repo
      else None
    in
    let new_checksum =
      try
        match current_checksum with
        | None -> Db_sync_checksum.recompute_checksum tx_report.db_after
        | Some checksum ->
          Db_sync_checksum.update_checksum checksum
            ~db_before:tx_report.db_before ~db_after:tx_report.db_after
            ~tx_data:tx_report.tx_data
      with Invalid_argument _ ->
        (* the delta path can hit attrs the tx dropped from the schema
           (an attr-entity churn strips :db/index off its spec, then
           every ~a/~v index access throws). The checksum is a pure
           function of the db image, so recompute it. *)
        let recomputed = Db_sync_checksum.recompute_checksum tx_report.db_after in
        Worker_log.warn "db-sync/checksum-healed-after-schema-churn"
          [ "repo", repo
          ; "tx-count", string_of_int (List.length tx_report.tx_data) ];
        recomputed
    in
    (match Runtime_env.env "LOGSEQ_CHECKSUM_ASSERT" with
     | Some "1" ->
         let recomputed =
           Db_sync_checksum.recompute_checksum tx_report.db_after
         in
         if new_checksum <> recomputed then begin
           Worker_log.error "db-sync/checksum-incremental-drift"
             [ "repo", repo
             ; "current-checksum", Option.value current_checksum ~default:""
             ; "incremental-checksum", new_checksum
             ; "recomputed-checksum", recomputed
             ; "tx-count", string_of_int (List.length tx_report.tx_data) ];
           raise
             (Sync_util.ex_info "Incremental checksum drift"
              [ Wire.keyword "repo", Wire.String repo
              ; ( Wire.keyword "current-checksum"
                , match current_checksum with
                  | Some c -> Wire.String c
                  | None -> Wire.Nil )
              ; Wire.keyword "incremental-checksum", Wire.String new_checksum
              ; Wire.keyword "recomputed-checksum", Wire.String recomputed
              ; Wire.keyword "tx-count", Wire.Int (List.length tx_report.tx_data) ])
         end
     | _ -> ());
    Sync_client_op.update_local_checksum repo new_checksum
      tx_report.db_after.max_tx
  end

(* cljs reconcile-local-checksum! — heals a checksum left stale when a
   commit's checksum write never landed: the checksum is stored
   post-commit in the client-ops sqlite file, separate from the graph
   store, so process death between the two writes drops it. The stored
   covered commit is compared with the reopened db's :max-tx; a
   mismatch means commits were missed and the checksum is recomputed. *)
let reconcile_local_checksum repo conn =
  if Sync_state.has_client_ops_conn repo
     && graph_remote (Datascript.db conn)
  then begin
    let checksum = Sync_client_op.get_local_checksum repo in
    let covered_tx = Sync_client_op.get_local_checksum_covered_tx repo in
    let current_tx = (Datascript.db conn).max_tx in
    let legacy_recycle_checksum = Sync_client_op.has_legacy_recycle_checksum repo in
    if legacy_recycle_checksum
       || covered_tx <> Some current_tx
       || not (Sync_client_op.has_current_checksum_format repo)
       || not (Option.exists Db_sync_checksum.valid_checksum checksum)
    then begin
      let recomputed = Db_sync_checksum.recompute_checksum (Datascript.db conn) in
      if Some recomputed <> checksum then
        Worker_log.info "db-sync/checksum-healed-on-open"
          [ "repo", repo
          ; "stored-checksum", Option.value checksum ~default:""
          ; "recomputed-checksum", recomputed
          ; "current-tx", string_of_int current_tx ];
      if legacy_recycle_checksum then
        Sync_client_op.replace_legacy_recycle_checksum repo recomputed current_tx
      else Sync_client_op.update_local_checksum repo recomputed current_tx
    end
  end

let broadcast_rtc_state (client : Sync_state.client option) : unit =
  Sync_apply.broadcast_rtc_state client

let broadcast_rtc_state_client (client : Sync_state.client) : unit =
  broadcast_rtc_state (Some client)

let set_ws_state (client : Sync_state.client)
    (ws_state : Sync_state.ws_state) : unit =
  Sync_presence.set_ws_state ~broadcast:broadcast_rtc_state_client client
    ws_state

let update_online_users (client : Sync_state.client)
    (users : Db_sync_coerce.user_presence_message list) : unit =
  Sync_presence.update_online_users ~broadcast:broadcast_rtc_state_client
    client users

let ws_base_url () : string option =
  Sync_auth.ws_base_url (Worker_state.db_sync_config ())

let auth_token = Sync_util.auth_token

let id_token_expired = Sync_auth.id_token_expired

let resolve_ws_token = Sync_auth.resolve_ws_token

let ensure_client_graph_uuid repo (graph_id : string) : unit =
  if graph_id <> "" then
    Sync_client_op.update_graph_uuid repo (Some graph_id)

let client_op_ready repo : bool =
  Sync_state.has_client_ops_conn repo
  && (Sync_client_op.get_local_tx repo <> None || Sync_client_op.snapshot_publication repo <> None)

let reconnect_delay_ms attempt : int =
  Sync_transport.reconnect_delay_ms attempt ~base_delay_ms:reconnect_base_delay_ms
    ~max_delay_ms:reconnect_max_delay_ms ~jitter_ms:reconnect_jitter_ms

let clear_reconnect_timer (reconnect : Sync_state.reconnect_state ref) : unit =
  match (!reconnect).timer with
  | Some timer ->
      Timers.clear timer;
      reconnect := { (!reconnect) with Sync_state.timer = None }
  | None -> ()

let reset_reconnect (client : Sync_state.client) : unit =
  clear_reconnect_timer client.reconnect;
  client.reconnect := { attempt = 0; timer = None }

let clear_stale_ws_loop_timer (client : Sync_state.client) : unit =
  match !(client.stale_kill_timer) with
  | Some timer ->
      Timers.clear timer;
      client.stale_kill_timer := None
  | None -> ()

let clear_repair_retry_timer (client : Sync_state.client) : unit =
  match !(client.repair_retry_timer) with
  | Some timer ->
      Timers.clear timer;
      client.repair_retry_timer := None
  | None -> ()

let touch_last_ws_message (client : Sync_state.client) : unit =
  client.last_ws_message_ts := Time.monotonic_now ()

let ready_state (ws : Sync_state.ws_endpoint) : int =
  Sync_state.ws_endpoint_ready_state ws

let ws_open (ws : Sync_state.ws_endpoint) : bool =
  Sync_transport.ws_open ws

let send (ws : Sync_state.ws_endpoint) (message : Wire.t)
    : unit Db_worker_effect.t =
  Sync_transport.send ws message

let next_connection_generation (client : Sync_state.client) =
  incr client.conn_gen;
  clear_repair_retry_timer client;
  Sync_apply.finish_upload_request client;
  (* A new socket starts with its own message queues. *)
  client.send_queue <- ref (Db_worker_effect.pure ());
  client.receive_queue <- ref (Db_worker_effect.pure ())

let enqueue_receive_message (client : Sync_state.client)
    (task : unit -> unit Db_worker_effect.t) : unit =
  let queue = client.receive_queue in
  let generation = !(client.conn_gen) in
  queue :=
    Db_worker_effect.catch !queue (fun _ -> Db_worker_effect.pure ())
    >>= fun () ->
    Db_worker_effect.catch
      (try task () with e -> Db_worker_effect.error e)
      (fun error ->
         Sync_state.with_graph_access (fun () ->
             if !(client.conn_gen) = generation then begin
               Sync_util.set_last_sync_error client error;
               Worker_log.error "db-sync/ws-handle-message-failed"
                 [ "repo", client.repo; "error", Printexc.to_string error ]
             end);
         Db_worker_effect.pure ())

(* update-presence! — editing-block-uuid forwarded verbatim (nil on the
   wire when unset) *)
let update_presence (editing_block_uuid : Wire.t) : unit =
  match !Sync_state.db_sync_client with
  | Some client -> (
      match client.ws with
      | Some ws ->
          Db_worker_effect.async (fun () ->
               send ws
                 (Wire.Map
                    [ Wire.keyword "type", Wire.String "presence"
                    ; Wire.keyword "editing-block-uuid", editing_block_uuid ]))
      | None -> ())
  | None -> ()

let ensure_client_state repo : Sync_state.client = Sync_state.new_client repo

let client_is_active client =
  Option.exists (fun current -> current == client) !Sync_state.db_sync_client

(* with-redefs seam for cljs platform/websocket-connect — the default is
   the runtime's own Web_socket implementation; tests substitute a stub. *)
let websocket_connect_fn :
    (url:string ->
     on_event:(Web_socket.event -> unit) ->
     Web_socket.t Db_worker_effect.t)
    ref =
  ref Web_socket.connect

let rec schedule_reconnect repo (client : Sync_state.client) (url : string)
    (reason : string) : unit =
  let reconnect = !(client.reconnect) in
  match reconnect.timer with
  | Some _ -> ()
  | None ->
      let delay = reconnect_delay_ms reconnect.attempt in
      let timeout_id =
        Timers.set_timeout delay (fun () ->
             Worker_log.info "db-sync/ws-reconnect"
               [ "repo", repo
               ; "db-sync-client-exists?"
               , string_of_bool (!Sync_state.db_sync_client <> None) ];
             client.reconnect := { (!(client.reconnect)) with timer = None };
             if client_is_active client then
               Db_worker_effect.async (fun () ->
                    let generation = !(client.conn_gen) in
                    let current () = client_is_active client in
                    Db_worker_effect.catch
                      (Db_worker_effect.pure () >>= fun () ->
                       Sync_auth.resolve_ws_token_guarded current >>= fun token ->
                       Sync_state.with_graph_access (fun () ->
                           if current () && !(client.conn_gen) = generation then
                             connect repo client url token >>= fun _ -> Db_worker_effect.pure ()
                           else Db_worker_effect.pure ()))
                      (fun error ->
                         if current () then begin
                           Worker_log.error "db-sync/ws-reconnect-failed"
                             [ "repo", repo; "error", Printexc.to_string error ];
                           schedule_reconnect repo client url "connect-failed"
                         end;
                         Db_worker_effect.pure ())))
      in
      client.reconnect :=
        { Sync_state.attempt = reconnect.attempt + 1
        ; timer = Some timeout_id };
      Worker_log.info "db-sync/ws-reconnect-scheduled"
        [ "repo", repo; "delay", string_of_int delay
        ; "attempt", string_of_int reconnect.attempt; "reason", reason ]

and attach_ws_handlers repo (client : Sync_state.client)
    (ws : Web_socket.t) (url : string) : unit =
  (* events delivered via Web_socket.connect on_event — see connect *)
  ignore (repo, client, ws, url)

(* cljs attach-ws-handlers! behavior lives inline in [connect] because the
   OCaml Web_socket spec delivers all events through a single on_event
   callback. *)

and close_stale_ws_loop ?(response_timeout_ms = journal_response_timeout_ms)
    (client : Sync_state.client) (ws : Sync_state.ws_endpoint) (url : string) : unit =
  clear_stale_ws_loop_timer client;
  let timer =
    Timers.set_interval ws_stale_kill_interval_ms (fun () ->
        Sync_state.with_graph_access (fun () ->
            if client_is_active client && Option.exists (Sync_state.same_ws_endpoint ws) client.ws then begin
              let state = ready_state ws in
              let now = Time.monotonic_now () in
              let stale_ms = Time.diff_monotonic_ms !(client.last_ws_message_ts) now in
              match !(client.pending_journal_request) with
              | _ when state = 0 && stale_ms >= float_of_int ws_connect_timeout_ms ->
                  Worker_log.warn "db-sync/ws-connect-timeout"
                    [ "repo", client.repo; "stale-ms", string_of_float stale_ms ];
                  Db_worker_effect.async (fun () -> Sync_state.ws_endpoint_close ws)
              | Some request
                when state < 2
                     && Time.diff_monotonic_ms request.sent_at now >= float_of_int response_timeout_ms ->
                  let event, fields = match request.kind with
                    | Hello -> "db-sync/hello-response-timeout", []
                    | Pull since -> "db-sync/pull-response-timeout", [ "since", string_of_int since ]
                  in
                  Worker_log.warn event (("repo", client.repo) :: fields);
                  Db_worker_effect.async (fun () -> Sync_state.ws_endpoint_close ws)
              | _ when state = 1 && stale_ms >= float_of_int ws_stale_timeout_ms ->
                  Worker_log.warn "db-sync/ws-stale-timeout"
                    [ "repo", client.repo; "stale-ms", string_of_float stale_ms ];
                  Db_worker_effect.async (fun () -> Sync_state.ws_endpoint_close ws)
              | _ when state = 2 || state = 3 ->
                  Worker_log.warn "db-sync/ws-stale-closed"
                    [ "repo", client.repo; "ready-state", string_of_int state ];
                  connection_closed client url "stale-closed"
              | _ -> ()
            end))
  in
  client.stale_kill_timer := Some timer

and detach_deleted_remote_graph repo deleted_graph_id : unit =
  (* The client-ops store is opened lazily, so the marker can also be
     persisted when this endpoint learns about a graph that is currently
     closed. Only a successful projection collapse may clear the remote
     metadata; otherwise the marker remains for the next graph open. *)
  Sync_client_op.mark_remote_graph_deleted repo
    (Option.value ~default:"" deleted_graph_id);
  if Sync_replay.collapse_remote_projection_to_local repo then
    Sync_client_op.detach_remote_sync_state repo;
  Broadcast.to_clients ~kind:"remote-graph-gone"
    ~transit_payload:
      (Transit_codec.to_string
         (Wire.Array
            [ Wire.keyword "remote-graph-gone"
            ; Wire.Map
                [ Wire.keyword "repo", Wire.String repo
                ; ( Wire.keyword "graph-id"
                  , match deleted_graph_id with
                    | Some id -> Wire.String id
                    | None -> Wire.Nil ) ] ]))

and retire_deleted_remote_client (client : Sync_state.client) deleted_graph_id : unit =
  let repo = client.repo in
  clear_reconnect_timer client.reconnect;
  clear_repair_retry_timer client;
  detach_deleted_remote_graph repo deleted_graph_id;
  (match !Sync_state.db_sync_client with
   | Some current when current == client ->
       Sync_state.db_sync_client := None;
       Sync_assets.stop_download_retries repo;
       Sync_assets.clear_upload_retry_timers repo
   | _ -> ());
  stop_client client

(* A deleted graph cannot always deliver its terminal close frame: a client
   that was offline or restarted learns about the deletion as an immediate
   websocket failure instead. Only a successful graph-list response can
   confirm absence; HTTP failure leaves the ordinary reconnect loop intact. *)
and remote_absence_probe_identity () =
  let refresh = Sync_auth.state_string "auth/refresh-token" in
  let fallback_pair =
    match refresh with
    | Some _ -> None
    | None ->
        Some
          ( Sync_auth.state_string "auth/id-token"
          , Sync_auth.state_string "auth/access-token" )
  in
  ( refresh
  , Sync_auth.state_string "auth/oauth-domain"
  , Sync_auth.state_string "auth/oauth-client-id"
  , fallback_pair )

and probe_remote_absence (client : Sync_state.client) graph_id : unit =
  if graph_id <> "" && not !(client.remote_absence_probe_inflight) then begin
    client.remote_absence_probe_inflight := true;
    let identity = remote_absence_probe_identity () in
    Db_worker_effect.async (fun () ->
         Db_worker_effect.catch
           ((try Sync_upload.list_remote_graphs ()
             with error -> Db_worker_effect.error error)
            >>= fun graphs ->
            client.remote_absence_probe_inflight := false;
            let graph_present =
              List.exists
                (fun graph -> Wire.get "graph-id" graph = Some (Wire.String graph_id))
                graphs
            in
            let account_matches =
              match Sync_client_op.get_sync_user client.repo, Sync_util.auth_user_uuid () with
              | Some synced_user, Some current_user -> synced_user = current_user
              | _ -> false
            in
            let retire_confirmed () =
              if remote_absence_probe_identity () <> identity then
                Db_worker_effect.pure ()
              else begin
                Worker_log.info "db-sync/remote-graph-absent"
                  [ "repo", client.repo; "graph-id", graph_id ];
                Sync_state.with_graph_access (fun () ->
                    retire_deleted_remote_client client (Some graph_id));
                Db_worker_effect.pure ()
              end
            in
            if remote_absence_probe_identity () <> identity || graph_present then
              Db_worker_effect.pure ()
            else if account_matches then
              retire_confirmed ()
            else
              (try Sync_upload.remote_graph_access graph_id
               with error -> Db_worker_effect.error error)
              >>= fun access ->
              (match access with
               | Sync_upload.Remote_deleted ->
                   Worker_log.info "db-sync/remote-graph-tombstone"
                     [ "repo", client.repo; "graph-id", graph_id ];
                   retire_confirmed ()
               | Sync_upload.Remote_accessible ->
                   Db_worker_effect.pure ()
               | Sync_upload.Remote_access_unknown ->
                   Worker_log.info "db-sync/remote-absence-account-unverified"
                     [ "repo", client.repo; "graph-id", graph_id ];
                   Db_worker_effect.pure ()))
           (fun error ->
              client.remote_absence_probe_inflight := false;
              Worker_log.warn "db-sync/remote-absence-probe-failed"
                [ "repo", client.repo
                ; "graph-id", graph_id
                ; "error", Printexc.to_string error ];
              Db_worker_effect.pure ()))
  end

and connection_closed ?(remote_deleted = false) ?(probe_absence = false) (client : Sync_state.client) (url : string) (reason : string) : unit =
  let handshake_pending = Sync_state.awaiting_hello client in
  next_connection_generation client;
  clear_stale_ws_loop_timer client;
  Sync_state.clear_journal_request client;
  (* A close event makes the endpoint terminal; reconnect must not treat it
     as the current socket or close it again. *)
  client.ws <- None;
  update_online_users client [];
  set_ws_state client Sync_state.Ws_closed;
  if remote_deleted then begin
    let repo = client.repo in
    let deleted_graph_id =
      match client.graph_id with
      | Some id when id <> "" -> Some id
      | _ -> Sync_util.get_graph_id repo
    in
    retire_deleted_remote_client client deleted_graph_id
  end
  else begin
    schedule_reconnect client.repo client url reason;
    let graph_id =
      match client.graph_id with
      | Some id when id <> "" -> Some id
      | _ -> Sync_util.get_graph_id client.repo
    in
    (* Once hello succeeded the server had already accepted this graph on
       the live socket; ordinary network drops there must not pay for or
       act on an absence probe. A deleted graph is instead discovered by
       its terminal close or by the next handshake rejection. *)
    if probe_absence && handshake_pending then
      Option.iter (probe_remote_absence client) graph_id
  end

and stop_client (client : Sync_state.client) : unit =
  clear_stale_ws_loop_timer client;
  Sync_state.clear_journal_request client;
  clear_reconnect_timer client.reconnect;
  clear_repair_retry_timer client;
  (* cljs detach-ws-handlers! — invalidate this ws's handlers so the close
     event (which still fires, no detach on the OCaml ws surface) can't
     schedule a reconnect that tears down a later client *)
  next_connection_generation client;
  match client.ws with
  | Some ws ->
      client.ws <- None;
      update_online_users client [];
      set_ws_state client Sync_state.Ws_closed;
      Db_worker_effect.async (fun () -> Sync_state.ws_endpoint_close ws)
  | None -> ()

and active_client_for (client : Sync_state.client option) (repo : string)
    (graph_id : string option) : bool =
  match client with
  | Some c
    when c.repo = repo && c.graph_id = graph_id -> (
      match c.ws with
      | Some ws -> List.mem (ready_state ws) [ 0; 1 ]
      | None -> false)
  | _ -> false

and connect repo (client : Sync_state.client) (url : string)
    (token : string option) : Sync_state.client Db_worker_effect.t =
  (match client.ws with
   | Some _ -> stop_client client
   | None -> ());
  Worker_log.info "db-sync/connect!"
    [ "repo", repo
    ; "token-exists?", string_of_bool (Option.is_some token) ];
  client.ws_target <- Some (url, token);
  next_connection_generation client;
      let gen = !(client.conn_gen) in
      let is_current () = !(client.conn_gen) = gen in
      let on_event event =
        Sync_state.with_graph_access (fun () ->
             if is_current () then match event with
             | Web_socket.Open ->
                 touch_last_ws_message client;
                 set_ws_state client Sync_state.Ws_open;
                 Sync_util.clear_last_sync_error client;
                 Db_worker_effect.async (fun () ->
                      match client.ws with
                      | Some ws ->
                          send ws
                            (Wire.Map
                               [ Wire.keyword "type", Wire.String "hello"
                               ; Wire.keyword "client", Wire.String repo ])
                      | None -> Db_worker_effect.pure ())
             | Web_socket.Message data ->
                 touch_last_ws_message client;
                 enqueue_receive_message client (fun () ->
                      Sync_state.with_graph_access (fun () ->
                          if is_current () then Sync_handle_message.handle_message_effect repo client data
                          else Db_worker_effect.pure ())
                      >>= fun () ->
                      Sync_state.with_graph_access (fun () ->
                          (* A successful socket open does not mean writes work.
                             Reset backoff only after the graph and outbox catch up. *)
                          if is_current () && not (Sync_state.awaiting_hello client)
                             && Sync_client_op.get_pending_local_tx_count repo = 0
                             && Sync_client_op.get_local_tx repo = Sync_apply.latest_remote_tx repo
                          then reset_reconnect client);
                      Db_worker_effect.pure ())
             | Web_socket.Binary _ -> ()
             | Web_socket.Error e ->
                 Worker_log.error "db-sync/ws-error" [ "error", e ]
             | Web_socket.Close (code, reason) ->
                 Worker_log.info "db-sync/ws-closed"
                   [ "repo", repo
                   ; "code", string_of_int code
                   ; "reason", reason ];
                 connection_closed
                   ~remote_deleted:(code = 1000 && reason = "graph deleted")
                   ~probe_absence:(code <> 1000)
                   client url "close")
      in
      Db_worker_effect.pure () >>= fun () ->
      Sync_upload.resume_graph_setup repo
        ~graph_id:(Option.value client.graph_id ~default:"") ~is_current
      >>= fun graph_ready ->
      Sync_state.with_graph_access (fun () ->
          let setup_abandoned =
            match client.graph_id with
            | Some graph_id when graph_id <> "" ->
                Sync_upload.snapshot_publication_abandoned repo graph_id
            | _ -> false
          in
          if not (is_current ()) then Db_worker_effect.pure client
          else if setup_abandoned then begin
            Worker_log.info "db-sync/graph-setup-abandoned" [ "repo", repo ];
            (match !Sync_state.db_sync_client with
             | Some current when current == client -> Sync_state.db_sync_client := None
             | _ -> ());
            stop_client client;
            Db_worker_effect.pure client
          end
          else if not graph_ready then begin
            schedule_reconnect repo client url "graph-setup";
            Db_worker_effect.pure client
          end
          else begin
            (* Resolve durable coverage before the socket can request a pull. *)
            Sync_replay.recover_journal_cursor repo client;
            touch_last_ws_message client;
            Sync_state.note_journal_request client Hello;
            Db_worker_effect.catch
              (Db_worker_effect.pure () >>= fun () ->
               !websocket_connect_fn ~url:(Sync_transport.append_token url token) ~on_event
               >>= fun ws ->
               let endpoint = Sync_state.Real_ws ws in
               Sync_state.with_graph_access (fun () ->
                   if is_current () then begin
                     client.ws <- Some endpoint;
                     close_stale_ws_loop client endpoint url;
                     Db_worker_effect.pure client
                   end
                   else Sync_state.ws_endpoint_close endpoint >>= fun () -> Db_worker_effect.pure client))
              (fun error ->
                 Sync_state.with_graph_access (fun () ->
                     if is_current () && client_is_active client then begin
                       Worker_log.warn "db-sync/ws-connect-failed"
                         [ "repo", repo; "error", Printexc.to_string error ];
                       connection_closed ~probe_absence:true client url "connect-failed"
                     end);
                 Db_worker_effect.pure client)
          end)

let stop_current () =
  let client =
    Sync_state.with_graph_access (fun () ->
        match !Sync_state.db_sync_client with
        | Some client ->
            Sync_state.db_sync_client := None;
            Sync_assets.stop_download_retries client.repo;
            Sync_assets.clear_upload_retry_timers client.repo;
            Some client
        | None -> None)
  in
  Option.iter stop_client client

let stop_for_repo repo =
  (match !start_inflight_target with
   | Some target when Graph_dir.same_repo target.st_repo repo -> start_inflight_target := None
   | _ -> ());
  match !Sync_state.db_sync_client with
  | Some client when Graph_dir.same_repo client.repo repo -> stop_current ()
  | _ -> ()

let cancel_sync () =
  start_inflight_target := None;
  stop_current ()

(* Explicit deletion can win the race with the server close frame. Convert
   through the same idempotent path before stopping the socket; a later
   close event then has nothing left to do. *)
let remote_graph_deleted repo graph_id =
  if Sync_util.get_graph_id repo = Some graph_id then begin
    Sync_state.with_graph_access (fun () ->
        detach_deleted_remote_graph repo (Some graph_id));
    stop_for_repo repo
  end else
    Worker_log.info "db-sync/remote-delete-mismatch"
      [ "repo", repo; "graph-id", graph_id ]

let stop () : unit Db_worker_effect.t =
  cancel_sync ();
  Db_worker_effect.pure ()

(* A reused daemon must not keep a socket authenticated by a superseded
   desktop session once its credentials belong to another caller. *)
let merge_app_state fields =
  let owner = Sync_auth.desktop_session () in
  Sync_auth.merge_app_state fields;
  if Option.is_some owner && owner <> Sync_auth.desktop_session () then cancel_sync ()

let list_remote_graphs () : Wire.t list Db_worker_effect.t =
  Sync_upload.list_remote_graphs ()

let resolve_start_graph_id repo : string option Db_worker_effect.t =
  Db_worker_effect.pure
    (match Sync_client_op.snapshot_publication repo with
     | Some pending -> Some pending.graph_id
     | None -> Sync_util.get_graph_id repo)

let start repo : unit Db_worker_effect.t =
  let base = ws_base_url () in
  let graph_id = Sync_util.get_graph_id repo in
  let initial_conn = Sync_state.confirmed_conn repo in
  match base with
  | Some base when base <> "" ->
      resolve_start_graph_id repo
      >>= fun graph_id' -> Sync_state.with_graph_access (fun () ->
      let current = !Sync_state.db_sync_client in
      if not (Option.equal ( == ) initial_conn (Sync_state.confirmed_conn repo)) then
        Db_worker_effect.pure ()
      else if graph_id' = None || graph_id' = Some "" then begin
        Worker_log.info "db-sync/start-skipped"
          [ "repo", repo; "graph-id", Option.value graph_id' ~default:""
          ; "base", base ];
        Db_worker_effect.pure ()
      end
      else if not (client_op_ready repo) then begin
        Worker_log.info "db-sync/start-skipped"
          [ "repo", repo; "graph-id", Option.value graph_id' ~default:""
          ; "base", base; "reason", "client-op-not-ready" ];
        Db_worker_effect.pure ()
      end
      else
      let () = Option.iter (Sync_assets.resume_pending_snapshot_assets repo) graph_id' in
      let target =
        { st_repo = repo
        ; st_graph_id = graph_id'
        ; st_base = base
        ; st_auth = Sync_auth.auth_credentials ()
        }
      in
      (match !start_inflight_target with
       | Some inflight when same_start_target inflight target ->
           Db_worker_effect.pure ()
       | _ when (match current with
           | Some client ->
               client.repo = repo && client.graph_id = graph_id'
               && Option.is_some (!(client.reconnect)).timer
               && client.ws_target =
                  Some (Sync_transport.format_ws_url base (Option.get graph_id'), Sync_util.auth_token ())
           | None -> false) ->
           Db_worker_effect.pure ()
       | _ ->
           if active_client_for current repo graph_id' then (
             broadcast_rtc_state current;
             (match current with
              | Some c -> Sync_apply.enqueue_flush_pending repo c
              | None -> ());
             Db_worker_effect.pure ())
           else begin
             stop_current ();
             start_inflight_target := Some target;
             let target_is_current () =
               current_start_target target
               && Option.equal ( == ) initial_conn (Sync_state.confirmed_conn repo)
             in
             Db_worker_effect.finally
               (Db_worker_effect.catch
                  (Db_worker_effect.pure () >>= fun () ->
                   let graph_id = Option.get graph_id' in
                   (match Sync_client_op.snapshot_publication repo with
                    | Some { phase = Creating _; _ } -> ()
                    | _ -> ensure_client_graph_uuid repo graph_id);
                   let url = Sync_transport.format_ws_url base graph_id in
                   Sync_auth.resolve_ws_token_guarded target_is_current >>= fun token ->
                   Sync_state.with_graph_access (fun () ->
                       if target_is_current () then begin
                         let client = ensure_client_state repo in
                         client.graph_id <- graph_id';
                         Sync_state.db_sync_client := Some client;
                         connect repo client url token >>= fun _ -> Db_worker_effect.pure ()
                       end else Db_worker_effect.pure ()))
                  (fun error ->
                     Sync_state.with_graph_access (fun () ->
                         if target_is_current () then stop_current ());
                     Db_worker_effect.error error))
               (fun () ->
                  Sync_state.with_graph_access (fun () ->
                      if current_start_target target then start_inflight_target := None);
                  Db_worker_effect.pure ())
           end))
  | _ ->
      Worker_log.info "db-sync/start-skipped"
        [ "repo", repo
        ; "graph-id", Option.value graph_id ~default:""
        ; "base", Option.value base ~default:"" ];
      Db_worker_effect.pure ()

let repair_retry_delay_ms attempt =
  min 5000 (250 * (1 lsl min attempt 4))

let recover_repair_failure (client : Sync_state.client) generation error =
  Sync_state.with_graph_access (fun () ->
      if client_is_active client && !(client.conn_gen) = generation then begin
        Sync_util.set_last_sync_error client error;
        match Wire.get "code" (Sync_util.ex_data error), client.ws with
        | Some (Wire.Keyword "snapshot-journal-mismatch"), _ ->
            (* Leave the socket open for a newer journal position. *)
            broadcast_rtc_state_client client;
            Db_worker_effect.pure ()
        | _, Some ws -> Sync_state.ws_endpoint_close ws
        | _, None -> Db_worker_effect.pure ()
      end else Db_worker_effect.pure ())

let rec repair_confirmed_base_with_retry ?through ?(retry_attempt = 0) repo
    (client : Sync_state.client) =
  let generation = !(client.conn_gen) in
  let is_current () = client_is_active client && !(client.conn_gen) = generation in
  if not (is_current ()) then Db_worker_effect.pure ()
  else
    Db_worker_effect.pure () >>= fun () ->
    Worker_log.warn "db-sync/repair-confirmed-base" [ "repo", repo ];
    let expected_checksum =
      match through with
      | None -> Sync_apply.latest_remote_checksum repo
      | Some _ -> None
    in
    Db_worker_effect.catch
      (Sync_download.repair_graph ?through ?expected_checksum ~is_current repo
       >>= fun _ ->
       Sync_state.with_graph_access (fun () ->
           clear_repair_retry_timer client;
           (* Installing the replacement closes the previous client.
              Preserve a session started while the graph was reopening. *)
           if !Sync_state.db_sync_client = None then start repo
           else Db_worker_effect.pure ()))
      (fun error ->
         let transient_change =
           Wire.get "code" (Sync_util.ex_data error)
           = Some (Wire.Keyword "snapshot-repair-concurrent-change")
         in
         if transient_change && is_current () then begin
           (match !(client.repair_retry_timer) with
            | Some _ -> ()
            | None ->
                let delay = repair_retry_delay_ms retry_attempt in
                let timer =
                  Timers.set_timeout delay (fun () ->
                       client.repair_retry_timer := None;
                       Sync_state.with_graph_access (fun () ->
                           if client_is_active client && !(client.conn_gen) = generation then
                             Db_worker_effect.async (fun () ->
                                  Db_worker_effect.catch
                                    (repair_confirmed_base_with_retry ?through
                                       ~retry_attempt:(retry_attempt + 1) repo client)
                                    (fun error ->
                                       recover_repair_failure client generation error
                                       >>= fun () -> Db_worker_effect.error error))))
                in
                client.repair_retry_timer := Some timer;
                Worker_log.warn "db-sync/repair-retry-scheduled"
                  [ "repo", repo
                  ; "delay", string_of_int delay
                  ; "attempt", string_of_int retry_attempt ]);
           Db_worker_effect.pure ()
         end else Db_worker_effect.error error)

let repair_confirmed_base ?through repo client =
  repair_confirmed_base_with_retry ?through ~retry_attempt:0 repo client

(* The confirmed base was recomputed by confirmed_base_mismatch. If the
   server corrects its digest, continue the queued upload without a download. *)
let verify_upload_base repo (client : Sync_state.client) =
  match Sync_download.http_base (), client.graph_id, Sync_client_op.get_local_tx repo,
        Sync_apply.latest_remote_checksum repo, Sync_client_op.get_local_checksum repo with
  | Some base, Some graph_id, Some t, Some expected, Some actual
    when Sync_apply.latest_remote_tx repo = Some t && expected <> actual ->
      let generation = !(client.conn_gen) in
      Sync_download.verify_server_checksum ~base ~graph_id ~t ~expected ~actual
      >>= fun verified ->
      Sync_state.with_graph_access (fun () ->
          if not (client_is_active client) || !(client.conn_gen) <> generation
             || client.graph_id <> Some graph_id
             || Sync_client_op.get_local_tx repo <> Some t
             || Sync_apply.latest_remote_tx repo <> Some t
             || Sync_apply.latest_remote_checksum repo <> Some expected
          then Db_worker_effect.pure ()
          else begin
            Hashtbl.replace Sync_apply.repo_latest_remote_checksum repo verified;
            if verified = actual then begin
              Sync_apply.enqueue_flush_pending repo client;
              Db_worker_effect.pure ()
            end else repair_confirmed_base repo client
          end)
  | _ -> repair_confirmed_base repo client

let repair_upload_base repo (client : Sync_state.client) =
  let generation = !(client.conn_gen) in
  Db_worker_effect.catch (verify_upload_base repo client) (fun error ->
      recover_repair_failure client generation error
      >>= fun () -> Db_worker_effect.error error)

let wire_sync_repair () =
  Sync_deps.repair_confirmed_base := Some repair_confirmed_base;
  Sync_apply.flush_pending_fn := Sync_apply.flush_pending ~repair:repair_upload_base

(* enqueue-local-tx! / handle-local-tx! *)
let enqueue_local_tx repo tx_report = Sync_apply.enqueue_local_tx repo tx_report
let handle_local_tx repo tx_report = Sync_apply.handle_local_tx repo tx_report

let request_asset_download repo asset_uuid =
  Sync_apply.request_asset_download repo asset_uuid

let download_missing_assets repo graph_id =
  if Sync_platform.desktop_owner () then begin
    Sync_assets.resume_pending_snapshot_assets repo graph_id;
    Db_worker_effect.pure Wire.Nil
  end else Sync_assets.download_missing_remote_assets repo graph_id

let retry_asset_upload repo : unit Db_worker_effect.t =
  Sync_assets.clear_upload_retries repo;
  (match current_client repo with
   | Some client ->
       Sync_assets.enqueue_asset_sync repo client
         ~enqueue_asset_task:Sync_assets.enqueue_asset_task ~current_client
         ~broadcast_rtc_state:broadcast_rtc_state_client
   | None -> ());
  Db_worker_effect.pure ()

let rehydrate_large_titles_from_db repo graph_id =
  Sync_apply.rehydrate_large_titles_from_db repo graph_id

let upload_graph = Sync_upload.upload_graph
let create_remote_graph repo ~graph_e2ee ~graph_ready_for_use =
  Sync_upload.create_remote_graph repo ~graph_e2ee ~graph_ready_for_use

let stop_upload repo = Sync_apply.set_upload_stopped repo true
let resume_upload repo = Sync_apply.set_upload_stopped repo false
let upload_stopped repo = Sync_apply.upload_stopped repo

(* Local sync/listener wiring. Cross-package lifecycle and search
   capabilities are wired directly by the worker composition root. *)
let wire_sync_listener_hooks () =
  Sync_deps.rehydrate_large_titles :=
    Some
      (fun repo graph_id -> rehydrate_large_titles_from_db repo graph_id);
  (* cljs db-listener hoists :db-sync and :update-checksum out of the
     deferred handlers: update-checksum first, then
     db-sync/handle-local-tx!, then the main-thread sync pipeline. *)
  Db_listener.update_checksum := update_local_sync_checksum;
  Db_listener.persist_local_tx := Sync_apply.handle_local_tx_impl

let init () =
  wire_sync_repair ();
  wire_sync_listener_hooks ()

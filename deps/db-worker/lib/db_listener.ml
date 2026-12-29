(* frontend.worker.db-listener — post-commit listener dispatch.

   cljs runs, per committed tx: db-sync checksum, db-sync
   persist-local-tx, the sync-db-to-main-thread pipeline
   (invoke-hooks -> render-delta -> broadcast), then deferred
   listeners (markdown-mirror, search). *)

open Datascript

type handler = string -> tx_report -> unit

exception Pending_tx_rolled_back of exn

(* deferred handlers keyed by cljs listen-key name ("markdown-mirror",
   "search", ...); :db-sync is hoisted out below like cljs does. *)
let deferred_handlers : (string, handler) Hashtbl.t = Hashtbl.create 8

let register key f = Hashtbl.replace deferred_handlers key f

(* hoistable slots — set by the sync/pipeline ports when they land *)
let update_checksum : (string -> tx_report -> unit) ref =
  ref (fun _ _ -> ())

let persist_local_tx : (after_commit:((unit -> unit) -> unit) -> handler) ref =
  ref (fun ~after_commit:_ _ _ -> ())


(* perf-time-ms — float ms *)
let perf_time_ms () = Int64.to_float (Date_time_util.time_ms ())

let tx_meta_bool (r : tx_report) k : bool =
  Db_tx.tx_meta_flag r.tx_meta k

let tx_meta_v (r : tx_report) k : value option =
  Db_tx.tx_meta_lookup r.tx_meta k

let tx_meta_string (r : tx_report) k : string option =
  match Db_tx.tx_meta_lookup r.tx_meta k with
  | Some (String s) | Some (Keyword s) | Some (Uuid s) -> Some s
  | _ -> None

let outliner_op_of (tx_meta : tx_meta) : string option =
  match Db_tx.tx_meta_lookup tx_meta "outliner-op" with
  | Some (Keyword s) | Some (String s) -> Some s
  | _ -> None

(* ---------- outliner-op perf/delta tables (cljs atoms named
   outliner-op-deltas and outliner-op-perf), keyed by :ui/perf-id;
   apply-outliner-ops takes them back out. *)
let outliner_op_deltas : (string, Wire.t) Hashtbl.t = Hashtbl.create 8

let note_outliner_op_delta perf_id delta =
  Hashtbl.replace outliner_op_deltas perf_id delta

let take_outliner_op_delta perf_id =
  match perf_id with
  | None -> None
  | Some id -> (
      match Hashtbl.find_opt outliner_op_deltas id with
      | Some d -> Hashtbl.remove outliner_op_deltas id; Some d
      | None -> None)

let outliner_op_perf : (string, Wire.t list) Hashtbl.t = Hashtbl.create 8

let note_outliner_op_perf perf_id data =
  let prev = Option.value (Hashtbl.find_opt outliner_op_perf perf_id) ~default:[] in
  Hashtbl.replace outliner_op_perf perf_id (prev @ [ data ])

let take_outliner_op_perf perf_id =
  match perf_id with
  | None -> []
  | Some id -> (
      match Hashtbl.find_opt outliner_op_perf id with
      | Some xs -> Hashtbl.remove outliner_op_perf id; xs
      | None -> [])

(* cljs transaction.cljs log-outliner-op-perf! — the endpoint-level perf
   log emitted by :thread-api/apply-outliner-ops. dev (goog.DEBUG) logs
   every op; OUTLINER-PERF-LOGGING (e2e builds) logs every op's slim
   [:op-names :worker-apply-ms] projection. *)
let log_tx_outliner_op_perf (data : Wire.t) =
  (* perf-id is informational for this endpoint-level line: callers that
     forgot :ui/perf-id must not lose their whole log entry — the e2e
     suite counts one line per apply-outliner-ops call. *)
  let data' =
    match Wire.get "apply-ms" data with
    | Some am -> Cljs_map.assoc data "worker-apply-ms" am
    | None -> data
  in
  if !Sync_state.dev_or_test then
    Worker_log.info ":db-worker/outliner-op-perf"
      [ ("data", Ds_wire.edn_of_transit data') ]
  else if !Sync_state.outliner_perf_logging then
    (* cljs logs every op under goog.DEBUG; restricting to
       e2e_perf_op_names silently drops ops whose names merged
       (e.g. [:insert-blocks :delete-blocks]) under load.
       select-keys [:op-names :worker-apply-ms] *)
    let slim =
      Wire.Map
        (List.filter
           (fun (k, _) ->
             k = Wire.keyword "op-names" || k = Wire.keyword "worker-apply-ms")
           (Wire.as_map data'))
    in
    Worker_log.info ":db-worker/outliner-op-perf"
      [ ("data", Ds_wire.edn_of_transit slim) ]

(* cljs log-outliner-op-perf! — recorded only in dev (goog.DEBUG) *)
let log_outliner_op_perf (data : Wire.t) =
  if !Sync_state.dev_or_test then
    match Wire.get "perf-id" data with
    | Some (Wire.String perf_id) | Some (Wire.Uuid perf_id) -> begin
        note_outliner_op_perf perf_id data;
        Worker_log.info ":db-worker/outliner-op-perf"
          (List.map
             (fun (k, v) ->
                ( (match k with
                   | Wire.Keyword s -> s
                   | _ -> "?")
                , Transit_codec.to_string v ))
             (Wire.as_map data))
      end
    | _ -> ()
  else ()

let perf_wire (data : (string * Wire.t) list) : Wire.t =
  Wire.Map (List.map (fun (k, v) -> (Wire.keyword k, v)) data)

let ms_wire (ms : float) : Wire.t = Wire.Float ms

(* elapsed ms between two epoch_ms instants *)
let elapsed_ms (a : Time.epoch_ms) (b : Time.epoch_ms) : float =
  Int64.to_float
    (Int64.sub (Time.epoch_ms_to_int64 a) (Time.epoch_ms_to_int64 b))

(* ---------- renderer-tx-meta ---------- *)

let renderer_tx_meta_keys =
  [ "initial-pages?"; "end?"; "client-id"; "outliner-op"; "deleted-page"
  ; "data" ]

(* cljs (select-keys tx-meta renderer-tx-meta-keys) — only present keys *)
let renderer_tx_meta (tx_meta : tx_meta) : Wire.t =
  Wire.Map
    (List.filter_map
       (fun (a, v) ->
          if List.mem a renderer_tx_meta_keys then
            Some (Wire.keyword a, Ds_wire.transit_of_value v)
          else None)
       tx_meta)

(* ---------- publish-render-delta? ---------- *)

let publish_render_delta (tx_meta : tx_meta) : bool =
  not
    (Db_tx.tx_meta_flag tx_meta "rtc-download-graph?"
     || Db_tx.tx_meta_flag tx_meta "sync-download-graph?"
     || Db_tx.tx_meta_flag tx_meta "skip-validate-db?"
     || Db_tx.tx_meta_flag tx_meta
          "logseq.graph-parser.exporter/new-graph?"
     (* see cljs comment — file-graph import payloads can crash the
        renderer Comlink endpoint *)
     || Db_tx.tx_meta_flag tx_meta
          "logseq.graph-parser.exporter/imported-data?")

(* ---------- canonical-replacements ---------- *)

let datom_entity_uuid (db : db) (v : value) : string option =
  match v with
  | Ref id -> (
      match entity db (Entity_id id) with
      | Some e -> (
          match Ldb.value e "block/uuid" with
          | Some (Uuid u) -> Some u
          | _ -> None)
      | None -> None)
  | Int64 id -> (
      match Datascript.Util.int64_to_int id with
      | Some id -> (
          match entity db (Entity_id id) with
          | Some e -> (
              match Ldb.value e "block/uuid" with
              | Some (Uuid u) -> Some u
              | _ -> None)
          | None -> None)
      | None -> None)
  | _ -> None

let canonical_replacements (r : tx_report) : Wire.t =
  let db_after = r.db_after in
  let block_uuids =
    List.filter_map
      (fun (d : datom) ->
         if d.added && d.a = "block/tx-id" then
           datom_entity_uuid db_after (Ref d.e)
         else None)
      r.tx_data
  in
  let parent_uuids =
    List.filter_map
      (fun (d : datom) ->
         if d.a = "block/parent" then datom_entity_uuid db_after d.v
         else None)
      r.tx_data
  in
  let shifted_uuids = Render_delta.order_list_shifted_uuids r in
  let uuids =
    List.sort_uniq String.compare
      (block_uuids @ parent_uuids @ shifted_uuids)
  in
  (* canonical_blocks lives in render_snapshot which transitively
     depends on db_listener — late-bound ref like endpoint_transaction *)
  match !Sync_deps.canonical_blocks_fn with
  | Some f -> (
      match
        f db_after (List.map (fun u -> Wire.Uuid u) uuids)
      with
      | Wire.Map _ as m ->
          Option.value (Wire.get "blocks" m) ~default:(Wire.Map [])
      | _ -> Wire.Map [])
  | None -> Wire.Map []

(* ---------- renderer-route-candidates ---------- *)

let renderer_route_candidates (_db : db) (blocks : entity list)
    : Wire.t =
  let tagged ident =
    List.filter_map
      (fun (b : entity) -> if Ldb.has_tag b ident then Some b.id else None)
      blocks
  in
  let task_ids = tagged "logseq.class/Task" in
  let comment_ids = tagged "logseq.class/Comment" in
  Wire.Map
    (List.filter_map Fun.id
       [ (if task_ids <> [] then
            Some
              ( Wire.keyword "task-route-candidate-ids"
              , Wire.Array (List.map (fun i -> Wire.Int i) task_ids) )
          else None)
       ; (if comment_ids <> [] then
            Some
              ( Wire.keyword "comment-route-candidate-ids"
              , Wire.Array (List.map (fun i -> Wire.Int i) comment_ids) )
          else None) ])

(* ---------- build-render-delta ---------- *)

let build_render_delta (repo : string) (r : tx_report)
    (affected_keys : Wire.t list) (deleted_block_uuids : string list)
    : Wire.t =
  let blocks = canonical_replacements r in
  let block_keys =
    match blocks with
    | Wire.Map kvs ->
        List.filter_map
          (fun (k, _) -> match k with Wire.Uuid u -> Some u | _ -> None)
          kvs
    | _ -> []
  in
  let deleted_block_uuids =
    List.filter
      (fun u -> not (List.mem u block_keys))
      deleted_block_uuids
  in
  Render_delta.build ~graph_id:repo ~rev:r.db_after.max_tx
    ~op_id:
      (match tx_meta_v r "db-sync/tx-id" with
       | Some v -> Ds_wire.transit_of_value v
       | None -> Wire.Nil)
    ~blocks ~deleted_block_uuids ~affected_keys ~tx_report:r

(* ---------- main-thread-sync-result ---------- *)

type sync_result =
  { sync_tx_report : tx_report
  ; sync_started_at : Time.epoch_ms
  ; sync_pipeline_at : Time.epoch_ms
  ; sync_delta_at : Time.epoch_ms
  ; sync_payload : Wire.t }

let main_thread_sync_result (repo : string) (conn : conn)
    (r : tx_report) : sync_result option =
  Worker_state.set_db_latest_tx_time repo;
  if publish_render_delta r.tx_meta then begin
    let started_at = Time.now () in
    let render_result = Worker_pipeline.invoke_hooks conn r in
    let pipeline_at = Time.now () in
    Asset_backup.record_deletions repo render_result.hooks_deleted_assets;
    let processed = render_result.hooks_tx_report in
    let delta =
      build_render_delta repo processed
        render_result.hooks_affected_keys
        render_result.hooks_deleted_block_uuids
    in
    let delta_at = Time.now () in
    let route =
      renderer_route_candidates processed.db_after
        render_result.hooks_blocks
    in
    (* Render replacements include unchanged parents and omit retractions.
       Preserve the transaction itself for DB subscriptions. Large imports
       still publish their regular render delta without a second full copy. *)
    let tx_data =
      if List.compare_length_with processed.tx_data 512 > 0 then Wire.Nil
      else Wire.Array (Db_normalize.wire_of_datoms processed.tx_data) in
    let payload =
      Wire.Map
        ([ Wire.keyword "repo", Wire.String repo
         ; Wire.keyword "tx-data", tx_data
         ; Wire.keyword "tx-meta", renderer_tx_meta r.tx_meta
         ; Wire.keyword "delta", delta ]
         @ Wire.as_map route)
    in
    (match tx_meta_string r "ui/perf-id" with
     | Some perf_id -> note_outliner_op_delta perf_id delta
     | None -> ());
    Some
      { sync_tx_report = processed
      ; sync_started_at = started_at
      ; sync_pipeline_at = pipeline_at
      ; sync_delta_at = delta_at
      ; sync_payload = payload }
  end
  else None

(* ---------- broadcast-main-thread-sync! ---------- *)

let broadcast_main_thread_sync (r : tx_report) (s : sync_result) : unit =
  let broadcast_at = perf_time_ms () in
  Broadcast.to_clients ~kind:"sync-db-changes"
    ~transit_payload:
      (Transit_codec.to_string
         (Wire.Array [ Wire.keyword "sync-db-changes"; s.sync_payload ]));
  let perf_id =
    match tx_meta_v r "ui/perf-id" with
    | Some v -> Ds_wire.transit_of_value v
    | None -> Wire.Nil
  in
  log_outliner_op_perf
    (perf_wire
       [ "stage", Wire.keyword "sync-db-to-main-thread"
       ; "perf-id", perf_id
       ; ( "outliner-op"
         , match outliner_op_of r.tx_meta with
           | Some o -> Wire.keyword o
           | None -> Wire.Nil )
       ; "tx-count", Wire.Int (List.length s.sync_tx_report.tx_data)
       ; "pipeline-ms", ms_wire (elapsed_ms s.sync_pipeline_at s.sync_started_at)
       ; "delta-ms", ms_wire (elapsed_ms s.sync_delta_at s.sync_pipeline_at)
       ; "broadcast-ms", ms_wire (perf_time_ms () -. broadcast_at) ])

(* ---------- error reporting ---------- *)

let report_post_commit_error repo (tx_meta : tx_meta) stage exn =
  Worker_log.error "db-worker/post-commit-handler-failed"
    [ ("repo", repo); ("stage", stage); ("error", Printexc.to_string exn) ];
  (* cljs platform/post-message! :capture-error {:error :payload} *)
  (try
     Worker_message.post_to_owner ~kind:"capture-error"
       ~transit_payload:
         (Transit_codec.to_string
            (Wire.Array
               [ Wire.keyword "capture-error"
               ; Wire.Map
                   [ Wire.keyword "error"
                   , Wire.String (Printexc.to_string exn)
                   ; ( Wire.keyword "payload"
                     , Wire.Map
                         (List.filter_map Fun.id
                            [ Some (Wire.keyword "repo", Wire.String repo)
                            ; Some (Wire.keyword "stage", Wire.keyword stage)
                            ; (match outliner_op_of tx_meta with
                               | Some o ->
                                   Some (Wire.keyword "outliner-op", Wire.keyword o)
                               | None -> None) ]) ) ] ]))
   with report_error ->
     Worker_log.error "db-worker/report-post-commit-handler-failed"
       [ ("repo", repo); ("stage", stage)
       ; ("error", Printexc.to_string report_error) ])

let run_post_commit repo tx_meta stage f =
  try f () with exn -> report_post_commit_error repo tx_meta stage exn

(* ---------- process-committed-tx! ---------- *)

let invoke_listener_handler (timings : (string * float) list ref) k
    (handler_fn : handler) repo (r : tx_report) =
  let started_at = perf_time_ms () in
  let result = handler_fn repo r in
  timings := !timings @ [ (k, perf_time_ms () -. started_at) ];
  result

let process_committed_tx ~persist_enabled ~checksum_enabled
    ~sync_db_to_main_thread
    ~(deferred : (string * handler) list) repo conn (r : tx_report) =
  let started_at = perf_time_ms () in
  (* one sqlite txn around the client-ops db writes — each separate
     txn costs a real OPFS write batch, unlike cljs sql.js's in-memory
     commits *)
  let with_client_ops_tx f =
    if Sync_state.has_client_ops_conn repo then
      Sqlite.transaction (Sync_state.client_ops_conn repo) f
    else f ()
  in
  let handler_timings = ref [] in
  let checksum_at = ref (perf_time_ms ()) in
  (* A split graph's display is an in-memory projection. Its pending row
     is the only recoverable copy of a local edit until upload. *)
  let display_edit =
    persist_enabled && not !Sync_state.pending_replay
    && Option.exists (fun server -> server != conn) (Sync_state.server_conn repo)
    && Option.exists (fun display -> display == conn) (Worker_state.datascript_conn repo)
    && Option.is_none (Datascript.storage r.db_after)
  in
  let notifications = ref [] in
  let after_commit notify = notifications := notify :: !notifications in
  let save () =
    invoke_listener_handler handler_timings "db-sync"
      (!persist_local_tx ~after_commit) repo r
  in
  let persist () =
    if checksum_enabled && not !Sync_state.pending_replay then
      run_post_commit repo r.tx_meta "update-checksum" (fun () ->
          !update_checksum repo r);
    checksum_at := perf_time_ms ();
    if display_edit then save ()
    else if persist_enabled then run_post_commit repo r.tx_meta "persist-local-tx" save
  in
  (try with_client_ops_tx persist with
   | error when display_edit ->
       (* Restore only this tentative revision, before broadcasting it.
          A later revision must never be overwritten by the rollback. *)
       Conn.update_db conn (fun current ->
           if current == r.db_after then r.db_before else current);
       let rolled_back = Conn.db conn == r.db_before in
       report_post_commit_error repo r.tx_meta "persist-local-tx" error;
       if rolled_back then raise (Pending_tx_rolled_back error);
       raise error);
  List.iter (run_post_commit repo r.tx_meta "notify-local-tx") (List.rev !notifications);
  let checksum_at = !checksum_at in
  let persist_at = perf_time_ms () in
  let sync_result =
    (* during pending replay each entry's per-report main-thread delta
       would duplicate work — commit_synthesized_report emits the one
       combined delta for the whole rebuild *)
    if sync_db_to_main_thread && not !Sync_state.pending_replay then
      main_thread_sync_result repo conn r
    else None
  in
  let processed_tx_report =
    match sync_result with
    | Some s -> s.sync_tx_report
    | None -> r
  in
  let sync_main_at = perf_time_ms () in
  List.iter
    (fun (key, f) ->
       run_post_commit repo r.tx_meta key (fun () ->
           invoke_listener_handler handler_timings key f repo
             processed_tx_report))
    deferred;
  (match sync_result with
   | Some s -> broadcast_main_thread_sync r s
   | None -> ());
  let perf_id =
    match tx_meta_v r "ui/perf-id" with
    | Some v -> Ds_wire.transit_of_value v
    | None -> Wire.Nil
  in
  log_outliner_op_perf
    (perf_wire
       [ "stage", Wire.keyword "db-listener-complete"
       ; "perf-id", perf_id
       ; ( "outliner-op"
         , match outliner_op_of r.tx_meta with
           | Some o -> Wire.keyword o
           | None -> Wire.Nil )
       ; "tx-count", Wire.Int (List.length r.tx_data)
       ; "checksum-ms", ms_wire (checksum_at -. started_at)
       ; "persist-ms", ms_wire (persist_at -. checksum_at)
       ; "sync-main-ms", ms_wire (sync_main_at -. persist_at)
       ; ( "handlers-ms"
         , Wire.Array
             (List.map
                (fun (k, ms) ->
                   Wire.Array [ Wire.keyword k; ms_wire ms ])
                !handler_timings) )
       ; "total-ms", ms_wire (perf_time_ms () -. started_at) ])

(* cljs listen-db-changes! — installed on each repo conn via
   d/listen! ::listen-db-changes!. handler-keys selects which deferred
   listeners run and gates the whole main-thread sync. *)
let listen_db_changes ?(handler_keys : string list option) repo conn =
  let all_handlers =
    Hashtbl.fold (fun k f acc -> (k, f) :: acc) deferred_handlers []
  in
  let selected =
    match handler_keys with
    | Some keys -> List.filter (fun (k, _) -> List.mem k keys) all_handlers
    | None -> all_handlers
  in
  let persist_enabled =
    match handler_keys with
    | Some keys -> List.mem "db-sync" keys
    | None -> true
  in
  let sync_db_to_main_thread =
    match handler_keys with
    | Some keys -> List.mem "sync-db-to-main-thread" keys
    | None -> true
  in
  ignore
    (Datascript.listen conn "listen-db-changes!" (fun (r : tx_report) ->
         if
           r.tx_data <> []
           && (tx_meta_bool r "batch-final-tx-report?"
               || not (tx_meta_bool r "batch-tx-report?"))
         then
           process_committed_tx ~persist_enabled
             ~checksum_enabled:
               (* a graph with a server conn updates the stored checksum
                  only through the server conn's dedicated checksum
                  listener — running it here too would double-count
                  every server-conn tx once this conn is the server
                  conn itself *)
               (Sync_state.server_conn repo = None)
             ~sync_db_to_main_thread ~deferred:selected repo conn r))

(* Runs the commit pipeline on a hand-built report (server-state rebind on
   the display conn — no real transact produced one). Persist and checksum
   stay off: the jump carries no local op and the stored checksum tracks
   the server conn's own transacts. *)
let commit_synthesized_report repo conn (r : tx_report) =
  let all_handlers =
    Hashtbl.fold (fun k f acc -> (k, f) :: acc) deferred_handlers []
  in
  process_committed_tx ~persist_enabled:false ~checksum_enabled:false
    ~sync_db_to_main_thread:true ~deferred:all_handlers repo conn r

(* Server-conn checksum tracking: remote applies and confirms transact on
   the server conn, which has no listen-db-changes! listener — a checksum-only
   listener keeps the stored checksum aligned with the server conn. *)
let listen_db_checksum repo conn =
  ignore
    (Datascript.listen conn "listen-db-sync-checksum"
       (fun (r : tx_report) ->
          if
            r.tx_data <> []
            && (tx_meta_bool r "batch-final-tx-report?"
                || not (tx_meta_bool r "batch-tx-report?"))
          then
            (* wrap like process_committed_tx — a checksum failure must
               not escape notify_listeners and report a committed tx
               as failed *)
            run_post_commit repo r.tx_meta "update-checksum" (fun () ->
                !update_checksum repo r)))

(* built-in deferred listeners — mirror queues jobs with debounce *)

module Markdown_mirror_listener_map = Map.Make (String)

let markdown_mirror_listener_states =
  Atomic.make Markdown_mirror_listener_map.empty

let update_markdown_mirror_listener_states f =
  let rec loop () =
    let current = Atomic.get markdown_mirror_listener_states in
    match f current with
    | `No_update result -> result
    | `Update (updated, result) ->
        if Atomic.compare_and_set markdown_mirror_listener_states current updated
        then result
        else loop ()
  in
  loop ()

let enqueue_markdown_mirror_listener repo (r : tx_report) =
  update_markdown_mirror_listener_states (fun current ->
      match Markdown_mirror_listener_map.find_opt repo current with
      | None ->
          `Update (Markdown_mirror_listener_map.add repo [ r ] current, true)
      | Some pending_rev ->
          `Update
            ( Markdown_mirror_listener_map.add repo (r :: pending_rev) current
            , false ))

type markdown_mirror_listener_batch =
  | Markdown_mirror_reports of tx_report list
  | Markdown_mirror_empty

let take_markdown_mirror_listener_batch repo =
  update_markdown_mirror_listener_states (fun current ->
      match Markdown_mirror_listener_map.find_opt repo current with
      | None -> `No_update Markdown_mirror_empty
      | Some [] ->
          `Update
            ( Markdown_mirror_listener_map.remove repo current
            , Markdown_mirror_empty )
      | Some pending_rev ->
          `Update
            ( Markdown_mirror_listener_map.add repo [] current
            , Markdown_mirror_reports (List.rev pending_rev) ))

let run_markdown_mirror_listener_report repo (r : tx_report) =
  try
    Db_worker_effect.async (fun () ->
        Db_worker_effect.map (fun _ -> ())
          (Markdown_mirror.handle_tx_report repo r
             { Markdown_mirror.default_opts with defer = true }))
  with e ->
    Worker_log.error "markdown-mirror/listener-failed"
      [ ("repo", repo); ("error", Printexc.to_string e) ]

let rec schedule_markdown_mirror_listener_drain repo =
  ignore (Timers.set_timeout 0 (fun () -> drain_markdown_mirror_listener repo))

and drain_markdown_mirror_listener repo =
  match take_markdown_mirror_listener_batch repo with
  | Markdown_mirror_empty -> ()
  | Markdown_mirror_reports reports ->
      List.iter (run_markdown_mirror_listener_report repo) reports;
      (* Reports can arrive while this batch is being reduced to mirror jobs.
         Schedule one trailing drain so those reports are not stranded. *)
      schedule_markdown_mirror_listener_drain repo

let markdown_mirror_listener repo (r : tx_report) =
  (* cljs defers the mirror handler with p/do!. Native Db_worker_effect.async
     executes synchronously, so queue the immutable report and reduce it on a
     platform timer instead. The per-repo queue preserves transaction order
     and prevents overlapping drains when timer callbacks use native threads. *)
  if enqueue_markdown_mirror_listener repo r then
    schedule_markdown_mirror_listener_drain repo

let register_markdown_mirror_listener () =
  register "markdown-mirror" markdown_mirror_listener

(* cljs platform/post-message! :capture-error {:error msg :payload data
   :extra extra} — delivered to the owning client. *)
let capture_error (api : string) (payload : Wire.t) (extra : Wire.t) : unit =
  Worker_message.post_to_owner ~kind:"capture-error"
    ~transit_payload:
      (Transit_codec.to_string
         (Wire.Array
            [ Wire.keyword "capture-error"
            ; Wire.Map
                [ Wire.keyword "error", Wire.String api
                ; Wire.keyword "payload", payload
                ; Wire.keyword "extra", extra ] ]))

(* sync-deps: capture-error reporting *)

let init () =
  register_markdown_mirror_listener ();
  Sync_deps.capture_error := Some capture_error

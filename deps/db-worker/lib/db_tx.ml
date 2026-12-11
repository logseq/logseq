(* logseq.db/transact! + transact-sync — normalize tx-data, expand
   deletions, run the worker pipeline, validate, and commit through the
   datascript conn. Single-threaded worker: the cljs CAS retry loop can
   never actually retry (no concurrent writers), but the shape is kept. *)

open Datascript

(* cljs *transact-pipeline-fn — registered by the worker pipeline port.
   Identity until registered (cljs behaves the same when nil). *)
let transact_pipeline_fn : (tx_report -> tx_report) option ref = ref None

(* cljs db-validate/validate-tx-report — registered when validate.cljs is
   ported. Returns (valid?, errors). *)
let validate_tx_report_fn
    : (tx_report -> bool * string list) option ref =
  ref None

let tx_meta_lookup (tx_meta : tx_meta) (k : attr) : value option =
  match List.find_opt (fun (a, _) -> a = k) tx_meta with
  | Some (_, v) -> Some v
  | None -> None

let tx_meta_flag (tx_meta : tx_meta) (k : attr) : bool =
  match tx_meta_lookup tx_meta k with
  | Some (Bool b) -> b
  | Some Nil | None -> false
  | Some _ -> true

(* per-conn flags — cljs conn is a map (:batch-tx? :skip-store?
   :skip-validate-db?). Ours is opaque; track flags by physical identity. *)
type conn_flags =
  { mutable batch_tx : bool
  ; mutable skip_store : bool
  ; mutable skip_validate : bool
  }

(* Flags are looked up by physical identity (==): a structural Hashtbl on
   conn is unsound because conn's contents mutate as the db changes,
   changing its hash and losing the flags between calls. Few conns exist
   (live + temp), so an assoc list suffices. Entries must be released when
   a temp batch finishes or a graph closes. *)
let conn_flags_list : (conn * conn_flags) list ref = ref []

(* cljs *batch-tx-report?* — a dynamic var bound only while the
   batch-transact! body runs; inner ldb/transact! reports read it when
   tagging :batch-tx-report? in tx-meta. The conn :batch-tx? flag is a
   separate conn attribute (nesting guard): a stale :batch-tx? must not
   tag reports. *)
let inside_batch_tx : bool ref = ref false

let flags_of (conn : conn) : conn_flags =
  match List.find_opt (fun (c, _) -> c == conn) !conn_flags_list with
  | Some (_, f) -> f
  | None ->
    let f = { batch_tx = false; skip_store = false; skip_validate = false } in
    conn_flags_list := (conn, f) :: !conn_flags_list;
    f

(* Remove only this physical conn; nested batches keep their outer flags. *)
let release_flags (conn : conn) : unit =
  conn_flags_list := List.filter (fun (c, _) -> c != conn) !conn_flags_list

(* Match on the callback result rather than using Fun.protect: Melange
   cannot restore raw backtraces, and must preserve the original exception. *)
let with_temp_conn_cleanup conn key f =
  let cleanup () =
    unlisten conn key;
    release_flags conn
  in
  match f () with
  | result -> cleanup (); result
  | exception exn -> cleanup (); raise exn

(* ---- ldb/transact! tx-data normalization ---- *)

let strip_attrs =
  [ "block/children"; "block/meta"; "block/top?"; "block/bottom?"
  ; "block/anchor"; "block/level"; "block/container"; "db/other-tx"
  ; "block/unordered"; "block.temp/load-status" ]

let is_block_temp_attr (a : attr) : bool =
  let n = String.length "block.temp/" in
  String.length a > n && String.sub a 0 n = "block.temp/"

let rec strip_temp_from_value (v : value) : value =
  match v with
  | List vs -> List (strip_temp_list vs)
  | Vector vs -> Vector (strip_temp_list vs)
  | Set vs -> Set (strip_temp_list vs)
  | Map kvs ->
    Map
      (List.filter_map
         (fun (k, x) ->
           match k with
           | Keyword a | String a when is_block_temp_attr a -> None
           | _ -> Some (k, strip_temp_from_value x))
         kvs)
  | _ -> v

and strip_temp_list (vs : value list) : value list =
  List.filter_map
    (fun v -> match v with Nil -> None | _ -> Some (strip_temp_from_value v))
    vs

let rec strip_temp_attrs (attrs : (attr * tx_value) list) : (attr * tx_value) list =
  List.filter_map
    (fun (a, tv) ->
      if is_block_temp_attr a then None
      else
        let tv' =
          match tv with
          | One_value v -> One_value (strip_temp_from_value v)
          | Many_values vs -> Many_values (strip_temp_list vs)
          | One_entity te -> One_entity { te with attrs = strip_temp_attrs te.attrs }
          | Many_entities tes ->
            Many_entities
              (List.map (fun (te : tx_entity) -> { te with attrs = strip_temp_attrs te.attrs }) tes)
        in
        Some (a, tv'))
    attrs

let normalize_tx (txs : tx_op list) : tx_op list =
  List.filter_map
    (fun tx ->
      match tx with
      | Entity te ->
        let te =
          { te with
            attrs =
              te.attrs
              |> List.filter (fun (a, _) -> not (List.mem a strip_attrs))
              |> strip_temp_attrs
          }
        in
        if te.db_id = None && te.attrs = [] then None
        else if
          List.exists
            (fun (a, tv) ->
              a = "db/ident" && tv = One_value (Keyword "block/path-refs"))
            te.attrs
        then None
        else Some (Entity te)
      | Add (r, a, v) ->
        if is_block_temp_attr a then None
        else Some (Add (r, a, strip_temp_from_value v))
      | Retract (r, a, v) ->
        if is_block_temp_attr a then None
        else Some (Retract (r, a, Option.map strip_temp_from_value v))
      | RetractAttr (_, a) ->
        if is_block_temp_attr a then None else Some tx
      | _ -> Some tx)
    txs

let prepare_tx_ops (db : db) (tx_meta : tx_meta) (tx_ops : tx_op list) =
  let tx_ops = normalize_tx tx_ops in
  let outliner_op =
    match tx_meta_lookup tx_meta "outliner-op" with
    | Some (Keyword s) | Some (String s) -> s
    | _ -> ""
  in
  let tx_ops = Delete_blocks.expand_delete_blocks_tx db tx_ops ~outliner_op in
  tx_ops @ Delete_blocks.update_refs_history db tx_ops

let pipeline_imported_data tx_meta =
  tx_meta_flag tx_meta "logseq.graph-parser.exporter/imported-data?"
  || tx_meta_flag tx_meta "logseq.db.sqlite.export/imported-data?"

let pipeline_derives_extra_data tx_meta =
  not
    (tx_meta_flag tx_meta "sync-download-graph?"
     || tx_meta_flag tx_meta "reverse?"
     || tx_meta_flag tx_meta "transact-remote?"
     || pipeline_imported_data tx_meta)

let pipeline_refs_need_recalculated tx_meta =
  match tx_meta_lookup tx_meta "outliner-op" with
  | Some (Keyword "collapse-expand-blocks" | Keyword "delete-blocks") -> false
  | _ -> not (tx_meta_flag tx_meta "undo?" || tx_meta_flag tx_meta "redo?")

let pipeline_refs_enabled tx_meta =
  let outliner_refs =
    match tx_meta_lookup tx_meta "outliner-op" with
    | Some (Keyword _) -> pipeline_refs_need_recalculated tx_meta
    | _ -> false
  in
  outliner_refs || tx_meta_flag tx_meta "rtc-tx?"
  || tx_meta_flag tx_meta "rtc-op?" || pipeline_imported_data tx_meta

let pipeline_rebuilds_refs tx_meta =
  (pipeline_derives_extra_data tx_meta || pipeline_imported_data tx_meta)
  && pipeline_refs_enabled tx_meta

(* ---- transact-sync ---- *)

exception Invalid_tx of string

(* cljs d/with — apply tx-ops to a db value without touching storage.
   `transact` would persist each intermediate report's datoms to the db's
   storage_ref immediately (and again on conn commit); stripping the ref
   keeps the report pure. The ref is restored on db_after so the resulting
   db keeps its storage for the commit below and later reads/writes. *)
let with_report ~tx_meta (db : db) (tx_ops : tx_op list) : tx_report =
  let report = transact ~tx_meta { db with storage_ref = None } tx_ops in
  { report with db_after = { report.db_after with storage_ref = db.storage_ref } }

(* cljs compare-and-set! + dc/store-after-transact! + dc/run-callbacks —
   install the pipeline's report as-is so listeners see its tempids
   (including :db/current-tx) and storage persists its tail once.
   Single-threaded worker: the CAS can never fail, matching the shape kept
   in transact_sync below. *)
let commit_tx_report (conn : conn) (report : tx_report) : tx_report =
  Datascript.apply_report conn report

let should_run_pipeline (conn : conn) (db : db) (tx_meta : tx_meta) : bool =
  Ldb.db_based_graph db
  && not
       (tx_meta_flag tx_meta "rtc-download-graph?"
        || tx_meta_flag tx_meta "reset-conn!"
        || tx_meta_flag tx_meta "initial-db?"
        || tx_meta_flag tx_meta "skip-validate-db?"
        || (flags_of conn).skip_validate
        || tx_meta_flag tx_meta "logseq.graph-parser.exporter/new-graph?"
        || tx_meta_flag tx_meta "transact-new-graph-refs?")

let remote_migration tx_meta =
  tx_meta_flag tx_meta "rtc-tx?" && tx_meta_flag tx_meta "db-migrate?"

let should_validate_pipeline_result (tx_meta : tx_meta) : bool =
  not (tx_meta_flag tx_meta "fix-db?" || remote_migration tx_meta)

type before_validation = tx_report -> datom list

let finalizer_eligible conn db tx_meta =
  should_run_pipeline conn db tx_meta && pipeline_rebuilds_refs tx_meta
  && Option.is_some !transact_pipeline_fn

let throw_if_page_has_block_parent (db : db) (tx_data : datom list) =
  let bad =
    List.exists
      (fun (d : datom) ->
        d.added && d.a = "block/parent"
        &&
        (match Datascript.entity db (Entity_id d.e) with
         | Some e when Ldb.is_page e ->
           (match Ldb.value e "block/parent" with
            | Some (Ref pid) when pid = (match d.v with Ref r -> r | _ -> -1) ->
              (match Datascript.entity db (Entity_id pid) with
               | Some p -> not (Ldb.is_page p)
               | None -> false)
            | _ -> false)
         | _ -> false))
      tx_data
  in
  if bad then
    invalid_arg
      (Printf.sprintf "Page can't have block as parent (tx-count %d)"
         (List.length tx_data))

let transact_invalid_callback
    : (tx_report -> string list -> unit) option ref =
  ref None

(* cljs catch in transact-sync: log :transact-failed {:tx-meta :tx-count
   :error} unless suppressed by tx-meta flags. *)
let log_transact_failed (tx_meta : tx_meta) (tx_ops : tx_op list) (e : exn) :
    unit =
  let suppressed =
    tx_meta_flag tx_meta "db-sync/suppress-transact-failed-log?"
    || (tx_meta_flag tx_meta
          "db-sync/suppress-stale-rebase-transact-failed-log?"
        &&
        (match e with
         | Dispatcher.Exn_info (_, kvs) ->
             List.assoc_opt (Wire.Keyword "error") kvs
             = Some (Wire.Keyword "entity-id/missing")
         | _ -> false))
  in
  if not suppressed then
    Worker_log.error "transact-failed"
      [ ( "tx-meta"
        , Ds_wire.edn_of_transit (Ds_wire.transit_of_tx_meta tx_meta) )
      ; "tx-count", string_of_int (List.length tx_ops)
      ; "error", Printexc.to_string e ]

let rec transact_sync_ ?(before_validation : before_validation option)
    (conn : conn) (tx_ops : tx_op list) (tx_meta : tx_meta)
    : tx_report =
  if tx_ops = [] then
    { db_before = Conn.db conn
    ; db_after = Conn.db conn
    ; tx_data = []
    ; tempids = []
    ; tx_meta
    }
  else begin
    let db = Conn.db conn in
    if Option.is_some before_validation && not (finalizer_eligible conn db tx_meta)
    then invalid_arg "Before-validation finalizer requires the canonical worker pipeline";
    if should_run_pipeline conn db tx_meta then begin
      let report0 = with_report ~tx_meta db tx_ops in
      let report =
        match !transact_pipeline_fn with
        | Some f -> f report0
        | None -> report0
      in
      let report =
        match before_validation with
        | None -> report
        | Some finalize ->
            if not (finalizer_eligible conn db tx_meta) then
              invalid_arg "Before-validation finalizer lost the canonical worker pipeline";
            match finalize report with
            | [] -> report
            | datoms ->
                let tail = with_report ~tx_meta report.db_after
                    (List.map (fun d -> Raw_datom d) datoms) in
                { report with db_after = tail.db_after
                ; tx_data = report.tx_data @ tail.tx_data }
      in
      if not (remote_migration tx_meta) then
        throw_if_page_has_block_parent report.db_after report.tx_data;
      let valid, errors =
        if should_validate_pipeline_result tx_meta then
          match !validate_tx_report_fn with
          | Some f -> f report
          | None -> (true, [])
        else (true, [])
      in
      if not valid then begin
        if Conn.db conn == db then begin
          (match !transact_invalid_callback with
           | Some f -> f report errors
           | None -> ());
          (* cljs throw-invalid-tx! — log/error :invalid-data debug-data *)
          Worker_log.error "invalid-data"
            [ ( "tx-meta"
              , Ds_wire.edn_of_transit (Ds_wire.transit_of_tx_meta tx_meta) )
            ; "tx-count", string_of_int (List.length tx_ops)
            ; "pipeline-tx-count",
              string_of_int (List.length report.tx_data)
            ; "error-count", string_of_int (List.length errors)
            ; "errors", String.concat "; " errors ];
          raise
            (Invalid_tx
               (Printf.sprintf "DB write failed with invalid data (%d errors)"
                  (List.length errors)))
        end else
          transact_sync_ ?before_validation conn tx_ops tx_meta
      end
      else if report.tx_data <> [] then
        (* cljs compare-and-set! — conn must still hold the db the report
           was computed from; a concurrent commit (e.g. inside the
           pipeline fn) retries from the live db *)
        if Conn.db conn == db then begin
          ignore (commit_tx_report conn report);
          report
        end else
          transact_sync_ ?before_validation conn tx_ops tx_meta
      else report
    end else
      transact_conn ~tx_meta conn tx_ops
  end

let transact_sync ?before_validation (conn : conn) (tx_ops : tx_op list) (tx_meta : tx_meta)
    : tx_report =
  try transact_sync_ ?before_validation conn tx_ops tx_meta
  with e ->
    log_transact_failed tx_meta tx_ops e;
    raise e

(* ldb/transact! — worker path always takes the conn branch *)
let transact ?before_validation ?(tx_meta : tx_meta = [])
    (conn : conn) (tx_ops : tx_op list)
    : tx_report =
  let tx_ops = prepare_tx_ops (Conn.db conn) tx_meta tx_ops in
  if tx_ops = [] then
    { db_before = Conn.db conn
    ; db_after = Conn.db conn
    ; tx_data = []
    ; tempids = []
    ; tx_meta
    }
  else
    let flags = flags_of conn in
    let tx_meta =
      (if !inside_batch_tx then ("batch-tx-report?", Bool true) :: tx_meta
       else tx_meta)
      |> fun m -> if flags.skip_store then ("skip-store?", Bool true) :: m else m
    in
    transact_sync ?before_validation conn tx_ops tx_meta

(* ldb/batch-transact-with-temp-conn! — batched txs on an isolated in-memory
   conn (reads storage-backed data, never writes), then a single commit.
   cljs opts {:listen-db :before-commit}: listen-db receives each temp-conn
   tx-report; before-commit runs after the batch fn, before the live
   commit — throwing aborts without touching conn. *)
let batch_transact_with_temp_conn ?(tx_meta : tx_meta = [])
    ?(listen_db : (tx_report -> unit) option)
    ?(before_commit : (unit -> unit) option) (conn : conn)
    (f : conn -> unit) : tx_report option =
  (* cljs conn-from-db fork avoids d/store — strip storage so the temp
     conn can read but never write. *)
  let temp = conn_from_db { (Conn.db conn) with storage_ref = None } in
  (* cljs swap! temp-conn assoc :batch-tx? :skip-store? :skip-validate-db? *)
  let fl = flags_of temp in
  fl.batch_tx <- true;
  fl.skip_store <- true;
  fl.skip_validate <- true;
  let collected : datom list list ref = ref [] in
  let key =
    listen temp "temp-conn-batch-tx" (fun (r : tx_report) ->
        collected := r.tx_data :: !collected;
        match listen_db with
        | Some l -> l r
        | None -> ())
  in
  let tx_data =
    with_temp_conn_cleanup temp key (fun () ->
        f temp;
        (match before_commit with
         | Some g -> g ()
         | None -> ());
        List.concat (List.rev !collected))
  in
  if tx_data = [] then None
  else
    Some
      (transact ~tx_meta conn
         (List.map (fun d -> Raw_datom d) tx_data))

(* ldb/batch-transact! — batch on the real conn: inner transacts run
   with :skip-store?/:batch-tx-report? tx-meta, then the aggregated
   tx-data commits once via a synthesized report. apply_report is the
   conn's install+store-tail+notify path — the same epilogue cljs
   performs manually with d/store + tail bookkeeping + run-callbacks.
   On error cljs does a plain reset! back to db-before (silent, no
   store, no callbacks); an empty-tx-data apply_report restores the db
   and listeners all skip empty reports — the closest public
   equivalent. Not nestable. *)
exception Batch_tx_nested

let batch_transact ?(tx_meta : tx_meta = [])
    ?(listen_db : (tx_report -> unit) option) (conn : conn)
    (f : conn -> unit) : tx_report =
  let flags = flags_of conn in
  let db_before = Conn.db conn in
  if flags.batch_tx then raise Batch_tx_nested;
  let collected : datom list ref = ref [] in
  let key =
    listen conn "batch-tx" (fun (r : tx_report) ->
        collected := List.rev_append r.tx_data !collected;
        match listen_db with
        | Some l -> l r
        | None -> ())
  in
  let cleanup () =
    unlisten conn key;
    flags.skip_store <- false;
    flags.batch_tx <- false
  in
  flags.skip_store <- true;
  flags.batch_tx <- true;
  (* cljs (binding [*batch-tx-report?* true] (batch-tx-fn conn)) — bound
     only around the body so inner reports are tagged. *)
  let prev_inside = !inside_batch_tx in
  inside_batch_tx := true;
  let batch_error =
    try f conn; None with e -> Some e
  in
  inside_batch_tx := prev_inside;
  let batch_tx_data = List.rev !collected in
  collected := [];
  match batch_error with
  | Some e ->
      cleanup ();
      (try
         ignore
           (commit_tx_report conn
              { db_before = Conn.db conn
              ; db_after = db_before
              ; tx_meta
              ; tx_data = []
              ; tempids = [] })
       with _ -> ());
      raise e
  | None ->
      cleanup ();
      let report =
        { db_before
        ; db_after = Conn.db conn
        ; tx_meta = ("batch-final-tx-report?", Bool true) :: tx_meta
        ; tx_data = batch_tx_data
        ; tempids = [] }
      in
      if batch_tx_data <> [] then ignore (commit_tx_report conn report);
      (* cljs batch-transact!: (when-some [_ (storage/storage @conn)]
          (d/store @conn) (swap! (:atom conn) assoc :tx-tail []
          :db-last-stored @conn)) — batch-transact! bypasses the normal
         store-after-transact path, so it persists once via a full
         snapshot and drops the accumulated tx-tail; otherwise pre-batch
         tail datoms leak into the next store_tail. reset_schema is the
         only silent snapshot + in-memory-tail reset on conn (no listener
         notify — cljs run-callbacks happens only via commit_tx_report);
         store_tail [] clears the persisted tail written by apply_report
         above, leaving snapshot = post-batch db, tail = []. *)
      (match Datascript.storage (Conn.db conn) with
       | Some storage ->
           ignore
             (Datascript.reset_schema conn
                (Datascript.schema (Conn.db conn)));
           Datascript.store_tail storage []
       | None -> ());
      report

(* Runs [f] and returns the last tx-report committed on [conn] while it
   ran — [None] when [f] committed nothing. The ported outliner ops
   discard their transact results; Sync_deps hook adapters whose slot
   type returns the tx-report recover the commit here (every commit on
   conn notifies listeners through apply_report, including the final
   commit of batch_transact_with_temp_conn). *)
let last_report_during (conn : conn) (f : unit -> 'a) : tx_report option =
  let last = ref None in
  let key =
    listen conn "db-tx/last-report" (fun (r : tx_report) -> last := Some r)
  in
  (try
     let (_ : 'a) = f () in
     ()
   with e ->
     unlisten conn key;
     raise e);
  unlisten conn key;
  !last

(* The empty-report shape [transact] returns for a no-op tx — used by
   Sync_deps adapters whose op committed nothing. *)
let empty_report (conn : conn) : tx_report =
  { db_before = Conn.db conn; db_after = Conn.db conn; tx_data = []
  ; tempids = []; tx_meta = [] }

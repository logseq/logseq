(* frontend.worker.handler.search — search thread-api endpoints and the
   index-build machinery (idle loop, vector-index rebuild/upsert).

   init () registers:
   - Dispatcher.register endpoints:
       thread-api/search-blocks
       thread-api/search-upsert-blocks
       thread-api/search-delete-blocks
       thread-api/search-truncate-tables
       thread-api/search-build-blocks-indice
       thread-api/search-build-blocks-indice-in-worker
       thread-api/search-build-pages-indice
       thread-api/db-sync-invalidate-search-db  (db-core <invalidate-search-db!)
   - Db_listener.register "search" — the deferred :search db-listener method
   - Sync_deps.search_truncate_table hook for other packages that need to
     clear the FTS tables without depending on this module.

   cljs opens the :search sqlite conn in get-dbs during create-or-open-db;
   endpoint_lifecycle does the same via get-search-db, which also lazily
   opens it on first use (same path convention + create-tables-and-triggers!). *)

open Datascript
module Ev = Entity_view
module E = Db_worker_effect

(* ---- constants (cljs defs at top of handler/search.cljs) ---- *)

let search_db_version = 10

(* fts-id-keyed-search-db-version — the last version whose blocks_fts
   rows have rowids unrelated to their blocks rows. Such an index moves
   to rowid keys in place instead of a rebuild from the graph. *)
let fts_id_keyed_search_db_version = Search_index.fts_id_keyed_search_db_version

let search_index_build_batch_size = 200

let vector_embedding_batch_size = 32

let vector_embedding_parallelism = 2

let vector_embedding_max_batch_chars = vector_embedding_batch_size * 2048

let vector_embedding_max_title_length = 2048

let query_embedding_timeout_ms = 50.

let search_index_build_time_budget_ms = 8

let search_index_build_idle_status_ttl_ms = 2000.

let search_index_build_pause_ms = 300.

(* In-place search migrations through version 9 transform existing rows but
   never remove rows whose indexing contract changed. Version 10 excludes
   query-source rows, so older indexes must rebuild; future versions should
   opt back in only when their migration produces the same rows as a full
   rebuild. *)
let last_row_preserving_search_db_version = 9

let can_backfill_search_index version =
  search_db_version <= last_row_preserving_search_db_version
  && Search_index.needs_search_backfill version

let node_runtime () = Runtime_env.kind () = Runtime_env.Node

let is_blank s = Unicode.trim s = ""

(* Dirty tracking is per graph and lock-free. While a full rebuild is
   active, listener changes still write the current index (preserving the
   existing cancellation behavior), and are also accumulated because a later
   batch from the rebuild snapshot can overwrite them. The rebuild drains
   each graph's dirty UUIDs against a fresh DataScript snapshot before it
   marks the index complete. Atomic compare-and-set is needed because native
   rebuilds and listener callbacks run on different threads. *)
module Search_dirty_set = Set.Make (String)
module Search_dirty_map = Map.Make (String)

type search_dirty_build =
  { dirty_build_id : string
  ; dirty_ids : Search_dirty_set.t
  }

let search_dirty_builds = Atomic.make Search_dirty_map.empty

let update_search_dirty_builds f =
  let rec loop () =
    let current = Atomic.get search_dirty_builds in
    match f current with
    | `No_update result -> result
    | `Update (updated, result) ->
        if Atomic.compare_and_set search_dirty_builds current updated then
          result
        else loop ()
  in
  loop ()

let begin_search_dirty_build repo build_id =
  update_search_dirty_builds (fun current ->
      `Update
        ( Search_dirty_map.add repo
            { dirty_build_id = build_id; dirty_ids = Search_dirty_set.empty }
            current
        , () ))

let mark_search_dirty repo ids =
  match ids with
  | [] -> false
  | _ ->
      update_search_dirty_builds (fun current ->
          match Search_dirty_map.find_opt repo current with
          | Some build ->
              let dirty_ids =
                List.fold_left
                  (fun acc id -> Search_dirty_set.add id acc)
                  build.dirty_ids ids
              in
              `Update
                ( Search_dirty_map.add repo { build with dirty_ids } current
                , true )
          | None -> `No_update false)

module Vector_state_map = Map.Make (String)

type vector_index_state =
  { vector_epoch : int
  ; vector_pending_jobs : int
  }

let vector_index_states = Atomic.make Vector_state_map.empty

let vector_state_of repo states =
  match Vector_state_map.find_opt repo states with
  | Some state -> state
  | None -> { vector_epoch = 0; vector_pending_jobs = 0 }

let vector_index_epoch repo =
  (vector_state_of repo (Atomic.get vector_index_states)).vector_epoch

let vector_index_jobs_pending repo =
  (vector_state_of repo (Atomic.get vector_index_states)).vector_pending_jobs > 0

let update_vector_index_state repo f =
  let rec loop () =
    let current = Atomic.get vector_index_states in
    let updated = f (vector_state_of repo current) in
    if not (Atomic.compare_and_set vector_index_states current
              (Vector_state_map.add repo updated current))
    then loop ()
  in
  loop ()

let bump_vector_index_epoch repo =
  update_vector_index_state repo (fun state ->
      { state with vector_epoch = state.vector_epoch + 1 })

let begin_vector_index_job repo =
  update_vector_index_state repo (fun state ->
      { state with vector_pending_jobs = state.vector_pending_jobs + 1 })

let end_vector_index_job repo =
  update_vector_index_state repo (fun state ->
      { state with vector_pending_jobs = max 0 (state.vector_pending_jobs - 1) })

let invalidate_inflight_vector_index_work repo =
  if vector_index_jobs_pending repo then begin
    bump_vector_index_epoch repo;
    Search_index.truncate_vector_index (Worker_state.vector_index repo)
  end

let current_vector_index_for_epoch repo epoch expected =
  match Worker_state.vector_index repo with
  | Some current when current == expected && vector_index_epoch repo = epoch ->
      Some current
  | _ -> None

let clear_search_dirty_build repo build_id =
  update_search_dirty_builds (fun current ->
      match Search_dirty_map.find_opt repo current with
      | Some build when build.dirty_build_id = build_id ->
          `Update (Search_dirty_map.remove repo current, ())
      | _ -> `No_update ())

type search_dirty_take =
  | Dirty_ids of Search_dirty_set.t
  | Dirty_build_clean
  | Dirty_build_inactive

let take_search_dirty repo build_id =
  update_search_dirty_builds (fun current ->
      match Search_dirty_map.find_opt repo current with
      | Some build when build.dirty_build_id = build_id ->
          if Search_dirty_set.is_empty build.dirty_ids then
            `No_update Dirty_build_clean
          else
            `Update
              ( Search_dirty_map.add repo
                  { build with dirty_ids = Search_dirty_set.empty }
                  current
              , Dirty_ids build.dirty_ids )
      | _ -> `No_update Dirty_build_inactive)

type search_dirty_finish =
  | Dirty_finish_done
  | Dirty_finish_pending
  | Dirty_finish_inactive

let finish_search_dirty_build repo build_id =
  update_search_dirty_builds (fun current ->
      match Search_dirty_map.find_opt repo current with
      | Some build when build.dirty_build_id = build_id ->
          if Search_dirty_set.is_empty build.dirty_ids then
            `Update (Search_dirty_map.remove repo current, Dirty_finish_done)
          else `No_update Dirty_finish_pending
      | _ -> `No_update Dirty_finish_inactive)

let block_eid_of_uuid db uuid =
  match Seq.uncons (datoms db Avet ~a:"block/uuid" ~v:(Uuid uuid) ()) with
  | Some (d, _) -> Some d.e
  | None -> None

let apply_search_dirty_ids repo search_db conn ids =
  let id_list = Search_dirty_set.elements ids in
  match id_list with
  | [] -> []
  | _ ->
      let current_db = Datascript.db conn in
      let include_vector_title =
        Option.is_some (Worker_state.vector_index repo)
      in
      let eids = List.filter_map (block_eid_of_uuid current_db) id_list in
      let indexed =
        Search_index.index_batch current_db ~include_vector_title eids
      in
      let indexed_ids = Hashtbl.create (List.length indexed) in
      List.iter
        (fun (item : Search_index.index_item) ->
           Hashtbl.replace indexed_ids item.item_id ())
        indexed;
      let missing =
        List.filter (fun id -> not (Hashtbl.mem indexed_ids id)) id_list
      in
      if missing <> [] then Search_index.delete_blocks search_db missing;
      if indexed <> [] then Search_index.upsert_blocks search_db indexed;
      indexed

let drain_search_dirty repo build_id search_db conn =
  let items_by_id = Hashtbl.create 31 in
  let drained_ids = ref Search_dirty_set.empty in
  let rec loop () =
    match take_search_dirty repo build_id with
    | Dirty_ids ids ->
        drained_ids := Search_dirty_set.union ids !drained_ids;
        let indexed = apply_search_dirty_ids repo search_db conn ids in
        List.iter
          (fun (item : Search_index.index_item) ->
             Hashtbl.replace items_by_id item.item_id item)
          indexed;
        loop ()
    | Dirty_build_clean -> (
        match finish_search_dirty_build repo build_id with
        | Dirty_finish_done | Dirty_finish_inactive -> ()
        | Dirty_finish_pending -> loop ())
    | Dirty_build_inactive -> ()
  in
  loop ();
  ( !drained_ids
  , Hashtbl.fold (fun _ item acc -> item :: acc) items_by_id [] )

(* clear-search-index-builds! — cljs calls this from close-db-aux!. *)
let clear_search_index_builds repo =
  if Worker_state.search_index_build_id repo <> None
     || Worker_state.vector_index_rebuild_id repo <> None
  then bump_vector_index_epoch repo;
  Worker_state.clear_search_index_build_id repo;
  Worker_state.clear_vector_index_rebuild_id repo;
  update_search_dirty_builds (fun current ->
      if Search_dirty_map.mem repo current then
        `Update (Search_dirty_map.remove repo current, ())
      else `No_update ())

(* ---- get-search-db ---- *)

let sanitize_repo_name repo =
  String.map (fun c -> match c with '/' | '\\' | ':' -> '-' | c -> c) repo

let search_db_path repo =
  let base = Root_dir.worker_db_dir () in
  let sibling = sanitize_repo_name repo ^ "-search.sqlite" in
  (* SQLite may append -wal, -shm or -journal to the filename. *)
  if Common_sqlite.fits_storage_component (sibling ^ "-journal") then Filename.concat base sibling
  else
    (* Long legal graph names cannot use the historical sibling filename.
       Keep their derived search database inside the already bounded graph
       directory instead of rejecting the graph itself. *)
    match Graph_dir.repo_to_encoded_graph_dir_name repo with
    | Some dir -> Filename.concat (Filename.concat base dir) "search.sqlite"
    | None -> Filename.concat base sibling

(* cljs get-dbs/resolve-db-path: the search sqlite lives inside the
   graph's OPFS pool as "search/db.sqlite" (browser path is the identity
   through resolve-db-path); on node it is a sibling file.

   Raw open — the handle is NOT registered in *sqlite-conns. get-dbs
   registers its conn via open_search_db; scratch opens like
   <invalidate-search-db! must not, since the handle is closed in the
   same breath and a stale registration would hand a closed db to the
   next get_search_db. *)
let open_search_db_file repo : Sqlite.db =
  let db =
    if Worker_state.publishing () then Sqlite.open_db ~path:"/search-db.sqlite"
    else if Sqlite.pooled_runtime () then
      Sqlite.open_db_pool ~name:(Graph_dir.pool_name repo)
        ~path:"search/db.sqlite"
    else Sqlite.open_db ~path:(search_db_path repo)
  in
  (* cljs get-dbs runs enable-sqlite-wal-mode! on the search conn before
     any statement executes on it. The OPFS SAH pool has no shared-memory
     support, so a WAL-mode db file raises SQLITE_CANTOPEN on its first
     access unless locking_mode=exclusive is set first. *)
  try
    Common_sqlite.enable_wal ~manual_checkpoint:false db;
    Search_index.create_tables_and_triggers db;
    db
  with exn ->
    let error =
      try
        Sqlite.close db;
        exn
      with close_exn ->
        Pending_closes.note repo db;
        Failure
          (Printf.sprintf "Search initialization failed: %s; close failed: %s"
             (Printexc.to_string exn) (Printexc.to_string close_exn))
    in
    raise error

(* cljs get-dbs registers the :search conn in *sqlite-conns. *)
let open_search_db repo : Sqlite.db =
  let db = open_search_db_file repo in
  Worker_state.set_sqlite_conn_of repo Worker_state.Search db;
  db

let get_search_db repo : Sqlite.db option =
  match Worker_state.sqlite_conn_of repo Worker_state.Search with
  | Some db -> Some db
  | None -> (
      (* repo not opened through create-or-open-db has no search db *)
      match Worker_state.sqlite_conn repo with
      | None -> None
      | Some _ ->
          let db = open_search_db repo in
          Some db)

let search_index_version = Search_index.search_index_version

(* ---- expected vector-index metadata / persist ---- *)

let expected_vector_index_metadata () : (string * Wire.t) list =
  [ ( "embedding-model-id",
      (match Embedding.model_id () with
       | Some m -> Wire.String m
       | None -> Wire.Nil) );
    ("embedding-dimension", Wire.Int (Embedding.dimension ()));
    ("context-version", Wire.Int Search_index.vector_context_version) ]

let persist_vector_index_metadata repo : unit E.t =
  match Worker_state.vector_index repo with
  | Some index -> Vector_index.set_metadata index (expected_vector_index_metadata ())
  | None -> E.pure ()

let vector_index_path repo =
  if Sqlite.pooled_runtime () then "search/vector"
  else
    let base = Root_dir.worker_db_dir () in
    let dir =
      match Graph_dir.repo_to_encoded_graph_dir_name repo with
      | Some dir -> Filename.concat base dir
      | None -> base
    in
    Filename.concat dir "search/vector"

(* The metadata file is the vector index's completeness marker. It is
   written only after a full rebuild finishes, so a missing, malformed,
   or stale value means the on-disk vectors are either incomplete or
   belong to another embedding context. *)
let vector_index_metadata_matches ~path : bool E.t =
  let metadata_path = Filename.concat path "metadata.json" in
  E.catch
    (E.map
       (fun contents ->
          try
            let metadata = Json.parse contents in
            List.for_all
              (fun (key, expected) -> Wire.get key metadata = Some expected)
              (expected_vector_index_metadata ())
          with _ -> false)
       (File_sys.read_text metadata_path))
    (fun _ -> E.pure false)

let clear_vector_index_metadata ~path : unit E.t =
  E.catch
    (File_sys.remove (Filename.concat path "metadata.json"))
    (fun _ -> E.pure ())

let invalidate_vector_metadata_when_unindexed repo : unit E.t =
  match Worker_state.vector_index repo with
  | Some _ -> E.pure ()
  | None -> clear_vector_index_metadata ~path:(vector_index_path repo)

(* ---- build-id bookkeeping (cljs *search-index-build-ids /
   *vector-index-rebuild-ids) ---- *)

let start_vector_index_rebuild repo build_id =
  Worker_state.set_vector_index_rebuild_id repo build_id

let active_vector_index_rebuild repo build_id =
  match Worker_state.vector_index_rebuild_id repo with
  | Some id -> id = build_id
  | None -> false

let clear_vector_index_rebuild repo build_id =
  match Worker_state.vector_index_rebuild_id repo with
  | Some id when id = build_id -> Worker_state.clear_vector_index_rebuild_id repo
  | _ -> ()

let start_search_index_build repo =
  let build_id = Uuid_gen.uuid () in
  Worker_state.set_search_index_build_id repo build_id;
  build_id

let clear_search_index_build repo build_id =
  match Worker_state.search_index_build_id repo with
  | Some id when id = build_id -> Worker_state.clear_search_index_build_id repo
  | _ -> ()

exception Stale_index_build of string * string

let ensure_active_search_index_build repo build_id =
  match Worker_state.search_index_build_id repo with
  | Some id when id = build_id -> ()
  | _ -> raise (Stale_index_build (repo, build_id))

(* ---- report-search-index-progress! ---- *)

let report_search_index_progress repo (payload : Wire.t) : unit E.t =
  Broadcast.to_clients ~kind:"thread-api/search-index-build-progress"
    ~transit_payload:
      (Transit_codec.to_string
         (Wire.Array
            [ Wire.Keyword "thread-api/search-index-build-progress"
            ; Wire.Array [ Wire.String repo; payload ] ]));
  E.pure ()

let progress_payload ~build_id ~status ~stage ~progress ~processed ~total :
    Wire.t =
  Wire.kw_map
    [ ("build-id", Wire.String build_id); ("status", Wire.Keyword status)
    ; ("stage", Wire.Keyword stage); ("progress", Wire.Int progress)
    ; ("processed", Wire.Int processed); ("total", Wire.Int total) ]

(* ---- search-index-input-idle? / <wait-for-search-index-idle! ---- *)

let search_index_input_idle repo : bool =
  if node_runtime () then true
  else
    let idle_opt, fresh =
      match Worker_state.thread_atom "thread-atom/search-input-idle-status" with
      | Some status -> (
          match Wire.get repo status with
          | Some entry ->
              let fresh =
                match Wire.get "ts" entry with
                | Some (Wire.Float ts) ->
                    Time.epoch_ms_to_float (Time.now ()) -. ts
                    <= search_index_build_idle_status_ttl_ms
                | Some (Wire.Int ts) ->
                    Time.epoch_ms_to_float (Time.now ()) -. float_of_int ts
                    <= search_index_build_idle_status_ttl_ms
                | _ -> false
              in
              (Wire.get "idle?" entry, fresh)
          | None -> (None, false))
      | None -> (None, false)
    in
    (match fresh, idle_opt with
     | true, Some (Wire.Bool b) -> b
     | _ -> true)

let rec wait_for_search_index_idle repo build_id : unit E.t =
  ensure_active_search_index_build repo build_id;
  if search_index_input_idle repo then E.pure ()
  else
    E.bind (E.sleep search_index_build_pause_ms) (fun () ->
        wait_for_search_index_idle repo build_id)

(* ---- take-search-index-batch ---- *)

let take_search_index_batch (items : 'a list) batch_size time_budget_ms :
    'a list * 'a list =
  let start = Time.monotonic_now () in
  let rec loop batch remaining n =
    match remaining with
    | [] -> (List.rev batch, [])
    | x :: rest ->
        if
          n >= batch_size
          || (n > 0
              && Time.diff_monotonic_ms start (Time.monotonic_now ())
                 >= float_of_int time_budget_ms)
        then (List.rev batch, x :: rest)
        else loop (x :: batch) rest (n + 1)
  in
  loop [] items 0

(* ---- vector embedding helpers ---- *)

let validate_embedding_count blocks embeddings =
  if List.length blocks <> List.length embeddings then
    raise
      (Dispatcher.Exn_info
         ( "embedding result count mismatch",
           [ (Wire.Keyword "block-count", Wire.Int (List.length blocks))
           ; (Wire.Keyword "embedding-count", Wire.Int (List.length embeddings))
           ; ( Wire.Keyword "model-id",
               (match Embedding.model_id () with
                | Some m -> Wire.String m
                | None -> Wire.Nil) ) ] ))

let embeddable_index_block (b : Search_index.index_item) : bool =
  not (is_blank (Unicode.trim b.item_title))

(* vector-embedding-title — truncates at UTF-16 length > 2048. *)
let vector_embedding_title (b : Search_index.index_item) : string =
  let title =
    match b.item_vector_title with
    | Some t -> t
    | None -> b.item_title
  in
  Search_index.utf16_truncate ~max_units:vector_embedding_max_title_length title

let vector_embedding_batches (blocks : Search_index.index_item list) :
    Search_index.index_item list list =
  let rec loop remaining batch batch_chars result =
    match remaining with
    | [] -> (match batch with [] -> result | _ -> result @ [ List.rev batch ])
    | b :: rest ->
        let text = vector_embedding_title b in
        let text_chars = Array.length (Search_fuzzy.utf16_units text) in
        let full =
          List.length batch >= vector_embedding_batch_size
          || (batch <> []
              && batch_chars + text_chars > vector_embedding_max_batch_chars)
        in
        if full then loop rest [ b ] text_chars (result @ [ List.rev batch ])
        else loop rest (b :: batch) (batch_chars + text_chars) result
  in
  loop blocks [] 0 []

let rec lt_embed_index_batch_with_fallback (batch : Search_index.index_item list)
    : Search_index.index_item list E.t =
  E.catch
    (E.bind (Embedding.embed_texts (List.map vector_embedding_title batch))
       (fun embeddings ->
          validate_embedding_count batch embeddings;
          E.pure
            (List.map2
               (fun b emb -> { b with Search_index.item_embedding = Some emb })
               batch embeddings)))
    (fun exn ->
       match batch with
       | [ _ ] -> E.error exn
       | _ ->
           let split_index = List.length batch / 2 in
           let left = List.filteri (fun i _ -> i < split_index) batch in
           let right = List.filteri (fun i _ -> i >= split_index) batch in
           E.bind (lt_embed_index_batch_with_fallback left) (fun left_embedded ->
               E.bind (lt_embed_index_batch_with_fallback right)
                 (fun right_embedded -> E.pure (left_embedded @ right_embedded))))

(* <embed-index-batches — vector-embedding-parallelism workers draining a
   shared queue, results re-assembled in batch order. *)
let lt_embed_index_batches (batches : Search_index.index_item list list)
    : Search_index.index_item list E.t =
  match batches with
  | [] -> E.pure []
  | _ ->
      let queue = ref (List.mapi (fun i b -> (i, b)) batches) in
      let results : (int, Search_index.index_item list) Hashtbl.t =
        Hashtbl.create (List.length batches)
      in
      let pop_batch () =
        match !queue with
        | [] -> None
        | x :: rest -> queue := rest; Some x
      in
      let rec worker () : unit E.t =
        match pop_batch () with
        | None -> E.pure ()
        | Some (idx, batch) ->
            E.bind (lt_embed_index_batch_with_fallback batch)
              (fun embedded ->
                 Hashtbl.replace results idx embedded;
                 worker ())
      in
      let worker_count =
        min vector_embedding_parallelism (List.length batches)
      in
      E.bind
        (E.map (fun _ -> ())
           (E.all (List.init worker_count (fun _ -> worker ()))))
        (fun () ->
           E.pure
             (List.concat_map
                (fun idx ->
                   Option.value (Hashtbl.find_opt results idx) ~default:[])
                (List.init (List.length batches) Fun.id)))

(* <embed-index-blocks *)
let lt_embed_index_blocks repo (blocks : Search_index.index_item list) :
    Search_index.index_item list E.t =
  let blocks = List.filter embeddable_index_block blocks in
  if blocks <> [] && Option.is_some (Worker_state.vector_index repo) then
    lt_embed_index_batches (vector_embedding_batches blocks)
  else E.pure []

(* schedule-vector-index-upsert! *)
let schedule_vector_index_upsert repo (blocks : Search_index.index_item list)
    : unit =
  match blocks, Worker_state.vector_index repo with
  | _ :: _, Some vi ->
      let epoch = vector_index_epoch repo in
      begin_vector_index_job repo;
      (try
         E.async (fun () ->
             E.finally
               (E.catch
                  (E.bind (lt_embed_index_blocks repo blocks)
                     (fun vector_blocks ->
                        (match vector_blocks, current_vector_index_for_epoch repo epoch vi with
                         | _ :: _, Some current ->
                             Search_index.upsert_vector_blocks current vector_blocks
                         | _ -> ());
                        E.pure ()))
                  (fun exn ->
                     Worker_log.error "search/vector-index-upsert-failed"
                       [ ("repo", repo); ("error", Printexc.to_string exn) ];
                     clear_vector_index_metadata ~path:(vector_index_path repo)))
               (fun () ->
                  end_vector_index_job repo;
                  E.pure ()))
       with exn ->
         end_vector_index_job repo;
         raise exn)
  | _ -> ()

(* schedule-vector-index-rebuild! *)
let schedule_vector_index_rebuild repo build_id ~vector_epoch
    (indexed_blocks : Search_index.index_item list) : unit =
  match Worker_state.vector_index repo with
  | None -> ()
  | Some vi ->
      start_vector_index_rebuild repo build_id;
      let completed = ref false in
      begin_vector_index_job repo;
      (try
         E.async (fun () ->
          E.finally
            (E.catch
               (E.bind
                  (if indexed_blocks = [] then E.pure []
                   else
                     lt_embed_index_batches
                       (vector_embedding_batches indexed_blocks))
                  (fun vector_blocks ->
                     if active_vector_index_rebuild repo build_id then
                       match current_vector_index_for_epoch repo vector_epoch vi with
                       | Some current ->
                           Search_index.upsert_vector_blocks current vector_blocks;
                           completed := true;
                           E.pure ()
                       | None -> E.pure ()
                     else E.pure ()))
               (fun exn ->
                  if active_vector_index_rebuild repo build_id then
                    Worker_log.error "search/vector-index-rebuild-failed"
                      [ ("repo", repo); ("error", Printexc.to_string exn) ];
                  E.pure ()))
            (fun () ->
               end_vector_index_job repo;
               if active_vector_index_rebuild repo build_id && !completed then
                 E.map (fun _ -> ()) (persist_vector_index_metadata repo)
               else E.pure ())
          |> E.map (fun _ -> clear_vector_index_rebuild repo build_id))
       with exn ->
         end_vector_index_job repo;
         raise exn)

(* fts-rowid-migration-pause-ratio — the move waits this many times as
   long as its last batch took before the next one, so it takes at most
   a third of the worker's time. *)
let fts_rowid_migration_pause_ratio = 2.

(* <migrate-fts-to-rowid! — moves an index of
   fts_id_keyed_search_db_version to rowid-keyed FTS rows, copied from
   its own blocks table in paced batches. Queries keep reading the old
   blocks_fts, which its triggers keep complete, until the last step
   swaps the tables in 1 transaction. Stops when another build takes
   over or the index is truncated. *)
let lt_migrate_fts_to_rowid repo search_db build_id : unit E.t =
  let started_at = Time.epoch_ms_to_float (Time.now ()) in
  E.bind (E.sleep 0.) (fun () ->
      ensure_active_search_index_build repo build_id;
      let version = search_index_version search_db in
      let migrate_fts = version = fts_id_keyed_search_db_version in
      if can_backfill_search_index version
      then begin
        if migrate_fts then Search_index.start_fts_rowid_migration search_db;
        let conn = Endpoint_db.require_conn repo in
        let rec loop (after : int64) (pause_ms : float) : unit E.t =
          E.bind (E.sleep pause_ms) (fun () ->
              E.bind (wait_for_search_index_idle repo build_id) (fun () ->
                  if search_index_version search_db = version
                  then begin
                    let batch_started_at =
                      Time.epoch_ms_to_float (Time.now ())
                    in
                    match
                      (if migrate_fts then Search_index.copy_fts_rowid_batch
                       else Search_index.batch_last_rowid) search_db ~after
                        ~limit:search_index_build_batch_size
                    with
                    | Some after' ->
                        if version <> Search_index.pre_spelling_search_db_version then
                          Search_index.backfill_fuzzy_titles search_db ~after ~last:after';
                        Search_index.backfill_navigation search_db (Datascript.db conn)
                          ~after ~last:after';
                        loop after'
                          (fts_rowid_migration_pause_ratio
                          *. (Time.epoch_ms_to_float (Time.now ())
                              -. batch_started_at))
                    | None ->
                        if migrate_fts then
                          Search_index.finish_fts_rowid_migration search_db search_db_version
                        else Sqlite.exec search_db ~bind:[||]
                          ~sql:(Printf.sprintf "PRAGMA user_version = %d" search_db_version);
                        Worker_log.info "search/fts-rowid-migration-done"
                          [ ("repo", repo)
                          ; ( "ms"
                            , Printf.sprintf "%.0f"
                                (Time.epoch_ms_to_float (Time.now ())
                                 -. started_at) ) ];
                        E.pure ()
                  end
                  else E.pure ()))
        in
        loop 0L 0.
      end
      else E.pure ())

(* schedule-fts-rowid-migration! *)
let schedule_fts_rowid_migration repo search_db : unit =
  if Worker_state.search_index_build_id repo = None then
    let build_id = start_search_index_build repo in
    (* Timers.set_timeout defers the migration off this invoke's thread
       so it does not hold the global invoke mutex for its duration
       (native E.async/E.sleep run eagerly; see the build path below) *)
    ignore
      (Timers.set_timeout 0 (fun () ->
           (try
              E.async (fun () ->
                  E.finally
                    (E.catch
                       (lt_migrate_fts_to_rowid repo search_db build_id)
                       (fun exn ->
                          (match exn with
                           | Stale_index_build _ -> ()
                           | _ ->
                               Worker_log.error "search/fts-rowid-migration-failed"
                                 [ ("repo", repo)
                                 ; ("error", Printexc.to_string exn) ]);
                          E.pure ()))
                    (fun () -> E.pure (clear_search_index_build repo build_id)))
            with exn ->
              Worker_log.error "search/fts-rowid-migration-failed"
                [ ("repo", repo); ("error", Printexc.to_string exn) ])))

(* ---- <build-blocks-index! ---- *)

let lt_build_blocks_index repo search_db (conn : conn) build_id : unit E.t =
  ensure_active_search_index_build repo build_id;
  let vector_epoch = vector_index_epoch repo in
  let db = Datascript.db conn in
  (* Visibility walks parent and page indexes. Do that inside each batch
     so the browser can release weakly cached nodes between tasks. Count
     candidates for progress, including those we will skip. *)
  let block_ids = List.of_seq (Search_index.block_candidates db) in
  (* OPFS shares the renderer's memory budget. Yield between smaller
     batches so cached entities can be collected during a cold rebuild. *)
  let batch_size = if Sqlite.pooled_runtime () then 32 else search_index_build_batch_size in
  let total = List.length block_ids in
  let vector_index = Worker_state.vector_index repo in
  let include_vector_title = Option.is_some vector_index in
  let progress_for_fts processed =
    if total = 0 then 100
    else min 100 (int_of_float (100. *. float_of_int processed /. float_of_int total))
  in
  let report_progress progress processed total =
    report_search_index_progress repo
      (progress_payload ~build_id ~status:"running" ~stage:"search-index"
         ~progress ~processed ~total)
  in
  let rec loop remaining processed last_progress indexed_blocks_rev : unit E.t =
    ensure_active_search_index_build repo build_id;
    match remaining with
    | [] -> begin
        ensure_active_search_index_build repo build_id;
        let drain_conn =
          match Worker_state.datascript_conn repo with
          | Some current -> current
          | None -> conn
        in
        let dirty_ids, dirty_indexed =
          drain_search_dirty repo build_id search_db drain_conn
        in
        let vector_blocks =
          if include_vector_title then
            if Search_dirty_set.is_empty dirty_ids then
              List.rev indexed_blocks_rev
            else begin
              let merged = Hashtbl.create (max 1 total) in
              List.iter
                (fun (item : Search_index.index_item) ->
                   if not (Search_dirty_set.mem item.item_id dirty_ids) then
                     Hashtbl.replace merged item.item_id item)
                (List.rev indexed_blocks_rev);
              List.iter
                (fun (item : Search_index.index_item) ->
                   Hashtbl.replace merged item.item_id item)
                dirty_indexed;
              Hashtbl.fold (fun _ item acc -> item :: acc) merged []
            end
          else []
        in
        schedule_vector_index_rebuild repo build_id ~vector_epoch vector_blocks;
        (* close-db-aux cancels active builds before invalidating a partially
           indexed search db. Keep the active-build check and the completion
           stamp in one sqlite transaction so a close cannot be overwritten
           by a stale finishing build. *)
        Sqlite.transaction search_db (fun () ->
            ensure_active_search_index_build repo build_id;
            Sqlite.exec search_db
              ~sql:(Printf.sprintf "PRAGMA user_version = %d" search_db_version)
              ~bind:[||]);
        E.map
          (fun _ -> ())
          (report_search_index_progress repo
             (progress_payload ~build_id ~status:"completed"
                ~stage:"search-index" ~progress:100 ~processed:total ~total))
      end
    | _ ->
        let batch, remaining' =
          take_search_index_batch remaining batch_size
            search_index_build_time_budget_ms
        in
        let processed' = processed + List.length batch in
        let indexed = Search_index.index_batch db ~include_vector_title batch in
        let indexed_blocks_rev' =
          if include_vector_title then
            List.rev_append indexed indexed_blocks_rev
          else indexed_blocks_rev
        in
        let progress = progress_for_fts processed' in
        let should_report = progress > last_progress in
        E.bind
          (if indexed <> [] then begin
             Search_index.upsert_blocks search_db indexed;
             E.pure ()
           end
           else E.pure ())
          (fun () ->
             E.bind
               (if should_report then report_progress progress processed' total
                else E.pure ())
               (fun () ->
                  E.bind (E.sleep 0.) (fun () ->
                      loop remaining' processed'
                        (if should_report then progress else last_progress)
                        indexed_blocks_rev')))
  in
  E.bind
    (report_search_index_progress repo
       (progress_payload ~build_id ~status:"running" ~stage:"search-index"
          ~progress:0 ~processed:0 ~total))
    (fun () ->
       E.bind (wait_for_search_index_idle repo build_id) (fun () ->
           E.bind
             (clear_vector_index_metadata ~path:(vector_index_path repo))
             (fun () ->
                ensure_active_search_index_build repo build_id;
                Search_index.truncate_table search_db;
                Search_index.truncate_vector_index vector_index;
                loop block_ids 0 0 [])))

(* ---- option decoding (cljs :keys map) ---- *)

let decode_search_opts (t : Wire.t) : Search_index.search_opts =
  let bool k = match Wire.get k t with Some (Wire.Bool b) -> b | _ -> false in
  let int_opt k = match Wire.get k t with Some (Wire.Int n) -> Some n | _ -> None in
  let str_opt k = match Wire.get k t with Some (Wire.String s) -> Some s | _ -> None in
  let embedding_opt =
    match Wire.get "query-embedding" t with
    | Some (Wire.Array xs) ->
        Some (Array.of_list (List.filter_map Wire.as_float xs))
    | Some (Wire.List xs) ->
        Some (Array.of_list (List.filter_map Wire.as_float xs))
    | _ -> None
  in
  { Search_index.opt_limit =
      Option.value (int_opt "limit") ~default:100
  ; opt_search_limit = int_opt "search-limit"
  ; opt_page = str_opt "page"
  ; opt_enable_snippet = (
      match Wire.get "enable-snippet?" t with
      | Some (Wire.Bool b) -> b
      | _ -> true)
  ; opt_dev = bool "dev?"
  ; opt_code_only = bool "code-only?"
  ; opt_page_only = bool "page-only?"
  ; opt_page_ref = bool "page-ref?"
  ; opt_node_picker = bool "node-picker?"
  ; opt_node_class_ids = Option.map (fun ids ->
      List.map (fun id -> Option.get (Wire.as_int id)) (Wire.as_seq ids))
      (Wire.get "node-class-ids" t)
  ; opt_built_in = bool "built-in?"
  ; opt_exact_built_in_properties = bool "exact-built-in-properties?"
  ; opt_library_page_search = bool "library-page-search?"
  ; opt_include_breadcrumb = bool "include-breadcrumb?"
  ; opt_include_matched_count = bool "include-matched-count?"
  ; opt_enable_semantic_search = bool "feature/enable-semantic-search?"
  ; opt_remove_accents =
      Wire.get "feature/enable-search-remove-accents?" t <> Some (Wire.Bool false)
  ; opt_query_embedding = embedding_opt
  }

let block_result_to_wire (br : Search_index.block_result) : Wire.t =
  Wire.Map
    (List.map (fun (k, v) -> (Wire.Keyword k, Ds_wire.transit_of_value v)) br)

let outcome_to_wire (outcome : Search_index.search_outcome) : Wire.t =
  match outcome with
  | Search_index.Rows rows ->
      Wire.Array (List.map block_result_to_wire rows)
  | Search_index.Rows_with_count (rows, n) ->
      Wire.kw_map
        [ ("items", Wire.Array (List.map block_result_to_wire rows))
        ; ("matched-count", Wire.Int n) ]

(* cljs search-blocks — looks up conns and delegates. cljs derefs @conn
   inside search/search-blocks, so a missing conn is a hard failure. *)
let call_search_blocks repo q opts : Wire.t =
  let search_db = get_search_db repo in
  let vector_index = Worker_state.vector_index repo in
  match Worker_state.datascript_conn repo with
  | Some conn ->
      Read_query.run ~repo:(Some repo) ~name:"thread-api/search-blocks" (fun () ->
          outcome_to_wire
            (Search_index.search_blocks ~conn ~search_db ~vector_index ~q0:q ~opts))
  | None ->
      raise
        (Dispatcher.Exn_info
           ( "Missing worker graph connection",
             [ (Wire.Keyword "type", Wire.Keyword "db/missing-connection")
             ; (Wire.Keyword "repo", Wire.String repo) ] ))

(* <search-blocks — embeds the query when semantic search is on and no
   pre-computed :query-embedding was passed, with a 50ms timeout and
   warn+fallback on failure. *)
let lt_search_blocks repo q (opts : Search_index.search_opts) : Wire.t E.t =
  match
    ( Worker_state.vector_index repo
    , opts.opt_enable_semantic_search
    , opts.opt_page_only
    , opts.opt_query_embedding )
  with
  | Some _, true, false, None when not (is_blank q) ->
      let embedding =
        E.catch
          (E.map
             (fun embeddings ->
                validate_embedding_count [ q ] embeddings;
                List.nth_opt embeddings 0)
             (E.timeout (Embedding.embed_texts [ q ]) query_embedding_timeout_ms))
          (fun exn ->
             Worker_log.warn "search/query-embedding-failed"
               [ ("repo", repo); ("error", Printexc.to_string exn) ];
             E.pure None)
      in
      E.map (fun embedding ->
          call_search_blocks repo q { opts with opt_query_embedding = embedding })
        embedding
  | _ -> E.pure (call_search_blocks repo q opts)

(* ---- index-item <-> wire ---- *)

let index_item_of_wire (t : Wire.t) : Search_index.index_item =
  let str k = match Wire.get k t with Some (Wire.String s) -> Some s | _ -> None in
  let embedding =
    match Wire.get "embedding" t with
    | Some (Wire.Array xs) | Some (Wire.List xs) ->
        Some (Array.of_list (List.filter_map Wire.as_float xs))
    | _ -> None
  in
  Search_index.mk_index_item ~id:(Option.value (str "id") ~default:"")
    ~page:(Option.value (str "page") ~default:"")
    ~title:(Option.value (str "title") ~default:"")
    ~names:(match Wire.get "navigation-names" t with
      | Some names -> List.filter_map Wire.as_string (Wire.as_seq names)
      | None -> [])
    ?vector_title:(str "vector-title")
    ?embedding ()

let wire_of_index_item (it : Search_index.index_item) : Wire.t =
  Wire.kw_map
    ([ ("id", Wire.String it.item_id)
     ; ("page", Wire.String it.item_page)
     ; ("title", Wire.String it.item_title) ]
     @ (match it.item_names with
        | [] -> []
        | names -> ["navigation-names", Wire.Array (List.map (fun s -> Wire.String s) names)])
     @ (match it.item_vector_title with
        | Some t -> [ ("vector-title", Wire.String t) ]
        | None -> [])
     @ (match it.item_embedding with
        | Some emb ->
            [ ("embedding",
               Wire.Array (List.map (fun f -> Wire.Float f) (Array.to_list emb))) ]
        | None -> []))

(* ---- handlers ---- *)

let normalize_repo_args args =
  match args with
  | Wire.Nil :: rest -> Wire.String "" :: rest
  | _ -> args

let search_blocks_handler args : Wire.t E.t =
  let args = normalize_repo_args args in
  match args with
  | Wire.String repo :: Wire.String q :: option_rest ->
      let opts = match option_rest with t :: _ -> decode_search_opts t | [] -> Search_index.default_opts in
      lt_search_blocks repo q opts
  | _ -> invalid_arg "search-blocks expects (repo q option)"

let search_navigation args =
  match normalize_repo_args args with
  | [Wire.String repo; Wire.String q; options] ->
      let opts = decode_search_opts options in
      let conn = Endpoint_db.require_conn repo in
      let rows = match get_search_db repo with
        | None -> []
        | Some db -> Search_index.search_navigation ~conn db ~q ~opts in
      E.pure (outcome_to_wire (Search_index.Rows rows))
  | _ -> invalid_arg "search-navigation expects (repo q options)"

let upsert_search_items repo db items =
  E.bind (invalidate_vector_metadata_when_unindexed repo) (fun () ->
      Search_index.upsert_blocks db items;
      schedule_vector_index_upsert repo items;
      E.pure Wire.nil)

let search_upsert_blocks args : Wire.t E.t =
  let args = normalize_repo_args args in
  match args with
  | Wire.String repo :: blocks_w :: _ -> (
      match get_search_db repo with
      | None -> E.pure Wire.nil
      | Some db ->
          let decode wire =
            let item = index_item_of_wire wire in
            if item.item_id <> item.item_page || item.item_names <> [] then item
            else
              (* Updating a page clears its navigation keys, even when
                 the caller only supplies the searchable title. *)
              let graph = Datascript.db (Endpoint_db.require_conn repo) in
              match Datascript.entity graph (Lookup_ref ("block/uuid", Uuid item.item_id)) with
              | None -> item
              | Some page -> { item with item_names = Search_index.navigation_names (Ev.of_entity page) }
          in
          let items = List.map decode (Wire.as_seq blocks_w) in
          upsert_search_items repo db items)
  | _ -> invalid_arg "search-upsert-blocks expects (repo blocks)"

let search_delete_blocks args : Wire.t E.t =
  let args = normalize_repo_args args in
  match args with
  | Wire.String repo :: ids_w :: _ -> (
      match get_search_db repo with
      | None -> E.pure Wire.nil
      | Some db ->
          let ids = List.filter_map Wire.as_string (Wire.as_seq ids_w) in
          E.bind (invalidate_vector_metadata_when_unindexed repo) (fun () ->
              Search_index.delete_vector_blocks (Worker_state.vector_index repo) ids;
              Search_index.delete_blocks db ids;
              E.pure Wire.nil))
  | _ -> invalid_arg "search-delete-blocks expects (repo ids)"

let search_truncate_tables args : Wire.t E.t =
  let args = normalize_repo_args args in
  match args with
  | Wire.String repo :: _ -> (
      match get_search_db repo with
      | None -> E.pure Wire.nil
      | Some db ->
          Search_index.truncate_vector_index (Worker_state.vector_index repo);
          Search_index.truncate_table db;
          E.map
            (fun _ -> Wire.nil)
            (clear_vector_index_metadata ~path:(vector_index_path repo)))
  | _ -> invalid_arg "search-truncate-tables expects (repo)"

let search_build_blocks_indice args : Wire.t E.t =
  let args = normalize_repo_args args in
  match args with
  | Wire.String repo :: _ -> (
      match Worker_state.datascript_conn repo with
      | None -> E.pure Wire.nil
      | Some conn ->
          let include_vector_title =
            Option.is_some (Worker_state.vector_index repo)
          in
          E.pure
            (Wire.Array
               (List.map wire_of_index_item
                  (Search_index.build_blocks_indice ~include_vector_title
                     (Datascript.db conn)))))
  | _ -> invalid_arg "search-build-blocks-indice expects (repo)"

let search_build_blocks_indice_in_worker args : Wire.t E.t =
  let args = normalize_repo_args args in
  match args with
  | Wire.String repo :: rest -> (
      let force =
        match rest with
        | t :: _ -> (match Wire.as_bool t with Some b -> b | None -> false)
        | [] -> false
      in
      let run_build force =
        match get_search_db repo with
        | None -> E.pure Wire.nil
        | Some search_db -> (
            let version = search_index_version search_db in
            if version = search_db_version && not force then
              E.pure (Wire.Int version)
            else if can_backfill_search_index version
                    && not force then begin
              (* The index is complete, so search keeps working while it moves *)
              schedule_fts_rowid_migration repo search_db;
              E.pure (Wire.Int version)
            end
            else
              match Worker_state.datascript_conn repo with
              | None -> E.pure Wire.nil
              | Some conn ->
                  let build_id = start_search_index_build repo in
                  begin_search_dirty_build repo build_id;
                  let run () =
                    E.bind (E.sleep 0.) (fun () ->
                        E.finally
                          (E.catch
                             (lt_build_blocks_index repo search_db conn build_id)
                             (fun exn ->
                                (match exn with
                                 | Stale_index_build _ -> ()
                                 | _ ->
                                     Worker_log.error "search/index-build-failed"
                                       [ ("repo", repo)
                                       ; ("error", Printexc.to_string exn) ]);
                                E.pure ()))
                          (fun () ->
                             clear_search_dirty_build repo build_id;
                             if Worker_state.search_index_build_id repo
                                = Some build_id
                             then
                               E.map
                                 (fun _ -> clear_search_index_build repo build_id)
                                 (report_search_index_progress repo
                                    (Wire.kw_map
                                       [ ("build-id", Wire.String build_id)
                                       ; ("status", Wire.Keyword "idle") ]))
                             else begin
                               clear_search_index_build repo build_id;
                               E.pure ()
                             end))
                  in
                  E.map
                    (fun _ ->
                       (* cljs defers the build to the event loop so this
                          invoke returns immediately. Native E.sleep does
                          not defer — schedule it via Timers so the global
                          invoke mutex is released while the index builds.
                          The build works on the conn's immutable
                          datascript snapshot and writes only to the
                          search db (mutex-serialized per statement). *)
                       ignore
                         (Timers.set_timeout 0 (fun () ->
                              (try E.async run
                               with exn ->
                                 Worker_log.error "search/index-build-failed"
                                   [ ("repo", repo)
                                   ; ("error", Printexc.to_string exn) ])));
                       Wire.Keyword "started")
                    (report_search_index_progress repo
                       (progress_payload ~build_id ~status:"running"
                          ~stage:"search-index" ~progress:0 ~processed:0
                          ~total:0)))
      in
      (match Worker_state.vector_index repo with
       | Some _ when not force ->
           E.bind
             (vector_index_metadata_matches ~path:(vector_index_path repo))
             (fun metadata_matches -> run_build (not metadata_matches))
       | _ -> run_build force))
  | _ -> invalid_arg "search-build-blocks-indice-in-worker expects (repo)"

let search_build_pages_indice _args : Wire.t E.t = E.pure Wire.nil

(* <invalidate-search-db! — cljs db-core: truncates via the open :search
   conn; when absent (and not publishing) opens the search db file directly,
   truncates and closes. *)
let invalidate_search_db args : Wire.t E.t =
  let args = normalize_repo_args args in
  match args with
  | Wire.String repo :: _ -> (
      match Worker_state.sqlite_conn_of repo Worker_state.Search with
      | Some db ->
          Search_index.truncate_table db;
          Search_index.truncate_vector_index (Worker_state.vector_index repo);
          E.map
            (fun _ -> Wire.nil)
            (clear_vector_index_metadata ~path:(vector_index_path repo))
      | None ->
          if Worker_state.publishing () then E.pure Wire.nil
          else
            (* cljs <invalidate-search-db!: even without a cached conn it
               opens the pool's search db and truncates it. cljs opens
               through platform/sqlite-open — the scratch conn never
               enters *sqlite-conns, so close leaves no stale handle. *)
            E.bind
              (Sqlite.prepare_pool ~name:(Graph_dir.pool_name repo))
              (fun () ->
                let db = open_search_db_file repo in
                (try Search_index.truncate_table db
                 with exn ->
                   Worker_log.error "search/invalidate-search-db-failed"
                     [ ("repo", repo); ("error", Printexc.to_string exn) ]);
                (try Sqlite.close db
                 with exn ->
                   Pending_closes.note repo db;
                   raise exn);
                E.map
                  (fun _ -> Wire.nil)
                  (clear_vector_index_metadata ~path:(vector_index_path repo))))
  | _ -> invalid_arg "db-sync-invalidate-search-db expects (repo)"

(* ---- db-listener :search method ----

   cljs db-listener :search (handler/search.cljs): on each committed tx,
   sync-search-indice then call the delete/upsert thread-api fns. Skipped
   for tx-meta :from-disk? and graph-parser file imports, whose loader
   performs a separate full index build. sqlite.build EDN imports commit a
   normal user-visible transaction, so they use this transaction-scoped
   listener like ordinary edits. *)

module Search_listener_map = Map.Make (String)

let search_listener_states = Atomic.make Search_listener_map.empty

let update_search_listener_states f =
  let rec loop () =
    let current = Atomic.get search_listener_states in
    match f current with
    | `No_update result -> result
    | `Update (updated, result) ->
        if Atomic.compare_and_set search_listener_states current updated then
          result
        else loop ()
  in
  loop ()

let enqueue_search_listener repo (r : tx_report) =
  update_search_listener_states (fun current ->
      match Search_listener_map.find_opt repo current with
      | None ->
          `Update (Search_listener_map.add repo [ r ] current, true)
      | Some pending_rev ->
          `Update
            (Search_listener_map.add repo (r :: pending_rev) current, false))

type search_listener_batch =
  | Search_listener_reports of tx_report list
  | Search_listener_empty

let take_search_listener_batch repo =
  update_search_listener_states (fun current ->
      match Search_listener_map.find_opt repo current with
      | None -> `No_update Search_listener_empty
      | Some [] ->
          `Update
            (Search_listener_map.remove repo current, Search_listener_empty)
      | Some pending_rev ->
          `Update
            ( Search_listener_map.add repo [] current
            , Search_listener_reports (List.rev pending_rev) ))

let discard_search_listener_work repo =
  let had_work =
    update_search_listener_states (fun current ->
        if Search_listener_map.mem repo current then
          `Update (Search_listener_map.remove repo current, true)
        else `No_update false)
  in
  if had_work then begin
    bump_vector_index_epoch repo;
    (match Worker_state.sqlite_conn_of repo Worker_state.Search with
     | Some db -> Search_index.truncate_table db
     | None -> ());
    Search_index.truncate_vector_index (Worker_state.vector_index repo)
  end

let run_search_listener_report repo (r : tx_report) : unit E.t =
  try
    let meta k =
      match List.assoc_opt k r.tx_meta with
      | Some (Bool b) -> b
      | _ -> false
    in
    if meta "from-disk?"
       || meta "logseq.graph-parser.exporter/imported-data?"
    then Db_worker_effect.pure ()
    else
      let include_vector_title =
        Option.is_some (Worker_state.vector_index repo)
      in
      match Search_index.sync_search_indice ~include_vector_title r with
      | None -> Db_worker_effect.pure ()
      | Some { Search_index.blocks_to_remove; blocks_to_add } ->
          let dirty_ids =
            List.sort_uniq compare
              (blocks_to_remove
              @ List.map
                  (fun (item : Search_index.index_item) -> item.item_id)
                  blocks_to_add)
          in
          ignore (mark_search_dirty repo dirty_ids);
          Db_worker_effect.catch
            (Db_worker_effect.bind
               (search_delete_blocks
                  [ Wire.String repo
                  ; Wire.Array
                      (List.map (fun s -> Wire.String s) blocks_to_remove) ])
               (fun _ ->
                 (* The listener already has names from the transaction
                    snapshot. Only external wire input needs enrichment. *)
                 match get_search_db repo with
                 | None -> E.pure ()
                 | Some db -> E.map (fun _ -> ()) (upsert_search_items repo db blocks_to_add)))
            (fun e ->
              Worker_log.error "search/sync-search-indice-failed"
                [ ("repo", repo); ("error", Printexc.to_string e) ];
              Db_worker_effect.pure ())
  with e ->
    Worker_log.error "search/search-listener-failed"
      [ ("repo", repo); ("error", Printexc.to_string e) ];
    Db_worker_effect.pure ()

let rec schedule_search_listener_drain repo =
  ignore (Timers.set_timeout 0 (fun () -> drain_search_listener repo))

and drain_search_listener repo =
  match take_search_listener_batch repo with
  | Search_listener_empty -> ()
  | Search_listener_reports reports ->
      let rec process reports =
        match reports with
        | [] -> schedule_search_listener_drain repo
        | report :: rest ->
            let task = run_search_listener_report repo report in
            if E.is_pending task then
              E.on_any task
                (fun () -> process rest)
                (fun _ -> process rest)
            else process rest
      in
      process reports

let search_listener repo (r : tx_report) : unit =
  (* cljs wraps the whole handler in p/do! — the index update is deferred
     so it does not block the commit's broadcast to the main thread. Native
     timer callbacks run on separate threads, so the per-graph queue also
     keeps transaction index updates ordered and non-overlapping. *)
  if enqueue_search_listener repo r then schedule_search_listener_drain repo

(* ---- init wiring ---- *)

let substring_block_exists search_db query limit ~matches =
  Search_index.substring_block_exists search_db query ~limit ~matches

let register_search_endpoints () =
  Dispatcher.register "thread-api/search-blocks" search_blocks_handler;
  Dispatcher.register "thread-api/search-navigation" search_navigation;
  Dispatcher.register "thread-api/search-upsert-blocks" search_upsert_blocks;
  Dispatcher.register "thread-api/search-delete-blocks" search_delete_blocks;
  Dispatcher.register "thread-api/search-truncate-tables" search_truncate_tables;
  Dispatcher.register "thread-api/search-build-blocks-indice"
    search_build_blocks_indice;
  Dispatcher.register "thread-api/search-build-blocks-indice-in-worker"
    search_build_blocks_indice_in_worker;
  Dispatcher.register "thread-api/search-build-pages-indice"
    search_build_pages_indice;
  Dispatcher.register "thread-api/db-sync-invalidate-search-db"
    invalidate_search_db;
  Db_listener.register "search" search_listener;
  Sync_deps.search_truncate_table := Some Search_index.truncate_table;
  (* render-resource consumes search-handler/search-blocks results as
     :db/id maps; the hook returns entities so call sites stay
     representation-free *)
  Render_deps.search_blocks_fn :=
    Some
      (fun ~repo ~db q limit ->
         match Worker_state.datascript_conn repo with
         | Some conn ->
             let search_db = get_search_db repo in
             let vector_index = Worker_state.vector_index repo in
             let opts =
               { Search_index.default_opts with
                 Search_index.opt_limit = limit }
             in
             let rows =
               match
                 Search_index.search_blocks ~conn ~search_db ~vector_index
                   ~q0:q ~opts
               with
               | Search_index.Rows rows -> rows
               | Search_index.Rows_with_count (rows, _) -> rows
             in
             List.filter_map
               (fun (br : Search_index.block_result) ->
                  match List.assoc_opt "db/id" br with
                  | Some (Datascript.Int64 id) -> (
                      match Datascript.Util.int64_to_int id with
                      | Some id -> Ldb.ent_of_id db id
                      | None -> None)
                  | _ -> None)
               rows
         | None -> []);
  Render_deps.search_substring_blocks_fn :=
    Some (fun ~repo ~db:_db query limit ~matches ->
      match get_search_db repo with
      | Some search_db when Search_index.search_index_version search_db = search_db_version ->
          Some (substring_block_exists search_db query limit ~matches)
      | _ -> None)

let init () =
  register_search_endpoints ()

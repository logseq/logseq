(* Read-only page-history endpoints.

   Versions identify the state after a journal transaction. Rendering version
   v starts at the confirmed head DB value and applies reverse payloads for
   rows (v, head] backwards in memory only. *)

open Datascript
open Db_worker_effect.Infix

let pure_nil = Db_worker_effect.pure Wire.Nil

let arg args i =
  match List.nth_opt args i with
  | Some v -> v
  | None -> Wire.Nil

let repo_arg args =
  match arg args 0 with
  | Wire.String repo -> repo
  | _ -> ""

let arg_int args i ~default =
  match arg args i with
  | Wire.Int n -> n
  | Wire.Int64 n -> Int64.to_int n
  | _ -> default

let keyword_field key value = (Wire.keyword key, value)

let optional_string_field key = function
  | Some value -> [ keyword_field key (Wire.String value) ]
  | None -> []

let version_info_wire (v : History_store.version_info) : Wire.t =
  Wire.Map
    ([ keyword_field "t" (Wire.Int v.version)
     ; keyword_field "created-at" (Wire.Int64 v.version_created_at) ]
    @ optional_string_field "outliner-op" v.version_outliner_op
    @ optional_string_field "tx-id" v.version_tx_id
    @ optional_string_field "username" v.version_username)

let server_version_wire w : Wire.t =
  let copy_string key =
    match Wire.get key w with
    | Some (Wire.String s) -> [ keyword_field key (Wire.String s) ]
    | Some (Wire.Uuid s) -> [ keyword_field key (Wire.String s) ]
    | _ -> []
  in
  Wire.Map
    ((match Wire.get "t" w with
      | Some (Wire.Int t) -> [ keyword_field "t" (Wire.Int t) ]
      | Some (Wire.Int64 t) -> [ keyword_field "t" (Wire.Int (Int64.to_int t)) ]
      | _ -> [])
    @ (match Wire.get "created-at" w with
       | Some (Wire.Int t) -> [ keyword_field "created-at" (Wire.Int64 (Int64.of_int t)) ]
       | Some (Wire.Int64 t) -> [ keyword_field "created-at" (Wire.Int64 t) ]
       | Some (Wire.Float t) -> [ keyword_field "created-at" (Wire.Int64 (Int64.of_float t)) ]
       | _ -> [])
    @ copy_string "outliner-op"
    @ copy_string "tx-id"
    @ copy_string "username")

type history_context =
  { db : db
  ; source : string
  ; head_version : int
  ; remote : bool
  }

let context repo : history_context option =
  match Worker_state.datascript_conn repo with
  | None -> None
  | Some display_conn ->
      let display_db = Datascript.db display_conn in
      let remote =
        Ldb.get_key_value display_db "logseq.kv/graph-remote?" = Some (Bool true)
      in
      if remote then
        match Sync_state.server_conn repo with
        | Some server_conn ->
            Some
              { db = Datascript.db server_conn
              ; source = History_store.source_server
              ; head_version = Option.value (Sync_client_op.get_local_tx repo) ~default:0
              ; remote = true
              }
        | None -> None
      else
        Some
          { db = display_db
          ; source = History_store.source_local
          ; head_version = display_db.max_tx
          ; remote = false
          }

let page_uuid (db : db) page_ref : string option =
  match Ldb.get_page db (Ds_wire.value_of_transit page_ref) with
  | Some page -> (
      match Ldb.value page "block/uuid" with
      | Some (Uuid uuid) -> Some uuid
      | Some (String uuid) -> Some uuid
      | _ -> None)
  | None -> None

let list_page_history args =
  let repo = repo_arg args in
  let before = arg_int args 2 ~default:Int.max_int in
  let limit = min 200 (max 1 (arg_int args 3 ~default:50)) in
  match context repo with
  | None -> Db_worker_effect.pure (Wire.Array [])
  | Some ctx -> (
      History_store.prune_if_due repo;
      match page_uuid ctx.db (arg args 1) with
      | None -> Db_worker_effect.pure (Wire.Array [])
      | Some uuid ->
          let before = min before ctx.head_version in
          if ctx.remote then
            Db_worker_effect.catch
              (History_sync.fetch_page_versions repo ~page_uuid:uuid ~before ~limit
               >>= fun rows ->
               Db_worker_effect.pure (Wire.Array (List.map server_version_wire rows)))
              (fun _ ->
                Db_worker_effect.pure
                  (Wire.Array
                     (List.map version_info_wire
                        (History_store.page_versions repo ~source:ctx.source ~page_uuid:uuid
                           ~before ~limit))))
          else
            Db_worker_effect.pure
              (Wire.Array
                 (List.map version_info_wire
                    (History_store.page_versions repo ~source:ctx.source ~page_uuid:uuid
                       ~before ~limit))))

type version_cache_entry =
  { cache_repo : string
  ; cache_source : string
  ; cache_head_version : int
  ; cache_target : int
  ; cache_head_db : db
  ; cache_db : db
  }

let version_cache : version_cache_entry list ref = ref []
let version_cache_size = 4

let cached_version repo (ctx : history_context) target =
  List.find_opt
    (fun entry ->
      entry.cache_repo = repo
      && entry.cache_source = ctx.source
      && entry.cache_head_version = ctx.head_version
      && entry.cache_target = target
      && entry.cache_head_db == ctx.db)
    !version_cache

let remember_version repo (ctx : history_context) target historical_db =
  let entry =
    { cache_repo = repo
    ; cache_source = ctx.source
    ; cache_head_version = ctx.head_version
    ; cache_target = target
    ; cache_head_db = ctx.db
    ; cache_db = historical_db
    }
  in
  let entries =
    List.filter
      (fun existing ->
        not
          (existing.cache_repo = repo
           && existing.cache_source = ctx.source
           && existing.cache_head_version = ctx.head_version
           && existing.cache_target = target
           && existing.cache_head_db == ctx.db))
      !version_cache
  in
  version_cache :=
    entry :: List.filteri (fun index _ -> index < version_cache_size - 1) entries

let replay_context_db repo (ctx : history_context) target : db Db_worker_effect.t =
  if target >= ctx.head_version then Db_worker_effect.pure ctx.db
  else
    match cached_version repo ctx target with
    | Some entry -> Db_worker_effect.pure entry.cache_db
    | None ->
        let ensure =
          if ctx.remote then History_sync.ensure_reverse_rows repo ~head:ctx.head_version ~target
          else
            match History_store.recorded_local_start_version repo with
            | Some start_version when target < start_version ->
                Db_worker_effect.error (Failure "History is not available before history recording started")
            | _ -> Db_worker_effect.pure ()
        in
        ensure >>= fun () ->
        let rec replay db cursor =
          if cursor <= target then Ok db
          else
            let fetched_rows =
              History_store.reverse_rows_newest repo ~source:ctx.source
                ~before:cursor ~limit:History.default_replay_chunk_size
            in
            match fetched_rows with
            | [] -> Error "History journal does not cover the requested version"
            | _ ->
                let rows =
                  List.filter (fun (row : History_store.row) -> row.version > target) fetched_rows
                in
                if rows = [] then Ok db
                else
                  let oldest =
                    List.fold_left
                      (fun oldest (row : History_store.row) -> min oldest row.version)
                      cursor fetched_rows
                  in
                  let db' =
                    History.replay_reverse_rows db
                      (List.map (fun (row : History_store.row) -> row.reverse_tx) rows)
                  in
                  replay db' (oldest - 1)
        in
        (match replay ctx.db ctx.head_version with
         | Ok historical_db ->
             remember_version repo ctx target historical_db;
             Db_worker_effect.pure historical_db
         | Error message -> Db_worker_effect.error (Failure message))

let get_page_history_version args =
  let repo = repo_arg args in
  let page_ref = arg args 1 in
  let target = arg_int args 2 ~default:(-1) in
  match context repo with
  | None -> Db_worker_effect.pure Wire.nil
  | Some ctx ->
      History_store.prune_if_due repo;
      if target < 0 || target > ctx.head_version then
        Db_worker_effect.error (Failure "Invalid history version")
      else
        replay_context_db repo ctx target >>= fun historical_db ->
        let tree = Endpoint_read.page_blocks_tree_wire historical_db (Some page_ref) (Wire.Map []) in
        Db_worker_effect.pure
          (Wire.Map
             [ keyword_field "tree" tree
             ; keyword_field "version" (Wire.Int target)
             ; keyword_field "head-version" (Wire.Int ctx.head_version)
             ; keyword_field "page-uuid"
                 (match page_uuid historical_db page_ref with
                  | Some uuid -> Wire.String uuid
                  | None -> Wire.nil) ])

let init () =
  Dispatcher.register "thread-api/list-page-history" list_page_history;
  Dispatcher.register "thread-api/get-page-history-version" get_page_history_version

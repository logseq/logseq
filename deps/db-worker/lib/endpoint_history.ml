(* Read-only page-history endpoints.

   Time Machine reads use the transaction-time temporal projection in
   History_temporal. They never reconstruct a historical DataScript database
   and never replay transaction logs. *)

open Datascript
open Db_worker_effect.Infix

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

let page_entity (db : db) page_ref =
  Ldb.get_page db (Ds_wire.value_of_transit page_ref)

let page_uuid_of_entity page =
  match Ldb.value page "block/uuid" with
  | Some (Uuid uuid) | Some (String uuid) -> Some uuid
  | _ -> None

let page_uuid (db : db) page_ref =
  match page_entity db page_ref with
  | Some page -> page_uuid_of_entity page
  | None -> None

let baseline_version_wire version : Wire.t =
  Wire.Map
    [ keyword_field "t" (Wire.Int version)
    ; keyword_field "created-at" (Wire.Int64 0L)
    ; keyword_field "baseline?" (Wire.Bool true) ]

let wire_version_t w =
  match Wire.get "t" w with
  | Some (Wire.Int t) -> Some t
  | Some (Wire.Int64 t) -> Some (Int64.to_int t)
  | _ -> None

let rec last_item = function
  | [] -> None
  | [ x ] -> Some x
  | _ :: rest -> last_item rest

let append_baseline_wire ~limit rows baseline_version =
  if rows = [] || List.length rows >= limit then rows
  else
    match baseline_version, Option.bind (last_item rows) wire_version_t with
    | Some baseline, Some oldest_t when baseline >= 0 && baseline < oldest_t ->
        rows @ [ baseline_version_wire baseline ]
    | _ -> rows

let local_versions_with_baseline repo ~source ~page_uuid ~limit versions =
  let rows = List.map version_info_wire versions in
  if versions = [] || List.length versions >= limit then rows
  else
    match last_item versions with
    | Some oldest ->
        let baseline =
          History_store.page_baseline_version repo ~source ~page_uuid
            ~oldest_t:oldest.version
        in
        append_baseline_wire ~limit rows baseline
    | None -> rows

let list_page_history args =
  let repo = repo_arg args in
  let before = arg_int args 2 ~default:Int.max_int in
  let limit = min 4096 (max 1 (arg_int args 3 ~default:50)) in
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
               >>= fun (rows, baseline_version) ->
               let rows =
                 append_baseline_wire ~limit
                   (List.map server_version_wire rows)
                   baseline_version
               in
               Db_worker_effect.pure (Wire.Array rows))
              (fun _ ->
                let versions =
                  History_store.page_versions repo ~source:ctx.source ~page_uuid:uuid
                    ~before ~limit
                in
                Db_worker_effect.pure
                  (Wire.Array
                     (local_versions_with_baseline repo ~source:ctx.source
                        ~page_uuid:uuid ~limit versions)))
          else
            let versions =
              History_store.page_versions repo ~source:ctx.source ~page_uuid:uuid
                ~before ~limit
            in
            Db_worker_effect.pure
              (Wire.Array
                 (local_versions_with_baseline repo ~source:ctx.source
                    ~page_uuid:uuid ~limit versions)))

type tree_cache_entry =
  { cache_repo : string
  ; cache_source : string
  ; cache_head_version : int
  ; cache_target : int
  ; cache_page_uuid : string
  ; cache_tree : Wire.t
  ; cache_page : Wire.t
  }

let tree_cache : tree_cache_entry list ref = ref []
let tree_cache_size = 64

let cached_tree repo (ctx : history_context) ~page_uuid target =
  List.find_opt
    (fun entry ->
      entry.cache_repo = repo
      && entry.cache_source = ctx.source
      && entry.cache_head_version = ctx.head_version
      && entry.cache_target = target
      && entry.cache_page_uuid = page_uuid)
    !tree_cache

let remember_tree repo (ctx : history_context) ~page_uuid target tree page =
  let entries =
    List.filter
      (fun existing ->
        not
          (existing.cache_repo = repo
           && existing.cache_source = ctx.source
           && existing.cache_head_version = ctx.head_version
           && existing.cache_target = target
           && existing.cache_page_uuid = page_uuid))
      !tree_cache
  in
  tree_cache :=
    { cache_repo = repo
    ; cache_source = ctx.source
    ; cache_head_version = ctx.head_version
    ; cache_target = target
    ; cache_page_uuid = page_uuid
    ; cache_tree = tree
    ; cache_page = page
    }
    :: List.filteri (fun index _ -> index < tree_cache_size - 1) entries

let temporal_tree repo (ctx : history_context) page_ref page target =
  let page_uuid = Option.value (page_uuid_of_entity page) ~default:"" in
  match cached_tree repo ctx ~page_uuid target with
  | Some entry -> Db_worker_effect.pure (entry.cache_tree, entry.cache_page)
  | None ->
      if target = ctx.head_version then begin
        let resolver =
          History_temporal.make_ref_resolver repo ~source:ctx.source ~version:target ~db:ctx.db
        in
        let page_wire = History_temporal.temporal_page_wire resolver page_uuid in
        let tree =
          Endpoint_read.page_blocks_tree_wire ctx.db (Some page_ref) (Wire.Map [])
        in
        remember_tree repo ctx ~page_uuid target tree page_wire;
        Db_worker_effect.pure (tree, page_wire)
      end
      else
        let tree, temporal_page =
          History_temporal.page_tree_wire repo ~db:ctx.db ~source:ctx.source
            ~page_eid:page.id
            ~page_uuid ~cache_epoch:ctx.head_version ~version:target
        in
        remember_tree repo ctx ~page_uuid target tree temporal_page;
        Db_worker_effect.pure (tree, temporal_page)

let resolved_history_page repo page_ref target =
  match context repo with
  | None -> Db_worker_effect.pure None
  | Some ctx -> (
      History_store.prune_if_due repo;
      if target < 0 || target > ctx.head_version then
        Db_worker_effect.error (Failure "Invalid history version")
      else
        match page_entity ctx.db page_ref with
        | None -> Db_worker_effect.pure None
        | Some page ->
            let uuid = Option.value (page_uuid_of_entity page) ~default:"" in
            (if ctx.remote && target < ctx.head_version then
               History_sync.ensure_page_projection repo ~page_uuid:uuid
                 ~head:ctx.head_version
             else Db_worker_effect.pure ())
            >>= fun () -> Db_worker_effect.pure (Some (ctx, page, uuid)))

let resolved_history_tree repo page_ref target =
  resolved_history_page repo page_ref target
  >>= function
  | None -> Db_worker_effect.pure None
  | Some (ctx, page, uuid) ->
      temporal_tree repo ctx page_ref page target
      >>= fun (tree, page_wire) -> Db_worker_effect.pure (Some (tree, page_wire, ctx.head_version, uuid))

let temporal_preview repo (ctx : history_context) page target =
  let page_uuid = Option.value (page_uuid_of_entity page) ~default:"" in
  Db_worker_effect.pure
    (History_temporal.page_preview_wire repo ~db:ctx.db ~source:ctx.source
       ~page_eid:page.id ~page_uuid ~cache_epoch:ctx.head_version ~version:target)

let get_page_history_preview args =
  let repo = repo_arg args in
  let page_ref = arg args 1 in
  let target = arg_int args 2 ~default:(-1) in
  resolved_history_page repo page_ref target
  >>= function
  | None -> Db_worker_effect.pure Wire.nil
  | Some (ctx, page, uuid) ->
      temporal_preview repo ctx page target
      >>= fun (rows, page_title) ->
      Db_worker_effect.pure
        (Wire.Map
           [ keyword_field "rows" rows
           ; keyword_field "page-title"
               (match page_title with
                | Some title -> Wire.String title
                | None -> Wire.Nil)
           ; keyword_field "version" (Wire.Int target)
           ; keyword_field "head-version" (Wire.Int ctx.head_version)
           ; keyword_field "page-uuid"
               (if uuid = "" then Wire.nil else Wire.String uuid) ])

let get_page_history_version args =
  let repo = repo_arg args in
  let page_ref = arg args 1 in
  let target = arg_int args 2 ~default:(-1) in
  resolved_history_tree repo page_ref target
  >>= function
  | None -> Db_worker_effect.pure Wire.nil
  | Some (tree, page_wire, head_version, uuid) ->
      Db_worker_effect.pure
        (Wire.Map
           [ keyword_field "tree" tree
           ; keyword_field "page" page_wire
           ; keyword_field "version" (Wire.Int target)
           ; keyword_field "head-version" (Wire.Int head_version)
           ; keyword_field "page-uuid"
               (if uuid = "" then Wire.nil else Wire.String uuid) ])

let init () =
  Dispatcher.register "thread-api/list-page-history" list_page_history;
  Dispatcher.register "thread-api/get-page-history-version" get_page_history_version;
  Dispatcher.register "thread-api/get-page-history-preview" get_page_history_preview

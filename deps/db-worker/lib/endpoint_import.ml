(* thread-api/import-file-graph — cljs frontend.worker.db-core import
   helpers + <import-file-graph! + compact/terminal import result.
   Source: src/main/frontend/worker/db_core.cljs (~230-430, ~993). *)

open Datascript

module Eff = Db_worker_effect
module BM = Block_map
open Eff.Infix

let kw (s : string) : Wire.t = Wire.Keyword s
let import_file_read_timeout_ms = 5 * 60 * 1000

let node_fs_promises () : bool =
  (* cljs (node-runtime?) && (js/require "fs/promises"). File_sys has a
     native impl, so Native behaves like Node for import. *)
  match Runtime_env.kind () with
  | Runtime_env.Browser_worker -> false
  | Runtime_env.Node | Runtime_env.Native -> true

let bm_get_string (m : BM.t) (a : Datascript.attr) : string option =
  match BM.attr_value m a with
  | Some (String s) -> Some s
  | _ -> None

let file_needs_lazy_read (file : BM.t) : bool =
  (match bm_get_string file "fs-path" with
   | Some _ -> true
   | None -> false)
  &&
  match BM.attr_value file "file/content" with
  | Some (String s) -> Unicode.trim s = ""
  | _ -> true

(* ui-request/<request :read-import-file {:path} — resolves to a file map *)
let request_import_file (file : BM.t) : BM.t Eff.t =
  Sync_ui_request.ui_request_impl (kw "read-import-file")
    (Wire.kw_map
       [ ( "path"
         , match bm_get_string file "path" with
           | Some p -> Wire.String p
           | None -> Wire.Nil ) ])
    ~hint:"import-file-graph" ~timeout_ms:import_file_read_timeout_ms ()
  |> Eff.map BM.of_transit

(* <read-import-file-content *)
let read_import_file_content (file : BM.t) : string Eff.t =
  if file_needs_lazy_read file && node_fs_promises () then
    match bm_get_string file "fs-path" with
    | Some p ->
      File_sys.read_text p
      |> Fun.flip Eff.catch (fun e ->
         Worker_log.error "read-import-file"
           [ ("fs-path", p); ("error", Printexc.to_string e) ];
         Eff.error e)
    | None ->
      Eff.error
        (Dispatcher.Exn_info
           ( "Import file is missing content and fs-path"
           , [ (kw "path", Wire.Nil) ] ))
  else
    match BM.attr_value file "file/content" with
    | Some (String c) -> Eff.pure c
    | _ ->
      (match bm_get_string file "path" with
       | Some path ->
         request_import_file file
         >>= fun resolved ->
         (match BM.attr_value resolved "file/content" with
          | Some (String c) -> Eff.pure c
          | _ ->
            Eff.error
              (Dispatcher.Exn_info
                 ( "Import file is missing content"
                 , [ (kw "path", Wire.String path) ] )))
       | None ->
         Eff.error
           (Dispatcher.Exn_info
              ( "Import file is missing content and fs-path"
              , [ (kw "path", Wire.Nil) ] )))

(* <import-file-stat — node fs.stat -> {:mtime-ms :birthtime-ms} *)
let import_file_stat (fs_path : string) : File_sys.file_stat option Eff.t =
  if node_fs_promises () then
    File_sys.stat fs_path
    |> Fun.flip Eff.catch (fun e ->
       Worker_log.error "import-file-stat"
         [ ("fs-path", fs_path); ("error", Printexc.to_string e) ];
       Eff.pure None)
  else Eff.pure None

(* The platform exposes binary reads but no read-only probe or file size.
   Probe linked files once and keep only the size for asset metadata. *)
let import_linked_file_size (path : string) : int option Eff.t =
  if node_fs_promises () then
    Eff.catch
      (File_sys.is_file path >>= fun is_file ->
       if not is_file then Eff.pure None
       else File_sys.read_binary path |> Eff.map (fun data -> Some (String.length data)))
      (fun _ -> Eff.pure None)
  else Eff.pure None

(* import-file-payload — Uint8Array/ArrayBuffer/array of ints arrive as
   transit Binary (-> String) or a vector of ints *)
let import_file_payload (v : Datascript.value option) : string option =
  match v with
  | Some (String s) -> Some s
  | Some (Vector vs) | Some (List vs) | Some (Set vs) ->
    (try Some (Ds_wire.bytes_of_values vs) with _ -> None)
  | _ -> None

(* <read-import-asset-payload *)
let read_import_asset_payload (file : BM.t) : string option Eff.t =
  match import_file_payload (BM.attr_value file "asset/payload") with
  | Some p -> Eff.pure (Some p)
  | None ->
    (match BM.attr_value file "file/content" with
     | Some (String c) -> Eff.pure (Some c)
     | _ ->
    if
      (match bm_get_string file "fs-path" with
       | Some _ -> true
       | None -> false)
      && node_fs_promises ()
    then
      (match bm_get_string file "fs-path" with
       | Some p ->
         Eff.map (fun b -> Some b) (File_sys.read_binary p)
         |> Fun.flip Eff.catch (fun e ->
            Worker_log.error "read-import-asset"
              [ ("fs-path", p); ("error", Printexc.to_string e) ];
            Eff.error e)
       | None -> Eff.pure None)
    else
      (match bm_get_string file "path" with
       | Some _ ->
         request_import_file file
         |> Eff.map (fun resolved ->
            import_file_payload (BM.attr_value resolved "asset/payload"))
       | None -> Eff.pure None))

(* <read-and-copy-import-asset — payload -> checksum + edn-handler ->
   assets[asset-name] + asset write unless pdf-annotation *)
let read_and_copy_import_asset (repo : string option) (file : BM.t)
    (assets : (string, BM.t) Hashtbl.t)
    (buffer_handler : string -> (BM.t -> BM.t) * bool) : unit Eff.t =
  read_import_asset_payload file
  >>= fun payload ->
  match payload with
  | None -> Eff.pure ()
  | Some payload ->
    let asset_type =
      Db_asset.asset_path_to_type
        (Option.value ~default:"" (bm_get_string file "path"))
    in
    let asset_id = Common_uuid.new_block_id () in
    let asset_name =
      Option.bind (bm_get_string file "path") (fun p ->
          Gp_exporter.asset_path_to_name (Some p))
    in
    let size =
      match BM.attr_value file "asset/size" with
      | Some (Int64 n) -> Option.value (Datascript.Util.int64_to_int n) ~default:(String.length payload)
      | Some (Float f) -> int_of_float f
      | _ -> String.length payload
    in
    Crypto.sha256_hex payload
    >>= fun checksum ->
    let with_edn_content, pdf_annotation = buffer_handler payload in
    let asset_data =
      with_edn_content
        [ ("size", Int64 (Int64.of_int size)); ("type", String asset_type)
        ; ( "path"
          , match bm_get_string file "path" with
            | Some p -> String p
            | None -> Nil )
        ; ("checksum", String checksum); ("asset-id", Uuid asset_id) ]
    in
    (match asset_name with
     | Some name -> Hashtbl.replace assets name asset_data
     | None -> Hashtbl.replace assets "" asset_data);
    match repo with
    | Some repo when not pdf_annotation ->
        Asset_store.write_bytes ~repo
          ~name:(Sync_assets.asset_file_name asset_id asset_type) payload
    | _ -> Eff.pure ()

(* set-import-ui-state! — node posts to the host event-fn; browser goes
   through invoke-main-thread (invoke_remote is stubbed, so it degrades
   to a noop). Runs async like cljs (returns p/resolved nil). *)
let set_import_ui_state (path : string list) (v : Datascript.value) : unit =
  let path_wire =
    Wire.Array (List.map (fun s -> Wire.Keyword s) path)
  in
  let value_wire = Ds_wire.transit_of_value v in
  if node_fs_promises () then
    Broadcast.to_clients ~kind:"thread-api/set-ui-state"
      ~transit_payload:
        (Transit_codec.to_string (Wire.Array [ path_wire; value_wire ]))
  else
    Eff.async (fun () ->
        Comlink.invoke_remote "thread-api/set-ui-state"
          (Transit_codec.to_string (Wire.Array [ path_wire; value_wire ]))
        |> Eff.map ignore
        |> Fun.flip Eff.catch (fun _ -> Eff.pure ()))

(* ---- options assembly ---- *)

let wire_bm (w : Wire.t) : BM.t = BM.of_transit w

let import_config = function
  | Wire.Nil ->
      [ "path", String "logseq/config.edn"
      ; "file/content", String "{:preferred-format :markdown}" ]
  | file -> wire_bm file

let import_files = function
  | Wire.Array files | Wire.List files -> List.map wire_bm files
  | Wire.Nil -> []
  | _ -> invalid_arg "File graph import expects a list of files"

let decode_user_options (m : BM.t) : Gp_exporter.user_options =
  let open Gp_exporter in
  let d = default_user_options () in
  let str_list k =
    match BM.attr_value m k with
    | Some (Vector vs) | Some (List vs) | Some (Set vs) ->
      List.filter_map
        (fun (v : value) -> match v with String s -> Some s | _ -> None)
        vs
    | Some (String s) -> [ s ]
    | _ -> []
  in
  let bool_opt k cur =
    match BM.attr_value m k with Some (Bool b) -> b | _ -> cur
  in
  { tag_classes =
      (match BM.attr_value m "tag-classes" with
       | Some _ -> str_list "tag-classes"
       | None -> d.tag_classes)
  ; property_classes =
      (match BM.attr_value m "property-classes" with
       | Some _ -> str_list "property-classes"
       | None -> d.property_classes)
  ; property_parent_classes =
      (match BM.attr_value m "property-parent-classes" with
       | Some _ -> str_list "property-parent-classes"
       | None -> d.property_parent_classes)
  ; convert_all_tags = bool_opt "convert-all-tags?" d.convert_all_tags
  ; import_clock_history =
      bool_opt "import-task-clock-history?" d.import_clock_history
  ; remove_inline_tags =
      bool_opt "remove-inline-tags?" d.remove_inline_tags
  ; extract_code_snippets =
      bool_opt "extract-code-snippets" d.extract_code_snippets }

(* opts (a transit map) -> Gp_exporter.options; notify_user accumulates
   notifications into the ref. *)
let options_of_opts (repo : string option) (opts : BM.t)
    (notifications : BM.t list ref) : Gp_exporter.options =
  let base = Gp_exporter.default_options () in
  let getv k = BM.attr_value opts k in
  let int_opt k =
    match getv k with
    | Some (Int64 n) -> Datascript.Util.int64_to_int n
    | Some (Float f) -> Some (int_of_float f)
    | _ -> None
  in
  let macros =
    match getv "macros" with
    | Some (Map kvs) ->
      List.filter_map
        (fun (k, v) ->
          match k, v with
          | (Keyword name | String name), String body -> Some (name, body)
          | _ -> None)
        kvs
    | _ -> []
  in
  let default_config =
    match getv "default-config" with
    | Some (String s) ->
      (match Edn_util.safe_read_string s with
       | Some v -> BM.of_transit (Ds_wire.transit_of_value v)
       | None -> [])
    | Some (Map _ as v) -> BM.of_transit (Ds_wire.transit_of_value v)
    | _ -> []
  in
  { base with
    verbose =
      (match getv "verbose" with Some (Bool b) -> b | _ -> false)
  ; user_options =
      (match getv "user-options" with
       | Some (Map _ as v) ->
         decode_user_options
           (BM.of_transit (Ds_wire.transit_of_value v))
       | _ -> base.user_options)
  ; macros
  ; notify_user = (fun n -> notifications := n :: !notifications)
  ; set_ui_state = set_import_ui_state
  ; read_file = read_import_file_content
  ; get_file_stat = Some import_file_stat
  ; get_linked_file_size = Some import_linked_file_size
  ; read_and_copy_asset =
      Some
        (fun (file : BM.t) (assets : (string, BM.t) Hashtbl.t)
          (buffer_handler : string -> (BM.t -> BM.t) * bool) ->
          read_and_copy_import_asset repo file assets buffer_handler)
  ; default_config
  ; import_timeout_ms = int_opt "import-timeout-ms"
  ; import_heartbeat_ms = int_opt "import-heartbeat-ms"
  ; rpath_key =
      (match getv "rpath-key" with
       | Some (Keyword s) | Some (String s) -> s
       | _ -> "path")
  ; finalize_imported_graph =
      (match getv "finalize-imported-graph?" with
       | Some (Bool b) -> b
       | _ -> true) }

(* ---- compact/terminal result ---- *)

let compact_error_notification (n : BM.t) : Wire.t =
  Wire.kw_map
    [ ( "msg"
      , match BM.attr_value n "msg" with
        | Some (String s) -> Wire.String s
        | Some v -> Ds_wire.transit_of_value v
        | None -> Wire.Nil )
    ; ( "level"
      , match BM.attr_value n "level" with
        | Some v -> Ds_wire.transit_of_value v
        | None -> Wire.Nil ) ]

let compact_import_result ?(preview = false) (result : BM.t) (notifications : BM.t list)
    (validation : Wire.t) : Wire.t =
  let import_state =
    match BM.attr_value result "import-state" with
    | Some (Map kvs) ->
      List.filter_map
        (fun (k, v) ->
          match k with Keyword s | String s -> Some (s, v) | _ -> None)
        kvs
    | _ -> []
  in
  let files =
    match BM.attr_value result "files" with
    | Some (Vector fs) -> fs
    | _ -> []
  in
  let deref_key k =
    match List.find_opt (fun (a, _) -> a = k) import_state with
    | Some (_, Vector vs) -> vs
    | _ -> []
  in
  let ignored_files = deref_key "ignored-files" in
  let ignored_assets = deref_key "ignored-assets" in
  let ignored_props = deref_key "ignored-properties" in
  let validation_errors =
    match Wire.get "errors" validation with
    | Some (Wire.Array errs) -> errs
    | _ -> []
  in
  let error_notifications =
    List.filter
      (fun (n : BM.t) ->
        match BM.attr_value n "level" with
        | Some (Keyword "error") -> true
        | _ -> false)
      notifications
  in
  (if ignored_files <> [] then
     Worker_log.error "import-ignored-files"
       [ ("count", string_of_int (List.length ignored_files)) ]);
  (if ignored_assets <> [] then
     Worker_log.error "import-ignored-assets"
       [ ("count", string_of_int (List.length ignored_assets)) ]);
  (if ignored_props <> [] then
     Worker_log.error "import-ignored-properties"
       [ ("count", string_of_int (List.length ignored_props)) ]);
  (if validation_errors <> [] then
     Worker_log.error "import-validation-errors"
       [ ("count", string_of_int (List.length validation_errors)) ]);
  let org_file_count =
    List.length
      (List.filter
         (fun (f : value) ->
           match f with
           | Map _ ->
             let m =
               match f with
               | Map kvs ->
                 List.filter_map
                   (fun (k, v) ->
                     match k with
                     | Keyword s | String s -> Some (s, v)
                     | _ -> None)
                   kvs
               | _ -> []
             in
             (match BM.attr_value m "path" with
              | Some (String p) ->
                  (* cljs (string/ends-with? (lower-case path) ".org") *)
                  Common_path.ends_with (String.lowercase_ascii p) ".org"
              | _ -> false)
           | _ -> false)
         files)
  in
  let cap xs =
    (* Terminal results stay bounded: enough entries for the user to act on,
       full lists are still available in scan/preview mode. *)
    if List.length xs > 20 then
      let rec take n = function
        | x :: rest when n > 0 -> x :: take (n - 1) rest
        | _ -> []
      in
      take 20 xs
    else xs
  in
  let details =
    if preview then
      [ "ignored-files-detail", Wire.Array (List.map Ds_wire.transit_of_value ignored_files)
      ; "ignored-assets-detail", Wire.Array (List.map Ds_wire.transit_of_value ignored_assets)
      ; "ignored-properties-detail", Wire.Array (List.map Ds_wire.transit_of_value ignored_props)
      ; "validation-errors-detail", Wire.Array validation_errors ]
    else
      [ "ignored-files-detail", Wire.Array (List.map Ds_wire.transit_of_value (cap ignored_files))
      ; "ignored-assets-detail", Wire.Array (List.map Ds_wire.transit_of_value (cap ignored_assets))
      ; "ignored-properties-detail", Wire.Array (List.map Ds_wire.transit_of_value (cap ignored_props))
      ; "validation-errors-detail", Wire.Array (cap validation_errors) ]
  in
  Wire.kw_map
    ([ ("org-file-count", Wire.Int org_file_count)
    ; ("ignored-files-count", Wire.Int (List.length ignored_files))
    ; ("ignored-assets-count", Wire.Int (List.length ignored_assets))
    ; ("ignored-properties-count", Wire.Int (List.length ignored_props))
    ; ("validation-error-count", Wire.Int (List.length validation_errors))
    ; ( "notifications"
      , Wire.Array
          (List.map compact_error_notification error_notifications) ) ] @ details)

let import_issue_count (compact : (string * Wire.t) list) : int =
  List.fold_left
    (fun acc (k, v) ->
      match k, v with
      | ( "ignored-files-count" | "ignored-assets-count"
        | "ignored-properties-count" | "validation-error-count" )
      , Wire.Int n ->
        acc + n
      | _ -> acc)
    0 compact

(* terminal-import-result — keep transit-safe: counts + notifications only *)
let terminal_import_result (run_id : string) (compact : Wire.t) : Wire.t =
  let kvs =
    match compact with
    | Wire.Map kvs ->
      List.filter_map
        (fun (k, v) -> match k with Wire.Keyword s -> Some (s, v) | _ -> None)
        kvs
    | _ -> []
  in
  let issue_count = import_issue_count kvs in
  let validation_error_count =
    match
      List.find_opt
        (fun (k, _) -> k = "validation-error-count") kvs
    with
    | Some (_, Wire.Int n) -> n
    | _ -> 0
  in
  let status =
    if issue_count > 0 then "completed-with-errors" else "completed"
  in
  let validation_status =
    if validation_error_count > 0 then "failed" else "passed"
  in
  let persisted = true in
  let terminal =
    Wire.kw_map
      (kvs
       @ [ ("run-id", Wire.String run_id)
         ; ("status", kw status)
         ; ("persisted?", Wire.Bool persisted)
         ; ( "validation"
           , Wire.kw_map
               [ ("status", kw validation_status)
               ; ("error-count", Wire.Int validation_error_count) ] )
         ; ("issue-count", Wire.Int issue_count) ])
  in
  Worker_log.info "import-file-graph-terminal"
    [ ("status", status)
    ; ("persisted?", string_of_bool persisted)
    ; ("issue-count", string_of_int issue_count)
    ; ("validation-status", validation_status)
    ; ("validation-error-count", string_of_int validation_error_count) ];
  terminal


module String_map = Map.Make (String)

type import_cancel_state = Import_active | Import_cancelled

let import_cancel_states = Atomic.make String_map.empty

let update_cancel_state _repo f =
  let rec loop () =
    let current = Atomic.get import_cancel_states in
    let next = f current in
    if next != current && not (Atomic.compare_and_set import_cancel_states current next) then loop ()
  in
  loop ()

let mark_import_active repo =
  update_cancel_state repo (fun states ->
      match String_map.find_opt repo states with
      | Some Import_cancelled -> states
      | _ -> String_map.add repo Import_active states)

let clear_import_state repo =
  update_cancel_state repo (fun states -> String_map.remove repo states)

let cancel_import repo =
  let cancelled = ref false in
  update_cancel_state repo (fun states ->
      match String_map.find_opt repo states with
      | Some Import_active ->
          cancelled := true;
          String_map.add repo Import_cancelled states
      | Some Import_cancelled ->
          cancelled := true;
          states
      | None ->
          (* Cancellation can win the HTTP race with the import invoke itself.
             Remember it so the importer observes the request at its first
             cooperative checkpoint. *)
          String_map.add repo Import_cancelled states);
  !cancelled

let import_is_cancelled repo =
  match String_map.find_opt repo (Atomic.get import_cancel_states) with
  | Some Import_cancelled -> true
  | _ -> false

let cancel_import_file_graph (args : Wire.t list) : Wire.t Eff.t =
  match args with
  | Wire.String repo :: _ -> Eff.pure (Wire.Bool (cancel_import repo))
  | _ -> invalid_arg "cancel-import-file-graph expects (repo)"


(* ---- scan cache ---- *)

type scan_file_state =
  { sf_path : string
  ; sf_hash : string option }

type scan_asset_state =
  { sa_path : string
  ; sa_hash : string option
  ; sa_asset_id : string option
  ; sa_asset_type : string option
  ; sa_pdf_annotation : bool }

type scan_cache_info =
  { sc_id : string
  ; sc_artifact_path : string option
  ; sc_input_paths : string list
  ; sc_files : scan_file_state list
  ; sc_assets : scan_asset_state list
  ; sc_report : Wire.t
  ; sc_seed_max_eid : int
  ; sc_seed_max_tx : int
  ; sc_seed_fingerprint : string }

type scan_tx =
  { stx_meta : tx_meta
  ; stx_data : datom list }

type scan_snapshot =
  { ss_txs : scan_tx list }

exception Scan_cache_invalid

let scan_db_cache : (string, scan_snapshot) Hashtbl.t = Hashtbl.create 3

let scan_tx_meta_wire tx_meta =
  Wire.Array
    (List.map
       (fun (key, value) ->
          Wire.Array [ Wire.String key; Ds_wire.transit_of_value value ])
       tx_meta)

let scan_tx_meta_of_wire = function
  | Wire.Array entries | Wire.List entries ->
    List.map
      (function
        | Wire.Array [ Wire.String key; value ] | Wire.List [ Wire.String key; value ] ->
          (key, Ds_wire.value_of_transit value)
        | _ -> raise Scan_cache_invalid)
      entries
  | _ -> raise Scan_cache_invalid

let scan_value_wire (v : value) : Wire.t =
  match v with
  | Ref id -> Wire.Tagged ("logseq/scan-ref", Wire.Int id)
  | _ -> Ds_wire.transit_of_value v

let scan_value_of_wire (v : Wire.t) : value =
  match v with
  | Wire.Tagged ("logseq/scan-ref", Wire.Int id) -> Ref id
  | Wire.Tagged ("logseq/scan-ref", _) -> raise Scan_cache_invalid
  | _ -> Ds_wire.value_of_transit v

let scan_datom_wire (d : datom) =
  Wire.Array
    [ Wire.Int d.e; Wire.String d.a; scan_value_wire d.v
    ; Wire.Int d.tx; Wire.Bool d.added ]

let scan_datom_of_wire = function
  | Wire.Array [ Wire.Int e; Wire.String a; v; Wire.Int tx; Wire.Bool added ]
  | Wire.List [ Wire.Int e; Wire.String a; v; Wire.Int tx; Wire.Bool added ] ->
    Datascript.datom ~tx ~added ~e ~a ~v:(scan_value_of_wire v) ()
  | _ -> raise Scan_cache_invalid

let scan_txs_table_sql =
  "create table if not exists scan_txs (idx integer primary key, tx_meta text not null, tx_data text not null)"

let write_scan_txs sqlite txs =
  Sqlite.exec sqlite ~sql:scan_txs_table_sql ~bind:[||];
  Sqlite.exec sqlite ~sql:"delete from scan_txs" ~bind:[||];
  List.iteri
    (fun index tx ->
       Sqlite.exec sqlite
         ~sql:"insert into scan_txs (idx, tx_meta, tx_data) values (?, ?, ?)"
         ~bind:
           [| Sqlite.Integer (Int64.of_int index)
            ; Sqlite.Text (Transit_codec.to_string (scan_tx_meta_wire tx.stx_meta))
            ; Sqlite.Text
                (Transit_codec.to_string
                   (Wire.Array (List.map scan_datom_wire tx.stx_data))) |])
    txs

let read_scan_txs sqlite =
  Sqlite.query sqlite ~sql:"select tx_meta, tx_data from scan_txs order by idx" ~bind:[||]
  |> List.map (fun row ->
       let text index =
         match row.(index) with
         | Sqlite.Text s | Sqlite.Blob s -> s
         | _ -> raise Scan_cache_invalid
       in
       let txs_meta = scan_tx_meta_of_wire (Transit_codec.of_string (text 0)) in
       let tx_data_wire = Transit_codec.of_string (text 1) in
       let tx_data =
         match tx_data_wire with
         | Wire.Array items | Wire.List items -> List.map scan_datom_of_wire items
         | _ -> raise Scan_cache_invalid
       in
       { stx_meta = txs_meta; stx_data = tx_data })

let scan_file_state_wire x =
  Wire.kw_map
    [ "path", Wire.String x.sf_path
    ; ( "hash"
      , match x.sf_hash with Some h -> Wire.String h | None -> Wire.Nil ) ]

let scan_asset_state_wire x =
  Wire.kw_map
    [ "path", Wire.String x.sa_path
    ; ( "hash"
      , match x.sa_hash with Some h -> Wire.String h | None -> Wire.Nil )
    ; ( "asset-id"
      , match x.sa_asset_id with Some id -> Wire.String id | None -> Wire.Nil )
    ; ( "asset-type"
      , match x.sa_asset_type with Some t -> Wire.String t | None -> Wire.Nil )
    ; "pdf-annotation?", Wire.Bool x.sa_pdf_annotation ]

let scan_cache_wire x =
  Wire.kw_map
    [ "id", Wire.String x.sc_id
    ; ( "artifact-path"
      , match x.sc_artifact_path with
        | Some path -> Wire.String path
        | None -> Wire.Nil )
    ; "input-paths", Wire.Array (List.map (fun p -> Wire.String p) x.sc_input_paths)
    ; "files", Wire.Array (List.map scan_file_state_wire x.sc_files)
    ; "assets", Wire.Array (List.map scan_asset_state_wire x.sc_assets)
    ; "report", x.sc_report
    ; "seed-max-eid", Wire.Int x.sc_seed_max_eid
    ; "seed-max-tx", Wire.Int x.sc_seed_max_tx
    ; "seed-fingerprint", Wire.String x.sc_seed_fingerprint ]

let wire_strings key value =
  match Wire.get key value with
  | Some (Wire.Array items) | Some (Wire.List items) ->
    List.filter_map Wire.as_string items
  | _ -> []

let scan_file_state_of_wire value =
  match Wire.get "path" value with
  | Some (Wire.String path) ->
    Some { sf_path = path; sf_hash = Option.bind (Wire.get "hash" value) Wire.as_string }
  | _ -> None

let scan_asset_state_of_wire value =
  match Wire.get "path" value with
  | Some (Wire.String path) ->
    Some
      { sa_path = path
      ; sa_hash = Option.bind (Wire.get "hash" value) Wire.as_string
      ; sa_asset_id = Option.bind (Wire.get "asset-id" value) Wire.as_string
      ; sa_asset_type = Option.bind (Wire.get "asset-type" value) Wire.as_string
      ; sa_pdf_annotation = Wire.get "pdf-annotation?" value = Some (Wire.Bool true) }
  | _ -> None

let scan_cache_of_wire value =
  match Wire.get "id" value with
  | Some (Wire.String id) ->
    let entries key decode =
      match Wire.get key value with
      | Some (Wire.Array items) | Some (Wire.List items) ->
        List.filter_map decode items
      | _ -> []
    in
    Some
      { sc_id = id
      ; sc_artifact_path = Option.bind (Wire.get "artifact-path" value) Wire.as_string
      ; sc_input_paths = wire_strings "input-paths" value
      ; sc_files = entries "files" scan_file_state_of_wire
      ; sc_assets = entries "assets" scan_asset_state_of_wire
      ; sc_report = Option.value (Wire.get "report" value) ~default:Wire.Nil
      ; sc_seed_max_eid =
          (match Wire.get "seed-max-eid" value with
           | Some (Wire.Int n) -> n
           | _ -> -1)
      ; sc_seed_max_tx =
          (match Wire.get "seed-max-tx" value with
           | Some (Wire.Int n) -> n
           | _ -> -1)
      ; sc_seed_fingerprint =
          Option.value (Option.bind (Wire.get "seed-fingerprint" value) Wire.as_string) ~default:"" }
  | _ -> None

let input_paths_of_files files =
  List.sort compare (List.filter_map (fun file -> bm_get_string file "path") files)

let scan_artifact_prefix = "logseq-file-graph-scan-"
let stale_scan_artifact_age_ms = Int64.of_int (24 * 60 * 60 * 1000)

(* Native scan processes can die between preview and confirm. Their artifact
   names are unique, so stale-file cleanup cannot know which scan owned them;
   expire day-old artifacts when a later scan starts. Newer files are never
   touched because they may belong to an open preview dialog. *)
let cleanup_stale_scan_artifacts () =
  match Runtime_env.kind () with
  | Runtime_env.Browser_worker | Runtime_env.Node -> Eff.pure ()
  | Runtime_env.Native ->
    let temp_dir = Filename.get_temp_dir_name () in
    Eff.catch (File_sys.readdir temp_dir) (fun _ -> Eff.pure [])
    >>= fun entries ->
    let now = Time.epoch_ms_to_int64 (Time.now ()) in
    let rec loop = function
      | [] -> Eff.pure ()
      | entry :: rest ->
        if not (String.starts_with ~prefix:scan_artifact_prefix entry) then loop rest
        else
          let path = Filename.concat temp_dir entry in
          Eff.catch
            (File_sys.stat path
             >>= fun stat ->
             let stale =
               match stat with
               | Some { File_sys.mtime_ms = Some mtime; _ } ->
                 Int64.sub now (Time.epoch_ms_to_int64 mtime) > stale_scan_artifact_age_ms
               | _ -> false
             in
             if stale then File_sys.remove path else Eff.pure ())
            (fun _ -> Eff.pure ())
          >>= fun () -> loop rest
    in
    loop entries

(* Native scan usually finishes in a detached one-shot process. Persist its
   temporary conn in sqlite so the later graph worker can adopt it. Browser
   scans already run in the worker that handles import, so retaining the
   immutable db avoids cross-process storage there. *)
let create_scan_conn () =
  let seed conn =
    (* Mirror create-or-open-db's fresh-graph transaction sequence. The
       scan's entity and tx allocation must line up with the eventual target
       so its transaction journal can be replayed without remapping. *)
    Worker_db_fix.check_and_fix_schema conn;
    Worker_db_fix.heal_instant_values conn;
    let tx =
      Sqlite_create_graph.initial_tx_data ~db:(Datascript.db conn)
        ~config_content:Templates.config_edn
        ~import_type:(Keyword "file-graph")
        ~graph_git_sha:(Common_version.revision ()) ()
    in
    ignore (Db_tx.transact ~tx_meta:[] conn tx);
    (* Fresh local graph creation runs the first recycle-gc marker before the
       importer starts. It allocates one kv entity and one tx even when no
       recycled data exists. *)
    ignore (Outliner_recycle.gc conn ());
    ignore
      (Db_tx.transact conn
         [ Entity
             { db_id = None
             ; attrs =
                 [ "db/ident", One_value (Keyword "logseq.kv/recycle-last-gc-at")
                 ; "kv/value", One_value (Float (Time.epoch_ms_to_float (Time.now ()))) ] } ]
         ~tx_meta:[ "persist-op?", Bool false; "skip-validate-db?", Bool true ]);
    conn
  in
  match Runtime_env.kind () with
  | Runtime_env.Native ->
    (* Filename.temp_file creates the artifact owner-only before sqlite
       opens it; preview contents must not be world-readable in a shared
       temporary directory. *)
    let artifact_path = Filename.temp_file scan_artifact_prefix ".sqlite" in
    let sqlite = Sqlite.open_db ~path:artifact_path in
    Graph_store.create_kvs_table sqlite;
    (* Keep the exporter on fast in-memory indexes. The completed db is
       serialized into this artifact once, after export and validation. *)
    (seed (Datascript.create_conn ~schema:(Db_schema.schema ()) ()), Some artifact_path, Some sqlite)
  | Runtime_env.Browser_worker | Runtime_env.Node ->
    (seed (Datascript.create_conn ~schema:(Db_schema.schema ()) ()), None, None)

let instrument_scan_options (options : Gp_exporter.options) =
  let file_states = Hashtbl.create 63 in
  let asset_states = Hashtbl.create 31 in
  let read_file file =
    let path = Option.value ~default:"" (bm_get_string file "path") in
    Eff.catch
      (options.Gp_exporter.read_file file
       >>= fun content ->
       Crypto.sha256_hex content
       >>= fun hash ->
       if not (Hashtbl.mem file_states path) then
         Hashtbl.replace file_states path (Some hash);
       Eff.pure content)
      (fun error ->
        if not (Hashtbl.mem file_states path) then
          Hashtbl.replace file_states path None;
        Eff.error error)
  in
  let read_and_copy_asset =
    match options.read_and_copy_asset with
    | None -> None
    | Some copy ->
      Some
        (fun file assets buffer_handler ->
          let path = Option.value ~default:"" (bm_get_string file "path") in
          let pdf_annotation = ref false in
          let wrapped_handler payload =
            let with_edn, is_pdf = buffer_handler payload in
            pdf_annotation := is_pdf;
            (with_edn, is_pdf)
          in
          Eff.catch
            (copy file assets wrapped_handler
             >>= fun () ->
             let asset_name = Gp_exporter.asset_path_to_name (Some path) in
             let asset_data = Option.bind asset_name (Hashtbl.find_opt assets) in
             let state =
               match asset_data with
               | Some data ->
                 let string_attr key =
                   match BM.attr_value data key with
                   | Some (String value) -> Some value
                   | Some (Uuid value) -> Some value
                   | _ -> None
                 in
                 (match string_attr "checksum", string_attr "asset-id", string_attr "type" with
                  | Some hash, Some asset_id, Some asset_type ->
                    { sa_path = path
                    ; sa_hash = Some hash
                    ; sa_asset_id = Some asset_id
                    ; sa_asset_type = Some asset_type
                    ; sa_pdf_annotation = !pdf_annotation }
                  | _ ->
                    { sa_path = path; sa_hash = None; sa_asset_id = None
                    ; sa_asset_type = None; sa_pdf_annotation = !pdf_annotation })
               | None ->
                 { sa_path = path; sa_hash = None; sa_asset_id = None
                 ; sa_asset_type = None; sa_pdf_annotation = !pdf_annotation }
             in
             if not (Hashtbl.mem asset_states path) then
               Hashtbl.replace asset_states path state;
             Eff.pure ())
            (fun error ->
              if not (Hashtbl.mem asset_states path) then
                Hashtbl.replace asset_states path
                  { sa_path = path; sa_hash = None; sa_asset_id = None
                  ; sa_asset_type = None; sa_pdf_annotation = false };
              Eff.error error))
  in
  ({ options with Gp_exporter.read_file; read_and_copy_asset }, file_states, asset_states)

let scan_states_of_tables file_states asset_states =
  ( Hashtbl.fold
      (fun path hash acc -> { sf_path = path; sf_hash = hash } :: acc)
      file_states []
    |> List.sort compare
  , Hashtbl.fold (fun _ state acc -> state :: acc) asset_states []
    |> List.sort compare )

let sorted_input_paths paths = List.sort compare paths

let rec forall_eff f = function
  | [] -> Eff.pure true
  | x :: rest ->
    f x
    >>= fun ok ->
    if ok then forall_eff f rest else Eff.pure false

let file_text_fingerprint file =
  Eff.catch
    (read_import_file_content file
     >>= fun content ->
     Crypto.sha256_hex content
     >>= fun hash -> Eff.pure (Some hash))
    (fun _ -> Eff.pure None)

let asset_fingerprint file =
  Eff.catch
    (read_import_asset_payload file
     >>= function
     | Some payload ->
       Crypto.sha256_hex payload
       >>= fun hash -> Eff.pure (Some hash)
     | None -> Eff.pure None)
    (fun _ -> Eff.pure None)

let encode_fingerprint_text (buf : Buffer.t) tag text =
  Buffer.add_string buf tag;
  Buffer.add_string buf ":";
  Buffer.add_string buf (string_of_int (String.length text));
  Buffer.add_string buf ":";
  Buffer.add_string buf text;
  Buffer.add_char buf ';'

let scan_seed_stable_string_attr attr =
  List.mem attr [ "db/ident"; "file/path"; "block/name"; "block/title" ]

let scan_seed_value_shape attr =
  let rec shape buf = function
    | Ref id ->
      Buffer.add_string buf "r:";
      Buffer.add_string buf (string_of_int id);
      Buffer.add_char buf ';'
    | Keyword text -> encode_fingerprint_text buf "k" text
    | String text when scan_seed_stable_string_attr attr ->
      encode_fingerprint_text buf "s" text
    | Nil -> Buffer.add_string buf "nil;"
    | Int64 _ -> Buffer.add_string buf "i;"
    | Float _ -> Buffer.add_string buf "f;"
    | String _ -> Buffer.add_string buf "s;"
    | Symbol _ -> Buffer.add_string buf "y;"
    | Bool value -> Buffer.add_string buf (if value then "bt;" else "bf;")
    | Uuid _ -> Buffer.add_string buf "u;"
    | Instant _ -> Buffer.add_string buf "t;"
    | Regex _ -> Buffer.add_string buf "re;"
    | TxRef -> Buffer.add_string buf "txref;"
    | Ref_to _ -> Buffer.add_string buf "ref-to;"
    | List values ->
      Buffer.add_string buf "l(";
      List.iter (shape buf) values;
      Buffer.add_char buf ')'
    | Vector values ->
      Buffer.add_string buf "v(";
      List.iter (shape buf) values;
      Buffer.add_char buf ')'
    | Set values ->
      let parts = List.map (fun value ->
        let part = Buffer.create 31 in
        shape part value;
        Buffer.contents part) values |> List.sort compare in
      Buffer.add_string buf "set(";
      List.iter (fun part -> encode_fingerprint_text buf "p" part) parts;
      Buffer.add_char buf ')'
    | Map entries ->
      let parts = List.map (fun (key, value) ->
        let part = Buffer.create 63 in
        shape part key;
        shape part value;
        Buffer.contents part) entries |> List.sort compare in
      Buffer.add_string buf "m(";
      List.iter (fun part -> encode_fingerprint_text buf "p" part) parts;
      Buffer.add_char buf ')'
    | Tuple values ->
      Buffer.add_string buf "tuple(";
      List.iter (function Some value -> shape buf value | None -> Buffer.add_string buf "none;") values;
      Buffer.add_char buf ')'
  in
  fun value ->
    let buf = Buffer.create 63 in
    shape buf value;
    Buffer.contents buf

(* The scan graph is a re-execution of fresh-graph creation. Random UUIDs,
   creation times, and config-file text differ between scan and target, but
   those differences do not affect entity/tx allocation. This structural
   fingerprint keeps allocation-relevant facts exact (entity ids, tx ids,
   reference targets, idents, stable page/file names) while normalizing
   time/random/content scalar values. Any added user write, migration write,
   or graph-creation change also changes the datom set and therefore the
   fingerprint. *)
let scan_seed_fingerprint_data (db : db) : string =
  let entries =
    datoms db Eavt ()
    |> Seq.fold_left
         (fun entries (d : datom) ->
            let buf = Buffer.create 127 in
            Buffer.add_string buf (string_of_int d.e);
            Buffer.add_char buf '|';
            encode_fingerprint_text buf "a" d.a;
            Buffer.add_char buf '|';
            Buffer.add_string buf (scan_seed_value_shape d.a d.v);
            Buffer.add_char buf '|';
            Buffer.add_string buf (string_of_int d.tx);
            Buffer.contents buf :: entries)
         []
  in
  let buf = Buffer.create 4096 in
  Buffer.add_string buf "max-eid:";
  Buffer.add_string buf (string_of_int db.max_eid);
  Buffer.add_string buf ";max-tx:";
  Buffer.add_string buf (string_of_int db.max_tx);
  Buffer.add_char buf ';';
  List.iter
    (fun entry -> encode_fingerprint_text buf "d" entry)
    (List.sort compare entries);
  Buffer.contents buf

let scan_seed_fingerprint (db : db) : string Eff.t =
  Crypto.sha256_hex (scan_seed_fingerprint_data db)

let scan_seed_matches conn cache =
  let db = Datascript.db conn in
  if db.max_eid <> cache.sc_seed_max_eid || db.max_tx <> cache.sc_seed_max_tx then
    Eff.pure false
  else if cache.sc_seed_fingerprint = "" then Eff.pure false
  else scan_seed_fingerprint db |> Eff.map (fun actual -> actual = cache.sc_seed_fingerprint)

(* The separate config descriptor wins over a file entry with the same path. *)
let index_files_by_path config_file files =
  let index = Hashtbl.create (List.length files + 1) in
  List.iter
    (fun file ->
      match bm_get_string file "path" with
      | Some path when not (Hashtbl.mem index path) -> Hashtbl.add index path file
      | _ -> ())
    (config_file :: files);
  index

let validate_scan_cache files_by_path files cache =
  if input_paths_of_files files <> sorted_input_paths cache.sc_input_paths then
    Eff.pure false
  else
    forall_eff
      (fun state ->
        match Hashtbl.find_opt files_by_path state.sf_path with
        | None -> Eff.pure false
        | Some file ->
          file_text_fingerprint file
          >>= fun actual -> Eff.pure (actual = state.sf_hash))
      cache.sc_files
    >>= fun files_match ->
    if not files_match then Eff.pure false
    else
      forall_eff
        (fun state ->
          match Hashtbl.find_opt files_by_path state.sa_path with
          | None -> Eff.pure false
          | Some file ->
            asset_fingerprint file
            >>= fun actual ->
            let complete =
              match state.sa_hash with
              | None -> true
              | Some _ ->
                Option.is_some state.sa_asset_id
                && Option.is_some state.sa_asset_type
            in
            Eff.pure (actual = state.sa_hash && complete))
        cache.sc_assets

let copy_scan_assets repo files_by_path cache =
  let rec loop = function
    | [] -> Eff.pure ()
    | state :: rest ->
      if import_is_cancelled repo then raise Gp_exporter.Import_cancelled;
      (match state.sa_hash, state.sa_asset_id, state.sa_asset_type with
       | Some expected, Some asset_id, Some asset_type ->
         (match Hashtbl.find_opt files_by_path state.sa_path with
          | None -> raise Scan_cache_invalid
          | Some file ->
            read_import_asset_payload file
            >>= fun payload ->
            (match payload with
             | None -> raise Scan_cache_invalid
             | Some payload ->
               Crypto.sha256_hex payload
               >>= fun actual ->
               if actual <> expected then raise Scan_cache_invalid;
               if state.sa_pdf_annotation then Eff.pure ()
               else
                 Asset_store.write_bytes ~repo
                   ~name:(Sync_assets.asset_file_name asset_id asset_type) payload)
            >>= fun () -> loop rest)
       | _ -> loop rest)
  in
  loop cache.sc_assets

let valid_scan_artifact_path path =
  match Runtime_env.kind () with
  | Runtime_env.Browser_worker | Runtime_env.Node -> false
  | Runtime_env.Native ->
    let trim_dir path =
      let len = String.length path in
      if len > 1 && path.[len - 1] = '/' then String.sub path 0 (len - 1) else path
    in
    trim_dir (Filename.dirname path) = trim_dir (Filename.get_temp_dir_name ())
    &&
    let base = Filename.basename path in
    String.starts_with ~prefix:scan_artifact_prefix base
    && Common_util.str_ends_with base ".sqlite"

let load_scan_db cache =
  match cache.sc_artifact_path with
  | Some artifact_path when valid_scan_artifact_path artifact_path ->
    let sqlite = Sqlite.open_db ~path:artifact_path in
    (* The journal is read fully into memory, so nothing after this needs the
       handle, whichever way the import ends. *)
    let scan_txs = try Some (read_scan_txs sqlite) with _ -> None in
    (try Sqlite.close sqlite with _ -> ());
    Option.map (fun ss_txs -> { ss_txs }) scan_txs
  | Some _ -> None
  | None ->
    Hashtbl.find_opt scan_db_cache cache.sc_id

let discard_scan_cache_effect cache =
  Hashtbl.remove scan_db_cache cache.sc_id;
  match cache.sc_artifact_path with
  | None -> Eff.pure ()
  | Some path when not (valid_scan_artifact_path path) ->
    Worker_log.error "file-graph-scan-cache-invalid-artifact-path"
      [ ("artifact-path", path) ];
    Eff.pure ()
  | Some path ->
    Eff.catch (File_sys.is_file path) (fun _ -> Eff.pure false)
    >>= fun is_file ->
    (if is_file then Eff.catch (File_sys.is_symbolic_link path) (fun _ -> Eff.pure false)
     else Eff.pure false)
    >>= fun is_symlink ->
    if is_file && not is_symlink then
      Eff.catch (File_sys.remove path) (fun error ->
        Worker_log.error "file-graph-scan-cache-cleanup"
          [ ("artifact-path", path); ("error", Printexc.to_string error) ];
        Eff.pure ())
    else begin
      Worker_log.error "file-graph-scan-cache-invalid-artifact-path"
        [ ("artifact-path", path) ];
      Eff.pure ()
    end

let terminal_compact_of_scan_report report =
  let keys =
    [ "org-file-count"; "ignored-files-count"; "ignored-assets-count"
    ; "ignored-properties-count"; "validation-error-count"; "notifications"
    ; "ignored-files-detail"; "ignored-assets-detail"; "ignored-properties-detail"
    ; "validation-errors-detail" ]
  in
  let cap_array value =
    match value with
    | Wire.Array items when List.length items > 20 ->
      let rec take n = function
        | x :: rest when n > 0 -> x :: take (n - 1) rest
        | _ -> []
      in
      Wire.Array (take 20 items)
    | _ -> value
  in
  Wire.kw_map
    (List.filter_map
       (fun key ->
         match Wire.get key report with
         | Some value ->
           Some
             (key,
              if key = "ignored-files-detail" || key = "ignored-assets-detail"
                 || key = "ignored-properties-detail" || key = "validation-errors-detail"
              then cap_array value
              else value)
         | None -> None)
       keys)

let adopt_scan_txs conn scan_txs =
  let db_before = Datascript.db conn in
  try
    List.iter
      (fun scan_tx ->
         let tx_meta =
           if Db_tx.tx_meta_flag scan_tx.stx_meta "skip-store?" then scan_tx.stx_meta
           else ("skip-store?", Bool true) :: scan_tx.stx_meta
         in
         ignore
           (Datascript.transact_conn conn
              (List.map (fun d -> Datascript.Raw_datom d) scan_tx.stx_data)
              ~tx_meta))
      scan_txs;
    (* The journal was recorded while the importer's skip-store conn flag
       was set. datascript strips that control key before listeners see a
       report, so replay must restore it here and then write the same single
       terminal snapshot as a full import. *)
    (match (Datascript.db conn).storage_ref with
     | Some storage ->
       ignore (Datascript.store (Datascript.db conn));
       Datascript.store_tail storage []
     | None -> ())
  with error ->
    (* Replay writes no graph-storage tail while skip-store is active, so a
       failure has not persisted imported datoms. Restore the untouched
       in-memory seed and fail the import; never fall back onto a partially
       replayed graph. *)
    Datascript.Conn.update_db conn (fun _ -> db_before);
    raise error

let terminal_result_publishable result =
  let status_is s = Wire.get "status" result = Some (Wire.Keyword s) in
  let persisted = Wire.get "persisted?" result = Some (Wire.Bool true) in
  let validation_passed =
    match Wire.get "validation" result with
    | Some validation ->
        Wire.get "status" validation = Some (Wire.Keyword "passed")
        && Wire.get "error-count" validation = Some (Wire.Int 0)
    | None -> false
  in
  if
    status_is "completed" && persisted && validation_passed
    && Wire.get "issue-count" result = Some (Wire.Int 0)
  then true
  else status_is "completed-with-errors" && persisted && validation_passed

(* An unacknowledged create-only import target must not stay Ready in this
   worker: the normal open fast path would otherwise return that in-memory
   partial conn before lifecycle cleanup can run.  Drop the datascript conn
   before the full close so even a close failure cannot re-expose it through
   the Ready short-circuit.

   Browser sqlite-wasm caches OPFS pool initialization by VFS name and
   pauseVfs does not invalidate that cache.  While the import lifecycle
   lock is still held, remove the create-only target's pool through
   removeVfs as well: this both retires the unpublishable storage and
   drops the cached initialization before another worker can reclaim the
   directory.  The pending marker lives outside the pool directory and is
   deliberately preserved for idempotent rollback/list cleanup. *)
let close_pending_import_graph_resources repo : unit Eff.t =
  Import_lifecycle.pending repo >>= fun pending ->
  if not pending then Eff.pure ()
  else begin
    Worker_state.drop_datascript_conn repo;
    let close_result =
      try
        !Worker_state.close_graph_resources_fn repo;
        Eff.pure ()
      with exn -> Eff.error exn
    in
    Eff.finally close_result (fun () ->
        if Runtime_env.kind () = Runtime_env.Browser_worker then
          Sqlite.remove_vfs ~repo
        else Eff.pure ())
  end

let close_unpublishable_import_then_release repo : unit Eff.t =
  Eff.finally
    (close_pending_import_graph_resources repo)
    (fun () -> Import_lifecycle.release repo)

(* ---- <import-file-graph! ---- *)

let import_file_graph (args : Wire.t list) : Wire.t Eff.t =
  let args =
    match args with
    | Wire.Nil :: rest -> Wire.String "" :: rest
    | _ -> args
  in
  match args with
  | Wire.String repo :: config_file_t :: files_t :: opts_t :: rest_args ->
    (match Worker_state.datascript_conn repo with
     | None -> Eff.pure Wire.nil
     | Some conn ->
       let run_id = Uuid_gen.uuid () in
       let notifications = ref [] in
       let config_file = import_config config_file_t in
       let files = import_files files_t in
       let opts = wire_bm opts_t in
       let scan_cache =
         match rest_args with
         | scan_t :: _ -> scan_cache_of_wire scan_t
         | [] -> None
       in
       let options =
         let options = options_of_opts (Some repo) opts notifications in
         { options with Gp_exporter.import_cancelled = (fun () -> import_is_cancelled repo) }
       in
       let full_import () =
         Eff.catch
           (Eff.map (fun r -> Some r)
              (Gp_exporter.export_file_graph conn conn config_file files options))
           (fun e ->
             if e = Gp_exporter.Import_cancelled then Eff.error e
             else
               (* A catastrophic failure outside the per-file isolation
                  (post-pass phases, pipeline internals) must not throw away
                  everything already transacted: keep the partial graph and
                  report the failure instead of raising into an unlink. *)
               let msg =
                 "Import stopped early with error:\n" ^ Printexc.to_string e
               in
               Worker_log.error "import-file-graph-stopped-early"
                 [ ("error", Printexc.to_string e) ];
               notifications :=
                 [ ("msg", Datascript.String msg)
                 ; ("level", Datascript.Keyword "error") ]
                 :: !notifications;
               Eff.pure None)
         >>= fun result_opt ->
         set_import_ui_state [ "graph/importing-state"; "step" ]
           (Keyword "validating");
         set_import_ui_state [ "graph/importing-state"; "label" ]
           (Keyword "import/validating-graph");
         set_import_ui_state [ "graph/importing-state"; "current-page" ]
           Nil;
         let validation = Worker_db_validate.validate_db ~fix:false conn in
         if import_is_cancelled repo then raise Gp_exporter.Import_cancelled;
         Eff.pure
           (terminal_import_result run_id
              (compact_import_result
                 (match result_opt with Some r -> r | None -> [])
                 (List.rev !notifications)
                 validation))
       in
       let prepare_reuse cache =
         let files_by_path = index_files_by_path config_file files in
         validate_scan_cache files_by_path files cache
         >>= fun valid ->
         if not valid then Eff.pure None
         else
           scan_seed_matches conn cache
           >>= fun seed_matches ->
           if not seed_matches then begin
             Worker_log.info "file-graph-scan-cache-seed-mismatch" [];
             Eff.pure None
           end else
           Eff.catch
             (match (try load_scan_db cache with _ -> None) with
              | None -> Eff.pure None
              | Some loaded ->
                copy_scan_assets repo files_by_path cache
                >>= fun () -> Eff.pure (Some loaded))
             (fun error ->
               if error = Gp_exporter.Import_cancelled then Eff.error error
               else begin
                 Worker_log.error "file-graph-scan-cache-reuse"
                   [ ("error", Printexc.to_string error) ];
                 Eff.pure None
               end)
       in
       let run =
         match scan_cache with
         | None -> full_import ()
         | Some cache ->
           (* A scan token is single-use. Deleting it in finally covers
              cancellation and reuse-preparation failures as well as the two
              normal paths below. *)
           Eff.finally
             (prepare_reuse cache
              >>= fun prepared ->
              (match prepared with
               | None -> full_import ()
               | Some scan_snapshot ->
                 if import_is_cancelled repo then raise Gp_exporter.Import_cancelled;
                 let reset_error =
                   try
                     if Sync_state.has_client_ops_conn repo then
                       Sqlite.transaction (Sync_state.client_ops_conn repo) (fun () ->
                         adopt_scan_txs conn scan_snapshot.ss_txs)
                     else adopt_scan_txs conn scan_snapshot.ss_txs;
                     None
                   with error -> Some error
                 in
                 (match reset_error with
                  | Some error -> Eff.error error
                  | None ->
                    set_import_ui_state [ "graph/importing-state"; "step" ]
                      (Keyword "validating");
                    set_import_ui_state [ "graph/importing-state"; "label" ]
                      (Keyword "import/validating-graph");
                    set_import_ui_state [ "graph/importing-state"; "current-page" ]
                      Nil;
                    if import_is_cancelled repo then raise Gp_exporter.Import_cancelled;
                    Eff.pure
                      (terminal_import_result run_id
                         (terminal_compact_of_scan_report cache.sc_report)
                       |> fun result ->
                       Cljs_map.assoc result "scan-cache-hit?" (Wire.Bool true)))))
             (fun () -> discard_scan_cache_effect cache)
       in
       mark_import_active repo;
       let run =
         Eff.bind run (fun result ->
             (* Scan-cache adoption writes the database snapshot synchronously
                before producing this terminal result.  Publish only the
                outcomes the importer accepts; validation failures stay
                pending so rollback or post-crash cleanup cannot expose them.
                Non-publishable terminals must also retire this worker's Ready
                conn before the lifecycle lock can make regular creation
                eligible again. *)
             (if terminal_result_publishable result then
                Import_lifecycle.clear_pending repo
                >>= fun () -> Import_lifecycle.release repo
              else close_unpublishable_import_then_release repo)
             >>= fun () -> Eff.pure result)
       in
       let run =
         Eff.catch run (fun error ->
             (* A failed/cancelled attempt can never resume: browser file
                handles are owned by the importing page.  Retire the in-memory
                target before releasing the cross-worker reclamation lock; the
                pending marker remains so list/open cleanup can retire the
                storage. *)
             close_unpublishable_import_then_release repo
             >>= fun () -> Eff.error error)
       in
       Eff.finally run (fun () -> clear_import_state repo; Eff.pure ()))
  | _ -> invalid_arg "import-file-graph expects (repo config-file files opts)"

let scan_file_graph = function
  | [ config_file; files; opts ] ->
      let config_file = import_config config_file in
      let files = import_files files in
      let notifications = ref [] in
      let options = options_of_opts None (wire_bm opts) notifications in
      let options = { options with set_ui_state = (fun _ _ -> ()) } in
      let options, file_states, asset_states = instrument_scan_options options in
      let scan_id = Uuid_gen.uuid () in
      let conn, artifact_path, sqlite = create_scan_conn () in
      let scan_txs = ref [] in
      ignore
        (Datascript.listen conn "file-graph-scan-tx-journal"
           (fun report ->
              if report.tx_data <> [] then
                scan_txs :=
                  { stx_meta = report.tx_meta; stx_data = report.tx_data }
                  :: !scan_txs));
      let initial_max_eid = (db conn).max_eid in
      let seed_max_eid = (db conn).max_eid in
      let seed_max_tx = (db conn).max_tx in
      let work =
        cleanup_stale_scan_artifacts ()
        >>= fun () ->
        scan_seed_fingerprint (db conn)
        >>= fun seed_fingerprint ->
        Gp_exporter.export_file_graph conn conn config_file files options
        >>= fun result ->
        let imported = db conn in
        let count attr =
          datoms imported Aevt ~a:attr ()
          |> Seq.fold_left (fun n datum -> if datum.e > initial_max_eid then n + 1 else n) 0
        in
        let validation = Worker_db_validate.validate_db ~fix:false conn in
        let scan_files, scan_assets = scan_states_of_tables file_states asset_states in
        let compact =
          compact_import_result ~preview:true result (List.rev !notifications) validation
        in
        let scan_txs = List.rev !scan_txs in
        (match sqlite with
         | Some artifact_sqlite -> write_scan_txs artifact_sqlite scan_txs
         | None -> ());
        let cache =
          { sc_id = scan_id
          ; sc_artifact_path = artifact_path
          ; sc_input_paths = input_paths_of_files files
          ; sc_files = scan_files
          ; sc_assets = scan_assets
          ; sc_report = compact
          ; sc_seed_max_eid = seed_max_eid
          ; sc_seed_max_tx = seed_max_tx
          ; sc_seed_fingerprint = seed_fingerprint }
        in
        (match artifact_path with
         | Some _ -> ()
         | None -> Hashtbl.replace scan_db_cache scan_id { ss_txs = scan_txs });
        let report =
          compact
          |> fun report -> Cljs_map.assoc report "page-count" (Wire.Int (count "block/name"))
          |> fun report -> Cljs_map.assoc report "journal-count" (Wire.Int (count "block/journal-day"))
          |> fun report -> Cljs_map.assoc report "block-count" (Wire.Int (count "block/page"))
          |> fun report -> Cljs_map.assoc report "scan-cache" (scan_cache_wire cache)
        in
        Eff.pure report
      in
      let remove_artifact_then_error error =
        (match artifact_path with
         | Some path ->
           Eff.catch (File_sys.remove path) (fun cleanup_error ->
             Worker_log.error "file-graph-scan-cache-cleanup"
               [ ("artifact-path", path)
               ; ("error", Printexc.to_string cleanup_error) ];
             Eff.pure ())
         | None -> Eff.pure ())
        >>= fun () -> Eff.error error
      in
      Eff.finally
        (Eff.catch work remove_artifact_then_error)
        (fun () ->
          Db_tx.release_flags conn;
          (match sqlite with
           | Some sqlite -> (try Sqlite.close sqlite with _ -> ())
           | None -> ());
          Eff.pure ())
  | _ -> invalid_arg "scan-file-graph expects (config-file files opts)"

let discard_file_graph_scan = function
  | [ scan_t ] ->
    (match scan_cache_of_wire scan_t with
     | Some cache -> discard_scan_cache_effect cache >>= fun () -> Eff.pure (Wire.Bool true)
     | None -> Eff.pure Wire.nil)
  | _ -> invalid_arg "discard-file-graph-scan expects (scan-cache)"

let register_import_endpoints () =
  Dispatcher.register "thread-api/import-file-graph" import_file_graph;
  Dispatcher.register "thread-api/scan-file-graph" scan_file_graph;
  Dispatcher.register "thread-api/cancel-import-file-graph" cancel_import_file_graph;
  Dispatcher.register "thread-api/discard-file-graph-scan" discard_file_graph_scan

let init () =
  register_import_endpoints ()

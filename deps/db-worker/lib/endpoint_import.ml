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

(* ---- <import-file-graph! ---- *)

let import_file_graph (args : Wire.t list) : Wire.t Eff.t =
  let args =
    match args with
    | Wire.Nil :: rest -> Wire.String "" :: rest
    | _ -> args
  in
  match args with
  | Wire.String repo :: config_file_t :: files_t :: opts_t :: _ ->
    (match Worker_state.datascript_conn repo with
     | None -> Eff.pure Wire.nil
     | Some conn ->
       let run_id = Uuid_gen.uuid () in
       let notifications = ref [] in
       let config_file = import_config config_file_t in
       let files = import_files files_t in
       let opts = wire_bm opts_t in
       let options =
         let options = options_of_opts (Some repo) opts notifications in
         { options with Gp_exporter.import_cancelled = (fun () -> import_is_cancelled repo) }
       in
       mark_import_active repo;
       Eff.finally
         (Eff.catch
            (Eff.map (fun r -> Some r)
               (Gp_exporter.export_file_graph conn conn config_file files
                  options))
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
                  validation)))
         (fun () -> clear_import_state repo; Eff.pure ()))
  | _ -> invalid_arg "import-file-graph expects (repo config-file files opts)"

let scan_file_graph = function
  | [ config_file; files; opts ] ->
      let config_file = import_config config_file in
      let files = import_files files in
      let notifications = ref [] in
      let options = options_of_opts None (wire_bm opts) notifications in
      let options = { options with set_ui_state = (fun _ _ -> ()) } in
      let conn = Sqlite_export.create_conn () in
      let initial_max_eid = (db conn).max_eid in
      Eff.finally
        (Gp_exporter.export_file_graph conn conn config_file files options
         >>= fun result ->
         let imported = db conn in
         let count attr =
           datoms imported Aevt ~a:attr ()
           |> Seq.fold_left (fun n datum -> if datum.e > initial_max_eid then n + 1 else n) 0
         in
         let validation = Worker_db_validate.validate_db ~fix:false conn in
         let report =
           compact_import_result ~preview:true result (List.rev !notifications) validation
           |> fun report -> Cljs_map.assoc report "page-count" (Wire.Int (count "block/name"))
           |> fun report -> Cljs_map.assoc report "journal-count" (Wire.Int (count "block/journal-day"))
           |> fun report -> Cljs_map.assoc report "block-count" (Wire.Int (count "block/page"))
         in
         Eff.pure report)
        (fun () -> Db_tx.release_flags conn; Eff.pure ())
  | _ -> invalid_arg "scan-file-graph expects (config-file files opts)"

let register_import_endpoints () =
  Dispatcher.register "thread-api/import-file-graph" import_file_graph;
  Dispatcher.register "thread-api/scan-file-graph" scan_file_graph;
  Dispatcher.register "thread-api/cancel-import-file-graph" cancel_import_file_graph

let init () =
  register_import_endpoints ()

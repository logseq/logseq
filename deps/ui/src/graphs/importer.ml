open Promise_ext
open Lui_elements

module T = I18n

(* Ui_services file reads return Ui_task; the import flows stay
   promise-chained — bridge at the call site *)
let promise_of = Subs_state.promise_of_task

let then_keep promise f =
  ignore (let* value = promise in f value; Js.Promise.resolve ())

let block_export_payload data =
  Wire.get data "logseq.db.sqlite.export/block" <> None

(* The worker accepts optional build instructions. A graph file must
   actually contain graph data, not just an arbitrary EDN options map. *)
let graph_export_payload data =
  match Wire.get data "logseq.db.sqlite.export/graph-format" with
  | Some (Wire.Keyword "datoms") ->
      (match Wire.get data "datoms" with
       | Some (Wire.Array (_ :: _) | Wire.List (_ :: _)) -> true
       | _ -> false)
  | _ ->
      let pages = Wire.get data "pages-and-blocks" in
      let classes = Wire.get data "classes" and properties = Wire.get data "properties" in
      let map = function Some (Wire.Map _) | None -> true | _ -> false in
      (pages <> None || classes <> None || properties <> None)
      && map classes && map properties
      && (match pages with Some (Wire.Array _ | Wire.List _) | None -> true | _ -> false)

let finish_import ~nav_at_start repo =
  (* Acknowledge only after the imported graph is visible in durable local
     metadata; navigation can be interrupted or delayed by the user. *)
  (match Graphs_ops.remember_open repo with
   | () -> Toast.success (T.t "import/file-finished")
   | exception error ->
       Ui_services.log_error ("Failed to save imported graph metadata", error);
       Toast.warning (T.t "import/graph-metadata-warning");
       ignore (Graphs_ops.refresh ()));
  let auto_open_req = Graphs_ops.register_pending_auto_open repo in
  Ui_services.timers_later ~ms:4000 (fun () ->
      let finish () = Graphs_ops.finish_pending_auto_open repo auto_open_req in
      if Graphs_ops.is_pending_auto_open repo auto_open_req &&
         !Graphs_ops.nav_req = nav_at_start &&
         not (Option.exists Editor_state.is_draft (Editor_state.editing ())) then
        ignore
          ((let* repos = Graphs_ops.refresh () in
            let open_existing =
              Graphs_ops.is_pending_auto_open repo auto_open_req &&
              !Graphs_ops.nav_req = nav_at_start &&
              not (Option.exists Editor_state.is_draft (Editor_state.editing ())) &&
              List.mem repo repos
            in
            finish ();
            if open_existing then ignore (Graphs_ops.navigate_journal repo);
            Js.Promise.resolve ()))
      else finish ())


type import_activity =
  { active_repo : string
  ; cancel_requested : bool }

let active_import_cell : import_activity option Signal.state option ref = ref None
let import_cancellations : (string, unit) Hashtbl.t = Hashtbl.create 4

let active_import_st ctx =
  match !active_import_cell with
  | Some st -> st
  | None ->
      let st = Signal.state ctx.Lui_ui.ui_scheduler None in
      active_import_cell := Some st;
      st

let set_active_import value =
  match !active_import_cell with
  | Some st -> Signal.set st value; Runtime.flush ()
  | None -> ()

let clear_active_import repo =
  match !active_import_cell with
  | Some st ->
      (match Signal.get_state st with
       | Some activity when activity.active_repo = repo -> set_active_import None
       | _ -> ())
  | None -> ()

let cancel_file_graph_import ctx repo =
  match Signal.get_state (active_import_st ctx) with
  | Some activity when activity.active_repo = repo && not activity.cancel_requested ->
      set_active_import (Some { activity with cancel_requested = true });
      Hashtbl.replace import_cancellations repo ();
      ignore
        (Js.Promise.catch
           (fun error ->
              Ui_services.log_error ("Import cancellation failed", error);
              Js.Promise.resolve Wire.Nil)
           (Runtime.invoke1 "thread-api/cancel-import-file-graph" (Wire.String repo)))
  | _ -> ()

(* name prompt -> validate -> run import; `run` resolves true only when
   the import actually landed (it may toast a local error itself) *)
let ask_name_and_run ?(restored=false) ?default_value ?preview
    ?(on_dismiss=fun () -> ()) run =
  Dialogs_state.prompt ~title:(T.t "import/new-graph-name") ?preview
    ?submit_label:(Option.map (fun _ -> T.t "import/start") preview)
    ~placeholder:(T.t "graph/name-placeholder") ?default_value ~on_dismiss ~on_submit:(fun name ->
      let name = String.trim name in
      if name = "" then Toast.error (T.t "import/empty-graph-name")
      else if Graphs_ops.invalid_name name then
        Graphs_ops.warn_invalid_name name
      else if Graphs_ops.already_exists name then
        Toast.error (T.already_exists name)
      else (
        Dialogs_state.close_prompt ();
        let repo = Graph.full_graph_name name in
        let nav_at_start = !Graphs_ops.nav_req in
        let directory_start = match preview with
          | Some { file_graph = Some _; _ } -> Some (Ui_services.time_now ())
          | _ -> None in
        let progress_key = "import-running-" ^ repo in
        Toast.show ~kind:"info" ~key:progress_key ~duration:0 (T.t "import/loading");
        ignore
          (let* ok =
            (Js.Promise.catch
               (fun e ->
                  Ui_services.log_error ("Import failed", e);
                  Toast.error (T.t "import/import-error");
                  Js.Promise.resolve false)
               (run repo))
          in
          Runtime.send (Action.Toast_dismiss_key progress_key);
          Runtime.flush ();
          if ok then begin
            match directory_start with
            | Some start ->
                let seconds = Printf.sprintf "%.3f" ((Ui_services.time_now () -. start) /. 1000.) in
                Ui_services.log_info (T.sub (T.en_text "import/file-graph-success") [seconds]);
                Toast.success (T.t1 "import/file-graph-success" seconds)
            | None when restored -> Toast.success (T.t "import/file-finished")
            | None -> finish_import ~nav_at_start repo
          end;
          Js.Promise.resolve ())))
  ()

let import_sqlite_binary repo payload =
  let* result =
    Editor_actions.after_pending_input ~dismiss_drafts:false (fun () ->
     Runtime.invoke3 "thread-api/import-db-binary"
       (Wire.String repo)
       (Wire.Binary payload) (Wire.Map [Wire.kw "fresh?", Wire.Bool true]))
  in
  if Rtc_error.is_error result then failwith "Could not import the SQLite database";
  Js.Promise.resolve ()

let import_sqlite_db repo (file : Ui_services.file) =
  let* payload = promise_of (file.file_binary ()) in
  let* () = import_sqlite_binary repo payload in
  Js.Promise.resolve true

let import_graph repo options =
  let* result = Editor_actions.after_pending_input (fun () ->
    Runtime.invoke2 "thread-api/import-graph" (Wire.String repo) (Wire.Map options)) in
  if result <> Wire.Bool true then failwith "Graph import failed";
  Js.Promise.resolve true

let import_edn_graph repo data =
  let* validation = Runtime.invoke1 "thread-api/validate-export" data in
  (match validation, Wire.get validation "error" with
   | _, Some (Wire.String message) ->
       Toast.error message;
       Js.Promise.resolve false
   | Wire.Map _, None ->
       import_graph repo [ Wire.kw "edn", data; Wire.kw "config", Wire.String Graph.default_config ]
   | _ -> failwith "Invalid EDN validation response")

let import_data () =
  let graph = Runtime.repo () in
  if graph <> "" then
    Dialogs_state.prompt ~title:(T.t "command.misc/import-edn-data")
      ~multiline:true ~placeholder:"{}" ~submit_label:(T.t "import/title")
      ~on_submit:(fun source ->
        match (try Some (Edn.parse_exact source) with _ -> None) with
        | Some (Wire.Map _ as data)
          when Wire.get data "logseq.db.sqlite.export/graph-format" = Some (Wire.Keyword "datoms")
               && graph_export_payload data ->
            (* A datom snapshot replaces the entire database. Never submit it
               as a batch edit against the user's current graph. *)
            Dialogs_state.close_prompt ();
            ask_name_and_run (fun repo -> import_edn_graph repo data)
        | Some (Wire.Map _ as data) when block_export_payload data || graph_export_payload data ->
            Dialogs_state.close_prompt ();
            let run current =
              if Runtime.repo () = graph then
                let target = Wire.Map (match current with
                  | Some block -> [Wire.kw "current-block", block]
                  | None -> []) in
                then_keep (Outliner_ops.apply_and_refresh_result
                  [Outliner_ops.op "batch-import-edn" [data; target]]) (function
                  | None -> ()
                  | Some data ->
                    match Option.bind (Wire.get data "result")
                        (fun result -> Wire.get result "error") with
                    | Some (Wire.String message) -> Toast.error message
                    | Some error -> Toast.error (Edn.to_string error)
                    | None -> Toast.success (T.t "import/successful")) in
            if block_export_payload data then
              let current = match Editor_state.editing () with
                | Some editing -> Some editing.Editor_state.uuid
                | None -> List.nth_opt (Editor_actions.selected_uuids ()) 0 in
              (match current with
               | None -> Toast.warning (T.t "block/not-found-warning")
               | Some uuid ->
                   then_keep (Runtime.invoke3 "thread-api/pull" (Wire.String graph)
                     (Wire.String "[:block/uuid {:block/page [:block/uuid]}]")
                     (Wire.Array [Wire.kw "block/uuid"; Wire.Uuid uuid]))
                     (fun block -> match Wire.get block "block/page" with
                       | Some (Wire.Map _ as page) ->
                           run (Some (Wire.Map [Wire.kw "block/uuid", Wire.Uuid uuid;
                             Wire.kw "block/page", page]))
                       | _ -> Toast.error (T.t "import/cannot-import-block-into-non-block-entity")))
            else run None
        | _ -> Toast.warning (T.t "import/submitted-edn-invalid")) ()

let import_edn repo (file : Ui_services.file) =
  let* text = promise_of (file.Ui_services.file_text ()) in
  match (try Some (Edn.parse_exact text) with _ -> None) with
  | Some (Wire.Map _ as data) when block_export_payload data ->
      Toast.error (T.t "import/cannot-import-block-into-non-block-entity");
      Js.Promise.resolve false
  | Some (Wire.Map _ as data) when graph_export_payload data ->
      import_edn_graph repo data
  | _ ->
      Toast.error (T.t "import/invalid-edn-file");
      Js.Promise.resolve false

let import_error message =
  Ui_services.log_error_message ("directory import: " ^ message);
  failwith message

let import_path (file : Ui_services.file) =
  match file.file_relative_path with
  | Some path when Str_util.valid_relative_path path -> path
  | _ -> import_error "Directory import requires a selected-root-relative file path"

let is_import_asset path = String.starts_with ~prefix:"assets/" path

let ignored_import_path path =
  if is_import_asset path then false
  else
    let rec ignored_parts = function
      | [] -> false
      | part :: rest ->
          String.starts_with ~prefix:"." part || part = "node_modules"
          || (part = "logseq"
              && match rest with
                 | ("bak" | "version-files" | "graphs-txid.edn") :: _ -> true
                 | _ -> false)
          || ignored_parts rest
    in
    ignored_parts (String.split_on_char '/' path)
    || let extension = String.lowercase_ascii (Filename.extension path) in
       extension <> ""
       && not (List.mem extension [ ".md"; ".markdown"; ".org"; ".js"; ".edn"; ".css" ])

let file_item (path, (file : Ui_services.file)) =
  let asset = is_import_asset path in
  let read = if asset then file.file_binary else file.file_text in
  let* content =
    promise_of
      (Ui_task.catch (read ()) (fun error ->
           Ui_services.log_error_message
             ("directory import read " ^ path ^ ": " ^ Printexc.to_string error);
           Ui_task.reject error))
  in
  let modified =
    match file.file_last_modified with
    | None -> []
    | Some ms ->
        let time = Wire.Date_ms (Int64.of_float ms) in
        [ Wire.kw "last-modified-at", time; Wire.kw "file-updated-at", time ]
  in
  let payload =
    if asset then
      [ Wire.kw "asset/payload", Wire.Binary content
      ; Wire.kw "asset/size", Wire.Int (String.length content) ]
    else [ Wire.kw "file/content", Wire.String content ]
  in
  Js.Promise.resolve (Wire.Map ((Wire.kw "path", Wire.String path) :: modified @ payload))

(* Streaming import: file contents are not read upfront. Entries carry
   only path, timestamps, and a native filesystem path when available; the
   worker either reads that path directly or pulls each file lazily through
   the read-import-file ui-request, which this table answers. Keeps
   UI-thread memory flat for large graphs (thousands of pages + binary
   assets). *)
(* file handles are keyed by path in one shared table, so a second import
   starting mid-import would overwrite the first import's handles and mix
   graph contents — serialize imports instead *)
let import_in_progress = ref false

let import_file_handles : (string, Ui_services.file) Hashtbl.t =
  Hashtbl.create 257

let clear_import_file_handles () = Hashtbl.reset import_file_handles

let file_item_lazy (path, (file : Ui_services.file)) =
  Hashtbl.replace import_file_handles path file;
  let modified =
    match file.file_last_modified with
    | None -> []
    | Some ms ->
        let time = Wire.Date_ms (Int64.of_float ms) in
        [ Wire.kw "last-modified-at", time; Wire.kw "file-updated-at", time ]
  in
  let fs_path =
    match file.file_fs_path with
    | None -> []
    | Some path -> [ Wire.kw "fs-path", Wire.String path ]
  in
  Wire.Map ((Wire.kw "path", Wire.String path) :: fs_path @ modified)

let read_import_file_content (path : string) =
  match Hashtbl.find_opt import_file_handles path with
  | None -> Js.Promise.reject (Failure "Import file handle missing")
  | Some file ->
    let asset = is_import_asset path in
    let read = if asset then file.file_binary else file.file_text in
    promise_of
      (Ui_task.catch
         (Ui_task.bind (read ()) (fun content ->
              Ui_task.resolve
                (if asset then
                   Wire.Map
                     [ Wire.kw "asset/payload", Wire.Binary content
                     ; Wire.kw "asset/size", Wire.Int (String.length content) ]
                 else Wire.Map [ Wire.kw "file/content", Wire.String content ])))
         (fun error ->
            Ui_services.log_error_message
              ("directory import lazy read " ^ path ^ ": "
               ^ Printexc.to_string error);
            Ui_task.resolve Wire.Nil))

let () = Ui_requests.register_read_import_file read_import_file_content
type import_terminal = Import_success | Import_warning | Import_failure

let import_terminal result =
  let status_is s = Wire.get result "status" = Some (Wire.Keyword s) in
  let persisted = Wire.get result "persisted?" = Some (Wire.Bool true) in
  let validation_passed =
    match Wire.get result "validation" with
    | Some validation ->
        Wire.get validation "status" = Some (Wire.Keyword "passed")
        && Wire.map_get_int validation "error-count" = Some 0
    | None -> false
  in
  if status_is "completed" && persisted && validation_passed
     && Wire.map_get_int result "issue-count" = Some 0
  then Import_success
  else if status_is "completed-with-errors" && persisted && validation_passed
  then Import_warning
  else Import_failure

let prepare_file_graph_import ~config_error files =
  let seen = Hashtbl.create (List.length files) in
  let ignored, accepted =
    List.fold_left (fun (ignored, accepted) file ->
        let path = import_path file in
        if ignored_import_path path then path :: ignored, accepted
        else if Hashtbl.mem seen path then begin
          if path = "logseq/config.edn" then config_error := `Duplicate;
          import_error ("Duplicate import file: " ^ path)
        end
        else begin
          Hashtbl.add seen path ();
          ignored, (path, file) :: accepted
        end)
      ([], []) files
  in
  let configs, entries =
    List.partition (fun (path, _) -> path = "logseq/config.edn") (List.rev accepted)
  in
  let* config =
    match configs with
    | [] -> Js.Promise.resolve Wire.Nil
    | [config] ->
        let* config = file_item config in
        let valid = match Wire.map_get_string config "file/content" with
          | Some content -> (try match Edn.parse_exact content with
              | Wire.Map _ -> true | _ -> false with _ -> false)
          | None -> false
        in
        if not valid then begin
          config_error := `Invalid;
          import_error "Invalid logseq/config.edn"
        end;
        Js.Promise.resolve config
    | _ ->
        config_error := `Duplicate;
        import_error "Duplicate logseq/config.edn"
  in
  let entries = Wire.Array (List.map file_item_lazy entries) in
  Js.Promise.resolve (config, entries, List.rev ignored)

(* Per-file failure surfacing: the terminal result carries the exporter's
   error notifications ("Import failed on <path> ...") and the first capped
   ignored-file entries, so the user can see which file failed and why. *)
let import_issue_details result =
  let notification_msgs =
    match Wire.get result "notifications" with
    | Some (Wire.Array items) ->
      List.filter_map (fun item -> Wire.map_get_string item "msg") items
    | _ -> []
  in
  let file_lines key =
    match Wire.get result key with
    | Some (Wire.Array items) ->
      List.filter_map
        (fun item ->
          match Wire.map_get_string item "path" with
          | Some path ->
            let reason =
              match Option.bind (Wire.get item "reason") Wire.as_keyword with
              | Some reason -> reason
              | None -> "ignored"
            in
            Some (path ^ {js| · |js} ^ reason)
          | None -> None)
        items
    | _ -> []
  in
  let validation_lines =
    match Wire.get result "validation-errors-detail" with
    | Some (Wire.Array items) -> List.map Edn.to_string items
    | _ -> []
  in
  let lines =
    notification_msgs @ file_lines "ignored-files-detail"
    @ file_lines "ignored-assets-detail" @ validation_lines
  in
  match lines with [] -> None | _ -> Some (String.concat "\n" lines)

let import_error_transit_details result =
  if not (Rtc_error.is_error result) then None
  else
    match
      Rtc_error.fold_maps result ~f:(fun m ->
          match Wire.get m "message" with
          | Some (Wire.String message) -> [ message ]
          | _ -> [])
    with
    | message :: _ -> Some message
    | [] -> None

let discard_file_graph_scan scan_cache =
  match scan_cache with
  | None -> Js.Promise.resolve Wire.Nil
  | Some scan_cache ->
      Runtime.invoke1 "thread-api/discard-file-graph-scan" scan_cache
      |> Js.Promise.catch (fun error ->
             Ui_services.log_error ("Directory scan cleanup failed", error);
             Js.Promise.resolve Wire.Nil)

let run_file_graph_import ?scan_cache ~options repo config files =
  let previous_repo = (Runtime.model ()).Model.repo in
  let attaching = ref false in
  let partial = ref false in
  let stage = ref "check graph name" in
  let run =
    let* () = Js.Promise.resolve () in
    if Hashtbl.mem import_cancellations repo then import_error "Import cancelled";
    let* repos = Graph.list_graphs () in
    if List.mem repo repos then import_error "Target graph already exists";
    stage := "create graph";
    (* Only a successful creation proves this import made the target:
       creation is rejected when the graph already exists, and rolling
       back then must never delete a graph this import did not create. *)
    let* _ = Graph.create_graph ~background:true ~create_only:true ~import_type:"file-graph" (Graphs_ops.short_name repo) in
    attaching := true;
    if Hashtbl.mem import_cancellations repo then
      import_error "Import cancelled";
    stage := "import worker files";
    import_in_progress := true;
    let scan_args = match scan_cache with
      | Some scan_cache -> [scan_cache]
      | None -> [] in
    let* result =
      Runtime.invoke "thread-api/import-file-graph"
        ([ Wire.String repo; config; files; options ] @ scan_args)
    in
    import_in_progress := false;
    clear_import_file_handles ();
    (match import_error_transit_details result with
     | Some details ->
         Ui_services.log_error_message ("directory import worker error: " ^ details);
         Dialogs_state.ask ~title:(T.t "import/import-error")
           ~desc:"" ~details ~destructive:false ~autofocus_confirm:false
           ~on_confirm:(fun () -> ()) ();
         import_error "Directory import did not complete"
     | None -> ());
    (match import_terminal result with
     | Import_success -> ()
     | Import_warning ->
         partial := true;
         Toast.warning (T.t "import/partial-import-warning");
         (match import_issue_details result with
          | Some details ->
              Dialogs_state.ask ~title:(T.t "import/partial-import-warning")
                ~desc:"" ~details ~destructive:false ~autofocus_confirm:false
                ~on_confirm:(fun () -> ()) ()
          | None -> ())
     | Import_failure ->
         let status map =
           match Option.bind (Wire.get map "status") Wire.as_keyword with
           | Some status -> status
           | None -> "missing"
         in
         Ui_services.log_error_message
           (Printf.sprintf "directory import terminal: status=%s persisted=%b issues=%s validation=%s"
              (status result) (Wire.get result "persisted?" = Some (Wire.Bool true))
              (match Wire.map_get_int result "issue-count" with
               | Some n -> string_of_int n | None -> "missing")
              (match Wire.get result "validation" with
               | Some validation -> status validation | None -> "missing"));
         (match import_issue_details result with
          | Some details ->
              Dialogs_state.ask ~title:(T.t "import/import-error")
                ~desc:"" ~details ~destructive:false ~autofocus_confirm:false
                ~on_confirm:(fun () -> ()) ()
          | None -> ());
         import_error "Directory import did not complete");
    attaching := false;
    (* A persisted graph must be visible even if navigation is interrupted. *)
    stage := "publish imported graph";
    let* _ = Runtime.invoke1 "ui/finish-file-graph-import" (Wire.String repo) in
    let* _ = Graphs_ops.refresh () in
    stage := "restore imported graph";
    let* () = Graphs_ops.navigate_journal repo in
    Js.Promise.resolve (not !partial)
  in
  run |> Js.Promise.catch (fun _error ->
      import_in_progress := false;
      clear_import_file_handles ();
      let cancelled = Hashtbl.mem import_cancellations repo in
      if not cancelled then begin
        Ui_services.log_error_message ("directory import failed during " ^ !stage);
        Toast.error (T.t "import/import-error")
      end;
      let* _ = discard_file_graph_scan scan_cache in
      let cleanup =
        if !attaching then
          Runtime.invoke2 "thread-api/unsafe-unlink-db" (Wire.String repo)
            (Wire.Map [ Wire.kw "background?", Wire.Bool true ])
          |> Js.Promise.catch (fun cleanup_error ->
                 Ui_services.log_error ("directory import cleanup failed", cleanup_error);
                 Js.Promise.resolve Wire.Nil)
        else Js.Promise.resolve Wire.Nil
      in
      let* _ = cleanup in
      (* Reopening the previous graph is independent of the rollback:
         even a rejected creation may have closed its worker conn. *)
      match previous_repo with
      | Some previous when (Runtime.model ()).Model.repo = previous_repo ->
          Editor_actions.after_pending_input (fun () ->
          let* config = Graph.open_graph previous in
          Editor_actions.after_pending_input (fun () ->
          Runtime.send (Action.Boot_graph_ready (previous, config));
          Js.Promise.resolve false))
      | _ -> Js.Promise.resolve false)

let with_file_graph_import repo run =
  let importing_file_graphs = Graphs_ops.importing_file_graphs in
  if Hashtbl.mem importing_file_graphs repo then begin
    Toast.error (T.already_exists (Graphs_ops.short_name repo));
    Js.Promise.resolve false
  end else begin
    Hashtbl.add importing_file_graphs repo ();
    set_active_import (Some { active_repo = repo; cancel_requested = false });
    let release () =
      Hashtbl.remove importing_file_graphs repo;
      Hashtbl.remove import_cancellations repo;
      clear_active_import repo
    in
    (let* result = run () in
     release ();
     Js.Promise.resolve result)
    |> Js.Promise.catch (fun error ->
           release ();
           Ui_services.log_error ("Directory import recovery failed", error);
           Js.Promise.resolve false)
  end

(* cljs import.cljs zip helpers: entry names lowercase with "+" as "/";
   the db is the shortest db.sqlite outside the assets tree, assets are any
   file under an assets/ dir *)
let zip_norm name =
  String.lowercase_ascii (Str_util.replace_all name ~pat:"+" ~rep:"/")

let sqlite_zip_entry (es : Zip.zip_entry list) =
  let cands =
    List.filter
      (fun e ->
        let components = String.split_on_char '/' (zip_norm e.Zip.e_name) in
        match List.rev components with
        | "db.sqlite" :: dirs -> not (List.mem "assets" dirs)
        | _ -> false)
      es
  in
  match
    List.sort
      (fun a b -> compare (String.length a.Zip.e_name) (String.length b.Zip.e_name))
      cands
  with
  | e :: _ -> Some e
  | [] -> None

let named_zip_asset (entry : Zip.zip_entry) =
  let rec under_assets = function
    | [] -> None
    | dir :: rest when String.lowercase_ascii dir = "assets" ->
        Some (String.concat "/" rest)
    | _ :: rest -> under_assets rest
  in
  let name = entry.e_name in
  (* Only legacy archives use "+" as a separator. Keep literal plus signs
     and nested directories named "assets" in ordinary ZIP entries. *)
  let path = match under_assets (String.split_on_char '/' name) with
    | Some _ as path -> path
    | None -> under_assets (String.split_on_char '+' name)
  in
  match path with
  | Some path when path <> "" && not (Str_util.ends_with path "/") -> Some (path, entry)
  | _ -> None

let validate_asset_restore assets =
  let files = Hashtbl.create 17 in
  List.iter (fun (path, _) ->
    if not (Str_util.valid_relative_path path) || Hashtbl.mem files path then
      invalid_arg ("Invalid or duplicate asset path: " ^ path);
    Hashtbl.add files path ()) assets;
  let rec check_parent path =
    let parent = Filename.dirname path in
    if Hashtbl.mem files parent then invalid_arg ("Asset directory is a file: " ^ parent);
    if parent <> "." then check_parent parent
  in
  List.iter (fun (path, _) -> check_parent path) assets

let zip_entry_checksum data =
  let size = String.length data in
  let rec consume crc offset =
    let length = min (512 * 1024) (size - offset) in
    let crc = Zip.crc32_update crc data ~offset ~length in
    let next = offset + length in
    if next = size then Js.Promise.resolve crc
    else
      (* A zero-delay native timer can run in the same host queue drain. *)
      let* () = promise_of (Ui_task.create (fun ~resolve ~reject:_ ->
        Ui_services.timers_later ~ms:1 (fun () -> resolve ())))
      in
      consume crc next
  in
  consume 0l 0

let zip_entry_data buf (e : Zip.zip_entry) : string Js.Promise.t =
  let* data =
    match Zip.raw_data buf e with
    | None -> Js.Promise.reject (Failure "Invalid ZIP entry payload")
    | Some raw ->
        (match e.e_method with
         | 0 when String.length raw = e.e_size -> Js.Promise.resolve raw
         | 0 -> Js.Promise.reject (Failure "Unexpected stored ZIP entry size")
         | 8 -> promise_of (Ui_services.files_inflate_raw ~expected_size:e.e_size raw)
         | method_ ->
             Js.Promise.reject (Failure ("unsupported zip method " ^ string_of_int method_)))
  in
  let* crc = zip_entry_checksum data in
  if crc = e.e_crc then Js.Promise.resolve data
  else Js.Promise.reject (Failure "ZIP entry checksum mismatch")

let restore_with_assets ?(practice=false) repo ~database ~read assets =
  (* Validate the full destination tree before creating a graph. *)
  let* () = Js.Promise.resolve () in
  validate_asset_restore assets;
  let* () = Asset_store.validate_restore_paths ~repo (List.map fst assets) in
  let* sqlite = database () in
  let* () = import_sqlite_binary repo sqlite in
  let rec copy copied failed = function
    | [] ->
        if copied > 0 then Toast.success (T.import_assets_imported copied);
        if practice && failed > 0 then begin
          ignore (Graphs_ops.refresh ());
          Toast.warning (T.t "help.handbook/practice-incomplete");
          Js.Promise.resolve false
        end else begin
          if failed > 0 then Toast.warning (T.import_assets_skipped failed);
          Js.Promise.resolve true
        end
    | (path, source) :: rest ->
        let* written =
          (let* data = read source in
           let* () = Asset_store.write_asset_path ~repo ~path ~u8:(Str_util.binary_to_u8 data) in
           Js.Promise.resolve true)
          |> Js.Promise.catch (fun error ->
               Ui_services.log_error ("Could not restore a graph asset", error);
               Js.Promise.resolve false)
        in
        if written then copy (copied + 1) failed rest
        else copy copied (failed + 1) rest
  in
  copy 0 0 assets

let import_sqlite_archive ?practice repo buf =
  let entries = Zip.entries buf in
  match sqlite_zip_entry entries with
  | None ->
      Toast.warning (T.t "import/zip-missing-db-sqlite");
      Js.Promise.resolve false
  | Some entry ->
      restore_with_assets ?practice repo ~database:(fun () -> zip_entry_data buf entry)
        ~read:(zip_entry_data buf) (List.filter_map named_zip_asset entries)

let import_sqlite_zip repo (file : Ui_services.file) =
  let* buf = promise_of (file.Ui_services.file_binary ()) in
  import_sqlite_archive repo buf

(* Only shipped examples may supply database bytes. A Handbook link can
   select a lesson, but cannot supply a download URL or a graph name. *)
let practice_sample = function
  | "examples/engineer" -> Some ("Engineer", "engineer.zip",
      "d04667345fc6b4a73246243b0cb1823e81f0d2287105e6c599a60a060db0b722")
  | "examples/personal" -> Some ("Personal", "personal.sqlite",
      "944031d077fbcbbfa83c20c5e6ae8288e5c5905239f3a27633e55a14ac209194")
  | "examples/researcher" -> Some ("Researcher", "researcher.zip",
      "8c4d116f4f88b5a08fe2d4a3497f44bb11d1113e0f43372083be72f8d596e213")
  | "examples/student" -> Some ("Student", "student.zip",
      "cddff924f89af403beee81edd29c0a885b333292683ba94935d13b64d9829d43")
  | "examples/writer" -> Some ("Writer", "writer.sqlite",
      "25877e6aa7e45a3f1d969e57d8efabe51740f41a8f4b29f59a46459967c32ba0")
  | _ -> None

let practice_graph topic =
  Option.map (fun (name, file, digest) () ->
    let default_value = I18n.tf "help.handbook/practice-name" [name] in
    ask_name_and_run ~default_value (fun repo ->
      let url = "https://raw.githubusercontent.com/logseq/docs/c3b764cdd5b7bd29e63d7482694e4d9a7c496101/site/public/demo-graphs/" ^ file in
      let* response = Fetch.fetch url in
      if not (Fetch.Response.ok response) then failwith "Could not download practice graph";
      let* bytes = Asset_store.response_binary response in
      let* actual = Asset_store.sha256_hex (Str_util.binary_to_u8 bytes) in
      if actual <> digest then failwith "Unexpected practice graph contents";
      if String.ends_with ~suffix:".zip" file then import_sqlite_archive ~practice:true repo bytes
      else
        let* () = import_sqlite_binary repo bytes in
        Js.Promise.resolve true))
    (practice_sample topic)

let restore_sqlite ?default_value database files =
  ask_name_and_run ?default_value (fun repo ->
    let* () = Js.Promise.resolve () in
    let assets = List.filter_map (fun file ->
      let path = import_path file in
      if is_import_asset path then
        let offset = String.length "assets/" in
        Some (String.sub path offset (String.length path - offset), file)
      else None) files in
    let read (file : Ui_services.file) = promise_of (file.file_binary ()) in
    restore_with_assets repo ~database:(fun () -> read database) ~read assets)

(* Directory picks: file_parent_name is the immediate parent folder
   (pages/assets/...), not the selected root. Deriving the root from
   fs-path minus relative-path yields the folder the user actually
   picked, which is the name they expect for the graph. *)
let directory_root_name (file : Ui_services.file) =
  match file.file_fs_path, file.file_relative_path with
  | Some fs_path, Some rel when rel <> "" ->
      let normalize = String.map (function '\\' -> '/' | c -> c) in
      let fs = normalize fs_path in
      let suffix = "/" ^ rel in
      let len_fs = String.length fs and len_s = String.length suffix in
      if len_fs > len_s && String.sub fs (len_fs - len_s) len_s = suffix then
        let root = String.sub fs 0 (len_fs - len_s) in
        let base = Filename.basename root in
        if base = "" || base = "/" || base = "." then None else Some base
      else file.file_parent_name
  | _ -> file.file_parent_name

let suggested_file_name name =
  let name = String.trim name in
  let prefix = Graph.db_version_prefix in
  let name =
    if String.starts_with ~prefix name then
      String.trim (String.sub name (String.length prefix) (String.length name - String.length prefix))
    else name
  in
  if name = "" || Graphs_ops.invalid_name name then None else Some name

let suggested_graph_name raw =
  match Option.bind (Platform.decode_graph_dir_name raw) suggested_file_name with
  | Some _ as name -> name
  | None -> suggested_file_name raw

let directory_preview_details report ignored =
  let entries key =
    match Wire.get report key with Some (Wire.Array items) -> items | _ -> []
  in
  let file_entry item =
    let path = Wire.map_get_string item "path" in
    let reason =
      match Option.bind (Wire.get item "reason") Wire.as_keyword with
      | Some "hidden" -> Some (T.t "import.reason/hidden")
      | Some "unsupported-file-format" -> Some (T.t "import.reason/unsupported-file-format")
      | Some "export-failed" -> Some (T.t "import.reason/export-failed")
      | Some "whiteboard-not-supported" -> Some (T.t "import.reason/whiteboard-not-supported")
      | Some "missing-asset-data" -> Some (T.t "import.reason/missing-asset-data")
      | Some "asset-links-not-updated" -> Some (T.t "import.reason/asset-links-not-updated")
      | Some reason -> Some reason
      | None -> Wire.map_get_string item "reason"
    in
    match path, reason with
    | Some path, Some reason -> path ^ {js| · |js} ^ reason
    | Some value, None | None, Some value -> value
    | None, None -> Edn.to_string item
  in
  let section label = function
    | [] -> None
    | lines -> Some (String.concat "\n" (label :: lines))
  in
  let ignored_files = List.map file_entry (entries "ignored-files-detail") in
  let client_reason = T.t "import.reason/skipped-by-file-picker" in
  let sections =
    List.filter_map Fun.id
      [ section (T.t "import/report-ignored-files")
          (List.map (fun path -> path ^ {js| · |js} ^ client_reason) ignored @ ignored_files)
      ; section (T.t "import/report-ignored-assets")
          (List.map file_entry (entries "ignored-assets-detail"))
      ; section (T.t "import/report-ignored-properties")
          (List.map (fun item -> Option.value (Wire.map_get_string item "property")
                       ~default:(Edn.to_string item))
             (entries "ignored-properties-detail"))
      ; section (T.t "import/report-validation-errors")
          (List.map Edn.to_string (entries "validation-errors-detail"))
      ; section (T.t "import/report-errors")
          (List.map (fun item -> Option.value (Wire.map_get_string item "msg")
                       ~default:(Edn.to_string item))
             (entries "notifications")) ]
  in
  String.concat "\n\n" sections

(* A scan keeps using the shared file handles until the worker returns,
   even when the user has already chosen another source. *)
let directory_scan = ref `Idle

let file_graph_options (form : Dialogs_state.file_graph_options) =
  let names field =
    Signal.get_state field |> String.split_on_char ',' |> List.map String.trim
    |> List.filter (( <> ) "") |> List.sort_uniq String.compare
    |> List.map (fun name -> Wire.String name) in
  let all_tags = Signal.get_state form.all_tags in
  Wire.Map [Wire.kw "user-options", Wire.Map
    [ Wire.kw "extract-code-snippets", Wire.Bool (Signal.get_state form.extract_code)
    ; Wire.kw "convert-all-tags?", Wire.Bool all_tags
    ; Wire.kw "tag-classes", Wire.Array (if all_tags then [] else names form.tags)
    ; Wire.kw "remove-inline-tags?", Wire.Bool (Signal.get_state form.remove_tags)
    ; Wire.kw "property-classes", Wire.Array (names form.properties)
    ; Wire.kw "property-parent-classes", Wire.Array (names form.parents) ]]

let preview_file_graph (first : Ui_services.file) files =
  if !directory_scan = `Idle && not !import_in_progress then begin
    directory_scan := `Scanning;
    let scanning_key = "import-directory-scan" in
    let config_error = ref `None in
    Toast.show ~kind:"info" ~key:scanning_key ~duration:0 (T.t "import/scanning");
    let stop_scanning () =
      let current = !directory_scan = `Scanning in
      directory_scan := `Idle;
      Runtime.send (Action.Toast_dismiss_key scanning_key);
      Runtime.flush ();
      current && Option.is_none (Dialogs_state.value ()).prompt
    in
    ignore
      ((let* () = Js.Promise.resolve () in
        let* config, entries, ignored = prepare_file_graph_import ~config_error files in
        let field initial = Signal.state (Signal.signal_owner (Dialogs_state.signal ())) initial in
        let form = { Dialogs_state.extract_code = field false; all_tags = field false;
                     tags = field ""; remove_tags = field true; properties = field ""; parents = field "" } in
        let scanned_options = file_graph_options form in
        let* report =
          Runtime.invoke "thread-api/scan-file-graph" [config; entries; scanned_options]
        in
        Outliner_ops.check_loader_result report;
        if Wire.map_get_int report "page-count" = None then
          import_error "Directory scan returned no page count";
        let count key = Option.value (Wire.map_get_int report key) ~default:0 in
        let summary =
          T.tf "import/scan-summary"
            (List.map (fun key -> string_of_int (count key))
               ["page-count"; "block-count"; "journal-count"])
        in
        let org_count = count "org-file-count" in
        let details =
          [ (if config = Wire.Nil then T.t "import/plain-markdown-notice" else "")
          ; (if org_count > 0 then T.t1 "import/scan-org-notice" (string_of_int org_count) else "")
          ; directory_preview_details report ignored ]
          |> List.filter (( <> ) "") |> String.concat "\n\n"
        in
        let default_value = Option.bind (directory_root_name first) suggested_file_name in
        let scan_cache = Wire.get report "scan-cache" in
        if stop_scanning () then begin
          let preview = { Dialogs_state.heading = T.t "import/scan-title"; summary; details;
                          logo = None; change_file = None; file_graph = Some form } in
          ask_name_and_run ~restored:true ?default_value ~preview
            ~on_dismiss:(fun () ->
              clear_import_file_handles ();
              ignore (discard_file_graph_scan scan_cache))
            (fun repo ->
              with_file_graph_import repo (fun () ->
                  let options = file_graph_options form in
                  (* The scan caches converted transactions, not just file metadata. *)
                  if options = scanned_options then
                    run_file_graph_import ?scan_cache ~options repo config entries
                  else
                    let* _ = discard_file_graph_scan scan_cache in
                    run_file_graph_import ~options repo config entries))
        end else begin
          clear_import_file_handles ();
          ignore (discard_file_graph_scan scan_cache)
        end;
        Js.Promise.resolve ())
       |> Js.Promise.catch (fun error ->
           clear_import_file_handles ();
           Ui_services.log_error ("Directory preview failed", error);
           if stop_scanning () then
             Toast.error
               (match !config_error with
                | `Invalid -> T.t "import/invalid-edn-file"
                | `Duplicate -> T.t "import/duplicate-config"
                | `None -> T.t "import/scan-failed");
           Js.Promise.resolve ()))
  end

let pick_existing_graph ~directory =
  let accept = if directory then ".sqlite" else ".sqlite,.zip" in
  Ui_services.files_pick_files ~accept ~directory (function
    | files when directory ->
        (match List.find_opt (fun (file : Ui_services.file) ->
            file.file_relative_path = Some "db.sqlite") files with
         | None -> Toast.error (T.t "graph.add-existing/missing-db-error")
         | Some database ->
             let default_value = Option.bind database.file_parent_name suggested_graph_name in
             restore_sqlite ?default_value database files)
    | (file : Ui_services.file) :: assets ->
        let stem = Filename.remove_extension file.file_name in
        (match String.lowercase_ascii (Filename.extension file.file_name) with
        | ".sqlite" ->
            let default_value = match file.file_parent_name with
              | Some dir -> suggested_graph_name dir
              | None -> suggested_file_name stem
            in
            restore_sqlite ?default_value file assets
        | ".zip" ->
            ask_name_and_run ?default_value:(suggested_file_name stem)
              (fun repo -> import_sqlite_zip repo file)
        | _ -> Toast.error (T.t "graph.add-existing/unsupported-error"))
    | [] -> ())

let existing_graph_body () =
  let source ~key ~directory label =
    Ui_components.button ~key ~variant:`outline ~text:(T.t label)
      ~on_press:(fun _ ->
        Dialogs_state.close_named "add-existing-graph";
        pick_existing_graph ~directory) []
  in
  column ~gap:12
    [ source ~key:"add-existing-folder" ~directory:true "graph.add-existing/folder-action"
    ; source ~key:"add-existing-file" ~directory:false "graph.add-existing/file-action"
    ]

let import_debug_transit repo (file : Ui_services.file) =
  let* raw = promise_of (file.Ui_services.file_text ()) in
  import_graph repo [ Wire.kw "debug-transit-raw", Wire.String raw ]

let import_notion repo (file : Ui_services.file) =
  with_file_graph_import repo (fun () ->
      let read archive entry =
        if Hashtbl.mem import_cancellations repo then Js.Promise.reject (Failure "Import cancelled")
        else zip_entry_data archive entry
      in
      let* entries =
        (let* payload = promise_of (file.file_binary ()) in
         let* files = Notion_import.files ~read payload in
         Js.Promise.resolve (Some files))
        |> Js.Promise.catch (fun error ->
             if not (Hashtbl.mem import_cancellations repo) then begin
               Ui_services.log_error ("Invalid Notion export", error);
               Toast.error (T.t "import/invalid-notion")
             end;
             Js.Promise.resolve None)
      in
      match entries with
      | None -> Js.Promise.resolve false
      | Some files -> run_file_graph_import ~options:(Wire.Map []) repo Wire.Nil files)

let import_roam repo (file : Ui_services.file) =
  let* text = promise_of (file.file_text ()) in
  (* The EDN importer reconciles built-in pages by title. Resolve their
     stable identifiers before embedding links in imported block text. *)
  let* rows = Runtime.invoke2 "thread-api/q" (Wire.String (Option.get (Runtime.model ()).repo))
      (Wire.Array [Wire.String "[:find ?title ?uuid :where [?b :logseq.property/built-in? true] [?b :block/title ?title] [?b :block/uuid ?uuid]]"]) in
  Outliner_ops.check_loader_result rows;
  let builtins = List.map (fun row ->
      match Wire.elems row with
      | [Wire.String title; Wire.Uuid uuid] -> title, uuid
      | _ -> invalid_arg "Invalid built-in page") (Wire.elems rows) in
  match Roam_import.parse ~builtins text with
  | data -> import_edn_graph repo data
  | exception (Invalid_argument _ | Failure _) ->
      Toast.error (T.t "import/invalid-roam");
      Js.Promise.resolve false

let import_workflowy repo (file : Ui_services.file) =
  let* text = promise_of (file.file_text ()) in
  match Workflowy_opml.parse ~filename:file.file_name text with
  | data -> import_edn_graph repo data
  | exception (Invalid_argument _ | Failure _) ->
      Toast.error (T.t "import/invalid-workflowy");
      Js.Promise.resolve false

type source_symbol = Logo of string | Glyph of string

type import_source =
  { id : string
  ; symbol : source_symbol
  ; label : string
  ; desc : string
  ; accept : string
  ; directory : bool }

let groups () =
  let logo path = Logo (Ui_services.env_resource_url path) in
  let choice ?(directory=false) id symbol label desc accept =
    { id; symbol; label; desc = T.t desc; accept; directory } in
  [ (T.t "import/notes-and-apps",
     [ choice ~directory:true "import-file-graph" (Glyph "folder") (T.t "import/file-to-db-title")
         "import/file-to-db-desc" ".edn,.json,.md,.org,.png,.jpg,.jpeg,.zip"
     ; choice "import-notion" (logo "img/import/notion.png") "Notion"
         "import/notion-desc" ".zip"
     ; choice "import-roam" (logo "img/import/roam.png") "Roam Research"
         "import/roam-desc" ".json"
     ; choice "import-workflowy" (logo "img/import/workflowy.png") "Workflowy"
         "import/workflowy-desc" ".opml,.xml" ])
  ; (T.t "import/logseq-files",
     [ choice "import-sqlite-zip" (logo "img/logo.png") (T.t "import/sqlite-and-assets-title")
         "import/sqlite-and-assets-desc" ".zip"
     ; choice "import-sqlite-db" (Glyph "database") "SQLite"
         "import/sqlite-desc" ".sqlite,.sqlite3,.db"
     ; choice "import-db-edn" (Glyph "braces") "EDN"
         "import/db-edn-desc" ".edn"
     ; choice "import-debug-transit" (Glyph "bug") "Transit"
         "import/debug-transit-desc" ".transit,.json" ]) ]

let run_files kind files =
  let rec import_file ?(restored=false) ?custom_name (file : Ui_services.file) run =
    if !directory_scan = `Scanning then directory_scan := `Superseded;
    let source = List.find (fun source -> source.id = kind) (List.concat_map snd (groups ())) in
    let suggested = suggested_file_name (Filename.remove_extension file.file_name) in
    let default_value = match custom_name with Some _ -> custom_name | None -> suggested in
    let change_file name =
      let current = (Dialogs_state.value ()).prompt in
      Ui_services.files_pick_files ~accept:source.accept ~directory:false (function
        | next :: _ when (Dialogs_state.value ()).prompt == current ->
            let custom_name =
              if Option.is_none custom_name && name = Option.value suggested ~default:""
              then None else Some name
            in
            import_file ~restored ?custom_name next run
        | _ -> ())
    in
    let preview =
      { Dialogs_state.heading = T.t1 "import/from-source" source.label
      ; logo = (match source.symbol with Logo url -> Some url | Glyph _ -> None)
      ; summary = file.file_name; details = ""; change_file = Some change_file; file_graph = None }
    in
    ask_name_and_run ~restored ?default_value ~preview (fun repo -> run repo file)
  in
  match kind, files with
  | "import-file-graph", [] -> Toast.warning (T.t "import/empty-directory")
  | "import-file-graph", first :: _ -> preview_file_graph first files
  | "import-sqlite-zip", file :: _ -> import_file file import_sqlite_zip
  | "import-notion", file :: _ -> import_file ~restored:true file import_notion
  | "import-roam", file :: _ -> import_file file import_roam
  | "import-workflowy", file :: _ -> import_file file import_workflowy
  | "import-sqlite-db", file :: _ -> import_file file import_sqlite_db
  | "import-db-edn", file :: _ -> import_file file import_edn
  | "import-debug-transit", file :: _ -> import_file file import_debug_transit
  | _, [] -> ()
  | _ -> invalid_arg ("Unknown import source: " ^ kind)

let ink = "var(--lx-gray-12, var(--ls-secondary-text-color))"
let muted = "var(--lx-gray-11, var(--ls-primary-text-color))"

let source_button active pick_source (source : import_source) =
  let symbol =
    match source.symbol with
    | Logo url -> image ~url ~alt:"" ~width:30 ~height:30 ~corner_radius:7 []
    | Glyph name ->
        row ~width:30 ~height:30 ~main:`center ~cross:`center
          [icon ~name:(Icons.name_ref name) ~point_size:21 ~foreground:muted []]
  in
  Ui_components.with_props
    [Ui_components.Prop.height_auto; Ui_components.Prop.white_space `normal]
    (Ui_components.button ~key:source.id ~accessibility_identifier:source.id
       ~label:source.label ~text:"" ~variant:`ghost ~text_alignment:`start
       ~disabled:(reactive Option.is_some active)
       ~on_press:(fun () -> pick_source source)
       ~main:`start ~cross:`center ~gap:12 ~min_width:0 ~padding_horizontal:10
       ~padding_vertical:6 ~corner_radius:8
       [ symbol
       ; column ~min_width:0 ~grow:1. ~gap:1
           [ text ~as_:`Strong ~value:source.label ~font_weight:500
               ~font_size:"14px" ~line_height:"20px" ~foreground:ink
               ~white_space:`normal ~min_width:0 []
           ; text ~as_:`Small ~value:source.desc ~font_size:"13px" ~font_weight:400
               ~line_height:"18px" ~min_width:0 ~white_space:`normal ~foreground:muted [] ]
       ; icon ~name:(`app "chevron-right") ~point_size:16 ~foreground:muted [] ])

let source_group active pick_source (title, sources) =
  column ~gap:7 ~min_width:0
    [ heading ~level:`h2 ~as_:`H2 ~font_size:"13px" ~line_height:"18px"
        ~font_weight:500 ~foreground:muted ~margin:0 ~value:title []
    ; column ~min_width:0 ~padding:4 ~corner_radius:12 ~border_width:1
        ~border_color:"var(--lx-gray-06, var(--ls-border-color))"
        (List.map (source_button active pick_source) sources) ]

let progress ctx state =
  let active = Signal.value state in
  if_ ~test:(reactive Option.is_some active)
    (row ~key:"import-active" ~accessibility_identifier:"import-active"
       ~cross:`center ~gap:10 ~padding:12 ~corner_radius:8
       ~background:"var(--lx-gray-03, hsl(var(--muted)))"
       [ icon ~name:(`app "folder") ~point_size:18 ~foreground:muted []
       ; text ~min_width:0 ~grow:1. ~font_size:"14px" ~foreground:ink
           ~value:(reactive (function
             | Some activity ->
                 let key = if activity.cancel_requested then "import/cancelling" else "import/running" in
                 T.t1 key (Graphs_ops.short_name activity.active_repo)
             | None -> "") active) []
       ; Ui_components.button ~key:"import-cancel" ~variant:`outline ~size:`sm
           ~text:(T.t "ui/cancel")
           ~disabled:(reactive (Option.exists (fun a -> a.cancel_requested)) active)
           ~on_press:(fun () -> Option.iter (fun a -> cancel_file_graph_import ctx a.active_repo)
             (Signal.get_state state)) [] ])

let article ctx =
  let state = active_import_st ctx in
  let picker_generation = ref 0 in
  let pick_source source =
    incr picker_generation;
    let request = !picker_generation in
    let prompt = (Dialogs_state.value ()).prompt in
    Ui_services.files_pick_files ~accept:source.accept ~directory:source.directory
      (fun files ->
        if Ui_effect.alive ctx.Lui_ui.ui_scope && request = !picker_generation
           && (Dialogs_state.value ()).prompt == prompt then
          run_files source.id files)
  in
  column ~key:"import" ~accessibility_identifier:"import-options" ~min_width:0 ~gap:18
    [ column ~gap:5 ~min_width:0
        [ heading ~level:`h1 ~as_:`H1 ~font_size:"26px" ~line_height:"34px"
            ~font_weight:600 ~margin:0 ~foreground:ink ~value:(T.t "import/notes") []
        ; text ~font_size:"14px" ~line_height:"21px" ~foreground:muted
            ~white_space:`normal ~value:(T.t "import/destination") [] ]
    ; progress ctx state
    ; column ~accessibility_identifier:"import-choices" ~gap:18 ~min_width:0
        (List.map (source_group (Signal.value state) pick_source) (groups ())) ]

let view () : t =
  Lui_elements.scoped (fun ctx ->
    row ~key:"importer" ~accessibility_identifier:"importer" ~main:`center ~min_width:0
      ~padding_horizontal:20 ~padding_vertical:16
      [column ~max_width:600 ~min_width:0 ~grow:1. [article ctx]])

let body (_ms : Model.t Signal.signal) : t = Lui_elements.scoped article

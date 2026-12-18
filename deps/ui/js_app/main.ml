(* Logseq web UI entry — LUI web backend + db-worker boot. *)

module W = Webapi.Dom

open Promise_ext

(* forward uncaught errors/rejections to console.error so the e2e console
   dumps see them (Playwright's console event misses pageerror) *)
external add_window_listener : string -> (Js.Json.t -> unit) -> unit =
  "addEventListener"
  [@@mel.scope "window"]

external rejection_reason : Js.Json.t -> Js.Json.t = "reason" [@@mel.get]

external error_error : Js.Json.t -> Js.Json.t Js.Nullable.t = "error"
  [@@mel.get]

external error_message : Js.Json.t -> string = "message" [@@mel.get]
external error_filename : Js.Json.t -> string = "filename" [@@mel.get]
external error_lineno : Js.Json.t -> int = "lineno" [@@mel.get]
external error_colno : Js.Json.t -> int = "colno" [@@mel.get]

external set_interval : (unit -> unit) -> int -> unit = "setInterval"
  [@@mel.scope "window"]

let describe_json (v : Js.Json.t) =
  match Js.Json.decodeString v with
  | Some s -> s
  | None -> (
      match Js.Json.decodeObject v with
      | Some o -> (
          match Js.Dict.get o "stack", Js.Dict.get o "message" with
          | Some m, _ | None, Some m -> (
              match Js.Json.decodeString m with
              | Some s -> s
              | None -> Js.Json.stringify v)
          | None, None -> Js.Json.stringify v)
      | None -> Js.Json.stringify v)
;;

let install_error_reporting () =
  add_window_listener "error" (fun ev ->
      (* ErrorEvent.error is null for cross-origin scripts and
         ResizeObserver loop notices; the message and location remain *)
      let detail =
        match Js.Nullable.toOption (error_error ev) with
        | Some error -> describe_json error
        | None ->
            Printf.sprintf "%s @ %s:%d:%d" (error_message ev)
              (error_filename ev) (error_lineno ev) (error_colno ev)
      in
      Platform.console_error ("UNCAUGHT " ^ detail));
  add_window_listener "unhandledrejection" (fun ev ->
      Platform.console_error
        ("UNHANDLED-REJECTION " ^ describe_json (rejection_reason ev)))
;;

let unescape_published s =
  List.fold_left (fun s (from, into) -> Str_util.replace_all s ~pat:from ~rep:into) s
    [ "logseq____&amp;", "&"; "logseq____&lt;", "<"; "logseq____&gt;", ">"
    ; "logseq____&quot;", "\""; "logseq____&apos;", "\'" ]

let install_pdf_shortcuts () =
  let keys = Keymap_data.chord () in
  Ui_services.dom_on_document_event "keydown" (fun ev ->
    let input = Option.fold ~none:false ~some:(fun target ->
        target.Ui_services.closest "input, textarea, select, [contenteditable]" <> None)
        ev.Ui_services.target in
    match !Pdf_state.active_viewer with
    | None -> Keymap_data.reset_chord keys
    | Some _ when input || Editor_state.editing () <> None -> Keymap_data.reset_chord keys
    | Some viewer ->
        let command = Keymap_data.match_event keys
          ~ids:["pdf/previous-page"; "pdf/next-page"; "pdf/close"; "pdf/find"] ev in
        let consume () = ev.Ui_services.prevent_default (); ev.Ui_services.stop_immediate () in
        match command with
        | Keymap_data.No_match -> ()
        | Keymap_data.Prefix -> consume ()
        | Keymap_data.Command id ->
            consume ();
            match id with
            | "pdf/previous-page" -> Pdf_utils.previous_page viewer
            | "pdf/next-page" -> Pdf_utils.next_page viewer
            | "pdf/close" -> Pdf_state.set_current None
            | "pdf/find" -> Option.iter Pdf_toolbar.toggle_finder !Pdf_toolbar.cur
            | _ -> assert false)

let install_sidebar_cursor () =
  let set held = Web_dom.body_set_data "sidebar-shift" (string_of_bool held) in
  let update ev =
    if Web_dom.ev_key ev = "Shift" then set (Web_dom.ev_shift ev)
  in
  Web_dom.el_listen Web_dom.document_el "keydown" update true;
  Web_dom.el_listen Web_dom.document_el "keyup" update true;
  add_window_listener "blur" (fun _ -> set false)

let main root =
  Platform_web.install ~request_flush:Runtime.flush ~dom:Ui_dom_web.ops ~timers:Ui_dom_web.timers ~files:Ui_dom_web.files;
  Keyboard_capture.install ();
  install_sidebar_cursor ();
  install_error_reporting ();
  let registry = Lui_extension.registry () in
  Logseq_emoji.register registry;
  Logseq_katex.register registry;
  Logseq_el.register registry;
  Logseq_editor.register registry;
  Logseq_codemirror.register registry;
  Logseq_virt.register registry;
  let renderer =
    Lui_web.create_with_extensions
      ~resolve_app_icon:(let resolve = Icons.resolve_app_icon ~ext:(Icons_ext.resolver ()) () in
        fun name -> Option.map Icons_ext.web_asset (resolve name))
      root Lui_protocol.String_map.empty registry
      (Lui_protocol.String_map.fold Lui_protocol.String_map.add
         Logseq_el.web_adapters
         (Lui_protocol.String_map.add Logseq_editor.identifier
            Logseq_editor.adapter Web_ext_adapters.adapters
          |> Lui_protocol.String_map.add Logseq_virt.identifier
               Logseq_virt.adapter))
  in
  let base_backend = Lui_web.backend renderer in
  (* per-stage timings for one dispatch/flush cycle land in __uiPerf *)
  let backend =
    { Lui_protocol.backend_profile = base_backend.backend_profile
    ; apply_batch =
        (fun batch ->
          let focused =
            if Editor_state.ready () then
              match Editor_state.editing () with
              | Some e when Editor_sink.is_focused e.Editor_state.uuid ->
                  Some e.Editor_state.uuid
              | _ -> None
            else None
          in
          let r, ms =
            Interaction_perf.time (fun () -> base_backend.apply_batch batch)
          in
          Interaction_perf.note_apply ms
            (List.length batch.Lui_protocol.ops);
          (* DOM reparenting can blur the active textarea. Preserve focus
             across this patch only when the editor owned it beforehand. *)
          let focus_lost = match Web_dom.active_element () with
            | None -> true
            | Some el -> el == Web_dom.document_body
          in
          (match focused with
           | Some uuid when focus_lost && Editor_state.editing_uuid () = Some uuid
               && Editor_sink.can_focus uuid && not (Editor_sink.is_focused uuid) ->
               Editor_sink.focus_input uuid
           | _ -> ());
          r)
    }
  in
  let app =
    Lui_app.create_with_extensions backend registry
      Model.initial Update.apply View.view
  in
  (* Event callbacks run during signal stabilization. Measure only after
     the host has applied the content patch, then paint the overlay in
     the same task so input never waits for a timer or a second frame. *)
  let flush () =
    let flushed = Platform.perf_time "editor-content" (fun () -> Lui_app.flush app) in
    let premeasured = !Editor_state.premeasured_model in
    Editor_state.premeasured_model := None;
    (match Editor_state.editing () with
     | Some e ->
         if not (match premeasured with Some model -> model == e.Editor_state.model | None -> false) then begin
           ignore (Platform.perf_time "editor-measure" (fun () ->
             Editor_actions.refresh_overlay e.Editor_state.uuid));
           ignore (Platform.perf_time "editor-overlay" (fun () -> Lui_app.flush app))
         end;
         (match !Editor_state.active_frame with
          | Some frame ->
              (match (Signal.get_state frame).Edit_input.caret with
               | Some rect -> Logseq_editor.position_input e.Editor_state.uuid rect
               | None -> ())
          | None -> ())
     | None -> ());
    flushed
  in
  let finish_sample () = Interaction_perf.finish () in
  Runtime.read_model := (fun () -> Lui_app.model app);
  Runtime.app_send :=
    (fun action ->
      Interaction_perf.begin_op ("send:" ^ Action.tag action);
      let changed, sms =
        Interaction_perf.time (fun () -> Lui_app.send app action)
      in
      Interaction_perf.note_send sms;
      Sdk_config.sync_markdown_mirror action;
      if not (Runtime.flush_is_deferred ()) then begin
        let _, fms =
          Interaction_perf.time (fun () ->
              Platform.perf_time "flush" (fun () ->
                  ignore (flush ())))
        in
        Interaction_perf.note_flush fms
          (Lui_runtime.diagnostics (Lui_app.runtime app));
        let _, vms =
          Interaction_perf.time (fun () -> Logseq_virt.sync ())
        in
        Interaction_perf.note_virt vms
      end;
      finish_sample ();
      changed);
  Runtime.app_flush :=
    (fun () ->
      Interaction_perf.begin_op "flush";
      let _, fms =
        Interaction_perf.time (fun () ->
            Platform.perf_time "flush" (fun () ->
                ignore (flush ())))
      in
      Interaction_perf.note_flush fms
        (Lui_runtime.diagnostics (Lui_app.runtime app));
      let _, vms =
        Interaction_perf.time (fun () -> Logseq_virt.sync ())
      in
      Interaction_perf.note_virt vms;
      let _, foms =
        Interaction_perf.time (fun () ->
            (* one focus pass per flush — a pending arm (or keys queued
               during the remount window) progresses as the DOM
               re-patches *)
            Editor_actions.focus_pending ())
      in
      Interaction_perf.note_focus foms;
      finish_sample ());
  Runtime.schedule_flush := (fun cb -> Web_dom.set_timeout cb 0);
  ignore
    (Lui_web.set_event_handler renderer (fun event ->
         Interaction_perf.begin_op "dom-event";
         let flushed =
           Platform.perf_time "event" (fun () ->
               let _, dms =
                 Interaction_perf.time (fun () ->
                     ignore (Lui_app.dispatch_event app event))
               in
               Interaction_perf.note_dispatch dms;
               let flushed, fms =
                 Interaction_perf.time (fun () -> flush ())
               in
               Interaction_perf.note_flush fms
                 (Lui_runtime.diagnostics (Lui_app.runtime app));
               let _, vms =
                 Interaction_perf.time (fun () -> Logseq_virt.sync ())
               in
               Interaction_perf.note_virt vms;
               flushed)
         in
         finish_sample ();
         flushed));
  ignore (Lui_app.start app);
  ignore (flush ());
  Lui_web.mount renderer (Lui_app.root_node app) root;
  Logseq_virt.sync ();
  if Daemon_client.is_electron () then
    Exporter.save_publishing := (fun repo html assets ->
      let* runtime = Daemon_client.ipc
        [ Wire.String "db-worker-runtime"; Wire.String repo; Wire.Map [] ] in
      let graph_dir = match Wire.map_get_string runtime "root-dir" with
        | Some dir -> dir
        | None -> failwith "Publishing graph directory missing" in
      let apis = Daemon_client.getf Daemon_client.window_ "apis" in
      let* _ = Daemon_client.meth_promise apis "exportPublishAssets"
        [| Js.Json.string html; Js.Json.string graph_dir
         ; Js.Json.array (Array.of_list (List.map Js.Json.string assets))
         ; Js.Json.null |] in
      Js.Promise.resolve ());
  Sdk_api.install ();
  if Daemon_client.is_electron () then
    Daemon_client.install_api_listener
      (Daemon_client.getf Daemon_client.window_ "apis") Sdk_api.api_methods;
  Webview_host.install ();
  Webview_builtins.register ();
  Properties_view.install ();
  Editor_commands.install ();
  Editor_keys.install_once ();
  (* OS file drops produce raw DataTransfer File objects that
     Asset_dom.upload_files consumes — web-only (native drops arrive
     through platform_event "file-drop" -> Asset_dom.upload_paths).
     Resolve .ls-block under the pointer like cljs block-drop. *)
  Web_dom.add_document_listener "drop"
    (fun ev ->
      if Ui_services.env_publishing () then ()
      else
        match Web_dom.ev_data_transfer ev with
        | Some dt -> (
            let files = Web_dom.cd_files dt in
            match Array.length files with
            | 0 -> ()
            | _ ->
                Web_dom.ev_prevent_default ev;
                let drop_target =
                  match
                    Web_dom.element_at (Web_dom.ev_client_x ev)
                      (Web_dom.ev_client_y ev)
                  with
                  | Some el ->
                      Option.bind
                        (Web_dom.el_closest el ".ls-block[data-blockid]")
                        (fun b -> Web_dom.el_get_attr b "data-blockid")
                  | None -> None
                in
                Asset_dom.upload_files ?drop_target files)
        | None -> ())
    true;
  (* views mount declaratively at their host sites — no
     Views_mount observer *)
  Router.init ();
  if not (Platform.publishing ()) then Rtc_flows.init ();
  Boot.published_boot := (fun () ->
    let state = Edn.parse (Option.get Platform.published_state) in
    let repo = Option.get (Wire.map_get_string state "git/current-repo") in
    let config = match Wire.get state "config" with
      | Some (Wire.Map entries) -> List.assoc (Wire.String repo) entries
      | _ -> failwith "Published graph config missing" in
    let* () = Worker_client.memory_open repo
      (unescape_published (Option.get Platform.published_db)) in
    Sdk_config.published_config := Some config;
    Option.iter Settings_view.apply_theme_dom (Wire.map_get_string state "ui/theme");
    (match Wire.get state "ui/radix-color" with
     | Some (Wire.Keyword color) | Some (Wire.String color) ->
         Ui_services.doc_set_data "color" color
     | _ -> ());
    Runtime.send (Action.Repos_loaded [repo]);
    Runtime.send (Action.Boot_graph_ready (repo,config));
    Router.resolve ();
    Js.Promise.resolve ());
  install_pdf_shortcuts ();
  ignore (Boot.run ())

(* gate first render on the active locale: non-English dicts arrive as
   lazy chunks (en is embedded, resolves immediately) *)
let () =
  Printexc.record_backtrace true;
  match W.Document.getElementById "root" W.document with
  | None -> ()
  | Some root ->
      ignore
        ((let* () = I18n.init () in
          (try main root
           with
           | Js.Exn.Error e ->
               W.Element.setTextContent root
                 (Option.value (Js.Exn.message e) ~default:"?" ^ "\n"
                 ^ Option.value (Js.Exn.stack e) ~default:"")
           | error ->
               W.Element.setTextContent root
                 (Printexc.to_string error ^ "\n"
                 ^ Printexc.get_backtrace ()));
          Js.Promise.resolve ()))

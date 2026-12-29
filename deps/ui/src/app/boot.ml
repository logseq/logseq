(* Boot sequence — handler/start! equivalent:
   spawn worker -> init -> list-db -> open or create Demo graph ->
   ensure today journal -> load route page -> mark ready. *)

open Promise_ext
let demo_graph = "Demo"

(* e2e contract: html lang reflects preferred-language storage key.
   Theme/accent/font/wide-mode mirror cljs theme.cljs container effects;
   storage keys use cljs `(name key)` semantics (namespace stripped). *)
let apply_storage_env () =
  Keymap_data.reload_shortcuts ();
  let lang = Ui_services.doc_preferred_lang () in
  Ui_services.doc_set_lang lang;
  let theme =
    match Ui_services.theme_mode () with
    | "system" -> if Ui_services.theme_prefers_dark () then "dark" else "light"
    | mode -> mode
  in
  Settings_view.apply_theme_dom theme;
  Ui_services.doc_set_data "color" (Settings_state.current_accent ());
  if Option.is_some (Ui_services.storage_get "editor-font") then begin
    let font = Settings_state.current_editor_font () in
    Ui_services.doc_set_data "font" font.ftype;
    Ui_services.doc_set_data "font-global" (string_of_bool font.fglobal)
  end;
  Settings_state.apply_wide_mode (Settings_state.storage_bool "wide-mode" ~default:false)

(* Pick the graph requested by a new native window or a graph-id deep link.
   Then try the last graph in this tab, then the first existing graph. *)
let pick_graph repos =
  let tab_target =
    match Ui_services.session_get "ls-tab-repo" with
    | Some repo when repo <> "" && List.mem repo repos -> Some repo
    | _ -> (
        match Ui_services.session_get "ls-tab-graph-id" with
        | Some gid when gid <> "" -> Graphs_meta.repo_of_uuid gid
        | _ -> None)
  in
  let url_target =
    let window_repo =
      if Ui_services.env_native_drag () then
        Ui_services.nav_hash_query_param "graph-repo"
      else None
    in
    match window_repo with
    | Some repo when List.mem repo repos -> Some repo
    | _ ->
        (* A restored SQLite snapshot and its source share a graph UUID.
           Keep the tab's selected copy when it matches the deep link. *)
        (match Ui_services.nav_hash_query_param "graph-id" with
         | Some uuid -> (
             match tab_target with
             | Some repo when Graphs_meta.uuid_of repo = Some uuid -> Some repo
             | _ -> Graphs_meta.repo_of_uuid uuid)
         | None ->
             Option.bind (Ui_services.nav_hash_query_param "graph") (fun identifier ->
               let db_prefix = "logseq_db_" in
               let trim_lower s = Js.String.toLowerCase (String.trim s) in
               let rec strip_prefix s =
                 if String.length s >= String.length db_prefix && String.sub s 0 (String.length db_prefix) = db_prefix then
                   strip_prefix (String.trim (String.sub s (String.length db_prefix) (String.length s - String.length db_prefix)))
                 else s
               in
               let canonical = trim_lower (db_prefix ^ strip_prefix (String.trim identifier)) in
               List.find_opt (fun repo -> trim_lower repo = canonical) repos))
  in
  let persisted_target =
    match Ui_services.storage_get "ls-last-repo" with
    | Some repo when repo <> "" && List.mem repo repos -> Some repo
    | _ -> None
  in
  match url_target, tab_target, persisted_target with
  | Some repo, _, _ when List.mem repo repos -> Js.Promise.resolve repo
  | _, Some repo, _ when List.mem repo repos -> Js.Promise.resolve repo
  | _, _, Some repo -> Js.Promise.resolve repo
  | _ -> (
      match repos with
      | first :: _ -> Js.Promise.resolve first
      | [] -> Graph.create_graph demo_graph)

let ensure_today_journal repo =
  let day = Dates.today_journal_day () in
  let* page =
    Runtime.invoke2 "thread-api/get-journal-page-by-day" (Wire.String repo)
      (Wire.Int day)
  in
  match page with
  | Wire.Map _ -> Js.Promise.resolve ()
  | _ ->
      let* _ = Graph.create_today_journal repo in
      Js.Promise.resolve ()

let published_boot : (unit -> unit Js.Promise.t) ref =
  ref (fun () -> failwith "Publishing boot is not installed")

let boot_mark = Graph.boot_mark

let capture_preference = "ls-quick-capture-repo"

let load_capture repo =
  let* opened = Editor_actions.load_quick_add repo in
  if opened then begin
    if Ui_services.storage_get capture_preference <> Some repo then
      Ui_services.storage_set capture_preference repo;
    Js.Promise.resolve ()
  end
  else Js.Promise.reject (Failure "Quick add page is unavailable")

(* Keep the panel mounted, but prevent edits until both the worker and
   the draft belong to the new graph. Restore the old connection on failure. *)
let switch_capture ~set_busy repo =
  let previous = Runtime.repo () in
  if repo <> previous && not !Editor_actions.quick_add_busy then begin
    let busy value =
      Editor_actions.quick_add_busy := value;
      set_busy value
    in
    busy true;
    let open_capture target =
      let* config = Graph.open_graph ~drain:false target in
      let* () = ensure_today_journal target in
      Worker_events.reset_rtc ();
      Runtime.send (Action.Boot_graph_ready (target, config));
      load_capture target
    in
    let change () =
      let* repos = Graph.list_graphs () in
      Runtime.send (Action.Repos_loaded repos);
      if not (List.mem repo repos) then begin
        Toast.error (I18n.t "graph/load-error");
        Js.Promise.resolve ()
      end else Editor_actions.after_pending_input (fun () ->
        open_capture repo
        |> Js.Promise.catch (fun error ->
          Ui_services.log_error ("Quick capture graph switch failed", error);
          Toast.error (I18n.t "graph/load-error");
          open_capture previous
          |> Js.Promise.catch (fun restore_error ->
            Ui_services.log_error ("Quick capture graph restore failed", restore_error);
            Dialogs_state.close_named "quick-add";
            Js.Promise.resolve ())))
    in
    ignore (change ()
      |> Js.Promise.then_ (fun () -> busy false; Js.Promise.resolve ())
      |> Js.Promise.catch (fun error ->
        busy false;
        Ui_services.log_error ("Quick capture draft save failed", error);
        Toast.error (I18n.t "ui/save-changes-error");
        Js.Promise.resolve ()))
  end

type window = Main | Quick_capture of string option | Settings of string

let run ?(window = Main) () =
  Editor_actions.after_pending_input (fun () ->
  let start_sync =
    if window <> Main then fun () -> ()
    else if Ui_services.env_native_block_controls () && not (Ui_services.env_publishing ())
    then Rtc_flows.defer_start () else fun () -> () in
  apply_storage_env ();
  (* pdf: Pdf_state.open_request -> mount/teardown the viewer portal *)
  Pdf.install ();
  let w = Worker_client.create () in
  Worker_client.notify_worker_failure :=
    (fun () -> Toast.error (I18n.t "storage/db-worker-crashed-error"));
  w.on_message <- Worker_events.dispatch;
  Quick_add_state.standalone := (match window with Quick_capture _ -> true | _ -> false);
  Worker_events.init ();
  Runtime.worker := Some w;
  (if Ui_services.env_publishing () then !published_boot () else
  (let* auth_restored = Platform.restore_auth () in
  (match auth_restored with
   | Ok () -> ()
   | Error () -> Toast.error (I18n.t "account/restore-error"));
  let* () = Graph.init_worker () in
  let* repos = Graph.list_graphs () in
  boot_mark "list_graphs";
  let* repo =
    Runtime.send (Action.Repos_loaded repos);
    boot_mark "repos_loaded";
    match window with
    | Main | Quick_capture None -> pick_graph repos
    | (Quick_capture (Some repo) | Settings repo) when List.mem repo repos -> Js.Promise.resolve repo
    | _ -> Js.Promise.reject (Failure "Window graph is unavailable")
  in
  boot_mark "picked";
  (* pick_graph may have just created the repo (fresh profile -> Demo);
     Repos_loaded fired before that create, so register it now — the
     header's local-graph-sync-btn checks m.repos membership *)
  if not (List.mem repo repos) then !Runtime.add_repo repo;
  boot_mark "opening";
  let* config = Graph.open_graph repo in
  boot_mark "opened";
  let* () = match window with
    | Settings _ -> Js.Promise.resolve ()
    | Main | Quick_capture _ -> Graphs_meta.touch repo; ensure_today_journal repo
  in
  boot_mark "journal";
  Editor_actions.after_pending_input (fun () ->
  Runtime.send (Action.Boot_graph_ready (repo,config));
  match window with
  | Settings _ -> Js.Promise.resolve ()
  | Quick_capture _ -> load_capture repo
  | Main ->
  (* initial route resolution (deep link or home) *)
  Router.resolve_initial ~config ~on_ready:(fun () ->
    boot_mark "initial route ready";
    start_sync ()) ();
  (* the pre-route hash stays "" until the first navigation, and
     set_location_hash refuses to push "" onto the back stack — so the
     very first in-app nav was un-undoable. Seed the home hash so the
     first nav can go back. *)
  if Ui_services.nav_hash () = "" then
    Ui_services.nav_replace_hash "#/";
  Graph.build_search_index repo;
  boot_mark "route";
  Js.Promise.resolve ()
  )))
  |> Js.Promise.catch (fun err ->
         start_sync ();
         Ui_services.log_error ("boot failed", err);
         let message = I18n.t "graph/load-error" in
         Editor_actions.after_pending_input (fun () ->
         Runtime.send (Action.Boot_failed message);
         Toast.error message;
         Js.Promise.resolve ())))

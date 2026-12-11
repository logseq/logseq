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
  let accent =
    (* cljs storage key is (name :ui/radix-color) = "radix-color" *)
    match Ui_services.storage_get "radix-color" with
    | Some v -> (
        let v = Ui_services.storage_unquote v in
        if String.length v > 0 && String.get v 0 = ':' then
          String.sub v 1 (String.length v - 1)
        else v)
    | None -> "logseq"
  in
  Ui_services.doc_set_data "color" accent;
  (match Ui_services.storage_get "editor-font" with
   | Some v -> (
       match Edn.parse (Ui_services.storage_unquote v) with
       | Wire.Map kvs ->
           let m = Wire.Map kvs in
           (match Wire.get m "type" with
            | Some (Wire.String t) -> Ui_services.doc_set_data "font" t
            | _ -> ());
           (match Wire.get m "global" with
            | Some (Wire.Bool g) ->
                Ui_services.doc_set_data "font-global"
                  (if g then "true" else "false")
            | _ -> ())
       | _ -> ())
   | None -> ());
  let wide =
    match Ui_services.storage_get "wide-mode" with
    | Some v -> Ui_services.storage_unquote v = "true" || v = "true"
    | None -> false
  in
  if wide then
    match Ui_services.dom_query "#app-container-wrapper" with
    | Some el -> el.Ui_services.add_class "ls-wide-mode"
    | None -> ()

(* Pick the graph requested by a new native window or a graph-id deep link.
   Then try the last graph in this tab, then the first existing graph. *)
let pick_graph repos =
  let url_target =
    let window_repo =
      if Ui_services.env_native_drag () then
        Ui_services.nav_hash_query_param "graph-repo"
      else None
    in
    match window_repo with
    | Some repo when List.mem repo repos -> Some repo
    | _ -> Option.bind (Ui_services.nav_hash_query_param "graph-id") Graphs_meta.repo_of_uuid
  in
  let tab_target =
    match Ui_services.session_get "ls-tab-repo" with
    | Some repo when repo <> "" && List.mem repo repos -> Some repo
    | _ -> (
        match Ui_services.session_get "ls-tab-graph-id" with
        | Some gid when gid <> "" -> Graphs_meta.repo_of_uuid gid
        | _ -> None)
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

let run ?quick_capture_repo () =
  Editor_actions.after_pending_input (fun () ->
  let start_sync =
    if quick_capture_repo <> None then fun () -> ()
    else if Ui_services.env_native_block_controls () && not (Ui_services.env_publishing ())
    then Rtc_flows.defer_start () else fun () -> () in
  apply_storage_env ();
  (* emoji-mart: registers <em-emoji> + SearchIndex *)
  Emoji_mart.install ();
  (* pdf: Pdf_state.open_request -> mount/teardown the viewer portal *)
  Pdf.install ();
  let w = Worker_client.create () in
  Worker_client.notify_worker_failure :=
    (fun () -> Toast.error (I18n.t "storage/db-worker-crashed-error"));
  w.on_message <- Worker_events.dispatch;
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
    match quick_capture_repo with
    | None -> pick_graph repos
    | Some repo when List.mem repo repos -> Js.Promise.resolve repo
    | Some _ -> Js.Promise.reject (Failure "Quick capture graph is unavailable")
  in
  boot_mark "picked";
  (* pick_graph may have just created the repo (fresh profile -> Demo);
     Repos_loaded fired before that create, so register it now — the
     header's local-graph-sync-btn checks m.repos membership *)
  if not (List.mem repo repos) then !Runtime.add_repo repo;
  boot_mark "opening";
  let* config = Graph.open_graph repo in
  boot_mark "opened";
  let* repo =
    Graphs_meta.touch repo;
    Js.Promise.resolve repo
  in
  let* () = ensure_today_journal repo in
  boot_mark "journal";
  Editor_actions.after_pending_input (fun () ->
  Runtime.send (Action.Boot_graph_ready (repo,config));
  if quick_capture_repo <> None then
    let* opened = Editor_actions.load_quick_add repo in
    if opened then Js.Promise.resolve ()
    else Js.Promise.reject (Failure "Quick add page is unavailable")
  else begin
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
  end)))
  |> Js.Promise.catch (fun err ->
         start_sync ();
         Ui_services.log_error ("boot failed", err);
         let message = I18n.t "graph/load-error" in
         Editor_actions.after_pending_input (fun () ->
         Runtime.send (Action.Boot_failed message);
         Toast.error message;
         Js.Promise.resolve ())))

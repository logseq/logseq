(* Reducer: Model.t -> Action.t -> Model.t, plus the per-action effect
   pass (Update.apply) — one dispatch path for every action, whether it
   arrives through Runtime.send or a LUI event. *)

open Model

let is_js_whitespace = function
  | 0x09 | 0x0A | 0x0B | 0x0C | 0x0D | 0x20 | 0xA0 | 0x1680
  | 0x2028 | 0x2029 | 0x202F | 0x205F | 0x3000 | 0xFEFF -> true
  | cp -> cp >= 0x2000 && cp <= 0x200A

let trim_left s =
  let n = String.length s in
  let rec first i =
    if i >= n then n
    else if is_js_whitespace (Char.code s.[i]) then first (i + 1)
    else i
  in
  let i = first 0 in
  String.sub s i (n - i)

(* cljs graph-parser.text/remove-level-spaces for markdown block titles:
   trim leading space, then remove a leading run of '-' plus at most one
   whitespace character. A horizontal-rule-like "---" title is left as is. *)
let remove_level_spaces s =
  if String.length s >= 3 && String.sub s 0 3 = "---" then s
  else
    let s = trim_left s in
    let n = String.length s in
    let rec hyphens i =
      if i < n && s.[i] = '-' then hyphens (i + 1) else i
    in
    let i = hyphens 0 in
    if i = 0 then s
    else
      let start =
        if i < n && is_js_whitespace (Char.code s.[i]) then i + 1 else i
      in
      String.sub s start (n - start)

(* cljs route.cljs format-page-route-title: block titles are plain block
   content truncated at 48 JavaScript string units. Melange strings use
   the same UTF-16 indexing as JavaScript. *)
let format_block_route_title title =
  let content = remove_level_spaces title in
  let truncated = Ui_unicode.truncate_utf16 content 48 in
  if truncated = content then content else truncated ^ "..."

let page_document_title (page : Model.page) =
  match !Subs_state.current_route with
  | Some (Model.Block_zoom _) -> format_block_route_title page.Model.page_title
  | _ -> page.Model.page_title

(* side effects of actions — run inside the dispatch (Update.apply) on
   the pre-update action, before the state transition *)
let effects (action : Action.t) : unit =
  match action with
  | Action.Boot_graph_ready (repo, _) ->
      !(Subs_state.on_navigate) ();
      Subs_state.current_repo := Some repo;
      Subs_state.current_graph_uuid := None;
      Subs_state.app_hooks.on_graph_opened repo;
      Subs_state.app_hooks.rtc_graph_ready repo;
      (* cljs theme.cljs :current-graph-changed *)
      Subs_state.app_hooks.plugin_event "current-graph-changed"
        (Json.Object [])
  | Action.Graph_closed ->
      !(Subs_state.on_navigate) ();
      Subs_state.current_repo := None;
      Subs_state.current_graph_uuid := None;
      Subs_state.current_page := None;
      Subs_state.app_hooks.plugin_event "current-graph-changed"
        (Json.Object []);
      Subs_state.current_route := None
  | Action.Boot_failed _ ->
      !(Subs_state.on_navigate) ()
  | Action.Page_loaded page ->
      Subs_state.app_hooks.nav_load_done ();
      (* a fresh full-fetch replaces the tree at an unknown rev — the
         delta basis only survives splices applied through Page_delta *)
      if not (Page_delta.is_own_commit page) then Page_delta.reset ();
      Subs_state.current_page := Some page;
      (* splice-merged loads republish the same page: push the items
         into the mounted list's signal so rows repaint even when the
         view skips a remount *)
      Subs_state.push_page_items page;
      (* cljs route.cljs update-page-title!: document.title follows the
         loaded page's title *)
      Ui_services.doc_set_title (page_document_title page);
      Subs_state.sync_hash_graph_id ();
      (match !Subs_state.after_page_load, page.Model.page_uuid with
       | Some (want, f), Some u when u = want ->
           Subs_state.after_page_load := None;
           f ()
       | _ -> ())
  | Action.Page_load_failed ->
      Subs_state.current_page := None;
      Subs_state.app_hooks.nav_load_done ();
      Subs_state.after_page_load := None
  | Action.Journals_loaded js ->
      Subs_state.app_hooks.nav_load_done ();
      (* a fresh full-fetch replaces every journal tree at an unknown
         rev — the delta basis only survives splices applied through
         Page_delta *)
      Page_delta.reset ();
      Subs_state.push_journals_items js
  | Action.Journals_spliced js ->
      Subs_state.app_hooks.nav_load_done ();
      Subs_state.push_journals_items js
  | Action.Page_route_canonicalized uuid ->
      Subs_state.current_route := Some (Model.Page uuid)
  | Action.Navigate_to r ->
      Page_delta.reset ();
      Subs_state.clear_page_items ();
      Subs_state.clear_journal_items ();
      !(Subs_state.on_navigate) ();
      Subs_state.current_page := None;
      Subs_state.current_route := Some r;
      (* in-graph routes always carry ?graph-id — navigation call sites
         write raw hashes, so re-append it here after the hash settles *)
      (match r with
       | Model.All_graphs | Model.Import | Model.Bug_report | Model.Bug_report_clipboard | Model.Not_found _ -> ()
       | _ -> Subs_state.sync_hash_graph_id ());
      (* cljs route.cljs static-title for non-page routes (page routes
         get their title when Page_loaded lands) *)
      (match r with
       | Model.Home -> Ui_services.doc_set_title "Logseq"
       | Model.Journals ->
           Ui_services.doc_set_title ((!Subs_state.i18n) "nav/all-journals")
       | Model.All_pages ->
           Ui_services.doc_set_title ((!Subs_state.i18n) "nav.all-pages/title")
       | Model.All_graphs ->
           Ui_services.doc_set_title ((!Subs_state.i18n) "mobile.tab/graphs")
       | Model.Settings ->
           Ui_services.doc_set_title ((!Subs_state.i18n) "nav/settings")
       | Model.Plugins ->
           Ui_services.doc_set_title ((!Subs_state.i18n) "nav/plugins")
       | Model.Login ->
           Ui_services.doc_set_title ((!Subs_state.i18n) "account/sign-in")
       | Model.Import ->
           Ui_services.doc_set_title ((!Subs_state.i18n) "import/title")
       | Model.Bug_report -> Ui_services.doc_set_title ((!Subs_state.i18n) "bug-report/title")
       | Model.Bug_report_clipboard -> Ui_services.doc_set_title ((!Subs_state.i18n) "bug-report.inspector/title")
       | Model.Plugin_page id -> Ui_services.doc_set_title ("Logseq — " ^ id)
       | Model.Library | Model.Not_found _
       | Model.File _ ->
           Ui_services.doc_set_title "Logseq"
       | Model.Page _ | Model.Page_block _ | Model.Block_zoom _ -> ())
  | _ -> ()

let next_context_revision (model : t) =
  if model.context_revision = max_int then
    invalid_arg "Model.context_revision exhausted";
  model.context_revision + 1

let update (model : t) (action : Action.t) : t =
  match action with
  | Action.Boot_graph_ready (repo, config) ->
      (* rtc broadcast state belongs to the previous graph's conn; clear it
         so the header indicator only shows the new graph once its conn
         reports — a stale "on.idle" would let e2e switch-graph proceed
         while the navigation is still in flight *)
      { model with phase = Ready; repo = Some repo; graph_config=config; rtc = None
      ; journals_status = Journal_pending
      ; context_revision = next_context_revision model }
  | Boot_failed message ->
      { model with phase = Failed message
      ; journals_status = Journal_pending
      ; context_revision = next_context_revision model }
  | Graph_config_loaded (repo, config) ->
      if model.repo=Some repo then {model with graph_config=config} else model
  | Graph_closed ->
      { model with repo = None; graph_config=Wire.Map []; rtc = None
      ; journals_status = Journal_pending
      ; context_revision = next_context_revision model }
  | Repos_loaded repos -> { model with repos }
  | Page_loaded page ->
      Subs_state.last_route_page := Some page;
      { model with
        route_page = Some page
      ; page_missing = false
      ; context_revision = next_context_revision model
      ; data_gen =
          (if
             (* spliced block trees reach the mounted flat row stream
                through the model signal — skipping the gen bump keeps
                the whole .ls-page subtree (and the virtual window)
                from remounting per editing op. Only safe when nothing
                but the block tree changed *)
             match model.route_page with
             | Some p
               when { p with Model.page_blocks = [] }
                    = { page with page_blocks = [] }
                    && Subs_state.has_page_items ~scope:"main"
                         ~puuid:page.Model.page_uuid -> true
             | _ -> false
           then model.data_gen
           else model.data_gen + 1)
      }
  | Page_load_failed ->
      { model with
        route_page = None
      ; page_missing = true
      ; data_gen = model.data_gen + 1
      ; journals_status =
          (match model.route with
           | Home | Journals -> Journal_failed
           | _ -> model.journals_status)
      ; context_revision = next_context_revision model
      }
  | Journals_loaded js ->
      (* the journals view is signal-driven end to end (keyed items,
         keyed blocks, dyn'd refs) — a publish never needs a data_gen
         bump; the collections repaint or reconcile themselves *)
      { model with journals = js; journals_status = Journal_loaded
      ; context_revision = next_context_revision model }
  | Journals_spliced js ->
      { model with journals = js
      ; context_revision = next_context_revision model }
  | Ref_count_loaded n ->
      { model with
        page_ref_count = n
      ; data_gen =
          (if n = model.page_ref_count then model.data_gen
           else model.data_gen + 1)
      }
  | Unlinked_exists b ->
      { model with
        unlinked_exists = b
      ; data_gen =
          (if b = model.unlinked_exists then model.data_gen
           else model.data_gen + 1)
      }
  | Page_route_canonicalized uuid -> { model with route = Model.Page uuid }
  | Navigate_to route ->
      { model with
        route
      ; journals_status = Journal_pending
      ; context_revision = next_context_revision model
      ; route_page = None
      ; page_missing = false
      ; page_ref_count = 0
      ; unlinked_exists = false
      ; editing_title = false
      ; page_menu = None
      ; appearance = false
      ; unlinked_open = false
      ; unlinked_blocks = []
      ; data_gen = model.data_gen + 1
      }
  | Title_edit_start -> { model with editing_title = true; title_edit_click = None }
  | Title_edit_start_at point -> { model with editing_title = true; title_edit_click = Some point }
  | Title_edit_done -> { model with editing_title = false; title_edit_click = None }
  | Page_menu_set pos ->
      { model with page_menu = pos;
        appearance = model.appearance && Option.is_none pos }
  | Appearance_set open_ ->
      { model with appearance = open_;
        page_menu = if open_ then None else model.page_menu }
  | Dismiss_all ->
      { model with page_menu = None; appearance = false }
  | Toggle_left_sidebar ->
      (* cljs set-left-sidebar-open! persists to storage *)
      let open_ = not model.left_sidebar_open in
      Ui_services.storage_set "ls-left-sidebar-open?"
        (if open_ then "true" else "false");
      Subs_state.app_hooks.plugin_event "sidebar-visible-changed"
        (Json.Object [ ("visible", Json.Bool open_) ]);
      { model with left_sidebar_open = open_ }
  | Toggle_right_sidebar ->
      let open_ = not model.right_sidebar_open in
      Subs_state.app_hooks.plugin_event "sidebar-visible-changed"
        (Json.Object [ ("visible", Json.Bool open_) ]);
      { model with right_sidebar_open = open_ }
  | Toast_push t ->
      { model with
        toasts = { t with toast_id = model.toast_next } :: model.toasts
      ; toast_next = model.toast_next + 1
      }
  | Toast_dismiss id ->
      { model with
        toasts = List.filter (fun (t : toast) -> t.toast_id <> id) model.toasts
      }
  | Toast_dismiss_key key ->
      { model with
        toasts =
          List.filter
            (fun (t : toast) -> t.toast_key <> Some key)
            model.toasts
      }
  | Toasts_clear -> { model with toasts = [] }
  | Unlinked_toggle_open ->
      { model with unlinked_open = not model.unlinked_open }
  | Help_toggle -> { model with help_open = not model.help_open }
  | Rtc_state rtc -> { model with rtc = Some rtc }
  | Rtc_state_clear -> { model with rtc = None }
  | Search_index_notice repo ->
      let ib = model.index_build in
      { model with index_build = { ib with ib_notify_repo = Some repo } }
  | Search_index_progress ev ->
      (* cljs persist_db/browser.cljs thread-api/search-index-build-progress:
         :running shows + tracks, :completed shows at 100% (the event
         layer sends Search_index_hide 1.5s later), :idle hides unless
         the last build completed. vector-index stages aren't surfaced *)
      let ib = model.index_build in
      let visible_repo =
        model.repo = Some ev.ip_repo || ib.ib_repo = ev.ip_repo
      in
      if (not visible_repo) || ev.ip_stage = "vector-index" then model
      else
        let keep =
          { ib with
            ib_status = ev.ip_status
          ; ib_repo = ev.ip_repo
          ; ib_build_id =
              (match ev.ip_build_id with
               | Some _ -> ev.ip_build_id
               | None -> ib.ib_build_id)
          }
        in
        (match ev.ip_status with
         | "idle" ->
             if ib.ib_status = "completed" then model
             else
               { model with
                 index_build =
                   { keep with ib_visible = false; ib_running = false }
               }
         | "running" | "completed" ->
             { model with
               index_build =
                 { keep with
                   ib_visible = true
                 ; ib_running = ev.ip_status = "running"
                 ; ib_progress = max 0 (min 100 ev.ip_progress)
                 ; ib_notify_repo =
                     (if ev.ip_status = "completed" then None
                      else keep.ib_notify_repo)
                 }
             }
         | _ -> model)
  | Search_index_hide (repo, build_id) ->
      let ib = model.index_build in
      if ib.ib_repo = repo && ib.ib_build_id = Some build_id then
        { model with index_build = { ib with ib_visible = false } }
      else model
  | Rtc_flow_flags { downloading; uploading } ->
      { model with rtc_downloading = downloading
      ; rtc_uploading = uploading
      }
  | Worker_event _ | Refresh_page | Block_content_changed _ | Toggle_search
  | Noop ->
      model

(* the single dispatch path — every action gets its effect pass, then
   the state transition (wired as the Lui_app reducer in main.ml) *)
type publication =
  { before : t
  ; after : t
  ; before_generation : int
  ; after_generation : int
  }

let publication_observer : (Action.t * (publication -> unit)) option ref = ref None

let capture_publication action dispatch =
  let has_identity = match action with
    | Action.Page_loaded _ | Action.Journals_loaded _
    | Action.Journals_spliced _ | Action.Navigate_to _ -> true
    | _ -> false in
  if not has_identity then (ignore (dispatch ()); None) else
  let previous = !publication_observer in
  let publication = ref None in
  publication_observer :=
    Some (action, fun model ->
      if !publication = None then publication := Some model);
  (* Melange cannot restore the raw backtrace used by Fun.protect. *)
  let dispatched = try Ok (dispatch ()) with error -> Error error in
  publication_observer := previous;
  match dispatched with
  | Ok true -> !publication
  | Ok false -> None
  | Error error -> raise error

let apply (model : t) (action : Action.t) : t =
  let before_generation = !Subs_state.load_gen in
  effects action;
  let next = update model action in
  (match !publication_observer with
   | Some (expected, observe) when action == expected ->
       observe { before = model; after = next
               ; before_generation; after_generation = !Subs_state.load_gen }
   | _ -> ());
  next

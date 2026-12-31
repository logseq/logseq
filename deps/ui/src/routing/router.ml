(* Hash routing — mirrors frontend.routes: "#/page/<name|uuid>",
   "#/block/<uuid>", "#/all-journals", "#/all-pages", "#/graphs",
   "#/settings", default "#/". Listens hashchange + the "ls:navigate"
   CustomEvent (dispatched by sdk push_state). *)

open Promise_ext
module SSet = Stdlib.Set.Make (String)

let decode s = try Ui_services.nav_decode_uri s with _ -> s

(* strip "#" and "?graph-id=..." — hash may carry query params *)
let route_path () =
  let h = Ui_services.nav_hash () in
  let h =
    if String.length h > 0 && String.get h 0 = '#' then
      String.sub h 1 (String.length h - 1)
    else h
  in
  match String.index_opt h '?' with
  | Some i -> String.sub h 0 i
  | None -> h

let parse_path (p : string) : Model.route =
  (* hashes are "#/page/x" style — strip the leading "/" *)
  let p =
    if String.length p > 0 && String.get p 0 = '/' then
      String.sub p 1 (String.length p - 1)
    else p
  in
  match p with
  | "" -> Model.Home
  | p -> (
      match String.index_opt p '/' with
      | Some i -> (
          let seg = String.sub p 0 i in
          let rest = String.sub p (i + 1) (String.length p - i - 1) in
          match seg with
          | "page" -> (
              match String.split_on_char '/' rest with
              | [ name; "block"; block_route_name ] ->
                  Model.Page_block (decode name, decode block_route_name)
              | _ -> Model.Page (decode rest))
          | "file" -> Model.File (decode rest)
          | "plugin" -> Model.Plugin_page (decode rest)
          | "all-journals" | "journals" -> Model.Journals
          | "all-pages" -> Model.All_pages
          | "graphs" -> Model.All_graphs
          | "import" -> Model.Import
          | "settings" -> Model.Settings
          | "plugins" -> Model.Plugins
          | "login" -> Model.Login
          | "bug-report-tool" when rest="clipboard-data-inspector" -> Model.Bug_report_clipboard
          | _ -> Model.Not_found p)
      | None -> (
          match p with
          | "all-journals" | "journals" -> Model.Journals
          | "all-pages" -> Model.All_pages
          | "graphs" -> Model.All_graphs
          | "import" -> Model.Import
          | "settings" -> Model.Settings
          | "plugins" -> Model.Plugins
          | "login" -> Model.Login
          | "bug-report" -> Model.Bug_report
          | "page" | "block" | "file" -> Model.Not_found p
          | _ -> Model.Not_found p))

let parse_hash () : Model.route =
  let p =
    match route_path () with
    | "" | "/" -> ""
    | p ->
        if String.length p > 0 && String.get p 0 = '/' then
          String.sub p 1 (String.length p - 1)
        else p
  in
  parse_path p

let repo = Runtime.repo

(* cljs set-route-match!: the hash can carry query params —
   ?anchor=ls-block-<uuid> on block-ref/backlink navigation *)
let route_anchor () = Ui_services.nav_hash_query_param "anchor"

(* cljs ui-handler/highlight-element!: a "ls-block-<uuid>" anchor
   scrolls the row into view and selects the block; other fragment ids
   scroll and flash block-highlight for 4s. Rows inside collapsed or
   lazily mounted subtrees appear after the route commits — poll like
   cljs wait-for-anchor-element! *)
let jump_to_anchor = Navigation_reveal.jump

let fetch_blocks ?(source_repo = repo ())
    ?(current =
        let context = Runtime.model () in
        fun () -> Outliner_ops.context_current context)
    ?initial_viewport ?prime_queries ?publish_collapsed (p : Model.page) =
  let* blocks = Outliner_ops.fetch_page_blocks_for ~current ?initial_viewport ?prime_queries ?publish_collapsed source_repo p in
  Js.Promise.resolve
    { p with
      Model.page_blocks = Model.merge_blocks p.Model.page_blocks blocks
    }
let fetch_refs_blocks ?(source_repo = repo ()) (p : Model.page) : Model.block list Js.Promise.t =
  match p.Model.page_db_id with
  | Some id ->
      let* w =
        Runtime.invoke2 "thread-api/get-block-refs"
          (Wire.String source_repo) (Wire.Int id)
      in
      Outliner_ops.check_loader_result w;
      (* cljs block-ref-count gates the references section with
                hidden-ref-id-pred, which excludes same-page refs — drop
                them here so a self-reference never shows the section *)
      let blocks =
        List.filter
          (fun b ->
            b.Model.block_page_name <> Some p.Model.page_title)
          (Decode.blocks_of_wire w)
      in
      Js.Promise.resolve blocks
  | None -> Js.Promise.resolve []

(* ref-count + unlinked-exists ride on the same snapshot fetch — the
   nav path always wants both, so one get-render-snapshots round-trip
   answers the pair instead of two back-to-back invokes *)
let fetch_page_extras ~stale:(is_stale : unit -> bool) (p : Model.page) =
  match p.Model.page_uuid with
  | Some uuid ->
      let ref_rk =
        Wire.Array [ Wire.Keyword "block-ref-count"; Wire.Uuid uuid ]
      and exists_rk =
        Wire.Array
          [ Wire.Keyword "block-unlinked-ref-exists"; Wire.Uuid uuid ]
      in
      (let* w =
         Runtime.invoke2 "thread-api/get-render-snapshots"
           (Wire.String (repo ()))
           (Wire.Map
              [ (Wire.Keyword "blocks", Wire.Array [])
              ; (Wire.Keyword "children", Wire.Array [])
              ; (Wire.Keyword "resources"
                , Wire.Array [ ref_rk; exists_rk ]) ])
       in
       Js.Promise.resolve
         (if not (is_stale ()) then begin
            (match Views_wire.snapshot_slot_value w ref_rk with
             | Some (Wire.Int n) ->
                 Runtime.send (Action.Ref_count_loaded n)
             | _ -> ());
            match Views_wire.snapshot_slot_value w exists_rk with
            | Some (Wire.Bool b) ->
                Runtime.send (Action.Unlinked_exists b)
            | _ -> ()
          end))
      |> Js.Promise.catch (fun e ->
             Ui_services.log_error ("page extras fetch failed", e);
             Js.Promise.resolve ())
      |> ignore
  | None -> ()


(* only the on-screen days are fetched up front — scrolling near the
   bottom of the journals list pulls the next chunk (chat-style
   pagination) instead of preloading 40 days of trees + refs *)
let journals_initial = 3
let journals_chunk = 3
let journals_has_more = ref true
let journals_loading_more = ref false
let journals_loading_origin : Runtime.reload_origin option ref = ref None
let pending_navigation = ref None
let navigation_pending () = Option.is_some !pending_navigation

(* The page renderer prepares its view windows without a router dependency
   on the views implementation. *)
let prepare_views =
  ref (fun ~current:_ ?linked_references:(_ = true) (_ : Model.route) (_ : Model.page list) ->
    Js.Promise.resolve (fun () -> ()))

type journal_request =
  { origin : Runtime.reload_origin
  ; generation : int
  }

let journal_current request =
  match request.origin.Runtime.reload_route with
  | Model.Home | Model.Journals ->
      !pending_navigation = None
      && Runtime.reload_origin_current
        { request.origin with Runtime.reload_generation = request.generation }
  | _ -> false

let check_journal request =
  if not (journal_current request) then failwith "Journal load superseded"

let journal_await request promise =
  let* value = promise in
  check_journal request;
  Js.Promise.resolve value

let journal_wire request promise =
  let* wire = journal_await request promise in
  Outliner_ops.check_loader_result wire;
  Js.Promise.resolve wire

let journal_call request invoke =
  try
    check_journal request;
    journal_wire request (invoke ())
  with error -> Js.Promise.reject error

(* Initial days and days reached by scrolling share the same tree loader. *)
let journal_tree ~source_repo ~current ~publish_collapsed page =
  let* blocks = Outliner_ops.fetch_page_tree_for ~current ~prefetch_refs:false
      ~publish_collapsed source_repo page in
  Js.Promise.resolve {page with Model.page_outline_pending=false;
                                page_blocks=Model.merge_blocks page.page_blocks blocks}

let journal_trees ~source_repo ~current ~publish_collapsed pages =
  let collect page =
    if page.Model.page_outline_pending then Js.Promise.resolve page
    else journal_tree ~source_repo ~current ~publish_collapsed page in
  let* loaded = Js.Promise.all (Array.of_list (List.map collect pages)) in
  Js.Promise.resolve (Array.to_list loaded)

(* Individual requests complete out of order. Keep their collapsed IDs
   private until the entire batch is ready and still owns the route. *)
let collect_journals request pages =
  let collapsed = ref Editor_state.String_set.empty in
  let publish_collapsed ~current:_ flags =
    collapsed := Editor_state.String_set.union !collapsed flags in
  check_journal request;
  let* loaded = journal_await request (journal_trees
      ~source_repo:request.origin.Runtime.reload_repo ~current:(fun () -> journal_current request)
      ~publish_collapsed pages) in
  Js.Promise.resolve (loaded, !collapsed)

(* A wheel jump can land anywhere in the next batch. Resolve property
   trees and reference views before publishing the days that own them. *)
let prepare_journals ~current route pages =
  let pages = List.filter (fun page -> not page.Model.page_outline_pending) pages in
  let page_areas =
    Js.Promise.all (Array.of_list (List.map Properties_state.prepare_page_area pages)) in
  let views = !prepare_views ~current route pages in
  let blocks = List.concat_map (fun p -> p.Model.page_blocks) pages in
  if blocks <> [] then
    ignore
      (Outliner_ops.prefetch_anchor_refs_for ~current (repo ()) blocks
       |> Js.Promise.catch (fun _ -> Js.Promise.resolve ()));
  let height = Ui_services.dom_viewport_height () in
  let rows, _ = Outliner_projection.initial_journal_window ~height pages in
  let visible_query_rows = int_of_float (ceil (2. *. height /. 33.)) in
  let* () = Outliner_ops.prime_rows ~current ~visible_query_rows rows in
  let* publish_areas = page_areas in
  let* publish_views = views in
  Js.Promise.resolve (fun () ->
    Array.iter (fun publish -> publish ()) publish_areas;
    publish_views ())

let journal_summaries w =
  match w with
  | Wire.Array xs | Wire.List xs ->
      (* Latest journals already exclude recycled pages and include the tag
         identities and icons. Apply the same chip rules as a page route. *)
      List.filter_map Decode.page_of_route_info xs
  | _ -> invalid_arg "Invalid latest journals response"

let pane_journals ~source_repo ~current =
  let* wire = Runtime.invoke2 "thread-api/get-latest-journals"
      (Wire.String source_repo) (Wire.Int journals_initial) in
  Outliner_ops.check_loader_result wire;
  if not (current ()) then Js.Promise.resolve () else
  let collapsed = ref Editor_state.String_set.empty in
  let publish_collapsed ~current:_ flags =
    collapsed := Editor_state.String_set.union !collapsed flags in
  let* pages = journal_trees ~source_repo ~current ~publish_collapsed (journal_summaries wire) in
  if current () then Runtime.publish_together (fun () ->
    Outliner_ops.merge_collapsed !collapsed Editor_state.String_set.empty;
    Runtime.send (Action.Journals_spliced pages));
  Js.Promise.resolve ()

(* a journals list shorter than the scroller fires no scroll event —
   after each commit, pull the next chunk until the content overflows
   or the db runs out of days. Goes through the journals_load_more hook
   so it works for whichever loader the route installed *)
let maybe_fill_journals ~current () =
  ignore
    (Ui_services.timers_timeout
       (fun () ->
         match Ui_services.dom_by_id "main-content-container" with
         | Some el
           when current () && !journals_has_more
             (* native DOM stubs report 0 metrics — 0<=0+1 would pump
                every journal day eagerly *)
             && el.Ui_services.client_height () > 0.
             && el.Ui_services.scroll_height ()
                <= el.Ui_services.client_height () +. 1. ->
             ignore (!Runtime.journals_load_more ())
         | _ -> ())
       150)

let publish_journals request pages =
  check_journal request;
  match Runtime.send_with_publication (Action.Journals_loaded pages) with
  | None -> Runtime.Reload_failed
      { failure_message = Ui_text.of_utf8 "Journal publication was not reduced"; failure_cause = None }
  | Some publication ->
      let expected =
        { request.origin with Runtime.reload_generation = request.generation } in
      if not (Runtime.publication_current expected publication) then Runtime.Reload_superseded
      else
      let result = Runtime.Reload_published
        { publication_origin = request.origin
        ; publication_generation = publication.Update.after_generation
        ; publication_revision = publication.Update.after.Model.context_revision } in
      if Runtime.reload_result_current result then result
      else Runtime.Reload_superseded

let load_journals_owned origin =
  if not (Runtime.reload_origin_current origin) then
    Js.Promise.resolve Runtime.Reload_superseded
  else
  match origin.Runtime.reload_route with
  | Model.Home | Model.Journals ->
  incr Runtime.load_gen;
  let request = { origin; generation = !Runtime.load_gen } in
  (* A refresh must keep the paginated outline mounted. Publishing only
     the first batch clamps the viewport before older days can be reloaded.
     Navigation owns scrolling to the top. *)
  let model = Runtime.model () in
  let previous = if model.journals_status = Model.Journal_loaded then model.journals else [] in
  let limit = max journals_initial (List.length previous) in
  Ui_services.perf_mark "nav:journals";
  (let* w =
    journal_call request (fun () ->
      journals_has_more := true;
      journals_loading_more := false;
      journals_loading_origin := None;
      Runtime.invoke2 "thread-api/get-latest-journals"
        (Wire.String origin.Runtime.reload_repo) (Wire.Int limit))
  in
  (* Reuse unchanged rows by journal identity. Keep unvisited days lazy
     even when a refresh interrupts a long scroll. *)
  let previous_by_day = List.to_seq previous
    |> Seq.map (fun p -> Runtime.journal_item_key p, p)
    |> Hashtbl.of_seq in
  let pages = List.map (fun page ->
    match Hashtbl.find_opt previous_by_day (Runtime.journal_item_key page) with
    | None -> page
    | Some old -> {page with Model.page_blocks=old.page_blocks;
                             page_outline_pending=old.page_outline_pending}) (journal_summaries w) in
  let* loaded, collapsed = collect_journals request pages in
  journals_has_more := List.length pages >= limit;
  let result = Runtime.publish_together (fun () ->
    Outliner_ops.set_collapsed ~current:(fun () -> journal_current request) collapsed;
    publish_journals request loaded) in
  let current () = Runtime.reload_result_current result in
  if current () then maybe_fill_journals ~current ();
  Js.Promise.resolve result)
  |> Js.Promise.catch (fun e ->
         if not (journal_current request) then
           Js.Promise.resolve Runtime.Reload_superseded
         else begin
           Ui_services.log_error ("load_journals failed", e);
           if not (journal_current request) then
             Js.Promise.resolve Runtime.Reload_superseded
           else begin
             Runtime.send Action.Page_load_failed;
             Js.Promise.resolve (Runtime.Reload_failed
               { failure_message = Ui_text.of_utf8 "Journal load failed"; failure_cause = Some e })
           end
         end)
  | _ -> Js.Promise.resolve (Runtime.Reload_failed
      { failure_message = Ui_text.of_utf8 "Owned reload requires a journal route"; failure_cause = None })

let load_journals () =
  match Runtime.capture_reload_origin () with
  | None -> Js.Promise.resolve ()
  | Some origin ->
      let* _ = load_journals_owned origin in
      Js.Promise.resolve ()

let reload_current_view_owned origin =
  if not (Runtime.reload_origin_current origin) then
    Js.Promise.resolve Runtime.Reload_superseded
  else
    match origin.Runtime.reload_route with
    | Model.Home | Model.Journals -> load_journals_owned origin
    | Model.Page _ | Model.Block_zoom _ | Model.Library ->
        (* Page refreshes normally go through refresh_page_then when
           route_page is present. When it is missing (rename cleared the
           title route), reload the installed view hook instead of failing
           — master restores rename undo silently. *)
        let* () = !Runtime.reload_current_view () in
        if Runtime.reload_origin_current origin then
          Js.Promise.resolve (Runtime.Reload_unchanged origin)
        else Js.Promise.resolve Runtime.Reload_superseded
    | Model.All_pages | Model.All_graphs | Model.Import
    | Model.Bug_report | Model.Bug_report_clipboard
    | Model.File _ | Model.Not_found _ | Model.Page_block _ | Model.Settings | Model.Plugins | Model.Login
    | Model.Plugin_page _ ->
        Js.Promise.resolve (Runtime.Reload_unchanged origin)

let () = Runtime.reload_current_view_owned := reload_current_view_owned

(* A summary is owned by this exact page snapshot. Other days may finish
   in any order, so merge into the current list and never replace newer edits. *)
let load_journal_outline (page : Model.page) =
  let generation = !Runtime.load_gen and source_repo = repo () in
  let current () =
    generation = !Runtime.load_gen && source_repo = repo () && !pending_navigation = None
    && (match Runtime.route () with Model.Home | Model.Journals -> true | _ -> false)
    && List.exists (( == ) page) !Runtime.current_journals in
  if not page.page_outline_pending || not (current ()) then Js.Promise.resolve ()
  else
    let collapsed = ref Editor_state.String_set.empty in
    let publish_collapsed ~current:_ flags = collapsed := flags in
    let* loaded = journal_tree ~source_repo ~current ~publish_collapsed page in
    if not (current ()) then Js.Promise.resolve () else
    let* publish_views = prepare_journals ~current (Runtime.route ()) [loaded] in
    if current () then Runtime.publish_together (fun () ->
      publish_views ();
      let pages = List.map (fun existing -> if existing == page then loaded else existing)
          !Runtime.current_journals in
      Outliner_ops.merge_collapsed !collapsed Editor_state.String_set.empty;
      Runtime.send (Action.Journals_spliced pages));
    Js.Promise.resolve ()

(* scroll-end pagination — the next [journals_chunk] days fetch + append;
   days already loaded (e.g. a fresh page created mid-session) are
   deduped by uuid so the keyed list never sees the same day twice *)
let load_more_journals () : unit Js.Promise.t =
  let loading_current = match !journals_loading_origin with
    | Some origin -> Runtime.reload_origin_current origin
    | None -> false in
  if
    (!journals_loading_more && loading_current) || not !journals_has_more
    || !Runtime.current_journals = []
  then Js.Promise.resolve ()
  else match Runtime.capture_reload_origin () with
  | None -> Js.Promise.resolve ()
  | Some origin ->
    let request = { origin; generation = origin.Runtime.reload_generation } in
    if not (journal_current request) then Js.Promise.resolve () else
    begin
    journals_loading_more := true;
    journals_loading_origin := Some origin;
    (let* w =
       journal_call request (fun () ->
         Runtime.invoke3 "thread-api/get-latest-journals"
           (Wire.String origin.Runtime.reload_repo)
           (Wire.Int journals_chunk)
           (Wire.Int (List.length !Runtime.current_journals)))
     in
     let pages = journal_summaries w in
     let known =
       List.fold_left
         (fun s (p : Model.page) ->
           match p.Model.page_uuid with
           | Some u -> SSet.add u s
           | None -> s)
         SSet.empty !Runtime.current_journals
     in
     let fresh =
       List.filter (fun (p : Model.page) ->
              match p.Model.page_uuid with
              | Some u -> not (SSet.mem u known)
              | None -> true) pages
     in
     (* Publish complete days. Inserting bodies above a moving viewport
        changes the position of every later date during a fling. *)
     let* loaded, collapsed = collect_journals request fresh in
     let current () = journal_current request in
     let loaded_blocks = List.concat_map (fun page -> page.Model.page_blocks) loaded in
     let areas_p = Properties_state.prime_block_tree_areas ~current loaded_blocks in
     let views_p = prepare_journals ~current origin.reload_route loaded in
     let* publish_views = journal_await request views_p in
     let* () = journal_await request areas_p in
     journals_has_more := List.length pages >= journals_chunk;
     journals_loading_more := false;
     journals_loading_origin := None;
     if fresh <> [] then begin
       let result = Runtime.publish_together (fun () ->
         publish_views ();
         Outliner_ops.merge_collapsed ~current collapsed Editor_state.String_set.empty;
        publish_journals request (!Runtime.current_journals @ loaded)) in
      if Runtime.reload_result_current result then begin
        let still_current () = Runtime.reload_result_current result in
        maybe_fill_journals ~current:still_current ()
      end
    end;
     Js.Promise.resolve ())
    |> Js.Promise.catch (fun e ->
           if !journals_loading_origin = Some origin then begin
             journals_loading_more := false;
             journals_loading_origin := None
           end;
           if journal_current request then
             Ui_services.log_error ("load_more_journals failed", e);
           Js.Promise.resolve ())
    end

let config_clean_state : (string * int) option ref = ref None

let refresh_routing_config source_repo =
  let dirty_gen = !Subs_state.graph_config_dirty_gen in
  let* cfg = Sdk_config.read_config source_repo in
  if !Subs_state.graph_config_dirty_gen = dirty_gen then
    config_clean_state := Some (source_repo, dirty_gen);
  if Runtime.repo () = source_repo && (Runtime.model ()).Model.graph_config <> cfg then
    Runtime.send (Action.Graph_config_loaded (source_repo, cfg));
  Js.Promise.resolve cfg

let read_routing_config source_repo =
  let dirty_gen = !Subs_state.graph_config_dirty_gen in
  let cached = (Runtime.model ()).Model.graph_config in
  if cached <> Wire.Nil
     && (dirty_gen = 0 || !config_clean_state = Some (source_repo, dirty_gen)) then
    Js.Promise.resolve cached
  else
    refresh_routing_config source_repo

let () =
  ignore
    (Runtime.on_sync
       ~watch:
         { Subs_state.w_all = false
         ; w_tags = []
         ; w_keys =
             [ Wire.Array [ Wire.Keyword "attr"; Wire.Keyword "file/content" ] ]
         }
       (fun _ ->
         let source_repo = repo () in
         if source_repo <> "" then
           ignore
             ((let* _ = refresh_routing_config source_repo in
               Js.Promise.resolve ())
              |> Js.Promise.catch (fun _ -> Js.Promise.resolve ()))))

(* cljs go-to-journals!: a configured :default-home page takes over the
   home route, so the Journals nav lands on #/all-journals there and on
   #/ otherwise *)
let go_to_journals_target () =
  let target_of cfg =
    match
      match Wire.get cfg "default-home" with
      | Some dh -> Wire.map_get_string dh "page"
      | None -> None
    with
    | Some _ -> "#/all-journals"
    | None -> "#/"
  in
  let* cfg = read_routing_config (repo ()) in
  Js.Promise.resolve (target_of cfg)

(* fetches for the same route can resolve out of order — only the
   latest-initiated load may commit, otherwise an older response lands
   last and clobbers fresher state (e.g. page_blocks before a pending
   insert was committed); callers capture !Runtime.load_gen right after
   their own incr and compare at commit time *)

(* drop a send when the route moved on while the fetch was in-flight —
   otherwise a slow stale load overwrites the page the user navigated to *)
let stale (route : Model.route) = Runtime.route () <> route

(* routes that already committed a route_page — a same-route reload can
   race a mid-apply sync tx and read the page as missing; that transient
   must not swap the live view for "Page not found" *)
let loaded_route : Model.route option ref = ref None

(* route whose load is in flight — push_page_route resolves a route
   twice (set_location_hash's synchronous "ls:navigate" dispatch, then
   the hashchange event) and the second resolve used to refetch the
   whole route while the first fetch was still running *)
let loading_route : Model.route option ref = ref None

let stale_page (p : Model.page) () =
  match (Runtime.model ()).Model.route_page with
  | Some c -> c.Model.page_uuid <> p.Model.page_uuid
  | None -> true

let hydrate_page ~source_repo ~current ?initial_viewport ?prime_queries ?publish_collapsed summary =
  let blocks = fetch_blocks ~source_repo ~current ?initial_viewport ?prime_queries ?publish_collapsed summary in
  let parents = match summary.Model.page_uuid with
    | Some uuid -> Outliner_ops.fetch_page_parents source_repo uuid
    | None -> Js.Promise.resolve [] in
  let* page = blocks in
  let* page_parents = parents in
  Js.Promise.resolve { page with Model.page_parents }

let redirect_alias requested uuid =
  (* Replace a provisional alias in a reference tab. Ordinary alias
     clicks still add the resolved source as a new visit. *)
  Option.iter (fun st ->
    if Layout_state.shows st requested then Layout_state.canonicalize_page st uuid)
    !Layout_state.st_ref;
  Ui_services.nav_set_hash (Runtime.nav_hash ("#/page/" ^ uuid))

(* A journal title is display text. A graph may store the same day under
   another format, so retry by UUID instead of repeatedly creating a title. *)
let resolve_missing_journal ~source_repo ~current name =
  let d, m, y = Option.get (Dates.journal_title_parts name) in
  let find () =
    let* page = Runtime.invoke2 "thread-api/get-journal-page-by-day"
      (Wire.String source_repo) (Wire.Int (y * 10000 + m * 100 + d)) in
    Outliner_ops.check_loader_result page;
    Js.Promise.resolve (Wire.map_get_uuid page "block/uuid") in
  let* existing = find () in
  match existing with
  | None when current () ->
      let* _ = Outliner_ops.apply_create_page name in
      if current () then find () else Js.Promise.resolve None
  | _ -> Js.Promise.resolve existing

let route_editor_scope () =
  match !Editor_state.focused_pane_scope () with
  | Some scope -> scope
  | None -> Outline_viewport_state.scope_of_route (Runtime.route ())

let finish_navigation_edit = function
  | Some (uuid, caret, occurrence) when Editor_state.ready () && Editor_state.editing () = None ->
      let module P = Outliner_projection in
      let owner = route_editor_scope () in
      let scope = Option.value occurrence ~default:owner in
      let sections = Outline_viewport_state.sections (Runtime.model ())
        |> List.map (fun (section : P.section) -> {section with scope = owner}) in
      (match P.find_path ~children_of:Editor_state.children_of ~scope ~uuid sections with
       | Some (row :: ancestors) when row.P.ancestor_scope = scope ->
           (* Returning from zoom must respect the enclosing page's folds. *)
           let folded = List.find_map (fun ancestor ->
             let block = ancestor.P.ancestor_block in
             if Editor_state.effective_collapsed ~scope:ancestor.ancestor_scope block
             then block.block_uuid else None)
             (List.rev ancestors) in
           (match folded with
            | Some parent -> Editor_actions.select_single_in ~scope:owner parent
            | None -> Editor_actions.enter_edit ~scope uuid caret)
       | _ -> ())
  | _ -> ()

(* get-page-route-info resolves name/uuid/lookup-ref -> summary *)
let rec load_page_ref ?(accept_missing = false) for_route ref_v =
  if accept_missing then loaded_route := None;
  incr Runtime.load_gen;
  let gen = !Runtime.load_gen in
  let is_stale () = stale for_route || gen <> !Runtime.load_gen in
  (let* info =
    Runtime.invoke2 "thread-api/get-page-route-info"
      (Wire.String (repo ())) ref_v
  in
  Ui_services.perf_mark "nav:route-info";
  (* cljs redirect-to-page!: an alias page's route resolves to
            its source page (self-alias guard: don't loop when the route
            already targets the source uuid) *)
  match
    ( Wire.map_get_uuid info "alias-source-uuid"
    , Wire.as_uuid ref_v )
  with
  | Some src, cur when cur <> Some src ->
      if not (is_stale ()) then redirect_alias for_route src;
      Js.Promise.resolve ()
  | _ -> (
  match Decode.page_of_route_info info with
  | Some p ->
      let* p'' = hydrate_page ~source_repo:(repo ())
          ~current:(fun () -> not (is_stale ())) p in
      if not (is_stale ()) then (
        (* a fresh page snapshot is authoritative —
           drop pending committed-buffer title paints *)
        Editor_state.clear_overrides ();
        loaded_route := Some for_route;
        (* cljs update-page-label!: body[data-page] carries the route
           page title (pdf overlay CSS keys off the attribute) *)
        (Ui_services.dom_body ()).Ui_services.set_attr "data-page"
          p''.Model.page_title;
        (Ui_services.perf_mark "router:page-loaded"; Runtime.send (Action.Page_loaded p''));
        Outliner_ops.fetch_unlinked_exists ~stale:is_stale p'');
      Js.Promise.resolve ()
  | None -> (
      (* cljs journal nav lands on dates that have no page yet — the
         route creates the journal page on the fly; non-journal names
         keep the inline :page/not-found *)
      match ref_v with
      | Wire.String n when Dates.is_journal_title n && not (Ui_services.env_publishing ()) ->
          (let* uuid = resolve_missing_journal ~source_repo:(repo ())
               ~current:(fun () -> not (is_stale ())) n in
           if is_stale () then Js.Promise.resolve ()
           else match uuid with
             | Some uuid -> load_page_ref ~accept_missing for_route (Wire.Uuid uuid)
             | None -> Runtime.send Action.Page_load_failed; Js.Promise.resolve ())
      | _ ->
          if (not (is_stale ())) && (accept_missing || !loaded_route <> Some for_route)
          then Runtime.send Action.Page_load_failed;
          Js.Promise.resolve ())))
  |> Js.Promise.catch (fun _ ->
         if (not (is_stale ())) && !loaded_route <> Some for_route then
           Runtime.send Action.Page_load_failed;
         Js.Promise.resolve ())


let fetch_block_zoom ?publish_collapsed ~current ~source_repo uuid =
  let* wire = Outliner_ops.fetch_zoom_blocks source_repo uuid in
  match Wire.elems wire with
  | [Wire.Map _ as wire] ->
      let b = Decode.block_of_wire wire in
      let parents = Outliner_ops.fetch_page_parents source_repo uuid in
      let ancestors = Option.to_list b.Model.block_db_id in
      let collapsed = ref Editor_state.String_set.empty in
      let* blocks = Outliner_ops.fill_embed_children ~current source_repo ancestors collapsed [b] in
      let* page_blocks = Outliner_ops.resolve_block_tags_for (Some source_repo) blocks in
      (* Zoom expands the root, so its children are part of the first view. *)
      let exposed = List.map (fun (block : Model.block) ->
        {block with block_default_collapsed = false}) page_blocks in
      let* () = Properties_state.prime_block_tree_areas ~current exposed in
      let* page_parents = parents in
      Option.iter (fun publish -> publish ~current !collapsed) publish_collapsed;
      Js.Promise.resolve (Some
        { Model.page_title = b.block_title
        ; page_navigation_title = None
        ; page_uuid = b.block_uuid
        ; page_db_id = b.block_db_id
        ; page_is_tag = false
        ; page_is_property = false
        ; page_icon = None
        ; page_journal_day = None
        ; page_is_library = false
        ; page_internal = false
        ; page_built_in = false
        ; page_add_object = false
        ; page_tags = b.block_tags
        ; page_tag_idents = b.block_chip_idents
        ; page_tag_uuids = b.block_tag_uuids
        ; page_tag_db_ids = b.block_tag_db_ids
        ; page_hidden_tag_ids = []
        ; page_tag_icons = b.block_tag_icons
        ; page_blocks
        ; page_outline_pending = false
        ; page_linked_refs = []
        ; page_parents
        ; page_db_collapsable = b.block_db_collapsable
        ; page_recycled = false
        ; page_can_restore = false })
  | _ -> Js.Promise.resolve None

let load_block_zoom uuid =
  incr Runtime.load_gen;
  let route = Model.Block_zoom uuid and source_repo = repo () and gen = !Runtime.load_gen in
  let current () = not (stale route) && repo () = source_repo && gen = !Runtime.load_gen in
  let missing () =
    if current () && !loaded_route <> Some route then Runtime.send Action.Page_load_failed
  in
  (let* page = fetch_block_zoom ~current ~source_repo uuid in
   if current () then
     (match page with
      | None -> missing ()
      | Some page ->
          let page_blocks = match (Runtime.model ()).Model.route_page with
            | Some old -> Model.merge_blocks old.Model.page_blocks page.Model.page_blocks
            | None -> page.Model.page_blocks in
          let scope = "zoom-" ^ uuid in
          Editor_state.expand_root ~scope uuid;
          Editor_state.clear_overrides ();
          loaded_route := Some route;
          Ui_services.perf_mark "router:page-loaded";
          Runtime.send (Action.Page_loaded { page with Model.page_blocks }));
   Js.Promise.resolve ())
  |> Js.Promise.catch (fun error ->
      if current () then Ui_services.log_error ("load_block_zoom failed", error);
      missing ();
      Js.Promise.resolve ())

let arm_route route =
  Runtime.journals_load_more :=
    (match route with
     | Model.Journals | Model.Home -> load_more_journals
     | _ -> fun () -> Js.Promise.resolve ());
  Runtime.reload_current_view :=
    (match route with
     | Model.Journals | Model.Home -> load_journals
     | Model.Page name -> fun () -> load_page_ref route (Wire.page_ref name)
     | Model.Block_zoom uuid -> fun () -> load_block_zoom uuid
     | Model.Library -> fun () -> load_page_ref route (Wire.String "Library")
     | _ -> fun () -> Js.Promise.resolve ())

let load_route route =
  arm_route route;
  match route with
  | Model.Home | Model.Journals | Model.Page _ | Model.Block_zoom _ | Model.Library ->
      loading_route := Some route;
      ignore (!Runtime.reload_current_view ())
  | _ -> ()

(* A page hash can resolve to a zoomed block, and Home can resolve to a
   configured page. *)
let resolved_hash = ref None

(* Retain the last committed request and destination while the next route
   loads. A graph switch can already be showing a Home placeholder. *)
let committed_route = ref None
let initial_route_ready = ref (fun () -> ())

let () =
  Editor_actions.History_ui.route_for_snapshot := (fun () ->
    let displayed = Runtime.route () in
    match !committed_route with
    | Some (source_repo, requested, resolved)
      when source_repo = repo () && resolved = displayed -> requested
    | _ -> displayed)

let notify_initial_route_ready () =
  let ready = !initial_route_ready in
  initial_route_ready := (fun () -> ());
  ready ()

(* Native hash listeners run synchronously. Carry an already validated page
   lookup through that notification while keeping ordinary hash navigation. *)
let sidebar_page_hint = ref None

let open_sidebar_page target info =
  let target = if Wire.is_uuid_string target then target
    else Ui_services.uri_encode_component target in
  let hash = Runtime.nav_hash ("#/page/" ^ target) in
  sidebar_page_hint := Some (hash, info);
  Fun.protect ~finally:(fun () -> sidebar_page_hint := None) (fun () ->
    Runtime.mark_nav ();
    Ui_services.nav_set_hash hash;
    Ui_services.dom_dispatch "ls:navigate")

(* Activating a mounted pane changes the route asynchronously. A click can
   already have opened the destination editor by the time navigation commits. *)
let flush_departing_editor route =
  if not (Layout_state.owns_editor route) then Editor_actions.flush_edit ()

let navigate ?boot_config ?sidebar_page requested =
  let edit = Editor_actions.consume_pending_zoom () in
  let source_repo = repo () and origin_route = Runtime.route () in
  (* History and workspace changes update the layout before requesting
     a route. A new navigation updates it only when the route commits. *)
  let context =
    if Option.is_none boot_config
       && Option.exists (fun st -> Layout_state.shows st requested) !Layout_state.st_ref
    then Layout_state.Stored_position else Layout_state.Fresh_route_commit in
  let owner = Option.map Layout_state.leaf_of_focus !Layout_state.st_ref in
  let ticket = ref () in
  pending_navigation := Some (source_repo, requested, ticket);
  let current () =
    repo () = source_repo && Runtime.route () = origin_route
    && parse_hash () = requested
    && match !pending_navigation with
       | Some (_, _, active) -> active == ticket
       | None -> false
  in
  let collapsed = ref Editor_state.String_set.empty in
  let publish_collapsed ~current:_ flags =
    collapsed := Editor_state.String_set.union !collapsed flags
  in
  (* A click can activate a mounted journal pane and start editing before its
     reload returns. The reload lacks those edits, so the days on screen win. *)
  let keep_edited_journals route = function
    | Some (Action.Journals_loaded pages) when Layout_state.owns_editor route ->
        let shown = List.to_seq (Runtime.model ()).Model.journals
          |> Seq.map (fun page -> Runtime.journal_item_key page, page) |> Hashtbl.of_seq in
        Some (Action.Journals_loaded (List.map (fun page ->
          Option.value (Hashtbl.find_opt shown (Runtime.journal_item_key page)) ~default:page)
          pages))
    | result -> result in
  let commit route result publish_views =
    let publish () =
      if current () then begin
        let result = keep_edited_journals route result in
        pending_navigation := None;
        let previous_route = match !committed_route with
          | Some (_, _, previous) -> previous
          | None -> origin_route in
        committed_route := Some (source_repo, requested, route);
        resolved_hash := (if route = requested then None else !committed_route);
        loading_route := None;
        loaded_route := None;
        arm_route route;
        let owns_route () = repo () = source_repo && Runtime.route () = route in
        (* The retained source can receive new edits while navigation loads. *)
        if route <> origin_route then flush_departing_editor route;
        (* A pane without a URL can take focus while the previous document
           is loading. Publishing its data must not navigate the new pane. *)
        Option.iter (fun st ->
          if Some (Layout_state.leaf_of_focus st) <> owner && Layout_state.current_hash st = None
          then st.Layout_state.last_synced_route <- Some route
          else if Option.is_none boot_config then Layout_state.ensure_route_target st route)
          !Layout_state.st_ref;
        Runtime.publish_together (fun () ->
          if route <> origin_route || Option.is_some boot_config then
            ignore (Runtime.dispatch_action (Action.Navigate_to route));
          (match result with
           | Some (Action.Page_loaded page) ->
               loaded_route := Some route;
               Editor_state.clear_overrides ();
               (Ui_services.dom_body ()).Ui_services.set_attr "data-page" page.Model.page_title;
               Ui_services.perf_mark "router:page-loaded";
               (match route with
                | Model.Block_zoom uuid -> Editor_state.expand_root ~scope:("zoom-" ^ uuid) uuid
                | _ -> Outliner_ops.set_collapsed ~current:owns_route !collapsed)
           | Some (Action.Journals_loaded pages) ->
               Outliner_ops.set_collapsed ~current:owns_route !collapsed;
               journals_has_more := List.length pages >= journals_initial;
               journals_loading_more := false;
               journals_loading_origin := None
           | _ -> ());
          publish_views ();
          Option.iter (fun action -> ignore (Runtime.dispatch_action action)) result);
        notify_initial_route_ready ();
        if requested <> previous_route || route <> previous_route then
          Plugin_host.fire_route_changed requested;
        if route <> Model.Settings then Settings_state.deactivate ();
        Option.iter jump_to_anchor (route_anchor ());
        (match route, result with
         | (Model.Home | Model.Journals), Some (Action.Journals_loaded pages) ->
             Editor_state.note_ui_input ();
             Properties_state.prime_tree_in_background ~current:owns_route
               (List.concat_map (fun page -> page.Model.page_blocks) pages);
             maybe_fill_journals ~current:owns_route ()
         | Model.Block_zoom _, Some (Action.Page_loaded _) -> ()
         | _, Some (Action.Page_loaded page) ->
             if Ui_services.env_paints_caret () then
               Properties_state.prime_tree_in_background ~current:owns_route page.Model.page_blocks;
             Outliner_ops.fetch_unlinked_exists ~stale:(fun () -> not (owns_route ())) page
         | _ -> ());
        if Option.map Layout_state.leaf_of_focus !Layout_state.st_ref = owner then
          finish_navigation_edit edit;
        Option.iter
          (fun st -> Layout_state.route_committed ~context st route)
          !Layout_state.st_ref
      end;
      Js.Promise.resolve () in
    if Editor_state.structure_pending () || !Editor_state.pending_focus_actions <> [] then
      Editor_actions.after_pending_input ~keep_editor:(fun () -> Layout_state.owns_editor route) publish
    else publish ()
  in
  let commit_static route result =
    if route = Model.All_pages && result = None then
      let* publish_views = !prepare_views ~current route [] in
      commit route result publish_views
    else commit route result (fun () -> ()) in
  let missing route = commit_static route (Some Action.Page_load_failed) in
  let page route summary =
    let initial_viewport = Ui_services.env_paints_caret () in
    let properties = Properties_state.prepare_page_area summary in
    let views =
      if initial_viewport && not summary.Model.page_is_tag
         && not summary.Model.page_is_property
      then !prepare_views ~current route []
      else !prepare_views ~current ~linked_references:(not initial_viewport) route [summary] in
    let* page = hydrate_page ~current ~source_repo ~publish_collapsed
        ~initial_viewport ~prime_queries:(not initial_viewport) summary in
    if not (current ()) then Js.Promise.resolve () else
    let height = Ui_services.dom_viewport_height () in
    let counts, query_rows =
      if initial_viewport then
        let rows, _ = Outliner_projection.initial_page_window
            ~collapsed:!collapsed ~height page in
        Views_db.Journal_refs.prime_page source_repo rows, rows
      else Js.Promise.resolve (), [] in
    let queries =
      if initial_viewport && query_rows <> [] && current () then
        let visible_query_rows = int_of_float (ceil (2. *. height /. 33.)) in
        Outliner_ops.prime_query_rows ~current ~collapsed:!collapsed ~visible_query_rows query_rows
      else Js.Promise.resolve () in
    let* () = counts in
    let* publish_properties = properties in
    let* publish_views = views in
    let* () = queries in
    if not (current ()) then Js.Promise.resolve () else
    commit route (Some (Action.Page_loaded page)) (fun () ->
        publish_properties ();
        publish_views ())
  in
  let page_info ref_v =
    let* info = Runtime.invoke2 "thread-api/get-page-route-info" (Wire.String source_repo) ref_v in
    Outliner_ops.check_loader_result info;
    Ui_services.perf_mark "nav:route-info";
    Js.Promise.resolve info
  in
  let rec load_page ?info route ref_v =
    let* info = match info with
      | Some info -> Js.Promise.resolve info
      | None -> page_info ref_v in
    if not (current ()) then Js.Promise.resolve () else
    match Wire.map_get_uuid info "alias-source-uuid", Wire.as_uuid ref_v with
    | Some uuid, u when u <> Some uuid ->
        pending_navigation := None;
        redirect_alias requested uuid;
        Js.Promise.resolve ()
    | _ -> (
        match Decode.page_of_route_info info, ref_v with
        | Some summary, _ -> page route summary
        | None, Wire.String name when
            Dates.is_journal_title name && not (Ui_services.env_publishing ()) ->
            let* uuid = resolve_missing_journal ~source_repo ~current name in
            if not (current ()) then Js.Promise.resolve ()
            else (match uuid with
              | Some uuid -> load_page route (Wire.Uuid uuid)
              | None -> missing route)
        | None, _ -> missing route)
  in
  let zoom uuid =
    let route = Model.Block_zoom uuid in
    let* result = fetch_block_zoom ~current ~source_repo uuid in
    match result with
    | Some page when current () ->
        let* publish_views = !prepare_views ~current route [page] in
        commit route (Some (Action.Page_loaded page)) publish_views
    | Some _ -> Js.Promise.resolve ()
    | None -> missing route
  in
  let journals route =
    Ui_services.perf_mark "nav:journals";
    let limit = match Layout_state.focused_split route with
      | Some _ -> max journals_initial (List.length (Runtime.model ()).Model.journals)
      | None -> journals_initial in
    let* wire = Runtime.invoke2 "thread-api/get-latest-journals"
        (Wire.String source_repo) (Wire.Int limit) in
    Outliner_ops.check_loader_result wire;
    if not (current ()) then Js.Promise.resolve () else
    let summaries = journal_summaries wire in
    if requested = Model.Home && summaries = [] && Ui_services.env_publishing () then
      commit_static Model.All_pages None
    else
    let* pages = journal_trees ~source_repo ~current ~publish_collapsed summaries in
    if not (current ()) then Js.Promise.resolve () else
    let* publish_views = prepare_journals ~current route pages in
    commit route (Some (Action.Journals_loaded pages)) publish_views
  in
  let load () = match requested with
   | Model.Page name -> (
       match Wire.page_ref name with
       | Wire.Uuid uuid when Option.is_none boot_config && Option.is_none edit &&
           (match origin_route with Model.Page title -> title <> "Recycle" | _ -> false)
           && Option.exists (fun page -> page.Model.page_uuid = Some uuid)
                (Runtime.model ()).Model.route_page ->
           (* A rename can replace a title hash with the displayed page's UUID. *)
           let page = Option.get (Runtime.model ()).Model.route_page in
           collapsed := (Editor_state.read ()).Editor_state.collapsed;
           let* () = commit_static requested (Some (Action.Page_loaded page)) in
           if repo () = source_repo && Runtime.route () = requested then load_route requested;
           Js.Promise.resolve ()
       | ref_v when sidebar_page <> None ->
           load_page ?info:(Option.join sidebar_page) requested ref_v
       | Wire.Uuid uuid as ref_v ->
           let block_page =
             Runtime.invoke2 "thread-api/get-block-page-info"
               (Wire.String source_repo) ref_v
           in
           let route_info = page_info ref_v in
           let* info = block_page in
           if not (current ()) then Js.Promise.resolve () else
           (match Wire.map_get_uuid info "block/uuid" with
            | Some page_uuid when page_uuid <> uuid -> zoom uuid
            | _ ->
                let* route_info = route_info in
                if not (current ()) then Js.Promise.resolve ()
                else load_page ~info:route_info requested ref_v)
       | ref_v -> load_page requested ref_v)
   | Model.Page_block (page_lookup, route_name) ->
       let* resolved =
         Runtime.invoke3 "thread-api/get-block-by-page-name-and-block-route-name"
           (Wire.String source_repo)
           (Wire.String page_lookup)
           (Wire.String route_name)
       in
       if not (current ()) then Js.Promise.resolve ()
       else (
         match Wire.map_get_uuid resolved "block/uuid" with
         | Some uuid -> zoom uuid
         | None -> missing requested)
   | Model.Library -> load_page requested (Wire.String "Library")
   | Model.Block_zoom uuid -> zoom uuid
   | Model.Journals -> journals requested
   | Model.Home ->
       let* config = match boot_config with
         | Some config -> Js.Promise.resolve config
         | None -> read_routing_config source_repo in
       if not (current ()) then Js.Promise.resolve () else
       (match Option.bind (Wire.get config "default-home") (fun home -> Wire.map_get_string home "page") with
        | None -> journals requested
        | Some name ->
            let* info = page_info (Wire.String name) in
            if not (current ()) then Js.Promise.resolve () else
            match Decode.page_of_route_info info with
            | Some summary -> page (Model.Page name) summary
            | None -> journals Model.Journals)
   | _ -> commit_static requested None in
  (* Reading before the departing editor's save completes would reopen
     the previous title and discard the last keystroke on the next edit. *)
  (if Option.is_some edit && Outliner_ops.saves_in_flight source_repo then
     let* () = Outliner_ops.await_saves source_repo in
     if current () then load () else Js.Promise.resolve ()
   else load ())
  |> Js.Promise.catch (fun error ->
      if current () then Ui_services.log_error ("Navigation load failed", error);
      missing requested)

let rec resolve ?boot_config ?sidebar_page ?(record_history = true) () =
  Ui_services.perf_mark "router:resolve";
  let route = parse_hash () and source_repo = repo () in
  let sidebar_page = match !sidebar_page_hint with
    | Some (hash, info) when Ui_services.nav_hash () = hash -> Some info
    | _ -> sidebar_page in
  let displayed = Runtime.route () in
  (* Router.init starts listening before the boot graph connection exists.
     Until Boot_graph_ready the hash itself is the pending navigation state;
     boot then re-reads that final hash when resolving the initial route.
     Do not issue graph reads for the empty pre-boot repo. *)
  if (Runtime.model ()).Model.phase = Model.Booting then ()
  else if not (Editor_actions.has_pending_zoom ()) && Option.fold ~none:false
      ~some:(fun (repo, requested, _) -> repo = source_repo && requested = route)
      !pending_navigation
  then ()
  else begin
    Navigation_reveal.cancel ();
    pending_navigation := None;
    let remapped = !resolved_hash = Some (source_repo, route, displayed) in
    if not remapped then resolved_hash := None;
    (* The same path in another graph needs a fresh route and page load. *)
    if Option.is_none boot_config && not (Editor_actions.has_pending_zoom ()) &&
       (remapped || (displayed = route &&
        (route <> Model.Home || (Runtime.model ()).Model.journals_status <> Model.Journal_pending)))
    then begin
      Option.iter (fun st -> Layout_state.ensure_route_target st displayed) !Layout_state.st_ref;
      (* Search can change only the block anchor, with no model update. *)
      (match route, !Layout_state.st_ref with
       | Model.Page _, Some st when not remapped -> Layout_state.sync_pane_from_route st route
       | _ -> ());
      if not remapped && !loading_route <> Some route then load_route route;
      Option.iter jump_to_anchor (route_anchor ())
    end
    else if Editor_state.structure_pending () || !Editor_state.pending_focus_actions <> [] then
      ignore (Editor_actions.after_pending_input ~keep_editor:(fun () -> Layout_state.owns_editor route) (fun () ->
          if source_repo = repo () && route = parse_hash () then resolve ?boot_config ?sidebar_page ~record_history ();
          Js.Promise.resolve ()))
    else begin
      let proceed () =
        (* Back from a focused block can return to its containing outline
           without going through the zoom-out command. *)
        (match displayed, Editor_state.editing () with
         | Model.Block_zoom _, Some e when e.scope = route_editor_scope ()
             && Option.exists (fun st -> Layout_state.shows st route) !Layout_state.st_ref ->
             Editor_actions.edit_after_navigation ~caret:(Editor_actions.committed_caret e) e.uuid
         | _ -> ());
        flush_departing_editor route;
        if record_history && not (Option.exists (fun st -> Layout_state.shows st route)
                                      !Layout_state.st_ref) then
          Editor_actions.History_ui.record_navigation ~before:displayed ~after:route;
        if Dialogs_state.ready () then Dialogs_state.close_all ();
        ignore (navigate ?boot_config ?sidebar_page route)
      in
      match displayed, boot_config with
      | Model.File path, None when path = Sdk_config.config_path ->
          (* Leaving the route disposes the draft just like closing the window. *)
          let current () =
            source_repo = repo () && displayed = Runtime.route () && route = parse_hash ()
          in
          ignore (!(Editor_state.commit_route_draft) ()
            |> Js.Promise.then_ (fun () ->
              if current () && !pending_navigation = None then proceed ();
              Js.Promise.resolve ())
            |> Js.Promise.catch (fun _ ->
              if current () then
                Ui_services.nav_cancel_navigation
                  (Runtime.nav_hash ("#/file/" ^ Ui_services.uri_encode_component path));
              Js.Promise.resolve ()))
      | _ -> proceed ()
    end
  end

(* Returning from a recycled page belongs to the deletion. Recording it
   separately would make the next undo navigate to the recycle notice. *)
let leave_recycled_page () =
  let previous = match !Layout_state.st_ref with
    | Some st -> Layout_state.discard_current st
    | None -> Ui_services.nav_pop_hash () in
  let target = match previous with
    | Some hash when hash <> "" && hash <> Ui_services.nav_hash () -> hash
    | _ -> Runtime.nav_hash "#/" in
  Ui_services.nav_replace_hash target;
  resolve ~record_history:false ()

(* Switching the current page from its name to its UUID changes its
   address only. Navigation would dispose the active editor and selection. *)
let canonicalize_page uuid =
  let route = Model.Page uuid in
  resolved_hash := None;
  committed_route := Some (repo (), route, route);
  loaded_route := Some route;
  loading_route := None;
  arm_route route;
  Option.iter (fun st -> Layout_state.canonicalize_page st uuid) !Layout_state.st_ref;
  Runtime.send (Action.Page_route_canonicalized uuid)

let saved_destination () =
  Option.bind !Layout_state.st_ref (Layout_state.current_hash ~initial:true)

let resolve_initial ~config ~on_ready () =
  (* Seed a default launch from the saved tab only after checking the
     actual link. The model still holds Home while booting a deep link. *)
  if parse_hash () = Model.Home then
    Option.iter Ui_services.nav_replace_hash (saved_destination ());
  initial_route_ready := on_ready;
  resolve ~boot_config:config ()

(* worker sync-db-changes broadcast: reload the current route's data
   without Navigate_to (keeps route_page until the fresh one lands, so
   the page does not blank). Broadcasts can arrive in bursts (one per
   applied op), and each reload remounts the block tree — debounce so a
   burst collapses into one refetch *)
let reload_timer = ref 0

let reload () =
  Ui_services.perf_mark "router:reload";
  Ui_services.timers_clear_timeout !reload_timer;
  reload_timer :=
    Ui_services.timers_timeout
      (fun () ->
        load_route (Runtime.route ()))
      30

let init () =
  Runtime.hooks.nav_load_done <- (fun () ->
      loading_route := None;
      Runtime.notify_nav_load_done ());
  (* the cheap side-fetches a delta-spliced refresh still needs — the
     linked-refs count plus the unlinked section's exists check *)
  Runtime.refresh_page_side :=
    (fun p ->
      let stale = stale_page p in
      fetch_page_extras ~stale p);
  (* delta-spliced journals update: the owning journal's linked refs
     still need their cheap refresh (a block-title edit can create or
     remove a mention) — refetch just that page's refs and republish *)
  Runtime.hooks.refresh_journal_side <-
    (fun p ->
      match Runtime.capture_reload_origin () with
      | None -> ()
      | Some origin ->
      let request = { origin; generation = origin.Runtime.reload_generation } in
      if journal_current request then
      ignore
        ((let* refs = journal_await request
            (fetch_refs_blocks ~source_repo:origin.Runtime.reload_repo p) in
          Js.Promise.resolve
            (match Runtime.route () with
             | Model.Journals | Model.Home ->
                 (* A redundant publication would invalidate the owner of
                    an in-flight edit even though the outline is unchanged. *)
                 let journals = (Runtime.model ()).Model.journals in
                 let updated = Page_delta.map_share (fun (j : Model.page) ->
                   if j.page_uuid = p.Model.page_uuid && j.page_linked_refs <> refs then
                     { j with Model.page_linked_refs = refs }
                   else j) journals in
                 if updated != journals then Runtime.send (Action.Journals_spliced updated)
             | _ -> ()))
         |> Js.Promise.catch (fun e ->
                if journal_current request then
                  Ui_services.log_error ("journal refs refresh failed", e);
                Js.Promise.resolve ())));
  (* cljs all-journals' Virtuoso endReached — scroll doesn't bubble, so a
     capture listener on the document sees the app scroller's events;
     nearing the bottom pulls the next chunk of journal days *)
  Ui_services.dom_on_document_event ~capture:true "scroll" (fun ev ->
      match Runtime.route () with
      | Model.Journals | Model.Home -> (
          match ev.Ui_services.target with
          | Some el
            when el.Ui_services.id () = "main-content-container"
              && el.Ui_services.client_height () > 0.
              && el.Ui_services.scroll_height ()
                 -. el.Ui_services.scroll_top ()
                 -. el.Ui_services.client_height ()
                 <= 2. *. el.Ui_services.client_height () ->
              ignore (!Runtime.journals_load_more ())
          | _ -> ())
      | _ -> ());
  Ui_services.nav_on_navigate (fun () -> resolve ());
  Ui_services.dom_on_document_event "keydown" (fun ev ->
      if ev.Ui_services.key = Some "Escape" then (
        Runtime.send Action.Dismiss_all;
        Runtime.flush ()))

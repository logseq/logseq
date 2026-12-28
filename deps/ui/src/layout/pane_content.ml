open Lui_elements
module L = Layout_model
let t = I18n.t

(* ---------- payload labels ---------- *)

(* Resolve references before clipping. A referenced block may itself contain
   references, including a cycle back to the page that owns the tab. *)
let display_title lookup title =
  if String.length title < 36 then title else
  let result = Buffer.create (String.length title) in
  (* Repeated references can multiply at every level. Bound expansion
     across the whole title, while leaving the original text intact. *)
  let remaining = ref 128 in
  let rec expand path source =
    let n = String.length source in
    let rec scan start i =
      if i + 36 > n then Buffer.add_substring result source start (n - start)
      else if source.[i + 8] = '-' && Wire.is_canonical_uuid_string (String.sub source i 36) then begin
        let uuid = String.sub source i 36 in
        let stop = i + 36 in
        let wrapped =
          i >= start + 2 && stop + 2 <= n &&
          (match String.sub source (i - 2) 2, String.sub source stop 2 with
           | "[[", "]]" | "((", "))" -> true
           | _ -> false) in
        let edge = if wrapped then 2 else 0 in
        Buffer.add_substring result source start (i - edge - start);
        (if !remaining = 0 || List.mem uuid path || List.length path >= 8 then
           Buffer.add_string result {js|…|js}
         else begin
           decr remaining;
           match lookup uuid with
           | Some name when name <> "" -> expand (uuid :: path) name
           | _ -> Buffer.add_string result {js|…|js}
         end);
        scan (stop + edge) (stop + edge)
      end else scan start (i + 1)
    in
    scan 0 0
  in
  expand [] title;
  Buffer.contents result

(* Share the renderer's graph-scoped, invalidated metadata cache. Several
   workspaces can request the same background page in a single render. *)
let title_pending = Hashtbl.create 16

let lookup_title uuid =
  match !Layout_state.st_ref with
  | Some ({ Layout_state.repo = Some repo; _ } as st) ->
      (match Hashtbl.find_opt (Render_inline.repo_cache repo).c_uuid_meta uuid with
       | Some meta -> Some meta.title
       | None ->
           let key = repo, uuid in
           if not (Hashtbl.mem title_pending key) then begin
             Hashtbl.add title_pending key ();
             let open Js.Promise in
             ignore (Render_inline.ref_meta_for_edit repo uuid
               |> then_ (fun result ->
                 Hashtbl.remove title_pending key;
                 if Option.is_some result && st.repo = Some repo then
                   Runtime.signal_set st.gen (Runtime.signal_get st.gen + 1);
                 resolve ())
               |> catch (fun error ->
                 Hashtbl.remove title_pending key;
                 Ui_services.log_error ("Workspace title lookup failed", error);
                 resolve ()))
           end;
           None)
  | _ -> None

let block_label title =
  if not (String.contains title '[') then title else
  Edit_runs.runs title
  |> List.map (fun (run : Edit_runs.run) ->
    if run.kind = Atomic && Str_util.starts_at run.text 0 "[[" then run.display
    else run.text)
  |> String.concat ""

let payload_title item payload =
  (* fixed payloads label themselves; only entity payloads defer to the
     mounted item's resolved title *)
  match payload with
  | L.Home ->
      let today = Dates.fields (Dates.date_now ()) in
      Journal_format.formatter_of_date (Settings_state.value ()).date_format
        (today.year, today.month, today.day)
  | L.File path -> path
  | L.Screen screen ->
      t (match screen with
         | All_pages -> "nav.all-pages/title"
         | All_graphs -> "graph/all-graphs"
         | Import -> "import/title"
         | Settings -> "nav/settings"
         | Plugins -> "nav/plugins"
         | Login -> "ui/login"
         | Bug_report -> "bug-report/title"
         | Bug_report_clipboard -> "bug-report.inspector/title")
  | L.Terminal _ -> t "settings.core-plugins/terminal"
  | L.Browser "" -> t "settings.core-plugins/browser"
  | L.Browser url -> url
  | L.Page name | L.Anchored_page (name, _) | L.Block name | L.Pdf name ->
      (* A UUID route already carries its page title at commit. Avoid
         a second pull and a placeholder on the first frame. *)
      let route_page = match (Runtime.model ()).route_page with
        | Some page when page.page_uuid = Some name && page.page_title <> "" -> Some page
        | _ -> None in
      let is_block = match item, route_page with
        | Some it, _ when it.Pane_document.title <> "" -> it.kind = Block
        | _, Some { page_blocks = root :: _; _ } -> root.block_uuid = Some name
        | _ -> false in
      let raw =
        (* A rename invalidates the shared metadata cache and a miss
           re-pulls + bumps the generation, so the cache is the one title
           source that tracks renames on its own. The committed item and
           route titles are first-frame fallbacks only: they never change
           once written, which is exactly how a stale tab label survives
           a rename. *)
        match
          (if Wire.is_canonical_uuid_string name then lookup_title name else None)
        with
        | Some cached when cached <> "" -> cached
        | _ ->
            (match item, route_page with
             | Some it, _ when it.Pane_document.title <> "" -> it.title
             | _, Some page -> page.page_title
             | _ -> name) in
      let raw = if is_block then block_label raw else raw in
      display_title lookup_title raw
  | L.Plugin ("logseq.handbook", _) -> t "nav/help"
  | L.Plugin _ when payload = Core_plugins.picker -> t "split.search/title"
  | L.Plugin _ when payload = Core_plugins.chats -> t "settings.core-plugins/chats"
  | L.Plugin _ when payload = Core_plugins.cards -> t "settings.features/enable-flashcards"
  | L.Plugin ("logseq.sdk-pane", Some key) ->
      Option.value (List.assoc_opt key (Plugin_popup_view.destinations ())) ~default:key
  | L.Plugin (id, _) ->
      Option.value (List.assoc_opt id (!Split_picker.extension_panes ())) ~default:id

(* tab titles clip to a fixed budget: weighted length with CJK
   counting double — fixed-width clipping rather than measurement *)
let truncate_title title =
  let length = String.length title in
  let rec loop offset columns cut positions =
    if columns > 40 then String.sub title 0 cut ^ {js|…|js}
    else if offset = length then title
    else
      let next, rest = Option.get (Seq.uncons positions) in
      let width = if Char.code title.[offset] < 0x80 then 1 else 2 in
      loop next (columns + width) (if columns < 26 then next else cut) rest
  in
  if length < 21 then title
  else loop 0 0 0 (Seq.drop 1 (Edit_model.caret_positions Editor_state.edit_units title 0))

(* ---------- pane body ---------- *)

let pane_heading st id page =
  let pane_scope = Layout_state.editing_scope id in
  let editing (m : Model.t) layout =
    m.editing_title && Layout_state.main_leaf_id layout = id in
  column ~margin_top:24 ~margin_bottom:16
    [ reactive ~equal:(fun (a, l) (b, r) -> editing a l = editing b r)
        (fun m layout ->
          Page.page_title_el ~pane_scope { m with Model.editing_title = editing m layout } page)
        (Runtime.model_signal ()) (Signal.value st.Layout_state.layout) ]

let wide_page (page : Model.page option) =
  Settings_state.storage_bool "wide-mode" ~default:false
  || Option.exists (fun page -> page.Model.page_is_tag || page.page_is_property) page

(* How wide the text of a pane can get. *)
let reading_column id =
  let page = match Pane_items.find_item id with
    | Some item -> item.Pane_document.page
    | None -> match Layout_state.(!st_ref) with
      | Some st when L.leaf_count (Runtime.signal_get st.layout) = 1 ->
          (Runtime.model ()).Model.route_page
      | _ -> None in
  if wide_page page then infinity else Pane_motion.reading_column

(* A pane narrower than the reading column does not notice it. *)
let page_column ?(node_page = false) children =
  row ~key:"page-column" ~main:`center ~min_width:0
    [ column ~key:"page-column-inner" ~grow:1. ~min_width:0
        ~max_width:(reactive (fun _preferences width ->
          if node_page || Settings_state.storage_bool "wide-mode" ~default:false
          then int_of_float width else int_of_float Pane_motion.reading_column)
          (Signal.value (Settings_state.state ()))
          (Signal.value (Sidebar_state.ensure (Runtime.model_signal ())).Sidebar_state.viewport_w))
        children ]

(* Pages render their title, tabs, outline and references. Blocks render
   themselves as the root of the outline. *)
let document_body st id ~outline ~blocks (it : Pane_document.t) =
  let scope = Layout_state.editing_scope id in
  let key = string_of_int id in
  let flags (rows : Model.block list) =
    match it.uuid, rows with
    | Some u, [b] when b.block_uuid = Some u -> b.block_children <> [], true
    | _ -> rows <> [], false in
  let object_tabs = match it.page with
    | Some page when page.page_is_tag || page.page_is_property ->
        [ Page.object_tabs_el ~key_prefix:("tabs-pane-" ^ key) page ]
    | _ -> [] in
  let references = match it.kind, it.uuid with
    | Page, Some uuid ->
        [ Page.references_view ~page_uuid:uuid ~has_refs:true () ]
    | _ -> [] in
  Ui_components.with_props [ Ui_components.Prop.padding_top 8 ]
  (box ~key:("body-" ^ key) ~style_class:"ls-pane-content" ~padding_horizontal:8
    [ Ui_components.with_props [ Ui_components.Prop.position `relative ]
      (column ~key:"wrap" ~grow:1.
        (* The ordinary block preview has an extra top margin on its page wrapper. *)
        ~margin_top:(if it.kind = Block then 8 else 0)
        ~margin_horizontal:(if it.page <> None then 32 else 12) ~margin_bottom:20
        ~style_class:"page cp__page-inner-wrap"
        [ Ui_components.with_props
            [ Ui_components.Prop.position `relative
            ; Ui_components.Prop.padding_bottom 64 ]
            (column ~key:"inner" ~gap:16 ~style_class:"page-inner"
              (List.map (pane_heading st id) (Option.to_list it.page)
               @ object_tabs
               @ [ box ~key:"blocks" ~style_class:"ls-page-blocks"
                     ~margin_left:(-20) ~min_height:60
                     ~data_attrs:[ "style", "overflow:hidden" ]
                     [ Ui_components.with_props [ Ui_components.Prop.position `relative ]
                         (box ~key:"rows" ~style_class:"page-blocks-inner"
                           ~data_attrs:[ "data-cid", scope ]
                           [ (match outline with
                             | Some state ->
                                 Flat_outliner.view ~state
                                   ~library:(Option.exists (fun p -> p.Model.page_is_library) it.page)
                                   ~header:(fun ~source:_ -> Logseq_el.nothing)
                                   ~footer:(fun ~source:_ ~body_spacing:_ ~spacing:_ -> Logseq_el.nothing) ()
                             | None -> Lui_elements.scoped (fun ctx ->
                               keyed ~key:Tree.block_key ~cmp:String.compare
                                 ~source:(Logseq_el.own ctx (Signal.map
                                   (List.map (Editor_state.rendered_block_tree ~scope)) blocks))
                                 ~mount:(Tree.block_row_sig ~scope
                                   ~setup:(Flat_outliner.reference_rows ctx))))
                           ; Lui_elements.scoped (fun ctx ->
                               Editor_state.ensure ctx;
                               Add_button.el ?puuid:it.uuid ~scope
                                 ~previous_blank:(reactive (Add_button.previous_blank ~scope)
                                   blocks (Editor_state.collapse_sig ()))
                                 ~library:(Option.exists
                                   (fun page -> page.Model.page_is_library) it.page)
                                 ~flags:(fun ctx -> Logseq_el.own ctx (Signal.map flags blocks)) ())
                           ]) ] ]
               @ references)) ]) ])

let pane_body st (leaf : L.leaf) =
  let key = Printf.sprintf "pb-%d" leaf.leaf_id in
  let scroller ?virtual_owner ?(all_pages = false) children =
    scroll ?virtual_owner ~key ~orientation:`vertical ~grow:1. ~min_height:0 ~min_width:0
      ~style_class:"scrollbar-spacing ls-pane-scroll"
      ~accessibility_identifier:(reactive
        (fun layout -> Layout_state.scroller_dom_id layout leaf.leaf_id)
        (Signal.value st.Layout_state.layout))
      ~data_attrs:["data-all-pages", string_of_bool all_pages; "tabindex", "-1"] children in
  match leaf.L.payload with
  | L.Home when Option.is_none (Pane_items.find_item leaf.leaf_id) ->
      Lui_elements.scoped (fun ctx ->
        let ms = Runtime.model_signal () in
        let source_repo = Runtime.repo () in
        let current () = Ui_effect.alive ctx.ui_scope && Runtime.repo () = source_repo
          && (Runtime.model ()).Model.journals = [] in
        if current () && Layout_state.main_leaf_id (Runtime.signal_get st.layout) <> leaf.leaf_id then
          Outline_viewport_state.after_attachment ctx (fun () ->
            ignore (Router.pane_journals ~source_repo ~current
              |> Js.Promise.catch (fun error ->
                if current () then Ui_services.log_error ("Journal pane load failed", error);
                Js.Promise.resolve ())));
        let outline = Outline_viewport_state.journal_pane ctx ms
          (Layout_state.editing_scope leaf.leaf_id) in
        scroller ?virtual_owner:(Outline_viewport_state.owner outline)
          [column ~padding_vertical:32 ~margin_left:32 ~margin_right:16 ~min_width:0
             [page_column [Page.journals_view_ms ~outline ms]]])
  | L.Screen All_pages ->
      scroller ~all_pages:true
        [ column ~style_class:"ls-all-pages" ~grow:1. ~min_width:0 ~padding:16
            [ Views_view.view ~kind:Views_state.KAllPages ~owner:(Wire.String "$$$views") ] ]
  | L.Plugin ("logseq.handbook", None) ->
      let open_handbook () = Layout_state.visit_handbook st leaf.leaf_id ~query:"" "" in
      scroller [Help_view.resources ~open_handbook ~shortcuts:true ()]
  | L.Plugin ("logseq.handbook", Some key) ->
      Handbook.pane ~key ~scroller:(fun children -> scroller children)
        ~scroll_id:(fun () -> Layout_state.scroller_dom_id (Runtime.signal_get st.layout) leaf.leaf_id)
        ~visit:(Layout_state.visit_handbook st leaf.leaf_id)
        ~loaded:(fun () -> Layout_state.pane_loaded st leaf.leaf_id)
  | L.Plugin _ when leaf.payload = Core_plugins.picker ->
      let finish = Layout_state.finish_split st leaf.leaf_id in
      Split_picker.view ~leaf:leaf.leaf_id ~choose:(fun payload -> finish (Some payload))
        ~cancel:(fun () -> finish None)
  | L.Plugin (id, _) ->
      (match !Page.webview_view_hook with
       | Some view -> view ~id
       | None -> Pane_plugins.unavailable ())
  | _ -> (
      match Pane_items.find_item leaf.leaf_id with
      | Some it ->
          let node_page = Option.exists (fun page ->
            page.Model.page_is_tag || page.page_is_property) it.page in
          Lui_elements.scoped (fun ctx ->
            let blocks = Option.get (Pane_items.blocks_signal leaf.leaf_id) in
            let outline = Option.map (fun page ->
              Outline_viewport_state.page_pane ctx (Runtime.model_signal ())
                (Layout_state.editing_scope leaf.leaf_id) page blocks) it.page in
            scroller ?virtual_owner:(Option.bind outline Outline_viewport_state.owner)
              [ page_column ~node_page
                  [ column ~key:(key ^ "-doc") ~grow:1.
                      [ document_body st leaf.leaf_id ~outline ~blocks it ] ] ])
      | None ->
          column ~key ~grow:1. ~cross:`center ~main:`center
            [ (if Pane_items.is_loading leaf.leaf_id then spinner []
               else Ui_components.button ~variant:`ghost
                   ~text:(payload_title None leaf.payload)
                   ~on_press:(fun _ -> Layout_state.focus st leaf.leaf_id) []) ])

(* Host-owned content for one stable pane id. Route documents exchange with
   the shell renderer here, while independent documents and registered tools
   render in their own pane. Layout providers receive this as a function so
   they never need to copy or re-resolve pane state. *)
let hosted_pane_content st ~main_content ~frame id =
  Lui_elements.scoped (fun ctx ->
    let source = Pane_items.document ctx st id in
    reactive ~equal:Pane_items.same_document
      (function
        | None -> Logseq_el.nothing
        | Some Pane_items.Route -> frame None main_content
        | Some Pane_items.Loading -> frame None (column ~grow:1. ~cross:`center ~main:`center [spinner []])
        | Some (Pane_items.Pane (leaf, _)) ->
            match leaf.payload with
            | L.Plugin ("logseq.sdk-pane", Some key) ->
                frame None (Plugin_popup_view.pane ~leaf:id ~key ~unavailable:(fun () ->
                  column ~grow:1. ~main:`center ~cross:`center ~padding:16
                    [text ~value:(I18n.t "plugin/pane-unavailable") []]))
            | L.Browser url -> Pane_plugins.view ~frame Browser id url
            | L.Terminal session -> Pane_plugins.view ~frame Terminal id session
            | payload when payload = Core_plugins.chats -> Pane_plugins.view ~frame Chats id ""
            | payload when payload = Core_plugins.cards -> Pane_plugins.view ~frame Flashcards id ""
            | _ -> frame None (pane_body st leaf))
      source)

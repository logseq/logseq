(* A header tab owns a workspace. Each split document has its own editing
   scope and scroll container. The focused pane drives the route. *)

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
  | L.Contents -> t "page/contents"
  | L.Help -> t "nav/help"
  | L.Home -> Dates.today ()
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
  | L.Terminal _ -> "terminal"
  | L.Browser url -> url
  | L.Search q -> if q = "" then t "nav/search" else display_title lookup_title q
  | L.Page name | L.Anchored_page (name, _) | L.Block name | L.Pdf name ->
      (* A UUID route already carries its page title at commit. Avoid
         a second pull and a placeholder on the first frame. *)
      let route_page = match (Runtime.model ()).route_page with
        | Some page when page.page_uuid = Some name && page.page_title <> "" -> Some page
        | _ -> None in
      let is_block = match item, route_page with
        | Some it, _ when it.Sidebar_state.title <> "" -> it.kind = "block"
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
             | Some it, _ when it.Sidebar_state.title <> "" -> it.title
             | _, Some page -> page.page_title
             | _ -> name) in
      let raw = if is_block then block_label raw else raw in
      display_title lookup_title raw
  | L.Plugin (id, _) | L.Sidebar_item id ->
      (match item with
       | Some it when it.Sidebar_state.title <> "" -> it.title
       | _ -> id)

let close_btn ~key ~on_press =
  Ui_components.icon_button ~key ~variant:`ghost ~size:`icon
    ~width:20 ~height:20 ~padding:2 ~corner_radius:4
    ~label:(t "ui/close") ~icon:(`app "x")
    ~foreground:"hsl(var(--muted-foreground))"
    ~on_press:(fun _ -> on_press ()) []

(* tab titles clip to a fixed budget: weighted length with CJK
   counting double — fixed-width clipping rather than measurement *)
let truncate_title title =
  let length = String.length title in
  let rec loop offset columns cut =
    if columns > 40 then String.sub title 0 cut ^ {js|…|js}
    else if offset = length then title
    else
      let next = Edit_model.next_caret_off Editor_state.edit_units title offset in
      let width = if Char.code title.[offset] < 0x80 then 1 else 2 in
      loop next (columns + width) (if columns < 26 then next else cut)
  in
  if length < 21 then title else loop 0 0 0

(* ---------- pane body ---------- *)

let pane_scope = Pane_items.pane_scope

let blocks_body ~key scope (it : Sidebar_state.item) =
  let indented =
    match it.Sidebar_state.uuid, it.Sidebar_state.blocks with
    | Some u, [ b ] -> b.Model.block_uuid = Some u
    | _ -> false
  in
  let has_children =
    if indented then
      match it.Sidebar_state.blocks with
      | [ b ] -> b.Model.block_children <> []
      | _ -> false
    else it.Sidebar_state.blocks <> []
  in
  Ui_components.with_props
    [ Ui_components.Prop.position `relative ]
    (column ~key ~grow:1. ~min_width:0
       ~margin_horizontal:12 ~margin_bottom:20
       ~style_class:"page cp__page-inner-wrap"
       [ Ui_components.with_props
           [ Ui_components.Prop.position `relative
           ; Ui_components.Prop.padding_bottom 32 ]
           (column ~key:("inner-" ^ key) ~gap:16 ~style_class:"page-inner"
              ((match it.Sidebar_state.kind with
                | "page" when it.Sidebar_state.title <> "" ->
                    [ text ~key:("ptitle-" ^ key) ~value:it.Sidebar_state.title
                        ~font_size:"24px" ~font_weight:600 ~padding_horizontal:8 [] ]
                | _ -> [])
               @ (match it.Sidebar_state.breadcrumb, it.Sidebar_state.kind with
                | [], _ -> []
                | crumbs, "block" ->
                    [ row ~key:("crumbs-" ^ key) ~gap:4 ~padding_horizontal:8
                        (List.map (fun c -> text ~key:("c-" ^ c) ~value:c ~font_size:"12px"
                             ~foreground:"hsl(var(--muted-foreground))" []) crumbs) ]
                | _ -> [])
               @ [ box ~key:("pbi-" ^ key)
                     ~style_class:"ls-page-blocks"
                     ~data_attrs:[ ("style", "overflow:hidden") ]
                     [ Ui_components.with_props
                         [ Ui_components.Prop.position `relative ]
                         (box ~key:("pbin-" ^ key)
                            ~style_class:"page-blocks-inner"
                            ~data_attrs:[ ("data-cid", scope) ]
                            (List.map (Tree.block_row ~scope) it.Sidebar_state.blocks
                             @ [ Lui_elements.scoped (fun mount_ctx ->
                                     Editor_state.ensure mount_ctx;
                                     Add_button.el ?puuid:it.Sidebar_state.uuid ~scope
                                       ~previous_blank:
                                         (reactive
                                            (Add_button.previous_blank ~scope it.Sidebar_state.blocks)
                                            (Editor_state.collapse_sig ()))
                                       ~library:
                                         (match it.Sidebar_state.page with
                                          | Some page -> page.Model.page_is_library
                                          | None -> false)
                                       ~flags:(fun ctx ->
                                         Signal.constant ctx.Lui_ui.ui_scheduler
                                           (has_children, indented))
                                       ()) ])) ]
                 ]
               @ (match it.Sidebar_state.kind, it.Sidebar_state.uuid with
                  | "page", Some uuid when it.Sidebar_state.linked_refs <> [] ->
                      [ Page.references_view ~page_uuid:uuid ~has_refs:true () ]
                  | _, Some uuid when it.Sidebar_state.linked_refs <> [] ->
                      [ Page.references_view ~page_uuid:uuid
                          ~has_refs:(it.Sidebar_state.linked_refs <> []) () ]
                  | _ -> []))) ])

let plugin_pane_renderer :
    (string -> string -> string option -> t) ref =
  ref (fun key id _scene ->
    box ~key ~grow:1. ~padding:16
      [ text ~value:("Plugin pane: " ^ id) [] ])

let pane_heading st id (it : Sidebar_state.item) page =
  let pane_scope = Sidebar_state.item_scope it in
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
    | Some item -> item.Sidebar_state.page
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

let pane_body st (leaf : L.leaf) =
  let scope = pane_scope leaf.leaf_id in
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
        let outline = Outline_viewport_state.journal_pane ctx ms ("sidebar-" ^ scope) in
        scroller ?virtual_owner:(Outline_viewport_state.owner outline)
          [column ~padding_vertical:32 ~margin_left:32 ~margin_right:16 ~min_width:0
             [page_column [Page.journals_view_ms ~outline ms]]])
  | L.Screen All_pages ->
      scroller ~all_pages:true
        [ column ~style_class:"ls-all-pages" ~grow:1. ~min_width:0 ~padding:16
            [ Views_view.view ~kind:Views_state.KAllPages ~owner:(Wire.String "$$$views") ] ]
  | L.Plugin (id, scene) ->
      (* the renderer is platform-specific: web installs the sandboxed
         iframe island at startup; native shows the placeholder until
         the island runtime lands there *)
      !plugin_pane_renderer key id scene
  | L.Browser url ->
      box ~key ~grow:1. ~padding:16
        [ text ~value:("Browser pane (native desktop only): " ^ url) [] ]
  | L.Terminal s ->
      box ~key ~grow:1. ~padding:16
        [ text ~value:("Terminal pane (native desktop only): " ^ s) [] ]
  | L.Sidebar_item item_key -> (
      (* passthrough kinds: the legacy items list is the live content
         model — read it reactively instead of the async pane cache, so
         collapse/edits in the entry stay in sync *)
      match !Sidebar_state.st_ref with
      | Some sst -> (
          match
            List.find_opt
              (fun (it : Sidebar_state.item) -> it.Sidebar_state.key = item_key)
              (Runtime.signal_get sst.Sidebar_state.items)
          with
          | Some it ->
              scroll ~key ~orientation:`vertical ~grow:1. ~min_height:0 ~min_width:0
                ~style_class:"scrollbar-spacing"
                ~accessibility_identifier:(Printf.sprintf "pscroll-%d" leaf.leaf_id)
                ~data_attrs:[ ("style", "overscroll-behavior:contain") ]
                [ Lui_elements.scoped (fun ctx ->
                    let blocks =
                      Logseq_el.own ctx
                        (Signal.map
                           (fun (items : Sidebar_state.item list) ->
                             match
                               List.find_opt
                                 (fun (it : Sidebar_state.item) -> it.Sidebar_state.key = item_key)
                                 items
                             with
                             | Some it -> it.Sidebar_state.blocks
                             | None -> [])
                           (Signal.value sst.Sidebar_state.items))
                    in
                    Right_sidebar_view.item_body ~blocks sst 0 it) ]
          | None -> box ~key ~grow:1. [])
      | None -> box ~key ~grow:1. [])
  | _ -> (
      match Pane_items.find_item leaf.leaf_id with
      | Some it ->
          let node_page = Option.exists (fun page ->
            page.Model.page_is_tag || page.page_is_property) it.page in
          scroller
            [ page_column ~node_page [ column ~key:(key ^ "-doc") ~grow:1.
                [ (if it.Sidebar_state.title = "" || Option.is_some it.page then box ~key:(key ^ "-nt") ~height:0 ~display:`none []
                   else
                     text ~key:(key ^ "-doct") ~value:it.Sidebar_state.title
                       ~font_size:"24px" ~font_weight:600
                       ~padding_horizontal:20 ~padding_vertical:8 [])
                ; (match !Sidebar_state.st_ref with
                   | Some sst ->
                       (* panes render the same full item body the legacy
                          sidebar did — properties, object tabs, add button,
                          linked refs, help tables, embedded search cmdk *)
                       Lui_elements.scoped (fun ctx ->
                         let search =
                           if it.Sidebar_state.kind = "search" then
                             Some
                               (Cmdk_view.make_sidebar
                                  ~services:(fun root -> Cmdk_host.services ~root ())
                                  ~is_collapsed:(fun () -> false)
                                  ~query:(Logseq_el.own ctx (Signal.constant ctx.Lui_ui.ui_scheduler it.Sidebar_state.title)) ctx)
                           else None
                         in
                         let blocks =
                           (* natively-mapped pane items never join the
                              legacy items list: their blocks publish into
                              the per-leaf source pane_items registered
                              when the item loaded *)
                           match Pane_items.blocks_signal leaf.leaf_id with
                           | Some sig_ -> Logseq_el.own ctx sig_
                           | None ->
                               Logseq_el.own ctx
                                 (Signal.constant ctx.Lui_ui.ui_scheduler [])
                         in
                         let heading = Option.map (pane_heading st leaf.leaf_id it) it.page in
                         Right_sidebar_view.item_body ?search ?heading ~blocks sst (-leaf.leaf_id) it)
                   | None -> blocks_body ~key:(key ^ "-bd") scope it) ] ] ]
      | None ->
          column ~key ~grow:1. ~cross:`center ~main:`center
            [ (if Pane_items.is_loading leaf.leaf_id then spinner []
               else Ui_components.button ~variant:`ghost
                   ~text:(payload_title None leaf.payload)
                   ~on_press:(fun _ -> Layout_state.focus st leaf.leaf_id) []) ])

(* strip-mode pane card: compact header + content-sized body, capped at
   80% of the viewport height *)
let viewport_height () =
  match Ui_services.dom_viewport_height () with
  | h when h > 0. -> h
  | _ -> 800.

let strip_card st (leaf : L.leaf) ~viewport_h =
  let key = Printf.sprintf "sc-%d" leaf.leaf_id in
  let cap = int_of_float (viewport_h *. 0.8) in
  Ui_components.with_props
    [ Ui_components.Prop.position `relative
    ; Ui_components.Prop.overflow `hidden
    ; Ui_components.Prop.shadow "0 1px 3px rgb(0 0 0 / 0.06)" ]
    (column ~key ~corner_radius:10 ~margin_bottom:6
       ~max_height:cap
       ~border_width:1
       ~border_color:"var(--ls-border-color, hsl(var(--border)))"
       ~background:"var(--ls-primary-background-color, hsl(var(--background)))"
       ~style_class:"sidebar-item content color-level ls-strip-card"
       ~accessibility_identifier:(Printf.sprintf "strip-pane-%d" leaf.leaf_id)
       [ row ~key:(key ^ "-hd") ~height:32 ~min_height:32 ~cross:`center
           ~main:`space_between ~padding_horizontal:8
           ~background:"var(--ls-quaternary-background-color, var(--ls-tertiary-background-color, hsl(var(--secondary))))"
           ~style_class:"sidebar-item-header"
           [ text ~key:(key ^ "-ttl")
               ~value:(payload_title (Pane_items.find_item leaf.leaf_id) leaf.L.payload)
               ~font_size:"13px" ~font_weight:500 []
           ; row ~key:(key ^ "-hd-btns") ~gap:2 ~cross:`center
               [ close_btn ~key:(key ^ "-x")
                   ~on_press:(fun () -> Layout_state.close_strip_leaf st leaf.leaf_id) ] ]
       ; column ~key:(key ^ "-bd") ~grow:1. ~min_height:0
           [ pane_body st leaf ] ])

(* ---------- split workspace ----------

   Every pane is a child of one canvas and keeps its node while it moves.
   Its place comes from the column widths, so opening, closing, reordering
   and resizing never remount a document. *)

let workspace_inset = 6
let header_height = 36

let leaf_title (leaf : L.leaf) =
  payload_title (Pane_items.find_item leaf.leaf_id) leaf.payload

let leaf_icon (leaf : L.leaf) = `app (match leaf.payload with
  | L.Home -> "calendar"
  | L.Screen All_pages -> "files"
  | L.Block _ -> "point"
  | _ -> "file")

let surface = "var(--ls-primary-background-color, hsl(var(--background)))"

(* ---------- pane header ---------- *)

let pane_menu st id =
  let layout = Runtime.signal_get st.Layout_state.layout in
  let item key action = Views_popup.MItem (t key, action) in
  let count = L.leaf_count layout in
  match L.column_index layout id, Ui_services.dom_by_id (Printf.sprintf "pane-%d-grip" id) with
  | Some index, Some anchor ->
      let when_ condition item = if condition then [ item ] else [] in
      Views_popup.show_menu ~anchor
        (when_ (index > 0) (item "ui/move-pane-left" (fun () -> Layout_state.shift_leaf st id (-1)))
        @ when_ (index < count - 1)
            (item "ui/move-pane-right" (fun () -> Layout_state.shift_leaf st id 1))
        @ [ item "ui/move-pane-to-tab" (fun () -> Layout_state.extract_leaf st id)
          ; item "ui/minimize-pane" (fun () -> Layout_state.minimize_leaf st id)
          ; Views_popup.MSep
          ; item "ui/close-pane" (fun () -> Layout_state.close_leaf st id) ])
  | _ -> ()

let pane_grip st id =
  let pressed = ref None in
  let title () = Option.fold ~none:"" ~some:leaf_title
      (L.find_leaf_in (Runtime.signal_get st.Layout_state.layout) id) in
  Ui_components.with_props
    [ Ui_components.Prop.hover_background "var(--lx-gray-04, hsl(var(--accent)))" ]
    (row ~key:"grip" ~accessibility_identifier:(Printf.sprintf "pane-%d-grip" id)
      ~width:22 ~height:24 ~main:`center ~cross:`center ~corner_radius:6 ~shrink:0.
      ~style_class:"ls-pane-grip"
      ~data_attrs:["data-tooltip", t "ui/move-pane"; "aria-label", t "ui/move-pane"]
      ~pointer_capture:true
      ~on_pointer_down:(fun (d : pointer_detail) ->
        if d.button = 0 then pressed := Some (d.x, d.y))
      ~on_pointer_move:(fun (d : pointer_detail) ->
        match !pressed, !Pane_drag.active with
        | _, Some _ -> Pane_drag.move st d.x d.y
        | Some (x, y), None when Float.hypot (d.x -. x) (d.y -. y) > 4. ->
            pressed := None;
            let active = (Runtime.signal_get st.layout).active_ws in
            Pane_drag.start st ~cargo:(Pane id) ~leaf:id ~title:(title ()) ~return_to:active ~partner:active
              ~reveal:(fun ready -> ready ()) ~x:d.x ~y:d.y
        | _ -> ())
      ~on_pointer_up:(fun (d : pointer_detail) ->
        pressed := None;
        if Option.is_some !Pane_drag.active then begin
          Pane_drag.move st d.x d.y;
          Pane_drag.finish st
        end else if d.button = 0 then pane_menu st id)
      ~on_pointer_cancel:(fun _ -> pressed := None; Pane_drag.cancel st)
      [ icon ~name:(`app "grip-vertical") ~point_size:14
          ~foreground:"hsl(var(--muted-foreground))" [] ])

let pane_header st id =
  let layout = Signal.value st.Layout_state.layout in
  let leaf l = L.find_leaf_in l id in
  let control ?disabled key label name action =
    Ui_components.icon_button ~key ~variant:`ghost ~size:`icon
      ~accessibility_identifier:(Printf.sprintf "pane-%d-%s" id key)
      ~width:24 ~height:24 ~min_width:24 ~min_height:24 ~padding:4 ~corner_radius:6
      ~label:(t label) ~tooltip:(t label) ~icon:(`app name) ?disabled_signal:disabled
      ~on_press:(fun _ -> action ()) [] in
  let title l _gen = Option.fold ~none:"" ~some:leaf_title (leaf l) in
  Lui_elements.scoped (fun ctx ->
    let missing stack = Logseq_el.own ctx (Signal.cutoff Bool.equal (Logseq_el.own ctx
      (Signal.map (fun l -> Option.fold ~none:true ~some:(fun leaf -> stack leaf = []) (leaf l))
        layout))) in
    row ~key:"pane-header" ~height:header_height ~min_height:header_height ~gap:2
      ~padding_horizontal:6 ~cross:`center ~style_class:"ls-pane-header"
      ~opacity:(reactive (fun l -> if Layout_state.main_leaf_id l = id then 1. else 0.45) layout)
      ~transition:"opacity 150ms ease"
      [ row ~key:"lead" ~cross:`center ~gap:2 ~grow:1. ~min_width:0 ~style_class:"ls-pane-lead"
          [ pane_grip st id
          ; control ~disabled:(missing (fun (l : L.leaf) -> l.back)) "back" "ui/back" "arrow-left"
              (fun () -> Layout_state.go_back st id)
          ; control ~disabled:(missing (fun (l : L.leaf) -> l.fwd)) "forward" "ui/forward" "arrow-right"
              (fun () -> Layout_state.go_fwd st id)
          ; row ~key:"title" ~grow:1. ~min_width:0 ~height:26 ~cross:`center ~padding_horizontal:6
              ~accessibility_identifier:(Printf.sprintf "pane-%d-title" id)
              ~on_pointer_down:(fun (d : pointer_detail) ->
                if d.button = 0 then Layout_state.focus st id)
              [ text ~value:(reactive title layout (Signal.value st.gen))
                  ~font_size:"0.75rem" ~font_weight:500 ~min_width:0
                  ~truncate:true ~white_space:`nowrap ~text_overflow:`ellipsis [] ] ]
      ; row ~key:"tail" ~cross:`center ~gap:2 ~shrink:0. ~style_class:"ls-pane-tail"
          [ control "minimize" "ui/minimize-pane" "minus" (fun () -> Layout_state.minimize_leaf st id)
          ; control "close" "ui/close-pane" "x" (fun () -> Layout_state.close_leaf st id) ] ])

(* ---------- canvas ---------- *)

type geometry = { width : int; places : (L.id * (int * int)) list }

(* Round shared edges, so neighbors keep one even gap. *)
let alone = Layout_state.single_pane

(* The header and the space around the panes are one surface. *)
let split_background = "var(--ls-secondary-background-color)"
let header_background ms =
  Signal.map (fun layout -> if alone layout then surface else split_background)
    (Signal.value (Layout_state.ensure ms).Layout_state.layout)

let inset layout = if alone layout then 0 else 2 * workspace_inset

let geometry (layout, preview) width =
  let width = max 0 (width - inset layout) in
  let columns = Layout_state.columns layout preview in
  let sizes = Pane_motion.widths ~width:(float width) (List.map snd columns) in
  let round v = int_of_float (Float.round v) in
  let places = List.map2 (fun (id, _) (x, w) -> id, (round x, round (x +. w) - round x))
      columns (Pane_motion.positions sizes) in
  let right = List.fold_left (fun edge (_, (x, w)) -> max edge (x + w)) 0 places in
  { width = max width right; places }

let geometry_signal ctx st =
  let own s = Logseq_el.own ctx s in
  own (Signal.cutoff ( = ) (own (Signal.map2 geometry
    (own (Signal.map2 (fun l p -> l, p)
      (Signal.value st.Layout_state.layout) (Signal.value st.preview)))
    (Signal.value st.canvas_width))))

let measure_canvas st (frame : frame) =
  let width = int_of_float frame.width in
  if width > 0 && width <> Signal.get_state st.Layout_state.canvas_width then
    Signal.set st.canvas_width width

let at_place id pick places element =
  let find g = match List.assoc_opt id g.places with Some p -> pick p | None -> 0, 0 in
  let element = Ui_components.with_props
      [ Ui_components.Prop.position `absolute
      ; Ui_components.Prop.inset_top 0.
      ; Ui_components.Prop.inset_bottom 0. ] element in
  let element = Ui_parts.int_prop Lui_protocol.WidthValue
      ~value:(reactive (fun g -> snd (find g)) places) element in
  Ui_parts.float_prop Lui_protocol.InsetLeft
    ~value:(reactive (fun g -> float (fst (find g))) places) element

let pane_view st ~main_content ~places id =
  let layout = Signal.value st.Layout_state.layout in
  (* A focus change must keep the control under the pointer mounted until click.
     Only route-only screens need to exchange the main renderer on activation. *)
  let content = Lui_elements.scoped (fun ctx ->
    let source = Pane_items.document ctx st id in
    reactive ~equal:Pane_items.same_document
      (function
        | None -> Logseq_el.nothing
        | Some Pane_items.Route -> main_content
        | Some Pane_items.Loading -> column ~grow:1. ~cross:`center ~main:`center [spinner []]
        | Some (Pane_items.Pane (leaf, _)) -> pane_body st leaf)
      source) in
  let carried preview = Option.bind preview (fun p -> p.Layout_state.carried) = Some id in
  Lui_elements.scoped (fun ctx ->
  (* The last pane drops its frame and header, and looks like a page. *)
  let own s = Logseq_el.own ctx s in
  let lone = own (Signal.cutoff Bool.equal (own (Signal.map alone layout))) in
  let framed yes no lone = if lone then no else yes in
  Ui_components.with_props [ Ui_components.Prop.overflow `hidden ]
  (Ui_components.with_signal_props
    [ Ui_components.Prop.s_shadow (own (Signal.map (fun lone ->
        if lone then "none" else "0 1px 3px rgb(0 0 0 / 0.06)") lone)) ]
  (Ui_parts.int_prop Lui_protocol.CornerRadius ~value:(reactive (framed 10 0) lone)
  (Ui_parts.int_prop Lui_protocol.BorderWidth ~value:(reactive (framed 1 0) lone)
  (Ui_parts.class_signal lone (fun lone -> if lone then "ls-lone-pane" else "ls-pane")
    (column ~key:(Printf.sprintf "leaf-%d" id) ~min_height:0
      ~accessibility_identifier:(reactive
        (framed (Printf.sprintf "leaf-%d" id) "single-pane") lone)
      ~border_color:"var(--ls-pane-border, hsl(var(--border)))"
      ~background:surface
      (* The card shows the pane that is being dragged. *)
      ~opacity:(reactive (fun p -> if carried p then 0. else 1.) (Signal.value st.preview))
      ~data_attrs:(reactive (fun l ->
        [ "data-leaf-id", string_of_int id; Pane_driver.pane_attr, string_of_int id
        ; "data-active", string_of_bool (id = Layout_state.main_leaf_id l) ]) layout)
      [ if_ ~test:(reactive not lone) (pane_header st id)
      ; column ~key:"document" ~grow:1. ~min_height:0 ~min_width:0 ~style_class:"ls-pane-document"
          ~on_pointer_down:(fun (d : pointer_detail) -> if d.button = 0 then Layout_state.focus st id)
          ~on_focus_within:(fun focused -> if focused then Layout_state.focus st id)
          [content] ])))))
  |> at_place id Fun.id places)

(* The divider is the gap itself. It shows only a resize cursor, and a
   focus ring for the keyboard. *)
let divider_reach = 3

let pane_divider st ~places id =
  let gap = int_of_float Pane_motion.gap in
  let sizes () = List.map (fun (_, (_, w)) -> float w)
      (geometry (Runtime.signal_get st.Layout_state.layout, None)
        (Signal.get_state st.canvas_width)).places in
  let index () = L.column_index (Runtime.signal_get st.layout) id in
  let grab = ref None in
  let resize sizes index delta =
    match Pane_motion.resize sizes index delta with
    | Pane_motion.Sizes sizes -> Layout_state.set_widths st sizes
    | Collapse column ->
        grab := None;
        Option.iter (fun (leaf : L.leaf) -> Layout_state.minimize_leaf st leaf.leaf_id)
          (List.nth_opt (L.all_leaves (Runtime.signal_get st.layout)) column) in
  let nudge delta = Option.iter (fun index ->
    let sizes = sizes () in
    let pair = List.nth sizes index +. List.nth sizes (index + 1) in
    let a = List.nth sizes index in
    let wanted = Pane_motion.clamp Pane_motion.min_pane (pair -. Pane_motion.min_pane)
        (a +. delta *. pair) in
    resize sizes index (wanted -. a)) (index ()) in
  row ~key:(Printf.sprintf "divider-%d" id) ~style_class:"ls-pane-divider"
    ~accessibility_identifier:(Printf.sprintf "pane-divider-%d" id)
    ~data_attrs:["role", "separator"; "aria-orientation", "vertical"; "tabindex", "0";
                 "aria-label", t "ui/resize-panes"; "aria-controls", Printf.sprintf "leaf-%d" id]
    ~pointer_capture:true
    ~on_navigation_key:(fun (event : navigation_key) -> match event.key with
      | "ArrowLeft" -> nudge (-0.05)
      | "ArrowRight" -> nudge 0.05
      | "Home" -> nudge (-1.)
      | "End" -> nudge 1.
      | "Enter" -> Layout_state.equalize st
      | _ -> ())
    ~on_pointer_down:(fun (d : pointer_detail) ->
      if d.button = 0 then grab := Option.map (fun index -> d.x, index, sizes ()) (index ()))
    ~on_pointer_move:(fun (d : pointer_detail) ->
      Option.iter (fun (x, index, sizes) ->
        resize sizes index (d.x -. x)) !grab)
    ~on_pointer_up:(fun _ -> grab := None)
    ~on_pointer_cancel:(fun _ -> grab := None) []
  |> Ui_parts.string_prop Lui_protocol.AccessibilityLabel ~value:(t "ui/resize-panes")
  |> Ui_components.with_props
      [ Ui_components.Prop.z_index 1
      ; Ui_components.Prop.focus_shadow "inset 0 0 0 2px hsl(var(--ring))" ]
  |> at_place id (fun (x, w) -> x + w - divider_reach, gap + 2 * divider_reach) places

(* Moving frames go under the panes. Documents that a remount replaced play
   out their motion above them. *)
let plates = box ~key:"plates" ~style_class:"ls-pane-plates" ~inert:true []
let actors = box ~key:"actors" ~style_class:"ls-pane-actors" ~inert:true []

let split_canvas st ~main_content =
  Lui_elements.scoped (fun ctx ->
    let own s = Logseq_el.own ctx s in
    let layout = Signal.value st.Layout_state.layout in
    let places = geometry_signal ctx st in
    let ids f = own (Signal.cutoff ( = ) (own (Signal.map f layout))) in
    let leaf_ids l = List.map (fun (leaf : L.leaf) -> leaf.leaf_id) (L.all_leaves l) in
    (* Mount in creation order. Moving a node would drop its scroll offset. *)
    let panes = ids (fun l -> List.sort Int.compare (leaf_ids l)) in
    let dividers = ids (fun l -> match List.rev (leaf_ids l) with
      | _ :: rest -> List.sort Int.compare rest
      | [] -> []) in
    (* The window can shrink around the canvas, and a new pane can grow it. *)
    let reveal_on_resize () =
      let previous = ref 0. in
      fun (frame : frame) ->
        if frame.width <> !previous then begin
          previous := frame.width;
          if !Pane_drag.active = None then
            Layout_state.reveal_pane (Layout_state.main_leaf_id (Runtime.signal_get st.layout))
        end in
    Pane_drag.listen_for_escape ~scope:ctx.ui_scope st;
    Layout_state.persist_when_hidden ~scope:ctx.ui_scope st;
    Ui_services.dom_subscribe_document_event ~scope:ctx.ui_scope "dblclick" (fun event ->
      if Option.is_some (Option.bind event.target (fun el -> el.closest ".ls-pane-divider")) then
        Layout_state.equalize st);
    (* The panes sit directly under the header. *)
    Ui_parts.int_prop Lui_protocol.PaddingBottom ~value:(reactive (fun l -> inset l / 2) layout)
    (Ui_parts.int_prop Lui_protocol.PaddingHorizontal ~value:(reactive (fun l -> inset l / 2) layout)
    (column ~key:"tiling-root" ~grow:1. ~min_width:0 ~min_height:0
      ~style_class:"ls-workspace-split" ~on_frame:(measure_canvas st)
      ~background:split_background
      [ scroll ~key:"pane-scroll" ~orientation:`horizontal ~grow:1. ~min_height:0 ~min_width:0
          ~accessibility_identifier:"workspace-panes"
          ~on_frame:(reveal_on_resize ())
          [ Ui_parts.int_prop Lui_protocol.MinWidth ~value:(reactive (fun g -> g.width) places)
            (Ui_components.with_props [ Ui_components.Prop.position `relative ]
              (column ~grow:1. ~min_height:0 ~on_frame:(reveal_on_resize ())
                ~accessibility_identifier:Pane_driver.canvas_id
                [ plates
                ; keyed ~source:panes ~key:Fun.id ~cmp:Int.compare
                    ~mount:(fun id -> pane_view st ~main_content ~places (Signal.get id))
                ; keyed ~source:dividers ~key:Fun.id ~cmp:Int.compare
                    ~mount:(fun id -> pane_divider st ~places (Signal.get id))
                ; actors ])) ]
      ; Selection_bar.view ~panes:true ~model:(Runtime.model_signal ()) () ])))

(* One page fills the workspace. It steps aside for a tab dragged over it. *)
let single_canvas st ~main_content =
  Lui_elements.scoped (fun ctx ->
    let places = geometry_signal ctx st in
    let layout = Signal.value st.Layout_state.layout in
    let slot before =
      let width g = match g.places with
        | [ id, (_, w); _ ] when before && id = Layout_state.incoming -> w + 5
        | [ _; id, (_, w) ] when not before && id = Layout_state.incoming -> w + 5
        | _ -> 0 in
      Ui_parts.int_prop Lui_protocol.WidthValue ~value:(reactive width places)
        (row ~key:(if before then "slot-left" else "slot-right") ~shrink:0.
          ~background:split_background []) in
    Pane_drag.listen_for_escape ~scope:ctx.ui_scope st;
    Ui_components.with_props [ Ui_components.Prop.position `relative ]
    (row ~key:"single-canvas" ~grow:1. ~min_width:0 ~min_height:0
      ~accessibility_identifier:Pane_driver.canvas_id ~on_frame:(measure_canvas st)
      ~background:split_background
      [ plates
      ; slot true
      ; Ui_components.with_props [ Ui_components.Prop.overflow `hidden ]
        (column ~key:"single-pane" ~grow:1. ~width:0 ~min_width:0 ~min_height:0
          ~accessibility_identifier:"single-pane" ~background:surface
          ~data_attrs:(reactive (fun l ->
            [ Pane_driver.pane_attr, string_of_int (Layout_state.main_leaf_id l) ]) layout)
          [ column ~key:"document" ~grow:1. ~min_height:0 ~min_width:0
              ~style_class:"ls-pane-document" [ main_content ] ])
      ; slot false
      ; actors ]))

(* ---------- header controls ---------- *)

let thumbnail st id =
  let layout = Signal.value st.Layout_state.layout in
  let menu () =
    Option.iter (fun anchor ->
      Views_popup.show_menu ~anchor
        [ Views_popup.MItem (t "ui/restore-pane", fun () -> Layout_state.restore_leaf st id)
        ; MItem (t "ui/move-pane-to-tab", fun () -> Layout_state.extract_leaf st id)
        ; MSep
        ; MItem (t "ui/close-pane", fun () -> Layout_state.close_leaf st id) ])
      (Ui_services.dom_by_id (Pane_driver.thumb_id id)) in
  let badge name = Ui_components.with_props
      [ Ui_components.Prop.position `absolute
      ; Ui_components.Prop.inset_top (-5.)
      ; Ui_components.Prop.inset_left (-5.)
      ; Ui_components.Prop.pointer_enabled false
      ; Ui_components.Prop.shadow "0 0.5px 1.5px rgb(0 0 0 / 0.18)" ]
      (row ~key:"badge" ~width:14 ~height:14 ~corner_radius:4 ~main:`center ~cross:`center
        ~background:surface
        [ icon ~name ~point_size:10 ~foreground:"hsl(var(--muted-foreground))" [] ]) in
  let page title = Ui_components.with_props [ Ui_components.Prop.overflow `hidden ]
      (row ~key:"page" ~width:60 ~height:26 ~padding_horizontal:9 ~padding_vertical:9
        ~corner_radius:4 ~cross:`start
        [ text ~value:title ~font_size:"8px" ~line_height:"10px" ~font_weight:600
            ~white_space:`nowrap ~foreground:"var(--ls-primary-text-color)" [] ]) in
  let button (title, name) = Ui_components.with_props
    [ Ui_components.Prop.position `relative
    ; Ui_components.Prop.shadow "0 1px 3px rgb(0 0 0 / 0.12)" ]
    (Ui_components.button ~key:(Pane_driver.thumb_id id) ~variant:`ghost ~text:""
      ~accessibility_identifier:(Pane_driver.thumb_id id)
      ~width:62 ~height:28 ~min_width:62 ~padding:0 ~corner_radius:5
      ~border_width:1 ~border_color:"hsl(var(--foreground) / 0.1)" ~background:surface
      ~style_class:"ls-pane-thumb" ~label:title ~tooltip:title
      ~on_context_menu:(fun _ -> menu ())
      ~on_press:(fun _ -> Layout_state.restore_leaf st id)
      [ page title; badge name ]) in
  let describe l _gen = Option.fold ~none:("", `app "file")
      ~some:(fun leaf -> leaf_title leaf, leaf_icon leaf) (L.find_leaf_in l id) in
  (* Titles arrive after the pane, without a change to the layout. *)
  Lui_elements.scoped (fun ctx ->
    reactive button (Logseq_el.own ctx (Signal.map2 describe layout (Signal.value st.gen))))

(* Minimized panes wait beside the button that opens new ones. *)
let split_controls ms : t =
  let st = Layout_state.ensure ms in
  Lui_elements.scoped (fun ctx ->
    let own s = Logseq_el.own ctx s in
    let layout = Signal.value st.Layout_state.layout in
    let minimized = own (Signal.cutoff ( = ) (own (Signal.map (fun l ->
      List.map (fun (m : L.minimized) -> m.pane.leaf_id) (L.active l).minimized) layout))) in
    let blocked = own (Signal.cutoff Bool.equal (own (Signal.map (fun l ->
      not (Layout_state.can_split (L.active l))) layout))) in
    row ~key:"split-controls" ~cross:`center ~gap:8 ~shrink:0.
      [ keyed ~source:minimized ~key:Fun.id ~cmp:Int.compare
          ~mount:(fun id -> thumbnail st (Signal.get id))
      ; if_ ~test:(reactive (fun ids -> ids <> []) minimized)
          (box ~key:"split-rule" ~width:1 ~height:16 ~background:"hsl(var(--border))" [])
      ; Ui_components.chrome_button
          (Ui_components.icon_button ~key:"split-add" ~accessibility_identifier:"split-add"
            ~variant:`ghost ~size:`icon ~width:32 ~height:32 ~padding:4 ~corner_radius:6
            ~label:(t "ui/split-right") ~icon:(`app "columns-2") ~disabled_signal:blocked
            ~data_attrs:(["data-tooltip", t "ui/split-right"]
              @ Keymap_data.tooltip_attrs "tabs/split")
            ~on_press:(fun _ -> Layout_state.pick_split st) []) ])

(* ---------- header workspace tabs ---------- *)

let tab_gap = 2

type tab_window = {
  first : int;
  visible : L.workspace list;
  limit : int;
  show_more : bool;
  show_new : bool;
}

type tab_drag = {
  scope : Signal.scope;
  workspace : L.id;
  source : int;
  window : tab_window;
  viewport_width : float;
  origin : float;
  origin_y : float;
  partner : L.id option; (* the tab that a pull out of the strip splits *)
  mutable x : float;
  mutable slots : (float * float * float * float) array option;
}

(* Only the final drop changes the workspace layout. *)
let tab_preview drag slots =
  Tab_reorder.preview ~gap:(float tab_gap) ~source:drag.source
    ~delta:(drag.x -. drag.origin) slots

type tab_gestures = {
  preview : Tab_reorder.preview option Signal.signal;
  width : int option Signal.signal;
  measure : frame -> unit;
  start : L.id -> int -> tab_window -> partner:L.id option -> pointer_detail -> unit;
  move : L.id -> pointer_detail -> unit;
  drop : L.id -> pointer_detail -> unit;
  check_window : tab_window -> unit;
  cancel : unit -> unit;
}

(* Keep the gesture on the strip. Activating an inactive workspace can
   replace its tab's render scope while the pointer is still down. *)
let tab_gestures context st =
  let drag = ref None in
  let preview = Signal.state context.Lui_ui.ui_scheduler None in
  let width = Signal.state context.ui_scheduler None in
  let measured = ref None in
  let publish_width () =
    if !measured <> Signal.get_state width then Signal.set width !measured in
  let cancel () =
    Option.iter (fun d -> Signal.dispose_scope d.scope) !drag;
    drag := None;
    Signal.set preview None;
    publish_width () in
  (* Activation can hide a toolbar button. Keep the measured slots stable
     until release unless the window itself resizes. Ignore pre-mount frames. *)
  let measure (frame : frame) =
    if frame.width > 0. then begin
      measured := Some (int_of_float frame.width);
      match !drag with
      | Some d when d.viewport_width <> Ui_services.dom_viewport_width () -> cancel ()
      | Some _ -> ()
      | None -> publish_width ()
    end in
  let check_window window =
    let same_tab (a : L.workspace) (b : L.workspace) = a.ws_id = b.ws_id in
    match !drag with
    | Some d when d.window.first <> window.first
               || not (List.equal same_tab d.window.visible window.visible) -> cancel ()
    | _ -> () in
  let show d slots = Signal.set preview (Some (tab_preview d slots)) in
  let start workspace source (window : tab_window) ~partner (pointer : pointer_detail) =
    let origin = pointer.x in
    if Option.is_some !drag then cancel ();
    let scope = Signal.child_scope "tab-drag" context.ui_scope in
    let d = { scope; workspace; source; window; origin; origin_y = pointer.y; partner;
              x = origin; slots = None;
              viewport_width = Ui_services.dom_viewport_width () } in
    drag := Some d;
    let measure (w : L.workspace) =
      Ui_services.dom_measure_rect (Printf.sprintf "ws-%d" w.ws_id) in
    Ui_effect.task ~scope (Ui_task.all (Array.of_list (List.map measure window.visible)))
      ~ok:(fun slots ->
        d.slots <- Some slots;
        if d.x <> d.origin then show d slots)
      ~error:(fun _ -> cancel ()) in
  let pull_distance = 26. in
  let move workspace (pointer : pointer_detail) =
    if Option.is_some !Pane_drag.active then Pane_drag.move st pointer.x pointer.y else
    match !drag with
    | Some { workspace = ws; origin_y; partner = Some partner; _ }
      when ws = workspace && Float.abs (pointer.y -. origin_y) > pull_distance ->
        cancel ();
        let layout = Runtime.signal_get st.Layout_state.layout in
        Option.iter (fun (w : L.workspace) ->
          Option.iter (fun leaf ->
            Pane_drag.start st ~cargo:(Tab ws) ~leaf:w.focus ~title:(leaf_title leaf)
              ~return_to:ws ~partner ~x:pointer.x ~y:pointer.y ~reveal:(fun ready ->
                let switch l = L.switch_workspace l partner in
                !Layout_state.prepare (switch layout) (fun () ->
                  if Option.is_some !Pane_drag.active then begin
                    (Pane_driver.current ()).transition Cut
                      (fun () -> Layout_state.commit st switch);
                    ready ()
                  end)))
            (L.find_leaf w.focus w.root))
          (List.find_opt (fun (w : L.workspace) -> w.ws_id = ws) layout.workspaces)
    | Some d when d.workspace = workspace ->
        d.x <- pointer.x;
        Option.iter (show d) d.slots
    | _ -> () in
  let drop workspace (pointer : pointer_detail) =
    if Option.is_some !Pane_drag.active then begin
      Pane_drag.move st pointer.x pointer.y;
      Pane_drag.finish st
    end else
    match !drag with
    | Some d when d.workspace = workspace ->
        d.x <- pointer.x;
        cancel ();
        Option.iter (fun slots ->
          let p = tab_preview d slots in
          if p.Tab_reorder.from_index <> p.to_index then begin
            let layout = Runtime.signal_get st.Layout_state.layout in
            let others = List.filter (fun (w : L.workspace) -> w.ws_id <> workspace)
                layout.L.workspaces in
            let before = match List.nth_opt others (d.window.first + p.to_index) with
              | Some tab -> tab.ws_id | None -> -1 in
            Layout_state.reorder_workspace st workspace before
          end) d.slots
    | _ -> () in
  { preview = Signal.value preview; width = Signal.value width; measure;
    start; move; drop; check_window; cancel }

let hover_opacity context hover =
  let target over = if over then 1. else 0. in
  if Ui_services.env_css_animations () then Logseq_el.own context (Signal.map target hover)
  else Ui_effect.transition_progress context ~duration_ms:140 ~target hover

let is_split = Layout_state.is_split

let workspace_label (w : L.workspace) =
  String.concat {js| · |js} (List.map leaf_title (L.workspace_leaves w))

let open_workspace_menu st ws_id =
  let layout = Runtime.signal_get st.Layout_state.layout in
  let active = ws_id = layout.L.active_ws in
  let item key action = Views_popup.MItem (t key, action) in
  let actions = match List.find_opt (fun (w : L.workspace) -> w.ws_id = ws_id) layout.workspaces with
    | Some w ->
        let split =
          if active && Layout_state.can_split w then
            [item "ui/split-right" (fun () -> Layout_state.pick_split st)]
          else if Layout_state.joinable layout ws_id then
            [item "ui/open-as-split" (fun () -> Layout_state.join_workspace st ws_id)]
          else [] in
        let separate = if is_split w then
            [item "ui/separate-tabs" (fun () -> Layout_state.separate_workspace st ws_id)]
          else [] in
        let close = if List.length layout.workspaces < 2 then [] else
            [Views_popup.MSep; item "ui/close-tab" (fun () -> Layout_state.close_workspace st ws_id)] in
        (match split @ separate @ close with
         | Views_popup.MSep :: rest -> rest
         | items -> items)
    | None -> [] in
  match Ui_services.dom_by_id (Printf.sprintf "ws-%d" ws_id), actions with
  | Some anchor, _ :: _ -> Views_popup.show_menu ~anchor actions
  | _ -> ()

(* A pulled-out tab joins the tab it was picked up over. An active tab
   has no page under it, so it joins its opener or its nearest neighbor. *)
let drag_partner st (w : L.workspace) =
  let layout = Runtime.signal_get st.Layout_state.layout in
  let accepts (other : L.workspace) = other.ws_id <> w.ws_id && Layout_state.can_split other in
  if List.length (L.workspace_leaves w) > 1 || w.floating <> [] || not (Layout_state.can_split w)
  then None
  else
    let active = L.active layout in
    if accepts active then Some active.ws_id
    else
      let index = Option.value ~default:0
          (List.find_index (fun (o : L.workspace) -> o.ws_id = w.ws_id) layout.workspaces) in
      let distance i (o : L.workspace) =
        if Some o.ws_id = w.opener then 0 else 2 * abs (i - index) - (if i < index then 1 else 0) in
      List.mapi (fun i o -> distance i o, o) layout.workspaces
      |> List.filter (fun (_, o) -> accepts o)
      |> List.sort (fun (a, _) (b, _) -> Int.compare a b)
      |> function (_, o) :: _ -> Some o.ws_id | [] -> None

let workspace_tab st (w : L.workspace) ~active ~closable ~hovered_tab
    ~window ~gestures index =
  let key = Printf.sprintf "ws-%d" w.ws_id in
  let label = workspace_label w in
  let paired = is_split w in
  Lui_elements.scoped (fun context ->
    let hover = Logseq_el.own context
      (Signal.map (( = ) (Some w.ws_id)) (Signal.value hovered_tab)) in
    let surface =
      if active then "var(--lx-active-tab-bg)"
      else "var(--lx-gray-04)" in
    let opacity = hover_opacity context hover in
    (* Fade a solid fill with the close affordance. Interpolating from
       transparent black darkens the surface halfway through the fade. *)
    let background =
      if active then Logseq_el.nothing else
        Ui_components.with_props
          [ Ui_components.Prop.position `absolute
          ; Ui_components.Prop.inset_top 0.
          ; Ui_components.Prop.inset_bottom 0.
          ; Ui_components.Prop.inset_left 0.
          ; Ui_components.Prop.inset_right 0.
          ; Ui_components.Prop.pointer_enabled false ]
          (box ~key:"hover" ~inert:true ~corner_radius:13 ~background:surface
             ~opacity:(reactive Fun.id opacity) ~transition:"opacity 140ms ease-out" [])
    in
    Ui_components.with_props
      [ Ui_components.Prop.overflow `hidden
      ; Ui_components.Prop.position `relative ]
      (row ~key ~accessibility_identifier:key
         ~cross:`center ~height:26 ~padding_horizontal:10 ~corner_radius:13
         ~border_width:1
         ~border_color:(if active then "var(--lx-active-tab-border)" else "hsl(var(--foreground) / 0.09)")
         ~max_width:window.limit ~shrink:0. ~min_width:48
         ~data_attrs:["data-tooltip", label; "data-workspace-id", string_of_int w.ws_id;
                      "tabindex", "-1"; "aria-current", (if active then "page" else "false")]
         ~background:(if active then surface else "transparent")
         ~on_pointer_enter:(fun _ -> Signal.set hovered_tab (Some w.ws_id))
         ~on_pointer_leave:(fun _ ->
           Signal.update hovered_tab (fun id -> if id = Some w.ws_id then None else id))
         [ background
         ; (* the drag/activation surface is its own row: the close button
              must stay OUTSIDE it, because the capture row retargets the
              whole pointer sequence to itself and the button's press would
              never complete *)
           Ui_components.with_props [Ui_components.Prop.position `relative]
           (row ~key:"drag" ~grow:1. ~cross:`center ~min_width:0
             ~gap:(if paired then 4 else 0)
             ~pointer_capture:true
             ~on_pointer_down:(fun (d : pointer_detail) ->
               if d.button = 0 then begin
                 (* activation on down is the Rex feel: a background tab
                    springs forward immediately and the drag can continue *)
                 let partner = drag_partner st w in
                 if not active then Layout_state.switch_workspace st w.ws_id;
                 gestures.start w.ws_id index window ~partner d
               end)
             ~on_pointer_move:(fun (d : pointer_detail) -> gestures.move w.ws_id d)
             ~on_pointer_up:(fun (d : pointer_detail) ->
               if d.button = 0 then gestures.drop w.ws_id d)
             ~on_pointer_cancel:(fun _ -> gestures.cancel (); Pane_drag.cancel st)
             [ (if not paired then Logseq_el.nothing else
                  icon ~key:"pair" ~name:(`app "columns-2") ~point_size:12
                    ~foreground:"hsl(var(--muted-foreground))" [])
             ; text ~key:"t" ~value:(truncate_title label) ~grow:1.
                 ~font_size:"0.75rem" ~line_height:"1.125rem" ~white_space:`nowrap
                 ~truncate:true ~min_width:0 ~text_overflow:`ellipsis
                 ~transition:"color 180ms ease-out"
                 ~foreground:"var(--ls-primary-text-color)"
                 []
             ])
         ; (if not closable then Logseq_el.nothing else
              (* Overlay the title edge so hover never moves another tab.
                 Keep the control mounted for both directions of the fade. *)
              Ui_components.with_props
                [ Ui_components.Prop.position `absolute
                ; Ui_components.Prop.inset_right 2.
                ; Ui_components.Prop.inset_top 4. ]
                (box ~key:"wxw" ~width:18 ~height:16 ~main:`center ~cross:`center
                   ~background:surface
                   ~inert:(reactive not hover)
                   ~opacity:(reactive Fun.id opacity)
                   ~transition:"opacity 140ms ease-out"
                   [ Ui_components.with_props
                       [ Ui_components.Prop.position `absolute
                       ; Ui_components.Prop.inset_right 18.
                       ; Ui_components.Prop.pointer_enabled false ]
                       (box ~inert:true ~width:12 ~height:16
                          ~background:("linear-gradient(90deg, transparent, " ^ surface ^ ")") [])
                   ; Ui_components.with_props [Ui_components.Prop.position `relative]
                     (Ui_components.button ~key:"wx" ~variant:`ghost ~text:""
                       ~accessibility_identifier:(key ^ "-close")
                       ~label:(t "ui/close-tab") ~tooltip:(t "ui/close-tab")
                       ~padding:0 ~width:16 ~height:16 ~min_width:16 ~min_height:16
                       ~main:`center ~cross:`center ~corner_radius:8
                       ~on_press:(fun _ -> Layout_state.close_workspace st w.ws_id)
                       [ icon ~key:"wxi" ~name:(`app "x") ~point_size:13
                           ~foreground:"hsl(var(--muted-foreground))" [] ]) ])) ])
    |> Tab_reorder.motion ~animate_idle_layout:false
         (Signal.constant context.Lui_ui.ui_scheduler index) gestures.preview)

let workspace_menu st layout dismiss =
  let row_height = 32 in
  let item (w : L.workspace) =
    let key = Printf.sprintf "ws-item-%d" w.ws_id in
    let title = workspace_label w in
    Ui_components.menu_item ~key ~accessibility_identifier:key ~text:title
      ~selection_placement:`leading ~checked:(w.ws_id = layout.L.active_ws)
      ~style_class:"ui__dropdown-menu-item" ~height:row_height
      ~on_press:(fun _ -> dismiss (); Layout_state.switch_workspace st w.ws_id) [] in
  Ui_components.menu_surface
    (popover ~key:"ws-list" ~role:`menu ~min_width:220 ~max_width:360
       ~target:(Anchor { source = Target "ws-more"; side = `below;
                         align = `end_; offset = 4.; align_offset = 0. })
       ~on_dismiss:dismiss ~transition:Ui_components.popover_transition
       [ scroll ~orientation:`vertical ~max_height:(11 * row_height)
           [ column (List.map item layout.L.workspaces) ] ])

let strip_padding = 4
let control_size = 20

(* Reserve buttons before dividing the available width. Until the first
   frame arrives only mount the active tab. *)
let tab_window (layout : L.t) width previous =
  let total = List.length layout.workspaces in
  let active = List.find_index (fun (w : L.workspace) -> w.ws_id = layout.active_ws)
      layout.workspaces |> Option.get in
  let minimum = 92 + tab_gap in
  let control = control_size + tab_gap in
  let count, limit, show_more, show_new = match width with
    | None -> 1, 180, false, true
    | Some width ->
        let room = width - 2 * strip_padding + tab_gap in
        let overflow = total * minimum + control > room in
        let available = room - (if overflow then 2 else 1) * control in
        let count = min total (max 0 (available / minimum)) in
        let limit = if count = 0 then 180 else min 180 (available / count - tab_gap) in
        count, limit, overflow && room >= 2 * control, available >= 0 in
  (* Move the window only as far as needed to reveal the active tab. *)
  let first = min (total - count) (max (active - count + 1) (min active previous)) in
  { first; visible = List.take count (List.drop first layout.workspaces);
    limit; show_more; show_new }

let main_tab_strip ms : t =
  let st = Layout_state.ensure ms in
  Lui_elements.scoped (fun context ->
    let scheduler = context.Lui_ui.ui_scheduler in
    let tab_action (ev : Ui_services.ev) action =
      if not ev.default_prevented then
        let tab = Option.bind ev.target (fun el -> el.closest "[data-workspace-id]") in
        Option.iter (fun id ->
          ev.prevent_default ();
          action st (int_of_string id))
          (Option.bind tab (fun el -> el.Ui_services.attr "data-workspace-id")) in
    let listen = Ui_services.dom_subscribe_document_event ~scope:context.Lui_ui.ui_scope in
    listen "auxclick" (fun ev ->
      if ev.button = 1 then tab_action ev Layout_state.close_workspace);
    listen ~capture:true "contextmenu" (fun ev -> tab_action ev open_workspace_menu);
    let journals = Logseq_el.own context (Signal.cutoff Bool.equal
      (Logseq_el.own context (Signal.map (fun (model : Model.t) ->
        match model.route with Model.Home | Model.Journals -> true | _ -> false) ms))) in
    let gestures = tab_gestures context st in
    let hovered_tab = Signal.state scheduler None in
    let menu = Signal.state scheduler false in
    let dismiss () = Signal.set menu false in
    let start = ref 0 in
    let window = Logseq_el.own context (Signal.map2 (fun layout width ->
      let window = tab_window layout width !start in
      gestures.check_window window;
      start := window.first;
      layout, window)
      (Signal.value st.Layout_state.layout) gestures.width) in
    let new_tab () =
      Ui_components.icon_button ~key:"ws-new" ~accessibility_identifier:"ws-new"
        ~variant:`ghost ~size:`icon
        ~width:control_size ~height:control_size ~padding:2 ~corner_radius:4
        ~label:(t "ui/new-tab") ~icon:(`app "plus")
        ~on_press:(fun _ -> Layout_state.new_workspace st) []
      |> Ui_components.chrome_button in
    let more layout =
      [ Ui_components.icon_button ~key:"ws-more" ~accessibility_identifier:"ws-more"
          ~variant:`ghost ~size:`icon ~width:control_size ~height:control_size
          ~padding:2 ~corner_radius:4 ~label:(t "header/more") ~icon:(`app "chevron-down")
          ~on_press:(fun _ -> Signal.update menu not) []
        |> Ui_components.chrome_button
      ; reactive (fun show -> if show then workspace_menu st layout dismiss
          else Logseq_el.nothing) (Signal.value menu) ] in
    row ~key:"ws-strip" ~height:32 ~min_height:32 ~cross:`center ~min_width:0
      ~grow:1. ~width:0 ~on_frame:gestures.measure ~style_class:"ls-tab-strip"
      [ reactive (fun (layout, window) _gen on_journals ->
          let closable = List.length layout.L.workspaces > 1 in
          let active = L.active layout in
          let solitary_journals =
            on_journals && not closable && not (is_split active) && Layout_state.can_split active in
          let items =
            if solitary_journals then []
            else
              let tab index (w : L.workspace) =
                workspace_tab st w ~gestures ~window index
                  ~closable ~hovered_tab ~active:(w.ws_id = layout.active_ws) in
              List.mapi tab window.visible
              @ (if window.show_new then [new_tab ()] else [])
              @ (if window.show_more then more layout else [])
          in
          row ~key:"ws-items" ~cross:`center ~gap:tab_gap ~padding_horizontal:strip_padding ~min_width:0
            items)
          window (Signal.value st.Layout_state.gen) journals ])

let render ms ~main_content : t =
  let st = Layout_state.ensure ms in
  Pane_items.init st;
  let split l = L.tiled (L.active l) in
  reactive ~equal:(fun a b -> split a = split b)
    (fun l -> if split l then split_canvas st ~main_content else single_canvas st ~main_content)
    (Signal.value st.Layout_state.layout)

(* the strip dock content — chrome mounts this inside the right dock.
   Leaves render newest-first, matching the legacy right sidebar's
   cons ordering *)
let render_strip st : t =
  reactive
    (fun (layout : L.t) _gen ->
      let vh = viewport_height () in
      let cards =
        List.map (fun (leaf : L.leaf) -> strip_card st leaf ~viewport_h:vh) layout.L.strip
      in
      column ~key:"strip-wrap" ~grow:1. ~min_height:0
        [ scroll ~key:"strip-scroll" ~orientation:`vertical ~grow:1. ~min_height:0
            ~style_class:"cp__right-sidebar-scrollable scrollbar-spacing"
            ~data_attrs:[ ("style", "overscroll-behavior:contain") ]
            [ Ui_components.with_props [ Ui_components.Prop.padding_bottom 96 ]
                (column ~key:"strip-items" ~padding_horizontal:0 ~padding_vertical:0 ~gap:0 cards) ] ])
    (Signal.value st.Layout_state.layout)
    (Signal.value st.Layout_state.gen)

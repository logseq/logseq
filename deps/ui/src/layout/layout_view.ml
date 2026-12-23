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
  | L.Page name | L.Anchored_page (name, _) | L.Block name ->
      let raw = match item with
        | Some it when it.Sidebar_state.title <> "" ->
            if it.kind = "block" then block_label it.title else it.title
        | _ ->
            (* A UUID route already carries its page title at commit. Avoid
               a second pull and a placeholder on the first frame. *)
            (match (Runtime.model ()).route_page with
             | Some page when page.page_uuid = Some name && page.page_title <> "" ->
                 (match page.page_blocks with
                  | root :: _ when root.block_uuid = Some name -> block_label page.page_title
                  | _ -> page.page_title)
             | _ -> name) in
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
  column ~margin_top:24 ~margin_bottom:8
    [ reactive ~equal:(fun (a, l) (b, r) -> editing a l = editing b r)
        (fun m layout ->
          Page.page_title_el ~pane_scope { m with Model.editing_title = editing m layout } page)
        (Runtime.model_signal ()) (Signal.value st.Layout_state.layout) ]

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
             [Page.journals_view_ms ~outline ms; Selection_bar.view ~model:ms ()]])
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
          scroller
            [ column ~key:(key ^ "-doc") ~grow:1.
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
                   | None -> blocks_body ~key:(key ^ "-bd") scope it) ] ]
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

(* ---------- split workspace ---------- *)

let pane_header st ~active ~can_split ~paired ~minimized ~compact (leaf : L.leaf) =
  let id = leaf.leaf_id in
  let title = payload_title (Pane_items.find_item id) leaf.payload in
  let control ?(disabled = false) ?style_class key label name action =
    Ui_components.icon_button ~key ?style_class ~variant:`ghost ~size:`icon
      ~accessibility_identifier:(Printf.sprintf "pane-%d-%s" id key)
      ~width:24 ~height:24 ~min_width:24 ~min_height:24 ~padding:4 ~corner_radius:6
      ~label ~tooltip:label ~icon:(`app name) ~disabled
      ~on_press:(fun _ -> action ()) []
  in
  row ~key:"pane-header" ~height:34 ~min_height:34 ~gap:2 ~padding_horizontal:6
    ~cross:`center ~opacity:(if active then 1. else 0.65)
    [ control ~disabled:(leaf.back = []) "back" (t "ui/back") "arrow-left"
        (fun () -> Layout_state.go_back st id)
    ; control ~disabled:(leaf.fwd = []) "forward" (t "ui/forward") "arrow-right"
        (fun () -> Layout_state.go_fwd st id)
    ; Ui_components.button ~key:"title" ~text:"" ~variant:`ghost ~grow:1. ~min_width:0
        ~accessibility_identifier:(Printf.sprintf "pane-%d-title" id)
        ~height:26 ~padding:2 ~label:title ~tooltip:title
        ~on_press:(fun _ -> Layout_state.focus st id)
        [ text ~value:title ~font_size:"0.75rem" ~font_weight:500 ~min_width:0
            ~truncate:true ~white_space:`nowrap ~text_overflow:`ellipsis [] ]
    ; (if not paired then Logseq_el.nothing
       else if compact && not minimized then
         let other = List.find (fun (other : L.leaf) -> other.leaf_id <> id)
             (L.all_leaves (Runtime.signal_get st.Layout_state.layout)) in
         let label = payload_title (Pane_items.find_item other.leaf_id) other.payload in
         Ui_components.button ~key:"switch" ~variant:`ghost ~text:""
           ~accessibility_identifier:(Printf.sprintf "pane-%d-switch" id)
           ~label:(t "ui/switch-pane") ~tooltip:label ~grow:1. ~min_width:0 ~height:26 ~padding:2
           ~on_press:(fun _ -> Layout_state.switch_pane st)
           [ text ~value:label ~font_size:"0.75rem" ~min_width:0
               ~truncate:true ~white_space:`nowrap ~text_overflow:`ellipsis [] ]
       else if minimized then
         control "restore" (t "ui/restore-pane") "layout-columns"
           (fun () -> Layout_state.restore_split st)
       else
         control "minimize" (t "ui/minimize-pane") "minus"
           (fun () -> Layout_state.minimize_leaf st id))
    ; (if can_split && Layout_state.splittable leaf then
         control ~style_class:"ls-split-picker-trigger" "split" (t "ui/split-right") "columns-2" (fun () -> Layout_state.split_right ~leaf_id:id st)
       else Logseq_el.nothing)
    ; control "close" (t "ui/close-pane") "x" (fun () -> Layout_state.close_leaf st id)
    ]

let min_pane = 320
let split_gap = 6
let workspace_inset = 6

let pane_view st ~main_content ~paired ~minimized ~compact (leaf : L.leaf) =
  let id = leaf.leaf_id in
  let key = Printf.sprintf "leaf-%d" id in
  let layout = Signal.value st.Layout_state.layout in
  let active l = id = Layout_state.main_leaf_id l in
  let can_split l = Layout_state.can_split (L.active l) in
  let header =
    let equal (a, gen) (b, gen') =
      gen = gen' && active a = active b && can_split a = can_split b &&
      match L.find_leaf_in a id, L.find_leaf_in b id with
      | Some a, Some b -> a.payload = b.payload && a.back == b.back && a.fwd == b.fwd
      | _ -> false in
    reactive ~equal (fun l _gen ->
      match L.find_leaf_in l id with
      | Some leaf -> pane_header st ~active:(active l) ~can_split:(can_split l) ~paired ~minimized ~compact leaf
      | None -> Logseq_el.nothing)
      layout (Signal.value st.gen) in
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
  Ui_components.with_props
    [ Ui_components.Prop.overflow `hidden
    ; Ui_components.Prop.shadow "0 1px 3px rgb(0 0 0 / 0.06)" ]
    (column ~key ~min_height:0 ~min_width:(if compact then 0 else min_pane) ~grow:1.
       ~style_class:"ls-pane" ~accessibility_identifier:key
       ~corner_radius:10 ~border_width:1
       ~border_color:"var(--ls-pane-border, hsl(var(--border)))"
       ~background:"var(--ls-primary-background-color, hsl(var(--background)))"
       ~data_attrs:(reactive (fun l ->
         ["data-leaf-id", string_of_int id; "data-active", string_of_bool (active l)]) layout)
       [ header
       ; column ~key:"document" ~grow:1. ~min_height:0 ~min_width:0
           ~on_pointer_down:(fun (d : pointer_detail) -> if d.button = 0 then Layout_state.focus st id)
           ~on_focus_within:(fun focused -> if focused then Layout_state.focus st id)
           [content] ])

let rec minimum_width = function
  | L.Leaf _ -> min_pane
  | L.Split { dir = L.H; a; b; _ } -> minimum_width a + split_gap + minimum_width b
  | L.Split { dir = L.V; a; b; _ } -> max (minimum_width a) (minimum_width b)

let split_span width = float_of_int (max (2 * min_pane) (width - split_gap))

(* Native split handles are hit regions without keyboard focus. Keep a
   real control between the panes, sharing the web sizing constraints. *)
let native_split st ~key ~split_id ~primary ~width ~sizing ~resize ~measure left right =
  let layout = Signal.value st.Layout_state.layout in
  let pane share child =
    Ui_parts.float_prop Lui_protocol.GrowValue
      ~value:(reactive (fun l w -> share (sizing l w)) layout width)
      (column ~width:0 ~min_height:0 [child]) in
  let current () = sizing (Signal.get layout) (Signal.get width) in
  let navigate (event : navigation_key) =
    match event.key with
    | "ArrowLeft" -> resize (current () -. 0.05)
    | "ArrowRight" -> resize (current () +. 0.05)
    | "Home" -> resize 0.
    | "End" -> resize 1.
    | "Enter" -> Option.iter (Layout_state.minimize_leaf st) primary
    | _ -> () in
  let grab = ref None in
  let move (d : pointer_detail) =
    Option.iter (fun (x, ratio) ->
      resize (ratio +. (d.x -. x) /. split_span (Signal.get width))) !grab in
  let identifier = match primary with
    | Some _ -> "workspace-divider"
    | None -> Printf.sprintf "workspace-divider-%d" split_id in
  let handle =
    row ~key:"divider" ~accessibility_identifier:identifier
      ~width:(2 * split_gap) ~shrink:0. ~margin_left:(-split_gap / 2) ~margin_right:(-split_gap / 2)
      ~data_attrs:["role", "separator"; "aria-orientation", "vertical"]
      ~pointer_capture:true ~on_navigation_key:navigate
      ~on_pointer_down:(fun (d : pointer_detail) ->
        if d.button = 0 then grab := Some (d.x, current ()))
      ~on_pointer_move:move
      ~on_pointer_up:(fun _ -> grab := None)
      ~on_pointer_cancel:(fun _ -> grab := None) []
    |> Ui_parts.string_prop Lui_protocol.AccessibilityLabel ~value:(t "ui/resize-panes")
    |> Ui_components.with_props
      [ Ui_components.Prop.z_index 1
      ; Ui_components.Prop.focus_shadow "inset 0 0 0 2px hsl(var(--ring))" ] in
  row ~key ~grow:1. ~min_height:0 ~style_class:"ls-workspace-split" ~on_frame:measure
    [ pane Fun.id left; handle; pane (fun ratio -> 1. -. ratio) right ]

let rec render_node st ~paired ~pane node : t =
  match node with
  | L.Leaf leaf -> pane leaf
  | L.Split s ->
      let render = render_node st ~paired:false ~pane in
      match s.dir with
      | L.H -> Lui_elements.scoped (fun ctx ->
          (* Each divider owns only its subtree's width. A resize of an
             ancestor must leave room for all the columns on either side. *)
          let left = minimum_width s.a and right = minimum_width s.b in
          let measured = Signal.state ctx.Lui_ui.ui_scheduler 0 in
          let width = Signal.value measured in
          let measure (frame : frame) = Signal.set measured (int_of_float frame.width) in
          let constrain w ratio =
            if w = 0 then ratio else
            let span = float (max (left + right) (w - split_gap)) in
            Float.max (float left /. span) (Float.min (1. -. float right /. span) ratio) in
          let rec ratio = function
            | L.Leaf _ -> None
            | L.Split sp when sp.split_id = s.split_id -> Some sp.ratio
            | L.Split sp -> (match ratio sp.a with None -> ratio sp.b | r -> r) in
          let sizing layout w =
            constrain w (Option.value (ratio (L.active layout).root) ~default:s.ratio) in
          let resize ratio = Layout_state.set_ratio st s.split_id (constrain (Signal.get width) ratio) in
          let key = Printf.sprintf "sp-%d" s.split_id in
          if Platform.desktop then
            let primary = match s.a with L.Leaf a when paired -> Some a.leaf_id | _ -> None in
            native_split st ~key ~split_id:s.split_id ~primary ~width ~sizing ~resize ~measure
              (render s.a) (render s.b)
          else
            let fraction l w = Fraction (sizing l w) in
            split ~key ~grow:1. ~min_width:(left + split_gap + right) ~min_height:0 ~on_frame:measure
              ~gap:split_gap ~resize_handle_width:12 ~resize_handle_offset:0.5
              ~label:(t "ui/resize-panes") ~style_class:"ls-workspace-split"
              ~sizing:(reactive fraction (Signal.value st.Layout_state.layout) width)
              ~on_appear:(fun () -> if paired then Layout_state.identify_divider st)
              ~on_resize:resize (render s.a) (render s.b))
      | L.V ->
          column ~key:(Printf.sprintf "vsp-%d" s.split_id) ~grow:1. ~min_height:0
            [ column ~key:"va" ~grow:s.ratio ~min_height:0 [ render s.a ]
            ; column ~key:"vb" ~grow:(1. -. s.ratio) ~min_height:0 [ render s.b ] ]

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
  start : L.id -> int -> tab_window -> float -> unit;
  move : L.id -> float -> unit;
  drop : L.id -> float -> unit;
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
  let start workspace source (window : tab_window) origin =
    if Option.is_some !drag then cancel ();
    let scope = Signal.child_scope "tab-drag" context.ui_scope in
    let d = { scope; workspace; source; window; origin; x = origin; slots = None;
              viewport_width = Ui_services.dom_viewport_width () } in
    drag := Some d;
    let measure (w : L.workspace) =
      Ui_services.dom_measure_rect (Printf.sprintf "ws-%d" w.ws_id) in
    Ui_effect.task ~scope (Ui_task.all (Array.of_list (List.map measure window.visible)))
      ~ok:(fun slots ->
        d.slots <- Some slots;
        if d.x <> d.origin then show d slots)
      ~error:(fun _ -> cancel ()) in
  let move workspace x =
    match !drag with
    | Some d when d.workspace = workspace ->
        d.x <- x;
        Option.iter (show d) d.slots
    | _ -> () in
  let drop workspace x =
    match !drag with
    | Some d when d.workspace = workspace ->
        d.x <- x;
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

let leaf_title (leaf : L.leaf) =
  payload_title (Pane_items.find_item leaf.leaf_id) leaf.payload

let is_split (w : L.workspace) =
  match w.root with L.Split _ -> true | L.Leaf _ -> false

let workspace_label (w : L.workspace) =
  String.concat " / " (List.map leaf_title (L.leaves w.root))

let open_workspace_menu st ws_id =
  let layout = Runtime.signal_get st.Layout_state.layout in
  let active = ws_id = layout.L.active_ws in
  let item key action = Views_popup.MItem (t key, action) in
  let actions = match List.find_opt (fun (w : L.workspace) -> w.ws_id = ws_id) layout.workspaces with
    | Some w ->
        let split =
          if active && Layout_state.can_split w then
            [item "ui/split-right" (fun () -> Layout_state.split_right st)]
          else if not active && not (is_split w) && w.floating = [] &&
                  Layout_state.can_split w && Layout_state.can_split (L.active layout) then
            [item "ui/open-as-split" (fun () -> Layout_state.join_workspace st ws_id)]
          else [] in
        let swap = if active && L.leaf_count layout = 2 then
            [item "ui/swap-panes" (fun () -> Layout_state.swap_panes st)]
          else [] in
        let separate = if is_split w then
            [item "ui/separate-tabs" (fun () -> Layout_state.separate_workspace st ws_id)]
          else [] in
        split @ swap @ separate
    | None -> [] in
  match Ui_services.dom_by_id (Printf.sprintf "ws-%d" ws_id), actions with
  | Some anchor, _ :: _ -> Views_popup.show_menu ~anchor actions
  | _ -> ()

let workspace_tab st (w : L.workspace) ~active ~closable ~hovered_tab
    ~window ~gestures index =
  let key = Printf.sprintf "ws-%d" w.ws_id in
  let label = workspace_label w in
  let paired = is_split w in
  Lui_elements.scoped (fun context ->
    let hover = Logseq_el.own context
      (Signal.map (( = ) (Some w.ws_id)) (Signal.value hovered_tab)) in
    let surface =
      if active then "var(--ls-primary-background-color, hsl(var(--background)))"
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
         ~border_color:"hsl(var(--foreground) / 0.09)"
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
                 if not active then Layout_state.switch_workspace st w.ws_id;
                 gestures.start w.ws_id index window d.x
               end)
             ~on_pointer_move:(fun (d : pointer_detail) -> gestures.move w.ws_id d.x)
             ~on_pointer_up:(fun (d : pointer_detail) ->
               if d.button = 0 then gestures.drop w.ws_id d.x)
             ~on_pointer_cancel:(fun _ -> gestures.cancel ())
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

(* Ignore transient geometry and scroll updates. Replacing the tree mid-drag
   would detach the divider holding pointer capture. *)
let rec same_tree a b =
  match a, b with
  | L.Leaf a, L.Leaf b -> a.leaf_id = b.leaf_id
  | L.Split a, L.Split b ->
      a.split_id = b.split_id && same_tree a.a b.a && same_tree a.b b.b
  | _ -> false

let render ms ~main_content : t =
  let st = Layout_state.ensure ms in
  Pane_items.init st;
  let layout = Signal.value st.Layout_state.layout in
  (* Swapping leaves keeps the measured frame. The host does not resend
     a frame of the same size when only the children change. *)
  let equal l l' =
    let w = L.active l and w' = L.active l' in
    match w.root, w'.root with
    | L.Leaf _, L.Leaf _ -> true
    | L.Split _, L.Split _ -> true
    | _ -> false in
  reactive ~equal
    (fun l ->
      match (L.active l).root with
      | L.Leaf _ -> main_content
      | L.Split _ ->
          Lui_elements.scoped (fun ctx ->
            let width = Signal.state ctx.Lui_ui.ui_scheduler 0 in
            let compact w = w > 0 && w < (2 * min_pane + split_gap) in
            let measure (frame : frame) =
              let previous = Signal.get_state width in
              let next = int_of_float frame.width - 2 * workspace_inset in
              if next > 0 && previous <> next then begin
                let remount = previous > 0 && compact previous <> compact next in
                if remount then Layout_state.capture_scrolls st;
                Signal.set width next;
                if remount then Layout_state.restore_scrolls st
              end in
            Layout_state.bind_split_events ~scope:ctx.ui_scope st;
            let mode l w =
              let ws = L.active l in
              let small = compact w && L.leaf_count l = 2 in
              small, ws.zoomed, (if small then ws.focus else 0) in
            column ~key:"tiling-root" ~grow:1. ~min_width:0 ~min_height:0 ~padding:workspace_inset
              ~on_frame:measure ~background:"var(--ls-secondary-background-color)"
              [ reactive ~equal:(fun (a, wa) (b, wb) ->
                    mode a wa = mode b wb && same_tree (L.active a).root (L.active b).root)
                  (fun layout w ->
                    let ws = L.active layout in
                    let paired = L.leaf_count layout = 2 in
                    let compact = compact w && paired in
                    let minimized = ws.zoomed <> 0 in
                    let root = if minimized || compact then
                        L.Leaf (Option.get (L.find_leaf_in layout (Layout_state.main_leaf_id layout)))
                      else ws.root in
                    let pane = pane_view st ~main_content ~paired ~minimized ~compact in
                    let tree = render_node st ~paired ~pane root in
                    if paired || minimized then tree else
                      (* The viewport can shrink while the canvas stays at its minimum,
                         and inserting a pane can grow only the canvas. Ignore scrolling. *)
                      let reveal_on_resize () =
                        let previous = ref 0. in
                        fun (frame : frame) ->
                          if frame.width <> !previous then begin
                            previous := frame.width;
                            Layout_state.reveal_pane (Layout_state.main_leaf_id (Runtime.signal_get st.layout))
                          end in
                      scroll ~key:"pane-scroll" ~orientation:`horizontal ~grow:1.
                        ~on_frame:(reveal_on_resize ()) ~min_height:0 ~min_width:0
                        ~accessibility_identifier:"workspace-panes"
                        [column ~grow:1. ~min_height:0 ~min_width:(minimum_width root)
                           ~on_frame:(reveal_on_resize ()) [tree]])
                  layout (Signal.value width) ]))
    layout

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

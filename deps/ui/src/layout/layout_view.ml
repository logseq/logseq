(* Tiling layout view — renders the Layout_model tree as LUI elements.

   The tree owns all geometry in the main content area:
   - H splits render through the split element (draggable, spring motion)
   - V splits stack as a weighted flex column
   - the first leaf of column 0 is the MAIN leaf: its content is the
     existing route-driven view (journals, pages, all-pages — unchanged
     editing/navigation behavior), embedded as a parameter so this module
     never depends on chrome
   - other leaves render sidebar-style scoped panes
   - a subtree whose leaves exactly cover one strip-mode column renders
     as the strip: a vertical scroll of content-sized cards (the right
     sidebar replacement)

   Lean-chrome rule: tab strips hide while a leaf has a single tab. *)

open Lui_elements
module L = Layout_model

let t = I18n.t

(* ---------- per-pane block sources ---------- *)

type pane_source = {
  repo : string;
  blocks : Model.block list ref;
  unregister : unit -> unit;
}

let sources : (string, pane_source) Hashtbl.t = Hashtbl.create 8

let ensure_source ~scope ~repo (blocks_list : Model.block list) =
  match Hashtbl.find_opt sources scope with
  | Some src when src.repo = repo -> src.blocks := blocks_list
  | _ ->
      (match Hashtbl.find_opt sources scope with
       | Some old -> old.unregister ()
       | None -> ());
      let blocks = ref blocks_list in
      let unregister =
        Editor_state.register_block_source ~scope ~kind:Editor_state.Outliner
          (fun () -> if Runtime.repo () = repo then !blocks else [])
      in
      Hashtbl.replace sources scope { repo; blocks; unregister }

(* ---------- payload labels ---------- *)

let payload_title item payload =
  (* fixed payloads label themselves; only entity payloads defer to the
     mounted item's resolved title *)
  match payload with
  | L.Contents -> t "page/contents"
  | L.Help -> t "nav/help"
  | L.Home -> t "nav/home"
  | L.Terminal _ -> "terminal"
  | L.Browser url -> url
  | L.Search q -> if q = "" then t "nav/search" else q
  | _ -> (
      match item with
      | Some it when it.Sidebar_state.title <> "" -> it.Sidebar_state.title
      | _ -> (
          match payload with
          | L.Plugin (id, _) -> id
          | L.Sidebar_item key -> key
          | _ -> "..."))

let close_btn ~key ~on_press =
  Ui_components.icon_button ~key ~variant:`ghost ~size:`icon
    ~width:20 ~height:20 ~padding:2 ~corner_radius:4
    ~label:(t "ui/close") ~icon:(`app "x")
    ~foreground:"hsl(var(--muted-foreground))"
    ~on_press:(fun _ -> on_press ()) []

(* ---------- tab drag ---------- *)

(* Drag state lives at module level, not in per-render closures: every
   live reorder commits a model write that re-renders the strip, and a
   closure-born ref would reset mid-drag and kill the gesture. One drag
   at a time is the reality of a single pointer. *)
type tab_drag_state = {
  mutable d_origin : (float * float) option;
  mutable d_dragged : bool;
  mutable d_slots : (float * float * float * float) array option;
  mutable d_last_before : int;
}

let the_drag = {
  d_origin = None; d_dragged = false; d_slots = None; d_last_before = min_int;
}

(* drag a tab: reorder inside its own strip, merge onto another leaf's
   middle, split the target leaf on its horizontal/vertical edges. The
   initial pointerdown lands on the inner button, so the button seeds the
   drag state through [seed_down]; capture then retargets move/up here *)
let tab_drag st (leaf : L.leaf) (tab : L.tab) inner : t =
  Lui_elements.scoped (fun context ->
      let request = Ui_effect.request () in
      let measure key = Ui_services.dom_measure_rect key in
      (* live reorder (Rex-style): positions are measured ONCE at drag
         start into a fixed slot table — committing against frozen slots
         instead of re-measuring the shifting arrangement is what keeps
         the crossing decision free of feedback oscillation. *)
      let live_reorder x _y =
        let commit trects =
          (* positional insertion index from the frozen drag-start slots:
             how many slot midpoints sit left of the cursor. Comparing an
             index instead of a tab identity keeps multi-position drags
             consistent as the arrangement reshuffles underneath. *)
          let insert_at = ref 0 in
          Array.iter (fun (tleft, _, twidth, _) ->
            if x >= tleft +. twidth /. 2. then incr insert_at) trects;
          (* translate the positional index into the CURRENT arrangement:
             the tab now occupying that slot (skipping the dragged one)
             becomes the before-id; past the end means append *)
          let layout = Runtime.signal_get st.Layout_state.layout in
          let cur_tabs =
            match List.find_opt (fun (lf : L.leaf) -> lf.L.leaf_id = leaf.leaf_id)
                    (L.all_leaves layout) with
            | Some lf -> lf.L.tabs
            | None -> leaf.L.tabs
          in
          let others = List.filter (fun (tb : L.tab) -> tb.tab_id <> tab.tab_id) cur_tabs in
          let before_id =
            if !insert_at >= List.length others then -1
            else (List.nth others !insert_at).L.tab_id
          in
          if before_id <> the_drag.d_last_before then begin
            the_drag.d_last_before <- before_id;
            Layout_state.reorder st leaf.leaf_id tab.tab_id before_id
          end
        in
        match the_drag.d_slots with
        | Some trects -> commit trects
        | None ->
          (* slots are the OTHER tabs' drag-start positions: the insertion
             index counted over their midpoints maps directly onto the
             arrangement with the dragged tab removed — no off-by-one
             from the dragged tab's own slot shifting underneath it *)
          let others0 = List.filter (fun (tb : L.tab) -> tb.tab_id <> tab.tab_id) leaf.L.tabs in
          let ttasks =
            List.map (fun (tb : L.tab) ->
              measure (Printf.sprintf "tab-%d-%d" leaf.leaf_id tb.tab_id)) others0
          in
          Ui_effect.task ~scope:context.Lui_ui.ui_scope
            (Ui_task.all (Array.of_list ttasks))
            ~ok:(fun trects ->
              the_drag.d_slots <- Some trects;
              the_drag.d_last_before <- tab.tab_id;
              commit trects)
            ~error:(fun _ -> ())
      in
      let rec try_reorder x y layout =
        let tabs = leaf.L.tabs in
        let ttasks =
          List.map (fun (tb : L.tab) ->
            measure (Printf.sprintf "tab-%d-%d" leaf.leaf_id tb.tab_id)) tabs
        in
        Ui_effect.task ~scope:context.Lui_ui.ui_scope
          (Ui_task.all (Array.of_list ttasks))
          ~ok:(fun trects ->
            let on_strip =
              Array.exists (fun (tleft, ttop, twidth, theight) ->
                x >= tleft -. 4. && x <= tleft +. twidth +. 4.
                && y >= ttop -. 4. && y <= ttop +. theight +. 4.) trects
            in
            (* same-strip drops never re-commit: the live reorder already
               arranged the tabs during the drag, and measuring here would
               read flip-shifted positions and clobber the result *)
            if not on_strip then drop_leaves x y layout)
          ~error:(fun _ -> ())
      and drop_leaves x y layout =
        let ticket = Ui_effect.issue request in
        let current () = Ui_effect.is_current request ticket in
        let leaves = L.all_leaves layout in
        let tasks =
          List.map (fun (lf : L.leaf) -> measure (Printf.sprintf "leaf-%d" lf.leaf_id)) leaves
        in
        Ui_effect.task ~scope:context.Lui_ui.ui_scope (Ui_task.all (Array.of_list tasks))
          ~ok:(fun rects ->
            if current () then begin
              let hit = ref None in
              Array.iteri (fun i (left, top, width, height) ->
                if x >= left && x <= left +. width && y >= top && y <= top +. height then
                  hit := Some (List.nth leaves i, left, top, width, height)) rects;
              match !hit with
              | None -> ()
              | Some (target, left, top, width, height) ->
                  if target.L.leaf_id <> leaf.L.leaf_id then begin
                    let fx = if width > 0. then (x -. left) /. width else 0.5 in
                    let fy = if height > 0. then (y -. top) /. height else 0.5 in
                    if fx >= 0.25 && fx <= 0.75 && fy >= 0.25 && fy <= 0.75 then
                      Layout_state.move_tab st ~from:leaf.leaf_id ~to_:target.L.leaf_id tab.tab_id
                    else
                      let dir = if fy < 0.25 || fy > 0.75 then L.V else L.H in
                      Layout_state.split_with_payload st ~target_leaf:target.L.leaf_id dir
                        tab.payload ~close_from:(Some (leaf.leaf_id, tab.tab_id))
                  end
            end)
          ~error:(fun _ -> ())
      in
      box ~key:(Printf.sprintf "tdrag-%d-%d" leaf.leaf_id tab.tab_id) ~pointer_capture:true
        ~on_pointer_down:(fun (d : pointer_detail) ->
          if d.button = 0 then begin
            ignore (Ui_effect.issue request);
            the_drag.d_dragged <- false;
            the_drag.d_slots <- None;
            the_drag.d_last_before <- min_int;
            the_drag.d_origin <- Some (d.x, d.y)
          end)
        ~on_pointer_move:(fun (d : pointer_detail) ->
          (match the_drag.d_origin with
           | Some (ox, oy) when Float.abs (d.x -. ox) +. Float.abs (d.y -. oy) >= 6. ->
               the_drag.d_dragged <- true
           | _ -> ());
          if the_drag.d_dragged then live_reorder d.x d.y)
        ~on_pointer_up:(fun (d : pointer_detail) ->
          if d.button = 1 then Layout_state.close_tab st leaf.leaf_id tab.tab_id;
          if d.button = 0 then begin
            let started = the_drag.d_origin in
            the_drag.d_origin <- None;
            match started with
            | Some _ when the_drag.d_dragged -> try_reorder d.x d.y (Runtime.signal_get st.Layout_state.layout)
            | Some _ ->
                (* pointer capture retargets the click away from the inner
                   button, so activation is handled here instead of on_press *)
                Layout_state.activate st leaf.leaf_id tab.tab_id
            | _ -> ()
          end)
        ~on_pointer_cancel:(fun _ ->
          the_drag.d_origin <- None;
          the_drag.d_dragged <- false;
          ignore (Ui_effect.issue request))
        [ inner ])

(* tab titles clip to a fixed budget: weighted length with CJK
   counting double — fixed-width clipping rather than measurement *)
let truncate_title title =
  let len = String.length title in
  if len <= 40 then title
  else begin
    (* byte-weighted scan: count non-ASCII as two columns *)
    let cols = ref 0 and last = ref 0 in
    let i = ref 0 in
    while !i < len && !cols < 26 do
      let c = Char.code title.[!i] in
      let w, size =
        if c < 0x80 then 1, 1
        else if c land 0xE0 = 0xC0 then 2, 2
        else if c land 0xF0 = 0xE0 then 2, 3
        else 2, 4
      in
      cols := !cols + w;
      i := !i + size;
      last := !i
    done;
    if !i >= len then title else String.sub title 0 !last ^ "…"
  end

(* ---------- tab strip ---------- *)

let tab_strip ?(actions = true) st (leaf : L.leaf) =
  (* chrome stays invisible only for a single-tab leaf in an UNSPLIT
     tree; once the tree splits every leaf shows its strip so its last
     tab — and with it the split — can be closed *)
  let leaf_count =
    List.length (L.all_leaves (Runtime.signal_get st.Layout_state.layout))
  in
  if List.length leaf.tabs <= 1 && leaf_count <= 1 then box ~key:"ts-empty" ~height:0 ~display:`none []
  else
    row ~key:("tabs-" ^ string_of_int leaf.leaf_id)
      ~height:32 ~min_height:32 ~cross:`center ~gap:2 ~shrink:0. ~grow:1.
      ~padding_horizontal:4
      ~style_class:"ls-tab-strip"
      ~background:"var(--lx-gray-04, var(--ls-tertiary-background-color, hsl(var(--secondary))))"
      (List.concat_map
         (fun (tab : L.tab) ->
           let active = tab.tab_id = leaf.active in
           let title =
             payload_title
               (Pane_items.find_item leaf.leaf_id tab.tab_id)
               tab.payload
           in
           [
             tab_drag st leaf tab
             (Ui_components.with_props
               ([ Ui_components.Prop.hover_background
                    "var(--lx-gray-05, var(--ls-tertiary-background-color))"
                ; Ui_components.Prop.overflow `hidden ]
                @ (if active then
                     [ Ui_components.Prop.shadow "0 1px 3px rgb(0 0 0 / 0.12), 0 1px 2px rgb(0 0 0 / 0.06)" ]
                   else []))
               (* a styled label, not a button: any press-enabled node inside
                  the capture box cancels the drag sequence on native — the
                  wrapper's pointer-up fallback owns activation *)
               (row ~key:(Printf.sprintf "tab-%d-%d" leaf.leaf_id tab.tab_id)
                  ~accessibility_identifier:(Printf.sprintf "tab-%d-%d" leaf.leaf_id tab.tab_id)
                  ~cross:`center ~height:24 ~padding_horizontal:9 ~corner_radius:7
                  ~max_width:150 ~border_width:1
                  ~transition:"background-color 150ms ease-out, layout 150ms ease-out"
                  ~border_color:
                    (if active then "var(--ls-border-color, hsl(var(--border)))"
                     else "transparent")
                  ~background:
                    (reactive
                       (fun _l ->
                         if active then
                           "var(--ls-primary-background-color, hsl(var(--background)))"
                         else "transparent")
                       (Signal.value st.Layout_state.layout))
                  [ text ~key:"t" ~value:(truncate_title title)
                      ~font_size:"0.75rem" ~line_height:"1.125rem" ~white_space:`nowrap
                      ~truncate:true ~min_width:0 ~text_overflow:`ellipsis
                      ~transition:"color 150ms ease-out"
                      ~foreground:
                        (reactive
                           (fun l ->
                             if active && l.L.focus = leaf.leaf_id then
                               "var(--ls-primary-text-color)"
                             else "hsl(var(--muted-foreground))")
                           (Signal.value st.Layout_state.layout))
                      []
                  ; box ~key:"tspc" ~grow:1. ~width:2 ~height:0 []
                  ; box ~key:"tcx" ~shrink:0. ~width:14 ~height:14
                      [ Ui_components.icon_button ~key:"tc" ~variant:`ghost ~size:`icon
                          ~width:14 ~height:14 ~padding:1 ~corner_radius:3
                          ~label:(t "ui/close-tab") ~icon:(`app "x")
                          ~foreground:"hsl(var(--muted-foreground))"
                          ~on_press:(fun _ ->
                            Layout_state.close_tab st leaf.leaf_id tab.tab_id) [] ]
                  ]));
           ])
         leaf.tabs
       @ (if not actions then []
          else
            [ box ~key:(Printf.sprintf "ts-sp-%d" leaf.leaf_id) ~grow:1. ~height:1 []
            ; reactive
                (fun (l : L.t) ->
                  if l.L.focus <> leaf.leaf_id then
                    box ~key:(Printf.sprintf "ts-act-off-%d" leaf.leaf_id) ~width:0 ~height:0 []
                  else
                    let active_payload =
              match List.find_opt (fun tb -> tb.L.tab_id = leaf.L.active) leaf.tabs with
              | Some tb -> Some tb.L.payload
              | None -> (match leaf.tabs with tb :: _ -> Some tb.L.payload | [] -> None)
            in
            row ~key:(Printf.sprintf "ts-act-%d" leaf.leaf_id) ~shrink:0. ~gap:2 ~cross:`center
              [ (match active_payload with
                 | Some payload ->
                     Ui_components.icon_button ~key:"act-split" ~variant:`ghost ~size:`icon
                       ~width:20 ~height:20 ~padding:2 ~corner_radius:4
                       ~label:(t "ui/split-right") ~icon:(`app "layout-columns")
                       ~foreground:"hsl(var(--muted-foreground))"
                       ~on_press:(fun _ ->
                         Layout_state.open_split st leaf.leaf_id L.H payload) []
                 | None -> box ~key:"act-split-x" ~width:0 ~height:0 [])
              ; Ui_components.icon_button ~key:"act-zoom" ~variant:`ghost ~size:`icon
                  ~width:20 ~height:20 ~padding:2 ~corner_radius:4
                  ~label:(t "ui/zoom-pane")
                  ~icon:
                    (reactive
                       (fun z ->
                         `app (if z = leaf.leaf_id then "minimize" else "maximize"))
                       (Signal.value st.Layout_state.zoomed))
                  ~foreground:"hsl(var(--muted-foreground))"
                  ~on_press:(fun _ -> Layout_state.toggle_zoom st leaf.leaf_id) []
              ])
                (Signal.value st.Layout_state.layout) ]))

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

let pane_body _st (leaf : L.leaf) (tab : L.tab) =
  let scope = pane_scope leaf.leaf_id tab.tab_id in
  let key = Printf.sprintf "pb-%d-%d" leaf.leaf_id tab.tab_id in
  match tab.L.payload with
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
              let repo = Runtime.repo () in
              ensure_source ~scope ~repo it.Sidebar_state.blocks;
              scroll ~key ~orientation:`vertical ~grow:1. ~min_height:0 ~min_width:0
                ~style_class:"scrollbar-spacing"
                ~accessibility_identifier:(Printf.sprintf "pscroll-%d-%d" leaf.leaf_id tab.tab_id)
                ~data_attrs:[ ("style", "overscroll-behavior:contain") ]
                [ Right_sidebar_view.item_body sst 0 it ]
          | None -> box ~key ~grow:1. [])
      | None -> box ~key ~grow:1. [])
  | _ -> (
      match Pane_items.find_item leaf.leaf_id tab.tab_id with
      | Some it ->
          let repo = Runtime.repo () in
          ensure_source ~scope ~repo it.Sidebar_state.blocks;
          scroll ~key ~orientation:`vertical ~grow:1. ~min_height:0 ~min_width:0
            ~style_class:"scrollbar-spacing"
            ~accessibility_identifier:(Printf.sprintf "pscroll-%d-%d" leaf.leaf_id tab.tab_id)
            ~data_attrs:[ ("style", "overscroll-behavior:contain") ]
            [ (match !Sidebar_state.st_ref with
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
                     Right_sidebar_view.item_body ?search sst 0 it)
               | None -> blocks_body ~key:(key ^ "-bd") scope it) ]
      | None -> box ~key ~grow:1. [])

(* strip-mode pane card: compact header + content-sized body, capped at
   80% of the viewport height *)
let viewport_height () =
  match Ui_services.dom_viewport_height () with
  | h when h > 0. -> h
  | _ -> 800.

let strip_card st (leaf : L.leaf) (tab : L.tab) ~viewport_h =
  let key = Printf.sprintf "sc-%d-%d" leaf.leaf_id tab.tab_id in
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
       ~accessibility_identifier:(Printf.sprintf "strip-pane-%d-%d" leaf.leaf_id tab.tab_id)
       [ row ~key:(key ^ "-hd") ~height:32 ~min_height:32 ~cross:`center
           ~main:`space_between ~padding_horizontal:8
           ~background:"var(--ls-quaternary-background-color, var(--ls-tertiary-background-color, hsl(var(--secondary))))"
           ~style_class:"sidebar-item-header"
           [ text ~key:(key ^ "-ttl")
               ~value:(payload_title (Pane_items.find_item leaf.leaf_id tab.tab_id) tab.L.payload)
               ~font_size:"13px" ~font_weight:500 []
           ; row ~key:(key ^ "-hd-btns") ~gap:2 ~cross:`center
               [ Ui_components.icon_button ~key:(key ^ "-pop") ~variant:`ghost ~size:`icon
                   ~width:20 ~height:20 ~padding:2 ~corner_radius:4
                   ~label:(t "ui/open-in-floating") ~icon:(`app "arrow-up-right")
                   ~foreground:"hsl(var(--muted-foreground))"
                   ~on_press:(fun _ ->
                     (* pop the strip pane out into a floating card near
                        the right edge of the window *)
                     (* coordinates are relative to the tiling area, not
                        the window — spawn inset where the title bar is
                        always reachable; the user drags from there *)
                     Layout_state.open_floating st tab.L.payload ~x:120. ~y:64. ~w:420. ~h:480.;
                     Layout_state.close_strip_tab st leaf.leaf_id tab.tab_id)
                   []
               ; close_btn ~key:(key ^ "-x")
                   ~on_press:(fun () -> Layout_state.close_strip_tab st leaf.leaf_id tab.tab_id) ] ]
       ; column ~key:(key ^ "-bd") ~grow:1. ~min_height:0
           [ pane_body st leaf tab ] ])

(* ---------- recursive tree rendering ---------- *)

let split_motion : Lui_elements.split_motion =
  { duration_ms = 280; easing = `spring; origin = None }

let rec render_node st ~main_leaf_id ~main_content node : t =
  match node with
  | L.Leaf leaf -> leaf_view st leaf ~is_main:(leaf.L.leaf_id = main_leaf_id) ~main_content
  | L.Split s -> (
      match s.dir with
      | L.H ->
          split ~key:(Printf.sprintf "sp-%d" s.split_id) ~grow:1. ~min_height:0
            ~gap:6 ~resize_handle_width:14 ~resize_handle_offset:0.5
            ~sizing:(Fraction s.ratio) ~motion:split_motion
            ~on_resize:(fun ratio -> Layout_state.set_ratio st s.split_id ratio)
            (render_node st ~main_leaf_id ~main_content s.L.a)
            (render_node st ~main_leaf_id ~main_content s.L.b)
      | L.V ->
          column ~key:(Printf.sprintf "vsp-%d" s.split_id) ~grow:1. ~min_height:0
            [ column ~key:"va" ~grow:s.ratio ~min_height:0
                [ render_node st ~main_leaf_id ~main_content s.L.a ]
            ; column ~key:"vb" ~grow:(1. -. s.ratio) ~min_height:0
                [ render_node st ~main_leaf_id ~main_content s.L.b ]
            ])

and leaf_view st (leaf : L.leaf) ~is_main ~main_content : t =
  let key = Printf.sprintf "leaf-%d" leaf.leaf_id in
  let active =
    match List.find_opt (fun tb -> tb.L.tab_id = leaf.active) leaf.tabs with
    | Some tb -> Some tb
    | None -> ( match leaf.tabs with tb :: _ -> Some tb | [] -> None)
  in
  Ui_components.with_props
    [ Ui_components.Prop.overflow `hidden
    ; Ui_components.Prop.shadow "0 1px 3px rgb(0 0 0 / 0.06)" ]
    (column ~key ~grow:1. ~min_height:0 ~min_width:0
       ~style_class:"ls-pane"
       ~accessibility_identifier:key
       ~corner_radius:10 ~border_width:1
       ~border_color:"var(--ls-border-color, hsl(var(--border)))"
       ~background:"var(--ls-primary-background-color, hsl(var(--background)))"
       ~on_pointer_down:(fun _ -> Layout_state.focus st leaf.leaf_id)
       ~data_attrs:[ ("data-leaf-id", string_of_int leaf.leaf_id) ]
    ([ (if is_main then box ~key:(key ^ "-ts-x") ~height:0 ~display:`none []
        else
          column ~key:(key ^ "-tsw") ~shrink:0.
            [ tab_strip st leaf ]) ]
     @ [
         (if is_main then main_content
          else
            match active with
            | Some tab -> pane_body st leaf tab
            | None -> box ~key:(key ^ "-empty") ~grow:1. []);
       ]))

(* ---------- floating layer ---------- *)

(* drag origin keyed by flo_id: the position write re-renders the card on
   the first move, so a per-render ref would lose the origin and freeze the
   drag after a few pixels *)
let floating_drag_origins : (int, float * float * float * float) Hashtbl.t =
  Hashtbl.create 4

let floating_card st (f : L.floating) : t =
  let leaf = f.L.flo_leaf in
  let tab =
    match List.find_opt (fun tb -> tb.L.tab_id = leaf.L.active) leaf.L.tabs with
    | Some tb -> tb
    | None -> (
        match leaf.L.tabs with
        | tb :: _ -> tb
        | [] -> { L.tab_id = -1; payload = L.Home; scroll = 0. })
  in
  let title = payload_title (Pane_items.find_item leaf.leaf_id tab.tab_id) tab.payload in
  Ui_components.with_props
    [ Ui_components.Prop.pointer_enabled true
    ; Ui_components.Prop.position `absolute
    ; Ui_components.Prop.inset_left f.x
    ; Ui_components.Prop.inset_top f.y
    ; Ui_components.Prop.shadow "0 8px 30px rgb(0 0 0 / 0.18)"
    ]
  (box ~key:(Printf.sprintf "flo-%d" f.flo_id)
    ~width:(int_of_float f.w) ~height:(int_of_float f.h)
    ~background:"var(--ls-primary-background-color, hsl(var(--background)))"
    ~border_color:"hsl(var(--border))" ~border_width:1 ~corner_radius:8
    [ row ~key:(Printf.sprintf "floh-%d" f.flo_id) ~height:30 ~min_height:30
        ~cross:`center ~main:`space_between ~padding_horizontal:8
        ~background:"var(--lx-gray-02, var(--ls-secondary-background-color))"
        [ (* the drag handle owns capture so the close button's click is
             never retargeted away *)
          box ~key:(Printf.sprintf "flog-%d" f.flo_id) ~grow:1. ~height:30
            ~pointer_capture:true
            ~data_attrs:[ ("style", "cursor:move;display:flex;align-items:center") ]
            ~on_pointer_down:(fun (d : pointer_detail) ->
              if d.button = 0 then
                Hashtbl.replace floating_drag_origins f.flo_id (d.x, d.y, f.x, f.y))
            ~on_pointer_move:(fun (d : pointer_detail) ->
              match Hashtbl.find_opt floating_drag_origins f.flo_id with
              | Some (ox, oy, fx, fy) ->
                  let nx = fx +. (d.x -. ox) in
                  let ny = fy +. (d.y -. oy) in
                  if nx <> f.x || ny <> f.y then
                    Layout_state.apply st (fun l ->
                      L.move_floating l f.flo_id ~x:(Float.max 0. nx) ~y:(Float.max 0. ny))
              | None -> ())
            ~on_pointer_up:(fun _ -> Hashtbl.remove floating_drag_origins f.flo_id)
            ~on_pointer_cancel:(fun _ -> Hashtbl.remove floating_drag_origins f.flo_id)
            [ text ~key:(Printf.sprintf "flot-%d" f.flo_id) ~value:title ~font_size:"12px"
                ~foreground:"hsl(var(--muted-foreground))" [] ]
        ; close_btn ~key:(Printf.sprintf "flox-%d" f.flo_id)
            ~on_press:(fun () -> Layout_state.close_floating st f.flo_id) ]
    ; box ~key:(Printf.sprintf "flob-%d" f.flo_id) ~grow:1. ~min_height:0
        ~data_attrs:[ ("style", "overflow:hidden") ]
        [ pane_body st leaf tab ] ])

let floating_overlay st (layout : L.t) : t list =
  List.map (floating_card st) layout.L.floating

(* the main leaf's tab strip, mounted in the window header *)
let main_tab_strip st : t =
  reactive
    (fun (layout : L.t) _gen ->
      let cols = L.columns layout in
      match cols with
      | (l :: _) :: _ -> tab_strip ~actions:false st l
      | _ -> box ~key:"mts-empty" ~height:0 ~display:`none [])
    (Signal.value st.Layout_state.layout)
    (Signal.value st.Layout_state.gen)

(* public entry: render the whole tiling area. [main_content] is the
   route-driven view chrome already builds; it is embedded as the main
   leaf's content. *)
let render st ~main_content : t =
  reactive
    (fun (layout : L.t) _gen zoomed ->
      let cols = L.columns layout in
      let main_leaf_id =
        match cols with
        | (l :: _) :: _ -> l.L.leaf_id
        | _ -> -1
      in
      let root =
        (* zoomed leaf fills the tiling area alone; a stale zoom id (leaf
           since closed) falls back to the normal tree *)
        if zoomed <> 0 then
          match L.find_leaf_in layout zoomed with
          | Some leaf -> L.Leaf leaf
          | None -> layout.L.root
        else layout.L.root
      in
      Ui_components.with_props [ Ui_components.Prop.position `relative ]
        (column ~key:"tiling-root" ~grow:1. ~min_height:0 ~padding:8
           ~background:"var(--lx-gray-03, var(--ls-secondary-background-color))"
           [ render_node st ~main_leaf_id ~main_content root ] ))
    (Signal.value st.Layout_state.layout)
    (Signal.value st.Layout_state.gen)
    (Signal.value st.Layout_state.zoomed)

(* chrome-level floating overlay: mounted on the app wrapper above the
   tiling area AND the right dock, so a floating card can travel over
   the strip instead of clipping at the tiling boundary *)
let render_floating st : t =
  reactive
    (fun (layout : L.t) _gen ->
      Ui_components.with_props
        [ Ui_components.Prop.position `absolute
        ; Ui_components.Prop.inset 0.
        ; Ui_components.Prop.pointer_enabled false ]
        (box ~key:"flo-layer" (floating_overlay st layout)))
    (Signal.value st.Layout_state.layout)
    (Signal.value st.Layout_state.gen)

(* the strip dock content — chrome mounts this inside the right dock.
   Leaves render newest-first, matching the legacy right sidebar's
   cons ordering *)
let render_strip st : t =
  reactive
    (fun (layout : L.t) _gen ->
      let vh = viewport_height () in
      let cards =
        List.concat_map
          (fun (leaf : L.leaf) ->
            match List.find_opt (fun tb -> tb.L.tab_id = leaf.L.active) leaf.L.tabs with
            | Some tab -> [ strip_card st leaf tab ~viewport_h:vh ]
            | None -> [])
          layout.L.strip
      in
      column ~key:"strip-wrap" ~grow:1. ~min_height:0
        [ scroll ~key:"strip-scroll" ~orientation:`vertical ~grow:1. ~min_height:0
            ~style_class:"cp__right-sidebar-scrollable scrollbar-spacing"
            ~data_attrs:[ ("style", "overscroll-behavior:contain") ]
            [ Ui_components.with_props [ Ui_components.Prop.padding_bottom 96 ]
                (column ~key:"strip-items" ~padding_horizontal:0 ~padding_vertical:0 ~gap:0 cards) ] ])
    (Signal.value st.Layout_state.layout)
    (Signal.value st.Layout_state.gen)

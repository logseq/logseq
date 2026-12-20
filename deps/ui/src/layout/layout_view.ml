(* Tiling layout view — renders the Layout_model tree as LUI elements.

   Workspace model (2026-12): panes are single documents — no tab strip
   inside panes. Tabs exist only in the window header, where each tab is
   a WORKSPACE owning a full tiling layout. Pane operations (split,
   zoom, close, back/forward) live in an overlay on the focused pane.

   The tree owns all geometry in the main content area:
   - H splits render through the split element (draggable, spring motion)
   - V splits stack as a weighted flex column
   - the first leaf of column 0 is the MAIN leaf: its content is the
     existing route-driven view (journals, pages, all-pages — unchanged
     editing/navigation behavior), embedded as a parameter so this module
     never depends on chrome
   - other leaves render sidebar-style scoped panes
   - the strip is the right dock: a vertical scroll of content-sized
     cards, global across workspaces *)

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

(* page titles for uuid payloads resolve asynchronously — panes of
   background workspaces never mount items, so without this cache their
   workspace tabs would label themselves with raw uuids. the cache fills
   once per uuid and the generation bump re-renders the tab strip *)
let title_cache : (string, string) Hashtbl.t = Hashtbl.create 16
let title_pending : (string, unit) Hashtbl.t = Hashtbl.create 16

let resolve_uuid_title name =
  match Hashtbl.find_opt title_cache name with
  | Some title -> title
  | None ->
      (match !Layout_state.st_ref with
       | Some st when not (Hashtbl.mem title_pending name) ->
           Hashtbl.replace title_pending name ();
           (match st.Layout_state.repo with
            | Some repo ->
                let (_ : unit Js.Promise.t) =
                  let open Js.Promise in
                  Sidebar_state.pull_entity repo name
                  |> then_ (fun ent ->
                      (match Wire.get ent "block/title" with
                       | Some (Wire.String title) when title <> "" ->
                           Hashtbl.replace title_cache name title
                       | _ -> ());
                      Runtime.signal_set st.Layout_state.gen
                        (Runtime.signal_get st.Layout_state.gen + 1);
                      resolve ())
                in
                ()
            | None -> ())
       | _ -> ());
      name

let payload_title item payload =
  (* fixed payloads label themselves; only entity payloads defer to the
     mounted item's resolved title *)
  match payload with
  | L.Contents -> t "page/contents"
  | L.Help -> t "nav/help"
  | L.Home -> Dates.today ()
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
          | L.Page name ->
              if Wire.is_uuid_string name then resolve_uuid_title name else name
          | L.Block u ->
              if Wire.is_uuid_string u then resolve_uuid_title u else u
          | _ -> "..."))

let close_btn ~key ~on_press =
  Ui_components.icon_button ~key ~variant:`ghost ~size:`icon
    ~width:20 ~height:20 ~padding:2 ~corner_radius:4
    ~label:(t "ui/close") ~icon:(`app "x")
    ~foreground:"hsl(var(--muted-foreground))"
    ~on_press:(fun _ -> on_press ()) []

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

let pane_body _st (leaf : L.leaf) =
  let scope = pane_scope leaf.leaf_id in
  let key = Printf.sprintf "pb-%d" leaf.leaf_id in
  match leaf.L.payload with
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
                    Right_sidebar_view.item_body ~blocks sst leaf.leaf_id it) ]
          | None -> box ~key ~grow:1. [])
      | None -> box ~key ~grow:1. [])
  | _ -> (
      match Pane_items.find_item leaf.leaf_id with
      | Some it ->
          scroll ~key ~orientation:`vertical ~grow:1. ~min_height:0 ~min_width:0
            ~style_class:"scrollbar-spacing"
            ~accessibility_identifier:(Printf.sprintf "pscroll-%d" leaf.leaf_id)
            ~data_attrs:[ ("style", "overscroll-behavior:contain") ]
            [ column ~key:(key ^ "-doc") ~grow:1.
                [ (if it.Sidebar_state.title = "" then box ~key:(key ^ "-nt") ~height:0 ~display:`none []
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
                         Right_sidebar_view.item_body ?search ~blocks sst leaf.leaf_id it)
                   | None -> blocks_body ~key:(key ^ "-bd") scope it) ] ]
      | None -> box ~key ~grow:1. [])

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
               [ Ui_components.icon_button ~key:(key ^ "-pop") ~variant:`ghost ~size:`icon
                   ~width:20 ~height:20 ~padding:2 ~corner_radius:4
                   ~label:(t "ui/open-in-floating") ~icon:(`app "arrow-up-right")
                   ~foreground:"hsl(var(--muted-foreground))"
                   ~on_press:(fun _ ->
                     (* pop the strip pane out into a floating card —
                        coordinates are relative to the tiling area, not
                        the window; spawn inset where the title bar is
                        always reachable *)
                     Layout_state.open_floating st leaf.L.payload ~x:120. ~y:64. ~w:420. ~h:480.;
                     Layout_state.close_strip_leaf st leaf.leaf_id)
                   []
               ; close_btn ~key:(key ^ "-x")
                   ~on_press:(fun () -> Layout_state.close_strip_leaf st leaf.leaf_id) ] ]
       ; column ~key:(key ^ "-bd") ~grow:1. ~min_height:0
           [ pane_body st leaf ] ])

(* ---------- focused-pane overlay ---------- *)

(* split/zoom/close/back/forward controls float over the focused pane's
   top-right corner — panes carry no permanent chrome *)
let pane_overlay st (leaf : L.leaf) ~is_main =
  row ~key:(Printf.sprintf "ov-%d" leaf.leaf_id) ~gap:2 ~cross:`center
    ~padding_horizontal:4 ~padding_vertical:2 ~corner_radius:6
    ~background:"var(--ls-primary-background-color, hsl(var(--background)))"
    ~border_width:1 ~border_color:"var(--ls-border-color, hsl(var(--border)))"
    [ Ui_components.icon_button ~key:"ov-back" ~variant:`ghost ~size:`icon
        ~width:20 ~height:20 ~padding:2 ~corner_radius:4
        ~label:(t "ui/back") ~icon:(`app "arrow-left")
        ~foreground:
          (if leaf.L.back <> [] then "hsl(var(--foreground))"
           else "hsl(var(--muted-foreground))")
        ~on_press:(fun _ ->
          if leaf.L.back <> [] then Layout_state.go_back st leaf.leaf_id) []
    ; Ui_components.icon_button ~key:"ov-fwd" ~variant:`ghost ~size:`icon
        ~width:20 ~height:20 ~padding:2 ~corner_radius:4
        ~label:(t "ui/forward") ~icon:(`app "arrow-right")
        ~foreground:
          (if leaf.L.fwd <> [] then "hsl(var(--foreground))"
           else "hsl(var(--muted-foreground))")
        ~on_press:(fun _ ->
          if leaf.L.fwd <> [] then Layout_state.go_fwd st leaf.leaf_id) []
    ; Ui_components.icon_button ~key:"ov-split" ~variant:`ghost ~size:`icon
        ~width:20 ~height:20 ~padding:2 ~corner_radius:4
        ~label:(t "ui/split-right") ~icon:(`app "layout-columns")
        ~foreground:"hsl(var(--muted-foreground))"
        ~on_press:(fun _ ->
          Layout_state.open_split st leaf.leaf_id L.H leaf.L.payload) []
    ; Ui_components.icon_button ~key:"ov-zoom" ~variant:`ghost ~size:`icon
        ~width:20 ~height:20 ~padding:2 ~corner_radius:4
        ~label:(t "ui/zoom-pane")
        ~icon:
          (reactive
             (fun l ->
               let w = L.active l in
               `app (if w.L.zoomed = leaf.leaf_id then "minimize" else "maximize"))
             (Signal.value st.Layout_state.layout))
        ~foreground:"hsl(var(--muted-foreground))"
        ~on_press:(fun _ -> Layout_state.toggle_zoom st leaf.leaf_id) []
    ; (if is_main then box ~key:"ov-x-no" ~width:0 ~height:0 []
       else
         close_btn ~key:"ov-x"
           ~on_press:(fun () -> Layout_state.close_leaf st leaf.leaf_id)) ]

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
       [ Ui_components.with_props [ Ui_components.Prop.position `relative ]
           (box ~key:(key ^ "-body") ~grow:1. ~min_height:0
              [ (if is_main then main_content else pane_body st leaf) ])
       ; reactive
           (fun l ->
             let w = L.active l in
             if w.L.focus = leaf.leaf_id then
               Ui_components.with_props
                 [ Ui_components.Prop.position `absolute
                 ; Ui_components.Prop.inset_top 6.
                 ; Ui_components.Prop.inset_right 10. ]
                 (box ~key:(key ^ "-ovw") [ pane_overlay st leaf ~is_main ])
             else box ~key:(key ^ "-ovw-off") ~width:0 ~height:0 [])
           (Signal.value st.Layout_state.layout) ])

(* ---------- floating layer ---------- *)

(* drag origin keyed by flo_id: the position write re-renders the card on
   the first move, so a per-render ref would lose the origin and freeze the
   drag after a few pixels *)
let floating_drag_origins : (int, float * float * float * float) Hashtbl.t =
  Hashtbl.create 4

let floating_card st (f : L.floating) : t =
  let leaf = f.L.flo_leaf in
  let title = payload_title (Pane_items.find_item leaf.leaf_id) leaf.L.payload in
  Ui_components.with_props
    [ Ui_components.Prop.pointer_enabled true
    ; Ui_components.Prop.position `absolute
    ; Ui_components.Prop.inset_left f.x
    ; Ui_components.Prop.inset_top f.y
    ; Ui_components.Prop.shadow "0 8px 30px rgb(0 0 0 / 0.18)"
    ]
    (* the web backend ignores the pointer-enabled property, so the card
       must re-opt-in inline: the layer above disables pointer events to
       let the document receive clicks outside any card *)
  (box ~key:(Printf.sprintf "flo-%d" f.flo_id)
    ~data_attrs:[ ("style", "pointer-events:auto") ]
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
        [ pane_body st leaf ] ])

let floating_overlay st (w : L.workspace) : t list =
  List.map (floating_card st) w.L.floating

(* ---------- header workspace tabs ---------- *)

(* workspace drag state lives at module level, not in per-render closures:
   every live reorder commits a model write that re-renders the strip, and
   a closure-born ref would reset mid-drag and kill the gesture. One drag
   at a time is the reality of a single pointer. *)
type ws_drag_state = {
  mutable wd_origin : (float * float) option;
  mutable wd_dragged : bool;
  mutable wd_ws : int;
  mutable wd_slots : (float * float * float * float) array option;
  mutable wd_measuring : bool;
  mutable wd_latest_x : float;
  mutable wd_last_before : int;
}

let the_ws_drag = {
  wd_origin = None; wd_dragged = false; wd_ws = 0; wd_slots = None;
  wd_measuring = false; wd_latest_x = 0.; wd_last_before = min_int;
}

(* each header tab is a workspace: click switches, drag reorders
   (Rex-style live reorder against slots frozen at drag start), × closes
   (except the last one), middle-click closes. Dia-style: the active tab
   always shows its ×, background tabs reveal it only on hover with no
   width reserved while hidden, so inactive tabs pack tight *)
let workspace_tab st (w : L.workspace) ~active =
  let key = Printf.sprintf "ws-%d" w.ws_id in
  let title =
    (* a workspace names itself after its main leaf's payload — the
       first leaf in tree order *)
    match L.leaves w.L.root with
    | l :: _ ->
        truncate_title (payload_title (Pane_items.find_item l.L.leaf_id) l.L.payload)
    | [] -> "…"
  in
  Lui_elements.scoped (fun context ->
    let hovered = Signal.state context.Lui_ui.ui_scheduler false in
    let rec live_reorder () =
      let x = the_ws_drag.wd_latest_x in
      let commit slots =
        (* positional insertion index from the frozen drag-start slots:
           how many slot midpoints sit left of the cursor. Comparing an
           index instead of a workspace identity keeps multi-position
           drags consistent as the arrangement reshuffles underneath *)
        let insert_at = ref 0 in
        Array.iter (fun (tleft, _, twidth, _) ->
          if x >= tleft +. twidth /. 2. then incr insert_at) slots;
        let layout = Runtime.signal_get st.Layout_state.layout in
        let others = List.filter (fun (ow : L.workspace) -> ow.ws_id <> w.ws_id) layout.L.workspaces in
        let before_id =
          if !insert_at >= List.length others then -1
          else (List.nth others !insert_at).L.ws_id
        in
        if before_id <> the_ws_drag.wd_last_before then begin
          the_ws_drag.wd_last_before <- before_id;
          Layout_state.reorder_workspace st w.ws_id before_id
        end
      in
      match the_ws_drag.wd_slots with
      | Some slots -> commit slots
      | None when not the_ws_drag.wd_measuring ->
        (* slots are the OTHER tabs' drag-start positions: the insertion
           index counted over their midpoints maps directly onto the
           arrangement with the dragged tab removed. One measurement per
           drag: extra move events only refresh wd_latest_x, and the
           completion commits that latest position *)
        the_ws_drag.wd_measuring <- true;
        let layout = Runtime.signal_get st.Layout_state.layout in
        let others0 = List.filter (fun (ow : L.workspace) -> ow.ws_id <> w.ws_id) layout.L.workspaces in
        let tasks =
          List.map (fun (ow : L.workspace) ->
            Ui_services.dom_measure_rect (Printf.sprintf "ws-%d" ow.ws_id)) others0
        in
        Ui_effect.task ~scope:context.Lui_ui.ui_scope
          (Ui_task.all (Array.of_list tasks))
          ~ok:(fun slots ->
            the_ws_drag.wd_measuring <- false;
            if the_ws_drag.wd_ws = w.ws_id then begin
              the_ws_drag.wd_slots <- Some slots;
              the_ws_drag.wd_last_before <- w.ws_id;
              live_reorder ()
            end)
          ~error:(fun _ -> the_ws_drag.wd_measuring <- false)
      | None -> ()
    in
    Ui_components.with_props
      [ Ui_components.Prop.overflow `hidden
      ; Ui_components.Prop.position `relative ]
      (row ~key ~accessibility_identifier:key
         ~cross:`center ~height:26 ~padding_horizontal:10 ~corner_radius:13
         ~border_width:1
         ~border_color:"hsl(var(--foreground) / 0.09)"
         ~max_width:180 ~shrink:1. ~min_width:0
         ~transition:"background-color 180ms ease-out, layout 180ms ease-out"
         ~background:(reactive (fun l hov ->
           if l.L.active_ws = w.ws_id then "var(--ls-primary-background-color, hsl(var(--background)))"
           else if hov then "hsl(var(--foreground) / 0.06)"
           else "transparent") (Signal.value st.Layout_state.layout) (Signal.value hovered))
         ~on_pointer_enter:(fun _ -> Signal.set hovered true)
         ~on_pointer_leave:(fun _ -> Signal.set hovered false)
         [ (* the drag/activation surface is its own row: the close button
              must stay OUTSIDE it, because the capture row retargets the
              whole pointer sequence to itself and the button's press would
              never complete *)
           row ~key:"drag" ~grow:1. ~cross:`center ~min_width:0
             ~pointer_capture:true
             ~on_pointer_down:(fun (d : pointer_detail) ->
               if d.button = 0 then begin
                 (* activation on down is the Rex feel: a background tab
                    springs forward immediately and the drag can continue *)
                 if not active then Layout_state.switch_workspace st w.ws_id;
                 the_ws_drag.wd_ws <- w.ws_id;
                 the_ws_drag.wd_dragged <- false;
                 the_ws_drag.wd_slots <- None;
                 the_ws_drag.wd_measuring <- false;
                 the_ws_drag.wd_latest_x <- d.x;
                 the_ws_drag.wd_last_before <- min_int;
                 the_ws_drag.wd_origin <- Some (d.x, d.y)
               end)
             ~on_pointer_move:(fun (d : pointer_detail) ->
               if the_ws_drag.wd_ws = w.ws_id then begin
                 (match the_ws_drag.wd_origin with
                  | Some (ox, oy) when Float.abs (d.x -. ox) +. Float.abs (d.y -. oy) >= 6. ->
                      the_ws_drag.wd_dragged <- true
                  | _ -> ());
                 the_ws_drag.wd_latest_x <- d.x;
                 if the_ws_drag.wd_dragged then live_reorder ()
               end)
             ~on_pointer_up:(fun (d : pointer_detail) ->
               if d.button = 1 then Layout_state.close_workspace st w.ws_id;
               if d.button = 0 then begin
                 the_ws_drag.wd_origin <- None;
                 the_ws_drag.wd_ws <- 0
               end)
             ~on_pointer_cancel:(fun _ ->
               the_ws_drag.wd_origin <- None;
               the_ws_drag.wd_ws <- 0)
             [ text ~key:"t" ~value:title
                 ~font_size:"0.75rem" ~line_height:"1.125rem" ~white_space:`nowrap
                 ~truncate:true ~min_width:0 ~text_overflow:`ellipsis
                 ~transition:"color 180ms ease-out"
                 ~foreground:"var(--ls-primary-text-color)"
                 []
             ; box ~key:"spc" ~grow:1. ~width:2 ~height:0 [] ]
         ; reactive
             (fun (l : L.t) hov ->
               (* Dia: the × overlays the tab's right end — it reserves
                  no width, so neither its appearance nor hover reflows
                  the strip; visible on the active tab or under the
                  pointer. The overlay is exactly the button's footprint:
                  anything larger would swallow drags starting on the
                  tab's right edge *)
               if List.length l.L.workspaces <= 1 || (not active && not hov) then
                 box ~key:"wx-no" ~width:0 ~height:0 []
               else
                 Ui_components.with_props
                   [ Ui_components.Prop.position `absolute
                   ; Ui_components.Prop.inset_right 2.
                     (* (26-16)/2 = 5 less the tab's 1px border: inset
                        measures inside the padding box *)
                   ; Ui_components.Prop.inset_top 4. ]
                   (row ~key:"wxw" ~width:16 ~height:16 ~main:`center ~cross:`center
                     [ Ui_components.button ~key:"wx" ~variant:`ghost ~text:""
                         ~label:(t "ui/close-tab") ~tooltip:(t "ui/close-tab")
                         ~padding:0 ~width:16 ~height:16 ~min_width:16 ~min_height:16
                         ~main:`center ~cross:`center ~corner_radius:8
                         ~on_press:(fun _ -> Layout_state.close_workspace st w.ws_id)
                         [ icon ~key:"wxi" ~name:(`app "x") ~point_size:13
                             ~foreground:"hsl(var(--muted-foreground))" [] ] ]))
             (Signal.value st.Layout_state.layout)
             (Signal.value hovered) ]))

(* the workspace strip, mounted in the window header. Dia: the + button
   stays hidden until the pointer enters the window header *)
let main_tab_strip st ~(hovered : bool Signal.state) : t =
  reactive
    (fun (layout : L.t) _gen hov ->
      row ~key:"ws-strip" ~height:32 ~min_height:32 ~cross:`center ~gap:2
        ~padding_horizontal:4 ~shrink:1. ~min_width:0
        ~style_class:"ls-tab-strip"
        (List.map
           (fun (w : L.workspace) -> workspace_tab st w ~active:(w.ws_id = layout.L.active_ws))
           layout.L.workspaces
         @ [ box ~key:"ws-new-wrap" ~shrink:0. ~cross:`center
               ~opacity:(if hov then 1.0 else 0.0)
               ~transition:"opacity 180ms ease-out"
               [ Ui_components.icon_button ~key:"ws-new" ~variant:`ghost ~size:`icon
                   ~width:20 ~height:20 ~padding:2 ~corner_radius:4
                   ~label:(t "ui/new-tab") ~icon:(`app "plus")
                   ~foreground:"hsl(var(--muted-foreground))"
                   ~on_press:(fun _ -> Layout_state.new_workspace st) [] ] ]))
    (Signal.value st.Layout_state.layout)
    (Signal.value st.Layout_state.gen)
    (Signal.value hovered)

(* public entry: render the whole tiling area. [main_content] is the
   route-driven view chrome already builds; it is embedded as the main
   leaf's content. *)
let render st ~main_content : t =
  reactive
    (fun (layout : L.t) _gen ->
      let w = L.active layout in
      let cols = L.columns layout in
      let main_leaf_id =
        match cols with
        | (l :: _) :: _ -> l.L.leaf_id
        | _ -> -1
      in
      let root =
        (* zoomed leaf fills the tiling area alone; a stale zoom id (leaf
           since closed) falls back to the normal tree *)
        if w.L.zoomed <> 0 then
          match L.find_leaf_in layout w.zoomed with
          | Some leaf -> L.Leaf leaf
          | None -> w.L.root
        else w.L.root
      in
      Ui_components.with_props [ Ui_components.Prop.position `relative ]
        (column ~key:"tiling-root" ~grow:1. ~min_height:0 ~padding:8
           ~background:"var(--lx-tiling-canvas, var(--lx-gray-03, var(--ls-secondary-background-color)))"
           [ render_node st ~main_leaf_id ~main_content root ] ))
    (Signal.value st.Layout_state.layout)
    (Signal.value st.Layout_state.gen)

(* chrome-level floating overlay: mounted on the app wrapper above the
   tiling area AND the right dock, so a floating card can travel over
   the strip instead of clipping at the tiling boundary *)
let render_floating st : t =
  reactive
    (fun (layout : L.t) _gen ->
      let cards = floating_overlay st (L.active layout) in
      if cards = [] then
        (* an empty full-screen layer must not exist in the hit-test
           tree at all — even pointer-inert absolutely positioned boxes
           can intercept clicks ahead of the document below them *)
        box ~key:"flo-layer-off" ~width:0 ~height:0 []
      else
        Ui_components.with_props
          [ Ui_components.Prop.position `absolute
          ; Ui_components.Prop.inset 0.
          ; Ui_components.Prop.pointer_enabled false ]
          (box ~key:"flo-layer"
             ~data_attrs:[ ("style", "pointer-events:none") ]
             cards))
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

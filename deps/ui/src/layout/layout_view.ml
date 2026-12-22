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

let payload_title item payload =
  (* fixed payloads label themselves; only entity payloads defer to the
     mounted item's resolved title *)
  match payload with
  | L.Contents -> t "page/contents"
  | L.Help -> t "nav/help"
  | L.Home -> Dates.today ()
  | L.Terminal _ -> "terminal"
  | L.Browser url -> url
  | L.Search q -> if q = "" then t "nav/search" else display_title lookup_title q
  | L.Page name | L.Block name ->
      let raw = match item with
        | Some it when it.Sidebar_state.title <> "" -> it.title
        | _ -> name in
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

let pane_body st (leaf : L.leaf) =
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
  | _ ->
      (* Pane loads land outside the layout tree. Refresh only this leaf;
         rebuilding the tiling root would remount the route-driven main
         editor and drop component-local editing state. *)
      reactive
        (fun _gen ->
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
        (Signal.value st.Layout_state.gen)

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
               ~value:(reactive
                 (fun _ -> payload_title (Pane_items.find_item leaf.leaf_id) leaf.L.payload)
                 (Signal.value st.Layout_state.gen))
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

let floating_resize_origins : (int, float * float * float * float) Hashtbl.t =
  Hashtbl.create 4

let floating_card st (f : L.floating) : t =
  let leaf = f.L.flo_leaf in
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
            [ text ~key:(Printf.sprintf "flot-%d" f.flo_id)
                ~value:(reactive
                  (fun _ -> payload_title (Pane_items.find_item leaf.leaf_id) leaf.L.payload)
                  (Signal.value st.Layout_state.gen))
                ~font_size:"12px"
                ~foreground:"hsl(var(--muted-foreground))" [] ]
        ; close_btn ~key:(Printf.sprintf "flox-%d" f.flo_id)
            ~on_press:(fun () -> Layout_state.close_floating st f.flo_id) ]
    ; box ~key:(Printf.sprintf "flob-%d" f.flo_id) ~grow:1. ~min_height:0
        ~data_attrs:[ ("style", "overflow:hidden") ]
        [ pane_body st leaf ]
    ; Ui_components.with_props
        [ Ui_components.Prop.position `absolute
        ; Ui_components.Prop.inset_right 0.
        ; Ui_components.Prop.inset_bottom 0. ]
        (row ~key:(Printf.sprintf "flor-%d" f.flo_id) ~width:20 ~height:20
           ~main:`end_ ~cross:`end_ ~padding:3
           ~pointer_capture:true
           ~data_attrs:[ ("style", "cursor:nwse-resize;touch-action:none") ]
           ~on_pointer_down:(fun (d : pointer_detail) ->
             if d.button = 0 then
               Hashtbl.replace floating_resize_origins f.flo_id (d.x, d.y, f.w, f.h))
           ~on_pointer_move:(fun (d : pointer_detail) ->
             match Hashtbl.find_opt floating_resize_origins f.flo_id with
             | Some (ox, oy, fw, fh) ->
                 let nw = Float.max 320. (fw +. (d.x -. ox)) in
                 let nh = Float.max 220. (fh +. (d.y -. oy)) in
                 if nw <> f.w || nh <> f.h then
                   Layout_state.apply st (fun l ->
                     L.resize_floating l f.flo_id ~w:nw ~h:nh)
             | None -> ())
           ~on_pointer_up:(fun _ -> Hashtbl.remove floating_resize_origins f.flo_id)
           ~on_pointer_cancel:(fun _ -> Hashtbl.remove floating_resize_origins f.flo_id)
           [ icon ~key:(Printf.sprintf "flori-%d" f.flo_id)
               ~name:(Icons.name_ref "resize") ~point_size:11
               ~foreground:"hsl(var(--muted-foreground))" [] ]) ])

let floating_overlay st (w : L.workspace) : t list =
  List.map (floating_card st) w.L.floating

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

type tab_preview = {
  from_index : int;
  to_index : int;
  offset : float;
  shift : float;
}

(* Use the leading edge, so grabbing near either end gives the same
   crossing point. Only the final drop changes the workspace layout. *)
let tab_preview drag slots =
  let left, _, width, _ = slots.(drag.source) in
  let first, _, _, _ = slots.(0) in
  let last, _, last_width, _ = slots.(Array.length slots - 1) in
  let offset = Float.max (first -. left)
      (Float.min (last +. last_width -. left -. width) (drag.x -. drag.origin)) in
  let target = ref drag.source in
  Array.iteri (fun i (start, _, w, _) ->
    let mid = start +. w /. 2. in
    if i < drag.source && left +. offset < mid then target := min !target i
    else if i > drag.source && left +. width +. offset > mid then target := i)
    slots;
  { from_index = drag.source; to_index = !target; offset; shift = width +. float tab_gap }

let tab_offset index = function
  | Some p when index = p.from_index -> p.offset
  | Some p when p.from_index < index && index <= p.to_index -> -.p.shift
  | Some p when p.to_index <= index && index < p.from_index -> p.shift
  | _ -> 0.

type tab_gestures = {
  preview : tab_preview option Signal.signal;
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
          if p.from_index <> p.to_index then begin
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

let tab_motion index motion tab =
  let lifted = function
    | Some p when p.from_index = index -> 1
    | _ -> 0 in
  (* Web animates relative offsets via CSS. Native includes those offsets
     in layout transitions, so the grabbed tab must opt out there. *)
  let css = Ui_services.env_css_animations () in
  let transition = function
    | _ when Ui_services.env_reduced_motion () -> "left 0ms"
    | None -> "layout 300ms ease-in-out"
    | Some p when p.from_index = index -> if css then "layout 130ms ease-out" else "left 0ms"
    | Some _ -> if css then "left 130ms ease-out" else "layout 130ms ease-out" in
  let tab = Ui_parts.int_prop Lui_protocol.ZIndex ~value:(reactive lifted motion) tab in
  let tab = Ui_parts.float_prop Lui_protocol.InsetLeft
      ~value:(reactive (tab_offset index) motion) tab in
  Ui_parts.string_prop Lui_protocol.Transition ~value:(reactive transition motion) tab

let hover_opacity context hover =
  let target over = if over then 1. else 0. in
  if Ui_services.env_css_animations () then Logseq_el.own context (Signal.map target hover)
  else Ui_effect.transition_progress context ~duration_ms:140 ~target hover

let workspace_title (w : L.workspace) =
  match L.leaves w.root with
  | l :: _ -> payload_title (Pane_items.find_item l.leaf_id) l.payload
  | [] -> {js|…|js}

let workspace_tab st (w : L.workspace) ~active ~closable ~hovered_tab
    ~window ~gestures index =
  let key = Printf.sprintf "ws-%d" w.ws_id in
  let title = workspace_title w in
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
         ~data_attrs:["data-tooltip", title; "data-workspace-id", string_of_int w.ws_id]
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
             [ text ~key:"t" ~value:(truncate_title title)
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
    |> tab_motion index gestures.preview)

let workspace_menu st layout dismiss =
  let row_height = 32 in
  let item (w : L.workspace) =
    let key = Printf.sprintf "ws-item-%d" w.ws_id in
    let title = workspace_title w in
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
        count, limit, overflow && room >= control, available >= 0 in
  (* Move the window only as far as needed to reveal the active tab. *)
  let first = min (total - count) (max (active - count + 1) (min active previous)) in
  { first; visible = List.take count (List.drop first layout.workspaces);
    limit; show_more; show_new }

let main_tab_strip ms : t =
  let st = Layout_state.ensure ms in
  Lui_elements.scoped (fun context ->
    let scheduler = context.Lui_ui.ui_scheduler in
    Ui_services.dom_subscribe_document_event ~scope:context.Lui_ui.ui_scope "auxclick" (fun ev ->
      if ev.button = 1 && not ev.default_prevented then
        let tab = Option.bind ev.target (fun el -> el.closest "[data-workspace-id]") in
        Option.iter (fun id ->
          ev.prevent_default ();
          Layout_state.close_workspace st (int_of_string id))
          (Option.bind tab (fun el -> el.Ui_services.attr "data-workspace-id")));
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
        ~variant:`ghost ~size:`icon ~transition:"layout 300ms ease-in-out"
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
          if on_journals && not closable then Logseq_el.nothing else
          let tab index (w : L.workspace) =
            workspace_tab st w ~gestures ~window index
              ~closable ~hovered_tab ~active:(w.ws_id = layout.active_ws) in
          row ~key:"ws-items" ~cross:`center ~gap:tab_gap ~padding_horizontal:strip_padding ~min_width:0
            (List.mapi tab window.visible
             @ (if window.show_new then [new_tab ()] else [])
             @ (if window.show_more then more layout else [])))
          window (Signal.value st.Layout_state.gen) journals ])

(* public entry: render the whole tiling area. [main_content] is the
   route-driven view chrome already builds; it is embedded as the main
   leaf's content. *)
let render st ~main_content : t =
  reactive
    (fun (layout : L.t) ->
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

(* chrome-level floating overlay: mounted on the app wrapper above the
   tiling area AND the right dock, so a floating card can travel over
   the strip instead of clipping at the tiling boundary *)
let render_floating st : t =
  reactive
    (fun (layout : L.t) ->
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

(* the strip dock content — chrome mounts this inside the right dock.
   Leaves render newest-first, matching the legacy right sidebar's
   cons ordering *)
let render_strip st : t =
  reactive
    (fun (layout : L.t) ->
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

(* Mounted property areas — declarative LUI views.

   Page level: [title_actions] mounts inside the title row's
   .block-content-wrapper; [page_area] mounts inside the title .ls-block
   after .block-main-container (web parity: a holder div hosting
   .ls-properties-area.ls-page-properties); [bidi_area] mounts in
   .page-inner before the blocks list.

   Block level: [block_area] mounts inside .ls-block after
   .block-main-container (the .ls-block-content-indent slot hosting
   .ls-properties-area.ls-block-properties + .positioned-properties.
   block-below pills); [block_left_chips] mounts inside
   .block-main-content (.positioned-properties.block-left).

   Sidebar: [sidebar_area] fills the emitted
   .ls-sidebar-page-properties host.

   Every area reads a per-key S.area_data signal — S.refresh_all
   re-fetches on sync-db-changes and republishes, so rows re-render
   without DOM surgery. *)

open Promise_ext
open Lui_elements
module D = Properties_data
module S = Properties_state
module V = Properties_value
module Menu = Properties_menu
module W = Wire

(* ---------- row views ---------- *)

type property_drag =
  { drag_source : string
  ; drag_target : string option
  ; drag_order : string list
  }

let move_property_order ~source ~target idents =
  match List.find_index ((=) source) idents, List.find_index ((=) target) idents with
  | Some source_index, Some target_index when source_index <> target_index ->
      let before = source_index > target_index in
      let rec insert = function
        | [] -> []
        | ident :: rest when ident = target ->
            if before then source :: ident :: rest else ident :: source :: rest
        | ident :: rest -> ident :: insert rest
      in
      insert (List.filter ((<>) source) idents)
  | _ -> idents

let property_rows_in_order rows order =
  let by_ident = Hashtbl.create (List.length rows) in
  List.iter (fun row ->
    match D.row_ident row with
    | Some ident -> Hashtbl.replace by_ident ident row
    | None -> ()) rows;
  let ordered =
    List.filter_map (fun ident -> Hashtbl.find_opt by_ident ident) order
  in
  if List.length ordered = List.length rows then ordered else rows

let visible_rows_for_drag rows drag =
  match drag with
  | Some drag -> property_rows_in_order rows drag.drag_order
  | None -> rows

let commit_property_reorder (ctx : V.ctx) ~property_idents ~active_ident ~over_ident ~direction =
  let origin_repo = Runtime.repo () in
  ignore (let* block_id =
    match ctx.block_id with
    | Some id -> Js.Promise.resolve id
    | None ->
        let* owner = D.entity_by_uuid ctx.block_uuid in
        Js.Promise.resolve (Option.get (D.entity_id_of owner))
  in
  if Runtime.repo () <> origin_repo || Ui_services.env_publishing () then
    Js.Promise.resolve ()
  else
    let* _ = D.reorder_display_property ~block_id ~active_ident
      ~over_ident ~direction ~property_idents in
    if Runtime.repo () = origin_repo then S.refresh_all ();
    Js.Promise.resolve ())

(* cljs property-icon: a type/ident glyph beside .property-k; falls
   back to the bullet dot when nothing applies *)
let property_icon row =
  let ident = Option.value (D.row_ident row) ~default:"" in
  let ident =
    if Str_util.starts_with ident ":" then String.sub ident 1 (String.length ident - 1)
    else ident
  in
  let name =
    if ident = "block/tags" then Some "hash"
    else if Str_util.starts_with ident "plugin." then Some "puzzle"
    else
      match D.row_type row with
      | "number" -> Some "number"
      | "date" | "datetime" -> Some "calendar"
      | "checkbox" -> Some "checkbox"
      | "url" -> Some "link"
      | "property" -> Some "letter-p"
      | "page" -> Some "page"
      | "node" -> Some "point-filled"
      | "asset" -> Some "letter-a"
      | _ -> None
  in
  match Node_icon.own (D.row_prop row), name with
  | Some icon, _ -> Icon_picker.icon_el ~size:15. icon
  | None, Some n ->
      Lui_elements.row ~key:"pk-i" ~cross:`center ~opacity:0.5
        [ Icons.icon ~size:15. n ]
  | None, None ->
      Lui_elements.row ~key:"pk-b" ~width:18 ~height:24 ~main:`center ~cross:`center
        ~style_class:"bullet-container"
        [ Ui_components.block_bullet ~font_size:14. () ]

(* the key (name + bullet) opens a retained overlay so property refreshes
   do not reset the active pane. cljs property-key-cp skips the
   .property-icon picker for other-position keys (pills) *)
let key_cell (ctx : V.ctx) ~owner_is_tag ~owner_title ?(icon = true)
    ?(reorder_rows = []) ?drag_state ?(drag_list = "main")
    row : t =
 Lui_elements.custom (fun context parent ->
  if Ui_services.env_publishing () then
    Lui_elements.mount context ?parent (text ~style_class:"property-k" ~value:(D.row_title row) [])
  else
  let anchor_id = "property-key-" ^ ctx.owner_key ^ "-" ^ Option.get (D.row_ident row) in
  let icon_anchor_id = anchor_id ^ "-icon" in
  let prop = D.row_prop row in
  let choose_icon choice =
    let uuid = Option.get (D.entity_uuid_of prop) in
    ignore (let* _ =
      match choice with
      | Icon_picker.Remove ->
          D.remove_block_property ~block_uuid:uuid ~ident:"logseq.property/icon"
      | Icon_picker.Emoji id ->
          D.set_block_property ~block_uuid:uuid ~ident:"logseq.property/icon"
            ~value:(W.Map [W.Keyword "type", W.Keyword "emoji"; W.Keyword "id", W.String id])
      | Icon_picker.Tabler (id, color) ->
          D.set_block_property ~block_uuid:uuid ~ident:"logseq.property/icon"
            ~value:(W.Map
              ([W.Keyword "type", W.Keyword "tabler-icon"; W.Keyword "id", W.String id]
               @ Option.fold ~none:[] ~some:(fun color -> [W.Keyword "color", W.String color]) color))
      in
      S.refresh_all ();
      Js.Promise.resolve ())
  in
  let open_key () =
    match Ui_services.dom_by_id anchor_id with
    | Some anchor ->
        Menu.open_menu ~anchor ~owner_uuid:ctx.block_uuid ~owner_id:ctx.block_id
          ~owner_is_tag ~owner_title ~refresh:ctx.refresh row
    | None -> () in
  let active_ident = Option.value (D.row_ident row) ~default:"" in
  let property_idents = List.filter_map D.row_ident reorder_rows in
  let dragged = ref false in
  let drag_origin = ref None in
  let drag_unsubscribes = ref [] in
  let clear_drag_listeners () =
    List.iter (fun unsubscribe -> unsubscribe ()) !drag_unsubscribes;
    drag_unsubscribes := []
  in
  let drag_state =
    match drag_state with
    | Some st when active_ident <> "" && List.length property_idents > 1 -> Some st
    | _ -> None
  in
  let hit_property x y =
    (* Master uses dnd-kit's closestCenter collision detection: dropping
       near a row still selects the nearest sortable row instead of
       failing a strict rectangle containment test by a fractional pixel. *)
    Ui_services.dom_query_all "[data-property-panel-row]"
    |> List.fold_left (fun best el ->
      if el.Ui_services.attr "data-property-panel-owner" = Some ctx.owner_key
         && el.Ui_services.attr "data-property-panel-list" = Some drag_list then
        match el.Ui_services.attr "data-property-panel-row" with
        | Some ident ->
            let rx, ry, rw, rh = el.Ui_services.rect () in
            let dx = x -. (rx +. (rw /. 2.)) in
            let dy = y -. (ry +. (rh /. 2.)) in
            let distance = (dx *. dx) +. (dy *. dy) in
            (match best with
             | Some (_, best_distance) when best_distance <= distance -> best
             | _ -> Some (ident, distance))
        | None -> best
      else best) None
    |> Option.map fst
  in
  let update_drag x y =
    match drag_state, hit_property x y with
    | Some st, Some target when List.mem target property_idents ->
        let current = Runtime.signal_get st in
        (* Rows move under the stationary pointer while previewing. Once the
           source row crosses the pointer, keep the established drop target
           instead of treating the source hit as a cancellation. *)
        let keep_target =
          target = active_ident
          && (match current with
              | Some cur ->
                  cur.drag_source = active_ident && cur.drag_target <> None
              | None -> false)
        in
        if not keep_target then begin
          let order =
            if target = active_ident then property_idents
            else move_property_order ~source:active_ident ~target property_idents
          in
          let next =
            { drag_source = active_ident
            ; drag_target = Some target
            ; drag_order = order
            }
          in
          if current <> Some next then
            Runtime.signal_set st (Some next)
        end
    | _ -> ()
  in
  let cancel_drag () =
    dragged := true;
    drag_origin := None;
    clear_drag_listeners ();
    Option.iter (fun st -> Runtime.signal_set st None) drag_state
  in
  let finish_drag x y =
    if !dragged then update_drag x y;
    let drop =
      match drag_state, hit_property x y with
      | Some st, Some _ -> Runtime.signal_get st
      | _ -> None
    in
    (match drag_state, drop with
     | Some st, Some drop ->
         Runtime.signal_set st (Some {drop with drag_target = None})
     | Some st, None -> Runtime.signal_set st None
     | None, _ -> ());
    (match drag_state, drop with
     | Some _, Some {drag_target = Some target; _} when !dragged && target <> active_ident ->
         let source_index = List.find_index ((=) active_ident) property_idents in
         let target_index = List.find_index ((=) target) property_idents in
         (match source_index, target_index with
          | Some source_index, Some target_index ->
              let direction = if source_index < target_index then "down" else "up" in
              commit_property_reorder ctx ~property_idents ~active_ident
                ~over_ident:target ~direction
          | _ -> ())
     | _ -> ());
    drag_origin := None;
    clear_drag_listeners ()
  in
  let drag_down (detail : pointer_detail) =
    match drag_state with
    | Some _ when detail.button = 0 ->
        clear_drag_listeners ();
        dragged := false;
        drag_origin := Some (detail.x, detail.y);
        let subscribe name handler =
          (Ui_services.get ()).dom.subscribe_window_event name handler
        in
        drag_unsubscribes :=
          [ subscribe "pointermove" (fun ev ->
              if ev.Ui_services.buttons land 1 <> 0 then
                match !drag_origin with
                | Some (start_x, start_y)
                  when !dragged
                       || sqrt (((ev.x -. start_x) *. (ev.x -. start_x))
                                +. ((ev.y -. start_y) *. (ev.y -. start_y))) >= 8. ->
                    dragged := true;
                    update_drag ev.x ev.y
                | _ -> ()
              else cancel_drag ())
          ; subscribe "pointerup" (fun ev ->
              if ev.Ui_services.button = 0 then finish_drag ev.x ev.y)
          ; subscribe "pointercancel" (fun _ -> cancel_drag ())
          ; subscribe "blur" (fun _ -> cancel_drag ())
          ; subscribe "keydown" (fun ev ->
              if ev.Ui_services.key = Some "Escape" then cancel_drag ())
          ]
    | _ -> ()
  in
  Signal.on_dispose context.Lui_ui.ui_scope cancel_drag;
  Lui_elements.mount context ?parent (Lui_elements.row ~gap:4 ~cross:`center ~min_height:(if icon then 28 else 0) ~min_width:0 ~grow:1.
     ~style_class:"property-key-inner"
     [ (if icon then
          Ui_components.button ~text:"" ~variant:`ghost ~width:18 ~min_width:18
            ~height:28 ~padding:0 ~main:`center ~cross:`center
            ~style_class:"property-icon property-m"
            ~accessibility_identifier:icon_anchor_id
            ~label:(I18n.t "property/set-icon")
            ~on_press:(fun _ ->
              match Ui_services.dom_by_id icon_anchor_id with
              | Some anchor ->
                  Icon_picker.open_picker ~anchor ~del:(Node_icon.own prop <> None)
                    ~on_chosen:choose_icon
              | None -> ())
            [ property_icon row ]
        else Logseq_el.nothing)
     ; Jump_state.target ~key:anchor_id ~owner:ctx.jump_owner ~activate:open_key
       (Ui_components.with_props
       [Ui_components.Prop.font_size "inherit"; Ui_components.Prop.font_weight 400;
        Ui_components.Prop.line_height "20px"; Ui_components.Prop.overflow `hidden;
        Ui_components.Prop.text_overflow `ellipsis]
       (Ui_components.button ~variant:`ghost ~size:`sm ~text_alignment:`start ~grow:1.0
         ?height:(if icon then None else Some 20)
         ~min_width:0
         ~style_class:"property-k jtrigger"
         ~foreground:"var(--ls-primary-text-color)"
         ~padding:0 ~min_height:0
         ~label:(D.row_title row)
         ~text:(D.row_title row)
         ~accessibility_identifier:anchor_id
         ~on_pointer_down:drag_down
         ~on_press:(fun _ -> if not !dragged then open_key ())
         []))
     ]))

let show_panel_bullet row =
  match D.row_type row with
  | ("default" | "url") when D.row_closed_values row = [] ->
      if D.row_many row then D.text_value_blocks (D.row_value row) = []
      else D.value_empty_p (D.row_value row)
  | _ -> true

let value_cell ~(hover : bool Signal.state option) ctx row : t =
  let ctx, row =
    if D.row_is_class_schema row then
      (* The key configures the tag's schema. Its value edits the
         description on the property definition. *)
      let property = D.row_prop row in
      let uuid = Option.get (D.entity_uuid_of property) in
      let ctx =
        { ctx with V.owner_key = ctx.V.owner_key ^ "-" ^ uuid
        ; block_uuid = uuid; block_id = D.entity_id_of property
        ; class_schema = true }
      in
      let description =
        W.Map
          [ W.Keyword "property-id", W.Keyword D.description_ident
          ; W.Keyword "property",
              W.Map [ W.Keyword "logseq.property/type", W.Keyword "default" ]
          ; W.Keyword "value", D.row_description row ]
      in
      ctx, description
    else ctx, row
  in
  let centered =
    D.value_empty_p (D.row_value row)
    || (match D.row_type row with
        | "node" | "checkbox" -> true
        | _ -> false)
  in
  Lui_elements.row ~gap:4 ~cross:(if centered then `center else `start)
    ~grow:1.0 ~main:`start ~min_width:0 ~min_height:28
    ~style_class:"ls-block property-value-container property-value-panel"
    ~transition:Ui_components.block_transition
    ~padding_vertical:0
    ((if show_panel_bullet row then
        [ Lui_elements.row ~key:"vpb" ~cross:`center ~margin_left:2
            ~style_class:"property-panel-bullet"
            ~min_height:24 ~opacity:0.6
            [ Lui_elements.row ~width:16 ~height:24 ~main:`center ~cross:`center
                ~style_class:"bullet-container"
                [ Ui_components.block_bullet ~font_size:14. () ]
            ]
        ]
      else [])
    @ [ (* cljs property.cljs nests the value view inside
           .property-value.property-value-panel-inner (flex flex-1) —
           the class contract is load-bearing for tests, plugins and
           custom CSS *)
        Lui_elements.row ~grow:1.0 ~min_width:0 ~cross:`start
          ~style_class:"property-value property-value-panel-inner"
          [ V.view ~panel_indent:true ~hover ctx row ]
      ])

let panel_row (ctx : V.ctx) ~owner_is_tag ~owner_title ?key_width ?(reorder_rows = []) ?drag_state
    ?(drag_list = "main") row : t =
 Lui_elements.scoped (fun context ->
  let sched = context.Lui_ui.ui_scheduler in
  (* cljs .property-panel-edit-btn reveals while the pointer is over
     the whole property-pair, so the hover signal lives at row level
     and value cells read it through [view ?hover] *)
  let hover = Signal.state sched false in
  (Ui_components.with_props [Ui_components.Prop.padding_right 12]
   (Lui_elements.row ~gap:12 ~cross:`start ~grow:1.0 ~min_width:0 ~min_height:28 ~shrink:0.
    ?key:(D.row_ident row)
    ~style_class:
      ("property-pair property-panel-row"
      ^ (if D.value_empty_p (D.row_value row) then
           " property-panel-row-empty"
         else ""))
    ~padding_horizontal:0
    ~data_attrs:
      ([ ("data-property-type", D.row_type row)
       ; ("data-property-panel-owner", ctx.owner_key)
       ; ("data-property-panel-list", drag_list) ]
       @ (match D.row_ident row with
          | Some ident -> ["data-property-panel-row", ident]
          | None -> []))
    ~on_pointer_enter:(fun _ ->
      Signal.set hover true;
      Runtime.flush ())
    ~on_pointer_leave:(fun _ ->
      if Runtime.signal_get hover then (
        Signal.set hover false;
        Runtime.flush ()))
    [ Ui_parts.int_prop Lui_protocol.WidthValue ?value_signal:key_width
      (column ~shrink:0. ~min_width:0 ~max_width:360 ~cross:`stretch ~gap:0
        ~main:`center ~min_height:28
        ~foreground:"var(--ls-primary-text-color)"
        ~style_class:"property-key-panel"
        [ key_cell ctx ~owner_is_tag ~owner_title ~reorder_rows ?drag_state ~drag_list row ])
    ; value_cell ~hover:(Some hover) ctx row
    ])))

(* Hidden and class-schema rows are independent sortable lists in master. They
   use the same drag machinery as the main panel without sharing its drop
   target or keyed identity space. *)
let reorderable_rows_view (ctx : V.ctx) ~owner_is_tag ~owner_title ?key_width ~drag_list rows : t =
  if rows = [] then Logseq_el.nothing else
  Lui_elements.scoped (fun context ->
    let drag_state = Signal.state context.Lui_ui.ui_scheduler None in
    let rows_sig =
      Signal.map
        (fun drag -> visible_rows_for_drag rows drag)
        (Signal.value drag_state)
    in
    let row_key row = Option.value (D.row_ident row) ~default:"" in
    keyed ~source:rows_sig ~key:row_key ~cmp:String.compare
      ~mount:(fun row_sig ->
        let row = Signal.get row_sig in
        panel_row ctx ~owner_is_tag ~owner_title ?key_width ~reorder_rows:rows ~drag_state ~drag_list row))

(* Hidden-row disclosure is per block, matching master's
   *show-hidden-properties-block-ids*. It is independent from the global
   `p a` worker visibility command. *)
let toggle_row (ctx : V.ctx) : t =
  let visible = S.hidden_row_visible ctx.block_uuid in
  let label =
    I18n.t
      (if visible then "property/collapse-hidden-properties"
       else "property/show-hidden-properties")
  in
  Ui_components.with_props [Ui_components.Prop.padding_right 12]
  (row ~gap:0 ~padding_horizontal:0 ~min_width:0
    ~style_class:"property-pair property-panel-row hidden-properties-toggle-row"
    [ column ~min_width:80 ~max_width:200 ~style_class:"property-key-panel"
        ~main:`center ~min_height:28
        [ Ui_components.button ~variant:`ghost ~size:`sm ~text_alignment:`start
            ~icon:(`app (if visible then "chevron-up"
                         else "chevron-down"))
            ~style_class:"property-key-inner hidden-properties-toggle-key"
            ~min_height:28 ~foreground:"var(--ls-primary-text-color)"
            ~grow:1. ~min_width:0 ~padding:0
            ~label ~text:label
            ~on_press:(fun _ -> S.toggle_hidden_row ctx.block_uuid)
            []
        ]
    ])

(* split rows into block-left chips, block-below pills and panel rows *)
let partition_rows rows =
  let left, rest =
    List.partition
      (fun r -> D.row_position r = "block-left")
      rows
  in
  let below, panel =
    List.partition
      (fun r ->
        D.row_position r = "block-below")
      rest
  in
  (left, below, panel)

(* cljs show-hidden-properties-toggle-button?: the toggle row only
   renders when the owning surface is the current route page or the
   zoom root block — hidden props on ordinary blocks stay unreachable *)
let can_toggle_hidden (ctx : V.ctx) ~below_rows =
  match !Runtime.current_route with
  | Some (Model.Block_zoom u) ->
      u = ctx.block_uuid && below_rows = []
  | _ -> (
      match !Runtime.current_page with
      | Some (p : Model.page) -> p.page_uuid = Some ctx.block_uuid
      | None -> false)

(* panel rows + hidden rows (when toggled) + the toggle row itself —
   class pages host hidden props in the class section instead.
   [has_hidden]: while expanded the worker merges hidden rows into
   [d.rows] (carrying logseq.property/hide?) and leaves [d.hidden]
   empty — count both shapes or the toggle would disappear on expand. *)
(* A blank autosave can move the row into hidden-properties. Keep the
   editing occurrence mounted through that refresh. *)
let active_hidden_row ctx editing (d : S.area_data) =
  match editing with
  | None -> None
  | Some (uuid, scope) ->
      List.find_opt (fun row ->
        D.ref_uuid (D.row_value row) = Some uuid
        && Option.exists (fun ident -> V.text_editor_scope ctx ident = scope)
             (D.row_ident row))
        d.hidden

let visible_panel_rows ~show_hidden active (d : S.area_data) =
  if show_hidden then d.rows, d.hidden
  else match active with
    | None -> d.rows, []
    | Some row ->
        let order_key row =
          let property = D.row_prop row in
          let order = D.gets property "block/order" in
          Option.is_none order, order, D.ref_uuid property
        in
        let rows = List.stable_sort
            (fun a b -> compare (order_key a) (order_key b))
            (row :: d.rows) in
        rows, []

let panel_aux_children (ctx : V.ctx) ~owner_is_tag ~owner_title ~can_toggle ~key_width
    ~show_hidden active
    (d : S.area_data) : t list =
  let has_hidden = d.hidden <> [] in
  let _, revealed = visible_panel_rows
      ~show_hidden:(show_hidden && not owner_is_tag) active d in
  (if not owner_is_tag && can_toggle && has_hidden then [ toggle_row ctx ] else [])
  @ [ reorderable_rows_view ctx ~owner_is_tag ~owner_title ~key_width ~drag_list:"hidden" revealed ]

let panel_view (ctx : V.ctx) ~owner_is_tag ~owner_title ~can_toggle d : t =
 Lui_elements.scoped (fun context ->
  let () = Editor_state.ensure context in
  let hidden_rows_sig = S.hidden_rows_signal context in
  let drag_state = Signal.state context.Lui_ui.ui_scheduler None in
  let editing_sig = Editor_state.editing_target_sig () in
  let rows_for_drag drag =
    let show_hidden = S.hidden_row_visible ctx.block_uuid in
    let editing = Signal.get editing_sig in
    let active = active_hidden_row ctx editing d in
    let rows, _ =
      visible_panel_rows ~show_hidden:(show_hidden && not owner_is_tag) active d
    in
    visible_rows_for_drag rows drag
  in
  let foreign_version = Signal.state context.Lui_ui.ui_scheduler 0 in
  let bridge signal =
    (* Editor state uses the app scheduler while this panel owns its own
       scheduler, so it cannot participate directly in a same-scheduler
       Signal.map2. Bump a panel-local version when either foreign signal
       publishes; the row derivation reads their settled values then. *)
    ignore (Signal.own context.Lui_ui.ui_scope
      (Signal.subscribe ~emit_initial:false signal (fun _ ->
         Signal.update foreign_version succ)))
  in
  bridge hidden_rows_sig;
  bridge editing_sig;
  let rows_sig =
    Signal.map2
      (fun drag _ -> rows_for_drag drag)
      (Signal.value drag_state) (Signal.value foreign_version)
  in
  let row_key row = Option.value (D.row_ident row) ~default:"" in
  let panel_width = Signal.state context.ui_scheduler 0. in
  let intrinsic_width = Signal.state context.ui_scheduler 0. in
  let record_width state width =
    if width > 0. && Signal.get_state state <> width then Runtime.signal_set state width in
  let panel_id = "property-panel-" ^ ctx.owner_key in
  let probe_id = panel_id ^ "-label-width" in
  let measure id state adjustment =
    Ui_effect.task ~scope:context.ui_scope (Ui_services.dom_measure_rect id)
      ~ok:(fun (_, _, width, _) -> if width > 0. then record_width state (width +. adjustment))
      ~error:(fun _ -> ()) in
  let measure_panel () = measure panel_id panel_width (-12.) in
  let scope = context.Lui_ui.ui_scope in
  let viewport = Ui_services.viewport_width_signal ~scheduler:context.ui_scheduler ~scope in
  ignore (Signal.own scope (Signal.subscribe ~emit_initial:false viewport (fun _ -> measure_panel ())));
  let key_width = Logseq_el.own context (Signal.map2
      (fun available intrinsic ->
        if available <= 0. || intrinsic <= 0. then 150
        else int_of_float (min (Float.ceil intrinsic) (min 360. (Float.floor (available *. 0.45)))))
      (Signal.value panel_width) (Signal.value intrinsic_width)) in
  let measure_keys =
    reactive
      (fun _ ->
        let shown = S.hidden_row_visible ctx.block_uuid && not owner_is_tag in
        let active = active_hidden_row ctx (Signal.get editing_sig) d in
        let rows, revealed = visible_panel_rows ~show_hidden:shown active d in
        let labels = List.map D.row_title (rows @ revealed) in
        let labels =
          if can_toggle && not owner_is_tag && d.hidden <> [] then
            let label = I18n.t (if shown then "property/collapse-hidden-properties"
              else "property/show-hidden-properties") in
            label :: labels
          else labels in
        Ui_components.with_props [Ui_components.Prop.position `absolute]
          (column ~cross:`start ~foreground:"transparent"
             ~accessibility_identifier:probe_id
             ~data_attrs:["aria-hidden", "true"]
             ~on_appear:(fun () -> measure probe_id intrinsic_width 22.)
             ~on_frame:(fun frame -> if frame.width > 0. then record_width intrinsic_width (frame.width +. 22.))
             (List.map (fun value ->
                text ~value ~white_space:`nowrap ~font_size:"inherit"
                  ~font_weight:400 ~line_height:"20px" []) labels)))
      (Signal.value foreign_version) in
  Ui_components.with_props [Ui_components.Prop.position `relative]
    (column ~gap:0 ~min_width:0 ~corner_radius:6 ~style_class:"properties-panel"
    ~accessibility_identifier:panel_id ~on_appear:measure_panel
    ~on_frame:(fun frame -> record_width panel_width (frame.width -. 12.))
    [ measure_keys
    ; keyed ~source:rows_sig ~key:row_key ~cmp:String.compare
        ~mount:(fun row_sig ->
          let row = Signal.get row_sig in
          panel_row ctx ~owner_is_tag ~owner_title
          ~key_width ~reorder_rows:d.rows
          ~drag_state row)
    ; reactive
        (fun _ ->
          let editing = Signal.get editing_sig in
          Logseq_el.fragment
            (panel_aux_children ctx ~owner_is_tag ~owner_title ~can_toggle ~key_width
               ~show_hidden:(S.hidden_row_visible ctx.block_uuid)
               (active_hidden_row ctx editing d) d))
        (Signal.value foreign_version)
    ]))

(* ---------- pills (block-below) ---------- *)

(* cljs bottom-property-pill-cp: inline-flex pill = [key + ":"] row
   then .bottom-property-content value — all on one line *)
let pill_view ?(expanded = false) ?(truncated = false) (ctx : V.ctx)
    ~owner_is_tag ~owner_title prow : t =
 Lui_elements.custom (fun context parent ->
  let hover = Signal.state context.Lui_ui.ui_scheduler false in
  (* The checkbox focus ring extends beyond the value row. The pill
     still clips its contents at the outer edge. *)
  let kind = D.row_type prow in
  let value_overflow = if kind = "checkbox" then `visible else `hidden in
  let value = V.view ~bottom_pill:true ~bottom_expanded:expanded ~hover:(Some hover) ctx prow in
  let value =
    if truncated && List.mem kind ["number"; "checkbox"] then
      (* Numeric text and the checkbox indicator both need their full width. *)
      view_that_fits ~grow:1. ~width:0 ~min_width:0 ~orientation:`horizontal
        [value; box ~width:0 ~height:0 []]
    else value
  in
  let node = Lui_elements.mount context ?parent (Ui_components.property_pill ~expanded
    ~key:("pp-" ^ Option.value (D.row_ident prow) ~default:"x")
    [ Lui_elements.row ~gap:0 ~cross:`center ~shrink:0.
        [ key_cell ctx ~owner_is_tag ~owner_title ~icon:false prow
        ; text ~value:":"
            ~data_attrs:[ ("style", "user-select:none") ] []
        ]
    ; Ui_components.with_props
        [ Ui_components.Prop.font_size "0.875rem"
        ; Ui_components.Prop.overflow value_overflow ]
        (Lui_elements.row ~gap:4 ~cross:`center ~min_height:20 ~min_width:0 ~grow:1. ~shrink:1.
           ~style_class:"bottom-property-content property-value-container"
           [ value ])
    ]) in
  Ui_components.Prop.set context node (Ui_components.Prop.pointer_enabled true);
  Lui_ui.on_event context node (function
    | Lui_protocol.PointerEnter _ -> Runtime.signal_set hover true
    | Lui_protocol.PointerLeave _ -> Runtime.signal_set hover false
    | _ -> ());
  node)

let bottom_pills_expanded = Signal.state_slot "bottom-pills-expanded"

let pills_view ctx ~owner_is_tag ~owner_title below_rows : t =
 let below_rows = List.filter
   (fun row -> D.row_ident row <> Some "logseq.property/icon") below_rows in
 if below_rows = [] then Logseq_el.nothing else
 Lui_elements.scoped (fun context ->
  (* The painted block can be reconciled after saving a value. Keep
     expansion in the occurrence's state scope across that refresh. *)
  let context = Lui_ui.child_context context ("bottom-pills:" ^ ctx.V.owner_key) in
  let expanded = Signal.state_at context.Lui_ui.ui_scheduler context.Lui_ui.ui_state_scope
      bottom_pills_expanded false in
  let restore_control_focus = ref false in
  let control is_expanded =
    let control_id = "bottom-pills-control-" ^ ctx.V.owner_key
      ^ (if is_expanded then "-collapse" else "-expand") in
    Lui_elements.row ~shrink:0. ~cross:`center
      [Ui_components.with_props
        [Ui_components.Prop.font_size "0.75rem"; Ui_components.Prop.line_height "16px";
         Ui_components.Prop.font_weight 500;
         Ui_components.Prop.shadow "inset 0 0 0 1px var(--ls-border-color)"]
      (Ui_components.button ~variant:`secondary ~size:`sm ~height:24 ~min_height:24
        ~gap:4 ~padding_horizontal:8 ~padding_vertical:0 ~corner_radius:9999
        ~background:"var(--ls-secondary-background-color)" ~foreground:"var(--ls-primary-text-color)"
        ~style_class:"bottom-property-control-btn bottom-property-expand-btn pdf-export-exclude"
        ~accessibility_identifier:control_id
        ~label:(I18n.t (if is_expanded then "property/collapse-bottom-pills" else "property/expand-bottom-pills"))
        ~text:(I18n.t (if is_expanded then "property/collapse-bottom-pills" else "property/expand-bottom-pills"))
        ~icon:(if is_expanded then `chevron_up else `chevron_down)
        ~data_attrs:["aria-expanded", string_of_bool is_expanded; "data-bottom-row-nav", "true"]
        ~on_appear:(fun _ ->
          if !restore_control_focus then begin
            restore_control_focus := false;
            Option.iter (fun el -> el.Ui_services.focus ()) (Ui_services.dom_by_id control_id)
          end)
        ~on_press:(fun _ ->
          restore_control_focus := true;
          Runtime.signal_set expanded (not is_expanded)) [])] in
  let pill ?(truncated = false) ~variant ~expanded prow =
    let ctx = {ctx with V.owner_key = ctx.V.owner_key ^ ":bottom:" ^ variant} in
    pill_view ~expanded ~truncated ctx ~owner_is_tag ~owner_title prow in
  let strip ~variant ~expanded rows =
    Lui_elements.row ~gap:8 ~cross:`center ~min_width:0
      ~flex_wrap:(if expanded then `wrap else `nowrap)
      ~style_class:"bottom-properties-pills-strip"
      (List.map (pill ~variant ~expanded) rows) in
  let collapsed () =
    let slot value = Ui_components.with_props [Ui_components.Prop.overflow `hidden]
      (Lui_elements.row ~width:0 ~grow:1. ~min_width:0 [value]) in
    let rec fitting index = function
      | [] -> Logseq_el.nothing
      | prow :: rest ->
          let natural = pill ~variant:("fit-" ^ string_of_int index) ~expanded:false prow in
          let preferred = match rest with
            | [] -> natural
            | _ -> Lui_elements.row ~cross:`center ~min_width:0
                [natural; slot (column ~grow:1. ~min_width:0 ~margin_left:8
                  [fitting (index + 1) rest])] in
          let truncated = pill ~variant:("truncate-" ^ string_of_int index)
            ~expanded:false ~truncated:true prow in
          view_that_fits ~min_width:0 ~orientation:`horizontal
            [preferred; Lui_elements.row ~min_width:0
              [slot (Ui_parts.float_prop Lui_protocol.ShrinkValue ~value:1.
                 (Ui_components.with_props [Ui_components.Prop.grow 1.] truncated))]] in
    view_that_fits ~min_width:0 ~orientation:`horizontal
      [ strip ~variant:"natural" ~expanded:false below_rows
      ; Lui_elements.row ~gap:6 ~cross:`center ~min_width:0
          [ Ui_components.with_props [Ui_components.Prop.width 0; Ui_components.Prop.grow 1.]
              (fitting 0 below_rows)
          ; control false ] ] in
  (Ui_components.with_props
    [ Ui_components.Prop.font_size "0.875rem"; Ui_components.Prop.overflow `hidden ]
    (column ~gap:4 ~grow:1.0
       ~min_width:0 ~style_class:"positioned-properties block-below"
    [ Ui_parts.int_prop Lui_protocol.MaxHeight
        ~value:(reactive (fun expanded -> if expanded then 384 else 32) (Signal.value expanded))
      (Ui_parts.string_prop Lui_protocol.DataAttrs
        ~value:(reactive (fun expanded -> Lui_protocol.data_attrs_encode
          ["data-expanded", string_of_bool expanded;
           "data-bottom-properties-row", ctx.V.block_uuid]) (Signal.value expanded))
      (row ~gap:6 ~cross:`center ~grow:1.0
        ~min_width:0 ~style_class:"bottom-properties-row"
        ~padding_vertical:4
        [ column ~grow:1. ~min_width:0
            [reactive (fun expanded ->
              if expanded then
                Lui_elements.row ~gap:6 ~cross:`start ~min_width:0
                  [ Ui_components.with_props [Ui_components.Prop.width 0; Ui_components.Prop.grow 1.]
                      (strip ~variant:"expanded" ~expanded:true below_rows)
                  ; control true ]
              else collapsed ()) (Signal.value expanded)]
        ]))
    ])))

(* cljs new-property: .ls-new-property > secondary sm button with a
   plus icon *)
let new_property_btn (ctx : V.ctx) ~for_class ~owner_title : t =
  row ~gap:0 ~style_class:"ls-new-property pdf-export-exclude"
    ~margin_top:(if for_class then 0 else 8)
    [ (Lui_elements.custom (fun context parent ->
        (* The trigger key is the popover's identity. Deriving it from
           the host node id makes every async panel refresh look like a
           different trigger and tears down a just-opened picker before
           it can paint. *)
        let trigger_key = "new-property-" ^ ctx.owner_key in
        Lui_elements.mount context ?parent (Properties_dialog.trigger ~key:trigger_key
          ~remove:false
          ~target:(fun () -> Some
            { Properties_dialog.uuid = ctx.block_uuid
            ; uuids = []
            ; db_id = ctx.block_id
            ; is_tag = for_class
            ; title = owner_title })
          (fun open_ -> Ui_components.button ~variant:`secondary ~size:`sm
              ~icon:(`app "plus") ~style_class:"jtrigger"
              ~label:(I18n.t "property/add-new")
              ~text:(I18n.t "property/add-new")
              ~on_press:(fun _ -> open_ ()) []))))
    ]

(* ---------- block area ---------- *)

let block_key uuid = "block:" ^ uuid

(* one get-blocks render-data call supplies the positioned property
   maps, the display-properties rows, and the block's own attrs.
   Drop icon/query/class-properties from the panel — master shows the
   icon as the block bullet only, never as an Icon property row. *)
let block_fetch uuid (publish : S.area_data -> unit) : unit Js.Promise.t =
  let* block_w = D.block_render_data ~show_hidden:(S.show_empty_enabled uuid) uuid in
  publish (S.area_data_of_block_wire block_w);
  Js.Promise.resolve ()

let block_state (context : Lui_ui.ui_context) uuid =
  S.area_state context ~key:(block_key uuid) ~fetch:(block_fetch uuid)

let block_ctx ~scope ~owner_key uuid key : V.ctx =
  { owner_key
  ; jump_owner = Jump_state.owner ~scope ~container:uuid
  ; block_uuid = uuid
  ; block_id = None
  ; refresh = (fun () -> S.refresh_key key)
  ; is_page = false
  ; class_schema = false
  }

let empty_block_properties () =
  if Ui_services.env_paints_caret () then Logseq_el.fragment []
  else Logseq_el.nothing

(* panel — mounts as the .ls-block-content-indent child of .ls-block;
   empty when there is nothing to show. The block-below pills mount
   separately inside .block-content ([block_below_pills]), matching cljs
   where they sit between the editor row and the reactions *)
let block_area ~scope ~uuid : t =
 Lui_elements.scoped (fun context ->
  let key = block_key uuid in
  let st = block_state context uuid in
  let indent children =
    Ui_components.with_props [Ui_components.Prop.padding_left 45]
      (column ~gap:2 ~style_class:"ls-block-content-indent" children)
  in
    (reactive
       (fun (d : S.area_data) ->
          if d.rows = [] && d.hidden = [] then
            if Ui_services.env_paints_caret () then Logseq_el.fragment []
            else indent []
          else
            let ctx = block_ctx ~scope ~owner_key:(scope ^ ":panel:" ^ key) uuid key in
            indent
              [ column ~key:("parea-" ^ uuid)
                  ~accessibility_identifier:uuid
                  ~style_class:"ls-properties-area ls-block-properties"
                  ~margin_top:2 ~margin_left:7
                  [ panel_view ctx ~owner_is_tag:false
                      ~owner_title:""
                      ~can_toggle:
                        (can_toggle_hidden ctx ~below_rows:d.below)
                      d
                  ]
              ])
       (Signal.value st)))

(* below pills: .positioned-properties.block-below mounts inside the
   block-content column below the title row *)
let block_below_pills ~scope ~uuid : t =
 Lui_elements.scoped (fun context ->
  let key = block_key uuid in
  let st = block_state context uuid in
    (reactive
       (fun (d : S.area_data) ->
          if d.below = [] then
            empty_block_properties ()
          else
            let ctx = block_ctx ~scope ~owner_key:(scope ^ ":below:" ^ key) uuid key in
            pills_view ctx ~owner_is_tag:false ~owner_title:"" d.below)
       (Signal.value st)
       ~equal:(fun (a : S.area_data) (b : S.area_data) -> a.below = b.below)))

(* left chips: .positioned-properties.block-left inline in
   .block-main-content *)
let block_left_chips ~page_title ~scope ~uuid : t =
 Lui_elements.scoped (fun context ->
  let key = block_key uuid in
  let st = block_state context uuid in
    (reactive
       (fun (d : S.area_data) ->
          if d.left = [] then
            (* cljs block-positioned-properties renders nothing when the
               position has no properties *)
            empty_block_properties ()
          else
            let ctx = block_ctx ~scope ~owner_key:(scope ^ ":left:" ^ key) uuid key in
            row ~gap:4 ~cross:`center ~margin_top:(if page_title then 15 else 0)
              ?min_height:(if page_title then None else Some 24) ~shrink:0.
              ~style_class:"positioned-properties block-left"
              (List.map
                 (fun r ->
                   row ~gap:2 ~cross:`center
                     ~style_class:"property-value-inner"
                     [ (* value views carry ~grow:1.0 to fill their
                          panel column — a positioned chip must hug its
                          content instead, else the chip eats the whole
                          block-row and crushes the title *)
                       Ui_components.with_props
                         [ Ui_components.Prop.grow 0. ]
                         (V.view ~positioned:true
                            ~positioned_icon_size:(if page_title then 24. else 18.)
                            ~hover:None ctx r) ])
                 d.left))
       (Signal.value st)
       ~equal:(fun (a : S.area_data) (b : S.area_data) -> a.left = b.left)))

(* right chips: .positioned-properties.block-right inside
   .ls-block-right (cljs block-positioned-properties :block-right —
   e.g. the task priority pill) *)
let block_right_data_signal context uuid =
  Signal.value (block_state context uuid)

let block_right_chips ~scope ~uuid : t =
 Lui_elements.scoped (fun context ->
  let key = block_key uuid in
  let st = block_state context uuid in
    (reactive
       (fun (d : S.area_data) ->
          if d.right = [] then
            empty_block_properties ()
          else
            let ctx = block_ctx ~scope ~owner_key:(scope ^ ":right:" ^ key) uuid key in
            row ~gap:2 ~cross:`center
              ~style_class:"positioned-properties block-right"
              (List.map
                 (fun r ->
                   row ~gap:2 ~cross:`center
                     ~style_class:"property-value-inner"
                     [ Ui_components.with_props
                         [ Ui_components.Prop.grow 0. ]
                         (V.view ~positioned:true ~hover:None ctx r) ])
                 d.right))
       (Signal.value st)
       ~equal:(fun (a : S.area_data) (b : S.area_data) -> a.right = b.right)))

(* ---------- title actions ---------- *)

let page_key = S.page_area_key

(* cljs db-page-title-actions: "Add icon" (always) + "Set property"
   ("Add tag property" on tag pages). The icon picker's imperative
   open needs a real anchor element — the actions row itself, resolved
   by id.

   Hover-only like the cljs version (opacity:0 until
   .block-content-wrapper:hover): the parent wires [hover] from
   pointer enter/leave — which is also the only hover channel on the
   native backends, where no stylesheet can fade the row in. The row
   listens for its own pointer events too: rendered absolutely above
   the wrapper, hovering it can leave the wrapper's bounds. *)
let title_actions ~(hover : bool Signal.state) ?(slots : t list = [])
    (p : Model.page) : t =
 Lui_elements.scoped (fun _ ->
  let uuid = Option.value ~default:"" p.Model.page_uuid in
  let anchor_id = "pta-" ^ uuid in
  (* cljs shui/button sm + "px-2 py-0 h-6 text-xs text-muted-foreground":
     a 24px ghost text button, 12px text, 8px horizontal padding *)
  let add_btn ?a11y text on_press =
    Ui_components.with_props
      [ Ui_components.Prop.font_size "12px"; Ui_components.Prop.line_height "16px" ]
      (Ui_components.button ~variant:`ghost ~size:`sm ~text_alignment:`start
         ~style_class:"as-ghost" ~height:24 ~padding_horizontal:8
         ~padding_vertical:0
         ~foreground:"hsl(var(--muted-foreground))"
         ?accessibility_identifier:a11y ~label:text ~text ~on_press [])
  in
    (Ui_components.with_props
       [ Ui_components.Prop.position `absolute
       ; Ui_components.Prop.inset_top (-20.) ]
       (row ~key:"pta" ~accessibility_identifier:anchor_id
       ~cross:`center ~gap:8
       ~style_class:"ls-page-title-actions"
       ~opacity:(reactive (fun h -> if h then 1. else 0.) (Signal.value hover))
       ~on_pointer_enter:(fun _ ->
         Signal.set hover true;
         Runtime.flush ())
       ~on_pointer_leave:(fun _ ->
         if Runtime.signal_get hover then (
           Signal.set hover false;
           Runtime.flush ()))
       ([ (* cljs shows "Add icon" only while the page has no icon;
             once one exists the icon button itself is the edit path *)
          (if p.Model.page_icon <> None then box ~key:"ic-off" []
         else
           add_btn
           (I18n.t "command.editor/add-property-icon")
           (fun _ ->
             match Ui_services.dom_query ("#" ^ anchor_id) with
             | Some anchor ->
                 Icon_picker.open_picker ~anchor
                   ~del:(p.Model.page_icon <> None)
                   ~on_chosen:(fun c ->
                     let op =
                       match c with
                       | Icon_picker.Remove ->
                           Outliner_ops.op "remove-block-property"
                             [ Wire.Uuid uuid
                             ; Wire.Keyword "logseq.property/icon" ]
                       | Icon_picker.Emoji id ->
                           Outliner_ops.op "set-block-property"
                             [ Wire.Uuid uuid
                             ; Wire.Keyword "logseq.property/icon"
                             ; Wire.Map
                                 [ Wire.Keyword "type"
                                 , Wire.Keyword "emoji"
                                 ; Wire.Keyword "id", Wire.String id ] ]
                       | Icon_picker.Tabler (id, color) ->
                           Outliner_ops.op "set-block-property"
                             [ Wire.Uuid uuid
                             ; Wire.Keyword "logseq.property/icon"
                             ; Wire.Map
                                 ([ Wire.Keyword "type"
                                  , Wire.Keyword "tabler-icon"
                                  ; Wire.Keyword "id", Wire.String id ]
                                 @ (match color with
                                    | Some c ->
                                        [ Wire.Keyword "color"
                                        , Wire.String c ]
                                    | None -> [])) ]
                     in
                     ignore
                       (let* _ = Outliner_ops.apply [ op ] in
                       !Runtime.reload_current_view ()))
             | None -> ()))
       ; (if p.Model.page_is_tag then
            add_btn ~a11y:(anchor_id ^ "-prop")
              (I18n.t "class/add-property") (fun _ ->
                match Ui_services.dom_query ("#" ^ anchor_id ^ "-prop") with
                | Some anchor ->
                    Properties_dialog.open_for_anchor_el anchor
                      { Properties_dialog.uuid
                      ; uuids = []
                      ; db_id = p.Model.page_db_id
                      ; is_tag = true
                      ; title = p.Model.page_title
                      }
                | None -> ())
          else if p.Model.page_is_property then
            (* cljs: a property page's title action opens its config
               dropdown (property-dropdown page nil {}) *)
            add_btn ~a11y:(anchor_id ^ "-prop")
              (I18n.t "ui/configure") (fun _ ->
                match Ui_services.dom_query ("#" ^ anchor_id ^ "-prop") with
                | Some anchor ->
                    ignore
                      (let* prop = D.entity_by_uuid uuid in
                       match D.untag prop, D.getk (D.untag prop) "db/ident" with
                       | W.Map fields, Some ident ->
                           (* the row-shape display map carries the
                              property's closed values; a bare entity
                              does not *)
                           let* closed = D.closed_values (W.Keyword ident) in
                           let prop =
                             W.Map ((W.Keyword "property/closed-values", closed) :: fields)
                           in
                            Menu.open_menu ~anchor ~owner_uuid:uuid
                              ~owner_id:p.Model.page_db_id ~owner_is_tag:false
                              ~owner_title:p.Model.page_title
                              ~refresh:S.refresh_all ~has_owner:false
                              (W.Map
                                 [ (W.Keyword "property", prop)
                                 ; (W.Keyword "property-id", W.Keyword ident) ]);
                           Js.Promise.resolve ()
                       | _ -> Js.Promise.resolve ())
                | None -> ())
          else
            add_btn ~a11y:(anchor_id ^ "-prop")
              (I18n.t "property/set-property") (fun _ ->
                match Ui_services.dom_query ("#" ^ anchor_id ^ "-prop") with
                | Some anchor ->
                    Properties_dialog.open_for_anchor_el anchor
                      { Properties_dialog.uuid
                      ; uuids = []
                      ; db_id = p.Model.page_db_id
                      ; is_tag = false
                      ; title = p.Model.page_title
                      }
                | None -> ()))
        ] @ slots))))

(* ---------- class schema section (tag pages) ---------- *)

let class_section (ctx : V.ctx) ~owner_title (class_rows : W.t list) : t =
  column ~gap:4 ~margin_top:8
    [ Ui_components.with_props
        [ Ui_components.Prop.font_size "0.875rem" ]
        (column ~gap:2 ~style_class:"property-key"
        ~min_width:160 ~min_height:28 ~main:`center
        ~data_attrs:[ ("style", "font-size:15px") ]
        [ row ~gap:4 ~cross:`center
            ~style_class:"property-key-inner"
            [ icon ~name:(`app "letter-p") ~point_size:14 []
            ; text
                ~value:(I18n.t "property.built-in/class-properties")
                ~style_class:"property-k"
                ~data_attrs:
                  [ ("style", "display:flex;user-select:none;width:100%")
                  ]
                []
            ]
        ; text ~value:(I18n.t "class/tag-properties-desc")
            ~foreground:
              "var(--ls-secondary-text-color, hsl(var(--muted-foreground)))"
            ~data_attrs:[ ("style", "margin-left:20px") ] []
        ])
    ; column ~gap:4
        [ reorderable_rows_view ctx ~owner_is_tag:true ~owner_title ~drag_list:"class" class_rows
        ; column ~margin_left:20
            [ new_property_btn ctx ~for_class:true ~owner_title ]
        ]
    ]

(* ---------- page area ---------- *)

(* cljs: the page surface attaches .ls-properties-area only when there
   are rows to show (or a class section for tag pages); bidirectional
   groups live in .page-inner before .ls-page-blocks *)
let page_fetch ~uuid ~is_tag ~db_id (publish : S.area_data -> unit) :
    unit Js.Promise.t =
  let* data = S.fetch_page_area ~uuid ~is_tag ~db_id in
  publish data;
  Js.Promise.resolve ()

let page_state context (page : Model.page) =
  let uuid = Option.get page.page_uuid in
  S.area_state context ~key:(page_key uuid)
    ~fetch:(page_fetch ~uuid ~is_tag:page.page_is_tag ~db_id:page.page_db_id)

let page_ctx ~scope (p : Model.page) key uuid : V.ctx =
  { owner_key = key
  ; jump_owner = Jump_state.owner ~scope ~container:uuid
  ; block_uuid = uuid
  ; block_id = p.Model.page_db_id
  ; refresh = (fun () -> S.refresh_key key)
  ; is_page = true
  ; class_schema = false
  }

(* the properties block inside the title's .ls-block — a holder div
   carrying .ls-properties-area.ls-page-properties, the class section
   on tag pages, or the "Add property" button elsewhere *)
let page_area ~scope (p : Model.page) : t =
 Lui_elements.custom (fun context parent ->
  let uuid = Option.value ~default:"" p.Model.page_uuid in
  if uuid = "" then
    Lui_elements.mount context ?parent (column ~gap:0 [])
  else
    let () = Editor_state.ensure context in
    let key = page_key uuid in
    let st = page_state context p in
    (* cljs db-properties-cp is a child of the title .ls-block only
       while the title isn't collapsed *)
      Lui_elements.mount context ?parent (reactive
         (fun (collapse : Editor_state.collapse_view) ->
          reactive (fun (d : S.area_data) ->
            let title_collapsed =
              not (Editor_state.String_set.mem uuid collapse.cv_expanded)
              && (Editor_state.String_set.mem uuid collapse.cv_collapsed
                  || p.Model.page_is_tag || p.Model.page_is_property)
            in
            if title_collapsed then column ~gap:0 []
            else if
              (not p.Model.page_is_tag)
              && (not p.Model.page_is_property)
              && d.rows = []
              && d.hidden = []
            then column ~gap:0 []
            else
              let ctx = page_ctx ~scope p key uuid in
              column ~key:("parea-" ^ uuid)
                ~accessibility_identifier:uuid
                ~style_class:"ls-properties-area ls-page-properties"
                ~margin_top:16
                [ panel_view ctx ~owner_is_tag:p.Model.page_is_tag
                    ~owner_title:p.Model.page_title
                    ~can_toggle:(can_toggle_hidden ctx ~below_rows:[])
                    d
                ; (if p.Model.page_is_tag then
                     class_section ctx ~owner_title:p.Model.page_title
                       d.class_rows
                   else if p.Model.page_is_property then
                     (* master property pages have Configure in the
                        title actions only — no "Add property" row *)
                     Logseq_el.nothing
                   else
                     new_property_btn ctx ~for_class:false
                       ~owner_title:p.Model.page_title)
                ])
            (Signal.value st))
         (Editor_state.collapse_sig ())))

(* bidirectional groups — sibling of the blocks list in .page-inner *)
let bidi_area (p : Model.page) : t =
 Lui_elements.scoped (fun context ->
  let uuid = Option.value ~default:"" p.Model.page_uuid in
  let key = page_key uuid in
  let st =
    S.area_state context ~key
      ~fetch:(page_fetch ~uuid ~is_tag:p.Model.page_is_tag
                ~db_id:p.Model.page_db_id)
  in
    (reactive
       (fun (d : S.area_data) ->
          (* cljs bidirectional-properties-section renders only
             (when (seq groups)) — an empty .mt-8 column otherwise eats
             the page-inner gap *)
          if d.bidi = [] then Logseq_el.nothing
          else
            column ~gap:8 ~grow:1.0
              ~style_class:"ls-bidirectional-properties" ~margin_top:32
              ~data_attrs:[ ("style", "width:100%") ]
              (List.map
                 (fun group ->
                   let title =
                     D.gets group "title" |> Option.value ~default:""
                   in
                   let ents =
                     match D.getf group "entities" with
                     | Some w -> W.elems w
                     | None -> []
                   in
                   column ~gap:2
                     [ row ~gap:0 ~style_class:"property-key-panel"
                         [ text ~value:title
                             ~style_class:"property-k"
                             ~data_attrs:
                               [ ( "style"
                                 , "display:flex;user-select:none;width:100%" )
                               ] []
                         ]
                     ; row ~gap:4 ~cross:`center
                         ~style_class:"ls-block property-value-container"
                         ~transition:Ui_components.block_transition
                         [ row ~gap:4 ~style_class:"property-value"
                             (List.map
                                (fun e ->
                                  text ~value:(D.ref_title e)
                                    ~style_class:"block-title-wrap" [])
                                ents)
                         ]
                     ])
                 d.bidi))
       (Signal.map (fun (d : S.area_data) -> d) (Signal.value st))
       ~equal:(fun (a : S.area_data) (b : S.area_data) -> a.bidi = b.bidi)))

(* ---------- right-sidebar page properties ---------- *)

(* cljs page.cljs sidebar-page-properties: tag/class pages DO mount the
   area here; a non-class page with no rows renders only the "Add
   property" button (no .ls-properties-area) *)
let compact_page_area ~tag_dialog ~scope ~uuid ~db_id ~title ~is_tag : t =
 Lui_elements.scoped (fun context ->
  let key = (if tag_dialog then "tag-dialog:" else "sb:") ^ scope ^ ":" ^ uuid in
  let st =
    S.area_state context ~key ~fetch:(fun publish ->
        let* wire =
          D.display_props ~tag_dialog ~sidebar:(not tag_dialog)
            ~show_hidden:(S.show_empty_enabled uuid) (D.uuid_ref uuid)
        in
        let rows, hidden = D.split_display wire in
        let panel_rows = List.filter S.is_panel_row rows in
        let* class_rows =
          if is_tag then
            let* w = D.class_properties (D.uuid_ref uuid) in
            Js.Promise.resolve
              (List.filter_map S.class_schema_row (W.elems w))
          else Js.Promise.resolve []
        in
        let* bidi =
          match db_id with
          | Some id ->
              let* w = D.bidirectional id in
              Js.Promise.resolve (W.elems w)
          | None -> Js.Promise.resolve []
        in
        publish
          { S.empty_area_data with rows = panel_rows; hidden
                                 ; class_rows; bidi };
        Js.Promise.resolve ())
  in
  let ctx =
    { V.owner_key = key
    ; jump_owner = Jump_state.owner ~scope ~container:uuid
    ; block_uuid = uuid
    ; block_id = db_id
    ; refresh = (fun () -> S.refresh_key key)
    ; is_page = true
    ; class_schema = false
    }
  in
    (reactive
       (fun (d : S.area_data) ->
          if (not is_tag) && d.rows = [] && d.hidden = [] then
            (* cljs: (and empty-full empty-hidden (not class?)) →
               just [new-property], no .ls-properties-area *)
            new_property_btn ctx ~for_class:false ~owner_title:title
          else
            column ~key:("parea-" ^ uuid)
              ~accessibility_identifier:("sbprops-" ^ uuid)
              ~style_class:"ls-page-properties ls-properties-area"
              (panel_view ctx ~owner_is_tag:is_tag ~owner_title:title
                 ~can_toggle:(can_toggle_hidden ctx ~below_rows:[])
                 d
               ::
               (if is_tag then
                  [ class_section ctx ~owner_title:title d.class_rows ]
                else
                  [ new_property_btn ctx ~for_class:false
                      ~owner_title:title ]))
       )
       (Signal.value st)))

let sidebar_area = compact_page_area ~tag_dialog:false

let tag_dialog_area ~scope ~uuid ~db_id ~title =
  compact_page_area ~tag_dialog:true ~scope ~uuid ~db_id:(Some db_id) ~title ~is_tag:true

(* A remove-block-property op commits in the worker before the debounced
   sync-db-changes refresh (~150ms) reaches the views, so an sdk caller
   asserting on the page right after the promise resolves would still
   see the stale row. Drop it from the decoded data eagerly — the next
   refresh re-renders the same state. *)
let drop_row = S.drop_row

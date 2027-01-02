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
  | Inserting of string * Drag_drop.placement
  | Saving of string list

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
  | Some (Saving order) -> property_rows_in_order rows order
  | Some (Inserting _) | None -> rows

let commit_property_reorder (ctx : V.ctx) ~property_idents ~active_ident ~over_ident ~direction ~settled =
  let origin_repo = Runtime.repo () in
  let finalize () = settled (); Js.Promise.resolve () in
  ignore ((let* block_id =
    match ctx.block_id with
    | Some id -> Js.Promise.resolve id
    | None ->
        let* owner = D.entity_by_uuid ctx.block_uuid in
        Js.Promise.resolve (Option.get (D.entity_id_of owner))
  in
  if Runtime.repo () <> origin_repo || Ui_services.env_publishing () then
    finalize ()
  else
    let* result = D.reorder_display_property ~block_id ~active_ident
      ~over_ident ~direction ~property_idents in
    Outliner_ops.check_loader_result result;
    let* () =
      if Runtime.repo () = origin_repo then S.refresh_all_now ()
      else Js.Promise.resolve () in
    finalize ()) |> Js.Promise.catch (fun _ ->
      Ui_services.log_error_message "[properties] display order update failed";
      Toast.error (I18n.t "ui/save-changes-error");
      finalize ()))

(* cljs property-icon: a type/ident glyph beside .property-k; falls
   back to the bullet dot when nothing applies *)
let property_icon row =
  let ident = Option.value (D.row_ident row) ~default:"" in
  let ident =
    if Str_util.starts_with ident ":" then String.sub ident 1 (String.length ident - 1)
    else ident
  in
  let name = D.property_type_icon ident (D.row_type row) in
  match Node_icon.own (D.row_prop row), name with
  | Some icon, _ -> Icon_picker.icon_el ~size:15. icon
  | None, Some n ->
      Lui_elements.row ~key:"pk-i" ~cross:`center ~opacity:0.5
        [ Icons.icon ~size:15. n ]
  | None, None ->
      Lui_elements.row ~key:"pk-b" ~width:16 ~height:24 ~main:`center ~cross:`center
        ~style_class:"bullet-container"
        [ Ui_components.block_bullet ~font_size:14. () ]

(* the key (name + bullet) opens a retained overlay so property refreshes
   do not reset the active pane. cljs property-key-cp skips the
   .property-icon picker for other-position keys (pills) *)
let key_cell (ctx : V.ctx) ~owner_is_tag ~owner_title ?(icon = true)
    ?(reorder_rows = []) ?drag_state ?(drag_list = "main")
    row : t =
 Lui_elements.custom (fun context parent ->
  if Ui_services.env_publishing () || ctx.read_only then
    Lui_elements.mount context ?parent
      (Lui_elements.row ~gap:4 ~cross:`center
         [ property_icon row
         ; text ~style_class:"property-k" ~value:(D.row_title row) [] ])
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
  let pointer = Drag_drop.Pointer.create () in
  let drag_down (detail : pointer_detail) =
    match drag_state with
    | Some state when detail.button = 0 && active_ident <> "" && not ctx.read_only
                      && List.length property_idents > 1
                      && Runtime.signal_get state = None ->
        let repo = Runtime.repo () in
        let candidate (event : Ui_services.ev) =
          if Runtime.repo () <> repo then None
          else
            let rows = Ui_services.dom_query_all "[data-property-panel-row]"
              |> List.filter_map (fun el ->
                   if el.Ui_services.attr "data-property-panel-owner" = Some ctx.owner_key
                      && el.Ui_services.attr "data-property-panel-list" = Some drag_list
                   then Option.map (fun id -> el, id)
                          (el.Ui_services.attr "data-property-panel-row")
                   else None) in
            Option.bind (Drag_drop.hit_row ~slop:6. ~x:event.x ~y:event.y rows)
              (fun target ->
                 Drag_drop.reorder ~key:Fun.id ~source:active_ident ~target property_idents
                 |> Option.map (fun (order, side) -> target, order, side))
        in
        let publish next =
          if Runtime.signal_get state <> next then Runtime.signal_set state next in
        Drag_drop.Pointer.start pointer ~distance:5. ~x:detail.x ~y:detail.y ~label:(D.row_title row)
          ~move:(fun event ->
            publish (Option.map (fun (target, _, side) -> Inserting (target, side))
              (candidate event)))
          ~drop:(fun event ->
            match candidate event with
            | Some (target, order, side) ->
                publish (Some (Saving order));
                let direction = match side with Drag_drop.Before -> "up" | After -> "down" in
                commit_property_reorder ctx ~property_idents ~active_ident
                  ~over_ident:target ~direction ~settled:(fun () ->
                    if Ui_effect.alive context.Lui_ui.ui_scope
                       && Runtime.signal_get state = Some (Saving order) then publish None)
            | None -> publish None)
          ~on_cancel:(fun () -> publish None)
    | _ -> ()
  in
  Signal.on_dispose context.Lui_ui.ui_scope (fun () -> Drag_drop.Pointer.cancel pointer);
  Lui_elements.mount context ?parent (Lui_elements.row ~gap:4 ~cross:`center ~min_height:(if icon then 28 else 0) ~min_width:0 ~grow:1.
     ~style_class:"property-key-inner"
     [ (if icon then
          Ui_components.button ~text:"" ~variant:`ghost ~width:16 ~min_width:16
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
        else Logseq_el.fragment [])
     ; Ui_components.with_props
       [Ui_components.Prop.font_size "inherit"; Ui_components.Prop.font_weight 400;
        Ui_components.Prop.line_height "20px"; Ui_components.Prop.overflow `hidden;
        Ui_components.Prop.text_overflow `ellipsis]
       (Ui_components.button ~variant:`ghost ~size:`sm ~text_alignment:`start ~grow:1.0
         ?height:(if icon then None else Some 20)
         ~min_width:0
         ~style_class:"property-k"
         ~foreground:"var(--ls-primary-text-color)"
         ~padding:0 ~min_height:0
         ~label:(D.row_title row)
         ~text:(D.row_title row)
         ~accessibility_identifier:anchor_id
         ~on_pointer_down:drag_down
         ~on_context_menu:(fun _ -> open_key ())
         ~on_press:(fun _ -> if not (Drag_drop.Pointer.dragged pointer) then open_key ())
         [])
     ]))

let show_panel_bullet row =
  match D.row_type row with
  | ("default" | "url") when D.row_closed_values row = [] && not (D.ref_is_page (D.row_value row)) ->
      if D.row_many row then D.text_value_blocks (D.row_value row) = []
      else D.value_empty_p (D.row_value row)
  | _ -> true

let value_binding ctx row =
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

let navigate_value ?on_escape owner id activate (event : Lui_elements.navigation_key) =
    if not (event.shift || S.overlay_open ()) then
      match event.key with
      | "Enter" | " " -> activate ()
      | "Escape" -> Option.iter (fun escape -> escape ()) on_escape
      | "ArrowUp" | "ArrowDown" | "ArrowLeft" | "ArrowRight" as key ->
          ignore (Editor_actions.move_boundary
            ~horizontal:(key = "ArrowLeft" || key = "ArrowRight")
            ~up:(key = "ArrowUp" || key = "ArrowLeft") ~caret:0 (`Control (owner, id)))
      | _ -> ()

let value_cell ~shared_columns ~panel_bullet ~align (ctx : V.ctx) row : t =
 Lui_elements.scoped (fun context ->
  let hover = Signal.state context.ui_scheduler false in
  let focus = Signal.state context.ui_scheduler false in
  let active = Logseq_el.own context (Signal.map2 ( || ) (Signal.value hover) (Signal.value focus)) in
  let id = V.navigation_id ctx row in
  let navigate = navigate_value ctx.navigation_owner id (fun () -> ignore (Property_navigation.activate_property id)) in
  Lui_elements.row ~gap:4 ~cross:align
    ~grow:(if shared_columns then 55. else 1.)
    ?width:(if shared_columns then Some 0 else None)
    ~main:`start ~min_width:0 ~min_height:28
    ~style_class:"ls-block property-value-container property-value-panel"
    ~on_navigation_key:navigate ~on_focus_within:(Runtime.signal_set focus)
    ~accessibility_identifier:id ~data_attrs:["tabindex","-1"; "data-property-nav",id]
    ~transition:Ui_components.block_transition
    ~padding_vertical:0
    ((if panel_bullet then
        [ Lui_elements.row ~key:"vpb" ~cross:`center ~shrink:0.
            ~style_class:"property-panel-bullet"
            ~min_height:24 ~opacity:0.6
            [ Lui_elements.row ~width:16 ~min_width:16 ~height:24 ~main:`center ~cross:`center
                ~style_class:"bullet-container"
                [ Ui_components.block_bullet ~font_size:14. () ]
            ]
        ]
      else [])
    @ [ (* cljs property.cljs nests the value view inside
           .property-value.property-value-panel-inner (flex flex-1) —
           the class contract is load-bearing for tests, plugins and
           custom CSS *)
        Properties_popup.with_value_hover ~property_type:(D.row_type row)
          (Lui_elements.row ~grow:1.0 ~min_width:0 ~min_height:20
             ~cross:align ~corner_radius:4
             ~on_pointer_enter:(fun _ -> Runtime.signal_set hover true)
             ~on_pointer_leave:(fun _ -> Runtime.signal_set hover false)
             ~background:(reactive (fun focused ->
               if focused && not (List.mem (D.row_type row) ["default"; "url"]
                                  && D.row_closed_values row = [])
               then "var(--lx-gray-03, var(--ls-secondary-background-color))"
               else "transparent") (Signal.value focus))
             ~style_class:"property-value property-value-panel-inner"
             [ V.view ~panel_indent:true ~panel_active:active ~hover:None ctx row ])
      ]))

let panel_row (ctx : V.ctx) ~owner_is_tag ~owner_title ?key_width ?(reorder_rows = []) ?drag_state
    ?(drag_list = "main") row : t =
  let shared_columns = Option.is_some key_width in
  (* Editable text blocks provide a 28-point first line. Keep the key on
     that line when wrapping or expanding children increases row height. *)
  let value_ctx, value_row = value_binding ctx row in
  let panel_bullet = show_panel_bullet value_row in
  let align = if panel_bullet then `center else `start in
  let indicators =
    match drag_state, D.row_ident row with
    | Some state, Some ident ->
        Drag_drop.marker ~source:(Signal.value state) (function
          | Some (Inserting (target, side)) when target = ident -> Some side
          | _ -> None)
    | _ -> [] in
  (Ui_components.with_props
    [Ui_components.Prop.padding_right 12; Ui_components.Prop.position `relative]
   (Lui_elements.row ~gap:V.panel_column_gap ~cross:align ~grow:1.0 ~min_width:0 ~min_height:S.panel_row_height ~shrink:0.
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
    ([ (* Share available space 45/55 and give the value column any space
         left once the key reaches its measured width. Use whole weights so
         the browser distributes all free space after capping the key. *)
      column ~shrink:0. ~cross:`stretch ~gap:0 ~min_width:0
        ?grow:(if shared_columns then Some 45. else None)
        ?width:(if shared_columns then Some 0 else None)
        ?max_width:(if shared_columns then None else Some 260)
        ?max_width_signal:key_width
        ~main:`center ~min_height:28
        ~foreground:"var(--ls-primary-text-color)"
        ~style_class:"property-key-panel"
        [ key_cell ctx ~owner_is_tag ~owner_title ~reorder_rows ?drag_state ~drag_list row ]
    ; value_cell ~shared_columns ~panel_bullet ~align value_ctx value_row
    ] @ indicators)))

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

(* Hidden-row disclosure belongs to one mounted panel occurrence: a page
   in the main outliner and the same page in a pane toggle separately.
   It is independent from the global `p a` worker visibility command. *)
let toggle_row ~key_width (ctx : V.ctx) : t =
  let visible = S.hidden_row_visible ctx.owner_key in
  let label =
    I18n.t
      (if visible then "property/collapse-hidden-properties"
       else "property/show-hidden-properties")
  in
  Ui_components.with_props [Ui_components.Prop.padding_right 12]
  (row ~gap:V.panel_column_gap ~padding_horizontal:0 ~min_width:0
    ~style_class:"property-pair property-panel-row hidden-properties-toggle-row"
    [ column ~min_width:0 ~width:0 ~grow:45. ~max_width_signal:key_width ~style_class:"property-key-panel"
        ~main:`center ~min_height:28
        [ Ui_components.button ~variant:`ghost ~size:`sm ~text_alignment:`start
            ~icon:(`app (if visible then "chevron-up"
                         else "chevron-down"))
            ~style_class:"property-key-inner hidden-properties-toggle-key"
            ~min_height:28 ~foreground:"var(--ls-primary-text-color)"
            ~grow:1. ~min_width:0 ~padding:0
            ~label ~text:label
            ~on_press:(fun _ -> S.toggle_hidden_row ctx.owner_key)
            []
        ]
    ; spacer ~width:0 ~grow:55. [] ])

(* split rows into block-left chips, block-below pills and panel rows *)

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
  (if not owner_is_tag && can_toggle && has_hidden then [ toggle_row ~key_width ctx ] else [])
  @ [ reorderable_rows_view ctx ~owner_is_tag ~owner_title ~key_width ~drag_list:"hidden" revealed ]

let panel_view (ctx : V.ctx) ~owner_is_tag ~owner_title ~can_toggle d : t =
 Lui_elements.scoped (fun context ->
  let () = Editor_state.ensure context in
  let hidden_rows_sig = S.hidden_rows_signal context in
  let drag_state = Signal.state context.Lui_ui.ui_scheduler None in
  let editing_sig = Editor_state.editing_target_sig () in
  let rows_for_drag drag =
    let show_hidden = S.hidden_row_visible ctx.owner_key in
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
  Property_navigation.register ~is_page:ctx.is_page context.ui_scope ctx.navigation_owner Panel (fun () ->
    let active = active_hidden_row ctx (Signal.get editing_sig) d in
    let _, revealed = visible_panel_rows
        ~show_hidden:(S.hidden_row_visible ctx.owner_key && not owner_is_tag) active d in
    let extra = if owner_is_tag then d.class_rows else revealed in
    List.concat_map (fun row ->
      let owner, row = value_binding ctx row in
      V.navigation_stops owner row) (Signal.get rows_sig @ extra));
  let row_key row = Option.value (D.row_ident row) ~default:"" in
  let labels = Logseq_el.own context (Signal.map (fun _ ->
        let shown = S.hidden_row_visible ctx.owner_key && not owner_is_tag in
        let active = active_hidden_row ctx (Signal.get editing_sig) d in
        let rows, revealed = visible_panel_rows ~show_hidden:shown active d in
        let labels = List.map D.row_title (rows @ revealed) in
        if can_toggle && not owner_is_tag && d.hidden <> [] then
          let label = I18n.t (if shown then "property/collapse-hidden-properties"
            else "property/show-hidden-properties") in
          label :: labels
        else labels)
      (Signal.value foreign_version)) in
  let labels = Logseq_el.own context (Signal.cutoff ( = ) labels) in
  let key_width = Logseq_el.own context (Signal.map (fun labels ->
    let apple = Lui_ui.host context = Lui_protocol.SwiftUIHost in
    let font_family = Settings_state.application_font_family ~apple () in
    match Platform.text_width ~font_family ~font_size:(if ctx.is_page then "1rem" else "var(--ls-page-text-size)") labels with
    | Some width -> int_of_float (min 360. (Float.ceil (width +. 20.)))
    | None -> 360) labels) in
  column ~gap:0 ~min_width:0 ~corner_radius:6 ~style_class:"properties-panel"
    [ keyed ~source:rows_sig ~key:row_key ~cmp:String.compare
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
               ~show_hidden:(S.hidden_row_visible ctx.owner_key)
               (active_hidden_row ctx editing d) d))
        (Signal.value foreign_version)
    ])

(* ---------- pills (block-below) ---------- *)

let pill_view ?(expanded = false) (ctx : V.ctx)
    ~escape ~activate ~owner_is_tag ~owner_title prow : t =
 Lui_elements.custom (fun context parent ->
  let hover = Signal.state context.Lui_ui.ui_scheduler false in
  let id = V.navigation_id ctx prow in
  let navigate = navigate_value ~on_escape:escape ctx.navigation_owner id activate in
  (* The checkbox focus ring extends beyond the value row. The pill
     still clips its contents at the outer edge. *)
  let kind = D.row_type prow in
  let value_overflow = if kind = "checkbox" then `visible else `hidden in
  let value = V.view ~bottom_pill:true ~bottom_expanded:expanded ~hover:(Some hover) ctx prow in
  let node = Lui_elements.mount context ?parent (Ui_components.property_pill ~expanded
    ~key:("pp-" ^ Option.value (D.row_ident prow) ~default:"x")
    ~id ~navigate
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
 let below_rows = List.filter S.visible_pill below_rows in
 if below_rows = [] then Logseq_el.nothing else
 Lui_elements.scoped (fun context ->
  (* The painted block can be reconciled after saving a value. Keep
     expansion in the occurrence's state scope across that refresh. *)
  let context = Lui_ui.child_context context ("bottom-pills:" ^ ctx.V.owner_key) in
  let expanded = Signal.state_at context.Lui_ui.ui_scheduler context.Lui_ui.ui_state_scope
      bottom_pills_expanded false in
  let id = "bottom-nav-" ^ ctx.V.owner_key in
  let variant_ctx variant =
    {ctx with V.owner_key = ctx.V.owner_key ^ ":bottom:" ^ variant}
  in
  let control_button_id is_expanded =
    "bottom-pills-control-" ^ ctx.V.owner_key
    ^ (if is_expanded then "-collapse" else "-expand")
  in
  let control_nav_id is_expanded = control_button_id is_expanded ^ "-nav" in
  let visible_pill_ids () =
    let expanded_now = Runtime.signal_get expanded in
    List.filter_map Fun.id
      (List.mapi
         (fun index prow ->
           let variants =
             if expanded_now then ["expanded"]
             else ["natural"; "fit-" ^ string_of_int index]
           in
           List.find_map
             (fun variant ->
               let target_id = V.navigation_id (variant_ctx variant) prow in
               if Property_navigation.control_visible target_id then Some target_id
               else None)
             variants)
         below_rows)
  in
  let visible_control_id () =
    let is_expanded = Runtime.signal_get expanded in
    let nav_id = control_nav_id is_expanded in
    if Property_navigation.control_visible nav_id then Some nav_id else None
  in
  let restore_control_focus = ref false in
  let toggle_expanded is_expanded =
    restore_control_focus := true;
    Runtime.signal_set expanded (not is_expanded)
  in
  (* Growing an input can switch the fitting candidate and unmount its
     editor. Activate the stable expanded occurrence for scalar edits. *)
  let pending_activation = ref None in
  let activate prow target_id =
    if not (Runtime.signal_get expanded)
       && List.mem (D.row_type prow) ["number"; "string"; "json"] then begin
      pending_activation := Some (V.navigation_id (variant_ctx "expanded") prow);
      Runtime.signal_set expanded true
    end else ignore (Property_navigation.activate_property target_id)
  in
  let activate_row () =
    match visible_pill_ids () with
    | target_id :: _ -> activate (List.hd below_rows) target_id
    | [] -> toggle_expanded (Runtime.signal_get expanded)
  in
  let targets () =
    visible_pill_ids () @ Option.to_list (visible_control_id ())
  in
  let focus_row () =
    match targets () with
    | first :: _ -> Option.iter (fun el -> el.Ui_services.focus ()) (Ui_services.dom_by_id first)
    | [] -> ()
  in
  Property_navigation.register context.ui_scope ctx.navigation_owner Pills
    (fun () -> List.map (fun id -> Property_navigation.Control {id; edit = false}) (targets ()));
  (* A click on the padding can focus the row itself. Horizontal keys
     then enter its first control, vertical keys leave as from a pill. *)
  let navigate (event : Lui_elements.navigation_key) =
    match event.key, targets () with
    | ("ArrowLeft" | "ArrowRight"), _ ->
        if not (event.shift || S.overlay_open ()) then focus_row ()
    | _, first :: _ -> navigate_value ctx.navigation_owner first activate_row event
    | _, [] -> ()
  in
  let control is_expanded =
    let button_id = control_button_id is_expanded in
    let nav_id = control_nav_id is_expanded in
    let press () = toggle_expanded is_expanded in
    Ui_components.with_props
      [ Ui_components.Prop.corner_radius 9999
      ; Ui_components.Prop.focus_shadow "inset 0 0 0 1px var(--ls-link-text-color)"
      ]
      (Lui_elements.row ~shrink:0. ~cross:`center
         ~accessibility_identifier:nav_id
         ~data_attrs:["tabindex", "-1"; "data-bottom-row-nav", "true"; "data-property-nav", nav_id]
         ~on_navigation_key:(navigate_value ~on_escape:focus_row ctx.navigation_owner nav_id press)
         [Ui_components.with_props
           [Ui_components.Prop.font_size "0.75rem"; Ui_components.Prop.line_height "16px";
            Ui_components.Prop.font_weight 500;
            Ui_components.Prop.shadow "inset 0 0 0 1px var(--ls-border-color)"]
         (Ui_components.button ~variant:`secondary ~size:`sm ~height:24 ~min_height:24
           ~gap:4 ~padding_horizontal:8 ~padding_vertical:0 ~corner_radius:9999
           ~background:"var(--ls-secondary-background-color)" ~foreground:"var(--ls-primary-text-color)"
           ~style_class:"bottom-property-control-btn bottom-property-expand-btn pdf-export-exclude"
           ~accessibility_identifier:button_id
           ~label:(I18n.t (if is_expanded then "property/collapse-bottom-pills" else "property/expand-bottom-pills"))
           ~text:(I18n.t (if is_expanded then "property/collapse-bottom-pills" else "property/expand-bottom-pills"))
           ~icon:(if is_expanded then `chevron_up else `chevron_down)
           ~data_attrs:["aria-expanded", string_of_bool is_expanded;
                        "data-bottom-row-nav", "true"; "data-property-nav", nav_id]
           ~on_appear:(fun _ ->
             if !restore_control_focus then begin
               restore_control_focus := false;
               if Property_navigation.control_visible nav_id then
                 Option.iter (fun el -> el.Ui_services.focus ()) (Ui_services.dom_by_id nav_id)
               else focus_row ()
             end)
           ~on_press:(fun _ -> press ()) [])]) in
  let pill ~variant ~expanded prow =
    let owner = variant_ctx variant in
    pill_view ~expanded ~escape:focus_row ~activate:(fun () -> activate prow (V.navigation_id owner prow))
      owner ~owner_is_tag ~owner_title prow in
  let strip ~variant ~expanded rows =
    Lui_elements.row ~gap:8 ~cross:`center ~min_width:0
      ~flex_wrap:(if expanded then `wrap else `nowrap)
      ~style_class:"bottom-properties-pills-strip"
      ~on_appear:(fun _ ->
        if expanded then Option.iter (fun target_id ->
          pending_activation := None;
          ignore (Property_navigation.activate_property target_id)) !pending_activation)
      (List.map (pill ~variant ~expanded) rows) in
  let collapsed () =
    let slot value = Ui_components.with_props [Ui_components.Prop.overflow `hidden]
      (Lui_elements.row ~width:0 ~grow:1. ~min_width:0 [value]) in
    let overflow_count count =
      Lui_elements.row ~shrink:0. ~cross:`center
        [ text ~value:(I18n.t1 "property/bottom-pills-overflow-count" (string_of_int count))
            ~font_size:"0.75rem" ~line_height:"16px" ~white_space:`nowrap
            ~foreground:"var(--ls-secondary-text-color, hsl(var(--muted-foreground)))" [] ]
    in
    let total = List.length below_rows in
    let rec fitting index = function
      | [] -> Logseq_el.nothing
      | prow :: rest ->
          let natural = pill ~variant:("fit-" ^ string_of_int index) ~expanded:false prow in
          let preferred = match rest with
            | [] -> natural
            | _ -> Lui_elements.row ~cross:`center ~min_width:0
                [natural; slot (column ~grow:1. ~min_width:0 ~margin_left:8
                  [fitting (index + 1) rest])] in
          view_that_fits ~min_width:0 ~orientation:`horizontal
            [preferred; overflow_count (total - index); Logseq_el.nothing] in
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
        ~value:(reactive (fun expanded -> if expanded then 384 else S.collapsed_pills_height) (Signal.value expanded))
      (Ui_parts.string_prop Lui_protocol.DataAttrs
        ~value:(reactive (fun expanded -> Lui_protocol.data_attrs_encode
          ["data-expanded", string_of_bool expanded; "tabindex","-1"; "data-property-nav", id;
           "data-bottom-properties-row", ctx.V.block_uuid]) (Signal.value expanded))
      (row ~gap:6 ~cross:`center ~grow:1.0
        ~min_width:0 ~style_class:"bottom-properties-row" ~accessibility_identifier:id
        ~on_navigation_key:navigate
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
let new_property_btn ?(hosted_in_dialog = false) (ctx : V.ctx) ~for_class ~owner_title : t =
  row ~gap:0 ~style_class:"ls-new-property pdf-export-exclude"
    ~margin_top:(if for_class then 0 else 8)
    [ (Lui_elements.custom (fun context parent ->
        (* The trigger key is the popover's identity. Deriving it from
           the host node id makes every async panel refresh look like a
           different trigger and tears down a just-opened picker before
           it can paint. *)
        let trigger_key = "new-property-" ^ ctx.owner_key in
        Lui_elements.mount context ?parent (Properties_dialog.trigger ~key:trigger_key
          ~hosted_in_dialog
          ~remove:false
          ~target:(fun () -> Some
            { Properties_dialog.uuid = ctx.block_uuid
            ; uuids = []
            ; db_id = ctx.block_id
            ; is_tag = for_class
            ; title = owner_title })
          (fun open_ -> Ui_components.button ~variant:`secondary ~size:`sm
              ~icon:(`app "plus")
              ~label:(I18n.t "property/add-new")
              ~text:(I18n.t "property/add-new")
              ~on_press:(fun _ -> open_ ()) []))))
    ]

(* ---------- block area ---------- *)

let block_key = S.block_key
let block_data = S.block_data

let block_state context uuid = (block_data context uuid).a_state

let block_ctx ?(read_only = false) ~scope ~owner_key uuid key : V.ctx =
  { owner_key
  ; navigation_owner = Property_navigation.owner ~scope ~container:uuid
  ; block_uuid = uuid
  ; block_id = None
  ; refresh = (fun () -> S.refresh_key key)
  ; is_page = false
  ; class_schema = false
  ; read_only
  }

(* The reactive child range owns the insertion point even when empty. *)
let empty_block_properties = Logseq_el.fragment []

(* panel — mounts as the .ls-block-content-indent child of .ls-block;
   empty when there is nothing to show. The block-below pills mount
   separately inside .block-content ([block_below_pills]), matching cljs
   where they sit between the editor row and the reactions *)
let block_area ~scope ~uuid ~guide : t =
 Lui_elements.scoped (fun context ->
  let key = block_key uuid in
  let st = block_state context uuid in
  let indent children =
    Ui_components.with_props [Ui_components.Prop.position `relative; Ui_components.Prop.padding_left 45]
      (column ~gap:2 ~style_class:"ls-block-content-indent" (guide :: children))
  in
    (reactive
       (fun (d : S.area_data) ->
          if d.rows = [] && d.hidden = [] then
            empty_block_properties
          else
            let ctx = block_ctx ~scope ~owner_key:(scope ^ ":panel:" ^ key) uuid key in
            let can_toggle = can_toggle_hidden ctx ~below_rows:d.below in
            let panel = indent
              [ column ~key:("parea-" ^ uuid)
                  ~accessibility_identifier:uuid
                  ~style_class:"ls-properties-area ls-block-properties"
                  ~margin_top:S.block_panel_margin ~margin_left:7
                  [ panel_view ctx ~owner_is_tag:false
                      ~owner_title:""
                      ~can_toggle d
                  ]
              ] in
            if d.rows <> [] || can_toggle then panel
            else
              if_ ~test:(reactive (fun _version editing ->
                S.hidden_row_visible ctx.owner_key
                || Option.is_some (active_hidden_row ctx editing d))
                (S.hidden_rows_signal context) (Editor_state.editing_target_sig ()))
                panel)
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
            empty_block_properties
          else
            let ctx = block_ctx ~scope ~owner_key:(scope ^ ":below:" ^ key) uuid key in
            pills_view ctx ~owner_is_tag:false ~owner_title:"" d.below)
       (Signal.value st)
       ~equal:(fun (a : S.area_data) (b : S.area_data) -> a.below = b.below)))

let positioned_chip ?positioned_icon_size (ctx : V.ctx) r =
  let data_attrs =
    [ "data-positioned-property", Option.get (D.row_ident r)
    ; "data-property-owner", ctx.block_uuid
    ; "data-tooltip", D.row_title r ]
  in
  row ~gap:2 ~cross:`center ~style_class:"property-value-inner" ~data_attrs
    [ (* Panel values grow to fill their column. A chip must hug its content. *)
      Ui_components.with_props [ Ui_components.Prop.grow 0. ]
        (V.view ~positioned:true ?positioned_icon_size ~hover:None ctx r) ]

let positioned_reference_options = function
  | None -> []
  | Some (uuid, title) ->
      [ Menu.menuitem ~icon:"share-3" (I18n.t1 "ui/open-named" title) (fun () ->
          S.close_overlays ();
          Runtime.mark_nav ();
          Ui_services.nav_set_hash (Runtime.nav_hash ("#/page/" ^ uuid)))
      ; Menu.menuitem ~icon:"external-link" (I18n.t "context-menu/open-link-in-new-window")
          (fun () ->
            S.close_overlays ();
            Page_ops.open_ref_in_new_window uuid) ]

let open_positioned_menu ~reference (anchor : Ui_services.el) =
  let owner_uuid = Option.get (anchor.attr "data-property-owner") in
  let ident = anchor.attr "data-positioned-property" in
  let key = block_key owner_uuid in
  Option.iter (fun (area : S.area) ->
    let data = Runtime.signal_get area.a_state in
    List.find_opt (fun r -> D.row_ident r = ident) (data.left @ data.right)
    |> Option.iter (Menu.open_menu ~anchor ~owner_uuid ~owner_id:None
         ~more_options:(positioned_reference_options reference)
         ~owner_is_tag:false ~owner_title:"" ~refresh:(fun () -> S.refresh_key key)))
    (Hashtbl.find_opt S.areas key)

(* left chips: .positioned-properties.block-left inline in
   .block-main-content *)
let block_left_chips ~page_title ~first_line ~scope ~uuid : t =
 Lui_elements.scoped (fun context ->
  let key = block_key uuid in
  let st = block_state context uuid in
    (reactive
       (fun (d : S.area_data) ->
          if d.left = [] then
            (* cljs block-positioned-properties renders nothing when the
               position has no properties *)
            empty_block_properties
          else
            let ctx = block_ctx ~scope ~owner_key:(scope ^ ":left:" ^ key) uuid key in
            let min_height, margin_top = match first_line with
              | Some (height, offset) -> Some height, offset
              | None -> None, 15 in
            row ~gap:4 ~cross:`center ~margin_top ?min_height ~shrink:0.
              ~style_class:"positioned-properties block-left"
              (List.map (positioned_chip
                 ~positioned_icon_size:(if page_title then 24. else 18.) ctx) d.left))
       (Signal.value st)
       ~equal:(fun (a : S.area_data) (b : S.area_data) -> a.left = b.left)))

let elapsed_label seconds =
  let part n suffix = if n = 0 then "" else string_of_int n ^ suffix in
  let hours = seconds / 3600 in
  if hours >= 24 then part (hours / 24) "d" ^ part (hours mod 24) "h"
  else if seconds >= 60 then part hours "h" ^ part (seconds / 60 mod 60) "m"
  else part seconds "s"

let history_row (change : S.status_change) =
  let f = Dates.fields change.created_at in
  let stamp = Printf.sprintf "%04d-%02d-%02d %02d:%02d" f.year f.month f.day f.hours f.minutes in
  let icon = Option.bind change.choice V.closed_value_icon_id in
  row ~cross:`center ~gap:4
    (Option.to_list (Option.map (Icons.icon ~size:14.) icon)
     @ [text ~value:change.title []; spacer []; text ~value:stamp []])

let history_content ~label history =
  scoped (fun ctx ->
    let desc = Signal.state ctx.ui_scheduler true in
    let rows = Logseq_el.own ctx (Signal.map (fun newest ->
      if newest then List.rev history else history) (Signal.value desc)) in
    column ~padding:4 ~gap:8 ~min_width:240
         [row ~cross:`center ~gap:8
            [text ~value:label ~font_weight:500 [];
             Ui_components.icon_button ~variant:`ghost ~size:`sm
               ~label:(I18n.t "block/sort-order")
               ~icon:(reactive (fun d -> `app (if d then "arrow-down" else "arrow-up")) (Signal.value desc))
               ~on_press:(fun _ -> Signal.update desc not) []];
          scroll ~orientation:`vertical ~max_height:340
            [column ~gap:4
               [keyed ~source:rows ~key:(fun (item : S.status_change) -> item.id) ~cmp:Int.compare
                  ~mount:(fun item -> history_row (Signal.get item))]]])

let task_time_button (data : S.area_data) =
  match data.task_time with
  | None -> []
  | Some (seconds, history) ->
      let label = I18n.t "block/status-history" in
      let visible model =
        W.get model.Model.graph_config "ui/show-task-history?" = Some (W.Bool true)
      in
      [if_ ~test:(reactive visible (Runtime.model_signal ())) (scoped (fun ctx ->
         let anchor_id = "task-history-" ^ Properties_popup.next_key () in
         Signal.on_dispose ctx.ui_scope (fun () -> Properties_popup.close_value anchor_id);
         let toggle () =
           Option.iter (fun anchor ->
             let cls = if Option.is_some (anchor.Ui_services.closest ".ls-preview-popup")
               then "preview-task-history" else "" in
             Properties_popup.toggle_value anchor_id (fun ~key ~generation ->
               ignore (Properties_popup.open_anchored ~key ~generation ~keep_anchor:true ~cls
                 ~anchor_alignment:`end_ ~padding:4 anchor (history_content ~label history))))
             (Ui_services.dom_by_id anchor_id) in
         Ui_components.button ~variant:`ghost ~size:`sm ~height:24
           ~accessibility_identifier:anchor_id
           ~padding_horizontal:4 ~padding_vertical:0 ~foreground:"hsl(var(--muted-foreground))"
           ~label ~text:(elapsed_label seconds) ~on_press:(fun _ -> toggle ()) []))]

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
            empty_block_properties
          else
            let ctx = block_ctx ~scope ~owner_key:(scope ^ ":right:" ^ key) uuid key in
            row ~gap:2 ~cross:`center
              ~style_class:"positioned-properties block-right"
              (List.map (positioned_chip ctx) d.right))
       (Signal.value st)
       ~equal:(fun (a : S.area_data) (b : S.area_data) -> a.right = b.right)))

(* Static temporal property surfaces used by read-only page history. They
   carry already-decoded rows and never consult the live worker-backed area
   registry. Values and property keys are rendered through their normal
   production views with mutation controls disabled by the context. *)
let static_block_ctx ~scope ~slot uuid : V.ctx =
  let key = "history-block:" ^ uuid in
  block_ctx ~read_only:true ~scope
    ~owner_key:("history:" ^ scope ^ ":" ^ slot ^ ":" ^ uuid) uuid key

let static_block_area ~scope ~uuid (d : S.area_data) : t =
  if d.rows = [] && d.hidden = [] then empty_block_properties
  else
    let ctx = static_block_ctx ~scope ~slot:"panel" uuid in
    Ui_components.with_props [ Ui_components.Prop.padding_left 45 ]
      (column ~gap:2 ~style_class:"ls-block-content-indent"
         [ column ~key:("parea-history-" ^ uuid)
             ~accessibility_identifier:("history-props-" ^ uuid)
             ~style_class:"ls-properties-area ls-block-properties"
             ~margin_top:S.block_panel_margin ~margin_left:7
             [ panel_view ctx ~owner_is_tag:false ~owner_title:""
                 ~can_toggle:(can_toggle_hidden ctx ~below_rows:d.below)
                 d ] ])

let static_page_area ~scope ~uuid (d : S.area_data) : t =
  if d.rows = [] && d.hidden = [] && d.below = [] then empty_block_properties
  else
    let key = "history-page:" ^ uuid in
    let ctx =
      { (static_block_ctx ~scope ~slot:"page" uuid) with
        V.owner_key = "history:" ^ scope ^ ":page:" ^ uuid
      ; is_page = true
      ; refresh = (fun () -> S.refresh_key key) }
    in
    column ~key:("parea-history-page-" ^ uuid)
      ~accessibility_identifier:("history-page-props-" ^ uuid)
      ~style_class:"ls-page-properties ls-properties-area"
      ((if d.rows = [] && d.hidden = [] then []
        else
          [ panel_view ctx ~owner_is_tag:false ~owner_title:""
              ~can_toggle:false d ])
       @ [ pills_view ctx ~owner_is_tag:false ~owner_title:"" d.below ])

let static_block_below_pills ~scope ~uuid (d : S.area_data) : t =
  if d.below = [] then empty_block_properties
  else pills_view (static_block_ctx ~scope ~slot:"below" uuid)
    ~owner_is_tag:false ~owner_title:"" d.below

let static_block_left_chips ~page_title ~first_line ~scope ~uuid (d : S.area_data) : t =
  if d.left = [] then empty_block_properties
  else
    let ctx = static_block_ctx ~scope ~slot:"left" uuid in
    let min_height, margin_top =
      match first_line with
      | Some (height, offset) -> Some height, offset
      | None -> None, 15
    in
    row ~gap:4 ~cross:`center ~margin_top ?min_height ~shrink:0.
      ~style_class:"positioned-properties block-left"
      (List.map
         (positioned_chip ~positioned_icon_size:(if page_title then 24. else 18.) ctx)
         d.left)

let static_block_right_chips ~scope ~uuid (d : S.area_data) : t =
  if d.right = [] then empty_block_properties
  else
    let ctx = static_block_ctx ~scope ~slot:"right" uuid in
    row ~gap:2 ~cross:`center ~style_class:"positioned-properties block-right"
      (List.map (positioned_chip ctx) d.right)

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
let title_actions ?pane_scope ~(hover : bool Signal.state) ?(slots : t list = [])
    (p : Model.page) : t =
 Lui_elements.scoped (fun _ ->
  let uuid = Option.value ~default:"" p.Model.page_uuid in
  let anchor_id = "pta-" ^ Option.fold ~none:"" ~some:(fun scope -> scope ^ "-") pane_scope ^ uuid in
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

let class_section (ctx : V.ctx) ?(hosted_in_dialog = false) ~owner_title (class_rows : W.t list) : t =
  let label_inset = 16 + 4 in
  column ~gap:4 ~margin_top:8 ~cross:`stretch
    [ Ui_components.with_props
        [ Ui_components.Prop.font_size "15px"
        ; Ui_components.Prop.line_height "1.5"
        ; Ui_components.Prop.font_weight 400 ]
        (column ~gap:0 ~cross:`stretch ~min_width:0
          [ row ~gap:4 ~cross:`center ~min_height:28 ~style_class:"property-key-inner"
              [ row ~width:16 ~min_width:16 ~main:`center ~cross:`center
                  ~foreground:"hsl(var(--muted-foreground))"
                  [ icon ~name:(`app "letter-p") ~point_size:15 [] ]
              ; text ~value:(I18n.t "property.built-in/class-properties")
                  ~style_class:"property-k" ~foreground:"var(--ls-primary-text-color)" ~min_width:0 []
              ]
          ; text ~value:(I18n.t "class/tag-properties-desc")
              ~foreground:"hsl(var(--muted-foreground))"
              ~margin_left:label_inset []
          ])
    ; column ~gap:4
        [ reorderable_rows_view ctx ~owner_is_tag:true ~owner_title ~drag_list:"class" class_rows
        ; column ~margin_left:label_inset
            [ new_property_btn ctx ~for_class:true ~hosted_in_dialog ~owner_title ]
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
  (* Share the page data, but not picker anchors or editor identities. *)
  { owner_key = (if scope = "main" then key else scope ^ ":" ^ key)
  ; navigation_owner = Property_navigation.owner ~scope ~container:uuid
  ; block_uuid = uuid
  ; block_id = p.Model.page_db_id
  ; refresh = (fun () -> S.refresh_key key)
  ; is_page = true
  ; class_schema = false
  ; read_only = false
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
    let title_collapsed (collapse : Editor_state.collapse_view) =
      (* Preview titles have no disclosure control. *)
      scope <> "preview"
      && not (Editor_state.String_set.mem uuid collapse.cv_expanded)
      && (Editor_state.String_set.mem uuid collapse.cv_collapsed
          || p.Model.page_is_tag || p.Model.page_is_property)
    in
      Lui_elements.mount context ?parent (reactive
         ~equal:(fun a b -> title_collapsed a = title_collapsed b)
         (fun (collapse : Editor_state.collapse_view) ->
          reactive (fun (d : S.area_data) ->
            if title_collapsed collapse then column ~gap:0 []
            else if
              (not p.Model.page_is_tag)
              && (not p.Model.page_is_property)
              && d.rows = []
              && d.hidden = []
            then column ~gap:0 []
            else
              let ctx = page_ctx ~scope p key uuid in
              Ui_components.with_props
                [ Ui_components.Prop.font_size "1rem"
                ; Ui_components.Prop.font_weight 400 ]
              (column ~key:("parea-" ^ uuid)
                ~accessibility_identifier:uuid
                ~style_class:"ls-properties-area ls-page-properties"
                ~margin_top:S.page_panel_margin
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
                ]))
            (Signal.value st))
         (Editor_state.collapse_sig ())))

(* bidirectional groups — sibling of the blocks list in .page-inner *)
let bidi_source entity =
  let uuid = Option.get (D.ref_uuid entity) in
  let title = D.ref_title entity in
  let modifiers = ref 0 in
  let navigate () =
    let m = !modifiers in
    modifiers := 0;
    !Render_inline.page_ref_gesture_press ~ctrl:(m land 1 <> 0)
      ~shift:(m land 2 <> 0) ~meta:(m land 4 <> 0) uuid
  in
  Ui_components.with_props (Ui_components.Prop.height_auto :: Render_inline.reference_hover)
    (Ui_components.button ~key:uuid ~variant:`ghost ~text:"" ~label:title
       ~data_attrs:["data-tooltip", ""]
       ~main:`start ~gap:6 ~min_height:24 ~padding:0 ~text_alignment:`start
       ~on_press_detail:(fun d -> modifiers := d.modifiers) ~on_press:navigate
       [ Ui_components.block_bullet ()
       ; Render_inline.title_span ~style_class:"block-title-wrap"
           (Render_inline.parse ~self:uuid ~hard_breaks:true title) ])

let bidi_groups context st =
  let selected = Signal.state context.Lui_ui.ui_scheduler None in
  let groups = Signal.map (fun (d : S.area_data) -> d.bidi) (Signal.value st) in
  reactive (fun groups selection ->
    let decode group =
      let cls = Option.get (D.getf group "class") in
      let uuid = Option.get (D.ref_uuid cls) in
      let title = Option.get (D.gets group "title") in
      let sources = W.elems (Option.get (D.getf group "entities")) in
      uuid, (cls, title, sources)
    in
    match List.map decode groups with
    | [] -> Logseq_el.nothing
    | first :: _ as tabs ->
        let active, (_, _, sources) =
          List.find_opt (fun (uuid, _) -> Some uuid = selection) tabs
          |> Option.value ~default:first in
        let tab (uuid, (cls, title, entities)) =
          let icon = match Node_icon.own cls with
            | Some icon when icon.icon_id <> "hash" -> [Icon_picker.icon_el ~size:16. icon]
            | _ -> [] in
          column ~key:uuid
            [ Ui_components.button ~variant:`ghost ~label:title ~text:"" ~height:30
                ~padding:0 ~gap:6 ~on_press:(fun () -> Signal.set selected (Some uuid))
                ~data_attrs:["aria-pressed", string_of_bool (uuid = active);
                             "data-entity-count", string_of_int (List.length entities)]
                (icon @ [text ~value:title ~font_size:"1rem" []])
            ; box ~height:2 ~background:(if uuid = active then "var(--ls-link-text-color)" else "transparent") [] ]
        in
        column ~gap:8 ~margin_top:32 ~style_class:"ls-bidirectional-properties"
          [ row ~gap:12 ~flex_wrap:`wrap (List.map tab tabs)
          ; column ~gap:2 ~style_class:"ls-bidirectional-block-container"
              (List.map bidi_source sources) ]) groups (Signal.value selected)

let bidi_area (p : Model.page) : t =
  match p.page_uuid with
  | None -> Logseq_el.nothing
  | Some _ -> Lui_elements.scoped (fun context -> bidi_groups context (page_state context p))

(* ---------- tag dialog properties ---------- *)

let tag_dialog_area ~scope ~uuid ~db_id ~title : t =
 Lui_elements.scoped (fun context ->
  let key = "tag-dialog:" ^ scope ^ ":" ^ uuid in
  let st =
    S.area_state context ~key ~fetch:(fun publish ->
        let* wire =
          D.display_props ~tag_dialog:true
            ~show_hidden:(S.show_empty_enabled uuid) (D.uuid_ref uuid)
        in
        let rows, hidden = D.split_display wire in
        let panel_rows = List.filter S.is_panel_row rows in
        let* classes = D.class_properties (D.uuid_ref uuid) in
        let* bidi = D.bidirectional db_id in
        publish
          { S.empty_area_data with
            rows = panel_rows; hidden; bidi = W.elems bidi
          ; class_rows = List.filter_map S.class_schema_row (W.elems classes) };
        Js.Promise.resolve ())
  in
  let ctx =
    { V.owner_key = key
    ; navigation_owner = Property_navigation.owner ~scope ~container:uuid
    ; block_uuid = uuid
    ; block_id = Some db_id
    ; refresh = (fun () -> S.refresh_key key)
    ; is_page = true
    ; class_schema = false
    ; read_only = false
    }
  in
  let panel =
    reactive
       (fun (d : S.area_data) ->
            column ~key:("parea-" ^ uuid)
              ~accessibility_identifier:("sbprops-" ^ uuid)
              ~style_class:"ls-page-properties ls-properties-area"
              (panel_view ctx ~owner_is_tag:true ~owner_title:title
                 ~can_toggle:true
                 d
               :: [ class_section ctx ~hosted_in_dialog:true ~owner_title:title d.class_rows ]))
       (Signal.value st)
  in
  column [panel; bidi_groups context st])

(* A remove-block-property op commits in the worker before the debounced
   sync-db-changes refresh (~150ms) reaches the views, so an sdk caller
   asserting on the page right after the promise resolves would still
   see the stale row. Drop it from the decoded data eagerly — the next
   refresh re-renders the same state. *)
let drop_row = S.drop_row

(* Property config dropdown — .ls-property-dropdown opened from a row's
   .property-k (or the property page's "Configure" button). Mirrors
   property/config.cljs: name edit, type change, node tags, default
   value, available choices, cardinality, ui-position, hide toggles,
   delete-from-node. *)

open Promise_ext
open Lui_elements
module D = Properties_data
module S = Properties_state
module W = Wire

(* owner context for the row the menu was opened from *)
type menu_ctx =
  { owner_uuid : string (* entity uuid the property lives on *)
  ; owner_id : int option
  ; owner_is_tag : bool (* owner entity is a class/tag *)
  ; owner_title : string
  ; has_owner : bool (* false on the property page: no owner block *)
  ; refresh : unit -> unit
  ; row : W.t
  }

(* imperative-shape menu item as a [t] — callers (the table header's
   sort/pin options) build these and prepend them via ~more_options *)
let menuitem ?(cls = "") ?icon label act : t =
  Ui_components.menu_item ~text:label ~style_class:cls
    ?icon:(Option.map Icons.name_ref icon)
    ~on_press:(fun _ -> act ()) []

let menu_root_class =
  "ui__dropdown-menu-content ls-property-dropdown"

let prop_uuid m = D.entity_uuid_of (D.row_prop m.row)
let prop_ident m = D.row_ident m.row |> Option.value ~default:""
let prop_title m = D.row_title m.row
let prop_entity m = D.row_prop m.row
let prop_type m = D.row_type m.row
let closed_values m = D.row_closed_values m.row

let config_text ?(font_size = "0.875rem") value =
  scoped (fun context ->
    let clipped = Signal.state context.Lui_ui.ui_scheduler false in
    let apple = Lui_ui.host context = Lui_protocol.SwiftUIHost in
    let font_family = Settings_state.application_font_family ~apple () in
    let width = Platform.text_width ~font_family ~font_size [value] in
    let measure (frame : frame) =
      let overflow = Option.exists (fun w -> w > frame.width +. 0.5) width in
      if overflow <> Signal.get_state clipped then Runtime.signal_set clipped overflow
    in
    row ~min_width:0
      [ text ~truncate:true ~font_size ~value ~on_frame:measure []
      ; if_ ~test:(Signal.value clipped)
          (tooltip ~text:value ~anchor:`above ~anchor_offset:6. ~tooltip_delay:550 []) ])

(* cljs dropdown-editor-menuitem .inner-wrap: title (opacity .9) on the
   left; desc (text-xs, opacity .5) or a sm switch on the right *)
let config_content ~icon_name ?desc ?desc_icon ?toggle ?(chevron = false)
    ?(forbid = false) title : t =
  row ~grow:1. ~min_width:0 ~main:`space_between ~cross:`center ~gap:4
    ([ row ~cross:`center ~gap:8 ~grow:1. ~min_width:0
         [ row ~cross:`center ~shrink:0. [Icons.raw ~size:16. icon_name]
         ; Ui_components.with_props [Ui_components.Prop.opacity 0.9] (config_text title) ] ]
     @ (match desc with
        | Some d when d <> "" ->
            let icon = Option.fold ~none:[] ~some:(fun icon ->
              [row ~shrink:0. [Icon_picker.icon_el ~size:15. icon]]) desc_icon in
            [ Ui_components.with_props
                [ Ui_components.Prop.line_height "1rem"
                ; Ui_components.Prop.opacity 0.5 ]
                (row ~cross:`center ~gap:6 ~min_width:0 ~max_width:100
                   (icon @ [config_text ~font_size:"0.75rem" d])) ]
        | _ -> [])
     @ (match toggle with
        | Some on ->
            [ row ~cross:`center ~shrink:0.
                [switch_ ~style_class:"ui__switch" ~width:32 ~height:18
                ~padding:3 ~border_width:0 ~corner_radius:9
                ~background:
                  (if on then "hsl(var(--primary))" else "hsl(var(--input))")
                ~foreground:"hsl(var(--background))" ~checked:on []] ]
        | None -> [])
     @ (if forbid then
          [ Ui_components.with_props [ Ui_components.Prop.opacity 0.4 ]
              (icon ~name:(`app "forbid-2") ~point_size:15 []) ]
        else [])
     @
     if chevron then
       [ Ui_components.with_props [ Ui_components.Prop.opacity 0.3 ]
           (icon ~name:(`app "chevron-right") ~point_size:16 []) ]
     else [])

type submenu_hover =
  { cancel_close : unit -> unit
  ; dismiss : unit -> unit
  ; set_child : (unit -> unit) option -> unit
  }

type submenu_key_entry =
  { trigger_id : string
  ; panel_id : string
  ; open_from_keyboard : unit -> unit
  ; close_from_keyboard : unit -> unit
  }

type submenu_coordinator =
  { mutable active : (int * (unit -> bool)) option
  ; ids : (string, int) Hashtbl.t
  }

let submenu_coordinator () = { active = None; ids = Hashtbl.create 8 }

let submenu_key_entries : (int, submenu_key_entry) Hashtbl.t =
  Hashtbl.create 8

let submenu_dom_seq = ref 0

let prevent_native_default (ev : Ui_services.ev) =
  if Platform.desktop then ev.Ui_services.prevent_default ()

let horizontal_key (ev : Ui_services.ev) =
  match ev.Ui_services.key, ev.Ui_services.target with
  | Some "ArrowRight", Some target ->
      let entry =
        Hashtbl.fold
          (fun _ (entry : submenu_key_entry) found ->
            match found with
            | Some _ -> found
            | None when
                Option.is_some
                  (target.Ui_services.closest ("#" ^ entry.trigger_id)) ->
                Some entry
            | None -> None)
          submenu_key_entries None
      in
      (match entry with
       | Some entry ->
           prevent_native_default ev;
           entry.open_from_keyboard ()
       | None -> ())
  | Some "ArrowLeft", Some target ->
      if Option.is_some (target.Ui_services.closest "input, textarea, [contenteditable='true']") then () else
      let entry =
        Hashtbl.fold
          (fun _ (entry : submenu_key_entry) found ->
            match found with
            | Some _ -> found
            | None when
                Option.is_some
                  (target.Ui_services.closest ("#" ^ entry.panel_id)) ->
                Some entry
            | None -> None)
          submenu_key_entries None
      in
      (match entry with
       | Some entry ->
           prevent_native_default ev;
           entry.close_from_keyboard ()
       | None -> ())
  | _ -> ()

let horizontal_keys_installed = ref false

let install_horizontal_keys () =
  if not !horizontal_keys_installed then (
    horizontal_keys_installed := true;
    Ui_services.dom_on_document_event ~capture:true "keydown" horizontal_key)

let submenu_id coordinator title =
  match Hashtbl.find_opt coordinator.ids title with
  | Some id -> id
  | None ->
      incr submenu_dom_seq;
      Hashtbl.add coordinator.ids title !submenu_dom_seq;
      !submenu_dom_seq

let prepare_submenu_open coordinator id =
  match coordinator.active with
  | Some (active_id, close) when active_id <> id -> close ()
  | _ -> true

(* dropdown-menu-sub: trigger row with desc + chevron, items in a
   popover at the trigger's right edge. Opening uses base-ui's 100ms
   submenu dwell. A diagonal path to the panel can cross plain rows,
   so only another submenu trigger should bypass the close delay. *)
let config_sub ?(padding = 4) ?width ?(role = `menu) ?(native_menu = false) ~coordinator ~icon_name ~title
    ?desc ?desc_icon items_of_hover : t =
 Lui_elements.scoped (fun context ->
  let open_ = Signal.state context.Lui_ui.ui_scheduler false in
  let focus_on_open = ref false in
  let id = submenu_id coordinator title in
  let key_id = id in
  let trigger_id = Printf.sprintf "property-submenu-trigger-%d" key_id in
  let panel_id = Printf.sprintf "property-submenu-panel-%d" key_id in
  (* The panel sits beside its parent menu; either side may be entered
     first while the pointer crosses between them. *)
  let over_trigger = ref false in
  let over_panel = ref false in
  let close_timer = ref None in
  let open_timer = ref None in
  let child = ref None in
  let cancel_close () =
    Option.iter Ui_services.timers_clear_timeout !close_timer;
    close_timer := None
  in
  let cancel_open () =
    Option.iter Ui_services.timers_clear_timeout !open_timer;
    open_timer := None
  in
  let deactivate () =
    match coordinator.active with
    | Some (active_id, _) when active_id = id -> coordinator.active <- None
    | _ -> ()
  in
  let rec set_open value =
    if Runtime.signal_get open_ <> value then (
      Runtime.signal_set open_ value;
      if value then
        coordinator.active <-
          Some (id, fun () ->
            if Option.is_some !child then false else (cancel_close (); set_open false; true))
      else begin
        focus_on_open := false;
        over_panel := false;
        child := None;
        deactivate ()
      end)
  in
  let schedule_close () =
    if not (!over_trigger || !over_panel) && Runtime.signal_get open_
       && Option.is_none !child && Option.is_none !close_timer then
      close_timer :=
        Some
          (Ui_services.timers_timeout
             (fun () ->
               close_timer := None;
               set_open false)
             400)
  in
  let schedule_open () =
    if (not (Runtime.signal_get open_)) && Option.is_none !open_timer then
      open_timer :=
        Some
          (Ui_services.timers_timeout
             (fun () ->
               open_timer := None;
               if prepare_submenu_open coordinator id then set_open true)
             100)
  in
  let cancel_timers () =
    cancel_close ();
    cancel_open ()
  in
  let focus_first_row (panel : Ui_services.el) =
    if !focus_on_open then begin
      focus_on_open := false;
      match
        panel.Ui_services.query
          "input, textarea, menuitem, [role='menuitem'], [role='option'], button"
      with
      | Some row -> row.Ui_services.focus ()
      | None -> ()
    end
  in
  let focus_panel_first_row () =
    match Ui_services.dom_by_id panel_id with
    | Some panel -> focus_first_row panel
    | None -> ()
  in
  let open_from_keyboard () =
    cancel_timers ();
    let already_open = Runtime.signal_get open_ in
    if prepare_submenu_open coordinator id then (
      focus_on_open := true;
      set_open true;
      if already_open then focus_panel_first_row ())
  in
  let dismiss () =
    cancel_timers ();
    set_open false;
    ignore (Ui_services.timers_timeout (fun () ->
      Option.iter (fun trigger -> trigger.Ui_services.focus ())
        (Ui_services.dom_by_id trigger_id)) 0)
  in
  let close_from_keyboard () =
    match !child with Some close -> close () | None -> dismiss ()
  in
  Hashtbl.replace submenu_key_entries key_id
    { trigger_id; panel_id; open_from_keyboard; close_from_keyboard };
  let set_child next =
    child := next;
    if Option.is_some next then cancel_close ()
  in
  let hover = { cancel_close; dismiss; set_child } in
  Signal.on_dispose context.Lui_ui.ui_scope (fun () ->
    cancel_timers ();
    Hashtbl.remove submenu_key_entries key_id;
    deactivate ());
  (Ui_components.with_props [ Ui_components.Prop.accessibility_label title ]
   @@ Ui_components.menu_item
     ~accessibility_identifier:trigger_id
     ~on_press:(fun _ ->
       cancel_timers ();
       (* one trigger toggle like the value pickers' anchored popups:
          pressing an open submenu's trigger closes it *)
       if Runtime.signal_get open_ then dismiss ()
       else if prepare_submenu_open coordinator id then (
         focus_on_open := role = `dialog;
         set_open true))
     ~on_pointer_enter:(fun _ ->
       over_trigger := true;
       if prepare_submenu_open coordinator id then (
         cancel_close ();
         schedule_open ()))
     ~on_pointer_leave:(fun _ ->
       over_trigger := false;
       cancel_open ();
       schedule_close ())
     [ config_content ~icon_name ?desc ?desc_icon ~chevron:true title
     ; if_ ~test:(Signal.value open_)
         (popover ~key:("property-submenu-" ^ string_of_int key_id)
            ~target:(Anchor { side = `right; source = Target trigger_id;
                       align = `start
                     ; offset = Ui_components.nested_menu_side_offset
                         ~parent_padding:Ui_components.property_menu_padding
                     ; align_offset = 0. }) ~role ~min_width:128 ?width ~padding
            ~data_attrs:(("data-property-menu-part", "nested")
               :: (if native_menu then ["data-app-menu", "true"] else []))
            ~accessibility_identifier:panel_id
            ~on_appear:(fun _ ->
              match Ui_services.dom_by_id panel_id with
              | Some panel -> focus_first_row panel
              | None -> ())
            ~background:"hsl(var(--popover))"
            ~border_color:"hsl(var(--border))" ~border_width:1
            ~corner_radius:6 ~transition:Ui_components.popover_transition
            ~on_pointer_enter:(fun _ -> over_panel := true; cancel_close ())
            ~on_pointer_leave:(fun _ -> over_panel := false; schedule_close ())
            ~on_dismiss:(fun _ -> if Option.is_none !child then dismiss ())
            [ column ~gap:0 (items_of_hover hover) ])
     ]))

(* ----- type sub-pane ----- *)

let type_names =
  [ ("default", "property/type-text"); ("number", "property/type-number")
  ; ("date", "property/type-date")
  ; ("datetime", "property/type-datetime")
  ; ("checkbox", "property/type-checkbox"); ("url", "property/type-url")
  ; ("node", "property/type-node"); ("asset", "property/type-asset") ]

(* ----- ui-position sub-pane ----- *)

let positions =
  [ ("properties"
    , "property/ui-position-properties")
  ; ("block-left"
    , "property/ui-position-block-left")
  ; ("block-right"
    , "property/ui-position-block-right")
  ; ("block-below"
    , "property/ui-position-block-below") ]

(* ---------- declarative menu view ---------- *)

let schema_locked m =
  Ui_services.env_publishing () || D.getb (prop_entity m) "logseq.property/built-in?"

let rec type_submenu coordinator m ~update : t =
 Lui_elements.scoped (fun context ->
  let used = Signal.state context.Lui_ui.ui_scheduler true in
  if not (schema_locked m) then
    ignore (let* values =
       D.property_values ~property_ident:(prop_ident m)
         ~block:W.Nil
     in
     if Ui_effect.alive context.Lui_ui.ui_scope then
       Runtime.signal_set used (W.elems values <> []);
     Js.Promise.resolve ());
  let desc = Option.map I18n.t (List.assoc_opt (prop_type m) type_names) in
  (reactive
     (fun locked ->
       if schema_locked m || locked then
         Ui_components.with_props
           [ Ui_components.Prop.accessibility_label (I18n.t "property/type") ]
           (Ui_components.menu_item ~disabled:true
              [ config_content ~icon_name:"letter-t" ?desc ~forbid:true
                  (I18n.t "property/type") ])
       else type_sub_open coordinator m ~update ?desc ())
     (Signal.value used)))

and type_sub_open coordinator m ~update ?desc () =
  config_sub ~coordinator ~native_menu:true ~icon_name:"letter-t" ~title:(I18n.t "property/type") ?desc
    (fun submenu -> List.map
       (fun (ty, label_key) ->
         Ui_components.menu_item ~text:(I18n.t label_key)
           ~checked:(prop_type m = ty)
           ~on_press:(fun _ ->
             ignore (let* result = D.upsert_property_no_name ~ident:(prop_ident m)
                  ~schema:
                    (W.Map
                       [ ( W.Keyword "logseq.property/type"
                         , W.Keyword ty )
                       ])
                  () in
               Outliner_ops.check_loader_result result;
               submenu.dismiss ();
               update ["logseq.property/type", W.Keyword ty];
               S.refresh_all ();
               Js.Promise.resolve ()))
           [] )
       type_names)

let position_submenu coordinator m ~update =
  config_sub ~coordinator ~native_menu:true ~icon_name:"float-left" ~title:(I18n.t "property/ui-position")
    ?desc:(match D.getf (prop_entity m) "logseq.property/ui-position" with
           | Some _ ->
               Option.map I18n.t (List.assoc_opt (D.row_position m.row) positions)
           | None -> None)
    (fun submenu -> List.map
       (fun (pos, label_key) ->
         Ui_components.menu_item ~text:(I18n.t label_key)
           ~icon:(Icons.name_ref (match pos with
             | "block-left" -> "layout-align-right"
             | "block-right" -> "layout-align-left"
             | "block-below" -> "layout-align-top"
             | _ -> "layout-distribute-horizontal"))
           ~on_press:(fun _ ->
             match prop_uuid m with
             | Some pu ->
                 ignore (let* result = D.set_block_property ~block_uuid:pu
                      ~ident:"logseq.property/ui-position"
                      ~value:(W.Keyword pos) in
                   Outliner_ops.check_loader_result result;
                   submenu.dismiss ();
                   update ["logseq.property/ui-position", W.Keyword pos];
                   S.refresh_all ();
                   Js.Promise.resolve ())
             | None -> ())
           [])
       positions)

let supports_position m =
  List.mem (prop_type m) ["default"; "number"; "date"; "checkbox"; "node"]
  && not (List.mem (prop_ident m)
    ["logseq.property.class/extends"; "logseq.property.class/properties";
     "logseq.property/enable-history?"; "block/title"; "block/tags";
     "block/created-at"; "block/updated-at"])
  && not (prop_type m = "default" && closed_values m = []
    && D.row_position m.row = "properties")

let removes_from_tag m = m.owner_is_tag || D.row_is_class_schema m.row

let delete_confirm_dialog m ~close =
  let from_tag = removes_from_tag m in
  let title, desc, confirm_label =
    if from_tag then
      I18n.t1 "property/remove-from-tag-confirm-title" m.owner_title,
      I18n.t1 "property/delete-from-tag-confirm" (prop_title m),
      I18n.t "property/remove-from-tag-action"
    else
      I18n.t "property/delete-from-node",
      I18n.t1 "property/delete-from-node-confirm" (prop_title m),
      I18n.t "ui/delete"
  in
  let repo = Runtime.repo () in
  Dialogs_state.ask ~title ~desc ~confirm_label ~destructive:true
    ~on_confirm:(fun () ->
      if Runtime.repo () = repo then begin
        if from_tag then
          ignore
            (D.class_remove_property ~class_uuid:m.owner_uuid
               ~ident:(prop_ident m))
        else
          ignore
            (D.remove_block_property ~block_uuid:m.owner_uuid
               ~ident:(prop_ident m));
        S.refresh_all ();
        close ()
      end) ()

let nested_popup hover ?(align = `start) ?(padding = 4) ~role ~width trigger content =
  Lui_elements.scoped (fun context ->
    let open_ = Signal.state context.Lui_ui.ui_scheduler false in
    incr submenu_dom_seq;
    let anchor_id = "property-detail-" ^ string_of_int !submenu_dom_seq in
    let close () =
      hover.set_child None;
      Runtime.signal_set open_ false;
      ignore (Ui_services.timers_timeout (fun () ->
        Option.iter (fun (anchor : Ui_services.el) ->
          Option.iter (fun trigger -> trigger.Ui_services.focus ())
            (anchor.Ui_services.query "button, select, [role='menuitem']"))
          (Ui_services.dom_by_id anchor_id)) 0)
    in
    Signal.on_dispose context.ui_scope (fun () ->
      if Runtime.signal_get open_ then hover.set_child None);
    let toggle () =
      if Runtime.signal_get open_ then close () else (
        hover.set_child (Some close);
        Runtime.signal_set open_ true)
    in
    box ~accessibility_identifier:anchor_id
      [ trigger toggle
      ; if_ ~test:(Signal.value open_)
          (popover ~key:anchor_id
             ~target:(Anchor {side=`below; source=Parent; align;
                 offset=4.; align_offset=0.})
             ~role ~width ~padding ~background:"hsl(var(--popover))"
             ~data_attrs:(("data-property-menu-part", "nested")
               :: (if role = `menu then ["data-app-menu", "true"] else []))
             ~border_color:"hsl(var(--border))" ~border_width:1 ~corner_radius:6
             ~transition:Ui_components.popover_transition
             ~on_pointer_enter:(fun _ -> hover.cancel_close ())
             ~on_dismiss:(fun _ -> close ())
             [content close]) ])

let icon_wire (icon : Node_icon.t) =
  W.Map ([ W.Keyword "type", W.Keyword icon.icon_kind
         ; W.Keyword "id", W.String icon.icon_id ]
         @ Option.fold ~none:[] ~some:(fun color ->
             [ W.Keyword "color", W.String color ]) icon.icon_color)

let icon_control ?(on_chosen = fun _ -> ()) hover ~label icon =
  nested_popup hover ~role:`dialog ~width:382 ~padding:0
    (fun toggle ->
      Ui_components.button ~variant:`ghost ~size:`sm ~text:""
        ~label ~on_press:(fun _ -> Emoji_mart.install (); toggle ())
        [ reactive (fun value ->
            let icon = Option.value value ~default:(Node_icon.tabler "question-mark") in
            Icon_picker.icon_el icon) (Signal.value icon) ])
    (fun close ->
      Icon_picker.picker_view ~del:(Runtime.signal_get icon <> None)
        ~emoji_only:false ~close ~on_chosen:(fun value ->
          let value = match value with
            | Icon_picker.Emoji id -> Some (Node_icon.emoji id)
            | Icon_picker.Tabler (id, color) -> Some (Node_icon.tabler ?color id)
            | Icon_picker.Remove -> None
          in
          Runtime.signal_set icon value;
          on_chosen value))

let text_form_view ?(disabled = false) ?icon_field ?(extra_fields = []) ~title_v ~desc_v
    ~title_placeholder ~desc_placeholder on_save : t =
  Lui_elements.scoped (fun context ->
    let sched = context.Lui_ui.ui_scheduler in
    let title = Signal.state sched title_v in
    let desc = Signal.state sched desc_v in
    let saving = Signal.state sched false in
    let save_error = Signal.state sched None in
    let initial_icon, icon_view = match icon_field with
      | Some (hover, label, icon) -> icon, Some (hover, label)
      | None -> None, None
    in
    let icon = Signal.state sched initial_icon in
    let can_save title desc icon saving =
      not saving && String.trim title <> ""
      && (String.trim title <> String.trim title_v
          || String.trim desc <> String.trim desc_v || icon <> initial_icon)
    in
    let save () =
      let name = String.trim (Runtime.signal_get title) in
      let description = String.trim (Runtime.signal_get desc) in
      let image = Runtime.signal_get icon in
      if can_save name description image (Runtime.signal_get saving) then (
        Runtime.signal_set saving true;
        Runtime.signal_set save_error None;
        let done_ () =
          if Ui_effect.alive context.ui_scope then Runtime.signal_set saving false;
          Js.Promise.resolve ()
        in
        ignore
          ((let* () = on_save name description image in done_ ())
           |> Js.Promise.catch (fun e ->
             (if Ui_effect.alive context.ui_scope then
                Runtime.signal_set save_error
                  (Some (I18n.t "ui/save-changes-error")));
             Ui_services.log_error ("Property configuration save failed", e);
             done_ ())))
    in
    column ~gap:8 ~padding:8
      ([ row ~gap:8 ~cross:`center
          (Option.fold ~none:[] ~some:(fun (hover, label) ->
             [ icon_control hover ~label icon ]) icon_view
           @ [ Ui_components.text_field ~grow:1. ~disabled ~placeholder:title_placeholder
                 ~text:(reactive Fun.id (Signal.value title))
                 ~on_input:(Signal.set title) ~on_submit:(fun _ -> save ()) [] ])
      ; Ui_components.textarea ~disabled ~placeholder:desc_placeholder
          ~text:(reactive Fun.id (Signal.value desc)) ~on_input:(Signal.set desc) [] ]
      @ extra_fields
      @ [ reactive
          (fun error ->
            match error with
            | Some message ->
                Ui_components.with_props
                  [ Ui_components.Prop.font_size "0.75rem"
                  ; Ui_components.Prop.line_height "1rem" ]
                  (text ~key:"save-error"
                     ~foreground:"hsl(var(--destructive, #b91c1c))"
                     ~value:message [])
            | None -> box ~key:"save-error" ~display:`none [])
          (Signal.value save_error)
      ; row ~main:`end_
          [ Ui_components.button ~variant:`primary ~text:(I18n.t "ui/save")
              ~disabled:(reactive (fun name description image busy ->
                  not (can_save name description image busy))
                (Signal.value title) (Signal.value desc)
                (Signal.value icon) (Signal.value saving))
              ~on_press:(fun _ -> save ()) [] ] ]))

let description entity =
  Option.fold ~none:"" ~some:D.value_display (D.getf entity "logseq.property/description")

let save_icon uuid image =
  let ident = "logseq.property/icon" in
  match image with
  | None -> D.remove_block_property ~block_uuid:uuid ~ident
  | Some icon -> D.set_block_property ~block_uuid:uuid ~ident ~value:(icon_wire icon)

let name_pane_view m hover ~update : t =
  let property = prop_entity m in
  let old_icon = Node_icon.own property in
  let old_desc = description property in
  text_form_view ~title_v:(prop_title m) ~desc_v:old_desc ~disabled:(schema_locked m)
    ~icon_field:(hover, I18n.t "property/set-icon", old_icon)
    ~title_placeholder:(I18n.t "property/name-placeholder")
    ~desc_placeholder:(I18n.t "property/description-placeholder")
    (fun name desc image ->
      let uuid = Option.get (prop_uuid m) in
      let icon_changed = image <> old_icon in
      let desc_changed = desc <> old_desc in
      let icon_ident = "logseq.property/icon"
      and desc_ident = "logseq.property/description" in
      let properties =
        (if desc_changed && desc <> "" then [W.kw desc_ident, W.String desc] else [])
        @ (if icon_changed then Option.to_list (Option.map (fun v -> W.kw icon_ident, icon_wire v) image)
           else []) in
      let removals =
        (if desc_changed && desc = "" then [desc_ident] else [])
        @ (if icon_changed && image = None then [icon_ident] else [])
        |> List.map (fun ident ->
             Outliner_ops.op "remove-block-property" [W.Uuid uuid; W.kw ident]) in
      let edits =
        if name = prop_title m && properties = [] then removals
        else Outliner_ops.op "upsert-property"
          [W.kw (prop_ident m); W.Map [];
           W.Map [W.kw "property-name", W.String name; W.kw "properties", W.Map properties]]
          :: removals in
      (* Apply the name, description, and icon as one worker transaction. *)
      let* result = Outliner_ops.apply_result edits in
      if Option.is_some result then begin
        hover.dismiss ();
        update
          [ "block/title", W.String name
          ; desc_ident, (if desc = "" then W.Nil else W.String desc)
          ; icon_ident, Option.fold ~none:W.Nil ~some:icon_wire image ];
        S.refresh_all ()
      end;
      Js.Promise.resolve ())

let edit_choice_view m hover choice ~close ~refresh =
  let choice_id = D.entity_uuid_of choice in
  let old_icon = Node_icon.own choice in
  let title = match D.entity_title_of choice with
    | Some title -> title
    | None -> Option.fold ~none:"" ~some:D.value_display (D.getf choice "logseq.property/value")
  in
  let old_description = description choice in
  let form extra_fields scope =
    text_form_view ~title_v:title ~desc_v:old_description
      ~title_placeholder:(I18n.t "property/title-placeholder")
      ~desc_placeholder:(I18n.t "property/description-placeholder")
      ~extra_fields ~icon_field:(hover, I18n.t "property/set-icon", old_icon)
      (fun value description image ->
        let* result =
          match choice_id with
          | Some uuid when value = String.trim title && description = String.trim old_description ->
              save_icon uuid image
          | _ ->
              let icon =
                if image = old_icon then None
                else Some (Option.fold ~none:W.Nil ~some:icon_wire image)
              in
              D.upsert_closed_value ~ident:(prop_ident m)
                ?choice_id ~value ?icon ~description ?scoped_class_id:(scope ()) ()
        in
        Outliner_ops.check_loader_result result;
        close ();
        refresh ();
        Js.Promise.resolve ())
  in
  match choice_id, m.owner_is_tag, m.owner_id with
  | None, true, Some owner_id ->
      Lui_elements.scoped (fun context ->
        let scoped = Signal.state context.ui_scheduler true in
        let label = I18n.t1 "property/scope-choice-to-tag" m.owner_title in
        form [Ui_components.checkbox ~text:label ~label
                ~checked:(reactive Fun.id (Signal.value scoped))
                ~on_toggle:(Signal.set scoped) []]
          (fun () -> if Runtime.signal_get scoped then Some owner_id else None))
  | _ -> form [] (fun () -> None)

type choice_scope_context =
  { class_owner : bool
  ; scope_ids : int list
  ; tag_exclusion_ids : int list
  ; owner_exclusion_ids : int list
  }

let empty_choice_scope_context (m : menu_ctx) =
  { class_owner = m.owner_is_tag
  ; scope_ids = (if m.owner_is_tag then Option.to_list m.owner_id else [])
  ; tag_exclusion_ids = []
  ; owner_exclusion_ids = []
  }

let choice_scope_ids choice =
  match D.getf choice "logseq.property/choice-classes" with
  | Some w -> List.filter_map D.entity_id_of (W.elems w)
  | None -> []

let choice_visible ctx choice =
  Properties_value.choice_visible choice ctx.scope_ids
    (ctx.owner_exclusion_ids @ ctx.tag_exclusion_ids)

let hidden_excluded_choice ctx choice =
  ctx.class_owner && choice_scope_ids choice = []
  &&
  match D.entity_id_of choice with
  | Some id -> List.mem id ctx.owner_exclusion_ids
  | None -> false

let hidden_scoped_choice ctx choice =
  ctx.class_owner && choice_scope_ids choice <> []
  && not (choice_visible ctx choice)

let ids_field entity key =
  match D.getf entity key with
  | Some w -> List.filter_map D.entity_id_of (W.elems w)
  | None -> []

let exclusion_ids entity =
  ids_field entity "logseq.property/choice-exclusions"

let fetch_choice_scope_context m context st =
  if not m.has_owner || m.owner_uuid = "" then ()
  else
    ignore
      (let* owner =
         Runtime.invoke3 "thread-api/pull" (D.repo ())
           (W.String
              "[:block/uuid {:block/tags [:db/id {:logseq.property/choice-exclusions [:db/id]}]} {:logseq.property/choice-exclusions [:db/id]}]"
           )
           (D.uuid_ref m.owner_uuid)
       in
       if Ui_effect.alive context.Lui_ui.ui_scope then (
         let owner = D.untag owner in
         let tags =
           match D.getf owner "block/tags" with
           | Some w -> W.elems w
           | None -> []
         in
         let tag_ids = List.filter_map D.entity_id_of tags in
         let tag_exclusion_ids = List.concat_map exclusion_ids tags in
         let owner_exclusion_ids =
           if m.owner_is_tag then exclusion_ids owner else []
         in
         Runtime.signal_set st
           { class_owner = m.owner_is_tag
           ; scope_ids =
               (if m.owner_is_tag then Option.to_list m.owner_id else [])
               @ tag_ids
           ; tag_exclusion_ids
           ; owner_exclusion_ids
           });
       Js.Promise.resolve ())

(* choices pane: scrollable list + add + per-choice edit *)
let partition_choices ctx choices =
  let visible = List.filter (choice_visible ctx) choices in
  let hidden =
    if ctx.class_owner then
      List.filter (hidden_excluded_choice ctx) choices
      @ List.filter (hidden_scoped_choice ctx) choices
    else []
  in
  visible, hidden

let displayed_choices ctx show_hidden choices =
  let visible, hidden = partition_choices ctx choices in
  visible @ if show_hidden then hidden else []

let choices_pane_view m hover ~default_choice_id ~close_menu : t =
 Lui_elements.scoped (fun context ->
  let sched = context.Lui_ui.ui_scheduler in
  let choices_st : W.t list Signal.state = Signal.state sched (closed_values m) in
  let scope_ctx_st =
    Signal.state sched (empty_choice_scope_context m)
  in
  let show_hidden_st = Signal.state sched false in
  let refetch () =
    ignore
      (let* w = D.closed_values (W.Keyword (prop_ident m)) in
       if Ui_effect.alive context.ui_scope then Runtime.signal_set choices_st (W.elems w);
       Js.Promise.resolve ())
  in
  refetch ();
  fetch_choice_scope_context m context scope_ctx_st;
  let preview = Signal.state sched None in
  let saving_order = Signal.state sched false in
  incr submenu_dom_seq;
  let list_id = "property-choices-" ^ string_of_int !submenu_dom_seq in
  let insertion = Signal.state sched None in
  let pointer = Drag_drop.Pointer.create () in
  Signal.on_dispose context.ui_scope (fun () -> Drag_drop.Pointer.cancel pointer);
  let current_displayed_choices () =
    let ctx = Runtime.signal_get scope_ctx_st in
    displayed_choices ctx (Runtime.signal_get show_hidden_st)
      (Runtime.signal_get choices_st)
  in
  let drag choice (detail : pointer_detail) =
    if detail.button = 0 && not (Runtime.signal_get saving_order)
       && not (Ui_services.env_publishing ()) then (
      let source = Option.get (D.entity_uuid_of choice) in
      let repo = Runtime.repo () in
      let initial = current_displayed_choices () in
      let candidate (event : Ui_services.ev) =
        if Runtime.repo () <> repo || current_displayed_choices () <> initial then None
        else
          let rows = Ui_services.dom_query_all "[data-choice-id]"
            |> List.filter_map (fun el ->
                 if el.Ui_services.attr "data-choice-list" = Some list_id
                 then Option.map (fun id -> el, id) (el.Ui_services.attr "data-choice-id")
                 else None) in
          Option.bind (Drag_drop.hit_row ~x:event.x ~y:event.y rows) (fun target ->
            Drag_drop.reorder ~key:D.entity_uuid_of ~source:(Some source) ~target:(Some target) initial
            |> Option.map (fun (order, side) -> target, order, side))
      in
      let publish next =
        if Runtime.signal_get insertion <> next then Runtime.signal_set insertion next in
      let clear_insertion () = publish None; hover.set_child None in
      let drop event =
        clear_insertion ();
        match candidate event with
        | None -> ()
        | Some (target, order, side) ->
            Runtime.publish_together (fun () ->
              Signal.set saving_order true;
              Signal.set preview (Some order));
            let settled () =
              if Ui_effect.alive context.ui_scope then
                Runtime.publish_together (fun () ->
                  Signal.set preview None;
                  Signal.set saving_order false);
              Js.Promise.resolve ()
            in
            ignore ((let* result = D.reorder_closed_value ~ident:(prop_ident m)
                ~source ~target ~after:(side = Drag_drop.After) in
              Outliner_ops.check_loader_result result;
              if Ui_effect.alive context.ui_scope then
                Runtime.signal_set choices_st (W.elems result);
              S.refresh_all ();
              settled ()) |> Js.Promise.catch (fun _ ->
                Ui_services.log_error_message "[properties] choice reorder failed";
                Toast.error (I18n.t "ui/save-changes-error");
                settled ()))
      in
      Drag_drop.Pointer.start pointer ~distance:5. ~x:detail.x ~y:detail.y ~label:(D.choice_label choice)
        ~move:(fun event ->
          hover.set_child (Some (fun () -> Drag_drop.Pointer.cancel pointer));
          publish (Option.map (fun (target, _, side) -> target, side) (candidate event)))
        ~drop ~on_cancel:clear_insertion)
  in
  let refresh () = S.refresh_all (); refetch () in
  let choice_children choice close ctx =
    let cid = D.entity_id_of choice in
    let scoped_ids = choice_scope_ids choice in
    let owner_scoped = Option.fold ~none:false ~some:(fun id -> List.mem id scoped_ids) m.owner_id in
    let scoped_elsewhere = scoped_ids <> [] && not owner_scoped in
    let deletable =
      not m.owner_is_tag || owner_scoped
      || (scoped_ids = [] && String.trim (D.ref_title choice) = "")
    in
    let owner_excluded =
      match cid with
      | Some id -> List.mem id ctx.owner_exclusion_ids
      | None -> false
    in
    (match prop_type m, scoped_elsewhere, prop_uuid m, cid with
       | ("default" | "number"), false, Some pu, Some cid ->
           let selected id = id = Some cid in
           [ Ui_components.menu_item ~text:(I18n.t "property/set-default-choice")
               ~checked:(reactive selected (Signal.value default_choice_id))
               ~on_press:(fun _ ->
                 let ident = "logseq.property/default-value" in
                 let is_default = selected (Runtime.signal_get default_choice_id) in
                 let write =
                   if is_default then D.remove_block_property ~block_uuid:pu ~ident
                   else D.set_block_property ~block_uuid:pu ~ident ~value:(W.Int cid)
                 in
                 (* The worker broadcasts the localized validation toast. *)
                 ignore (let* result = write in
                   Outliner_ops.check_loader_result result;
                   Runtime.signal_set default_choice_id (if is_default then None else Some cid);
                   close ();
                   refresh ();
                   Js.Promise.resolve ()))
               []
           ]
       | _ -> [])
    @ (match m.owner_is_tag, m.owner_id, cid with
       | true, Some owner_id, Some cid ->
           (if scoped_ids = [] then
              [ Ui_components.menu_item
                  ~text:(I18n.t1 "property/hide-for-tag" m.owner_title)
                  ~checked:owner_excluded ~selection_placement:`leading
                  ~on_press:(fun _ ->
                    let write =
                      if owner_excluded then
                        D.delete_property_value ~block_uuid:m.owner_uuid
                          ~ident:"logseq.property/choice-exclusions"
                          ~value:(W.Int cid)
                      else
                        D.set_block_property ~block_uuid:m.owner_uuid
                          ~ident:"logseq.property/choice-exclusions"
                          ~value:(W.Int cid)
                    in
                    ignore
                      (let* result = write in
                       Outliner_ops.check_loader_result result;
                       fetch_choice_scope_context m context scope_ctx_st;
                       close ();
                       refresh ();
                       Js.Promise.resolve ()))
                  []
              ]
            else [])
           @ (if scoped_ids = [] then [] else
                let label =
                  if owner_scoped then I18n.t1 "property/remove-scope-for-tag" m.owner_title
                  else I18n.t1 "property/use-choice-in-tag" m.owner_title
                in
                [ Ui_components.menu_item ~text:label
                    ~on_press:(fun _ ->
                      ignore (let* result = D.set_choice_scope ~choice_id:cid
                          ~class_id:owner_id ~add:(not owner_scoped) in
                        Outliner_ops.check_loader_result result;
                        close ();
                        refresh ();
                        Js.Promise.resolve ())) [] ])
       | _ -> [])
    @ (match D.entity_uuid_of choice with
       | Some cu when deletable ->
           [ Ui_components.menu_item ~variant:`destructive ~text:(I18n.t "ui/delete")
               ~disabled:(D.getb (D.untag choice) "logseq.property/built-in?")
               ~on_press:(fun _ ->
                 let repo = Runtime.repo () in
                 close ();
                 Dialogs_state.ask ~destructive:true
                   ~title:(I18n.t1 "property.choice/delete-confirm-title" (D.choice_label choice))
                   ~desc:(I18n.t1 "property.choice/delete-confirm-desc" (prop_title m))
                   ~confirm_label:(I18n.t "ui/delete")
                   ~on_confirm:(fun () ->
                     if Runtime.repo () = repo then
                       ignore (let* result = D.delete_closed_value ~ident:(prop_ident m)
                           ~choice_uuid:cu in
                         Outliner_ops.check_loader_result result;
                         refresh ();
                         Js.Promise.resolve ())) ())
               [] ]
       | _ -> [])
  in
  let choice_editor choice trigger =
    nested_popup hover ~role:`dialog ~width:260 trigger
      (fun close -> edit_choice_view m hover choice ~close ~refresh)
  in
  let add_choice close =
    Lui_elements.scoped (fun context ->
      let candidates = Signal.state context.ui_scheduler None in
      ignore (let* values = D.property_values ~property_ident:(prop_ident m) ~block:W.Nil in
        if Ui_effect.alive context.ui_scope then (
          let choices = Runtime.signal_get choices_st in
          let module Keys = Set.Make (String) in
          let existing_ids = Keys.of_list (List.filter_map D.entity_uuid_of choices) in
          let existing_titles = Keys.of_list (List.map D.ref_title choices) in
          let candidates' = List.filter_map (fun entry ->
            match D.getf entry "label", Option.bind (D.getf entry "value") D.entity_uuid_of with
            | Some W.Nil, _ -> None
            | Some value, Some uuid ->
                let label = D.value_display value in
                if Keys.mem uuid existing_ids || Keys.mem label existing_titles then None
                else Some (value, uuid)
            | _ -> None) (W.elems values) in
          Runtime.signal_set candidates (Some candidates'));
        Js.Promise.resolve ());
      reactive (function
        | None -> column []
        (* A blank text block is a held value, unlike a nil placeholder. Include
           it in a conversion, but leave the first-choice form available when
           there are no named values. *)
        | Some values when List.for_all (fun (value, _) -> D.value_empty_p value) values ->
            column [edit_choice_view m hover (W.Map []) ~close ~refresh]
        | Some values ->
            column ~gap:8 ~padding:8
              [ text ~value:(I18n.t "property/existing-values") []
              ; scroll ~max_height:220
                  [ column ~gap:4 (List.map (fun (value, _) -> text ~value:(D.choice_label value) []) values) ]
              ; row ~main:`end_
                  [ Ui_components.button ~variant:`primary ~text:(I18n.t "property/add-choices")
                      ~on_press:(fun _ ->
                        ignore (let* result = D.add_existing_to_closed_values
                          ~ident:(prop_ident m) (List.map snd values) in
                          Outliner_ops.check_loader_result result;
                          (* Conversion can replace the property key with a choice pill,
                             removing the anchor of the entire configuration menu. *)
                          close_menu ();
                          S.refresh_all ();
                          Js.Promise.resolve ())) [] ] ])
        (Signal.value candidates))
  in
  let choice_row choice ctx =
    Lui_elements.scoped (fun context ->
      let icon = Signal.state context.ui_scheduler (Node_icon.own choice) in
      let change_icon icon =
        ignore (let* result = save_icon (Option.get (D.entity_uuid_of choice)) icon in
          Outliner_ops.check_loader_result result;
          refresh ();
          Js.Promise.resolve ())
      in
      let uuid = Option.get (D.entity_uuid_of choice) in
      let indicators = Drag_drop.marker ~source:(Signal.value insertion) (function
          | Some (target, side) when target = uuid -> Some side
          | _ -> None) in
      Ui_components.with_props [Ui_components.Prop.position `relative]
      (row ~gap:0 ~cross:`center ~data_attrs:["data-choice-id", uuid; "data-choice-list", list_id]
        ([ Ui_components.icon_button ~icon:(`app "grip-vertical") ~variant:`ghost ~size:`sm ~width:28
            ~label:(I18n.t "property/drag-to-reorder") ~on_pointer_down:(drag choice)
            ~disabled:(Ui_services.env_publishing ()) []
        ; icon_control ~on_chosen:change_icon hover ~label:(I18n.t "property/set-icon") icon
        ; box ~grow:1.
            [ choice_editor choice (fun toggle ->
                Ui_components.menu_item ~text:(D.choice_label choice)
                  ~on_press:(fun _ -> toggle ()) []) ]
        ; nested_popup hover ~align:`end_ ~role:`menu ~width:190
            (fun toggle ->
              Ui_components.icon_button ~icon:(`app "dots") ~variant:`ghost ~size:`sm
                ~label:(I18n.t "property/more-settings") ~on_press:(fun _ -> toggle ()) [])
            (fun close -> column ~gap:0 (choice_children choice close ctx)) ] @ indicators)))
  in
  column ~gap:0
    [ reactive
        (fun choices ctx show_hidden ->
          let _, hidden = partition_choices ctx choices in
          if ctx.class_owner && hidden <> [] then
            row ~main:`start
              [ Ui_components.button ~variant:`ghost ~size:`sm
                  ~text_alignment:`start
                  ~text:
                    (if show_hidden then I18n.t "property/hide-hidden-choices"
                     else I18n.t "property/show-hidden-choices")
                  ~on_press:(fun _ ->
                    Runtime.signal_set show_hidden_st (not show_hidden))
                  [] ]
          else column [])
        (Signal.value choices_st) (Signal.value scope_ctx_st)
        (Signal.value show_hidden_st)
    ; scroll ~style_class:"ls-property-choices" ~max_height:240
        [ column ~key:"choices"
            [ keyed
                ~source:(reactive
                  (fun choices ctx show_hidden preview ->
                    match preview with
                    | Some order -> order
                    | None -> displayed_choices ctx show_hidden choices)
                  (Signal.value choices_st) (Signal.value scope_ctx_st)
                  (Signal.value show_hidden_st) (Signal.value preview))
                ~key:(fun c -> Option.value (D.entity_uuid_of c) ~default:(D.ref_title c))
                ~cmp:String.compare
                ~mount:(fun choice ->
                  reactive (fun choice ctx -> choice_row choice ctx) choice
                    (Signal.value scope_ctx_st)) ] ]
    ; nested_popup hover ~role:`dialog ~width:260
        (fun toggle -> Ui_components.menu_item ~icon:(`app "plus")
          ~disabled:(Ui_services.env_publishing ()) ~text:(I18n.t "property/add-choice")
          ~on_press:(fun _ -> toggle ()) [])
        add_choice ])

let node_tags_view m hover : t =
 Lui_elements.scoped (fun context ->
  let sched = context.Lui_ui.ui_scheduler in
  let scope = context.Lui_ui.ui_scope in
  let repo = Runtime.repo () in
  let current () = Ui_effect.alive scope && Runtime.repo () = repo in
  let classes = Signal.state sched [] in
  let selected = Signal.state sched
    (match D.getf (prop_entity m) "logseq.property/classes" with
     | Some values -> List.filter_map D.entity_uuid_of (W.elems values)
     | None -> []) in
  let saving = Signal.state sched false in
  let save make_class =
    if current () && not (Runtime.signal_get saving) then begin
      Runtime.signal_set saving true;
      ignore ((let* c = make_class () in
        if not (current ()) then Js.Promise.resolve () else
        let uuid = Option.get (D.entity_uuid_of c) in
        let chosen = Runtime.signal_get selected in
        let add = not (List.mem uuid chosen) in
        let* _ = D.transact
          [W.List [W.Keyword (if add then "db/add" else "db/retract");
            D.uuid_ref (Option.get (prop_uuid m));
            W.Keyword "logseq.property/classes"; D.uuid_ref uuid]] in
        if current () then begin
          Runtime.signal_set selected
            (if add then uuid :: chosen else List.filter ((<>) uuid) chosen);
          if not (List.exists (fun item -> D.entity_uuid_of item = Some uuid)
                    (Runtime.signal_get classes)) then
            Runtime.signal_set classes (Runtime.signal_get classes @ [c]);
          Runtime.signal_set saving false
        end;
        S.refresh_all ();
        Js.Promise.resolve ())
        |> Js.Promise.catch (fun _ ->
          if current () then Runtime.signal_set saving false;
          Ui_services.log_error_message "[properties] node tag update failed";
          Toast.error (I18n.t "ui/save-changes-error");
          Js.Promise.resolve ()))
    end in
  ignore (let* values = D.all_classes () in
    if current () then Runtime.signal_set classes (W.elems values);
    Js.Promise.resolve ());
  let new_tag title = save (fun () ->
    let* result = D.create_class title in
    let uuid = Option.get (D.create_result_uuid result) in
    Js.Promise.resolve (W.Map
      [W.Keyword "block/uuid", W.Uuid uuid;
       W.Keyword "block/title", W.String title])) in
  column ~gap:4 ~padding:4
    [ nested_popup hover ~role:`dialog ~width:260
        (fun toggle ->
          Ui_components.menu_item ~on_press:(fun _ -> toggle ())
            [ row ~gap:8 ~cross:`center
                [ Icons.raw ~size:16. "plus"
                ; reactive (fun tags values ->
                let titles = List.filter_map (fun value ->
                  match D.entity_uuid_of value with
                  | Some uuid when List.mem uuid tags ->
                      Some ("#" ^ D.ref_title value)
                  | _ -> None) values in
                  if titles = [] then
                    text ~min_width:0 ~value:(I18n.t "property/choose-tags") []
                  else
                    (* master class-select: the chosen tags wrap as
                       "#title" runs instead of truncating to one line *)
                    row ~gap:4 ~flex_wrap:`wrap ~cross:`center ~min_width:0
                      (List.map (fun title -> text ~value:title []) titles))
                    (Signal.value selected) (Signal.value classes) ] ])
        (fun _ ->
          reactive (fun values ->
            let items = List.filter_map (fun c ->
              Option.map (fun uuid ->
                Properties_select.item ~key:uuid (D.ref_title c) (fun () ->
                  save (fun () -> Js.Promise.resolve c))) (D.entity_uuid_of c)) values in
            Properties_select.view ~placeholder:(I18n.t "property/choose-tags")
              ~compact:true ~multiple_choices:true
              ~selected_keys:(Signal.value selected)
              ~new_case_sensitive:true ~new_option:new_tag items) (Signal.value classes)) ])

let supports_default_value m =
  List.mem (prop_type m) ["default"; "number"; "checkbox"]
  && not (D.row_many m.row)
  && closed_values m = []
  && prop_ident m <> "logseq.property/enable-history?"

let multiple_values_item m ~update : t =
  Lui_elements.scoped (fun context ->
    let many = D.row_many m.row in
    let used = Signal.state context.ui_scheduler None in
    ignore (let* values = D.property_values ~property_ident:(prop_ident m) ~block:W.Nil in
      if Ui_effect.alive context.ui_scope then
        Runtime.signal_set used (Some (W.elems values <> []));
      Js.Promise.resolve ());
    let save () =
      let cardinality = W.Keyword (if many then "one" else "many") in
      ignore (let* result = D.upsert_property_no_name ~ident:(prop_ident m)
        ~schema:(W.Map [W.Keyword "db/cardinality", cardinality]) () in
        Outliner_ops.check_loader_result result;
        update ["db/cardinality", cardinality];
        S.refresh_all ();
        Js.Promise.resolve ())
    in
    let title = I18n.t "property/multiple-values" in
    Ui_components.with_props [Ui_components.Prop.accessibility_label title]
      (Ui_components.menu_item
         ~disabled:(reactive Option.is_none (Signal.value used))
         ~on_press:(fun _ ->
           match Runtime.signal_get used with
           | Some true when not many ->
               Dialogs_state.ask ~title ~desc:(I18n.t "property/multiple-values-confirm")
                 ~destructive:true
                 ~on_confirm:save ()
           | Some _ -> save ()
           | None -> ())
         [config_content ~icon_name:"checks" ~toggle:many title]))

let default_value_pane_view m hover ~update : t =
  let ident = "logseq.property/default-value" in
  let value = Option.fold ~none:"" ~some:D.value_display (D.getf (prop_entity m) ident) in
  Lui_elements.scoped (fun context ->
    let buffer = Signal.state context.Lui_ui.ui_scheduler value in
    let save () =
      let next = String.trim (Runtime.signal_get buffer) in
      if next <> value then
        ignore (let uuid = Option.get (prop_uuid m) in
          let* result =
            if next = "" then D.remove_block_property ~block_uuid:uuid ~ident
            else D.create_property_text_block ~block_uuid:uuid ~ident ~title:next
                ~new_block_id:(Ui_services.env_random_uuid ()) () in
          Outliner_ops.check_loader_result result;
          hover.dismiss ();
          update [ident, (if next = "" then W.Nil else W.String next)];
          S.refresh_all ();
          Js.Promise.resolve ())
    in
    column ~gap:8 ~padding:8
      [ Ui_components.text_field ~placeholder:(I18n.t "property/set-value")
          ~text:(reactive Fun.id (Signal.value buffer))
          ~on_input:(Signal.set buffer) ~on_submit:(fun _ -> save ()) []
      ; row ~main:`end_
          [ Ui_components.button ~variant:`primary ~text:(I18n.t "ui/save")
              ~disabled:(reactive (fun text -> String.trim text = value) (Signal.value buffer))
              ~on_press:(fun _ -> save ()) [] ] ])

(* cljs checkbox-state-mapping: pick the choice an unchecked / checked
   checkbox maps to (logseq.property/choice-checkbox-state false/true) *)
let checkbox_mapping_item coordinator m =
  let state_of choice =
    match D.getf (D.untag choice) "logseq.property/choice-checkbox-state" with
    | Some (W.Bool value) -> Some value
    | _ -> None
  in
  config_sub ~coordinator ~icon_name:"checkbox"
    ~title:(I18n.t "property/checkbox-state-mapping")
    (fun hover ->
      [ Lui_elements.scoped (fun context ->
          let choices = closed_values m in
          let mapped state = List.find_opt (fun choice -> state_of choice = Some state) choices in
          let select_for key state =
            let selected = Signal.state context.ui_scheduler (mapped state) in
            let pick choice close =
              let id = Option.get (D.entity_uuid_of choice) in
              let ident = "logseq.property/choice-checkbox-state" in
              ignore (let* result = D.set_block_property ~block_uuid:id ~ident
                  ~value:(W.Bool state) in
                Outliner_ops.check_loader_result result;
                let* () = match Runtime.signal_get selected with
                  | Some current when D.entity_uuid_of current <> Some id ->
                      let* result = D.remove_block_property
                        ~block_uuid:(Option.get (D.entity_uuid_of current)) ~ident in
                      Outliner_ops.check_loader_result result;
                      Js.Promise.resolve ()
                  | _ -> Js.Promise.resolve () in
                if Ui_effect.alive context.ui_scope then (
                  Runtime.signal_set selected (Some choice);
                  close ());
                S.refresh_all ();
                Js.Promise.resolve ())
            in
            column ~key:key ~gap:8
              [ text ~value:(I18n.t key) []
              ; nested_popup hover ~role:`menu ~width:160
                  (fun toggle ->
                    select ~text:(reactive (Option.fold ~none:(I18n.t "property/select-choice")
                      ~some:D.choice_label) (Signal.value selected))
                      ~container_relative_frame:`horizontal ~height:32
                      ~corner_radius:6 ~background:"hsl(var(--background))"
                      ~border_width:1 ~border_color:"hsl(var(--input))"
                      ~on_press:(fun _ -> toggle ()) [])
                  (fun close -> column ~gap:0 (List.map (fun choice ->
                    Ui_components.menu_item ~text:(D.choice_label choice)
                      ~checked:(Runtime.signal_get selected = Some choice)
                      ~on_press:(fun _ -> pick choice close) []) choices)) ]
          in
          Ui_components.with_props [ Ui_components.Prop.font_size "0.875rem" ]
            (column ~gap:16 ~padding:8 ~width:159
               [ select_for "property/map-unchecked-to" false
               ; select_for "property/map-checked-to" true ])) ])

(* cljs: owner menu toggle adding the property to the owner's
   logseq.property/checkbox-display-properties *)
let show_as_checkbox_item m : t =
 Lui_elements.scoped (fun context ->
  let checked = Signal.state context.Lui_ui.ui_scheduler false in
  let prop_id = D.entity_id_of (prop_entity m) in
  ignore
    (let* owner = D.entity_by_uuid m.owner_uuid in
     if Ui_effect.alive context.Lui_ui.ui_scope then
       Runtime.signal_set checked (Option.exists (D.displays_checkbox owner) prop_id);
     Js.Promise.resolve ());
  let title =
    I18n.t
      (if m.owner_is_tag then "property/show-as-checkbox-on-tagged-nodes"
       else "property/show-as-checkbox-on-node")
  in
  (reactive
     (fun on ->
       Ui_components.with_props [ Ui_components.Prop.accessibility_label title ]
         (Ui_components.menu_item
            ~on_press:(fun _ ->
              match prop_id with
              | Some id ->
                  let ident = "logseq.property/checkbox-display-properties" in
                  ignore (let* result =
                    if on then
                      D.delete_property_value ~block_uuid:m.owner_uuid ~ident ~value:(W.Int id)
                    else
                      D.set_block_property ~block_uuid:m.owner_uuid ~ident ~value:(W.Int id) in
                    Outliner_ops.check_loader_result result;
                    if Ui_effect.alive context.ui_scope then Runtime.signal_set checked (not on);
                    S.refresh_choice_display id;
                    S.refresh_all ();
                    Js.Promise.resolve ())
              | None -> ())
            [ config_content ~icon_name:"checkbox" ~toggle:on title ]))
     (Signal.value checked)))

let main_items coordinator context m ~default_choice_id ~update ~close =
  let toggle_view label ident_key =
    let checked = Signal.state context.Lui_ui.ui_scheduler
      (D.getb (prop_entity m) ident_key) in
    Ui_components.with_props [ Ui_components.Prop.accessibility_label label ]
    @@ Ui_components.menu_item
      ~on_press:(fun _ ->
        match prop_uuid m with
        | Some pu ->
            let next = not (Runtime.signal_get checked) in
            Runtime.signal_set checked next;
            ignore
              (D.set_block_property ~block_uuid:pu ~ident:ident_key
                 ~value:(W.Bool next));
            S.refresh_all ()
        | None -> ())
      [ reactive
          (fun current ->
            config_content ~icon_name:"eye-off" ~toggle:current label)
          (Signal.value checked) ]
  in
  let sep k = Menu_item.separator ~key:("cfg-sep-" ^ k) ~mv:8 ~mh:0 () in
  let special = List.mem (prop_ident m)
    ["block/title"; "block/tags"; "block/created-at"; "block/updated-at"] in
  (if special then [] else
     [config_sub ~coordinator ~role:`dialog ~icon_name:"pencil" ~title:(I18n.t "property/name")
        ~desc:(prop_title m) ?desc_icon:(Node_icon.own (prop_entity m)) ~width:260
        (fun hover -> [name_pane_view m hover ~update])])
    @ [type_submenu coordinator m ~update]
    @ (if prop_type m = "node" && prop_ident m <> "logseq.property.class/extends" then
         let title = I18n.t "property/specify-node-tags" in
         [ if schema_locked m then
             Ui_components.menu_item ~disabled:true
               [config_content ~icon_name:"hash" ~forbid:true title]
           else
             config_sub ~coordinator ~icon_name:"hash" ~title ~width:240
               (fun hover -> [node_tags_view m hover]) ]
       else [])
    @ (if supports_default_value m then
       let title = I18n.t "property/default-value" in
       if prop_type m = "checkbox" then
         let ident = "logseq.property/scalar-default-value" in
         let checked = D.getb (prop_entity m) ident in
         [Ui_components.with_props [Ui_components.Prop.accessibility_label title]
           (Ui_components.menu_item ~checked
             ~on_press:(fun _ ->
               ignore (let* result = D.set_block_property
                 ~block_uuid:(Option.get (prop_uuid m)) ~ident ~value:(W.Bool (not checked)) in
                 Outliner_ops.check_loader_result result;
                 update [ident, W.Bool (not checked)];
                 S.refresh_all ();
                 Js.Promise.resolve ()))
             [config_content ~icon_name:"settings-2" title])]
       else
         let desc = match D.getf (prop_entity m) "logseq.property/default-value" with
           | Some value -> D.value_display value
           | None -> I18n.t "property/set-value" in
         [config_sub ~coordinator ~role:`dialog ~icon_name:"settings-2" ~title ~desc ~width:240
            (fun hover -> [default_value_pane_view m hover ~update])]
       else [])
    @ (if D.row_supports_choices m.row then
      [ config_sub ~coordinator ~icon_name:"list" ~width:256
          ~title:(I18n.t "property/available-choices")
          ~desc:(match closed_values m with
                 | [] -> ""
                 | vs -> I18n.t1 "property/choices-count" (string_of_int (List.length vs)))
          (fun hover ->
            let close_menu () = if Ui_effect.alive context.ui_scope then close () in
            [choices_pane_view m hover ~default_choice_id ~close_menu]) ] else [])
    @ (if D.row_supports_choices m.row
          && List.length (closed_values m) >= 2 then
      [ checkbox_mapping_item coordinator m ] else [])
    @ (if D.row_supports_many m.row && not (schema_locked m) then
      [ multiple_values_item m ~update ] else [])
    @ (if special || List.mem (prop_ident m)
        ["logseq.property/enable-history?"; "logseq.property.class/extends";
         "logseq.property.class/properties"]
       then [] else
         [sep "position"]
         @ (if supports_position m then [position_submenu coordinator m ~update] else [])
         @ [ toggle_view (I18n.t "property/hide-by-default") "logseq.property/hide?"
           ; toggle_view (I18n.t "property/hide-empty-value") "logseq.property/hide-empty-value" ])
    (* cljs: go-to / delete only when opened for an owner block *)
    @ (if not m.has_owner || special then [] else
      [ sep "owner"
      ; Ui_components.menu_item ~icon:(Icons.name_ref "share-3")
          ~text:(I18n.t "property/go-to-this-property")
          ~on_press:(fun _ ->
            (match prop_uuid m with
             | Some u ->
                 Runtime.mark_nav ();
                 Ui_services.nav_set_hash
                   (Runtime.nav_hash ("#/page/" ^ u))
             | None -> ());
            close ())
          [] ])
    @ (if m.has_owner && D.row_supports_choices m.row
          && List.length (closed_values m) >= 2 then
         [ show_as_checkbox_item m ] else [])
    @ (if not m.has_owner || (not (removes_from_tag m)
       && List.mem (prop_ident m)
            ["logseq.property.class/extends"; "logseq.property.class/properties"]) then [] else
       let from_tag = removes_from_tag m in
       let item = Ui_components.menu_item ~variant:`destructive ~icon:(Icons.name_ref "x")
           ~text:(I18n.t (if from_tag then "property/delete-from-tag"
                          else "property/delete-from-node"))
           ~on_press:(fun _ -> delete_confirm_dialog m ~close) [] in
       if from_tag && prop_ident m = "logseq.property/template-applied-to" then
         [ scoped (fun ctx ->
             let owner = Ui_effect.load ~sched:ctx.ui_scheduler ~scope:ctx.ui_scope
                 (Subs_state.task_of_promise (D.entity_by_uuid m.owner_uuid)) in
             let removable = function
               | Ui_effect.Ready entity ->
                   D.entity_id_of entity <> None
                   && D.getk (D.untag entity) "db/ident" <> Some "logseq.class/Template"
               | Ui_effect.Loading | Ui_effect.Failed _ -> false in
             if_ ~test:(reactive removable owner) item) ]
       else [item])

let fields_with changes = function
  | W.Map fields ->
      W.Map (List.filter_map (fun (key, value) ->
        if value = W.Nil then None else Some (W.Keyword key, value)) changes
        @ List.filter (fun (key, _) ->
            not (List.exists (fun (changed, _) ->
              key = W.Keyword changed || key = W.String changed) changes)) fields)
  | _ -> invalid_arg "Expected property fields"

let menu_body_view ?anchor ~more_options ~with_title m ~close : t =
  Lui_elements.scoped (fun context ->
    (* A nested popover only dismisses itself. Close the owning menu on a
       press outside all its panels, leaving Escape to unwind one level. *)
    Ui_services.dom_subscribe_document_event ~scope:context.Lui_ui.ui_scope
      ~capture:true "mousedown" (fun ev ->
        match ev.Ui_services.target with
        | Some target when Option.is_none (target.closest "[data-property-menu-part]")
                           && Option.is_none (target.closest ".ls-property-dropdown")
                           && not (Option.exists (fun anchor -> anchor.Ui_services.contains target) anchor) ->
            close ()
        | _ -> ());
    let row = Signal.state context.Lui_ui.ui_scheduler m.row in
    (* The property page loads a raw reference, while display rows include the entity. *)
    let default_choice_id = Signal.state context.ui_scheduler
      (match D.getf (prop_entity m) "logseq.property/default-value" with
       | Some (W.Int id) -> Some id
       | Some entity -> D.entity_id_of entity
       | None -> None) in
    let coordinator = submenu_coordinator () in
    let update changes =
      if Ui_effect.alive context.ui_scope then (
        let current = Runtime.signal_get row in
        let property = fields_with changes (D.untag (D.row_prop current)) in
        Runtime.signal_set row (fields_with ["property", property] current))
    in
    let title = if with_title then
      [ Ui_components.with_props
          [ Ui_components.Prop.padding_vertical 8
          ; Ui_components.Prop.padding_horizontal 8
          ; Ui_components.Prop.opacity 0.8 ]
          (text ~style_class:"ls-menu-h3" ~value:(I18n.t "property/configure") []) ]
      else [] in
    reactive (fun row ->
      column ~gap:0 ~data_attrs:["data-property-menu-part", "root"]
        (title @ more_options
          @ main_items coordinator context {m with row} ~default_choice_id ~update ~close))
      (Signal.value row))

let menu_view ~owner_uuid ~owner_id ~owner_is_tag ~owner_title ~refresh
    ~close row : t =
 Lui_elements.scoped (fun _ ->
  let has_owner = true in
  let m =
    { owner_uuid; owner_id; owner_is_tag; owner_title; has_owner; refresh; row }
  in
  (popover ~key:"property-menu"
     ~target:(Anchor { side = `below; source = Parent;
            align = `start; offset = 4.0; align_offset = 0. }) ~role:`menu
     ~style_class:menu_root_class ~width:Ui_components.property_menu_width
     ~padding:Ui_components.property_menu_padding ~foreground:"inherit"
     ~transition:Ui_components.popover_transition
     ~on_dismiss:(fun _ -> close ())
     [ menu_body_view ~more_options:[] ~with_title:false m ~close ]))

(* Open the dropdown anchored to a clicked element (property-k) — the
   anchored-opener twin of menu_view: same body, positioned by the
   anchor's rect. `more_options` items lead the config items — cljs
   prepends the table header's sort/pin options and hides the
   Configure title. *)
let open_menu ~(anchor : Ui_services.el) ~owner_uuid ~owner_id
    ~owner_is_tag ~owner_title ~refresh ?(more_options = [])
    ?(with_title = true) ?(has_owner = true) ?anchor_alignment row =
  let m =
    { owner_uuid; owner_id; owner_is_tag; owner_title; has_owner; refresh; row }
  in
  let show ?key ?generation ?keep_anchor () =
    let close = ref (fun () -> ()) in
    let content = menu_body_view ~anchor
        ~more_options ~with_title m ~close:(fun () -> !close ()) in
    let key =
      Properties_popup.open_anchored ?key ?generation ?keep_anchor
        ~role:`menu ~cls:menu_root_class
        ~width:Ui_components.property_menu_width ~padding:Ui_components.property_menu_padding
        ~fill_available:true ?anchor_alignment anchor content in
    close := (fun () -> S.remove_view_overlay key)
  in
  match anchor.Ui_services.attr "id" with
  | Some id when id <> "" ->
      Properties_popup.toggle_value id (fun ~key ~generation ->
        show ~key ~generation ~keep_anchor:true ())
  | _ -> show ()

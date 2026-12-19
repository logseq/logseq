(* View chrome: tabs, sort/filter/search actions, filter chips — mirrors
   views.cljs view-head + filters UI.

   Declarative: the head renders through the Lui_elements tree; tabs and
   chip rows reconcile via `keyed`, counts/dimmed state via reactive
   props. Ephemeral surfaces (view-tab menu, column/filter pickers) mount
   imperatively via Views_popup with an id-addressable node as anchor. *)

module D = Logseq_el
module I = I18n
module V = Views_state
module Wr = Views_wire
module W = Wire
module P = Views_popup
module L = Lui_protocol

type t = Lui_elements.t

open Lui_elements

let if_ = Lui_elements.if_
let sig_of (inst : V.inst) : V.vstate Signal.signal =
  (Signal.value (inst.V.st))
let refresh inst = (V.ops ()).V.o_refresh inst
let icon_el = Views_table.icon_el

let action_button ?(extra = "") ~label ?accessibility_identifier ~on_press children : t =
  Ui_components.button ~text:"" ~variant:`ghost ~size:`sm ~label ~style_class:extra
    ~data_attrs:["data-tooltip", ""]
    ~width:24 ~min_width:24 ~height:24 ~min_height:24 ~padding:0
    ~main:`center ~cross:`center ~foreground:"hsl(var(--muted-foreground))"
    ?accessibility_identifier ~on_press children

let toolbar_action_button ?(extra = "") ~label ?accessibility_identifier ~on_press children : toolbar_el =
  Ui_components.toolbar_button ~text:"" ~variant:`ghost ~size:`sm ~label ~style_class:extra
    ~data_attrs:["data-tooltip", ""]
    ~width:24 ~min_width:24 ~height:24 ~min_height:24 ~padding:0
    ~main:`center ~cross:`center ~foreground:"hsl(var(--muted-foreground))"
    ?accessibility_identifier ~on_press children

let ghost_button_with make ?(extra = "") ~title_ icon_name ~on_click =
  make ?extra:(Some extra) ~label:title_ ?accessibility_identifier:None ~on_press:(fun _ -> on_click ())
    [ icon ~name:(Icons.name_ref icon_name) ~point_size:18 [] ]

let ghost_btn = ghost_button_with action_button
let toolbar_ghost_btn = ghost_button_with toolbar_action_button

let count_of (s : V.vstate) =
  let decoded = match s.V.data with
    | Wr.VGrouped _ | Wr.VGroupedList _ -> List.length (Views_table.all_row_uuids s)
    | _ -> Wr.row_count s.V.data in
  max s.V.items_count decoded

let set_filters = V.set_filters

(* view-type ident -> tabler icon (cljs get-icon-by-view-type via
   built-in-property :logseq.property/icon) *)
let view_type_icon v =
  match v.Wr.vtype with
  | "logseq.property.view/type.list" -> "list"
  | "logseq.property.view/type.gallery" -> "layout-grid"
  | _ -> "table"

(* ---------- tabs ---------- *)

(* cljs view-tab-button: icon (ls-icon-color-wrap) + title text + item
   count on the current tab *)
let view_tab_anchor_id inst (v : Wr.view_ent) =
  "view-tab-" ^ string_of_int inst.V.id ^ "-" ^ v.Wr.vu

let view_tab inst (v_sig : Wr.view_ent Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  (* icon/title/count ride v_sig — a rename or retype republishes the
     same keyed item, and a mount-time snapshot froze the tab until the
     next remount *)
  let v0 = Signal.get v_sig in
  let isig = sig_of inst in
  let current_sig =
    Logseq_el.own ctx
      (Signal.map (fun (s : V.vstate) -> s.V.view_uuid = v0.Wr.vu) isig)
  in
  (* data-view-tab-id is a DOM marker with no component prop —
     accessibility_identifier carries the stable anchor *)
  (* cljs view-tab-button is text-sm (14px), not the LUI button
     size-sm default 16px; .ls-dim (opacity-75 when not current) is the
     opacity signal *)
  (Ui_parts.float_prop Lui_protocol.Opacity
    ~value:(reactive (fun cur -> if cur then 1. else 0.75) current_sig)
    (Ui_components.with_props [ Ui_components.Prop.font_size "0.875rem" ]
    (Ui_components.button ~text:"" ~variant:`ghost ~size:`sm ~label:(V.display_title v0)
       ~style_class:"ls-view-tab"
       ~height:24 ~min_height:24
       ~padding_horizontal:0 ~padding_vertical:0
       ~accessibility_identifier:(view_tab_anchor_id inst v0)
       ~on_press:(fun _ ->
         let v = Signal.get v_sig in
         if (V.get inst).V.view_uuid = v.Wr.vu
            && not (Option.exists (V.fetch_fresh inst) !(inst.V.pending_selection))
         then
           match Ui_services.dom_by_id (view_tab_anchor_id inst v) with
           | Some b ->
               ignore
                 (P.show_menu ~anchor:b
                    ((* cljs Rename is a dropdown-menu-sub with an inline
                        block-container editor, not a flat item *)
                     P.MSub
                       ( (I.t "view/rename")
                       , [ P.MCustom (I.t "view/rename", (V.ops ()).V.o_rename_box inst v) ] )
                     :: (* cljs only offers Delete when >1 view exists *)
                        (if List.length (V.get inst).V.views > 1 then
                           [ P.MItem
                               ( (I.t "ui/delete")
                               , fun () ->
                                   Views_db.delete_blocks [ v.Wr.vu ] (fun () ->
                                       let next =
                                         List.filter
                                           (fun x -> x.Wr.vu <> v.Wr.vu)
                                           (V.get inst).V.views
                                       in
                                       V.update inst (fun s -> { s with V.views = next });
                                       match next with
                                       | n :: _ -> (V.ops ()).V.o_select_view inst n
                                       | [] -> ())) ]
                         else [])))
           | None -> ()
         else (V.ops ()).V.o_select_view inst v)
       [ (* cljs view-tab-button: (when-not references? icon) — the refs
            sections show the bare title *)
         if_
           ~test:
             (Logseq_el.own ctx
                (Signal.map
                   (fun (_ : V.vstate) ->
                     match inst.V.kind with
                     | V.KLinkedRefs | V.KUnlinkedRefs -> false
                     | _ -> true)
                   isig))
           (row ~cross:`center ~style_class:"ls-icon-color-wrap"
              [ icon ~point_size:15 ~name:(Icons.name_ref (view_type_icon v0))
                  ~style_class:("ls-icon-" ^ view_type_icon v0)
                  ~name_signal:
                    (Logseq_el.own ctx
                       (Signal.map
                          (fun (v : Wr.view_ent) ->
                            Icons.name_ref (view_type_icon v))
                          v_sig))
                  [] ])
       ; text
           ~value:(reactive V.display_title v_sig)
           []
       ; (* show-items-count? is set for linked-references but not
            unlinked — linked also appends /total when the unfiltered
            block-ref-count exceeds the filtered items-count *)
         if_
           ~test:
             (Logseq_el.own ctx
                (Signal.map
                   (fun (s : V.vstate) ->
                     s.V.view_uuid = v0.Wr.vu
                     && inst.V.feature <> "query-result"
                     && inst.V.kind <> V.KUnlinkedRefs
                     && (inst.V.kind <> V.KLinkedRefs || Wr.has_rows s.V.data)
                     && count_of s > 0)
                   isig))
           (text ~font_size:"0.75rem" ~line_height:"1rem"
              ~data_attrs:(if inst.V.kind = V.KAllPages then ["aria-live", "polite"] else [])
              ~foreground:"hsl(var(--muted-foreground))"
              ~value_signal:
                (Logseq_el.own ctx
                   (Signal.map
                      (fun (s : V.vstate) ->
                        let n = count_of s in
                        if inst.V.kind = V.KLinkedRefs && s.V.refs_total > n
                        then Printf.sprintf "%d/%d" n s.V.refs_total
                        else string_of_int n)
                      isig))
              []) ]))))

(* .views > tabs + .ls-add-view — the button rides the same
   head-hover/popup-open opacity signal as .view-actions (G7 pattern:
   Signal.state + ~opacity, no hover primitive) *)
let tabs_el inst ~op : t =
 Lui_elements.scoped (fun ctx ->
  (row ~style_class:"views" ~cross:`center ~gap:8 ~min_width:0
    [ Lui_elements.keyed
        ~source:
          (Logseq_el.own ctx
             (Signal.map (fun (s : V.vstate) -> s.V.views) (sig_of inst)))
        ~key:(fun (v : Wr.view_ent) -> v.Wr.vu)
        ~cmp:String.compare
        ~mount:(view_tab inst)
    ; Ui_parts.float_prop Lui_protocol.Opacity ~value_signal:op
        (Ui_components.button ~text:"" ~variant:`ghost ~size:`sm ~label:(I.t "view/add-new-view")
           ~style_class:"ls-add-view"
           ~transition:"opacity 300ms ease-in"
           ~height:28 ~min_height:28 ~padding_horizontal:4 ~padding_vertical:2
           ~margin_left:(-4)
           ~foreground:
             "hsl(var(--muted-foreground))"
           ~on_press:(fun _ -> (V.ops ()).V.o_create_view inst)
           [ icon ~name:(`app "plus") ~point_size:15 [] ]) ]))

(* ---------- sorting popup ---------- *)

let move_sort ~source ~target sorting =
  let index id = List.find_index (fun so -> so.V.s_id = id) sorting in
  match index source, index target with
  | Some from, Some into when from <> into ->
      let moved = List.nth sorting from in
      let rec insert = function
        | [] -> []
        | so :: rest when so.V.s_id = target ->
            if from < into then so :: moved :: rest else moved :: so :: rest
        | so :: rest -> so :: insert rest
      in
      insert (List.filter (fun so -> so.V.s_id <> source) sorting)
  | _ -> sorting

let sorting_popup inst anchor =
  let s = V.get inst in
  let set_asc so asc =
    let current = List.find (fun x -> x.V.s_id = so.V.s_id) (V.get inst).V.sorting in
    if current.V.s_asc <> asc then begin
      V.update inst (fun s ->
        { s with
          V.sorting =
            List.map
              (fun x ->
                if x.V.s_id = so.V.s_id then { x with V.s_asc = asc }
                else x)
              s.V.sorting
        });
      V.persist_sorting inst;
      refresh inst
    end
  in
  let remove_sort so =
    if List.length (V.get inst).V.sorting = 1 then P.close_all ();
    V.update inst (fun s ->
        { s with
          V.sorting =
            List.filter (fun x -> x.V.s_id <> so.V.s_id) s.V.sorting
        });
    V.persist_sorting inst;
    refresh inst
  in
  let sort_order_id col_id =
    Printf.sprintf "view-%d-sort-order-%s" inst.V.id col_id
  in
  let visible_sorting (s : V.vstate) =
    List.filter (fun so -> List.exists (fun c -> c.V.c_id = so.V.s_id) s.V.columns)
      s.V.sorting
  in
  let visible_ids () = List.map (fun so -> so.V.s_id) (visible_sorting (V.get inst)) in
  let drag_handle active target source = Lui_elements.scoped (fun context ->
    let request = Ui_effect.request () in
    let update_drag = ref None in
    let clear () =
      update_drag := None;
      if !active = Some source then active := None;
      Signal.set target None;
      ignore (Ui_effect.issue request)
    in
    let start (origin : pointer_detail) =
      if origin.button = 0 then begin
        clear ();
        let ids = visible_ids () in
        if List.length ids > 1 then begin
          active := Some source;
          let ticket = Ui_effect.issue request in
          let reload = Runtime.capture_reload_origin () in
          let latest = ref None and bounds = ref None in
          let update () =
            match !latest, !bounds with
            | Some (released, (pointer : pointer_detail)), Some rects ->
                let state = V.get inst in
                if state.V.view_uuid <> s.V.view_uuid
                   || not (Option.fold ~none:false ~some:Runtime.reload_origin_current reload)
                   || visible_ids () <> ids then clear ()
                else begin
                  let x = pointer.x and y = pointer.y in
                  let (_, top, _, _), _ = rects.(0) in
                  let (_, last_top, _, last_height), _ = rects.(Array.length rects - 1) in
                  let hit =
                    if Float.abs (y -. origin.y) < 8. || y < top
                       || y > last_top +. last_height then None
                    else
                      Array.fold_left (fun nearest ((left, top, width, height), id) ->
                        let distance = Float.abs (y -. top -. height /. 2.) in
                        if x >= left && x <= left +. width && height > 0.
                           && Option.fold ~none:true
                                ~some:(fun (best, _) -> distance < best) nearest
                        then Some (distance, id) else nearest)
                        None rects
                      |> function
                          | Some (_, id) when id <> source -> Some id
                          | _ -> None
                  in
                  if released then begin
                    clear ();
                    Option.iter (fun destination ->
                      (V.ops ()).V.o_reconfigure inst
                        (fun s ->
                          { s with V.sorting = move_sort ~source ~target:destination s.V.sorting })
                        (fun ~current ~previous:_ next after ->
                          V.write_sorting ~current next after)) hit
                  end else Signal.set target hit
                end
            | _ -> ()
          in
          update_drag := Some (fun released pointer ->
            match !latest with
            | Some (true, _) -> ()
            | _ -> latest := Some (released, pointer); update ());
          let measurements =
            Array.of_list (List.map (fun id -> Ui_services.dom_measure_rect (sort_order_id id)) ids)
          in
          Ui_effect.task ~scope:context.Lui_ui.ui_scope (Ui_task.all measurements)
            ~ok:(fun rects -> if Ui_effect.is_current request ticket then begin
              bounds := Some (Array.map2 (fun rect id -> rect, id) rects (Array.of_list ids));
              update ()
            end)
            ~error:(fun _ -> if Ui_effect.is_current request ticket then clear ())
        end
      end
    in
    let track released pointer = Option.iter (fun f -> f released pointer) !update_drag in
    let finish (pointer : pointer_detail) =
      if pointer.button = 0 then begin
        if !active = Some source then active := None;
        track true pointer
      end
    in
    Ui_components.with_props
      [ Ui_components.Prop.cursor `pointer; Ui_components.Prop.user_select `none ]
      (row ~main:`center ~cross:`center ~width:22 ~height:28
        ~style_class:"ls-sort-grip"
        ~data_attrs:[("aria-label", I.t "view.table/drag-to-reorder"); ("style", "touch-action:none")]
        ~pointer_capture:true ~on_pointer_down:start
        ~on_pointer_move:(track false)
        ~on_pointer_up:finish
        ~on_pointer_cancel:(fun _ -> clear ())
        [icon ~name:(Icons.name_ref "grip-vertical") ~point_size:14 []]))
  in
  let order_select so_s = Lui_elements.scoped (fun context ->
    let opened = Signal.state context.Lui_ui.ui_scheduler false in
    let close () = Runtime.signal_set opened false in
    let choose value = close (); set_asc (Signal.get so_s) value in
    (box ~style_class:"ls-select-wrap"
       [ Ui_components.with_props
           [Ui_components.Prop.font_size "0.875rem"]
         (select ~style_class:"ls-sort-order"
           ~text:(reactive (fun so -> if so.V.s_asc then (I.t "view.table/ascending") else (I.t "view.table/descending")) so_s)
           ~height:32 ~min_height:32 ~padding_horizontal:8
           ~width:107
           ~corner_radius:6 ~background:"transparent"
           ~border_width:1 ~border_color:"var(--ls-border-color)"
           ~foreground:"var(--ls-primary-text-color)"
           ~on_press:(fun _ -> Runtime.signal_set opened (not (Runtime.signal_get opened)))
           [])
       ; if_ ~test:(Signal.value opened)
           (Ui_components.menu_card ~key:"sort-options" ~cls:"ls-sort-options"
              ~anchor:`below ~anchor_alignment:`start ~on_dismiss:(fun _ -> close ())
              (List.map (fun (value,label) ->
                 Ui_components.dropdown_menu_item ~style_class:"ls-sort-option" ~text:label
                   ~selected:(reactive (fun so -> so.V.s_asc = value) so_s)
                   ~selection_placement:`leading
                   ~padding_horizontal:8 ~padding_vertical:6 ~min_height:32
                   ~on_press:(fun _ -> choose value) [])
                 [true,(I.t "view.table/ascending"); false,(I.t "view.table/descending")])) ]))
  in
  let sort_row active target so_s =
    let so = Signal.sample so_s in
    let c = List.find (fun c -> c.V.c_id = so.V.s_id) s.V.columns in
    row ~style_class:"ls-sort-row" ~cross:`center ~main:`space_between ~gap:8
      ~padding_horizontal:8 ~accessibility_identifier:(sort_order_id so.V.s_id)
      ~corner_radius:4
      ~background:(reactive (fun id ->
        if id = Some so.V.s_id then "hsl(var(--accent) / 0.12)" else "transparent")
        (Signal.value target))
      (* The SDL host tracks hover while capture routes release to the grip. *)
      ~on_pointer_enter:(fun () ->
        match !active with
        | Some source when source <> so.V.s_id -> Signal.set target (Some so.V.s_id)
        | _ -> ())
      ~on_pointer_leave:(fun () ->
        if Runtime.signal_get target = Some so.V.s_id then Signal.set target None)
      ~data_attrs:[ ("tabindex", "0") ]
      [ row ~cross:`center ~gap:4
          [ drag_handle active target so.V.s_id
          ; text ~value:(c.V.c_name ^ ":") ~white_space:`nowrap
              ~foreground:"hsl(var(--muted-foreground))" [] ]
      ; row ~cross:`center ~gap:8
          [ order_select so_s
          ; Ui_components.with_props
              [ Ui_components.Prop.hover_background "hsl(var(--muted))" ]
              (Ui_components.icon_button ~variant:`ghost ~size:`sm ~height:28
                 ~padding_horizontal:4 ~corner_radius:4 ~style_class:"ls-sort-x"
                 ~foreground:"hsl(var(--muted-foreground))"
                 ~label:(I.t "view.table/delete-sort") ~icon:(Icons.name_ref "x")
                 ~on_press:(fun _ -> remove_sort (Signal.get so_s)) []) ] ]
  in
  (* cljs focuses the first sort row itself when the popup opens *)
  (match (V.get inst).V.sorting with
   | first :: _ ->
       ignore
         (Ui_services.timers_timeout
            (fun () ->
              match Ui_services.dom_by_id (sort_order_id first.V.s_id) with
              | Some el -> el.Ui_services.focus ()
              | None -> ())
            0)
   | [] -> ());
  P.show_custom ~anchor ~align_end:true ~toggle:true ~cls:"ls-view-order-setting"
    (Lui_elements.scoped (fun context ->
     let active = ref None in
     let target = Signal.state context.Lui_ui.ui_scheduler None in
     Ui_components.with_props [Ui_components.Prop.font_size "0.875rem"]
       (column ~gap:8 ~padding_vertical:8 ~width:270
          [ keyed
              ~source:(reactive visible_sorting (sig_of inst))
              ~key:(fun so -> so.V.s_id) ~cmp:String.compare ~mount:(sort_row active target)
          ; Ui_components.with_props
              [ Ui_components.Prop.hover_background "hsl(var(--muted))" ]
              (Ui_components.button ~variant:`ghost ~size:`sm ~main:`start
                 ~corner_radius:4 ~style_class:"ls-sort-delete"
                 ~padding_vertical:4 ~padding_horizontal:12
                 ~foreground:"hsl(var(--muted-foreground))"
                 ~icon:(Icons.name_ref "trash") ~text:(I.t "view.table/delete-sort")
                 ~on_press:(fun _ ->
                   P.close_all ();
                   V.update inst (fun s -> { s with V.sorting = [] });
                   V.persist_sorting inst;
                   refresh inst)
                 []) ])))

(* ---------- filter popup ---------- *)

let filterable_columns (s : V.vstate) =
  List.filter
    (fun c ->
      c.V.c_id <> "select" && c.V.c_id <> "id"
      && c.V.c_id <> "block.temp/refs-count")
    s.V.columns

let filter_options inst fields =
  W.Map (fields @ match (V.get inst).V.view_ent with
    | Some view -> [W.kw "view-id",W.Int view.Wr.vid]
    | None -> [])

(* Shared value phase for new clauses and indexed edits. The picker owns
   one clause and preserves its current operator and selection. *)
let filter_value_phase inst ~anchor ?index (c : V.column) =
  let current = V.current_view inst in
  let filters = (V.get inst).V.filters in
  let ident = c.V.c_id in
  let timestamp = c.V.c_type = "datetime" in
  let initial=Option.map (fun index -> List.nth (V.get inst).V.filters index) index in
  let operator=match initial with Some clause -> clause.V.c_op
    | None -> if timestamp then "after" else "is" in
  let prop_w =
    match c.V.c_prop with
    | Some m -> m
    | None -> W.Map
        [ (W.kw "db/ident", W.Keyword ident)
        ; (W.kw "logseq.property/type", W.Keyword c.V.c_type) ]
  in
  let opts = filter_options inst [W.kw "operator",W.Keyword operator] in
  Views_db.get_view_filter_data ~opts prop_w (fun data ->
    if current () && (V.get inst).V.filters = filters then
      let multiple=match initial with
        | None -> W.get data "value-source"=Some (W.Keyword "property-values")
        | Some _ -> (match W.get data "many?" with Some (W.Bool many) -> many
            | _ -> invalid_arg "view filter data lacks its selection cardinality") in
      let items =
        match W.get data "value-source" with
        | Some (W.Keyword "timestamp") ->
            List.map
              (fun (v, l) -> { P.si_label = l; si_value = v; si_extra = None })
              (I.timestamp_options ())
        | Some (W.Keyword "checkbox") ->
            [ { P.si_label = (I.t "ui/true"); si_value = "true"
              ; si_extra = Some (W.Bool true) }
            ; { P.si_label = (I.t "ui/false"); si_value = "false"
              ; si_extra = Some (W.Bool false) } ]
        | Some (W.Keyword "property-values") ->
            List.mapi
              (fun index it ->
                { P.si_label = (match W.get it "label" with
                    | Some label -> Wr.prop_text label
                    | None -> invalid_arg "view filter value lacks a label")
                ; si_value = string_of_int index
                ; si_extra = Some (match W.get it "value" with Some value -> value
                    | None -> invalid_arg "view filter value lacks a value") })
              (Wr.W.elems
                 (Option.value (W.get data "values") ~default:W.Nil))
        | _ -> invalid_arg "view filter data has an unsupported value source"
      in
      if W.get data "value-source"=Some (W.Keyword "property-values") then begin
        let ref_titles=Hashtbl.copy (V.get inst).V.ref_titles in
        List.iter (fun item -> match item.P.si_extra with
          | Some (W.Uuid uuid) -> Hashtbl.replace ref_titles uuid item.si_label
          | _ -> ()) items;
        V.update inst (fun state -> {state with ref_titles})
      end;
      let value item=Option.value item.P.si_extra ~default:(W.String item.P.si_value) in
      let initial_values=match initial with
        | Some {V.c_val=Some (W.Set values | W.Array values | W.List values);_} -> values
        | _ -> [] in
      let selected_values=List.filter_map (fun item ->
        if List.mem (value item) initial_values then Some item.P.si_value else None) items in
      let unlisted_values=List.filter (fun selected ->
        not (List.exists (fun item -> value item=selected) items)) initial_values in
      let position=ref index in
      let set_clause clause =
        let state=V.get inst in
        let filters=match !position,clause with
          | None,None -> state.V.filters
          | None,Some clause -> position:=Some (List.length state.filters);state.filters @ [clause]
          | Some index,clause ->
              if index>=List.length state.filters then invalid_arg "view filter session lost its clause";
              (match clause with
               | None -> position:=None;List.filteri (fun i _ -> i<>index) state.filters
               | Some clause -> List.mapi (fun i previous -> if i=index then clause else previous) state.filters) in
        if filters<>state.filters then set_filters inst filters state.filters_or in
      let commit value =
        P.close_all ();
        set_clause (Some {V.c_prop=ident;c_op=operator;c_val=Some value})
      in
      let custom_content it =
        if timestamp && it.P.si_value = "custom-date" then
          Some ("ls-view-date-picker", Ui_components.date_picker ~week_starts_on:(Sdk_config.calendar_week_starts_on ()) ~month_label:I18n.calendar_month_label ~day_label:I18n.calendar_day_label ~translate:I18n.t ~on_pick:(fun date ->
               commit (W.Date_ms (Int64.of_float date))))
        else None
      in
      let ops =
        if ident = "block/created-at" || ident = "block/updated-at"
           || (initial<>None && operator<>"is" && operator<>"is-not") then []
        else
          List.map
            (fun (label, op) ->
              Ui_components.button ~text:"" ~variant:`ghost ~size:`sm ~main:`start
                ~label
                ~on_press:(fun _ ->
                  set_clause (Some {V.c_prop=ident;c_op=op;c_val=Some (W.Keyword "empty")}))
                [Ui_components.with_props
                   [Ui_components.Prop.opacity 0.75;Ui_components.Prop.hover_opacity 1.]
                   (text ~value:label ~font_weight:400 [])])
            (if initial<>None then [I.t "view.filter/empty",operator]
             else [I.t "view.filter/is-empty","is";I.t "view.filter/is-not-empty","is-not"])
      in
      P.show_select ~anchor ~align_end:(initial=None) ~items:(P.fixed_items items) ~placeholder:c.V.c_name ~multiple ~selected_values
        ~input_padding_horizontal:(if initial=None then 8 else 12)
        ~footer:ops ~custom_content
        ~on_chosen:(fun item _ selected ->
          if multiple then
            set_clause (match selected with [] when initial=None -> None
              | _ -> Some {V.c_prop=ident;c_op=operator;
                  c_val=Some (W.Set (List.map value selected @ unlisted_values))})
          else commit (value item)) ())

let filter_popup inst anchor =
  let items context =
    Logseq_el.own context
      (Signal.map (fun state ->
        List.map (fun c ->
          { P.si_label = c.V.c_name; si_value = c.V.c_id; si_extra = None })
          (filterable_columns state)) (sig_of inst))
  in
  ignore
    (P.show_select ~anchor ~align_end:true ~toggle:true ~items ~placeholder:(I.t "view.filter/filter")
       ~on_chosen:(fun it _ _ ->
         let s = V.get inst in
         match
           List.find_opt (fun c -> c.V.c_id = it.P.si_value) s.V.columns
         with
         | Some c ->
             (* cljs: value-phase select whenever the column resolves a
                property (built-ins like block/title included) or its type
                is not :string; only unresolved :string columns go
                straight to a text-contains filter *)
             (if c.V.c_prop <> None || c.V.c_many || c.V.c_type <> "string"
              then filter_value_phase inst ~anchor c
              else
                set_filters inst
                  (s.V.filters
                   @ [ { V.c_prop = c.V.c_id; c_op = "text-contains"
                       ; c_val = None } ])
                  s.V.filters_or)
         | None -> ())
       ())

(* ---------- more actions ---------- *)

let column_visibility_items inst =
  let s = V.get inst in
  let hidden = V.effective_hidden s in
  List.filter Views_table.hideable_column s.V.columns
  |> List.map (fun c ->
         P.MCheck
           ( c.V.c_name
           , not (V.Sset.mem c.V.c_id hidden)
           , fun checked ->
               Views_table.set_column_hidden inst c (not checked) ))

let groupable_columns inst =
  let s = V.get inst in
  let cols =
    List.filter
      (fun c ->
        c.V.c_id <> "select" && c.V.c_id <> "id" && c.V.c_id <> "block/title"
        && c.V.c_id <> "block.temp/refs-count"
        && List.mem c.V.c_type
             [ "checkbox"; "class"; "date"; "default"; "node"; "number"
             ; "string"; "url" ]
        && (not c.V.c_many || List.mem c.V.c_type [ "class"; "default"; "node" ]))
      s.V.columns
  in
  if List.exists (fun c -> c.V.c_id = "block/page") cols then cols
  else if List.exists (fun c -> c.V.c_id = "block/page") s.V.columns
       || List.mem inst.V.feature
            [ "query-result"; "linked-references"; "unlinked-references" ]
  then (Views_table.page_column ()) :: cols
  else cols

let gallery_custom_size inst view cancel_persist_ref : t = Lui_elements.scoped (fun ctx ->
  let width, height = Wr.gallery_dimensions view in
  let width = Signal.state ctx.Lui_ui.ui_scheduler width in
  let height = Signal.state ctx.Lui_ui.ui_scheduler height in
  let view_uuid = (V.get inst).V.view_uuid in
  let min_dimension = 100 in
  let max_dimension = 1024 in
  let clamp value = max min_dimension (min max_dimension value) in
  let dimension value = clamp (int_of_float (Float.round value)) in
  let persist () =
    if (V.get inst).V.view_uuid = view_uuid then
      Views_db.set_gallery_dimensions view_uuid
        (Signal.get_state width) (Signal.get_state height)
        (fun () -> refresh inst)
  in
  let pending_persist = ref None in
  let cancel_persist () =
    match !pending_persist with
    | Some timer ->
        Ui_services.timers_clear_timeout timer;
        pending_persist := None
    | None -> ()
  in
  cancel_persist_ref := cancel_persist;
  let schedule_persist () =
    cancel_persist ();
    pending_persist :=
      Some
        (Ui_services.timers_timeout
           (fun () ->
             pending_persist := None;
             persist ())
           300)
  in
  let slider_row label draft =
    column ~gap:8
      [ row ~main:`space_between ~cross:`center ~gap:12
          [ text ~value:(I.t label) []
          ; text ~value:(reactive (fun value -> string_of_int value ^ "px")
              (Signal.value draft)) [] ]
      ; slider ~grow:1. ~height:16 ~label:(I.t label)
          ~min:100. ~max:1024. ~step:1.
          ~value:(reactive float_of_int (Signal.value draft))
          ~on_change:(fun value ->
            Signal.set draft (dimension value);
            schedule_persist ())
          [] ]
  in
  column ~gap:8 ~width:320 ~max_width:320 ~padding_horizontal:16 ~padding_vertical:8
    [ text ~value:(I.t "view.gallery/custom-size") []
    ; column ~gap:16
        [ slider_row "view.gallery/width" width
        ; slider_row "view.gallery/height" height ] ])

let gallery_menu_items inst =
  let s = V.get inst in
  let current = V.current_view inst in
  let request_current request =
    let ticket = Ui_effect.issue request in
    fun () -> current () && Ui_effect.is_current request ticket
  in
  if s.V.display_type <> "gallery" then []
  else
    let cover_columns = List.filter
      (fun c -> List.mem c.V.c_type ["asset"; "url"]) s.V.columns in
    let cover = Wr.gallery_asset_ident ~asset_class:s.V.asset_class
      ~infer:(List.mem inst.V.feature ["class-objects"; "query-result"])
      ~cover_idents:(List.map (fun c -> c.V.c_id) cover_columns) s.V.view_ent in
    let columns = List.filter (fun c -> c.V.c_id <> "select" && c.V.c_id <> "id"
      && Some c.V.c_id <> cover) s.V.columns in
    let display = Wr.gallery_display_idents
      ~column_idents:(List.map (fun c -> c.V.c_id) columns)
      ~asset_ident:cover s.V.view_ent in
    let display_selection = ref display in
    let publish_display selected =
      V.update inst (fun state ->
          if state.V.view_uuid <> s.V.view_uuid then state
          else
            let update view =
              if view.Wr.vu = s.V.view_uuid then
                { view with Wr.vgallery_display = selected }
              else view
            in
            { state with
              V.view_ent = Option.map update state.V.view_ent
            ; V.views = List.map update state.V.views
            })
    in
    let after () = if current () then refresh inst in
    let after_display selected () =
      if current () then begin
        publish_display selected;
        refresh inst
      end
    in
    let size = Option.bind s.V.view_ent (fun view -> view.Wr.vgallery_size) in
    let cancel_custom_size_persist = ref (fun () -> ()) in
    [ P.MSub (I.t "view.gallery/display-properties",
        List.map (fun c -> P.MCheck (c.V.c_name, List.mem c.V.c_id display,
          fun checked ->
            if current () then begin
            let selected = if checked then c.V.c_id :: !display_selection
              else List.filter ((<>) c.V.c_id) !display_selection in
            display_selection := selected;
            let ordered =
              List.filter_map (fun c ->
                if List.mem c.V.c_id selected then Some c.V.c_id else None) columns
            in
            Views_db.set_gallery_display_properties s.V.view_uuid
              ~current:(request_current inst.V.gallery_display_request)
              ordered (after_display ordered) end)) columns) ]
    @ (if cover_columns = [] then [] else
        [ P.MSub (I.t "view.gallery/cover-property",
            List.map (fun c -> P.MCheck (c.V.c_name, cover = Some c.V.c_id,
              fun checked -> if checked && current () then
                Views_db.set_gallery_asset_property s.V.view_uuid c.V.c_id
                  ~current:(request_current inst.V.gallery_asset_request) after)) cover_columns) ])
    @ [ P.MSub (I.t "view.gallery/card-size",
        [ P.MCheckGroup ("gallery-card-size", I.t "view.gallery/default-size", size = None || size = Some "default",
            fun checked -> if checked then begin
              !cancel_custom_size_persist ();
              Views_db.set_gallery_card_size s.V.view_uuid "default" after end)
        ; P.MCheckGroup ("gallery-card-size", I.t "view.gallery/compact-size", size = Some "compact",
            fun checked -> if checked then begin
              !cancel_custom_size_persist ();
              Views_db.set_gallery_card_size s.V.view_uuid "compact" after end)
        ; P.MCustom (I.t "view.gallery/custom-size",
            gallery_custom_size inst s.V.view_ent cancel_custom_size_persist) ]) ]

let rec show_more_menu inst =
  match Ui_services.dom_by_id ("vmore-" ^ string_of_int inst.V.id) with
  | None -> ()
  | Some anchor ->
          let s = V.get inst in
          let gcs = groupable_columns inst in
          let subs =
            List.concat
              [ (if s.V.display_type = "table" then
                   [ P.MSub ((I.t "view.table/columns-visibility"), column_visibility_items inst) ]
                 else [])
              ; (match gcs with
                 | [] -> []
                 | _ ->
                     [ P.MSub
                         ( (I.t "view.table/group-by")
                         , List.map
                             (fun c ->
                               P.MCheck
                                 ( c.V.c_name
                                 , V.effective_group_by s = Some c.V.c_id
                                 , fun checked ->
                                     (V.ops ()).V.o_reconfigure inst
                                       (fun s -> { s with
                                         V.group_by = if checked then Some c.V.c_id else None })
                                       (fun ~current ~previous:_ next after ->
                                         V.persist_group_by ~current ~view_uuid:next.V.view_uuid
                                           next.V.group_by after) ))
                             gcs ) ])
              ; (* cljs group-by-page?: sort-groups shows whenever
                   block/page is a groupable column, regardless of the
                   current group-by *)
                (if List.exists (fun c -> c.V.c_id = "block/page") gcs then
                   [ P.MSub
                       ( (I.t "view.table/sort-groups-by")
                       , [ mk_group_sort inst "block/journal-day"
                             (I.t "view.table/group-journal-date")
                         ; mk_group_sort inst "block/title" (I.t "view.table/group-page-name")
                         ; mk_group_sort inst "block/updated-at"
                             (I.t "view.table/group-page-updated-date")
                         ; mk_group_sort inst "block/created-at"
                             (I.t "view.table/group-page-created-date") ] ) ]
                 else [])
              ; (if V.effective_group_by s <> None then
                   let desc =
                     match s.V.group_desc with
                     | Some d -> d
                     | None -> true
                   in
                   [ P.MSub
                       ( (I.t "view.table/sort-groups-order")
                       , [ P.MCheck
                             ( (I.t "view.table/descending"), desc
                             , fun _ ->
                                 V.persist_group_desc inst true;
                                 refresh inst )
                         ; P.MCheck
                             ( (I.t "view.table/ascending"), not desc
                             , fun _ ->
                                 V.persist_group_desc inst false;
                                 refresh inst ) ] ) ]
                 else [])
              ]
          in
          ignore
            (P.show_menu ~anchor ~align_end:true ~toggle:true
               (gallery_menu_items inst @ subs
                @ [ P.MItem ((I.t "view/export-edn"), fun () -> (V.ops ()).V.o_export inst)
                  ]))

and mk_group_sort inst ident label =
  P.MCheck
    ( label
    , (V.get inst).V.group_sort_by = Some ident
    , fun _ ->
        V.persist_group_sort_by_ident inst ident (fun () -> refresh inst) )

let more_actions_el inst : toolbar_el =
  toolbar_action_button
    ~label:(I.t "ui/show-more")
    ~accessibility_identifier:("vmore-" ^ string_of_int inst.V.id)
    ~on_press:(fun _ -> show_more_menu inst)
    [ icon ~name:(`app "dots") ~point_size:18 [] ]

(* ---------- display type ---------- *)

(* toolbar-legal: one ghost button whose icon follows display_type —
   the old jtrigger/select-item box stack wasn't a control kind *)
let display_type_el inst : toolbar_el =
  let wrap_id = "vtype-" ^ string_of_int inst.V.id in
  toolbar_action_button
    ~accessibility_identifier:wrap_id
    ~label:(I.t "property.built-in/view-type")
    ~on_press:(fun _ ->
      match Ui_services.dom_by_id wrap_id with
      | Some anchor ->
          let set dt =
            (V.ops ()).V.o_reconfigure inst
              (V.configure_display_type inst dt) V.persist_display_type
          in
          ignore
            (P.show_select ~anchor ~surface:`popover ~toggle:true
               ~placeholder:(I.tf "property/set-placeholder" [ I.t "property.built-in/view-type" ])
               ~show_check:true ~selected_values:[(V.get inst).V.display_type]
               ~item_icon:(fun item -> Some (Icons.name_ref (match item.P.si_value with
                 | "list" -> "list" | "gallery" -> "layout-grid" | _ -> "table")))
               ~items:(P.fixed_items (List.map (fun kind ->
                 {P.si_label=I.t ("property.view-type/" ^ kind);
                  si_value=kind;si_extra=None}) ["table";"list";"gallery"]))
               ~on_chosen:(fun item _ _ -> set item.P.si_value) ())
      | None -> ())
    [ icon ~point_size:18
        ~name:(reactive (fun (s : V.vstate) ->
          Icons.name_ref (match s.V.display_type with
            | "list" -> "list" | "gallery" -> "layout-grid" | _ -> "table"))
          (sig_of inst)) [] ]

(* ---------- search ---------- *)

let load_ref_count inst =
  let current = V.current_view inst in
  Option.iter (fun uuid ->
    Views_db.snapshots
      ~on_error:(fun () -> if current () then
        V.update inst (fun s -> {s with V.view_error = Some ""}))
      ~f:(fun snap -> if current () then
        match Views_db.snapshot_value snap (Views_db.key_ref_count uuid) with
        | Some (W.Int n) -> V.update inst (fun s -> {s with V.refs_total = n})
        | _ -> ())
      [Views_db.resource_ref_count uuid]) (V.owner_uuid inst)

(* Search keeps its trigger while expanded. ButtonGroup is admitted by
   Toolbar and preserves the reference's zero-gap search controls. *)
let search_items inst : t list =
  let deb = Ui_services.timers_debounce 300 in
  let input_id = V.search_input_id inst in
  let close_search () = V.clear_search inst ~close:true in
  let open_cond ctx =
    Logseq_el.own ctx
      (Signal.map (fun (s : V.vstate) -> s.V.search_open || String.trim s.V.input <> "") (sig_of inst))
  in
  [ ghost_btn "search" ~title_:(I.t "cmdk.action/search")
      ~on_click:(fun () ->
        if not (V.get inst).V.search_open then
          V.update inst (fun s -> { s with V.search_open = true }))
  ; (Lui_elements.scoped (fun ctx ->
     Ui_services.dom_subscribe_document_event ~scope:ctx.Lui_ui.ui_scope ~capture:true
       "keydown" (fun ev ->
         if ev.Ui_services.key = Some "Escape" && not ev.composing
            && not ev.default_prevented
            && Option.fold ~none:false ~some:(fun target ->
              target.Ui_services.closest ("#" ^ input_id) <> None) ev.target then begin
           ev.prevent_default ();
           ev.stop_immediate ();
           close_search ()
         end);
     (if_ ~test:(open_cond ctx)
       ((* input, not search_field: a native search box paints its own
           clear control — with the manual x ghost_btn below that made
           two *)
        Ui_components.with_props
          [ Ui_components.Prop.font_size "0.875rem"
          ; Ui_components.Prop.focus_shadow "none" ]
          (Ui_components.input ~accessibility_identifier:input_id
             ~placeholder:(I.t "view.filter/type-to-search")
             ~text:(reactive (fun (s : V.vstate) -> s.V.input) (sig_of inst))
             ~width:190 ~height:28 ~border_width:0
             ~on_appear:(fun () ->
               Option.iter (fun el -> el.Ui_services.focus ()) (Ui_services.dom_by_id input_id))
             ~background:"transparent" ~padding_horizontal:12 ~padding_vertical:0
             ~on_input:(fun v ->
               if v = "" then V.clear_search inst ~close:false
               else begin
                 let view_uuid = (V.get inst).V.view_uuid in
                 if inst.V.kind = V.KAllPages then ignore (V.new_fetch inst);
                 V.update inst (fun s -> { (V.change_result_scope inst s) with V.input = v });
                 deb (fun () ->
                     let s = V.get inst in
                     if not (Signal.scope_is_disposed ctx.Lui_ui.ui_scope)
                        && (s.V.search_open || String.trim s.V.input <> "")
                        && s.V.view_uuid = view_uuid
                        && s.V.input = v then begin
                       if inst.V.kind = V.KLinkedRefs && s.V.refs_total = 0 then
                         load_ref_count inst;
                       refresh inst
                     end)
               end)
             [])))))
  ; (Lui_elements.scoped (fun ctx ->
     (if_ ~test:(open_cond ctx)
       (ghost_btn "x" ~title_:(I.t "ui/close") ~on_click:close_search))))
  ]

let search_el inst : t =
  button_group ~style_class:"view-action-search" ~gap:0 ~cross:`center
    ~background:"transparent" ~border_width:0 ~corner_radius:0
    (search_items inst)

let toolbar_search_el inst : toolbar_el =
  toolbar_button_group ~style_class:"view-action-search" ~gap:0 ~cross:`center
    ~background:"transparent" ~border_width:0 ~corner_radius:0
    (search_items inst)

(* ---------- filters row ---------- *)

let filter_value_label inst (f : V.filter_clause) =
  match f.V.c_val with
  | Some (W.Keyword "empty") -> (I.t "view.filter/empty")
  | Some (W.Set [] | W.Array [] | W.List []) -> I.t "view/all"
  | Some v -> (
      match v with
      | W.Date_ms ms ->
          let f = Dates.fields (Int64.to_float ms) in
          Printf.sprintf "%04d-%02d-%02d" f.year f.month f.day
      | W.Map _ -> Option.value (Wr.ref_title v) ~default:""
      | W.Uuid u -> (V.ops ()).V.o_title_of_uuid inst u
      | W.Array xs | W.Set xs | W.List xs ->
          String.concat ", "
            (List.map
               (fun x ->
                 match x with
                 | W.Map _ -> Option.value (Wr.ref_title x) ~default:""
                 | W.Uuid uuid -> (V.ops ()).V.o_title_of_uuid inst uuid
                 | _ -> Wr.prop_text x)
               xs)
      | _ -> Wr.prop_text v)
  | None -> (I.t "view/all")

type filter_editor = Choices | Text | Number | Range

let filter_editor = function
  | "text-contains" | "text-not-contains" -> Text
  | "number-gt" | "number-lt" | "number-gte" | "number-lte" -> Number
  | "between" -> Range
  | _ -> Choices

let input_number draft =
  match float_of_string_opt (String.trim draft) with
  | Some number when Float.is_finite number -> Some number
  | _ -> None

let operand_number = function
  | None | Some W.Nil -> None
  | Some (W.Int number) -> Some (float_of_int number)
  | Some (W.Float number) when Float.is_finite number -> Some number
  | _ -> invalid_arg "Numeric filter operand is not a finite number"

let filter_input inst idx entry editor : t =
 Lui_elements.scoped (fun context ->
  let operand clause slot =
    if editor<>Range then clause.V.c_val
    else match clause.V.c_val with
      | None -> None
      | Some (W.Array values | W.List values | W.Set values) -> List.nth_opt values slot
      | _ -> invalid_arg "Range filter operand is not a collection" in
  let field_text = function None | Some W.Nil -> "" | Some value -> Wr.prop_text value in
  let field slot =
    let _,initial=Signal.get entry in
    let draft=Signal.state context.Lui_ui.ui_scheduler (field_text (operand initial slot)) in
    let placeholder=if editor=Range then Some (I.t (if slot=0 then "view.filter/from" else "view.filter/to")) else None in
    Ui_components.with_props
      [Ui_components.Prop.font_size "14px";Ui_components.Prop.line_height "20px";
       Ui_components.Prop.focus_shadow "none"]
      (Ui_components.input ~key:("filter-input-" ^ string_of_int slot)
        ~accessibility_identifier:(Printf.sprintf "vchip-input-%d-%d-%d" inst.V.id idx slot)
        ?placeholder ~autofocus:(editor=Range && slot=0)
        ~width:96 ~height:24 ~border_width:0 ~padding_vertical:0 ~padding_horizontal:12
        ~text:(reactive (fun (_,clause) draft ->
          let value=operand clause slot in
          let matches=if editor=Text then value=Some (W.String draft)
            else operand_number value=input_number draft in
          if matches then draft else field_text value) entry (Signal.value draft))
        ~on_input:(function
          | text ->
              Signal.set draft text;
              let _,clause=Signal.get entry in
              let value=if editor=Text then Some (W.String text)
                else Option.map (fun number -> W.Float number) (input_number text) in
              let value=if editor<>Range then value
                else
                  let endpoints=List.init 2 (fun index ->
                    if index=slot then Option.value value ~default:W.Nil
                    else Option.value (operand clause index) ~default:W.Nil) in
                  if List.for_all ((=) W.Nil) endpoints then None else Some (W.Array endpoints) in
              let state=V.get inst in
              set_filters inst (List.mapi (fun index previous ->
                if index=idx then {previous with V.c_val=value} else previous) state.V.filters) state.filters_or) []) in
  (if editor=Range then row ~gap:0 ~cross:`center [field 0;field 1] else field 0))

let filter_chip inst (entry : ((string * int) * V.filter_clause) Signal.signal) : t =
 Lui_elements.scoped (fun context ->
  let (_,idx),f=Signal.get entry in
  let normalization=Ui_effect.request () in
  let change_operator property operator =
    let current_view = V.current_view inst in
    if Ui_effect.alive context.Lui_ui.ui_scope then begin
      let _,current=Signal.get entry in
      let ticket=Ui_effect.issue normalization in
      let opts=filter_options inst
        [W.kw "operator",W.Keyword operator;
         W.kw "value",Option.value current.c_val ~default:W.Nil] in
      Views_db.get_view_filter_data ~opts property (fun response ->
        let state=V.get inst in
        if Ui_effect.alive context.Lui_ui.ui_scope
           && current_view ()
           && Ui_effect.is_current normalization ticket
           && (match List.nth_opt state.V.filters idx with
               | Some clause -> clause=current | None -> false) then begin
          let value=match W.get response "value-after-operator-change" with
            | Some W.Nil -> None | Some value -> Some value
            | None -> invalid_arg "Filter operator response lacks its normalized value" in
          set_filters inst (List.mapi (fun index clause ->
            if index=idx then {clause with V.c_op=operator;c_val=value} else clause)
            state.V.filters) state.filters_or
        end)
    end in
  let prop_title (s : V.vstate) =
    match List.find_opt (fun c -> c.V.c_id = f.V.c_prop) s.V.columns with
    | Some c -> c.V.c_name
    | None -> f.V.c_prop
  in
  let op_btn_id =
    "vchip-op-" ^ string_of_int inst.V.id ^ "-" ^ string_of_int idx
  in
  let value_btn_id="vchip-value-" ^ string_of_int inst.V.id ^ "-" ^ string_of_int idx in
  (row ~cross:`center ~style_class:"ls-vf-chip"
      ~border_width:1 ~border_color:"hsl(var(--border))"
      ~corner_radius:4 ~min_width:0
      ~data_attrs:[ ("style", "max-width:100%") ]
    [ (* per-side borders ride the data_attrs style channel *)
      Ui_components.with_props
        [ Ui_components.Prop.font_size "12px";Ui_components.Prop.line_height "16px"
        ; Ui_components.Prop.disabled_opacity 0.5 ]
        (Ui_components.button ~variant:`ghost ~text:(reactive prop_title (sig_of inst)) ~disabled:true ~padding_horizontal:8
           ~height:28 ~min_height:28 ~padding_vertical:4 ~corner_radius:0
           ~data_attrs:
             [ ("style", "border-right:1px solid hsl(var(--border))") ]
           [])
    ; Ui_components.with_props
        [ Ui_components.Prop.font_size "12px";Ui_components.Prop.line_height "16px" ]
        (Ui_components.button ~variant:`ghost ~padding_horizontal:8
           ~height:28 ~min_height:28 ~padding_vertical:4 ~corner_radius:0
           ~data_attrs:
             [ ("style", "border-right:1px solid hsl(var(--border))") ]
           ~accessibility_identifier:op_btn_id
           ~text:(reactive (fun (_,clause) -> I.operator_text clause.V.c_op) entry)
           ~on_press:(fun _ ->
            match Ui_services.dom_by_id op_btn_id with
            | None -> ()
            | Some anchor ->
                let prop =
                  match
                    List.find_opt (fun c -> c.V.c_id = f.V.c_prop) (V.get inst).V.columns
                  with
                  | Some { V.c_prop = Some m; _ } -> m
                  | _ -> W.Map [ (W.kw "db/ident", W.Keyword f.V.c_prop) ]
                in
                let current_view = V.current_view inst in
                Views_db.get_view_filter_data ~opts:(filter_options inst []) prop (fun data ->
                    if Ui_effect.alive context.Lui_ui.ui_scope && current_view () then begin
                    let ops =
                      Wr.W.elems
                        (Option.value (W.get data "operators") ~default:W.Nil)
                      |> List.filter_map W.as_keyword
                    in
                    ignore
                      (P.show_menu ~anchor
                         (List.map
                            (fun op ->
                              P.MItem
                                ( I.operator_text op
                                , fun () -> change_operator prop op ))
                            ops))
                    end))
        [])
    ; reactive ~equal:(fun (_,a) (_,b) -> filter_editor a.V.c_op=filter_editor b.V.c_op)
      (fun (_,clause) -> match filter_editor clause.V.c_op with
      | Text | Number | Range as editor -> filter_input inst idx entry editor
      | Choices -> Ui_components.with_props
        [ Ui_components.Prop.font_size "12px";Ui_components.Prop.line_height "16px" ]
      (Ui_parts.string_prop Lui_protocol.AccessibilityLabel
        ~value:(reactive (fun (_,clause) _ -> filter_value_label inst clause) entry (sig_of inst))
      (Ui_components.button ~text:"" ~variant:`ghost ~min_width:0 ~padding_horizontal:8
        ~height:28 ~min_height:28 ~padding_vertical:4 ~corner_radius:0
        ~accessibility_identifier:value_btn_id
        ~on_press:(fun _ ->
          match Ui_services.dom_by_id value_btn_id with
          | None -> ()
          | Some anchor ->
              let column=match List.find_opt (fun column -> column.V.c_id=f.c_prop) (V.get inst).V.columns with
                | Some column -> column
                | None -> Option.get (Views_table.column_of_ident (V.get inst) f.c_prop) in
              filter_value_phase inst ~anchor ~index:idx column)
        ~data_attrs:
          [ ( "style"
            , "max-width:100%;border-right:1px solid hsl(var(--border))" ) ]
        [ text ~value:(reactive (fun (_,clause) _ -> filter_value_label inst clause) entry (sig_of inst))
            ~min_width:0 ~white_space:`nowrap ~text_overflow:`ellipsis [] ]))) entry
    ; Ui_components.icon_button ~variant:`ghost ~size:`icon ~icon:(`app "x") ~label:(I.t "ui/delete")
        ~padding_horizontal:4 ~padding_vertical:4 ~height:28 ~min_height:28 ~width:26 ~min_width:26 ~corner_radius:0
        ~foreground:"hsl(var(--muted-foreground))"
        ~on_press:(fun _ ->
          V.update inst (fun s ->
              { s with
                V.filters =
                  List.filteri (fun i _ -> i <> idx) s.V.filters
              });
          V.persist_filters inst;
          refresh inst)
        [] ]))

let filters_row ?(margin_bottom=0) inst : t =
 Lui_elements.custom (fun ctx parent ->
  let logic_open = Signal.state ctx.Lui_ui.ui_scheduler false in
  let close_logic () = Runtime.signal_set logic_open false in
  let choose_logic any =
    close_logic ();
    V.update inst (fun s -> { s with V.filters_or = any });
    V.persist_filters inst;
    refresh inst
  in
  if Ui_services.env_publishing () then Lui_elements.mount ctx ?parent Logseq_el.nothing else
  Lui_elements.mount ctx ?parent (if_ ~test:(reactive (fun state -> state.V.filters<>[]) (sig_of inst))
         (row ~style_class:"filters-row" ~cross:`center
             ~main:`space_between ~gap:16 ~padding_vertical:8 ~min_width:0 ~margin_bottom
             ~flex_wrap:`wrap
             ~data_attrs:[ ("style", "max-width:100%") ]
           [ row ~cross:`center ~gap:8 ~min_width:0 ~flex_wrap:`wrap
               ~data_attrs:[ ("style", "max-width:100%") ]
               [keyed ~source:(reactive (fun state -> List.mapi (fun index clause -> (state.V.view_uuid,index),clause) state.V.filters) (sig_of inst))
                  ~key:(fun (index,clause) -> index,clause.V.c_prop) ~cmp:Stdlib.compare
                  ~mount:(filter_chip inst)]
           ; if_ ~test:(reactive (fun state -> List.length state.V.filters>1) (sig_of inst))
                (* ls-vf-logic keeps its class for the .75->1 opacity
                   hooks; the box chrome migrated to props *)
                (box ~style_class:"ls-select-wrap"
                  [ Ui_components.with_props
                      [ Ui_components.Prop.font_size "0.875rem" ]
                      (select ~style_class:"ls-vf-logic"
                         ~height:24 ~padding_horizontal:8
                         ~background:"transparent" ~border_width:1
                         ~border_color:"hsl(var(--border))"
                         ~text:(reactive (fun state -> if state.V.filters_or then I.t "view.filter/match-any-filter" else I.t "view.filter/match-all-filters") (sig_of inst))
                         ~on_press:(fun _ ->
                           Runtime.signal_set logic_open
                             (not (Runtime.signal_get logic_open)))
                         [])
                  ; if_ ~test:(Signal.value logic_open)
                      (Ui_components.menu_card ~key:"vf-logic-options"
                         ~cls:"ls-vf-logic-options" ~anchor:`below
                         ~anchor_alignment:`start
                         ~on_dismiss:(fun _ -> close_logic ())
                         ([ Ui_components.dropdown_menu_item
                             ~text:(I.t "view.filter/match-all-filters")
                             ~selected:(reactive (fun state -> not state.V.filters_or) (sig_of inst))
                             ~selection_placement:`leading
                             ~padding_horizontal:8 ~padding_vertical:6
                             ~min_height:32
                             ~on_press:(fun _ -> choose_logic false)
                             []
                         ; Ui_components.dropdown_menu_item
                             ~text:(I.t "view.filter/match-any-filter")
                             ~selected:(reactive (fun state -> state.V.filters_or) (sig_of inst))
                             ~selection_placement:`leading
                             ~padding_horizontal:8 ~padding_vertical:6
                             ~min_height:32
                             ~on_press:(fun _ -> choose_logic true)
                             [] ]))
                  ])
           ])))

(* ---------- linked-references include/exclude (cljs
   reference_filters.cljs filter-dialog) ---------- *)

(* filter-cog color: success includes only, error excludes only,
   warning both (cljs :reference/page-filter icon classes) *)
(* ---------- linked-references filters (include/exclude pages) ---------- *)

(* refetches the owner page's includes/excludes + the unfiltered
   [:block-ref-count] total — the filter-cog icon state and the
   items-count/total suffix in the tab both read these *)
(* [~count] refetches [:block-ref-count]. That walk visits every
   referring datom (~1s on a hub page), so the first view load must
   not request it: it used to sit ahead of view-data on the
   single-threaded worker and the reference rows waited on it.
   Filter edits opt in. The page-side extras kick requests the count
   after the first get-blocks has returned. *)
let load_ref_filters ?(on_done = fun () -> ()) ?(count = false) inst =
  let current = V.current_view inst in
  let on_error () =
    if current () then
      V.update inst (fun s -> { s with V.loading = false; view_error = Some "" })
  in
  match V.owner_uuid inst with
  | Some uuid ->
      Views_db.pull_ref_filters ~on_error uuid (fun (inc, exc) ->
        if current () then begin
          V.update inst (fun s ->
              { s with V.ref_includes = inc; ref_excludes = exc });
          on_done () end);
      if count then load_ref_count inst
  | None -> ()

(* page-handler/db-based-save-filter! — click toggles include,
   shift-click toggles exclude; clicking an active filter removes it *)
let save_ref_filter inst ~title ~incl ~add =
  let current = V.current_view inst in
  match V.owner_uuid inst with
  | None -> ()
  | Some uuid ->
      let lc = String.lowercase_ascii (Str_util.trim title) in
      V.resolve_name_id lc (fun eid ->
        if current () then
          match eid with
          | Some eid ->
              Views_db.save_ref_filter ~current uuid
                ~prop:
                  (if incl then Views_db.includes_prop
                   else Views_db.excludes_prop)
                ~ref_eid:eid ~add (fun () ->
                  if current () then begin
                  load_ref_filters ~count:true inst;
                  refresh inst end)
          | None -> ())

let reference_filter_options ~query ~selected counts =
  let refs = if query = "" then counts
    else Fuzzy.fuzzy_search ~extract:fst ~limit:100 counts query
      |> List.stable_sort (fun (_, a) (_, b) -> compare b a) in
  List.filter (fun (title, _) ->
    not (List.mem (String.lowercase_ascii (Str_util.trim title)) selected)) refs

let ref_filter_dialog ~owner_scope inst anchor =
  let input_id = "vrfsearch-" ^ string_of_int inst.V.id in
  let lc s = String.lowercase_ascii (Str_util.trim s) in
  P.show_custom ~anchor ~align_end:true ~owner_scope
    ~cls:"ui__dropdown-menu-content"
    (Lui_elements.scoped (fun context ->
      let sched = context.Lui_ui.ui_scheduler in
      let draft = Signal.state sched "" in
      let query = Signal.state sched "" in
      let deb = Ui_services.timers_debounce 200 in
      let scope = context.Lui_ui.ui_scope in
      let repo = Runtime.repo () and route = Runtime.route () in
      let view_uuid = (V.get inst).V.view_uuid in
      let selection = V.get inst in
      let current () =
        Ui_effect.alive scope && Ui_effect.alive owner_scope
        && Runtime.repo () = repo && Runtime.route () = route
        && (V.get inst).V.view_uuid = view_uuid
      in
      let counts = Signal.state sched Ui_effect.Loading in
      let set_counts value =
        Signal.set counts value;
        Ui_services.request_flush ()
      in
      let key = Views_db.key_ref_pages_count
        (match V.owner_uuid inst with
         | Some uuid -> uuid
         | None -> invalid_arg "Linked-reference filter owner must be a UUID")
      in
      let load_counts () =
        if current () then begin
          let fail () =
            if current () then
              set_counts
                (Ui_effect.Failed (Failure "Linked-reference page counts failed"))
          in
          Views_db.snapshots ~on_error:fail
            ~f:(fun snap ->
              if current () then
                let value = match Views_db.snapshot_value snap key with
                  | Some value -> value
                  | None -> invalid_arg "Missing linked-reference page count resource"
                in
                set_counts
                  (Ui_effect.Ready (Views_wire.decode_ref_counts_resource value)))
            [ key ]
        end
      in
      ignore (Ui_effect.timeout ~scope 0 load_counts);
      let ref_button title count_opt =
        Ui_components.with_props
          [ Ui_components.Prop.font_size "0.75rem"; Ui_components.Prop.line_height "16px"
          ; Ui_components.Prop.font_weight 500 ]
          ((* ls-ref-btn keeps its class as the imperative hook *)
           Ui_components.with_props
             [ ( Ui_components.Prop.hover_border
                   "var(--ls-secondary-text-color, \
                    hsl(var(--muted-foreground)))" ) ]
             (Ui_components.button ~text:"" ~variant:`ghost ~label:title ~border_width:1 ~corner_radius:6
                ~height:24 ~min_height:24
                ~padding_vertical:0 ~padding_horizontal:12
                ~background:"var(--ls-primary-background-color)" ~style_class:"ls-ref-btn"
                ~foreground:"inherit"
                ~border_color:"var(--ls-border-color, hsl(var(--border)))"
             ~on_press_detail:(fun ev ->
               (* cljs ref-button: add? = ref in neither filter; include?
                  = new click -> not shift, existing -> its current
                  column so delete-property-value targets the right
                  property *)
               match ev with
               | d when current () ->
                 let s = selection in
                 let lcr = lc title in
                 let included =
                   List.exists (fun (n, _) -> n = lcr) s.V.ref_includes
                 in
                 let excluded =
                   List.exists (fun (n, _) -> n = lcr) s.V.ref_excludes
                 in
                 let not_in_filters = (not included) && not excluded in
                 save_ref_filter inst ~title
                   ~incl:
                     (if not_in_filters then
                        not (d.Lui_protocol.modifiers land 2 <> 0)
                      else included)
                   ~add:not_in_filters
               | _ -> ())
             ([ text ~value:title [] ]
              @
              match count_opt with
              | Some n ->
                [ text ~as_:`Sup ~value:(" " ^ string_of_int n) [] ]
              | None -> [])))
      in
      let chip_row label xs =
        row ~cross:`center ~flex_wrap:`wrap
          (text ~value:label ~font_weight:500 ~padding_vertical:4
             ~data_attrs:[ ("style", "margin-right:0.25rem") ] []
           :: List.map (fun (_, title) -> ref_button title None) xs)
      in
      let chip_rows =
            if selection.V.ref_includes = [] && selection.V.ref_excludes = [] then D.nothing
            else
            column ~style_class:"cp__filters" ~margin_bottom:16 ~margin_left:8
              ((if selection.V.ref_includes <> [] then
                  [ chip_row (I.t "reference.filter/includes")
                      selection.V.ref_includes ]
                else [])
               @
               if selection.V.ref_excludes <> [] then
                 [ chip_row (I.t "reference.filter/excludes")
                     selection.V.ref_excludes ]
                 else [])
      in
      let ref_rows =
        reactive
          (fun q loaded ->
            match loaded with
            | Ui_effect.Loading -> D.nothing
            | Ui_effect.Failed _ ->
                text ~value:(I.t "view/error") ~padding:8 []
            | Ui_effect.Ready counts ->
            let refs =
              reference_filter_options ~query:q
                ~selected:(List.map fst (selection.V.ref_includes @ selection.V.ref_excludes)) counts
            in
            if refs = [] then D.nothing
            else
              row ~cross:`center ~gap:8 ~width:500 ~max_width:500
                ~data_attrs:[ ("style", "flex-wrap:wrap") ]
                (List.map (fun (t, n) -> ref_button t (Some n)) refs))
          (Signal.value query) (Signal.value counts)
      in
      (column ~style_class:"ls-filters filters" ~padding:16
         ~width:632 ~min_width:632 ~max_width:632
         [ row ~cross:`start ~gap:16
             ~data_attrs:[ ("style", "padding-bottom:0.5rem") ]
             [ row ~cross:`center ~main:`center
                 ~width:40 ~height:40 ~min_width:40 ~corner_radius:9999
                 ~background:
                   "var(--ls-tertiary-background-color, \
                    rgba(0, 0, 0, 0.06))"
                 ~foreground:
                   "var(--ls-secondary-text-color, \
                    hsl(var(--muted-foreground)))"
                 [ icon ~name:(Icons.name_ref "filter") ~point_size:20
                     ~style_class:"ls-icon-filter" [] ]
             ; column
                 [ heading ~level:`h3 ~font_size:"1.125rem"
                     ~line_height:"1.5rem" ~font_weight:500
                     ~value:(I.t "reference.filter/title") []
                 ; text ~font_size:"0.75rem" ~line_height:"1.5rem"
                     ~value:(I.t "reference.filter/directions") [] ]
             ]
         ; chip_rows
         ; Ui_components.with_props [ Ui_components.Prop.padding_left 8 ] @@
           row ~cross:`center ~gap:0 ~corner_radius:4 ~padding_vertical:0
             ~background:"var(--ls-primary-background-color)"
             ~style_class:"cp__filters-input-panel"
             [ icon ~name:(Icons.name_ref "search")
                 ~style_class:"ls-icon-search" []
             ; Ui_components.with_props
                 [ Ui_components.Prop.font_size "1rem"
                 ; Ui_components.Prop.focus_shadow
                     "0 0 0 1px oklch(0.546 0.245 262.881)" ]
               (Ui_components.input ~style_class:"cp__filters-input"
                    ~padding:8 ~height:42 ~min_height:42
                    ~grow:1. ~background:"transparent" ~border_width:1
                    ~border_color:"var(--ls-border-color, hsl(var(--border)))"
                    ~corner_radius:0
                    ~text:(reactive Fun.id (Signal.value draft))
                    ~kind:`text ~accessibility_identifier:input_id
                    ~placeholder:(I.t "reference.filter/search-placeholder")
                    ~autofocus:true
                    ~on_input:(function
                      | v when current () ->
                          Signal.set draft v;
                          deb (fun () ->
                            if current () then begin
                              Signal.set query v;
                              Ui_services.request_flush ()
                            end)
                      | _ -> ())
                    []) ]
         ; (* ls-filters-refs keeps its class — the :empty rule is a
              leftover hook *)
           box ~style_class:"ls-filters-refs" ~margin_top:16 [ ref_rows ] ])))

let refs_filter_btn inst : t =
 Lui_elements.scoped (fun ctx ->
  (* the instance signals live on this mount's scheduler, but the global
     model signal belongs to whichever application mounted last — a view
     head attached after another surface took over (deferred attachments
     straddling surfaces in tests, hot reload) would map across owners.
     Mirror theme_dark into this scheduler and combine locally instead. *)
  let dark =
    Signal.state ctx.Lui_ui.ui_scheduler (Runtime.model ()).Model.theme_dark
  in
  ignore
    (Signal.own ctx.Lui_ui.ui_scope
       (Signal.subscribe ~emit_initial:false (Runtime.model_signal ())
          (fun (model : Model.t) -> Signal.set dark model.Model.theme_dark)));
  (Ui_parts.string_prop L.ForegroundValue
    ~value:(reactive (fun (s : V.vstate) theme_dark ->
      match s.V.ref_includes <> [], s.V.ref_excludes <> [] with
      | true, true ->
          if theme_dark then "var(--rx-yellow-10)"
          else "var(--rx-yellow-09)"
      | true, false -> "var(--rx-green-09)"
      | false, true -> "var(--rx-red-09)"
      | false, false -> "hsl(var(--muted-foreground))")
      (sig_of inst) (Signal.value dark))
    (action_button ~label:(I.t "reference/page-filter")
       ~accessibility_identifier:("vrefcog-" ^ string_of_int inst.V.id)
       ~on_press:(fun _ ->
         match
           Ui_services.dom_by_id ("vrefcog-" ^ string_of_int inst.V.id)
         with
         | Some a -> ref_filter_dialog ~owner_scope:ctx.Lui_ui.ui_scope inst a
         | None -> ())
       [ icon ~name:(Icons.name_ref "filter-cog") ~point_size:18 [] ])))

(* ---------- head ---------- *)

(* cljs view-head fades actions/tabs to opacity-75, lit on hover —
   restored via the G7 pattern (Signal.state + ~opacity on pointer
   enter/leave, also the only hover channel on the native backends);
   refs sections hide actions entirely until the head is hovered or a
   popup is open (opacity-0, was .ls-refs) *)
let render_head inst : t =
 Lui_elements.custom (fun ctx parent ->
  if Ui_services.env_publishing () then
    Lui_elements.mount ctx ?parent (Ui_components.with_props [ Ui_components.Prop.overflow `hidden ]
      (row ~style_class:"ls-view-head" ~gap:8 ~cross:`center
         ~main:`space_between ~height:28 ~min_width:0 ~grow:1.
      [ keyed ~source:(reactive (fun (s : V.vstate) -> s.V.views) (sig_of inst))
          ~key:(fun (v : Wr.view_ent) -> v.Wr.vu) ~cmp:String.compare
          ~mount:(fun vs ->
            Ui_components.button ~variant:`ghost
              ~text:(reactive (fun (v : Wr.view_ent) -> V.display_title v) vs)
              ~on_press:(fun _ -> (V.ops ()).V.o_select_view inst (Signal.get vs)) [])
      ; text ~value:(reactive (fun s -> I.live_query (count_of s)) (sig_of inst)) []
      ; search_el inst ]))
  else
  let sched = ctx.Lui_ui.ui_scheduler in
  let is_refs =
    match inst.V.kind with
    | V.KLinkedRefs | V.KUnlinkedRefs -> true
    | _ -> false
  in
  let has_add_object =
    match inst.V.kind with
    | V.KTagPage _ | V.KPropertyPage _ -> (
        match !Runtime.current_page with
        | Some p -> p.Model.page_add_object
        | None -> false)
    | _ -> false
  in
  let popup_open = Logseq_el.own ctx (P.open_for_anchors sched
    (List.map (fun prefix -> prefix ^ "-" ^ string_of_int inst.V.id)
      ["vsort"; "vfilter"; "vtype"; "vmore"; "vrefcog"])) in
  (* Views_popup's cells are memoized per scheduler, so popup_open and
     every input derived in this head live on this ctx's scheduler *)
  let hover = Signal.state (Signal.signal_owner popup_open) false in
  (* lit = head hovered || a popup is open; the same opacity derivation
     drives .view-actions and .ls-add-view *)
  let op =
    Logseq_el.own ctx
      (Signal.map2
         (fun h open_ ->
           let lit = h || open_ in
           if is_refs then if lit then 1. else 0.
           else if lit then 1.
           else 0.75)
         (Signal.value (hover)) popup_open)
  in
  Lui_elements.mount ctx ?parent (Ui_components.with_props [ Ui_components.Prop.overflow `hidden ]
    (row
    ~on_pointer_enter:(fun _ -> Signal.set hover true; Runtime.flush ())
    ~on_pointer_leave:(fun _ ->
      Signal.set hover false;
      Runtime.flush ())
    ~style_class:
      "ls-view-head"
    ~cross:`center ~main:`space_between ~gap:4
    ~height:(match inst.V.kind with V.KQuery _ -> 24 | _ -> 28)
    ~min_width:0 ~grow:1.
    [ row ~style_class:"ls-view-head-left" ~cross:`center ~gap:8
        [ (match inst.V.kind with
           | V.KQuery _ ->
               text ~font_size:"0.875rem" ~font_weight:500
                 ~data_attrs:[ ("style", "opacity:0.5") ]
                 ~value_signal:
                   (Logseq_el.own ctx
                      (Signal.map
                         (fun (s : V.vstate) -> I.live_query (count_of s))
                         (sig_of inst)))
                 []
           | _ -> tabs_el inst ~op)
        ; (if inst.V.kind = V.KAllPages then
             Ui_components.button ~key:"open-library" ~variant:`ghost ~size:`sm
               ~accessibility_identifier:"all-pages-library" ~icon:(`app "book-2")
               ~text:(I.t "library/title") ~height:28 ~padding_horizontal:6
               ~on_press:(fun _ -> Sidebar_state.push_page_route "Library") []
           else Logseq_el.nothing) ]
    ; row ~gap:4 ~cross:`center
      [ (match inst.V.kind with
         | V.KLinkedRefs -> Ui_parts.float_prop L.Opacity
             ~value:(reactive (fun (s : V.vstate) opacity ->
               if s.V.ref_includes <> [] || s.V.ref_excludes <> [] then 1.
               else opacity) (sig_of inst) op) (refs_filter_btn inst)
         | _ -> D.nothing)
      ; Ui_components.with_props
        [ Ui_components.Prop.transition "opacity 300ms ease-in" ]
        (Ui_components.flat_toolbar ~key:"actions" ~cls:"view-actions"
           ~label:"View actions" ~opacity_signal:op
         ([ (* cljs (seq sorting): the button reacts to the applied
                view entity — mount-time sorting is [] until load_views
                lands *)
             if_toolbar
               ~test:
                 (Logseq_el.own ctx
                    (Signal.map
                       (fun (s : V.vstate) -> s.V.sorting <> [])
                       (sig_of inst)))
               (toolbar_action_button ~label:(I.t "view.table/sort-groups-by")
                  ~accessibility_identifier:
                    ("vsort-" ^ string_of_int inst.V.id)
                  ~on_press:(fun _ ->
                    match
                      Ui_services.dom_by_id
                        ("vsort-" ^ string_of_int inst.V.id)
                    with
                    | Some a -> sorting_popup inst a
                    | None -> ())
                  [ icon ~name:(Icons.name_ref "arrows-up-down") ~point_size:18 [] ])
           ; toolbar_action_button ~label:(I.t "view.filter/filter")
               ~accessibility_identifier:
                 ("vfilter-" ^ string_of_int inst.V.id)
               ~on_press:(fun _ ->
                 match
                   Ui_services.dom_by_id
                     ("vfilter-" ^ string_of_int inst.V.id)
                 with
                 | Some a -> filter_popup inst a
                 | None -> ())
               [ icon ~name:(Icons.name_ref "filter") ~point_size:18 [] ]
           ]
         @ [ toolbar_search_el inst ]
         @ (* master view-head mounts the view-action-type control
              unconditionally, references included *)
           [ display_type_el inst ]
         @ [ more_actions_el inst ]
         @ (if has_add_object then
              [ toolbar_ghost_btn "plus" ~title_:(I.t "node/new")
                  ~on_click:(fun () -> (V.ops ()).V.o_add_object inst) ]
            else []))) ] ])))

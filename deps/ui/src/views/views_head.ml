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

module Asset_orphans = struct
(* Orphan asset cleanup: compare files in the asset directory with active
   Asset blocks, then let the user review and delete unreferenced files. *)

open Promise_ext
module W = Wire
module I = I18n

open Lui_elements

module Sset = Set.Make (String)

type orphan = {
  path : string;
  filename : string;
  stem : string;
  ext : string;
  ctime_ms : float option;
}

type sort_column = Uuid | Type | Time

let repo = Runtime.repo

let basename path =
  match String.rindex_opt path '/' with
  | Some index -> String.sub path (index + 1) (String.length path - index - 1)
  | None -> path

let stem_of filename =
  match String.rindex_opt filename '.' with
  | Some 0 | None -> filename
  | Some index -> String.sub filename 0 index

let ext_of filename =
  match String.rindex_opt filename '.' with
  | Some index when index > 0 && index + 1 < String.length filename ->
      String.lowercase_ascii
        (String.sub filename (index + 1) (String.length filename - index - 1))
  | _ -> ""

let value_text = function
  | W.String value | W.Keyword value -> Some value
  | _ -> None

let active_asset_filenames () =
  let query =
    "[:find [(pull ?b [:block/uuid :logseq.property.asset/type :logseq.property.asset/external-url]) ...] :where "
    ^ "[?b :block/tags ?t] [?t :db/ident :logseq.class/Asset] "
    ^ "(not [?b :logseq.property/deleted-at])]"
  in
  let* rows = Runtime.invoke2 "thread-api/q" (W.String (repo ())) (W.Array [W.String query]) in
  Js.Promise.resolve
    (List.filter_map
       (fun row ->
          let external_url =
            Option.value ~default:"" (W.map_get_string row "logseq.property.asset/external-url")
          in
          let ext =
            match Option.bind (W.get row "logseq.property.asset/type") value_text with
            | Some ext -> String.lowercase_ascii ext
            | None -> ""
          in
          match W.map_get_uuid row "block/uuid" with
          | Some uuid when String.trim external_url = "" && ext <> "" ->
              Some (uuid ^ "." ^ ext)
          | _ -> None)
       (W.elems rows))

let scan_orphans () =
  let* referenced = active_asset_filenames () in
  let referenced = Sset.of_list referenced in
  let* files = Asset_store.list_asset_files ~repo:(repo ()) in
  Js.Promise.resolve
    (Array.to_list files
    |> List.filter_map (fun entry ->
         let filename = basename entry.Asset_store.af_name in
         let ext = ext_of filename in
         if ext = "" || String.contains entry.Asset_store.af_name '/'
            || Sset.mem filename referenced then None
         else
           Some
             { path = entry.Asset_store.af_name
             ; filename
             ; stem = stem_of filename
             ; ext
             ; ctime_ms = entry.Asset_store.af_ctime_ms
             }))

let time_label = function
  | None -> ""
  | Some ms ->
      let fields = Dates.fields ms in
      Printf.sprintf "%04d-%02d-%02d %02d:%02d" fields.year fields.month fields.day
        fields.hours fields.minutes

let compare_orphans column left right =
  match column with
  | Uuid -> String.compare left.stem right.stem
  | Type -> String.compare left.ext right.ext
  | Time ->
      compare
        (Option.value ~default:0. left.ctime_ms)
        (Option.value ~default:0. right.ctime_ms)

let sort_orphans (column, ascending) orphans =
  let sorted = List.sort (compare_orphans column) orphans in
  if ascending then sorted else List.rev sorted

let can_open_file () =
  match !Editor_cmds.installed with
  | Some host -> (
      match host.Editor_cmds.show_file_in_folder with
      | Editor_cmds.Supported _ -> true
      | Editor_cmds.Unavailable -> false)
  | None -> false

let open_file orphan =
  ignore
    (Editor_cmds.run ~scope:"asset-orphans" ~command:"show-file-in-folder"
       ~block:(Some orphan.stem) ~value:None ~occurrence_id:None
       ~occurrence_type:None)

let orphan_table orphans selected_ref : t =
  Lui_elements.scoped (fun ctx ->
    let all = List.map (fun orphan -> orphan.path) orphans in
    let selection = Signal.state ctx.Lui_ui.ui_scheduler (Sset.of_list all) in
    let sorting = Signal.state ctx.Lui_ui.ui_scheduler (Time, false) in
    let write_selection next =
      Signal.set selection next;
      selected_ref := next
    in
    let toggle path () =
      let current = Signal.get_state selection in
      write_selection
        (if Sset.mem path current then Sset.remove path current else Sset.add path current)
    in
    let toggle_all () =
      let current = Signal.get_state selection in
      write_selection (if Sset.cardinal current = List.length orphans then Sset.empty else Sset.of_list all)
    in
    let invert () =
      let current = Signal.get_state selection in
      write_selection
        (List.fold_left
           (fun next path ->
              if Sset.mem path next then Sset.remove path next else Sset.add path next)
           current all)
    in
    let sort_button column label width =
      Ui_components.button ~variant:`ghost ~size:`sm ~height:24 ~padding:0 ~width
        ~text:(reactive
           (fun (current_column, current_ascending) ->
              let active = current_column = column in
              let arrow = if not active then "" else if current_ascending then {js| ↑|js} else {js| ↓|js} in
              label ^ arrow)
           (Signal.value sorting))
        ~main:`start
        ~foreground:Ui_theme.Semantic.text_secondary
        ~on_press:(fun _ ->
          let current_column, current_ascending = Signal.get_state sorting in
          Signal.set sorting
            (if current_column = column then (column, not current_ascending) else (column, true)))
        []
    in
    let header =
      row ~key:"ao-head" ~height:30 ~cross:`center ~gap:0 ~min_width:440
        ~border_width:1 ~border_color:Ui_theme.Semantic.border_default
        [ box ~key:"ao-head-check" ~width:28 ~height:30 ~main:`center ~cross:`center
            [ Ui_components.checkbox ~key:"ao-select-all"
                ~label:(I.t "view.table/select-all")
                ~data_attrs:[ "aria-label", I.t "view.table/select-all" ]
                ~checked:(reactive (fun selected -> Sset.cardinal selected = List.length orphans)
                   (Signal.value selection))
                ~on_toggle:(fun _ -> toggle_all ()) [] ]
        ; sort_button Uuid (I.t "asset.orphan/uuid") 210
        ; sort_button Type (I.t "asset.orphan/type") 70
        ; sort_button Time (I.t "asset.orphan/time") 130 ]
    in
    let orphan_row orphan =
      row ~key:("ao-row-" ^ orphan.path) ~height:32 ~cross:`center ~min_width:440
        ~border_width:1 ~border_color:Ui_theme.Semantic.border_default
        [ box ~key:("ao-check-box-" ^ orphan.path) ~width:28 ~height:32 ~main:`center ~cross:`center
            [ Ui_components.checkbox ~key:("ao-check-" ^ orphan.path)
                ~label:orphan.path
                ~data_attrs:[ "aria-label", orphan.path ]
                ~checked:(reactive (fun selected -> Sset.mem orphan.path selected)
                   (Signal.value selection))
                ~on_toggle:(fun _ -> toggle orphan.path ()) [] ]
        ; (if can_open_file () then
             Ui_components.button ~key:("ao-open-" ^ orphan.path) ~variant:`ghost ~size:`sm
               ~height:24 ~padding:0 ~width:210 ~text:orphan.stem ~main:`start
               ~foreground:Ui_theme.Semantic.text_link
               ~on_press:(fun _ -> open_file orphan) []
           else
             box ~key:("ao-uuid-box-" ^ orphan.path) ~width:210 ~height:32 ~cross:`center
               [ text ~key:("ao-uuid-" ^ orphan.path) ~value:orphan.stem ~white_space:`nowrap
                   ~overflow:`hidden ~text_overflow:`ellipsis
                   ~foreground:Ui_theme.Semantic.text_secondary [] ])
        ; box ~key:("ao-type-box-" ^ orphan.path) ~width:70 ~height:32 ~cross:`center
            [ text ~key:("ao-type-" ^ orphan.path) ~value:orphan.ext ~white_space:`nowrap
                ~foreground:Ui_theme.Semantic.text_secondary [] ]
        ; box ~key:("ao-time-box-" ^ orphan.path) ~width:130 ~height:32 ~cross:`center
            [ text ~key:("ao-time-" ^ orphan.path) ~value:(time_label orphan.ctime_ms)
                ~white_space:`nowrap ~foreground:Ui_theme.Semantic.text_secondary [] ] ]
    in
    let table =
      reactive
        (fun sorting_value _ ->
           column ~key:"ao-rows" ~cross:`stretch
             (List.map orphan_row (sort_orphans sorting_value orphans)))
        (Signal.value sorting) (Signal.value selection)
    in
    column ~key:"asset-orphans" ~gap:8 ~min_width:0 ~cross:`stretch
      [ row ~key:"ao-controls" ~cross:`center ~gap:8
          [ Ui_components.button ~key:"ao-invert" ~variant:`outline ~size:`sm
              ~text:(I.t "asset.orphan/invert-selection")
              ~on_press:(fun _ -> invert ()) []
          ; spacer ~key:"ao-controls-space" ~grow:1. []
          ; text ~key:"ao-count"
              ~value:(reactive (fun selected -> I.selected_count (Sset.cardinal selected))
                (Signal.value selection))
              ~foreground:Ui_theme.Semantic.text_muted [] ]
      ; scroll ~key:"ao-scroll" ~orientation:`vertical ~max_height:280
          [ column ~key:"ao-table" ~min_width:440 ~cross:`stretch [ header; table ] ] ])

let delete_files paths =
  let current_repo = repo () in
  ignore
    ((let* _ =
       Js.Promise.all
         (Array.of_list
            (List.map (fun path -> Asset_store.delete_asset ~repo:current_repo ~name:path) paths))
     in
     Js.Promise.resolve ())
    |> Js.Promise.catch (fun error ->
       Ui_services.log_error ("Could not delete orphaned assets", error);
       Js.Promise.resolve ()))

let show orphans =
  if orphans = [] then Toast.warning (I.t "asset.orphan/no-assets")
  else begin
    let initial = Sset.of_list (List.map (fun orphan -> orphan.path) orphans) in
    let selected = ref initial in
    Dialogs_state.ask ~title:(I.t "asset.orphan/delete")
      ~desc:(I.t "asset.orphan/confirm-message") ~destructive:true
      ~confirm_label:(I.t "ui/delete")
      ~custom_content:(fun () -> orphan_table orphans selected)
      ~on_confirm:(fun () -> delete_files (Sset.elements !selected)) ()
  end

let open_cleanup () =
  ignore
    ((let* orphans = scan_orphans () in
      show orphans;
      Js.Promise.resolve ())
    |> Js.Promise.catch (fun error ->
       Ui_services.log_error ("Could not scan orphaned assets", error);
       Toast.error (I.t "view/error");
       Js.Promise.resolve ()))

end

(* ---------- tabs ---------- *)

(* cljs view-tab-button: icon (ls-icon-color-wrap) + title text + item
   count on the current tab *)
let view_tab_anchor_id inst (v : Wr.view_ent) =
  "view-tab-" ^ string_of_int inst.V.id ^ "-" ^ v.Wr.vu

let tab_gap = 4

type tab_drag = {
  scope : Signal.scope;
  uuid : string;
  source : int;
  order : string list;
  origin_x : float;
  mutable x : float;
  mutable y : float;
  mutable slots : Tab_reorder.rect array option;
}

type tab_gestures = {
  preview : Tab_reorder.preview option Signal.signal;
  down : Wr.view_ent -> pointer_detail -> unit;
  (* wraps a tab's press so a press that became a drag does nothing *)
  press : (unit -> unit) -> unit;
  check_views : Wr.view_ent list -> unit;
}

let view_uuids views = List.map (fun v -> v.Wr.vu) views

(* Same feel as the header workspace tabs: the grabbed tab follows the
   pointer and the tabs it crosses make room. The tab stays a button, so
   window listeners follow the drag (as for sidebar favorites): a press
   that travels less than five pixels is still a click, and Escape, a
   release far above or below the strip, or a catalog change cancels
   without moving anything. The gesture lives on the strip because the
   drop republishes the views and every tab's index changes. *)
let tab_gestures context inst =
  let scope = context.Lui_ui.ui_scope in
  let pointer = Drag_drop.Pointer.create () in
  let drag = ref None in
  let preview = Signal.state context.Lui_ui.ui_scheduler None in
  let publish p = if Runtime.signal_get preview <> p then Runtime.signal_set preview p in
  let clear () =
    Option.iter (fun d -> Signal.dispose_scope d.scope) !drag;
    drag := None;
    publish None in
  let cancel () = Drag_drop.Pointer.cancel pointer; clear () in
  Signal.on_dispose scope cancel;
  let placement d =
    match d.slots with
    | Some slots when Drag_drop.Pointer.dragged pointer ->
        let _, top, _, height = slots.(d.source) in
        if d.y < top -. height || d.y > top +. 2. *. height then None
        else Some (Tab_reorder.preview ~gap:(float tab_gap) ~source:d.source
                     ~delta:(d.x -. d.origin_x) slots)
    | _ -> None in
  let follow d (ev : Ui_services.ev) =
    d.x <- ev.x;
    d.y <- ev.y in
  let down (v : Wr.view_ent) (p : pointer_detail) =
    if p.button = 0 then begin
      cancel ();
      let views = (V.get inst).V.views in
      let source = Option.get (List.find_index (fun x -> x.Wr.vu = v.Wr.vu) views) in
      let d = { scope = Signal.child_scope "view-tab-drag" scope; uuid = v.Wr.vu; source;
                order = view_uuids views; origin_x = p.x; x = p.x; y = p.y; slots = None } in
      drag := Some d;
      let measure (v : Wr.view_ent) =
        Ui_services.dom_measure_rect (view_tab_anchor_id inst v) in
      Ui_effect.task ~scope:d.scope (Ui_task.all (Array.of_list (List.map measure views)))
        ~ok:(fun slots ->
          d.slots <- Some slots;
          publish (placement d))
        ~error:(fun _ -> cancel ());
      Drag_drop.Pointer.start pointer ~ghost:false ~distance:5. ~x:p.x ~y:p.y ~label:""
        ~move:(fun ev -> follow d ev; publish (placement d))
        ~drop:(fun ev ->
          follow d ev;
          let target = placement d in
          clear ();
          Option.iter (fun (t : Tab_reorder.preview) ->
            if t.from_index <> t.to_index then
              (V.ops ()).V.o_move_view inst d.uuid t.to_index) target)
        ~on_cancel:clear
    end in
  (* The native host queues window events but dispatches typed presses
     synchronously; take the same queue so a press cannot overtake the
     motion that turned it into a drag. *)
  let press action =
    let decide () = if not (Drag_drop.Pointer.dragged pointer) then action () in
    if Ui_services.env_native_block_controls () then
      Ui_services.timers_later ~ms:0 (fun () ->
        if not (Signal.scope_is_disposed scope) then decide ())
    else decide () in
  let check_views views =
    match !drag with
    | Some d when d.order <> view_uuids views -> cancel ()
    | _ -> () in
  { preview = Signal.value preview; down; press; check_views }

let view_tab_menu inst (v : Wr.view_ent) anchor =
  let views = (V.get inst).V.views in
  let index = Option.get (List.find_index (fun x -> x.Wr.vu = v.Wr.vu) views) in
  let last = List.length views - 1 in
  let move label step =
    P.MItem (label, fun () ->
      let current = (V.get inst).V.views in
      match List.find_index (fun x -> x.Wr.vu = v.Wr.vu) current with
      | Some i when i + step >= 0 && i + step < List.length current ->
          (V.ops ()).V.o_move_view inst v.Wr.vu (i + step)
      | _ -> ()) in
  let editor, has_edits = (V.ops ()).V.o_rename_box inst v in
  P.show_menu ~anchor
    ((* cljs Rename is a dropdown-menu-sub with an inline block-container
        editor, not a flat item *)
     P.MSub ((I.t "view/rename"), [ P.MCustom (I.t "view/rename", editor, has_edits) ])
     :: (if index > 0 then [ move (I18n.t "view/move-left") (-1) ] else [])
     @ (if index < last then [ move (I18n.t "view/move-right") 1 ] else [])
     @ (* cljs only offers Delete when >1 view exists *)
       (if last > 0 then
          [ P.MItem
              ( (I.t "ui/delete")
              , fun () ->
                  Views_db.delete_blocks [ v.Wr.vu ] (fun () ->
                      let next =
                        List.filter (fun x -> x.Wr.vu <> v.Wr.vu) (V.get inst).V.views
                      in
                      V.update inst (fun s -> { s with V.views = next });
                      match next with
                      | n :: _ -> (V.ops ()).V.o_select_view inst n
                      | [] -> ())) ]
        else []))

(* "+" names the new view right away: the rename editor opens on its tab.
   Enter keeps the typed name; Escape keeps the default title. *)
let rename_new_view inst (v : Wr.view_ent) =
  Ui_services.timers_later ~ms:0 (fun () ->
    Option.iter (fun anchor ->
      P.show_custom ~anchor ~cls:"" (fst ((V.ops ()).V.o_rename_box inst v)))
      (Ui_services.dom_by_id (view_tab_anchor_id inst v)))

let view_tab inst gestures (v_sig : Wr.view_ent Signal.signal) : t =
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
  (* A leaving tab can see one last catalog without itself before it
     unmounts; it never carries a preview offset then. *)
  let index_sig =
    Logseq_el.own ctx
      (Signal.map (fun (s : V.vstate) ->
         Option.value ~default:(-1)
           (List.find_index (fun x -> x.Wr.vu = v0.Wr.vu) s.V.views)) isig)
  in
  let press () =
    let v = Signal.get v_sig in
    if (V.get inst).V.view_uuid = v.Wr.vu
       && not (Option.exists (V.fetch_fresh inst) !(inst.V.pending_selection))
    then Option.iter (view_tab_menu inst v)
        (Ui_services.dom_by_id (view_tab_anchor_id inst v))
    else (V.ops ()).V.o_select_view inst v
  in
  (* data-view-tab-id is a DOM marker with no component prop —
     accessibility_identifier carries the stable anchor *)
  (* cljs view-tab-button is text-sm (14px), not the LUI button
     size-sm default 16px; .ls-dim (opacity-75 when not current) is the
     opacity signal *)
  let button =
   (* the accessible label follows a rename like the visible title *)
   Ui_parts.string_prop Lui_protocol.AccessibilityLabel
    ~value:(reactive V.display_title v_sig)
   (Ui_parts.float_prop Lui_protocol.Opacity
    ~value:(reactive (fun cur -> if cur then 1. else 0.75) current_sig)
    (Ui_components.with_props [ Ui_components.Prop.font_size "0.875rem" ]
    (Ui_components.button ~text:"" ~variant:`ghost ~size:`sm
       ~style_class:"ls-view-tab" ~gap:5 ~corner_radius:7
       ~height:24 ~min_height:24 ~selected_signal:current_sig
       ~background:(reactive (fun current -> if current then "var(--lx-gray-03, hsl(var(--muted)))"
         else "transparent") current_sig)
       ~padding_horizontal:7 ~padding_vertical:0
       ~accessibility_identifier:(view_tab_anchor_id inst v0)
       ~on_pointer_down:(gestures.down v0)
       ~on_press:(fun _ -> gestures.press press)
       [ (if Views_table.ref_view inst then D.nothing else
           icon ~point_size:15
             ~name:(reactive (fun v -> Icons.name_ref (view_type_icon v)) v_sig)
             ~foreground:(reactive (fun active -> if active then "var(--lx-gray-12, var(--ls-secondary-text-color))"
               else "hsl(var(--muted-foreground))") current_sig) [])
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
                     && (if inst.V.kind = V.KLinkedRefs then
                           Wr.has_rows s.V.data || s.V.ref_includes <> [] || s.V.ref_excludes <> []
                         else count_of s > 0))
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
              []) ])))
  in
  Ui_components.with_props [ Ui_components.Prop.position `relative ] button
  |> Tab_reorder.motion ~animate_idle_layout:false index_sig gestures.preview)

(* .views > tabs + .ls-add-view — the button rides the same
   head-hover/popup-open opacity signal as .view-actions (G7 pattern:
   Signal.state + ~opacity, no hover primitive) *)
let tabs_el inst ~op ~show_actions : t =
 Lui_elements.scoped (fun ctx ->
  let gestures = tab_gestures ctx inst in
  (row ~style_class:"views" ~cross:`center ~gap:tab_gap ~min_width:0
    [ Lui_elements.keyed
        ~source:
          (Logseq_el.own ctx
             (Signal.map (fun (s : V.vstate) ->
                gestures.check_views s.V.views;
                s.V.views) (sig_of inst)))
        ~key:(fun (v : Wr.view_ent) -> v.Wr.vu)
        ~cmp:String.compare
        ~mount:(view_tab inst gestures)
    ; show_actions @@ Ui_parts.float_prop Lui_protocol.Opacity ~value_signal:op
        (Ui_components.button ~text:"" ~variant:`ghost ~size:`sm ~label:(I.t "view/add-new-view")
           ~style_class:"ls-add-view"
           (* Prepared tables can render before their default view is persisted.
              Its pending reload invalidates an overlapping create request. *)
           ~disabled:(reactive (fun (s : V.vstate) ->
             match inst.V.kind with
             | V.KTagPage _ | V.KPropertyPage _ -> s.views = []
             | _ -> false) (sig_of inst))
           ~transition:"opacity 300ms ease-in"
           ~height:28 ~min_height:28 ~padding_horizontal:4 ~padding_vertical:2
           ~margin_left:(-4)
           ~foreground:
             "hsl(var(--muted-foreground))"
           ~on_press:(fun _ -> (V.ops ()).V.o_create_view inst ~on_created:(rename_new_view inst))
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
let filter_value_phase inst ~anchor ?align_end ?index (c : V.column) =
  let current = V.current_view inst in
  let state = V.get inst in
  let filters = state.V.filters in
  let ident = c.V.c_id in
  let timestamp = c.V.c_type = "datetime" in
  let initial=Option.map (List.nth filters) index in
  let operator=match initial with Some clause -> clause.V.c_op
    | None -> if timestamp then "after" else "is" in
  let prop_w =
    match c.V.c_prop with
    | Some m -> m
    | None -> W.Map
        [ (W.kw "db/ident", W.Keyword ident)
        ; (W.kw "logseq.property/type", W.Keyword c.V.c_type) ]
  in
  let opts = filter_options inst
      ((W.kw "operator", W.Keyword operator) :: V.query_row_options inst state) in
  Views_db.get_view_filter_data ~opts prop_w (fun data ->
    if current () && (V.get inst).V.filters = filters
       && (V.get inst).V.query_rows = state.V.query_rows then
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
        | Some W.Nil when operator = "is" || operator = "is-not" -> []
        | Some (W.Keyword "property-values") ->
            List.mapi
              (fun index it ->
                { P.si_label = (match W.get it "label" with
                    | Some (W.String lang) when ident = "logseq.property.code/lang" ->
                        Code_mirror.language_label lang
                    | Some label -> Wr.prop_text label
                    | None -> invalid_arg "view filter value lacks a label")
                ; si_value = string_of_int index
                ; si_extra = Some (match W.get it "value" with Some value -> value
                    | None -> invalid_arg "view filter value lacks a value") })
              (Wr.W.elems
                 (Option.value (W.get data "values") ~default:W.Nil))
        | _ -> invalid_arg "view filter data has an unsupported value source"
      in
      let show items =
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
        let matches item selected =
          match value item, selected with
          | W.String a, W.String b when ident = "logseq.property.code/lang" ->
              let key s = Ui_text.of_string_lossy s |> Moji.Case.lowercase in
              Moji.equal (key a) (key b)
          | a, b -> a = b in
        let selected_values=List.filter_map (fun item ->
          if List.exists (matches item) initial_values then Some item.P.si_value else None) items in
        let unlisted_values=List.filter (fun selected ->
          not (List.exists (fun item -> matches item selected) items)) initial_values in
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
        P.show_select ~anchor ~align_end:(Option.value align_end ~default:(initial=None)) ~items:(P.fixed_items items) ~placeholder:c.V.c_name ~multiple ~selected_values
          ~input_padding_horizontal:(if initial=None then 8 else 12)
          ~footer:ops ~custom_content
          ~on_chosen:(fun item _ selected ->
            if multiple then
              set_clause (match selected with [] when initial=None -> None
                | _ -> Some {V.c_prop=ident;c_op=operator;
                    c_val=Some (W.Set (List.map value selected @ unlisted_values))})
            else commit (value item)) ()
      in
      if not (V.node_property c) then show items
      else
        let choices = List.filter_map (fun item -> match item.P.si_extra with
          | Some (W.Uuid uuid) -> Some (uuid, item.si_label)
          | _ -> None) items in
        let on_error () =
          if current () then V.update inst (fun s -> {s with V.view_error = Some ""}) in
        Views_db.pull_node_labels ~on_error choices (fun labels ->
          if current () && (V.get inst).V.filters = filters then
            show (List.map (fun item -> match item.P.si_extra with
              | Some (W.Uuid uuid) ->
                  {item with si_label = Option.value ~default:item.si_label (Hashtbl.find_opt labels uuid)}
              | _ -> item) items)))

let filter_popup ?(align_end=true) inst anchor =
  (* Keep the row in sight while its filters are being edited. *)
  V.update inst (fun s -> { s with V.filters_open = Some true });
  let items context =
    Logseq_el.own context
      (Signal.map (fun state ->
        List.map (fun c ->
          { P.si_label = c.V.c_name; si_value = c.V.c_id; si_extra = None })
          (filterable_columns state)) (sig_of inst))
  in
  ignore
    (P.show_select ~anchor ~align_end ~toggle:true ~items ~placeholder:(I.t "view.filter/filter")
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
              then filter_value_phase inst ~anchor ~align_end c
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

let update_gallery inst current change () =
  if current () then begin
    V.update inst (fun state ->
      let update view = if view.Wr.vu = state.V.view_uuid then change view else view in
      { state with
        V.view_ent = Option.map update state.V.view_ent
      ; V.views = List.map update state.V.views });
    refresh inst
  end

let gallery_custom_size inst cancel_persist_ref : t = Lui_elements.scoped (fun ctx ->
  let current = V.current_view inst in
  let s = V.get inst in
  let width, height = Views_table.gallery_dimensions s (Views_table.gallery_configuration inst s) in
  let width = Signal.state ctx.Lui_ui.ui_scheduler width in
  let min_dimension = 100 in
  let height = Signal.state ctx.Lui_ui.ui_scheduler (max min_dimension height) in
  let max_dimension = 1024 in
  let clamp value = max min_dimension (min max_dimension value) in
  let dimension value = clamp (int_of_float (Float.round value)) in
  let persist () =
    if current () then
      let w = Signal.get_state width and h = Signal.get_state height in
      Views_db.set_gallery_dimensions s.V.view_uuid w h
        (update_gallery inst current (fun view ->
           { view with Wr.vgallery_size = Some "custom";
             vgallery_width = Some w; vgallery_height = Some h }))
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

let gallery_request current request =
  let ticket = Ui_effect.issue request in
  fun () -> current () && Ui_effect.is_current request ticket

let gallery_display_items inst =
  let s = V.get inst in
  let current = V.current_view inst in
  let cover, display = Views_table.gallery_configuration inst s in
  let columns = List.filter
    (fun c -> Wr.gallery_display_property ~asset_ident:cover c.V.c_id) s.V.columns in
  let display_selection = ref display in
  let after_display selected =
    update_gallery inst current (fun view -> { view with Wr.vgallery_display = selected }) in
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
        ~current:(gallery_request current inst.V.gallery_display_request)
        ordered (after_display ordered) end)) columns

let gallery_menu_items inst =
  let s = V.get inst in
  if s.V.display_type <> "gallery" then []
  else
    let current = V.current_view inst in
    let cover_columns = List.filter
      (fun c -> List.mem c.V.c_type ["asset"; "url"]) s.V.columns in
    let cover, _ = Views_table.gallery_configuration inst s in
    let size = Option.bind s.V.view_ent (fun view -> view.Wr.vgallery_size) in
    let cancel_custom_size_persist = ref (fun () -> ()) in
    let preset value label =
      P.MCheckGroup ("gallery-card-size", label, Option.value size ~default:"default" = value,
        fun checked -> if checked && current () then begin
          !cancel_custom_size_persist ();
          Views_db.set_gallery_card_size s.V.view_uuid value
            (update_gallery inst current (fun view -> { view with Wr.vgallery_size = Some value }))
        end) in
    [ P.MSub (I.t "view.gallery/display-properties", gallery_display_items inst) ]
    @ (if cover_columns = [] then [] else
        [ P.MSub (I.t "view.gallery/cover-property",
            List.map (fun c -> P.MCheck (c.V.c_name, cover = Some c.V.c_id,
              fun checked -> if checked && current () then
                Views_db.set_gallery_asset_property s.V.view_uuid c.V.c_id
                  ~current:(gallery_request current inst.V.gallery_asset_request)
                  (update_gallery inst current (fun view ->
                     { view with Wr.vgallery_asset = Some c.V.c_id })))) cover_columns) ])
    @ [ P.MSub (I.t "view.gallery/card-size",
        [ preset "default" (I.t "view.gallery/default-size")
        ; preset "compact" (I.t "view.gallery/compact-size")
        ; P.MCustom (I.t "view.gallery/custom-size",
            gallery_custom_size inst cancel_custom_size_persist, (fun () -> false)) ]) ]

let more_actions_anchor_id inst = "vmore-" ^ inst.V.collapse_scope

let rec show_more_menu inst =
  match Ui_services.dom_by_id (more_actions_anchor_id inst) with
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
                   let order_item label descending =
                     P.MLiveCheck (label, sig_of inst,
                       (fun state -> Option.value ~default:true state.V.group_desc = descending),
                       (fun () ->
                         V.persist_group_desc inst descending;
                         refresh inst)) in
                   [ P.MSub
                       ( (I.t "view.table/sort-groups-order")
                       , [ order_item (I.t "view.table/descending") true
                         ; order_item (I.t "view.table/ascending") false ] ) ]
                 else [])
              ]
          in
          ignore
            (P.show_menu ~anchor ~align_end:true ~toggle:true
               (gallery_menu_items inst @ subs
                @ [ P.MItem ((I.t "view/export-edn"), fun () -> (V.ops ()).V.o_export inst)
                  ]))

and mk_group_sort inst ident label =
  let selected s = Option.value ~default:"block/journal-day" s.V.group_sort_by = ident in
  P.MLiveCheck (label, sig_of inst, selected, fun () ->
    let next = if selected (V.get inst) then None else Some ident in
    V.persist_group_sort_by_ident inst next (fun () -> refresh inst))

let more_actions_el inst : toolbar_el =
  toolbar_action_button
    ~label:(I.t "ui/show-more")
    ~accessibility_identifier:(more_actions_anchor_id inst)
    ~on_press:(fun _ -> show_more_menu inst)
    [ icon ~name:(`app "dots") ~point_size:18 [] ]

(* ---------- display type ---------- *)

let display_type_anchor_id inst = "vtype-" ^ inst.V.collapse_scope

let display_type_el inst : toolbar_el =
  let layouts = ["table", "table"; "list", "list"; "gallery", "layout-grid"] in
  let label kind = I.t ("property.view-type/" ^ kind) in
  let id = display_type_anchor_id inst in
  let change kind =
    if (V.get inst).V.display_type <> kind then
      (V.ops ()).V.o_reconfigure inst
        (V.configure_display_type inst kind) V.persist_display_type
  in
  let open_menu () =
    Option.iter (fun anchor ->
      ignore (P.show_select ~anchor ~surface:`popover ~toggle:true
        ~placeholder:(I.tf "property/set-placeholder" [ I.t "property.built-in/view-type" ])
        ~show_check:true ~selected_values:[(V.get inst).V.display_type]
        ~item_icon:(fun item -> Some (Icons.name_ref (List.assoc item.P.si_value layouts)))
        ~items:(P.fixed_items (List.map (fun (kind, _) ->
          {P.si_label=label kind; si_value=kind; si_extra=None}) layouts))
        ~on_chosen:(fun item _ _ -> change item.P.si_value) ()))
      (Ui_services.dom_by_id id)
  in
  toolbar_action_button ~accessibility_identifier:id
    ~label:(I.t "property.built-in/view-type") ~on_press:open_menu
    [ icon ~point_size:18 ~name:(reactive (fun (s : V.vstate) ->
        Icons.name_ref (List.assoc s.V.display_type layouts)) (sig_of inst)) [] ]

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
let search_items ~owner_scope inst : t list =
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
                     if not (Signal.scope_is_disposed owner_scope)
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

let search_el ~owner_scope inst : t =
  button_group ~style_class:"view-action-search" ~gap:0 ~cross:`center
    ~background:"transparent" ~border_width:0 ~corner_radius:0
    (search_items ~owner_scope inst)

let toolbar_search_el ~owner_scope inst : toolbar_el =
  toolbar_button_group ~style_class:"view-action-search" ~gap:0 ~cross:`center
    ~background:"transparent" ~border_width:0 ~corner_radius:0
    (search_items ~owner_scope inst)

(* ---------- filters row ---------- *)

let filter_value_label inst (f : V.filter_clause) =
  let title_of uuid =
    match Hashtbl.find_opt (V.get inst).V.node_filter_labels uuid with
    | Some label -> label
    | None -> (V.ops ()).V.o_title_of_uuid inst uuid in
  match f.V.c_val with
  | Some (W.Keyword "empty") -> (I.t "view.filter/empty")
  | Some (W.Set [] | W.Array [] | W.List []) -> I.t "view/all"
  | Some v -> (
      match v with
      | W.Date_ms ms ->
          let f = Dates.fields (Int64.to_float ms) in
          Printf.sprintf "%04d-%02d-%02d" f.year f.month f.day
      | W.Map _ -> Option.value (Wr.ref_title v) ~default:""
      | W.Uuid u -> title_of u
      | (W.Array xs | W.Set xs | W.List xs) when f.c_prop = "logseq.property.code/lang" ->
          List.map (fun x -> Code_mirror.language_label (Wr.prop_text x)) xs
          |> List.sort_uniq String.compare |> String.concat ", "
      | W.Array xs | W.Set xs | W.List xs ->
          String.concat ", "
            (List.map
               (fun x ->
                 match x with
                 | W.Map _ -> Option.value (Wr.ref_title x) ~default:""
                 | W.Uuid uuid -> title_of uuid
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
  Lui_elements.mount ctx ?parent (if_ ~test:(reactive (V.filters_shown inst) (sig_of inst))
         (row ~style_class:"filters-row" ~cross:`center
             ~main:`space_between ~gap:16 ~padding_vertical:8 ~min_width:0 ~margin_bottom
             ~flex_wrap:`wrap
             ~data_attrs:[ ("style", "max-width:100%") ]
           [ row ~cross:`center ~gap:8 ~min_width:0 ~flex_wrap:`wrap
               ~data_attrs:[ ("style", "max-width:100%") ]
               [keyed ~source:(reactive (fun state -> List.mapi (fun index clause -> (state.V.view_uuid,index),clause) state.V.filters) (sig_of inst))
                  ~key:(fun (index,clause) -> index,clause.V.c_prop) ~cmp:Stdlib.compare
                  ~mount:(filter_chip inst)
               ; (if V.filters_collapsible inst then
                    let id = "vfadd-" ^ string_of_int inst.V.id in
                    action_button ~label:(I.t "view.filter/add") ~accessibility_identifier:id
                      ~on_press:(fun _ ->
                        Option.iter (filter_popup ~align_end:false inst) (Ui_services.dom_by_id id))
                      [ icon ~name:(`app "plus") ~point_size:15 [] ]
                  else D.nothing)]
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

(* Count referring datoms only when a saved page filter needs a denominator.
   On hub pages this walk can otherwise delay the first rows. *)
let load_ref_filters inst =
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
          if inc <> [] || exc <> [] then load_ref_count inst
          else if (V.get inst).V.input = "" then V.update inst (fun s -> {s with V.refs_total = 0})
        end)
  | None -> ()

let save_ref_filter inst ~id ~shift ~on_remove =
  let current = V.current_view inst in
  let state = V.get inst in
  let prop, add =
    if List.mem_assoc id state.V.ref_includes then Views_db.includes_prop, false
    else if List.mem_assoc id state.V.ref_excludes then Views_db.excludes_prop, false
    else (if shift then Views_db.excludes_prop else Views_db.includes_prop), true in
  Option.iter (fun uuid ->
    Views_db.save_ref_filter ~current uuid ~prop ~ref_eid:id ~add (fun () ->
      if current () then (refresh inst; if not add then on_remove ()))) (V.owner_uuid inst)

let reference_filter_options ~query ~selected counts =
  let refs = if query = "" then counts
    else Fuzzy.fuzzy_search ~extract:(fun ((_, title), _) -> title) ~limit:100 counts query
      |> List.stable_sort (fun (_, a) (_, b) -> compare b a) in
  List.filter (fun ((id, _), _) -> not (List.mem_assoc id selected)) refs

let ref_filter_dialog ~owner_scope inst anchor =
  let input_id = "vrfsearch-" ^ string_of_int inst.V.id in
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
      let viewport = Ui_services.viewport_width_signal ~scheduler:sched ~scope in
      let selection = Lui_ui.map context
          (fun s -> s.V.ref_includes, s.V.ref_excludes) (sig_of inst) in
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
      let ref_button (id, title) count_opt =
        Ui_components.with_props
          [ Ui_components.Prop.font_size "0.75rem"; Ui_components.Prop.line_height "16px"
          ; Ui_components.Prop.font_weight 500 ]
          ((* ls-ref-btn keeps its class as the imperative hook *)
           Ui_components.with_props
             [ ( Ui_components.Prop.hover_border
                   "var(--ls-secondary-text-color, \
                    hsl(var(--muted-foreground)))" ) ]
             (Ui_components.button ~text:"" ~variant:`ghost ~label:title ~border_width:1 ~corner_radius:6
                ~height:26 ~min_height:26 ~min_width:0 ~tooltip:title
                ~padding_vertical:0 ~padding_horizontal:9
                ~background:"var(--ls-primary-background-color)" ~style_class:"ls-ref-btn"
                ~foreground:"inherit"
                ~border_color:"var(--ls-border-color, hsl(var(--border)))"
             ~on_press_detail:(fun ev ->
               if current () then
                 save_ref_filter inst ~id ~shift:(ev.Lui_protocol.modifiers land 2 <> 0)
                   ~on_remove:load_counts)
             ([ text ~value:title ~min_width:0 ~white_space:`nowrap
                   ~overflow:`hidden ~text_overflow:`ellipsis [] ]
              @
              match count_opt with
              | Some n ->
                [ text ~font_weight:400 ~foreground:"hsl(var(--muted-foreground))"
                    ~value:(" " ^ string_of_int n) [] ]
              | None -> [])))
      in
      let chip_row label xs =
        row ~cross:`center ~flex_wrap:`wrap ~gap:6
          (text ~value:label ~font_size:"0.8125rem" ~font_weight:500 []
           :: List.map (fun page -> ref_button page None) xs)
      in
      let chip_rows =
        reactive (function
          | [], [] -> D.nothing
          | inc, exc ->
              column ~gap:6 ~margin_top:10
                ((if inc = [] then [] else [chip_row (I.t "reference.filter/includes") inc])
                 @ if exc = [] then [] else [chip_row (I.t "reference.filter/excludes") exc]))
          selection
      in
      let ref_rows =
        reactive
          (fun q loaded (inc, exc) ->
            match loaded with
            | Ui_effect.Loading -> D.nothing
            | Ui_effect.Failed _ -> text ~value:(I.t "view/error") ~padding:8 []
            | Ui_effect.Ready counts ->
                let refs = reference_filter_options ~query:q ~selected:(inc @ exc) counts in
                let render (page, n) = ref_button page (Some n) in
                match refs with
                | [] -> D.nothing
                | _ when List.length refs > 100 ->
                    let source = Signal.constant sched refs in
                    virtual_list ~height:320 ~item_extent:32. ~overscan:2
                      [virtual_rows ~source ~key:(fun ((id, _), _) -> id) ~cmp:Int.compare
                         ~mount:(fun item -> row ~height:32 ~cross:`center
                           [reactive render item]) ()]
                | _ ->
                    row ~cross:`center ~gap:6 ~min_width:0 ~flex_wrap:`wrap
                      (List.map render refs))
          (Signal.value query) (Signal.value counts) selection
      in
      let on_text value =
        if current () then begin
          Signal.set draft value;
          if value = "" then Signal.set query ""
          else deb (fun () ->
            if current () && Signal.get (Signal.value draft) = value then begin
              Signal.set query value;
              Ui_services.request_flush ()
            end)
        end
      in
      let placeholder = I.t "reference.filter/search-placeholder" in
      (Ui_parts.int_prop L.WidthValue
         ~value:(reactive (fun width -> max 1 (min 468 (int_of_float width - 32))) viewport)
       (column ~style_class:"ls-filters filters" ~padding:12 ~min_width:0
         [ heading ~level:`h3 ~font_size:"0.9375rem" ~line_height:"1.25rem"
             ~font_weight:600 ~value:(I.t "reference.filter/title") []
         ; text ~font_size:"0.75rem" ~line_height:"1.125rem" ~margin_top:2 ~margin_bottom:10
             ~foreground:"hsl(var(--muted-foreground))"
             ~value:(I.t "reference.filter/directions") []
         ; Ui_components.search_row ~key:input_id ~input_identifier:input_id
             ~input_data_attrs:["aria-label", placeholder] ~placeholder ~autofocus:true
             ~height:34 ~font_size:"0.875rem" ~pad_left:32 ~pad_right:32 ~radius:8
             ~borderless:true ~background:"var(--lx-gray-03, hsl(var(--muted)))"
             ~focus_shadow:"0 0 0 1px hsl(var(--ring) / 0.65)"
             ~clear_label:(I.t "view/clear-search")
             ~on_clear:(fun () ->
               Option.iter (fun el -> el.Ui_services.focus ()) (Ui_services.dom_by_id input_id))
             ~text_signal:(Signal.value draft) ~on_text ()
         ; chip_rows
         ; box ~style_class:"ls-filters-refs" ~margin_top:10 [ ref_rows ] ]))))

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

(* While the view has filters the button carries their count and folds the
   filter row, so a collapsed row never hides that rows are filtered out. *)
let filter_button inst : toolbar_el =
  let id = "vfilter-" ^ string_of_int inst.V.id in
  let counted (s : V.vstate) = V.filters_collapsible inst && s.V.filters <> [] in
  Ui_components.toolbar_button ~text:"" ~variant:`ghost ~size:`sm
    ~label:(reactive (fun s ->
      if counted s then I.t1 "view.filter/filter-count" (string_of_int (List.length s.V.filters))
      else I.t "view.filter/filter") (sig_of inst))
    ~accessibility_identifier:id
    ~data_attrs:(reactive (fun s ->
      ("data-tooltip", "")
      :: (if counted s then ["aria-expanded", string_of_bool (V.filters_shown inst s)] else []))
      (sig_of inst))
    ~min_width:24 ~height:24 ~min_height:24 ~padding:0 ~gap:2 ~main:`center ~cross:`center
    ~foreground:(reactive (fun s ->
      if counted s then Ui_theme.Semantic.accent else Ui_theme.Semantic.text_muted) (sig_of inst))
    ~on_press:(fun _ ->
      if not (P.close_if_anchor_open id) then
        if counted (V.get inst) then
          V.update inst (fun s -> { s with V.filters_open = Some (not (V.filters_shown inst s)) })
        else Option.iter (filter_popup inst) (Ui_services.dom_by_id id))
    [ icon ~name:(Icons.name_ref "filter") ~point_size:18 []
    ; if_ ~test:(reactive counted (sig_of inst))
        (text ~font_size:"0.75rem" ~font_weight:500
           ~value:(reactive (fun (s : V.vstate) -> string_of_int (List.length s.V.filters))
             (sig_of inst)) []) ]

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
      ; search_el ~owner_scope:ctx.Lui_ui.ui_scope inst ]))
  else
  let sched = ctx.Lui_ui.ui_scheduler in
  let is_refs = Views_table.ref_view inst in
  let visible = Signal.state sched true in
  let show_actions = if is_refs then if_ ~test:(Signal.value visible) else Fun.id in
  let on_frame =
    if not is_refs then None else
    let measure (frame : Lui_event_payloads.frame) =
      (* Reserve 160px for the title and count, plus six 24px controls with 4px gaps. *)
      let fits = frame.width >= 160. +. 6. *. 28. in
      if frame.width > 0. && fits <> Signal.get_state visible then
        Runtime.signal_set visible fits in
    Some measure in
  let has_add_object =
    match inst.V.kind with
    | V.KTagPage _ | V.KPropertyPage _ -> (
        match !Runtime.current_page with
        | Some p -> p.Model.page_add_object
        | None -> false)
    | _ -> false
  in
  let popup_open = Logseq_el.own ctx (P.open_for_anchors sched
    (display_type_anchor_id inst :: more_actions_anchor_id inst ::
     List.map (fun prefix -> prefix ^ "-" ^ string_of_int inst.V.id)
       ["vsort"; "vfilter"; "vrefcog"])) in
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
           else 0.9)
         (Signal.value (hover)) popup_open)
  in
  Lui_elements.mount ctx ?parent (Ui_components.with_props [ Ui_components.Prop.overflow `hidden ]
    (row
    ~on_pointer_enter:(fun _ -> Signal.set hover true; Runtime.flush ())
    ~on_pointer_leave:(fun _ ->
      Signal.set hover false;
      Runtime.flush ())
    ?on_frame ~style_class:"ls-view-head"
    ~cross:`center ~main:`space_between ~gap:4
    ~height:(match inst.V.kind with V.KQuery _ -> 24 | _ -> 28)
    ~min_width:0 ~grow:1.
    [ scroll ~orientation:`horizontal ~style_class:"ls-view-head-left" ~width:0 ~min_width:0 ~grow:1.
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
           | _ -> tabs_el inst ~op ~show_actions) ]
    ; (* Keep active filters removable when the toolbar no longer fits. *)
      (match inst.V.kind with
       | V.KLinkedRefs ->
           let filtered (s : V.vstate) = s.V.ref_includes <> [] || s.V.ref_excludes <> [] in
           if_ ~test:(reactive (fun wide s -> wide || filtered s) (Signal.value visible) (sig_of inst))
             (Ui_parts.float_prop L.Opacity
               ~value:(reactive (fun s opacity -> if filtered s then 1. else opacity)
                 (sig_of inst) op) (refs_filter_btn inst))
       | _ -> D.nothing)
    ; (if is_refs then
         if_ ~test:(reactive (fun wide (s : V.vstate) -> not wide && s.V.input <> "")
           (Signal.value visible) (sig_of inst))
           (ghost_btn "x" ~title_:(I.t "view/clear-search")
             ~on_click:(fun () -> V.clear_search inst ~close:true))
       else D.nothing)
    ; show_actions @@ row ~shrink:0. ~cross:`center
      [ Ui_components.with_props
        [ Ui_components.Prop.transition "opacity 300ms ease-in" ]
        (Ui_components.flat_toolbar ~key:"actions" ~cls:"view-actions"
           ~label:"View actions" ~opacity_signal:op
         ([ if_toolbar
               ~test:
                 (Logseq_el.own ctx
                    (Signal.map (fun (s : V.vstate) -> s.V.asset_class) (sig_of inst)))
               (Ui_components.toolbar_button
                  ~text:(I.t "asset.orphan/delete")
                  ~label:(I.t "asset.orphan/delete")
                  ~variant:`outline ~size:`sm
                  ~on_press:(fun _ -> Asset_orphans.open_cleanup ()) [])
           ; (* cljs (seq sorting): the button reacts to the applied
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
           ; filter_button inst
           ; toolbar_search_el ~owner_scope:ctx.Lui_ui.ui_scope inst
           ; display_type_el inst
           ; more_actions_el inst
           ]
         @ (if has_add_object then
              [ toolbar_ghost_btn "plus" ~title_:(I.t "node/new")
                  ~on_click:(fun () -> (V.ops ()).V.o_add_object inst) ]
            else []))) ] ])))
